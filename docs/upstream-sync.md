# Upstream sync: pulling freefall into godspeed mechanically

godspeed is a rebrand fork of [walidboulanouar/freefall](https://github.com/walidboulanouar/freefall).
Upstream moves fast — six commits landed in the first day after the fork
point — so incorporation is routine work, not an event. The mechanism is
`scripts/upstream-sync.sh`: it fetches upstream, merges what merges cleanly,
gates the result on the test suite, and leaves `main` untouched whenever a
merge conflicts or tests fail.

## Setup (once per clone)

The script configures the remote itself on first use. To do it by hand:

```bash
git remote add upstream git@github.com:walidboulanouar/freefall.git
git config remote.upstream.pushurl /dev/null   # fail closed: never push upstream
```

The push URL pin matters: with it, an accidental `git push upstream` fails
instead of publishing fork commits to the upstream repo. This mechanism will
never push upstream; pushes go to `origin` (the godspeed fork) only, and only
with an explicit `--push`.

Verify the setup any time:

```bash
bash scripts/upstream-sync.sh --verify-remote
```

## Daily workflow

```bash
bash scripts/upstream-sync.sh --report   # default mode; fetch + ahead/behind + incoming commits
bash scripts/upstream-sync.sh --ff       # fast-forward the current branch (usually main)
bash scripts/upstream-sync.sh --merge --apply --push
```

- `--report` changes nothing in the working tree. It prints the ahead/behind
  counts, the incoming commits with dates, a diffstat tail, and the local-only
  commits when the fork has diverged.
- `--ff` fast-forwards the current branch to `upstream/main`. It refuses when
  the branch has diverged (exit 4) — use `--merge` there. Run it on `main` for
  the normal daily pull.
- `--merge` merges `upstream/main` on a throwaway `sync/upstream-<timestamp>`
  branch, then runs the test gate (`bash scripts/check.sh`, overridable with
  `UPSTREAM_SYNC_TEST_CMD`) on that branch.
  - Conflict → the merge is aborted, the sync branch is left for inspection,
    and the current branch is untouched (exit 3).
  - Tests fail → the result stays on the sync branch and is not applied
    (exit 5).
  - Clean + green → with `--apply`, the current branch fast-forwards to the
    sync result; `--push` then pushes that branch to origin. Without
    `--apply`, nothing moves and the command prints how to apply it by hand.

Mutating modes refuse a dirty tracked tree (untracked files are fine and are
never touched by the script). The script never uses stash, reset, clean, or
force pushes.

## Exit codes

| Code | Meaning |
|------|---------|
| 0 | OK (reported, fast-forwarded, merged, applied, or verified) |
| 1 | A `--verify-*` check failed |
| 2 | Usage or guard refusal (dirty tree, detached HEAD, fetch failed) |
| 3 | Merge conflicted; aborted, current branch untouched |
| 4 | `--ff` refused because the branch diverged; use `--merge` |
| 5 | Test gate failed; merge result left on the sync branch, not applied |

## Conflicts and the resolver hook

When the rebrand starts renaming strings and files that upstream keeps
editing, mechanical merges will conflict on purpose-built hunks. The escape
hatch is `UPSTREAM_SYNC_RESOLVE_CMD`: when set, the script runs it as
`bash -c "$UPSTREAM_SYNC_RESOLVE_CMD" _ <conflicted files...>` and, if it
exits 0, leaves no unmerged paths, and leaves no conflict markers, completes
the merge with the resolved contents. Otherwise it aborts exactly as if no
resolver were set.

Example shape for a rename-aware resolver (to be written when the rebrand
rename map exists):

```bash
UPSTREAM_SYNC_RESOLVE_CMD='for f in "$@"; do scripts/rebrand-apply.sh "$f"; done' \
  bash scripts/upstream-sync.sh --merge --apply
```

Until a resolver exists, conflicted syncs stop at exit 3 with the conflicted
file list printed — resolve them by hand on the sync branch, commit, run
`bash scripts/check.sh`, then fast-forward the target branch onto it (the
script `--merge` output prints the exact commands). Never resolve by blindly
taking ours or theirs across the whole tree.

## Self-test

```bash
bash scripts/upstream-sync.sh --self-test
```

Builds tiny local git repos and proves the invariants: a conflicted merge
exits 3 with `main` unchanged, a failing test gate exits 5 with `main`
unchanged, a clean merge applies, and a resolver completes a conflict off
`main`. The same self-test runs as part of the offline gate checks in
`scripts/ci/test_tools.sh`.
