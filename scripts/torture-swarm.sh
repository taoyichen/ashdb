#!/bin/sh
# Distributed torture test in OrbStack/Docker: N writer containers commit to
# ONE shared ext4 volume while a killer SIGKILLs them at random and a gc
# container aggressively recycles old versions (2s grace). Verdict: every
# commit a writer saw acknowledged must still be readable at the end, WITH
# the exact bytes it acknowledged (key presence alone cannot catch the
# aliasing / wrong-bytes-under-right-key class — audit finding F33).
#
# Every 8th key carries a >=256KB value staged through the vlog substrate,
# so SIGKILL + concurrent gc exercise staging, external descriptors and
# consolidation — not just inline L0 commits (audit finding F22).
#
# The binary is built HERE from the current HEAD and its embedded commit is
# asserted inside every container (audit finding F24: this script used to
# torture whatever stale binary the shared volume held).
#
#   N_WRITERS=4 DURATION=60 ./scripts/torture-swarm.sh
set -eu

if [ -z "${DOCKER_HOST:-}" ] && [ -S "${HOME}/.orbstack/run/docker.sock" ]; then
    export DOCKER_HOST="unix://${HOME}/.orbstack/run/docker.sock"
fi
cd "$(dirname "$0")/.."

N_WRITERS="${N_WRITERS:-4}"
DURATION="${DURATION:-60}"
IMG=rust:1-slim
COMMIT="$(git rev-parse HEAD)"
BIG_EVERY=8
BIG_PAD=262144 # 256KB of 'x' after the "wW-N:" prefix -> external value

echo "== build linux release binaries from HEAD ${COMMIT}"
BUILD_LOG=$(mktemp)
if ! docker run --rm -v "${PWD}":/src:ro -v ashdb-target:/target \
    -v ashdb-cargo:/usr/local/cargo/registry \
    -e CARGO_TARGET_DIR=/target -e ASHDB_BUILD_COMMIT="${COMMIT}" \
    -w /src "${IMG}" cargo build --locked --release >"${BUILD_LOG}" 2>&1; then
    echo "BUILD FAILED:"
    tail -30 "${BUILD_LOG}"
    rm -f "${BUILD_LOG}"
    exit 1
fi
rm -f "${BUILD_LOG}"

# Container bodies are LITERAL TEXT, so they are written as quoted heredocs.
# `<<'EOF'` says "expand nothing" unambiguously, both to a reader and to
# the linter, where a single-quoted string had to say it in a comment and
# then silence SC2016.  Host values reach the container as
# ENVIRONMENT, never spliced into the code: every `docker run` below passes
# what its body reads.  Data travels as data.
FRESHNESS=$(
    cat <<'CONTAINER_BODY'
GOT=$(/target/release/ashdb version)
if [ "$GOT" != "ashdb $EXPECTED_COMMIT" ]; then
    echo "STALE BINARY: $GOT != ashdb $EXPECTED_COMMIT" >&2
    exit 97
fi
CONTAINER_BODY
)

docker volume create ashdb-shared >/dev/null
docker run --rm -v ashdb-shared:/shared "${IMG}" \
    sh -c 'rm -rf /shared/db /shared/acked && mkdir -p /shared/acked'

# Writer: sequential keys; append to the ack log ONLY after the commit is
# acknowledged. On restart, resume after the last acked key — re-committing
# an already-committed key is an idempotent upsert. Values are derivable
# from the key alone so the verdict can verify bytes, not just presence.
WRITER_PREAMBLE=$(
    cat <<'CONTAINER_BODY'
W=$1
CONTAINER_BODY
)
WRITER_LOOP=$(
    cat <<'CONTAINER_BODY'
LOG=/shared/acked/w$W.log
touch "$LOG"
SEQ=$(wc -l < "$LOG")
while :; do
    NEXT=$((SEQ+1))
    if [ $((NEXT % BIG_EVERY)) -eq 0 ]; then
        OK=0
        { printf "w%s-%s:" "$W" "$NEXT"; head -c "$BIG_PAD" /dev/zero | tr "\0" x; } \
            | /target/release/ashdb -d /shared/db put "w$W-$NEXT" - >/dev/null 2>&1 && OK=1
    else
        OK=0
        /target/release/ashdb -d /shared/db put "w$W-$NEXT" "v$NEXT" >/dev/null 2>&1 && OK=1
    fi
    if [ "$OK" = 1 ]; then
        echo "w$W-$NEXT" >> "$LOG"
        SEQ=$NEXT
    fi
done
CONTAINER_BODY
)
# Composed from three literal pieces, not spliced through a placeholder.
# The first draft used ${WRITER/.../...}, which is a bashism this file's
# `#!/bin/sh` does not promise -- shellcheck said so as SC3060, and it was
# right: joining strings needs no parameter-substitution feature at all.
WRITER="${WRITER_PREAMBLE}
${FRESHNESS}
${WRITER_LOOP}"

