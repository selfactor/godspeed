#!/usr/bin/env bash
# upstream-sync.sh — mechanically pull and merge walidboulanouar/freefall
# into this fork. See docs/upstream-sync.md.
#
# Modes:
#   --report                  fetch, print ahead/behind + incoming commits (default)
#   --ff                      fast-forward the current branch to upstream/main
#   --merge [--apply] [--push]
#                             merge upstream/main on a sync/upstream-* branch,
#                             run the test gate there, and only with --apply
#                             fast-forward the current branch to the result.
#                             --push additionally pushes the current branch to
#                             origin (never upstream).
#   --verify-remote           assert the upstream remote is fetch-only
#   --verify-docs             assert docs/upstream-sync.md covers the workflow
#   --self-test               conflict / failing-test / clean-apply / resolver
#                             scenarios in temp repos; asserts the current
#                             branch SHA is unchanged unless a merge applies
#   --help                    this text
#
# Env:
#   UPSTREAM_URL               default git@github.com:walidboulanouar/freefall.git
#   UPSTREAM_REMOTE            default upstream
#   UPSTREAM_SYNC_TEST_CMD     test gate for --merge (default: bash scripts/check.sh)
#   UPSTREAM_SYNC_RESOLVE_CMD  optional conflict resolver: a shell command run
#                              as `bash -c "$CMD" _ <conflicted files...>`; it
#                              must resolve those files in the working tree.
#
# Invariants: never pushes to upstream (its pushurl is pinned to /dev/null);
# the current branch is never moved by a conflicted or test-failing merge;
# mutating modes refuse a dirty tracked tree. No stash, reset, clean, or force.
#
# Exit codes: 0 ok · 1 verify failed · 2 usage/guard · 3 conflict (aborted,
# branch untouched) · 4 diverged (--ff refused) · 5 tests failed (not applied)
set -u

UPSTREAM_URL="${UPSTREAM_URL:-git@github.com:walidboulanouar/freefall.git}"
UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
TEST_CMD="${UPSTREAM_SYNC_TEST_CMD:-bash scripts/check.sh}"
RESOLVE_CMD="${UPSTREAM_SYNC_RESOLVE_CMD:-}"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
SCRIPT_PATH="$SCRIPT_DIR/$(basename -- "$0")"

fail() { printf 'upstream-sync: %s\n' "$1" >&2; exit "${2:-2}"; }
note() { printf 'upstream-sync: %s\n' "$*"; }

ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || fail "not inside a git work tree"
cd "$ROOT" || fail "cannot cd to $ROOT"

ensure_remote() {
  if ! git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1; then
    git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL" \
      || fail "cannot add remote $UPSTREAM_REMOTE ($UPSTREAM_URL)"
    note "added remote $UPSTREAM_REMOTE -> $UPSTREAM_URL"
  fi
  # Fail closed: pushes to upstream must never succeed by accident.
  git config "remote.$UPSTREAM_REMOTE.pushurl" /dev/null
}

fetch_upstream() {
  ensure_remote
  git fetch --quiet "$UPSTREAM_REMOTE" \
    || fail "fetch from $UPSTREAM_REMOTE failed" 2
  git rev-parse --verify --quiet "refs/remotes/$UPSTREAM_REMOTE/main" >/dev/null \
    || fail "no $UPSTREAM_REMOTE/main ref after fetch (upstream default branch changed?)" 2
}

ahead_behind() {
  AHEAD=$(git rev-list --count "$UPSTREAM_REMOTE/main..HEAD")
  BEHIND=$(git rev-list --count "HEAD..$UPSTREAM_REMOTE/main")
}

require_clean_tracked() {
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    fail "tracked working tree is dirty; commit or stash-free resolve first (untracked files are OK)" 2
  fi
}

current_branch() {
  git branch --show-current
}

print_report() {
  ahead_behind
  echo "upstream-sync report"
  echo "  remote:      $UPSTREAM_REMOTE ($(git remote get-url "$UPSTREAM_REMOTE"))"
  echo "  pushurl:     $(git remote get-url --push "$UPSTREAM_REMOTE") (disabled)"
  echo "  branch:      $(current_branch || echo detached)"
  echo "  HEAD:        $(git rev-parse --short HEAD)"
  echo "  upstream:    $(git rev-parse --short "$UPSTREAM_REMOTE/main")"
  echo "  ahead:       $AHEAD (local only)"
  echo "  behind:      $BEHIND (upstream only)"
  if [ "$BEHIND" -gt 0 ]; then
    echo "incoming commits:"
    git log --oneline --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M' "HEAD..$UPSTREAM_REMOTE/main"
    echo "diffstat:"
    git diff --stat "HEAD..$UPSTREAM_REMOTE/main" | tail -5
  fi
  if [ "$AHEAD" -gt 0 ]; then
    echo "local-only commits:"
    git log --oneline --format='  %h %ad %s' --date=format:'%Y-%m-%d %H:%M' "$UPSTREAM_REMOTE/main..HEAD"
  fi
  if [ "$AHEAD" -gt 0 ] && [ "$BEHIND" -gt 0 ]; then
    echo "diverged: use --merge (never --ff)"
  elif [ "$BEHIND" -gt 0 ]; then
    echo "fast-forward available: --ff"
  elif [ "$BEHIND" -eq 0 ]; then
    echo "up to date with upstream"
  fi
}

