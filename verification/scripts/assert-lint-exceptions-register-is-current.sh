#!/usr/bin/env bash
# Structural gate for lint-exceptions.txt -- the one declarative table in
# this repository that had none.
#
# Every other .txt table is validated by something: OWNERSHIP and SESSIONS
# by the ownership gate, clippy-ratchet by the ratchet, choke-primitives and
# dead-vocabulary by spec-conformance, and the domain tables by their own
# fixture drivers.  This one was a table nobody parsed, so nothing noticed
# when a row went stale -- and its whole purpose is to be a number somebody
# watches.
#
# ASSERTED:
#   1. every row names a domain and the rows are unique;
#   2. every row has five numeric fields and a commit-ish;
#   3. the rust-allow column matches what count-rust-suppressions.sh prints
#      RIGHT NOW.  That column has a definition that is a command, so a row
#      disagreeing with the command is a stale row, not a difference of
#      opinion.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

REGISTER=lint-exceptions.txt
[[ -f "${REGISTER}" ]] || {
    echo "REGISTER FAIL: missing ${REGISTER}" >&2
    exit 1
}

failures=0
fail() {
    printf 'REGISTER FAIL: %s\n' "$*" >&2
    failures=$((failures + 1))
}

rows="$(grep -vE '^[[:space:]]*(#|$)' "${REGISTER}" || true)"
[[ -n "${rows}" ]] || {
    echo "REGISTER FAIL: no rows -- refusing to pass vacuously" >&2
    exit 1
}

# 1 + 2: unique domain names, then field shape.
declared="$(printf '%s\n' "${rows}" | awk '{ print $1 }' | sort)"
duplicated="$(printf '%s\n' "${declared}" | uniq -d)"
[[ -z "${duplicated}" ]] || fail "duplicate domain rows: ${duplicated}"

while read -r domain shellcheck_count noqa_count type_ignore_count rust_allow_count at_head; do
    [[ -n "${domain:-}" ]] || continue
    for field in "${shellcheck_count}" "${noqa_count}" "${type_ignore_count}" "${rust_allow_count}"; do
        [[ "${field}" =~ ^[0-9]+$ ]] || fail "${domain}: '${field}' is not a count"
    done
    [[ -n "${at_head:-}" ]] || fail "${domain}: no HEAD recorded"
done <<<"${rows}"

# 3: the rust-allow column is whatever the counting command prints.
authoritative="$(verification/scripts/count-rust-suppressions.sh)"
while read -r domain _shellcheck _noqa _type_ignore rust_allow_count _at_head; do
    [[ -n "${domain:-}" ]] || continue
    actual="$(printf '%s\n' "${authoritative}" | awk -v d="${domain}" '$1 == d { print $2 }')"
    actual="${actual:-0}"
    if [[ "${rust_allow_count}" != "${actual}" ]]; then
        fail "${domain}: rust-allow says ${rust_allow_count}, count-rust-suppressions.sh says ${actual}"
    fi
done <<<"${rows}"

# 4: a row that CLAIMS to be current must be current.  The first three
# columns were compared to nothing at all until 2026-08-21, in the one file
# whose stated purpose is that a later increase is visible rather than
# silent -- pipeline's row said 3/0/1 while the counting command said 8/2/2,
# and had said so for days.  Only the rust-allow column was ever reconciled.
#
# The at-HEAD column decides who is judged, and the file already carried it:
# a row pinned to a commit is a snapshot of a finished cleanup and is
# history, so today's count says nothing about it; a row that says HEAD is
# asserting "this is the count right now".  No new table, no list of
# exceptions -- the distinction the file already makes is the criterion.
# The counter runs nothing itself -- see its header -- so the file list
# comes from here.  pipefail is set, so a failing `git ls-files` is not
# hidden behind a successful python.
current_counts="$(git ls-files | python3 verification/scripts/count-lint-suppressions.py)"
current_rows=0
while read -r domain shellcheck_count noqa_count type_ignore_count _rust_allow at_head; do
    [[ -n "${domain:-}" ]] || continue
    [[ "${at_head}" == "HEAD" ]] || continue
    current_rows=$((current_rows + 1))
    measured="$(printf '%s\n' "${current_counts}" |
        awk -v d="${domain}" '$1 == d { print $2, $3, $4 }')"
    measured="${measured:-0 0 0}"
    claimed="${shellcheck_count} ${noqa_count} ${type_ignore_count}"
    if [[ "${claimed}" != "${measured}" ]]; then
        fail "${domain}: row claims HEAD and says ${claimed}, count-lint-suppressions.py says ${measured}"
    fi
done <<<"${rows}"
[[ "${current_rows}" -gt 0 ]] || fail "no row claims HEAD -- check 4 compared nothing"

if [[ "${failures}" -ne 0 ]]; then
    printf 'REGISTER: %d violation(s)\n' "${failures}" >&2
    exit 1
fi
row_count="$(printf '%s\n' "${rows}" | wc -l)"
row_count="${row_count// /}"
printf 'REGISTER PASS: %s rows, shape valid, rust-allow and every HEAD row match the commands that define them\n' \
    "${row_count}"
