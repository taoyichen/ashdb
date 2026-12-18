#!/usr/bin/env bash
# Closure check for lint coverage: every tracked file that declares an
# interpreter must fall inside some linter's target set.
#
# WHY THIS IS NOT A RESTATEMENT OF list-lint-targets.sh.  That file
# classifies files by NAME AND LOCATION (`*.sh`, `*.py`, the hooks
# directory).  This one classifies them by CONTENT -- the interpreter the
# file itself declares on line one.  Two different oracles, so the agreement
# between them is a real fact and not a tautology.  The seven unlinted
# domain gates found on 2026-08-21 are exactly what the disagreement looks
# like: correct by content, invisible by location.
#
# WHY AN UNRECOGNISED INTERPRETER IS A FAILURE AND NOT A SKIP.  A check that
# skipped what it did not recognise would be a spelling set -- the same
# defect R5 records three times over, where a blocklist of spellings was
# passed by a bare import, by an alias, and by a primitive nobody listed.
# Spelling sets cannot be completed in principle.  This one is not asked to
# be: it does not enumerate shells, it enumerates what is COVERED, and
# anything else with a `#!` line is a finding.  A new language cannot be
# added to this repository without either giving it a linter or making this
# gate red, and there is no third option that leaves the gate green.
#
# WHAT MAKES IT RED IF IT SILENTLY STOPS WORKING.  Two witnesses, both
# printed on success, both asserted non-zero:
#   - the number of tracked files examined
#   - the number of them that declare an interpreter
# A scan reporting "no violations" over zero files is this project's
# signature failure, and it has been shipped here before under three
# different disguises.  If the shebang test ever silently stops matching,
# the second witness goes to zero and this exits non-zero on that alone,
# before it has any opinion about coverage.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

LISTER=verification/scripts/list-lint-targets.sh

# The covered set is the union over every language the lister knows.  The
# language list comes from the lister too, so this program holds no list of
# its own to fall out of date -- adding a language to the table extends this
# check automatically, and removing one narrows it in a way the findings
# below will announce.
languages="$("${LISTER}" --languages)"
covered=""
language_count=0
while IFS= read -r language; do
    [[ -n "${language}" ]] || continue
    language_count=$((language_count + 1))
    language_targets="$("${LISTER}" "${language}")"
    covered="${covered}${language_targets}"$'\n'
done <<<"${languages}"

[[ "${language_count}" -gt 0 ]] || {
    echo "INTERPRETER-GATE FAIL: the lister knows no languages -- nothing was compared" >&2
    exit 1
}

# A named constant rather than a literal in the test below, so that
# selftest-interpreter-coverage.sh can break the shebang test on an anchor
# that contains no expansion.  The alternative -- anchoring the mutation on
# the comparison itself -- puts `${shebang}` inside a single-quoted argument,
# and single-quoted arguments carrying expansions are precisely what this
# repository deleted three suppressions to stop writing.
SHEBANG_PREFIX='#!'

tracked="$(git ls-files)"
examined=0
declaring=0
escapees=""
while IFS= read -r path; do
    [[ -n "${path}" ]] || continue
    # A tracked path missing from the worktree is a deletion in flight, not
    # a program; git still lists it, and reading it would fail.
    [[ -f "${path}" ]] || continue
    examined=$((examined + 1))
    shebang="$(head -n 1 -- "${path}" 2>/dev/null)" || shebang=""
    [[ "${shebang}" == "${SHEBANG_PREFIX}"* ]] || continue
    declaring=$((declaring + 1))
    if grep -qxF -- "${path}" <<<"${covered}"; then
        continue
    fi
    escapees="${escapees}${path}"$'\t'"${shebang}"$'\n'
done <<<"${tracked}"

# The two witnesses.  Asserted before the verdict, because a verdict of "no
# violations" drawn from an empty scan is worse than no verdict at all.
[[ "${examined}" -gt 0 ]] || {
    echo "INTERPRETER-GATE FAIL: examined 0 tracked files -- the scan is empty" >&2
    exit 1
}
[[ "${declaring}" -gt 0 ]] || {
    echo "INTERPRETER-GATE FAIL: 0 of ${examined} files declare an interpreter." >&2
    echo "  This repository has dozens.  The shebang test has stopped matching." >&2
    exit 1
}

if [[ -n "${escapees}" ]]; then
    echo "INTERPRETER-GATE FAIL: tracked files declare an interpreter that no" >&2
    echo "linter covers.  Each is a program nothing in this repository reads:" >&2
    printf '%s' "${escapees}" >&2
    echo "Fix by extending the table in ${LISTER} -- give the language a" >&2
    echo "linter and a pathspec.  Suppressing this gate is not an option the" >&2
    echo "2026-08-21 policy leaves open." >&2
    exit 1
fi

printf 'INTERPRETER-GATE PASS: %d tracked files examined, %d declare an interpreter, all covered by %d linted language(s)\n' \
    "${examined}" "${declaring}" "${language_count}"
