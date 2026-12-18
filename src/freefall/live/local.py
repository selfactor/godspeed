"""Local live backend: an always-on session over plain HTTP chat calls.

No realtime websocket server is involved. Mic audio is buffered behind an
energy VAD (the same gate the fake backend uses); when an utterance ends it
is transcribed with the configured *local* speech model, and the transcript
plus the newest screen frame go to an OpenAI-compatible local server
(Ollama, oMLX, LM Studio, vLLM) as one chat completion with the Live tools.
Tool results loop back as further chat calls until the model answers in
text. Speech recognition never leaves the machine: a cloud STT spec in the
config is replaced with the local model spec.

Spec: `ollama:<model>` or `local:<model>`, model as served by the local
server (for oMLX that includes any `:profile` suffix, e.g.
`ollama:Qwen4-35B-A3B-4bit:vision-2`). Base URL and API key resolve from
the `ollama` config entries (`local` is an alias): `base_urls` in the config
file / `FREEFALL_OLLAMA_BASE_URL`, and the key env names in `keys` (the
`openai-compatible` key is used when `ollama` names none).
A local server that needs no key (stock Ollama) works with none set.
"""

from __future__ import annotations

import asyncio
import json
from typing import Any, AsyncIterator, Sequence

import httpx

from ..audio.local_speech import is_local
from ..audio.stt import LOCAL_VENDOR, make_stt
from ..audio.utterance import clean_transcript
from ..config import split_spec
from ..providers.base import ProviderError
from ..types import Frame, ToolSpec
from .agent import voiced
from .base import LiveEvent, Usage

LOCAL_STT_FALLBACK = "whisper:turbo"
MAX_TOOL_HOPS = 8
HISTORY_KEEP = 120


def _openai_tools(tools: Sequence[ToolSpec]) -> list[dict[str, Any]]:
    return [
        {
            "type": "function",
            "function": {"name": t.name, "description": t.description, "parameters": t.parameters},
        }
        for t in tools
    ]


def _strip_old_images(history: list[dict[str, Any]]) -> None:
    """Earlier user turns keep their text; only the newest frame is sent."""
    for msg in history[:-1]:
        content = msg.get("content")
        if isinstance(content, list):
            msg["content"] = [
                part if part.get("type") != "image_url" else {"type": "text", "text": "[previous frame omitted]"}
                for part in content
            ]


