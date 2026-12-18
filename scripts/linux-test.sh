#!/bin/sh
# Run the full ashdb test suite on Linux (real ext4 + Linux VFS semantics)
# inside OrbStack/Docker. Test databases live on a docker volume (ext4 in
# the Linux VM), NOT on the bridged mac filesystem. The container's exit
# status (cargo test + cargo build) propagates unfiltered — output is
# summarized on the host side only.
set -eu

if [ -z "${DOCKER_HOST:-}" ] && [ -S "${HOME}/.orbstack/run/docker.sock" ]; then
    export DOCKER_HOST="unix://${HOME}/.orbstack/run/docker.sock"
fi
cd "$(dirname "$0")/.."

docker volume create ashdb-target >/dev/null
docker volume create ashdb-scratch >/dev/null
docker volume create ashdb-cargo >/dev/null

OUTPUT_FILE=$(mktemp)
trap 'rm -f "$OUTPUT_FILE"' EXIT

if ! docker run --rm \
    -v "${PWD}":/src:ro \
    -v ashdb-target:/target \
    -v ashdb-scratch:/scratch \
    -v ashdb-cargo:/usr/local/cargo/registry \
    -e CARGO_TARGET_DIR=/target \
    -e ASHDB_BUILD_COMMIT="$(git rev-parse HEAD)" \
    -e TMPDIR=/scratch \
    -w /src \
    rust:1-slim \
    sh -ec 'cargo test --locked --release; cargo build --locked --release' \
    >"${OUTPUT_FILE}" 2>&1; then
    echo "linux-test.sh: FAILED — last 30 lines:" >&2
    tail -30 "${OUTPUT_FILE}" >&2
    exit 1
fi
grep -E "test result|Finished" "${OUTPUT_FILE}"
