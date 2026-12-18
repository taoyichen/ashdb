#!/usr/bin/env bash
# THE DEFINITION of lint-exceptions.txt's `rust-allow` field.
#
# s1 and I produced 13, 16 and 20 for the same domain from three different
# patterns, and each of us was right about our own denominator.  A quantity
# that is meant to be watched cannot be defined by a sentence -- the same
# disease as R5's three bypassing spellings and as the census's `\b` meaning
# different things to two regex engines.  So the number is whatever THIS
# script prints, and any disagreement is a bug in this script rather than an
# argument about wording.
#
# Counted: every `#[allow(...)]`, `#![allow(...)]` and `#[expect(...)]`
# attribute in a tracked .rs file, whatever it names -- because every one of
# them is a maximum-strictness check being overruled.  Attributed to the
# domain that owns the file.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

sources="$(git ls-files '*.rs')"
[[ -n "${sources}" ]] || {
    echo "count-rust-suppressions: no tracked .rs files" >&2
    exit 1
}

printf '%s\n' "${sources}" | while read -r path; do
    count="$(grep -cE '^[[:space:]]*#!?\[(allow|expect)\(' "${path}" || true)"
    [[ "${count}" -gt 0 ]] || continue
    printf '%s\t%s\n' "${path}" "${count}"
done | python3 verification/scripts/attribute-to-domain.py
