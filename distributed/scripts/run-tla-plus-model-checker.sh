#!/usr/bin/env bash
# Ad-hoc single-model TLC runner for interactive exploration.  The
# CAMPAIGN GATE is run-all-formal-models.sh (which carries the red/green
# assertion machinery and deliberately embeds its own TLC invocation so it
# stays self-contained); this script is a convenience wrapper only.
# Usage: run-tla-plus-model-checker.sh <ModuleName> [extra TLC args...]
# Exit code = TLC's exit code (0 = all invariants hold; 12 = safety
# violation; other nonzero = errors -- do not treat bare nonzero as RED).
set -euo pipefail

MODULE_NAME="${1:?usage: run-tla-plus-model-checker.sh <ModuleName> [tlc args]}"
shift

TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"
SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIRECTORY="${SCRIPT_DIRECTORY}/../formal-models/tla-plus"

# Parallelism and heap come from the quota, never from a literal here
# (the session contract section 5); the same file carries the read-back
# assertion that proves the limits took effect.
# shellcheck source=./tlc-resource-quota.sh
. "${SCRIPT_DIRECTORY}/tlc-resource-quota.sh"

# Depth-first mode accepts exactly one worker (tlaplus issue 548, pinned as
# a tool fact by selftest-tlc-resource-quota.sh), so a caller passing -dfid
# lowers its own request rather than being refused by TLC.
for extra_argument in "$@"; do
    if [[ "${extra_argument}" = "-dfid" ]]; then
        tlc_restrict_worker_count_to 1
    fi
done

# TLC writes states/ scratch next to the spec unless told otherwise; keep
# the repository clean by working in a disposable metadata directory.
METADATA_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/tlc-metadata-XXXXXX")"
# The transcript lives OUTSIDE the metadata directory: TLC's -cleanup
# empties that directory, and a transcript that vanishes would turn the
# quota assertion below into "no banner found" -- a false red.
TLC_OUTPUT_FILE="$(mktemp "${TMPDIR:-/tmp}/tlc-output-XXXXXX.log")"
trap 'rm -rf "$METADATA_DIRECTORY" "$TLC_OUTPUT_FILE"' EXIT

# -deadlock: terminal quiescent states (all writes done, epochs exhausted)
# are legitimate in these models, so deadlock checking is off.
# CommunityModules-deps.jar is deliberately NOT on the classpath: it bundles
# stale tlc2 classes that shadow TLC 2.19's own (observed 2026-08-16:
# NoClassDefFoundError tlc2/value/impl/KSubsetValue). Add it back only for
# a model that genuinely imports a community module, and then via TLA_PATH,
# not the classpath.
# Deliberately NOT exec: the output has to be read back afterwards to
# prove the quota took effect.  tee preserves the live output this
# interactive wrapper exists for; PIPESTATUS preserves TLC's own exit code,
# which callers distinguish (12 = safety violation, not a generic error).
set +e
java -XX:+UseParallelGC "-Xmx${TLC_MAX_HEAP}" \
    -cp "${TOOLS_ROOT}/tla2tools.jar" \
    tlc2.TLC \
    -workers "${TLC_WORKER_COUNT}" \
    -deadlock \
    -metadir "${METADATA_DIRECTORY}" \
    -cleanup \
    "${MODELS_DIRECTORY}/${MODULE_NAME}" \
    "$@" 2>&1 | tee "${TLC_OUTPUT_FILE}"
TLC_EXIT_STATUS="${PIPESTATUS[0]}"
set -e

# The quota assertion's status is captured EXPLICITLY, using the same
# set +e / capture / set -e idiom this script already uses around java.
# Neither `... || exit 1` nor `if ! ...` would do: both run the function
# with set -e disabled inside it, which is invisible at the call site.
set +e
assert_tlc_honored_resource_quota "${TLC_OUTPUT_FILE}" "${MODULE_NAME}"
QUOTA_STATUS=$?
set -e
if [[ "${QUOTA_STATUS}" -ne 0 ]]; then
    exit 1
fi
exit "${TLC_EXIT_STATUS}"
