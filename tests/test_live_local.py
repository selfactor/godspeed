"""Local Live backend: offline tests (mock HTTP transport, stub speech model)."""

import array
import asyncio
import json
import math
from io import BytesIO

import httpx
import pytest
from PIL import Image

from freefall.config import Config
from freefall.live import is_local_live, make_backend
from freefall.live import local as local_mod
from freefall.live.agent import TOOLS
from freefall.live.local import LocalLiveBackend, _local_stt_spec, create
from freefall.providers.base import ProviderError
from freefall.types import Frame

MODEL = "Qwen4-35B-A3B-4bit:vision-2"


def tone(seconds, amp=0.3, rate=24000):
    a = array.array(
        "h", (int(amp * 32767 * math.sin(2 * math.pi * 220 * i / rate)) for i in range(int(seconds * rate)))
    )
    return a.tobytes()


def silence(seconds, rate=24000):
    return b"\0" * (int(seconds * rate) * 2)


def frame():
    b = BytesIO()
    Image.new("RGB", (8, 8), "red").save(b, "JPEG")
    return Frame(jpeg=b.getvalue(), width=8, height=8, t=0.0)


def config(stt="whisper:turbo"):
    cfg = Config()
    cfg.base_urls["ollama"] = "http://localtest/v1"
    cfg.stt = stt
    return cfg


class StubSTT:
    def __init__(self, text):
        self.text = text

    async def transcribe(self, pcm, rate):
        return self.text


