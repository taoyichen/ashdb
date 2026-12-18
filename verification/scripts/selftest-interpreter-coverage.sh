#!/usr/bin/env bash
# R3 red observation for the lint-coverage pair: list-lint-targets.sh (the
# claim) and assert-every-interpreter-is-linted.sh (the check).
#
# A gate nobody has watched turn red counts as nonexistent.  This builds a
# disposable repository holding the REAL two scripts, and asserts both
# polarities on six cases.
#
# THE CASE THAT MATTERS is "the lister loses a pathspec".  The other five
# plant a violation and watch the gate see it; that only proves the gate
# reacts to bad input.  Case 3 narrows the COVERAGE CLAIM instead and leaves
# the repository untouched -- which is the actual historical defect, the one
# that hid seven domain gates from shellcheck for a day while every file
# involved was perfectly clean.  A check that catches planted violations but
# not a shrinking claim would have been green through the whole incident.
#
# JUDGEMENT RULE (the engineering notes round-3): a case passes or fails on the EXIT
# CODE OF THE GATE ITSELF, captured directly.  Never a pipeline's status,
# never a grep over the gate's message -- both have produced false verdicts
# in this repository, in one instance turning four bypassed guards green.
set -uo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/interpreter-coverage-selftest-XXXXXX")"
trap 'rm -rf "${SANDBOX}"' EXIT

REPLACE="${REPOSITORY_ROOT}/scripts/replace-snippet-in-file.py"
WORK="${SANDBOX}/repo"
GATE=verification/scripts/assert-every-interpreter-is-linted.sh
LISTER=verification/scripts/list-lint-targets.sh

cases_run=0
cases_failed=0

report() {
    local verdict="$1" name="$2" detail="${3:-}"
    cases_run=$((cases_run + 1))
    if [[ "${verdict}" == PASS ]]; then
        printf '  PASS  %s\n' "${name}"
    else
        cases_failed=$((cases_failed + 1))
        printf '  FAIL  %s -- %s\n' "${name}" "${detail}" >&2
    fi
}

# A pristine miniature of the real layout: one shell script per target-set
# rule, one python file, one hook.  Small enough to read, big enough that
# every row of the lister's table matches something.
prepare_sandbox() {
    rm -rf "${WORK}"
    mkdir -p "${WORK}/verification/scripts" "${WORK}/scripts" "${WORK}/tools"
    cp "${REPOSITORY_ROOT}/${GATE}" "${WORK}/${GATE}"
    cp "${REPOSITORY_ROOT}/${LISTER}" "${WORK}/${LISTER}"
    cp "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh" \
        "${WORK}/verification/scripts/require-git-repository.sh"
    printf '#!/bin/sh\ntrue\n' >"${WORK}/scripts/example.sh"
    printf '#!/usr/bin/env python3\nprint(1)\n' >"${WORK}/tool.py"
    chmod +x "${WORK}/${GATE}" "${WORK}/${LISTER}" "${WORK}/scripts/example.sh"
    git -C "${WORK}" init -q
    git -C "${WORK}" add -A >/dev/null
    git -C "${WORK}" -c user.email=selftest@ashdb -c user.name=selftest \
        commit -q -m seed
}

# Track a new file, so `git ls-files` -- which is what the gate reads -- can
# see it.  Writing it into the worktree alone would test nothing.
track() {
    local path="$1" content="$2"
    printf '%s\n' "${content}" >"${WORK}/${path}"
    git -C "${WORK}" add -- "${path}" >/dev/null
}

mutate() {
    local path="$1" old="$2" new="$3"
    python3 "${REPLACE}" --occurrences=exactly-one "${WORK}/${path}" "${old}" "${new}"
}

# run_case <expectation:RED|GREEN> <name>
run_case() {
    local expectation="$1" name="$2" status=0
    local log="${SANDBOX}/last.log" excerpt
    (cd "${WORK}" && ./"${GATE}") >"${log}" 2>&1 || status=$?
    excerpt="$(head -n 3 "${log}")"
    if [[ "${expectation}" == RED ]]; then
        if [[ "${status}" -ne 0 ]]; then
            report PASS "${name} (red, exit ${status})"
        else
            report FAIL "${name}" "gate exited 0; it must have refused. Output: ${excerpt}"
        fi
    else
        if [[ "${status}" -eq 0 ]]; then
            report PASS "${name} (green)"
        else
            report FAIL "${name}" "gate exited ${status}; it must have passed. Output: ${excerpt}"
        fi
    fi
}

echo "interpreter-coverage selftest: sandbox = ${SANDBOX}"

# 1. Baseline.  Stated first and asserted GREEN, because every red below is
#    only meaningful as a DIFFERENCE from a green that was real.
prepare_sandbox
run_case GREEN "pristine layout, every interpreter covered"

# 2. A shell program outside every pathspec.  This is the 2026-08-21 defect
#    in miniature: correct by content, invisible by location.
prepare_sandbox
track tools/deploy '#!/bin/bash
echo deploying'
run_case RED "a bash program under a path no pathspec matches"

# 3. THE ONE THAT MATTERS.  The repository is untouched and entirely legal;
#    the lister's CLAIM is narrowed by deleting the hooks pathspec.  Nothing
#    is planted, nothing is malformed -- coverage simply shrinks, exactly as
#    it silently did when three `ls` lines failed to name a fourth root.
prepare_sandbox
mutate "${LISTER}" 'shell  *.sh' 'shell  *.missing'
run_case RED "the lister quietly stops claiming the hooks"

# 4. An interpreter that is neither shell nor python.  The gate holds no
#    list of shells to be incomplete, so this is caught by the same clause
#    as case 2 -- which is the argument that it is not a spelling set.
prepare_sandbox
track tools/report '#!/usr/bin/env ruby
puts "hi"'
run_case RED "an interpreter no linted language covers"

# 5. The scan's own witness.  The shebang test is broken so that it matches
#    nothing; there is no violation to find, and a gate that reported "no
#    violations" here would be reporting the result of examining nothing.
prepare_sandbox
mutate "${GATE}" "SHEBANG_PREFIX='#!'" "SHEBANG_PREFIX='@@never@@'"
run_case RED "the shebang test matches nothing and the gate says so"

# 6. A pathspec that matches no tracked file.  An empty target set is a
#    green lint run over zero files, so the lister refuses to print one and
#    the gate inherits the refusal rather than reading it as "all covered".
prepare_sandbox
mutate "${LISTER}" 'python *.py' 'python *.no-such-extension'
run_case RED "a pathspec matching nothing is refused, not treated as covered"

printf 'interpreter-coverage selftest: %d/%d cases as specified\n' \
    "$((cases_run - cases_failed))" "${cases_run}"
[[ "${cases_failed}" -eq 0 ]] || exit 1