class LocalLiveBackend:
    max_fps = 1.0
    burst_fps = 1.0
    audio_rate = 16_000
    prefers_crops = False

    def __init__(
        self,
        model: str = "",
        *,
        api_key: str | None = None,
        base_url: str = "http://localhost:11434/v1",
        config=None,
        stt_spec: str = LOCAL_STT_FALLBACK,
        silence_ms: int = 700,
        vendor: str = "ollama",
        timeout_s: float = 180.0,
        transport: httpx.AsyncBaseTransport | None = None,
    ):
        self.model = model
        self.vendor = vendor
        self.name = f"{vendor}:{model}"
        self._key = api_key
        self.base_url = base_url.rstrip("/")
        self._config = config
        self._stt_spec = stt_spec
        self.silence_s = silence_ms / 1000
        self._client = httpx.AsyncClient(timeout=timeout_s, transport=transport)
        self.q: asyncio.Queue[LiveEvent] = asyncio.Queue()
        self.frames_sent = 0
        self.reconnects = 0
        self._history: list[dict[str, Any]] = []
        self._tools: list[dict[str, Any]] = []
        self._latest_frame: Frame | None = None
        self._pending_notes: list[str] = []
        self._pending: dict[str, asyncio.Queue] = {}
        self._speaking = False
        self._quiet_s = 0.0
        self._utterance = bytearray()
        self._utterance_rate = 0
        self._turn: asyncio.Task | None = None
        self._calls = 0

    async def connect(self, system: str, tools: Sequence[ToolSpec]) -> None:
        self._history = [{"role": "system", "content": system}]
        self._tools = _openai_tools(tools)

    async def send_frame(self, frame: Frame, note: str = "") -> bool:
        self._latest_frame = frame
        if note:
            self._pending_notes.append(note)
        self.frames_sent += 1
        return True

    async def send_audio(self, pcm: bytes, rate: int) -> None:
        dur = len(pcm) / 2 / max(rate, 1)
        if voiced(pcm):
            if not self._speaking:
                self._speaking = True
                self._quiet_s = 0.0
                self._utterance = bytearray()
                self._utterance_rate = rate
                await self.q.put(LiveEvent("activity", active=True))
                if self._turn is not None and not self._turn.done():
                    self._turn.cancel()
                    await self.q.put(LiveEvent("interrupted"))
            self._utterance.extend(pcm)
            return
        if not self._speaking:
            return
        self._utterance.extend(pcm)
        self._quiet_s += dur
        if self._quiet_s >= self.silence_s:
            self._speaking = False
            await self.q.put(LiveEvent("activity", active=False))
            audio = bytes(self._utterance)
            self._utterance = bytearray()
            self._turn = asyncio.create_task(self._turn_from_audio(audio, self._utterance_rate or rate))

    async def _turn_from_audio(self, pcm: bytes, rate: int) -> None:
        try:
            text = clean_transcript(await make_stt(self._stt_spec, self._config).transcribe(pcm, rate))
        except Exception as exc:
            await self.q.put(LiveEvent("error", text=f"local speech recognition failed: {exc}"))
            await self.q.put(LiveEvent("turn_complete"))
            return
        if not text:
            return
        await self.q.put(LiveEvent("transcript_in", text=text, final=True))
        await self._chat_turn(text)

    async def send_text(self, text: str) -> None:
        await self.q.put(LiveEvent("transcript_in", text=text, final=True))
        if self._turn is not None and not self._turn.done():
            self._turn.cancel()
        self._turn = asyncio.create_task(self._chat_turn(text))

    async def send_tool_result(self, call_id: str, name: str, result: dict) -> None:
        q = self._pending.pop(call_id, None)
        if q is not None:
            await q.put(result)

    def _user_message(self, text: str) -> dict[str, Any]:
        notes = "\n".join(self._pending_notes)
        self._pending_notes.clear()
        full = f"{text}\n{notes}" if notes else text
        frame = self._latest_frame
        if frame is None:
            return {"role": "user", "content": full}
        return {
            "role": "user",
            "content": [
                {"type": "text", "text": full},
                {"type": "image_url", "image_url": {"url": f"data:{frame.mime};base64,{frame.b64()}"}},
            ],
        }

    async def _post(self, payload: dict[str, Any]) -> dict[str, Any]:
        headers = {"Content-Type": "application/json"}
        if self._key:
            headers["Authorization"] = f"Bearer {self._key}"
        resp = await self._client.post(f"{self.base_url}/chat/completions", json=payload, headers=headers)
        if resp.status_code >= 400:
            raise ProviderError(f"local live model HTTP {resp.status_code} from {self.base_url}: {resp.text[:300]}")
        return resp.json()

    async def _chat_turn(self, text: str) -> None:
        try:
            _strip_old_images(self._history)
            self._history.append(self._user_message(text))
            for _ in range(MAX_TOOL_HOPS):
                payload: dict[str, Any] = {"model": self.model, "messages": self._history, "stream": False}
                if self._tools:
                    payload["tools"] = self._tools
                    payload["tool_choice"] = "auto"
                data = await self._post(payload)
                usage = data.get("usage") or {}
                if usage:
                    await self.q.put(
                        LiveEvent("usage", usage=Usage(in_text=int(usage.get("prompt_tokens") or 0), out_text=int(usage.get("completion_tokens") or 0)))
                    )
                message = (data.get("choices") or [{}])[0].get("message") or {}
                calls = message.get("tool_calls") or []
                content = message.get("content") or ""
                if not calls:
                    if content:
                        await self.q.put(LiveEvent("transcript_out", text=content))
                    self._history.append({"role": "assistant", "content": content})
                    break
                normalized: list[tuple[str, dict[str, Any]]] = []
                for call in calls:
                    self._calls += 1
                    normalized.append((call.get("id") or f"call_{self._calls}", call.get("function") or {}))
                assistant_calls = [
                    {"id": cid, "type": "function", "function": {"name": fn.get("name", ""), "arguments": fn.get("arguments") or "{}"}}
                    for cid, fn in normalized
                ]
                self._history.append({"role": "assistant", "content": content or "", "tool_calls": assistant_calls})
                for call_id, fn in normalized:
                    try:
                        args = json.loads(fn.get("arguments") or "{}")
                        if not isinstance(args, dict):
                            args = {"_raw": args}
                    except ValueError:
                        args = {"_raw": fn.get("arguments")}
                    result_q: asyncio.Queue = asyncio.Queue()
                    self._pending[call_id] = result_q
                    await self.q.put(LiveEvent("tool_call", call_id=call_id, name=fn.get("name", ""), args=args))
                    result = await result_q.get()
                    self._pending.pop(call_id, None)
                    self._history.append(
                        {"role": "tool", "tool_call_id": call_id, "content": json.dumps(result)[:8000]}
                    )
            else:
                await self.q.put(LiveEvent("error", text="local live: too many tool rounds in one turn"))
            if len(self._history) > HISTORY_KEEP + 1:
                self._history = self._history[:1] + self._history[-HISTORY_KEEP:]
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            await self.q.put(LiveEvent("error", text=str(exc)))
        finally:
            await self.q.put(LiveEvent("turn_complete"))

    async def events(self) -> AsyncIterator[LiveEvent]:
        while True:
            ev = await self.q.get()
            yield ev
            if ev.kind == "closed":
                return

    async def close(self) -> None:
        if self._turn is not None and not self._turn.done():
            self._turn.cancel()
        await self._client.aclose()
        await self.q.put(LiveEvent("closed"))


def _local_stt_spec(config) -> str:
    """The configured STT spec when it stays on this Mac, else the local default."""
    spec = getattr(config, "stt", "") or ""
    if is_local(spec) or split_spec(spec)[0] == LOCAL_VENDOR:
        return spec
    return LOCAL_STT_FALLBACK


def create(model: str, config, vendor: str = "ollama", **kw) -> LocalLiveBackend:
    if not model:
        raise ProviderError("local live: no model named (spec like ollama:<model>)")
    try:
        base = config.base_url("ollama")
    except Exception:
        base = config.base_url_unchecked("ollama")
    key = config.api_key("ollama") or config.api_key("openai-compatible")
    return LocalLiveBackend(
        model,
        api_key=key,
        base_url=base or "http://localhost:11434/v1",
        config=config,
        stt_spec=_local_stt_spec(config),
        vendor=vendor,
        **kw,
    )
