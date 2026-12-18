#!/usr/bin/env bash
# Red observation for run-large-configurations.sh's verdict classifier.
#
# WHY IT EXISTS: that script has now had TWO defects with one root cause.
# `-dfid` changed TLC's search MODE, and every criterion the script derived
# from TLC's output in breadth-first mode had to be re-derived.  The change
# that introduced -dfid re-derived one of three: it added the depth-first
# banner assertion, but left behind the worker count (depth-first accepts
# exactly one, so no large run could start) and the completion banner
# (depth-first never prints it, so no large run could be credited PASS).
# Both were invisible because nothing ever drove the script into its own
# outcomes and checked what it concluded.  This does.
#
# The classifier is SOURCED from classify-bounded-run.sh, the same file the
# runner sources, so these cases exercise the shipped bytes by construction.
# It used to be reconstructed out of the runner with sed; that needed a guard
# to prove the extraction had worked, the guard was first keyed on text inside
# the criterion under test, and so the red observation below reported
# "extraction failed" instead of the misclassification it was meant to show.
# One shared file removes the extraction, the guard and the guard's defect at
# once.  Every verdict is the classifier's own output on a REAL TLC log.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"
WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/large-verdict-selftest-XXXXXX")"
trap 'rm -rf "$WORK_DIRECTORY"' EXIT

# shellcheck source=./classify-bounded-run.sh
if ! . "${SCRIPT_DIRECTORY}/classify-bounded-run.sh"; then
    echo "FAIL  could not load classify-bounded-run.sh" >&2
    exit 1
fi

failure_count=0
check_count=0
report() {
    # report <label> <observed> <expected>
    check_count=$((check_count + 1))
    if [[ "$2" = "$3" ]]; then
        echo "PASS  large-run verdict: $1 -> $2 (expected)"
    else
        failure_count=$((failure_count + 1))
        echo "FAIL  large-run verdict: $1 -> $2, expected $3" >&2
    fi
}

report_classification() {
    # report_classification <label> <tlc-exit> <log> <expected>
    # The classifier is invoked SEPARATELY and its output captured, so its
    # exit status is not swallowed by a command substitution inside an
    # argument list.  In a campaign whose recurring defect is a verdict
    # taken from something that masked an exit code, that is worth four
    # extra lines.
    local label="$1" tlc_exit="$2" log="$3" expected="$4" observed
    observed="$(classify_bounded_run "${tlc_exit}" "${log}")"
    report "${label}" "${observed}" "${expected}"
}

cat >"${WORK_DIRECTORY}/VerdictSelfTestModel.tla" <<'MODULE'
---- MODULE VerdictSelfTestModel ----
EXTENDS Naturals
VARIABLE counter
Initialize == counter = 0
Advance == counter' = (counter + 1) % 5
Specification == Initialize /\ [][Advance]_counter
CounterStaysInRange == counter \in 0..4
CounterNeverReachesThree == counter /= 3
====
MODULE
printf 'SPECIFICATION Specification\nINVARIANT CounterStaysInRange\n' \
    >"${WORK_DIRECTORY}/clean.cfg"
printf 'SPECIFICATION Specification\nINVARIANT CounterNeverReachesThree\n' \
    >"${WORK_DIRECTORY}/violating.cfg"

run_tlc_into() {
    # run_tlc_into <log-name> <workers> <cfg> -> prints TLC's exit code
    local log_name="$1" workers="$2" cfg="$3"
    (cd "${WORK_DIRECTORY}" &&
        java -XX:+UseParallelGC -Xmx2g \
            -cp "${TOOLS_ROOT}/tla2tools.jar" tlc2.TLC -deadlock \
            -workers "${workers}" -dfid 6 -config "${cfg}" \
            VerdictSelfTestModel) >"${WORK_DIRECTORY}/${log_name}" 2>&1
    echo $?
}

clean_exit="$(run_tlc_into clean.log 1 clean.cfg)"
violating_exit="$(run_tlc_into violating.log 1 violating.cfg)"
refused_exit="$(run_tlc_into refused.log 2 clean.cfg)"

# The case this whole file exists for: a clean bounded search must be PASS
# even though TLC never prints the breadth-first completion banner.
if grep -q 'Model checking completed' "${WORK_DIRECTORY}/clean.log"; then
    echo "FAIL  premise broken: depth-first TLC printed the completion banner after all" >&2
    failure_count=$((failure_count + 1))
else
    echo "PASS  premise: a clean depth-first run prints NO completion banner"
fi
check_count=$((check_count + 1))

report_classification "clean bounded search (exit ${clean_exit})" \
    "${clean_exit}" "${WORK_DIRECTORY}/clean.log" pass
report_classification "invariant violated (exit ${violating_exit})" \
    "${violating_exit}" "${WORK_DIRECTORY}/violating.log" violation
report_classification "TLC refused the flag combination (exit ${refused_exit})" \
    "${refused_exit}" "${WORK_DIRECTORY}/refused.log" failed
report_classification "wall-clock budget exhausted (gtimeout 124)" \
    124 "${WORK_DIRECTORY}/clean.log" incomplete
report_classification "killed by signal (143)" \
    143 "${WORK_DIRECTORY}/clean.log" incomplete
: >"${WORK_DIRECTORY}/empty.log"
report_classification "empty log, exit 0" \
    0 "${WORK_DIRECTORY}/empty.log" failed

EXPECTED_CASES_BEFORE_PIN=7
if [[ "${check_count}" -eq "${EXPECTED_CASES_BEFORE_PIN}" ]]; then
    echo "PASS  large-run verdict inventory: ${EXPECTED_CASES_BEFORE_PIN} cases ran before this pin"
else
    failure_count=$((failure_count + 1))
    echo "FAIL  large-run verdict inventory: ${check_count} cases, expected ${EXPECTED_CASES_BEFORE_PIN}" >&2
fi

echo "large-run verdict self-test: $((check_count + 1 - failure_count))/$((check_count + 1)) cases as expected"
[[ "${failure_count}" -eq 0 ]] || exit 1