def scripted(posts, *messages):
    """A transport answering each POST with the next scripted message."""
    replies = list(messages)

    async def handler(request: httpx.Request) -> httpx.Response:
        posts.append((request, json.loads(request.content)))
        return httpx.Response(
            200,
            json={"choices": [{"message": replies.pop(0)}], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
        )

    return httpx.MockTransport(handler)


async def run_turn(backend, feed):
    """Feed input, answer every tool call ok, return the events up to close."""
    events = []

    async def consume():
        async for ev in backend.events():
            events.append(ev)
            if ev.kind == "tool_call":
                await backend.send_tool_result(ev.call_id, ev.name, {"ok": True})

    task = asyncio.create_task(consume())
    await feed()
    for _ in range(200):
        await asyncio.sleep(0.01)
        if any(e.kind == "turn_complete" for e in events):
            break
    await backend.close()
    await asyncio.wait_for(task, 5)
    return events


def test_registry_builds_the_local_backend_and_keeps_the_profile_suffix():
    for vendor in ("ollama", "local"):
        backend = make_backend(f"{vendor}:{MODEL}", config(), silence_ms=300)
        assert isinstance(backend, LocalLiveBackend)
        assert backend.name == f"{vendor}:{MODEL}"
        assert backend.model == MODEL
        assert backend.base_url == "http://localtest/v1"
        assert backend.silence_s == 0.3
        asyncio.run(backend.close())
    assert is_local_live(f"ollama:{MODEL}") and is_local_live("local:x")
    assert not is_local_live("gemini-live:gemini-live-1") and not is_local_live(None)


def test_no_model_is_an_error():
    with pytest.raises(ProviderError):
        create("", config())


def test_speech_recognition_never_leaves_the_machine():
    assert _local_stt_spec(config("openai:gpt-4o-mini-transcribe")) == "whisper:turbo"
    assert _local_stt_spec(config("whisper:turbo")) == "whisper:turbo"
    assert _local_stt_spec(config("parakeet:v3")) == "parakeet:v3"


def test_spoken_turn_runs_the_tool_loop(monkeypatch):
    monkeypatch.setattr(local_mod, "make_stt", lambda spec, cfg: StubSTT("press escape then 7"))
    posts = []
    call = {"id": "call_1", "type": "function", "function": {"name": "act", "arguments": '{"lines": ["key escape"]}'}}
    transport = scripted(
        posts, {"role": "assistant", "content": "", "tool_calls": [call]}, {"role": "assistant", "content": "Done."}
    )

    async def go():
        backend = create(MODEL, config(), silence_ms=300, transport=transport)
        await backend.connect("You are Freefall.", TOOLS)
        assert await backend.send_frame(frame(), note="screen 1")

        async def feed():
            await backend.send_audio(tone(0.2), 24000)
            for _ in range(5):
                await backend.send_audio(silence(0.1), 24000)

        return await run_turn(backend, feed)

    events = asyncio.run(go())
    kinds = [e.kind for e in events]
    assert kinds == [
        "activity",
        "activity",
        "transcript_in",
        "usage",
        "tool_call",
        "usage",
        "transcript_out",
        "turn_complete",
        "closed",
    ]
    tool = next(e for e in events if e.kind == "tool_call")
    assert (tool.name, tool.args) == ("act", {"lines": ["key escape"]})
    assert next(e for e in events if e.kind == "transcript_out").text == "Done."

    assert len(posts) == 2
    request, first = posts[0]
    assert request.url == "http://localtest/v1/chat/completions"
    assert first["model"] == MODEL and first["tool_choice"] == "auto"
    assert {t["function"]["name"] for t in first["tools"]} == {t.name for t in TOOLS}
    user = first["messages"][-1]["content"]
    assert user[0] == {"type": "text", "text": "press escape then 7\nscreen 1"}
    assert user[1]["image_url"]["url"].startswith("data:image/jpeg;base64,")
    second = posts[1][1]["messages"]
    assert [m["role"] for m in second] == ["system", "user", "assistant", "tool"]
    assert second[-1] == {"role": "tool", "tool_call_id": "call_1", "content": '{"ok": true}'}


def test_typed_turn_sends_the_key_and_names_calls_without_ids():
    posts = []
    call = {"function": {"name": "say", "arguments": "not json"}}
    transport = scripted(
        posts, {"role": "assistant", "content": None, "tool_calls": [call]}, {"role": "assistant", "content": "ok"}
    )

    async def go():
        backend = LocalLiveBackend(MODEL, api_key="k", base_url="http://localtest/v1/", transport=transport)
        await backend.connect("sys", TOOLS)
        return await run_turn(backend, lambda: backend.send_text("hello"))

    events = asyncio.run(go())
    tool = next(e for e in events if e.kind == "tool_call")
    assert tool.call_id == "call_1" and tool.args == {"_raw": "not json"}
    assert posts[0][0].headers["authorization"] == "Bearer k"
    assert posts[0][1]["messages"][-1] == {"role": "user", "content": "hello"}
    assert posts[1][1]["messages"][-1]["tool_call_id"] == "call_1"


def test_only_the_newest_frame_is_sent():
    posts = []
    transport = scripted(posts, {"role": "assistant", "content": "one"}, {"role": "assistant", "content": "two"})

    async def go():
        backend = LocalLiveBackend(MODEL, base_url="http://localtest/v1", transport=transport)
        await backend.connect("sys", [])
        await backend.send_frame(frame())
        await backend.send_text("first")
        await backend._turn
        await backend.send_text("second")
        await backend._turn
        await backend.close()

    asyncio.run(go())
    assert "tools" not in posts[0][1]
    assert "authorization" not in posts[0][0].headers
    messages = posts[1][1]["messages"]
    assert messages[1]["content"][1] == {"type": "text", "text": "[previous frame omitted]"}
    assert messages[-1]["content"][1]["type"] == "image_url"


def test_server_error_is_reported_and_the_turn_ends():
    transport = httpx.MockTransport(lambda request: httpx.Response(404, text="Model 'x' not found"))

    async def go():
        backend = LocalLiveBackend("x", base_url="http://localtest/v1", transport=transport)
        await backend.connect("sys", TOOLS)
        return await run_turn(backend, lambda: backend.send_text("hi"))

    events = asyncio.run(go())
    error = next(e for e in events if e.kind == "error")
    assert "HTTP 404" in error.text and "not found" in error.text
    assert [e.kind for e in events][-2:] == ["turn_complete", "closed"]


def test_local_live_starts_while_a_speech_model_keeps_the_voice_on_the_mac():
    """A cloud Live model is refused with a local speech model in use; the
    local backend is not, since the audio is transcribed on this Mac."""
    from freefall.server.session import Session

    class WS:
        def __init__(self):
            self.sent = []

        async def send(self, msg):
            self.sent.append(json.loads(msg))

    async def run():
        ws = WS()
        cfg = config("whisper:small")
        cfg.live_provider = f"ollama:{MODEL}"
        s = Session(cfg, ws=ws)
        await s.live_start()
        assert s.live is not None and s.live.backend.name == f"ollama:{MODEL}"
        await s.live_stop()
        return ws.sent

    states = [e["data"] for e in asyncio.run(run()) if e["type"] == "live.state"]
    assert states[0]["on"] is True and states[0]["provider"] == f"ollama:{MODEL}"


def test_local_live_grounds_with_the_local_model_not_the_hosted_grounder():
    from freefall.server.session import Session

    class WS:
        async def send(self, msg):
            pass

    async def run(grounder):
        cfg = config("whisper:small")
        cfg.live_provider = f"ollama:{MODEL}"
        cfg.grounder = grounder
        cfg.base_urls["ollama"] = "http://127.0.0.1:9/v1"  # a provider needs a loopback or https URL
        s = Session(cfg, ws=WS())
        await s.live_start()
        g = s.live.resolver.grounder
        await s.live_stop()
        return g.name if g else None

    assert asyncio.run(run("gemini-computer-use:gemini-3.5-flash-lite")) == f"ollama:{MODEL}"
    assert asyncio.run(run("ollama:other-vision")) == "ollama:other-vision"
    assert asyncio.run(run("")) is None
