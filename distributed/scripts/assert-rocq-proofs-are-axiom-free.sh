#!/usr/bin/env bash
# Gate: every proof in a Rocq model must be closed under the global context.
#
# WHY (s1's finding, 2026-08-20, relayed and re-verified by the supervisor).
# This domain's Rocq check ran `coqc` and reported "GREEN: all proofs
# accepted" on exit 0.  That sentence is true and misleading in the same
# breath: coqc accepts a proof that rests on a declared axiom just as
# happily as one that does not, and `Print Assumptions` -- the command that
# tells them apart -- appeared nowhere in this domain.
#
# Two checks, because they fail differently:
#
#   STATIC   every vernacular command is classified against a CLOSED set
#            (list-rocq-proof-obligations.py).  An axiom, an Admitted, a
#            section-local assumption escaped to top level, or a keyword the
#            classifier does not know, all stop the gate here.  The closed
#            set is the point: s1's own first version matched proof names
#            with a regex that silently skipped three Corollary results, one
#            of which its ledger cited as proved.
#
#   DYNAMIC  coqc is asked `Print Assumptions` for EVERY name the static
#            pass found, and every one must answer "Closed under the global
#            context".  The count is checked too: a Print Assumptions that
#            silently printed nothing would otherwise pass.
#
# WHAT GOES RED IF THIS IS IDLING: selftest-rocq-axiom-freedom.sh, which
# injects an Axiom, an Admitted and an invented keyword and requires each to
# be refused -- with a positive control on the untouched file, because three
# refusals prove nothing about a checker that refuses everything.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
V_FILE="${1:?usage: assert-rocq-proofs-are-axiom-free.sh <file.v>}"
if [[ ! -f "${V_FILE}" ]]; then
    echo "FAIL  no such file: ${V_FILE}" >&2
    exit 1
fi

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/rocq-axiom-freedom-XXXXXX")"
trap 'rm -rf "${WORK_DIRECTORY}"' EXIT

proof_names="$(python3 "${SCRIPT_DIRECTORY}/list-rocq-proof-obligations.py" "${V_FILE}")"
static_status=$?
if [[ "${static_status}" -ne 0 ]]; then
    echo "FAIL  ${V_FILE}: the static classification refused it (see findings above)" >&2
    exit 1
fi
proof_count="$(grep -c '.' <<<"${proof_names}")"
if [[ "${proof_count}" -lt 1 ]]; then
    echo "FAIL  ${V_FILE}: no proofs to check -- this gate would be checking nothing" >&2
    exit 1
fi

base_name="$(basename "${V_FILE}")"
cp "${V_FILE}" "${WORK_DIRECTORY}/${base_name}"
{
    echo ""
    while IFS= read -r proof; do
        [[ -n "${proof}" ]] || continue
        printf 'Print Assumptions %s.\n' "${proof}"
    done <<<"${proof_names}"
} >>"${WORK_DIRECTORY}/${base_name}"

if ! (cd "${WORK_DIRECTORY}" && coqc "${base_name}") >"${WORK_DIRECTORY}/coqc.log" 2>&1; then
    echo "FAIL  ${V_FILE}: coqc rejected the file (with Print Assumptions appended):" >&2
    tail -10 "${WORK_DIRECTORY}/coqc.log" >&2
    exit 1
fi

closed_count="$(grep -c 'Closed under the global context' "${WORK_DIRECTORY}/coqc.log")"
if [[ "${closed_count}" -ne "${proof_count}" ]]; then
    echo "FAIL  ${V_FILE}: ${proof_count} proof(s) but only ${closed_count} closed under the" >&2
    echo "  global context.  The ones that are not rest on assumptions:" >&2
    grep -A3 -E '^(Axioms|Assumptions)' "${WORK_DIRECTORY}/coqc.log" >&2 || true
    exit 1
fi

printf 'PASS  %s: %s proof(s), all closed under the global context\n' \
    "${base_name}" "${proof_count}"
