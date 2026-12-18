#!/usr/bin/env bash
# Preflight for every checker whose measurement comes out of git.
#
# WHY THIS EXISTS.  Driven against a repository copy with no .git, five of
# this directory's checkers exited 128 printing nothing but
#
#     fatal: not a git repository (or any of the parent directories): .git
#
# Non-zero, so fail-closed -- but attributed to NOTHING.  A reader gets a
# git error where a verdict belongs and cannot tell "the property is
# violated" from "the instrument never took a measurement".  Confusing
# those two is the shared shape of every instrument failure this campaign
# has recorded (the session contract 9f), and it is the reason a non-zero needs
# attribution just as much as a zero needs a positive control.
#
# The label is the literal HARNESS, from the closed set in 9f: a declared
# assertion, or HARNESS meaning no measurement was taken.  A bare traceback
# or a bare git error is neither.
#
# USAGE, immediately after the cd to the repository root:
#     . "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"
#
# NOT a spelling set: nothing here enumerates ways to fail.  The enforcement
# that every git-dependent checker actually calls this is
# verification/scripts/assert-nonzero-exits-are-attributed.sh, which drives
# each one into this exact state and reads what it says.

require_git_repository() {
    local subject="${1:-$(basename "${BASH_SOURCE[1]:-checker}")}"
    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        echo "HARNESS: ${subject} took no measurement -- ${PWD} is not a git" >&2
        echo "  repository, and this checker's verdict is derived from git." >&2
        echo "  This is not a finding about the subject." >&2
        exit 1
    fi
}

require_git_repository "$(basename "${BASH_SOURCE[1]:-checker}")"
