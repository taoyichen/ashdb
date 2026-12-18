#!/usr/bin/env bash
# domain gate: architecture (macro module boundaries and dependency direction)
#
# SEVEN checks.  The numbered list is reconciled against the number that
# actually ran, so adding a check without updating the header reddens:
#
#   1. re-extract the module graph FROM SOURCE
#   2. proposition set closure (every pred is checked and probed)
#   3. the propositions hold on the real graph      (all commands UNSAT)
#   4. the propositions are refutable and satisfiable (all commands SAT)
#   5. the committed facts match the regenerated ones
#   6. mutation fixtures redden exactly the declared assertion
#   7. every registered LEB128 decode site carries the one decision core
#
DECLARED_CHECKS=7
#
# WHY 1 IS FIRST AND UNCONDITIONAL.  The facts are regenerated on every run
# and never read from the checked-in copy.  A gate that model-checks a stale
# fact file is green about yesterday's code -- precisely the decorative hook
# this project keeps catching.  Check 5 then compares the regenerated file
# with the committed one, so drift is visible as a red gate rather than as a
# silently-refreshed artefact.
#
# WHY 4 EXISTS.  Checks 3's commands are all expected UNSAT.  A tautology is
# also UNSAT.  Check 4 runs the SAME predicates (imported from the same file,
# so they cannot drift apart) over an open 24-atom universe and requires a
# counterexample for each: proof that check 3's green is a fact about ashdb
# and not about the shape of the formula.
#
# WHY 6 EXISTS.  Checks 3 and 4 are both about the FORMULAS.  Neither says
# the extractor is still wired to the source: an extractor that stopped
# reading src/ and echoed a constant graph would keep 3 green and 4 green.
# Check 6 changes one line of real Rust (and one line of Cargo.toml) in a
# sandbox copy and requires the named assertion to turn SAT -- the only
# evidence that source -> extraction -> Alloy is actually one chain.
#
# Measured on one machine: clippy over the zero-dependency crate ~1 s,
# both Alloy runs ~7 s, the mutation fixtures ~60 s (each builds and
# clippy-checks its own sandbox).  Long runs can go through
# verification/scripts/heavy-slot-broker.sh.
set -uo pipefail

DOMAIN_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPOSITORY_ROOT="$(cd "${DOMAIN_DIRECTORY}/../../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

MODEL_DIRECTORY="${DOMAIN_DIRECTORY}/models/alloy"
FACTS_FILE="${MODEL_DIRECTORY}/ModuleDependenciesFacts.als"
SCRIPT_DIRECTORY="${DOMAIN_DIRECTORY}/scripts"
SHARED_CHECKERS="${REPOSITORY_ROOT}/verification/scripts"

# A dedicated target directory so this gate does not share the repository
# target/ with a concurrent cargo test.
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-${TMPDIR:-/tmp}/ashdb-architecture-gate-target}"

ALLOY_OUTPUT_DIRECTORY="$(mktemp -d)"
trap 'rm -rf "$ALLOY_OUTPUT_DIRECTORY"' EXIT

executed=0
failed=0

run_check() {
    local name="$1"
    shift
    executed=$((executed + 1))
    printf '\n--- [%d] %s ---\n' "${executed}" "${name}"
    if "$@"; then
        printf '    PASS  %s\n' "${name}"
    else
        failed=$((failed + 1))
        printf '    FAIL  %s\n' "${name}" >&2
    fi
}

run_alloy() {
    # $1 = model file name, $2.. = assert-alloy-verdicts.py arguments
    local model_name="$1"
    shift
    local output="${ALLOY_OUTPUT_DIRECTORY}/${model_name%.als}"
    if ! alloy exec -f -o "${output}" "${MODEL_DIRECTORY}/${model_name}" \
        >"${output}.log" 2>&1; then
        echo "alloy exec failed for ${model_name}:" >&2
        tail -40 "${output}.log" >&2
        return 1
    fi
    sed -n '/^[0-9][0-9]\./p' "${output}.log"
    python3 "${SHARED_CHECKERS}/assert-alloy-verdicts.py" \
        --model "${MODEL_DIRECTORY}/${model_name}" \
        --receipt "${output}/receipt.json" \
        "$@"
}

assert_facts_are_committed() {
    # Untracked as well as modified: `git diff` alone would say nothing about
    # a facts file that was never added.
    local status
    status="$(git status --porcelain -- "${FACTS_FILE}")"
    if [[ -n "${status}" ]]; then
        echo "regenerated facts differ from the committed copy:" >&2
        echo "${status}" >&2
        git --no-pager diff --stat -- "${FACTS_FILE}" >&2 || true
        echo "the model was just checked against a graph that is not the" >&2
        echo "committed one -- commit the regenerated facts." >&2
        return 1
    fi
    echo "  committed facts are byte-identical to the regenerated ones"
    return 0
}

run_check "re-extract the module graph from source" \
    python3 "${SCRIPT_DIRECTORY}/extract-module-graph.py" --output "${FACTS_FILE}"

run_check "proposition set closure" \
    python3 "${SHARED_CHECKERS}/assert-every-proposition-is-checked.py" \
    --signatures "${MODEL_DIRECTORY}/ModuleDependenciesSignatures.als" \
    --checked "${MODEL_DIRECTORY}/ModuleDependencies.als" \
    --probe "${MODEL_DIRECTORY}/ModuleDependenciesRefutability.als" \
    --exempt "CorpusIsNonVacuous=a witness conjoined into every A-check, not a proposition about the code"

run_check "propositions hold on the real graph" \
    run_alloy ModuleDependencies.als \
    --expect check=unsat --minimum-commands 8

run_check "propositions are refutable and satisfiable" \
    run_alloy ModuleDependenciesRefutability.als \
    --expect check=sat --expect run=sat --minimum-commands 16

run_check "committed facts match the regenerated ones" \
    assert_facts_are_committed

run_check "mutation fixtures redden exactly the declared assertion" \
    python3 "${SCRIPT_DIRECTORY}/architecture-mutation-fixtures.py"

# Chronicle carries a second implementation of the engine's varint decoder,
# because it must hash each byte as it reads it.  This gate checks that both
# sites still carry the same decision core.
#
# It is deliberately NOT an Alloy proposition: there is no graph to reason
# over, only a closed table reconciled against text.  Wrapping that in a
# model would add a formalism without adding a fact.
run_check "registered decode sites carry the one decision core" \
    python3 "${SCRIPT_DIRECTORY}/assert-decode-cores-agree.py" \
    --registry "${DOMAIN_DIRECTORY}/decode-implementation-sites.txt" \
    --repository-root "${REPOSITORY_ROOT}"

if [[ "${executed}" -ne "${DECLARED_CHECKS}" ]]; then
    printf '\nGATE FAIL: header declares %d checks but %d ran -- update the header\n' \
        "${DECLARED_CHECKS}" "${executed}" >&2
    failed=$((failed + 1))
fi

printf '\n===== architecture domain gate: %d checks run, %d failed =====\n' \
    "${executed}" "${failed}"
[[ "${failed}" -eq 0 ]] || exit 1
