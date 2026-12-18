#!/usr/bin/env bash
# Closure gate for the per-domain model/code binding tables (R1).
#
# The tables are verification/domains/*/MODEL-CODE-BINDING.txt -- one per
# domain, so the domain that owns a source file also owns the row that
# unfreezes it.  Splitting them costs nothing in closure as long as the
# UNION is checked, which is what this does:
#
#   1. every git-tracked file under src/ appears exactly once across all
#      tables;
#   2. no row names a source file that no longer exists;
#   3. every named model file exists on disk;
#   5. binding-form is drawn from the closed enum;
#   6. NONE model <=> NONE binding-form.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

failures=0
fail() {
    printf 'BINDING-GATE FAIL: %s\n' "$*" >&2
    failures=$((failures + 1))
}
join_lines() { printf '%s\n' "$1" | tr '\n' ' '; }

tables=$(ls verification/domains/*/MODEL-CODE-BINDING.txt 2>/dev/null || true)
[[ -n "${tables}" ]] || {
    echo 'BINDING-GATE FAIL: no per-domain binding table found' >&2
    exit 1
}

# "<src> <model> <form> <owning-table-domain>" for every row of every table.
rows=""
for table in ${tables}; do
    table_domain=$(basename "$(dirname "${table}")")
    table_rows=$(grep -vE '^\s*(#|$)' "${table}" || true)
    [[ -n "${table_rows}" ]] || {
        fail "${table} has no rows"
        continue
    }
    malformed=$(printf '%s\n' "${table_rows}" | awk 'NF != 3 { print FILENAME ": " $0 }' FILENAME="${table}")
    [[ -z "${malformed}" ]] || fail "row(s) not '<src> <model> <form>': ${malformed}"
    rows="${rows}$(printf '%s\n' "${table_rows}" | awk -v d="${table_domain}" '{ print $1, $2, $3, d }')
"
done
rows=$(printf '%s' "${rows}" | sed '/^$/d')
[[ -n "${rows}" ]] || {
    echo 'BINDING-GATE FAIL: union of tables is empty' >&2
    exit 1
}

table_sources=$(printf '%s\n' "${rows}" | awk '{print $1}' | sort)
tracked_sources=$(git ls-files src | sort)

duplicated=$(printf '%s\n' "${table_sources}" | uniq -d)
[[ -z "${duplicated}" ]] || fail "source(s) listed in more than one table: $(join_lines "${duplicated}")"

missing=$(comm -13 <(printf '%s\n' "${table_sources}" | uniq) <(printf '%s\n' "${tracked_sources}"))
stale=$(comm -23 <(printf '%s\n' "${table_sources}" | uniq) <(printf '%s\n' "${tracked_sources}"))
[[ -z "${missing}" ]] || fail "tracked source(s) in no table: $(join_lines "${missing}")"
[[ -z "${stale}" ]] || fail "row(s) for nonexistent source(s): $(join_lines "${stale}")"

while read -r source model form table_domain; do
    [[ -n "${source:-}" ]] || continue
    case "${form}" in
        extraction-oracle | test-vector-corpus | argued-correspondence | NONE) ;;
        *) fail "unknown binding-form '${form}' for ${source}" ;;
    esac
    if [[ "${model}" = NONE ]] && [[ "${form}" != NONE ]]; then
        fail "${source}: model NONE but binding-form '${form}'"
    fi
    if [[ "${model}" != NONE ]]; then
        [[ "${form}" != NONE ]] || fail "${source}: model '${model}' but binding-form NONE"
        [[ -f "${model}" ]] || fail "${source}: bound to model '${model}' which does not exist on disk"
    fi
done <<<"${rows}"

bound=$(printf '%s\n' "${rows}" | awk '$2 != "NONE"' | wc -l | tr -d ' ')
total=$(printf '%s\n' "${rows}" | wc -l | tr -d ' ')
strong=$(printf '%s\n' "${rows}" | awk '$3 == "extraction-oracle"' | wc -l | tr -d ' ')
table_count=$(printf '%s\n' "${tables}" | wc -l | tr -d ' ')

if [[ "${failures}" -ne 0 ]]; then
    printf 'BINDING-GATE: %d violation group(s)\n' "${failures}" >&2
    exit 1
fi
printf 'BINDING-GATE PASS: %d/%d source files bound (%d via extraction-oracle) across %d domain table(s); %d frozen to edits\n' \
    "${bound}" "${total}" "${strong}" "${table_count}" "$((total - bound))"
