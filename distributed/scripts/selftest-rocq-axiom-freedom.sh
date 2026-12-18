#!/usr/bin/env bash
# Red observation for assert-rocq-proofs-are-axiom-free.sh.
#
# Four injections, one positive control.  The control is not a formality:
# four refusals prove nothing about a checker that refuses everything, and
# this repository has shipped exactly that mistake (a probe harness whose
# criterion was inverted reported four bypasses as green).
#
# Every mutation is applied to a COPY and is verified to have landed before
# its verdict is believed -- batch text replacement fails silently, and a
# mutation that never applied produces a green that means nothing.
#
# The two halves of the gate fail differently, so both are driven:
#   static   an Axiom, an Admitted, or a keyword the closed set does not
#            know stops the file before coqc is ever called
#   dynamic  a proof that IS accepted by coqc and still rests on an axiom
#            imported from the standard library.  Nothing in the static
#            pass can see that one; only Print Assumptions can.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODEL="${SCRIPT_DIRECTORY}/../formal-models/rocq/ClockWindowArithmetic.v"
GATE="${SCRIPT_DIRECTORY}/assert-rocq-proofs-are-axiom-free.sh"

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/rocq-axiom-selftest-XXXXXX")"
trap 'rm -rf "${WORK_DIRECTORY}"' EXIT

failures=0
checks=0

report() {
    # report <ok|bad> <message>
    checks=$((checks + 1))
    if [[ "$1" == "ok" ]]; then
        printf 'PASS  %s\n' "$2"
    else
        printf 'FAIL  %s\n' "$2" >&2
        failures=$((failures + 1))
    fi
}

mutate() {
    # mutate <name> <perl-expression> -> prints the mutated file's path
    local name="$1" expression="$2" copy="${WORK_DIRECTORY}/${1}.v"
    cp "${MODEL}" "${copy}"
    perl -0pi -e "${expression}" "${copy}"
    if cmp -s "${MODEL}" "${copy}"; then
        printf 'FAIL  mutation %s did not change the file; its verdict would be meaningless\n' \
            "${name}" >&2
        return 1
    fi
    printf '%s\n' "${copy}"
}

expect_red() {
    # expect_red <name> <perl-expression> <marker the failure must carry>
    local name="$1" expression="$2" marker="$3" copy status
    copy="$(mutate "${name}" "${expression}")" || {
        failures=$((failures + 1))
        checks=$((checks + 1))
        return
    }
    "${GATE}" "${copy}" >"${WORK_DIRECTORY}/${name}.log" 2>&1
    status=$?
    # The VERDICT is the gate's own exit code.  The marker only says WHICH
    # of the two halves refused, which matters because a static refusal
    # standing in for a dynamic one would leave Print Assumptions untested.
    if [[ "${status}" -eq 0 ]]; then
        report bad "${name}: the gate accepted it (exit 0)"
        return
    fi
    if grep -q "${marker}" "${WORK_DIRECTORY}/${name}.log"; then
        report ok "${name}: refused (exit ${status}) by the expected half"
    else
        report bad "${name}: refused (exit ${status}) but not by the expected half; wanted ${marker}"
        sed 's/^/        /' "${WORK_DIRECTORY}/${name}.log" >&2
    fi
}

# POSITIVE CONTROL first: if the untouched model does not pass, every
# refusal below is consistent with a gate that cannot say yes.
if "${GATE}" "${MODEL}" >"${WORK_DIRECTORY}/control.log" 2>&1; then
    report ok "positive control: the unmodified model passes"
else
    report bad "positive control: the unmodified model was refused -- every red below is meaningless"
    sed 's/^/        /' "${WORK_DIRECTORY}/control.log" >&2
fi

expect_red axiom \
    's{  Definition grace}{  Axiom convenient_assumption : quarter > 100.\n  Definition grace}' \
    'makes the proofs conditional'

# Admitted is refused by the static pass too, but through its in-proof
# branch, so the marker names the keyword rather than the axiom wording.
# (The first version of this case asserted the Axiom message and failed --
# the gate was right and the expectation was wrong, which is the whole
# reason a self-test judges the message and not only the exit code.)
expect_red admitted \
    's{    lia\.\n  Qed\.}{    lia.\n  Admitted.}' \
    'Admitted'

expect_red unknown_keyword \
    's{  Definition grace}{  Frobnicate the_widget.\n  Definition grace}' \
    'unclassifiable vernacular'

# The dynamic half: coqc accepts this file, and one theorem in it is true
# only because the standard library declares excluded middle as an axiom.
# No static scan of this file can see that.
expect_red classical_axiom \
    's{Open Scope Z_scope\.}{Require Import Classical.\nOpen Scope Z_scope.\n\nTheorem rests_on_excluded_middle : forall P : Prop, ~ ~ P -> P.\nProof. intros P; apply NNPP. Qed.}' \
    'closed under the'

printf '\n== rocq axiom-freedom self-test: %s/%s cases behaved as specified ==\n' \
    "$((checks - failures))" "${checks}"
if [[ "${failures}" -gt 0 ]]; then
    printf 'RED: %s case(s) did not\n' "${failures}" >&2
    exit 1
fi
