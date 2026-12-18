#!/usr/bin/env bash
# the session contract 9f, layer L2: every non-zero exit must name what it belongs to.
#
# THE RULE (s3's proposal 8, adopted 2026-08-21).  A non-zero exit must
# carry, in its own output, either a DECLARED ASSERTION or the literal
# HARNESS -- the latter meaning "no measurement was taken; this is not a
# finding about the subject".  A bare traceback, a bare `fatal: not a git
# repository`, or silence is neither.  Four instrument failures in one day
# were all the same confusion: "the protocol changed" read off something
# that actually said "the probe broke".
#
# WHY DRIVEN RATHER THAN READ.  Checking source for attribution is a
# spelling set, and R5 says those cannot be completed.  So this drives every
# checker into failure and reads what it says.  The hostile input is a copy
# of the working tree with no .git: universal, needs no per-checker table,
# and it is the class where unattributed failures actually live -- a path
# nothing ever walks until the day it does.
#
# HONEST SCOPE, do not read this green as more than it is.  L2 covers
# failures inducible from outside the process.  It does NOT cover external
# state changing mid-run -- a hook losing its executable bit while a probe
# runs was exactly that, and no sweep from here can produce it.  The green
# means "every failure we can induce is attributed", not "every non-zero is
# attributed".
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

SANDBOX="$(mktemp -d)"
trap 'rm -rf "${SANDBOX}"' EXIT

# Tracked files at their WORKING TREE content, PLUS untracked ones git does
# not ignore -- this gate judges what is about to be committed, not what
# already was.  The --others half is load-bearing and cost me a false
# finding to learn: a brand-new checker is untracked right up until its
# first commit, which is exactly when it is most likely to be wrong, and
# with only --cached the sandbox could not see the helper this sweep had
# just been built around.  It reported six unattributed failures that were
# all "file not found".  Same choice s2 made for the gate input manifest,
# for the same reason.  No .git comes across.
git ls-files --cached --others --exclude-standard -z |
    tar -cf - --null -T - 2>/dev/null | tar -xf - -C "${SANDBOX}"

if git -C "${SANDBOX}" rev-parse --git-dir >/dev/null 2>&1; then
    echo "ATTRIBUTION FAIL: the sandbox is still a git repository, so the" >&2
    echo "  hostile condition was never created and every verdict below" >&2
    echo "  would be meaningless." >&2
    exit 1
fi

# A message is attributed if it carries a HARNESS label, a verdict line in
# this repository's SHOUTED-PREFIX form, or an argparse usage block (which
# names the program and says no measurement was requested).
# Returns the attribution it found, or nothing.  Deliberately a VALUE and
# not a predicate: a function called inside `if` or after `!` turns set -e
# off for its whole body, which shellcheck flags as SC2310 and which would
# let a failing grep inside here pass unnoticed.
attribution_of() {
    grep -oE '(^|[^A-Za-z])HARNESS:|^[A-Z][A-Z0-9 -]*(FAIL|VOID)|^usage: ' <<<"$1" | head -1 || true
}

driven=0
failed=0
unattributed=0
findings=""
for checker in "${SANDBOX}"/verification/scripts/assert-*; do
    [[ -f "${checker}" ]] || continue
    name="$(basename "${checker}")"
    [[ "${name}" != "$(basename "${BASH_SOURCE[0]}")" ]] || continue # not itself
    driven=$((driven + 1))
    case "${name}" in
        *.py) output="$(cd "${SANDBOX}" && python3 "${checker}" 2>&1)" && code=0 || code=$? ;;
        *) output="$(cd "${SANDBOX}" && bash "${checker}" 2>&1)" && code=0 || code=$? ;;
    esac
    [[ "${code}" -ne 0 ]] || continue
    failed=$((failed + 1))
    label="$(attribution_of "${output}")"
    if [[ -z "${label}" ]]; then
        unattributed=$((unattributed + 1))
        findings+="  ${name} exited ${code} with no attribution; first line:"$'\n'
        findings+="    $(grep -v '^[[:space:]]*$' <<<"${output}" | head -1 | cut -c1-90)"$'\n'
    fi
done

# ANTI-VACUITY, three ways.  Each answers "what would be red if this sweep
# idled?", which is the question this campaign asks of every new check.
[[ "${driven}" -gt 0 ]] || {
    echo "ATTRIBUTION FAIL: drove no checkers at all -- the enumeration is broken." >&2
    exit 1
}
[[ "${failed}" -gt 0 ]] || {
    echo "ATTRIBUTION FAIL: ${driven} checker(s) driven and NONE failed, in a" >&2
    echo "  directory that is not a git repository.  The git-dependent ones must" >&2
    echo "  fail here; that they did not means the hostile input never reached" >&2
    echo "  them." >&2
    exit 1
}
vacuous_label="$(attribution_of "a message that claims nothing at all")"
if [[ -n "${vacuous_label}" ]]; then
    echo "ATTRIBUTION FAIL: the matcher accepts a message carrying no claim," >&2
    echo "  so every verdict above is worthless." >&2
    exit 1
fi

if [[ "${unattributed}" -ne 0 ]]; then
    echo "ATTRIBUTION FAIL: ${unattributed} of ${failed} induced failure(s) name nothing:" >&2
    printf '%s' "${findings}" >&2
    echo "  Give each one a declared assertion or a HARNESS label -- see" >&2
    echo "  verification/scripts/require-git-repository.sh for the shape." >&2
    exit 1
fi
printf 'ATTRIBUTION PASS: %d checker(s) driven, %d failed, all %d attributed\n' \
    "${driven}" "${failed}" "${failed}"