verify_remote() {
  ensure_remote
  local fetch_url push_url rc=0
  fetch_url=$(git remote get-url "$UPSTREAM_REMOTE")
  push_url=$(git remote get-url --push "$UPSTREAM_REMOTE")
  echo "upstream fetch url: $fetch_url"
  echo "upstream push url:  $push_url"
  if [ "$fetch_url" != "$UPSTREAM_URL" ]; then
    echo "FAIL: fetch url != expected $UPSTREAM_URL" >&2; rc=1
  fi
  if [ "$push_url" != "/dev/null" ]; then
    echo "FAIL: push url is not disabled (expected /dev/null)" >&2; rc=1
  fi
  if [ "$rc" -eq 0 ]; then echo "verify-remote: OK (fetch-only upstream)"; fi
  return "$rc"
}

verify_docs() {
  local doc="$ROOT/docs/upstream-sync.md" rc=0 token
  if [ ! -f "$doc" ]; then
    echo "FAIL: docs/upstream-sync.md missing" >&2; return 1
  fi
  for token in "--report" "--ff" "--merge" "UPSTREAM_SYNC_RESOLVE_CMD" \
               "never push upstream" "origin"; do
    if ! grep -q -- "$token" "$doc"; then
      echo "FAIL: docs/upstream-sync.md does not mention $token" >&2; rc=1
    fi
  done
  if [ "$rc" -eq 0 ]; then echo "verify-docs: OK (docs/upstream-sync.md)"; fi
  return "$rc"
}

do_ff() {
  require_clean_tracked
  [ -n "$(current_branch)" ] || fail "detached HEAD; check out the branch to fast-forward" 2
  fetch_upstream
  ahead_behind
  if [ "$BEHIND" -eq 0 ]; then
    note "already up to date with $UPSTREAM_REMOTE/main (ahead $AHEAD, behind 0)"
    return 0
  fi
  if [ "$AHEAD" -gt 0 ]; then
    fail "diverged from $UPSTREAM_REMOTE/main (ahead $AHEAD, behind $BEHIND); use --merge instead of --ff" 4
  fi
  git merge --ff-only "$UPSTREAM_REMOTE/main" \
    || fail "fast-forward merge failed; branch untouched above the failure point" 2
  note "fast-forwarded $(current_branch) to $(git rev-parse --short HEAD)"
}

run_tests() {
  echo "upstream-sync: test gate: $TEST_CMD"
  bash -c "$TEST_CMD"
}

