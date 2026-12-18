#!/bin/sh
# GB-scale real-data closed loop under the 16MB cgroup, in OrbStack/Docker:
# snapshot -> dedup re-snapshot -> full hash audit -> restore -> byte-compare.
# The compare runs in a separate wide-memory container because GNU diff -r
# itself OOMs at 16MB (documented pitfall).
#
#   scripts/gb-validate.sh <SOURCE_DIRECTORY>
set -eu

SOURCE="${1:?usage: gb-validate.sh <SOURCE_DIRECTORY>}"

if [ -z "${DOCKER_HOST:-}" ] && [ -S "${HOME}/.orbstack/run/docker.sock" ]; then
    export DOCKER_HOST="unix://${HOME}/.orbstack/run/docker.sock"
fi
cd "$(dirname "$0")/.."

COMMIT="$(git rev-parse HEAD)"
echo "== build linux release binaries from HEAD ${COMMIT}"
# No pipeline here: `| tail -1` under plain sh swallows the build's exit
# status (audit finding F09 — this script once validated stale binaries).
BUILD_LOG=$(mktemp)
if ! docker run --rm -v "${PWD}":/src:ro -v ashdb-target:/target \
    -v ashdb-cargo:/usr/local/cargo/registry \
    -e CARGO_TARGET_DIR=/target -e ASHDB_BUILD_COMMIT="${COMMIT}" \
    -w /src rust:1-slim \
    cargo build --locked --release >"${BUILD_LOG}" 2>&1; then
    echo "BUILD FAILED:"
    tail -30 "${BUILD_LOG}"
    rm -f "${BUILD_LOG}"
    exit 1
fi
tail -1 "${BUILD_LOG}"
rm -f "${BUILD_LOG}"

docker volume rm -f ashdb-gbtest >/dev/null 2>&1 || true
docker volume create ashdb-gbtest >/dev/null

echo "== closed loop at 16MB cgroup (source: ${SOURCE})"
docker run --rm -m 16m --memory-swap 16m -e MALLOC_ARENA_MAX=1 \
    -e EXPECTED_COMMIT="${COMMIT}" \
    -v ashdb-target:/target:ro \
    -v "${SOURCE}":/data:ro \
    -v ashdb-gbtest:/gb \
    rust:1-slim sh -c '
        set -e
        GOT=$(/target/release/ashdb version)
        if [ "$GOT" != "ashdb $EXPECTED_COMMIT" ]; then
            echo "STALE BINARY: $GOT != ashdb $EXPECTED_COMMIT" >&2
            exit 97
        fi
        C=/target/release/chronicle
        echo "-- snapshot"; START=$(date +%s)
        $C -d /gb/db snapshot /data -m "gb-validate" 2>/dev/null
        echo "   took $(( $(date +%s) - START ))s"
        echo "-- dedup re-snapshot"; START=$(date +%s)
        $C -d /gb/db snapshot /data -m "again" 2>/dev/null
        echo "   took $(( $(date +%s) - START ))s"
        echo "-- verify (full hash audit)"; START=$(date +%s)
        $C -d /gb/db verify
        echo "   took $(( $(date +%s) - START ))s"
        echo "-- restore"; START=$(date +%s)
        $C -d /gb/db restore latest /gb/restored
        echo "   took $(( $(date +%s) - START ))s"
        /target/release/ashdb -d /gb/db stats | grep -E "version|runs|bytes"'

echo "== byte-compare (wide-memory container; diff itself OOMs at 16MB)"
docker run --rm -m 256m \
    -v "${SOURCE}":/data:ro -v ashdb-gbtest:/gb \
    rust:1-slim sh -c '
        diff -r /data /gb/restored > /tmp/dd 2>&1 \
            && echo "restore: byte-identical with source" \
            || { echo "DIFFS FOUND:"; head -10 /tmp/dd; exit 1; }'

echo "gb-validate.sh: all green"
