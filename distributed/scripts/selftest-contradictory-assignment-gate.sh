#!/usr/bin/env bash
# Paired gate for assert-no-contradictory-assignments.py (R3: a checker
# never observed red does not exist).  Feeds it three synthetic modules:
#   1. a tuple-form contradiction        -> must be caught
#   2. a BARE `UNCHANGED x` contradiction -> must be caught (the spelling
#      the first version of the gate was blind to, review r4[3])
#   3. an UNCHANGED spelling the matcher cannot parse -> must be reported
#      as unparsed rather than silently skipped
# and one clean module that must pass.
set -uo pipefail
SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATE="${SCRIPT_DIRECTORY}/assert-no-contradictory-assignments.py"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/gate-selftest-XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
failures=0

expect() { # expect <label> <expected-exit> <file>
    local label="$1" expected="$2" file="$3"
    python3 "${GATE}" "${file}" >"${WORK}/out.txt" 2>&1
    local actual=$?
    if [[ "${actual}" -eq "${expected}" ]]; then
        echo "PASS  gate-selftest: ${label} (exit ${actual})"
    else
        echo "FAIL  gate-selftest: ${label} expected exit ${expected}, got ${actual}" >&2
        cat "${WORK}/out.txt" >&2
        failures=$((failures + 1))
    fi
}

cat >"${WORK}/TupleContradiction.tla" <<'MODULE'
---- MODULE TupleContradiction ----
VARIABLES alpha, beta
BadAction ==
    /\ alpha' = alpha + 1
    /\ UNCHANGED << alpha, beta >>
====
MODULE

cat >"${WORK}/BareContradiction.tla" <<'MODULE'
---- MODULE BareContradiction ----
VARIABLES alpha, beta
BadAction ==
    /\ alpha' = alpha + 1
    /\ beta' = beta
    /\ UNCHANGED alpha
====
MODULE

cat >"${WORK}/UnparsableUnchanged.tla" <<'MODULE'
---- MODULE UnparsableUnchanged ----
VARIABLES alpha
BadAction ==
    /\ alpha' = alpha + 1
    /\ UNCHANGED (alpha)
====
MODULE

cat >"${WORK}/Clean.tla" <<'MODULE'
---- MODULE Clean ----
VARIABLES alpha, beta
GoodAction ==
    /\ alpha' = alpha + 1
    /\ UNCHANGED << beta >>
====
MODULE

cat >"${WORK}/CommentPossessive.tla" <<'MODULE'
---- MODULE CommentPossessive ----
VARIABLES alpha, beta
(* The plan's manifest and the node's token are prose, not primed
   variables: a matcher that reads comments reports fifteen phantom
   findings (observed 2026-08-17, review r5[7]).                        *)
GoodAction ==
    \* the reader's lease stays put
    /\ alpha' = alpha + 1
    /\ UNCHANGED << beta >>
====
MODULE

expect "comment possessives are not primed variables" 0 "${WORK}/CommentPossessive.tla"
expect "tuple-form contradiction is caught" 1 "${WORK}/TupleContradiction.tla"
expect "bare-form contradiction is caught" 1 "${WORK}/BareContradiction.tla"
expect "unparsable UNCHANGED is reported" 1 "${WORK}/UnparsableUnchanged.tla"
expect "clean module passes" 0 "${WORK}/Clean.tla"

# [21] Case-count pin: gutting this self-test must not leave it exiting 0
# with a silent "PASS" upstream (review r5[21]).
EXPECTED_SELFTEST_CASES=5
actual_cases="$(grep -c '^expect ' "${BASH_SOURCE[0]}")"
if [[ "${actual_cases}" -ne "${EXPECTED_SELFTEST_CASES}" ]]; then
    echo "FAIL  gate-selftest: ${actual_cases} case(s) present, expected ${EXPECTED_SELFTEST_CASES}" >&2
    failures=$((failures + 1))
fi

[[ "${failures}" -eq 0 ]] || exit 1
