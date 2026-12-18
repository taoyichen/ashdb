#!/usr/bin/env bash
# The single normative surface for "which tracked files does a linter judge".
#
# Until 2026-08-21 there was no such surface.  The shell target set was built
# inside scripts/check.sh from three hand-written `ls` lines, under a comment
# claiming the set was derived "from the directories that exist rather than
# appending roots by hand" -- the fix describing itself while the code was
# the thing the fix was against.  Seven tracked shell scripts under
# verification/domains/*/scripts/ (four domain gates and three binding
# self-tests, which is where this project's red observations come from) fell
# outside all three roots and had never been shellchecked by anything.  They
# were clean, so nothing about the repository looked wrong.  The defect is
# the hole, not what happened to fall into it.
#
# R5 applies to lint coverage exactly as it applies to the choke primitives:
# ONE implementation site, everything else derives from it.  check.sh runs
# the linters over what this prints; assert-every-interpreter-is-linted.sh
# proves nothing carrying a shebang escapes what this prints.  Those are two
# different questions asked of the SAME list, which is the whole point -- a
# coverage claim and a coverage check that consult separate lists will
# eventually disagree, and that is the shape this file exists to retire.
#
# USAGE   list-lint-targets.sh <language>              one path per line
#         list-lint-targets.sh --languages             the known languages
#         list-lint-targets.sh --run <language> -- <command> [args...]
#
# `--run` exists because printing a list and then feeding it to a linter is
# where the suppressions came from.  Every caller that took the printed list
# had to word-split it, and every one of them carried its own
# `disable=SC2086` with its own wording -- seven of them, one defect wearing
# seven costumes.  Handing the paths over here, as an array, removes the
# need for that comment everywhere at once, and removes the pipeline that
# would otherwise mask this program's own exit status from its caller.
#
# EXIT    0 = printed a non-empty set (or --run's command succeeded)
#         2 = unknown language, or a malformed command line
#         3 = the set came out EMPTY, which is refused rather than printed;
#             see the guard below for why an empty set is never harmless
#         under --run, any other status is the command's own, passed through
#         by exec.  The two codes above are decided BEFORE exec, and each
#         prints a line beginning "list-lint-targets.sh:" when it does.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

# THE TABLE (R1).  One row per language: "<language> <pathspec>...".  The
# `--languages` listing prints column one and a language argument selects a
# row, so the set of languages and the set of pathspecs cannot drift apart:
# there is no second list anywhere for them to drift against.
#
# git pathspecs, not directory names.  A pathspec matches at any depth, so a
# new script root -- which is how this defect was born, twice -- needs no
# edit here.  Hooks are extensionless because git requires it, not because
# we chose it, so they are the one entry that names a location.
LINT_TARGET_TABLE="shell  *.sh
python *.py"

usage() {
    echo "usage: list-lint-targets.sh <language>" >&2
    echo "       list-lint-targets.sh --languages" >&2
    echo "       list-lint-targets.sh --run <language> -- <command> [args...]" >&2
    echo "known languages:" >&2
    awk '{ printf "    %s\n", $1 }' <<<"${LINT_TARGET_TABLE}" >&2
}

[[ $# -ge 1 ]] || {
    usage
    exit 2
}

if [[ "$1" == "--languages" ]]; then
    [[ $# -eq 1 ]] || {
        usage
        exit 2
    }
    awk '{ print $1 }' <<<"${LINT_TARGET_TABLE}"
    exit 0
fi

run_command=()
if [[ "$1" == "--run" ]]; then
    [[ $# -ge 4 && "$3" == "--" ]] || {
        usage
        exit 2
    }
    language="$2"
    shift 3
    run_command=("$@")
else
    [[ $# -eq 1 ]] || {
        usage
        exit 2
    }
    language="$1"
fi
pathspec_field="$(awk -v want="${language}" \
    '$1 == want { $1 = ""; sub(/^ +/, ""); print; found = 1 } END { exit !found }' \
    <<<"${LINT_TARGET_TABLE}")" || {
    echo "list-lint-targets.sh: no such language: ${language}" >&2
    usage
    exit 2
}

read -r -a pathspecs <<<"${pathspec_field}"
targets="$(git ls-files -- "${pathspecs[@]}")"

# An empty target set is refused, never printed.  It is the single most
# dangerous value this program can return, and it is dangerous ASYMMETRICALLY:
# BSD xargs runs nothing at all on empty input while GNU xargs runs the
# command once, so a broken pathspec would be a silent green run on macOS and
# a loud failure on Linux.  A measuring instrument whose broken state looks
# like success is this repository's most expensive recurring defect, so the
# emptiness is judged here -- once, for every language and every caller --
# rather than in each caller's guard, where one omission is invisible.
[[ -n "${targets}" ]] || {
    echo "list-lint-targets.sh: language '${language}' matched NO tracked file." >&2
    echo "  pathspecs: ${pathspec_field}" >&2
    echo "  Refusing to print an empty set: an empty lint run passes." >&2
    exit 3
}

if [[ ${#run_command[@]} -eq 0 ]]; then
    printf '%s\n' "${targets}"
    exit 0
fi

# Built by appending rather than by mapfile, which arrived in bash 4 while
# the system bash on this platform is still 3.2.  A gate that runs only
# where somebody happened to install a newer shell is a gate with a
# precondition nobody wrote down.
targets_array=()
while IFS= read -r target; do
    [[ -n "${target}" ]] || continue
    targets_array+=("${target}")
done <<<"${targets}"

# exec, so the linter's exit status reaches the caller verbatim with no
# shell of ours left in between to reinterpret it.
exec "${run_command[@]}" "${targets_array[@]}"
