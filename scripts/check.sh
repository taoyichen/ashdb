#!/bin/sh
# Local gate that matches the blocking GitHub Actions jobs:
# formatting and the test suite, including the release SIGKILL writer test.
set -eu
cd "$(dirname "$0")/.."

echo "== cargo fmt --check"
cargo fmt --check

echo "== cargo test"
cargo test

echo "== release SIGKILL writer test"
cargo test --release --test kill sigkill_live_writer_never_corrupts

echo "check.sh: green"
