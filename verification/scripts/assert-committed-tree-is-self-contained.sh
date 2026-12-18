#!/usr/bin/env bash
# Catch the partial-commit trap: a commit that lands a script referencing a
# file which never entered the tree.
#
# HOW IT HAPPENS.  the session contract tells sessions to stage their own paths
# rather than use `git commit -a`.  The natural spelling of that,
# `git commit -- <dir>`, commits only files git already TRACKS under <dir>
# and silently skips new ones (verified 2026-08-20 in a sandbox).  s2 hit
# it: b7ed099 landed gate scripts sourcing tlc-resource-quota.sh, a file
# that only arrived in 44e11f8.  HEAD was broken for one commit and no gate
# noticed, because every gate ran against the WORKING TREE, where the file
# existed.
#
# WHAT THIS CHECKS.  Extract HEAD with `git archive` -- git's own view of
# the committed tree, with no working-tree contamination -- and assert that
# every file a committed shell script sources exists there.  Source targets
# are usually built from variables ("$SCRIPT_DIRECTORY/../x.sh"), so the
# basename is what gets matched; that is enough to catch a file that is not
# in the tree at all, which is the failure mode.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

# Optional rev argument so the red observation is repeatable: pointing this
# at b7ed099 -- the commit that actually shipped broken -- must fail.  A
# gate whose red can only be reproduced by re-breaking the tree is a gate
# nobody will re-check.
REVISION="${1:-HEAD}"

EXTRACT="$(mktemp -d "${TMPDIR:-/tmp}/committed-tree-XXXXXX")"
trap 'rm -rf "$EXTRACT"' EXIT
git archive "${REVISION}" | tar -x -C "${EXTRACT}"

scripts=$(cd "${EXTRACT}" && find . -type f -name '*.sh' | sed 's|^\./||')
[[ -n "${scripts}" ]] || {
    echo "SELF-CONTAINED FAIL: no shell scripts found in ${REVISION} -- the search broke" >&2
    exit 1
}

missing=0
checked=0
generated=0
for script in ${scripts}; do
    # `source X` / `. X`, first word after the keyword, quotes stripped.
    targets=$(sed -nE 's/^[[:space:]]*(source|\.)[[:space:]]+["'"'"']?([^"'"'"' ]+).*/\2/p' "${EXTRACT}/${script}" || true)
    for target in ${targets}; do
        case "${target}" in
            /dev/* | /etc/*) continue ;; # system files, not ours
            *) ;;                        # ours: fall through and resolve it
        esac
        base=$(basename "${target}")
        # Variable-only targets ("$SOME_FILE") name nothing to look up.
        case "${base}" in
            \$* | '') continue ;;
            *) ;; # a literal basename: fall through and look it up
        esac
        checked=$((checked + 1))
        if (cd "${EXTRACT}" && find . -type f -name "${base}" -print -quit | grep -q .); then
            continue
        fi
        # A script may WRITE the file it later sources -- s2's verdict
        # selftest extracts a function into a work directory and sources
        # that.  Such a file is generated, not missing, and a basename
        # heuristic cannot tell the two apart on its own.  Ask the script:
        # if it creates that basename, this is generation, not a dangling
        # reference.  Unannotated and uncreated stays red, which is the
        # case b7ed099 actually shipped.
        if grep -qE "(>|>>|-o|--output)[[:space:]]*[^[:space:]]*${base}" "${EXTRACT}/${script}"; then
            generated=$((generated + 1))
            continue
        fi
        if true; then
            printf 'SELF-CONTAINED FAIL: %s sources "%s" but no file named %s exists in %s\n' \
                "${script}" "${target}" "${base}" "${REVISION}" >&2
            missing=$((missing + 1))
        fi
    done
done

if [[ "${missing}" -ne 0 ]]; then
    printf 'SELF-CONTAINED: %d unresolved source target(s) of %d checked\n' "${missing}" "${checked}" >&2
    exit 1
fi
printf 'SELF-CONTAINED PASS: %d source target(s) across %d script(s) resolved in %s (%d generated at runtime by their own script)\n' \
    "${checked}" "$(printf '%s\n' "${scripts}" | wc -l | tr -d ' ')" "${REVISION}" "${generated}"