do_merge() {
  local apply=0 push=0 arg
  for arg in "$@"; do
    case "$arg" in
      --apply) apply=1 ;;
      --push) push=1 ;;
      *) fail "unknown --merge option: $arg" 2 ;;
    esac
  done
  if [ "$push" -eq 1 ] && [ "$apply" -eq 0 ]; then
    fail "--push requires --apply" 2
  fi
  require_clean_tracked
  local orig_branch orig_sha
  orig_branch=$(current_branch)
  [ -n "$orig_branch" ] || fail "detached HEAD; check out the branch to merge into" 2
  orig_sha=$(git rev-parse HEAD)
  fetch_upstream
  ahead_behind
  if [ "$BEHIND" -eq 0 ]; then
    note "nothing incoming from $UPSTREAM_REMOTE/main (ahead $AHEAD, behind 0)"
    return 0
  fi

  local stamp sync_branch
  stamp=$(date +%Y%m%d%H%M%S)
  sync_branch="sync/upstream-$stamp"
  git rev-parse --verify --quiet "refs/heads/$sync_branch" >/dev/null \
    && sync_branch="$sync_branch-$$"
  git checkout -b "$sync_branch" "$orig_sha" \
    || fail "cannot create sync branch $sync_branch" 2
  note "sync branch: $sync_branch (from $orig_branch)"

  if ! git merge --no-edit "$UPSTREAM_REMOTE/main" \
       -m "Merge $UPSTREAM_REMOTE/main: mechanical upstream sync"; then
    local conflicted
    conflicted=$(git diff --name-only --diff-filter=U)
    echo "upstream-sync: merge conflict in:" >&2
    printf '  %s\n' $conflicted >&2
    local resolved=0
    if [ -n "$RESOLVE_CMD" ]; then
      echo "upstream-sync: trying UPSTREAM_SYNC_RESOLVE_CMD" >&2
      # Word splitting of $conflicted is intentional: paths as separate args.
      if bash -c "$RESOLVE_CMD" upstream-sync-resolve $conflicted \
         && printf '%s\n' $conflicted | xargs git add --; then
        resolved=1
        if [ "$(git diff --name-only --diff-filter=U | wc -l | tr -d ' ')" != "0" ]; then
          resolved=0
        fi
        if [ "$resolved" -eq 1 ] && printf '%s\n' $conflicted \
             | xargs grep -l '^<<<<<<< ' >/dev/null 2>&1; then
          resolved=0
        fi
      fi
    fi
    if [ "$resolved" -eq 1 ]; then
      git commit --no-edit >/dev/null \
        || fail "cannot complete merge after resolver; aborting" 2
      note "conflicts resolved by UPSTREAM_SYNC_RESOLVE_CMD"
    else
      git merge --abort
      git checkout "$orig_branch"
      echo "upstream-sync: conflicted merge aborted; $orig_branch untouched at $orig_sha" >&2
      echo "upstream-sync: sync branch left at $sync_branch (delete with: git branch -d $sync_branch)" >&2
      return 3
    fi
  fi

  if ! run_tests; then
    git checkout "$orig_branch"
    echo "upstream-sync: test gate failed; merge NOT applied to $orig_branch" >&2
    echo "upstream-sync: result is on $sync_branch (inspect, fix, or delete with: git branch -d $sync_branch)" >&2
    return 5
  fi
  note "test gate passed on $sync_branch"

  if [ "$apply" -eq 0 ]; then
    echo "upstream-sync: not applied. Apply with: git checkout $orig_branch && git merge --ff-only $sync_branch"
    return 0
  fi
  git checkout "$orig_branch" || fail "cannot return to $orig_branch" 2
  git merge --ff-only "$sync_branch" \
    || fail "cannot fast-forward $orig_branch to $sync_branch (branch moved?); merge result preserved on $sync_branch" 2
  note "applied $sync_branch to $orig_branch ($(git rev-parse --short HEAD))"
  if [ "$push" -eq 1 ]; then
    git push origin "$orig_branch" \
      || fail "push to origin $orig_branch failed (local result preserved)" 2
    note "pushed $orig_branch to origin (upstream never pushed)"
  fi
  return 0
}

# --- self-test -------------------------------------------------------------
# Builds tiny local repos (a bare "upstream" and a work clone) and drives
# this script against them. Asserts: conflict and failing tests leave main
# untouched; clean merges apply; a resolver can complete a conflicted merge
# on the sync branch without touching main.

st_pass() { echo "self-test PASS: $1"; }
st_fail() { echo "self-test FAIL: $1" >&2; ST_FAILURES=$((ST_FAILURES + 1)); }

sim_sha() { git -C "$SIM_WORK" rev-parse HEAD; }
sim_branch() { git -C "$SIM_WORK" branch --show-current; }

make_sim() { # <dir> <conflict|clean>
  SIM_DIR=$1
  SIM_BARE="$SIM_DIR/upstream.git"
  SIM_WORK="$SIM_DIR/work"
  mkdir -p "$SIM_WORK"
  git init --bare -q -b main "$SIM_BARE"
  (
    cd "$SIM_WORK" || exit 99
    git init -q -b main .
    git config user.email selftest@example.invalid
    git config user.name "upstream-sync self-test"
    printf 'base\n' > file.txt
    git add file.txt
    git commit -qm base
    git remote add upstream "$SIM_BARE"
    git push -q upstream main:main
    if [ "$2" = conflict ]; then
      printf 'local\n' > file.txt
    else
      printf 'local\n' > local.txt
    fi
    git add -A
    git commit -qm local
  ) || return 99
  (
    cd "$SIM_DIR" || exit 99
    git clone -q "$SIM_BARE" upstream-work
    cd upstream-work || exit 99
    git config user.email selftest@example.invalid
    git config user.name "upstream-sync self-test"
    if [ "$2" = conflict ]; then
      printf 'upstream\n' > file.txt
    else
      printf 'upstream\n' > upstream.txt
    fi
    git add -A
    git commit -qm upstream
    git push -q origin main:main
  ) || return 99
  SIM_SHA=$(sim_sha)
}

