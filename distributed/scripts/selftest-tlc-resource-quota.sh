#!/usr/bin/env bash
# Red observation for the TLC resource quota (constitution R3).
#
# tlc-resource-quota.sh claims that the worker and heap limits it hands to
# TLC actually take effect.  An unobserved claim of exactly that shape cost
# this campaign a round already: TLC accepted `-depth` and ignored it in
# breadth-first mode, so the "bound" was decoration for weeks.  This script
# therefore proves the claim with REAL TLC runs on a throwaway three-state
# module, and judges every case by the assertion function's OWN exit code
# -- never by a grep over its message text (round-3 lesson: a probe harness
# once inverted its own criterion by judging a pipeline's tail).
#
# What the cases establish:
#
#   1. POSITIVE CONTROL -- launched with N workers, the assertion passes
#      for N, in breadth-first AND in depth-first mode (the mode
#      run-large-configurations.sh uses, so the banner's presence there is
#      measured rather than assumed).
#   2. DIFFERENTIAL -- the same outputs are REJECTED for the wrong counts.
#      An assertion that always returned 0 fails these; one that always
#      returned 1 fails the positive controls.  The one-worker case earns
#      its keep: it caught the matcher accepting only the plural "workers"
#      while TLC prints "1 worker".
#   3. FAIL-CLOSED INPUTS -- no banner, a missing file, a worker request
#      meaning "every core", and an unparseable heap request are all
#      rejected, never silently treated as satisfied.
#   4. TOOL FACTS THE CALLERS DEPEND ON -- depth-first mode accepts exactly
#      one worker (tlaplus issue 548), which is why run-large-configurations.sh
#      restricts the request there; and TLC prints its banner BEFORE
#      refusing that combination, which is why a green quota assertion is
#      never on its own evidence that a run did any work.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"

# shellcheck source=./tlc-resource-quota.sh
. "${SCRIPT_DIRECTORY}/tlc-resource-quota.sh"

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/tlc-quota-selftest-XXXXXX")"
trap 'rm -rf "$WORK_DIRECTORY"' EXIT

failure_count=0
check_count=0

report_pass() {
    check_count=$((check_count + 1))
    echo "PASS  $1"
}
report_fail() {
    check_count=$((check_count + 1))
    failure_count=$((failure_count + 1))
    echo "FAIL  $1" >&2
}

expect_quota_verdict() {
    # expect_quota_verdict <label> <expected: honored|rejected>
    #                      <workers> <heap> <output-file>
    local label="$1" expected="$2" workers="$3" heap="$4" output_file="$5"
    local observed
    tlc_request_quota "${workers}" "${heap}"
    if assert_tlc_honored_resource_quota "${output_file}" "${label}" 2>/dev/null; then
        observed=honored
    else
        observed=rejected
    fi
    if [[ "${observed}" = "${expected}" ]]; then
        report_pass "quota self-test: ${label} -> ${observed} (expected)"
    else
        report_fail "quota self-test: ${label} -> ${observed}, expected ${expected}"
    fi
}

# ---- a throwaway module, small enough that every run takes seconds ------
cat >"${WORK_DIRECTORY}/QuotaSelfTestModel.tla" <<'MODULE'
---- MODULE QuotaSelfTestModel ----
EXTENDS Naturals
VARIABLE counter
Initialize == counter = 0
Advance == counter' = (counter + 1) % 3
Specification == Initialize /\ [][Advance]_counter
CounterStaysInRange == counter \in 0..2
====
MODULE
cat >"${WORK_DIRECTORY}/run-configuration.cfg" <<'CONFIGURATION'
SPECIFICATION Specification
INVARIANT CounterStaysInRange
CONFIGURATION

run_model_checker() {
    # run_model_checker <output-name> <workers> <heap> [extra tlc args...]
    local output_name="$1" workers="$2" heap="$3"
    shift 3
    local run_directory="${WORK_DIRECTORY}/${output_name}"
    mkdir -p "${run_directory}"
    (cd "${WORK_DIRECTORY}" &&
        java -XX:+UseParallelGC "-Xmx${heap}" \
            -cp "${TOOLS_ROOT}/tla2tools.jar" \
            tlc2.TLC -workers "${workers}" -deadlock \
            -metadir "${run_directory}/metadata" -cleanup \
            -config run-configuration.cfg \
            "$@" \
            QuotaSelfTestModel) >"${WORK_DIRECTORY}/${output_name}.out" 2>&1
    rm -rf "${run_directory}"
}