W=1
while [ "${W}" -le "${N_WRITERS}" ]; do
    docker rm -f "ashdb-w${W}" >/dev/null 2>&1 || true
    docker run -d --name "ashdb-w${W}" -e EXPECTED_COMMIT="${COMMIT}" \
        -e BIG_EVERY="${BIG_EVERY}" -e BIG_PAD="${BIG_PAD}" \
        -v ashdb-target:/target:ro -v ashdb-shared:/shared \
        "${IMG}" sh -c "${WRITER}" writer "${W}" >/dev/null
    W=$((W + 1))
done

docker rm -f ashdb-gc >/dev/null 2>&1 || true
docker run -d --name ashdb-gc -e EXPECTED_COMMIT="${COMMIT}" \
    -v ashdb-target:/target:ro -v ashdb-shared:/shared \
    "${IMG}" sh -c "${FRESHNESS}"'
while :; do
    /target/release/ashdb -d /shared/db gc --grace-seconds 2 --keep 2 >/dev/null 2>&1
    sleep 1
done' >/dev/null

echo "swarm up: ${N_WRITERS} writers + 1 gc; killing randomly for ${DURATION}s..."
END=$(($(date +%s) + DURATION))
KILLS=0
while [ "$(date +%s)" -lt "${END}" ]; do
    R=$(od -An -N2 -tu2 /dev/urandom | tr -d ' ')
    sleep "0.$(((R % 4) + 2))"
    V=$(((R % N_WRITERS) + 1))
    docker kill -s KILL "ashdb-w${V}" >/dev/null 2>&1 || true
    docker start "ashdb-w${V}" >/dev/null 2>&1 || true
    KILLS=$((KILLS + 1))
done
echo "delivered ${KILLS} SIGKILLs; tearing down..."

# A writer that exited 97 never wrote: that is a harness bug, fail loudly.
W=1
while [ "${W}" -le "${N_WRITERS}" ]; do
    STATUS=$(docker inspect -f '{{.State.ExitCode}} {{.State.Running}}' "ashdb-w${W}" 2>/dev/null || echo "gone")
    case "${STATUS}" in
        # Anything else -- a clean exit, a still-running container, or the
        # literal "gone" from a failed inspect -- is handled by the removal
        # below, so there is nothing to do here.
        "97 "*)
            echo "writer ${W} refused a stale binary — harness bug"
            exit 1
            ;;
        *) ;;
    esac
    docker rm -f "ashdb-w${W}" >/dev/null 2>&1 || true
    W=$((W + 1))
done
docker rm -f ashdb-gc >/dev/null 2>&1 || true

# The value oracle: every value is derivable from its key, so the verdict
# verifies BYTES, not just key presence.
AWK_ORACLE=$(
    cat <<'AWK_PROGRAM'

{
    key=$1; val=$2
    dash=index(key, "-")
    if (dash == 0 || substr(key, 1, 1) != "w") { print "ALIEN " key; next }
    n=substr(key, dash+1) + 0
    if (n % big_every == 0) {
        prefix=key ":"
        if (index(val, prefix) != 1 \
            || length(val) != length(prefix) + big_pad \
            || substr(val, length(val), 1) != "x") print "BADVAL " key
    } else if (val != "v" n) print "BADVAL " key
}
AWK_PROGRAM
)

docker run --rm -e EXPECTED_COMMIT="${COMMIT}" -e AWK_ORACLE="${AWK_ORACLE}" \
    -e BIG_EVERY="${BIG_EVERY}" -e BIG_PAD="${BIG_PAD}" \
    -v ashdb-target:/target:ro -v ashdb-shared:/shared "${IMG}" sh -c "${FRESHNESS}"'
    /target/release/ashdb -d /shared/db scan > /tmp/scan.txt || exit 1
    cut -f1 /tmp/scan.txt | sort > /tmp/present.txt
    cat /shared/acked/*.log | sort -u > /tmp/acked.txt
    MISSING=$(comm -23 /tmp/acked.txt /tmp/present.txt | wc -l)
    awk -F"\t" -v big_every="$BIG_EVERY" -v big_pad="$BIG_PAD" \
        "$AWK_ORACLE" /tmp/scan.txt > /tmp/badlines
    BADVALUES=$(wc -l < /tmp/badlines)
    echo "acked commits: $(wc -l < /tmp/acked.txt), keys present: $(wc -l < /tmp/present.txt), missing: $MISSING, value mismatches: $BADVALUES"
    /target/release/ashdb -d /shared/db stats | head -5
    if [ "$MISSING" -eq 0 ] && [ "$BADVALUES" -eq 0 ]; then
        echo "=== SWARM TORTURE: OK — every acked commit readable with exact bytes ==="
    else
        echo "=== SWARM TORTURE: FAILED ==="
        comm -23 /tmp/acked.txt /tmp/present.txt | head -10
        head -10 /tmp/badlines
        exit 1
    fi'
