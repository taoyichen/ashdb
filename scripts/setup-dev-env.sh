#!/bin/sh
# Reconstruct the development environment declaratively (2026-08). Run once on
# a fresh machine / after a reinstall:
#
#   scripts/setup-dev-env.sh
#
# Idempotent: safe to re-run. It installs the dev tools from the Brewfile
# and reports the Rust toolchain. It does NOT touch the
# shipped crate (zero-dependency): these are dev-environment tools only.
set -eu
cd "$(dirname "$0")/.."

echo "== dev tools (Homebrew Bundle)"
if command -v brew >/dev/null 2>&1; then
    brew bundle --file=Brewfile
else
    echo "  Homebrew not found. Install it (https://brew.sh) then re-run, or"
    echo "  install the Brewfile contents by hand: shellcheck, coreutils."
fi

echo "== git remote"
if git remote get-url origin >/dev/null 2>&1; then
    echo "  origin = $(git remote get-url origin)"
else
    echo "  no 'origin' remote configured. To enable auto-sync:"
    echo "    git remote add origin git@github.com:taoyichen/ashdb.git"
fi

echo "== rust toolchain"
if command -v cargo >/dev/null 2>&1; then
    echo "  $(cargo --version)"
else
    echo "  cargo not found — install rustup (https://rustup.rs)."
fi

echo "== container runtime (linux-test / torture-swarm / gb-validate)"
if [ -S "${HOME}/.orbstack/run/docker.sock" ] || command -v docker >/dev/null 2>&1; then
    echo "  docker/OrbStack present"
else
    echo "  no docker/OrbStack — the container gates will not run on this host."
fi

echo "setup-dev-env.sh: done"