run_sim_merge() { # <test-cmd> <resolver-or-empty> <args...>
  local test_cmd=$1 resolver=$2
  shift 2
  if [ -n "$resolver" ]; then
    ( cd "$SIM_WORK" || exit 99
      UPSTREAM_URL="$SIM_BARE" UPSTREAM_SYNC_TEST_CMD="$test_cmd" \
      UPSTREAM_SYNC_RESOLVE_CMD="$resolver" \
      bash "$SCRIPT_PATH" --merge "$@" )
  else
    ( cd "$SIM_WORK" || exit 99
      UPSTREAM_URL="$SIM_BARE" UPSTREAM_SYNC_TEST_CMD="$test_cmd" \
      bash "$SCRIPT_PATH" --merge "$@" )
  fi
}

check_main_untouched() { # <label>
  if [ "$(sim_sha)" = "$SIM_SHA" ] && [ "$(sim_branch)" = main ]; then
    st_pass "$1: main unchanged"
  else
    st_fail "$1: main moved or wrong branch (sha=$(sim_sha) branch=$(sim_branch), want $SIM_SHA on main)"
  fi
  if git -C "$SIM_WORK" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1; then
    st_fail "$1: merge still in progress"
  fi
}

self_test() {
  ST_FAILURES=0
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/upstream-sync-selftest.XXXXXX") \
    || fail "mktemp failed" 2
  echo "self-test workdir: $tmp"

  # Conflict: exit 3, main untouched.
  make_sim "$tmp/conflict" conflict || st_fail "setup conflict"
  run_sim_merge true "" >/dev/null 2>&1; local rc=$?
  [ "$rc" -eq 3 ] && st_pass "conflict: exit 3" || st_fail "conflict: exit $rc, want 3"
  check_main_untouched "conflict"

  # Clean merge, failing test gate: exit 5, main untouched.
  make_sim "$tmp/failing" clean || st_fail "setup failing"
  run_sim_merge false "" --apply >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 5 ] && st_pass "failing-tests: exit 5" || st_fail "failing-tests: exit $rc, want 5"
  check_main_untouched "failing-tests"

  # Clean merge, passing gate, --apply: main fast-forwards, both sides present.
  make_sim "$tmp/clean" clean || st_fail "setup clean"
  git -C "$SIM_WORK" remote remove upstream
  ( cd "$SIM_WORK" || exit 99
    UPSTREAM_URL="$SIM_BARE" bash "$SCRIPT_PATH" --verify-remote >/dev/null 2>&1 )
  rc=$?
  [ "$rc" -eq 0 ] && st_pass "verify-remote: auto-adds fetch-only remote" \
    || st_fail "verify-remote after remote remove: exit $rc"
  run_sim_merge true "" --apply >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ] && st_pass "clean-apply: exit 0" || st_fail "clean-apply: exit $rc"
  if [ "$(sim_branch)" = main ] && [ "$(sim_sha)" != "$SIM_SHA" ] \
     && [ -f "$SIM_WORK/local.txt" ] && [ -f "$SIM_WORK/upstream.txt" ]; then
    st_pass "clean-apply: main moved with both changes"
  else
    st_fail "clean-apply: main=$(sim_branch) $(sim_sha)"
  fi

  # Resolver completes a conflicted merge on the sync branch; main untouched.
  make_sim "$tmp/resolver" conflict || st_fail "setup resolver"
  run_sim_merge true 'for f in "$@"; do printf "resolved\n" > "$f"; done' \
    >/dev/null 2>&1; rc=$?
  [ "$rc" -eq 0 ] && st_pass "resolver: exit 0" || st_fail "resolver: exit $rc"
  if [ "$(git -C "$SIM_WORK" rev-parse refs/heads/main)" = "$SIM_SHA" ] \
     && [ "$(cat "$SIM_WORK/file.txt")" = resolved ]; then
    st_pass "resolver: merge completed off-main with resolved content"
  else
    st_fail "resolver: main=$(git -C "$SIM_WORK" rev-parse refs/heads/main) file=$(cat "$SIM_WORK/file.txt" 2>/dev/null)"
  fi

  if [ "$ST_FAILURES" -eq 0 ]; then
    find "$tmp" -depth -delete 2>/dev/null || echo "self-test: temp dir left at $tmp"
    echo "self-test: ALL PASS"
    return 0
  fi
  echo "self-test: $ST_FAILURES failure(s); temp dir kept at $tmp" >&2
  return 1
}

usage() {
  grep '^#' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//' | head -45
}

case "${1:---report}" in
  --report) fetch_upstream; print_report ;;
  --ff) do_ff ;;
  --merge) shift; do_merge "$@" ;;
  --verify-remote) verify_remote ;;
  --verify-docs) verify_docs ;;
  --self-test) self_test ;;
  --help | -h) usage ;;
  *) echo "unknown mode: $1" >&2; usage >&2; exit 2 ;;
esac
