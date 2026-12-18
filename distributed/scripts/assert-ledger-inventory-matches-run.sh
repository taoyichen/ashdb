#!/usr/bin/env bash
# Gate: the ledger's check registry must equal the inventory of checks that
# ACTUALLY RAN in a full-suite log.
#
# Why (constitution R1, review r5[6]): the ledger's per-model fixture and
# probe registries drifted from the harness in both directions -- two
# fixtures carrying headline critical findings were missing, and a probe
# deleted a round earlier was still registered as live evidence.  The harness's own
# inventory pins compare against its own constants, so nothing tied the
# ledger to reality.  This does, and it derives the truth from a RUN
# (labels of checks that executed), never from regex archaeology over
# sources -- the spelling-set failure mode this repository keeps punishing.
#
# Usage: assert-ledger-inventory-matches-run.sh <full-suite-log> [--update]
#   default: diff and fail on drift (EVERY check, not a chosen subset)
#   --update: rewrite the ledger's generated block from the log
set -uo pipefail

LOG="${1:?usage: assert-ledger-inventory-matches-run.sh <full-suite-log> [--update]}"
MODE="${2:-check}"
SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LEDGER="${SCRIPT_DIRECTORY}/../VERIFICATION-LEDGER.md"
BEGIN_MARKER='<!-- BEGIN GENERATED CHECK REGISTRY -->'
END_MARKER='<!-- END GENERATED CHECK REGISTRY -->'

inventory_from_log() {
    # EVERY reported check counts.  Do NOT enumerate label shapes: the first
    # version matched exactly two of them (mutant, probe) and therefore
    # registered 59 of 94 checks while its own header claimed "checks that
    # ACTUALLY RAN" -- the twelve baselines were even named in its comment
    # and still went uncompared.  A hardcoded shape list is a spelling set,
    # the exact form R5 forbids; peer review of 4c27cdd caught it.
    grep -Eo '^(PASS|FAIL)  .+' "${LOG}" |
        sed -E 's/^(PASS|FAIL)  //' |
        sed -E 's/ \(.*//' |
        grep -vE 'ledger (check )?registry|ledger registry vs' |
        sort -u
}

if [[ ! -f "${LOG}" ]]; then
    echo "log not found: ${LOG}" >&2
    exit 1
fi
ACTUAL="$(inventory_from_log)"
if [[ -z "${ACTUAL}" ]]; then
    echo "no checks found in ${LOG} -- is it a full-suite log?" >&2
    exit 1
fi

if [[ "${MODE}" = "--update" ]]; then
    printf '%s\n' "${ACTUAL}" | python3 "${SCRIPT_DIRECTORY}/update-ledger-registry.py" \
        "${LEDGER}" "${BEGIN_MARKER}" "${END_MARKER}"
    exit $?
fi

# Read side: no shape filter either (the write side was generalized first
# and this half kept its own spelling set -- same defect, same file).
# Everything inside the block that is not a marker or a fence is an entry.
#
# The whole read is ONE awk program, carried in a quoted heredoc.  That is
# what removes the suppression this line used to carry: the filter was a
# single-quoted grep pattern whose end-of-line anchor and code-fence
# backticks read to shellcheck as expansions that would not expand (SC2016),
# and inside a quoted heredoc there is no shell quoting for them to be read
# against.  Two other things got better on the way, which is the usual sign
# the suppression was pointing at a real awkwardness rather than a false
# positive: the markers are now matched as LITERAL text with index() instead
# of being interpolated into an awk range pattern, so a metacharacter added
# to a marker one day cannot silently stop it matching; and a stray comment
# line inside the block now counts as an entry and reds the gate, where the
# old `^<!--` filter swallowed it.  Fail-closed, and it is what the sentence
# three lines up already claimed.
READ_REGISTRY_PROGRAM="$(
    cat <<'AWK'
index($0, begin) { inside = 1; next }
index($0, end)   { inside = 0; next }
inside && $0 != "" && substr($0, 1, 3) != "```" { print }
AWK
)"
RECORDED="$(awk -v begin="${BEGIN_MARKER}" -v end="${END_MARKER}" \
    "${READ_REGISTRY_PROGRAM}" "${LEDGER}" | sort -u)"
if [[ -z "${RECORDED}" ]]; then
    echo "FAIL  ledger has no generated check registry (run with --update)" >&2
    exit 1
fi
if [[ "${ACTUAL}" = "${RECORDED}" ]]; then
    echo "PASS  ledger check registry matches the run ($(wc -l <<<"${ACTUAL}" | tr -d ' ' || true) checks)"
    exit 0
fi
echo "FAIL  ledger check registry differs from the run:" >&2
diff <(echo "${RECORDED}") <(echo "${ACTUAL}") >&2 || true
exit 1
