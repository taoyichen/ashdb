#!/usr/bin/env bash
# Decide whether a file's STAGED diff changes only item visibility.
#
# WHY THIS EXISTS.  The standing order is "no code without a verified
# model": a source file whose binding row is NONE cannot be edited.  That
# rule deadlocks on reachability.  s1 measured it: src/lib.rs declares
# exactly two `pub mod`s -- checksum and varint -- and those are exactly
# the two files that have graduated.  An implementation tests cannot reach
# is an implementation nobody can bind, so the binding ceiling was being
# set by an accident of module visibility rather than by verification
# effort.  Making format.rs reachable means editing src/lib.rs, which is
# frozen because it is unbound.
#
# A visibility change is not a behaviour change: it moves no logic, it only
# widens who may call it.  So it gets a narrow exemption -- narrow because
# it is PROVEN here, not asserted in a commit message.
#
# THE PROOF is carried out by check-staged-diff-is-visibility-only.py, whose
# docstring states it: zero-context diff, visibility prefixes stripped, the
# removed and added multisets required to be equal.
set -euo pipefail

# Resolved against THIS FILE, never against the caller's working directory.
# The pre-commit hook runs with the repository root as CWD, but
# the removed binding selftest runs a COPY of this script inside a sandbox
# repository -- a CWD-relative path would reach back into the real
# repository from there, and the selftest would stop testing the copy.
SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CLASSIFIER="${SCRIPT_DIRECTORY}/check-staged-diff-is-visibility-only.py"

# Called with no path, this took no measurement.  Bash's ${1:?message}
# would say so, but it prefixes the text with "script: line N: 1: ", so the
# usage line is no longer at the start of a line and reads as an
# unattributed failure to anything scanning output -- which is how
# assert-nonzero-exits-are-attributed.sh found it.  Say it plainly instead.
if [[ $# -lt 1 ]]; then
    echo "HARNESS: assert-staged-diff-is-visibility-only.sh took no measurement --" >&2
    echo "  it needs a path to inspect.  usage: $(basename "$0") <path>" >&2
    echo "  This is not a finding about any staged diff." >&2
    exit 1
fi
TARGET_PATH="$1"

diff_text=$(git diff --cached -U0 -- "${TARGET_PATH}")
[[ -n "${diff_text}" ]] || {
    echo "HARNESS: no staged diff for ${TARGET_PATH}, so nothing was measured." >&2
    exit 1
}

# The diff measured above is the one that gets judged: handing it over is
# what stops the index being read twice and changing in between.
printf '%s\n' "${diff_text}" | python3 "${CLASSIFIER}" "${TARGET_PATH}"
