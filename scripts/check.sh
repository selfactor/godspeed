#!/usr/bin/env bash
# check.sh — the test gate for mechanical upstream syncs (and humans).
# Runs the repository Python test suite exactly as `make test-python` does.
# Extra arguments are passed through to make.
set -eu
cd "$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"
exec make test-python "$@"