expect_run_outcome() {
    # expect_run_outcome <output-name> <completed|refused-multiple-workers>
    # A run that never model-checked would make its quota cases vacuous, so
    # each run's outcome is pinned before the quota cases use it.
    local output_name="$1" expected="$2"
    local output_file="${WORK_DIRECTORY}/${output_name}.out" observed
    if grep -q 'Model checking completed. No error has been found' "${output_file}"; then
        observed=completed
    elif grep -q 'Depth-First Iterative Deepening mode does not support multiple workers' \
        "${output_file}"; then
        observed=refused-multiple-workers
    else
        observed=other
    fi
    if [[ "${observed}" = "${expected}" ]]; then
        report_pass "quota self-test: ${output_name} -> ${observed} (expected)"
    else
        report_fail "quota self-test: ${output_name} -> ${observed}, expected ${expected}; tail:"
        tail -5 "${output_file}" >&2
    fi
}

run_model_checker breadth-first-two-workers 2 2g
run_model_checker breadth-first-one-worker 1 2g
run_model_checker depth-first-one-worker 1 2g -dfid 5
run_model_checker depth-first-two-workers 2 2g -dfid 5

expect_run_outcome breadth-first-two-workers completed
expect_run_outcome breadth-first-one-worker completed
expect_run_outcome depth-first-one-worker completed
# tlaplus issue 548.  Pinned because run-large-configurations.sh restricts
# its worker request to one on account of it: if a future TLC lifts the
# restriction, this case reds and that restriction can be revisited
# deliberately instead of surviving as folklore.
expect_run_outcome depth-first-two-workers refused-multiple-workers

: >"${WORK_DIRECTORY}/no-banner.out"

# 1. positive controls, both search modes
expect_quota_verdict "breadth-first run, 2 requested" honored 2 2g \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"
expect_quota_verdict "breadth-first run, 1 requested" honored 1 2g \
    "${WORK_DIRECTORY}/breadth-first-one-worker.out"
expect_quota_verdict "depth-first run under -dfid, 1 requested" honored 1 2g \
    "${WORK_DIRECTORY}/depth-first-one-worker.out"

# 2. differential: the same outputs must be REJECTED for the wrong request
expect_quota_verdict "breadth-first run, 3 requested" rejected 3 2g \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"
expect_quota_verdict "one-worker run, 2 requested" rejected 2 2g \
    "${WORK_DIRECTORY}/breadth-first-one-worker.out"
expect_quota_verdict "two-worker run, 1 requested" rejected 1 2g \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"
expect_quota_verdict "2g run, 16g requested" rejected 2 16g \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"

# 3. fail-closed inputs
expect_quota_verdict "output with no banner" rejected 2 2g \
    "${WORK_DIRECTORY}/no-banner.out"
expect_quota_verdict "missing output file" rejected 2 2g \
    "${WORK_DIRECTORY}/there-is-no-such-file.out"
expect_quota_verdict "worker request meaning every core" rejected auto 2g \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"
expect_quota_verdict "unparseable heap request" rejected 2 plenty \
    "${WORK_DIRECTORY}/breadth-first-two-workers.out"

# 4. the banner precedes TLC's own flag validation: honoring the quota is
#    NOT evidence that the run did work.  Callers are told this in
#    tlc-resource-quota.sh's SCOPE note; here it is a measured fact.
expect_quota_verdict "refused depth-first run still shows its banner" honored 2 2g \
    "${WORK_DIRECTORY}/depth-first-two-workers.out"

# ---- the request ceiling ------------------------------------------------
tlc_request_quota 4 24g
tlc_restrict_worker_count_to 1
if [[ "${TLC_WORKER_COUNT}" -eq 1 ]]; then
    report_pass "quota self-test: restrict 4 -> 1 lowers the request"
else
    report_fail "quota self-test: restrict 4 -> 1 left the request at ${TLC_WORKER_COUNT}"
fi
tlc_request_quota 2 24g
tlc_restrict_worker_count_to 8
if [[ "${TLC_WORKER_COUNT}" -eq 2 ]]; then
    report_pass "quota self-test: restrict 2 -> 8 never RAISES the request"
else
    report_fail "quota self-test: restrict 2 -> 8 raised the request to ${TLC_WORKER_COUNT}"
fi

# The inventory is pinned for the same reason the campaign gate pins its
# own: a case that disappears must not shrink the total silently.
EXPECTED_CASES_BEFORE_PIN=18
if [[ "${check_count}" -eq "${EXPECTED_CASES_BEFORE_PIN}" ]]; then
    report_pass "quota self-test inventory: ${EXPECTED_CASES_BEFORE_PIN} cases ran before this pin"
else
    report_fail "quota self-test inventory: ${check_count} cases ran before this pin, expected ${EXPECTED_CASES_BEFORE_PIN}"
fi

echo "quota self-test summary: $((check_count - failure_count))/${check_count} cases as expected"
[[ "${failure_count}" -eq 0 ]] || exit 1
