#!/usr/bin/env bash
# domain gate: chronicle (content-addressed version control on ashdb)
#
# NINE checks.  The numbered list is reconciled against the number that
# actually ran, so adding one without updating the header reddens:
#
#   1. re-extract chronicle's object schema FROM SOURCE
#   2. proposition set closure (every pred is checked and probed)
#   3. the propositions hold on the real schema      (all commands UNSAT)
#   4. the propositions are refutable / hypotheses load-bearing (all SAT)
#   5. signature-level analysis holds            (all commands UNSAT)
#   6. the Promela crash model + its 3 mutations
#   7. write-path-only guarantee registry closure
#   8. the committed facts match the regenerated ones
#   9. mutation fixtures behave exactly as declared
#
DECLARED_CHECKS=9
#
# INPUT SURFACE.  The extractor reads src/bin/chronicle/*.rs and nothing
# else (the session contract section 7b).  Every input belongs to this domain, so a
# sibling session's commit cannot redden check 5 -- the failure mode s3 hit
# in the architecture domain and had promoted into the contract.
#
# WHY 4 EXISTS.  Check 3's commands are all expected UNSAT, and so is a
# tautology.  Check 4 runs the SAME predicates -- imported from the same
# definition site, so they cannot drift -- over an open universe and
# requires a counterexample for each schema proposition.  The two GC
# propositions are structural THEOREMS, valid in every model by design; for
# those the probe instead demands that the hypotheses be jointly
# satisfiable over a non-trivial graph and that each hypothesis be
# load-bearing.  (Demanding refutability of those two was this model's own
# first mistake; the probe caught it.)
#
# RESOURCE NOTE (the session contract section 5): no heavy slot.  Measured on this
# machine: extraction well under a second (no cargo build -- the schema
# comes from tree-sitter), the checked model ~18 s, the probe ~3 s.
set -uo pipefail

DOMAIN_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPOSITORY_ROOT="$(cd "${DOMAIN_DIRECTORY}/../../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

MODEL_DIRECTORY="${DOMAIN_DIRECTORY}/models/alloy"
FACTS_FILE="${MODEL_DIRECTORY}/ChronicleObjectsFacts.als"
SCRIPT_DIRECTORY="${DOMAIN_DIRECTORY}/scripts"
# Shared checkers live in verification/scripts (the pipeline domain), not in
# any single verification domain: a checker called by two domains must not be
# owned by one of them, or an edit in that domain reddens the other's gate.
# the session contract section 7c.
SHARED_CHECKERS="${REPOSITORY_ROOT}/verification/scripts"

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
    local status
    status="$(git status --porcelain -- "${FACTS_FILE}")"
    if [[ -n "${status}" ]]; then
        echo "regenerated facts differ from the committed copy:" >&2
        echo "${status}" >&2
        git --no-pager diff -- "${FACTS_FILE}" >&2 || true
        echo "the model was just checked against a schema that is not the" >&2
        echo "committed one -- commit the regenerated facts." >&2
        return 1
    fi
    echo "  committed facts are byte-identical to the regenerated ones"
    return 0
}

run_check "re-extract chronicle's object schema from source" \
    python3 "${SCRIPT_DIRECTORY}/extract-chronicle-facts.py" --output "${FACTS_FILE}"

# This domain checks its propositions across TWO modules: the ones about the
# extracted schema in ChronicleObjects.als, and the universal ones in
# ChronicleSignatureLevelAnalysis.als (which cannot live in the first,
# because the facts pin their antecedents and the implications would be
# vacuous there).  The shared closure checker takes a single --checked path,
# so it is handed their concatenation: "what is checked" is the union, and
# the checker only scans the text for names.
CHECKED_UNION="${ALLOY_OUTPUT_DIRECTORY}/checked-union.als"
cat "${MODEL_DIRECTORY}/ChronicleObjects.als" \
    "${MODEL_DIRECTORY}/ChronicleSignatureLevelAnalysis.als" >"${CHECKED_UNION}"

run_check "proposition set closure" \
    python3 "${SHARED_CHECKERS}/assert-every-proposition-is-checked.py" \
    --signatures "${MODEL_DIRECTORY}/ChronicleObjectsSignatures.als" \
    --checked "${CHECKED_UNION}" \
    --probe "${MODEL_DIRECTORY}/ChronicleObjectsRefutability.als" \
    --exempt "CorpusIsNonVacuous=a witness conjoined into every C-check, not a proposition about the code" \
    --exempt "NonTrivialCollectionScenario=the probe's non-vacuity witness for the two GC theorems: hypotheses jointly satisfiable over a graph of at least three reachable objects from which something was really collected"

run_check "propositions hold on the real schema" \
    run_alloy ChronicleObjects.als \
    --expect check=unsat --minimum-commands 8

run_check "propositions are refutable / hypotheses load-bearing" \
    run_alloy ChronicleObjectsRefutability.als \
    --expect check=sat --expect run=sat --minimum-commands 20

# Which parts of the restore fence are DEFENCE IN DEPTH.  These are
# universal claims ("this rejection could be dropped and content still could
# not escape"), so their commands must be UNSAT and cannot share a file with
# the probe's SAT ones.  No facts are opened: the facts pin EnforcedRejection
# to all four rejections, so a hypothesis about a smaller set would be
# vacuously true there.
run_check "signature-level analysis" \
    run_alloy ChronicleSignatureLevelAnalysis.als \
    --expect check=unsat --minimum-commands 3

# The Alloy models are all STRUCTURAL: they say what a well-formed
# repository looks like, not what survives a SIGKILL halfway through
# publishing one.  Promela covers that, with three mutations that must each
# break exactly one property.
run_check "Promela crash-state model" \
    python3 "${SCRIPT_DIRECTORY}/run-promela-crash-model.py"

# The registry names, per guarantee, the command whose SAT verdict shows
# what falls and the command whose UNSAT verdict shows what stands.  This
# reconciles rows against the model's atoms in both directions AND against
# the verdicts this very run recorded, so a row cannot cite a demonstration
# that never happened.
run_check "write-path-only guarantee registry closure" \
    python3 "${SCRIPT_DIRECTORY}/assert-write-path-only-guarantee-registry.py" \
    --registry "${DOMAIN_DIRECTORY}/write-path-only-guarantees.txt" \
    --facts "${FACTS_FILE}" \
    --checked-model "${MODEL_DIRECTORY}/ChronicleObjects.als" \
    --probe-model "${MODEL_DIRECTORY}/ChronicleObjectsRefutability.als" \
    --checked-receipt "${ALLOY_OUTPUT_DIRECTORY}/ChronicleObjects/receipt.json" \
    --probe-receipt "${ALLOY_OUTPUT_DIRECTORY}/ChronicleObjectsRefutability/receipt.json"

run_check "committed facts match the regenerated ones" \
    assert_facts_are_committed

# WHY 6 EXISTS.  Checks 3 and 4 are both about the FORMULAS.  An extractor
# that stopped reading src/bin/chronicle and echoed a constant schema would
# keep both green forever.  Check 6 changes one line of real Rust in a
# sandbox copy -- and `cargo check`s it, so it is a state the crate would
# really build in -- and requires the named assertion to turn SAT, or the
# extractor to DIE where it is written to refuse an unfamiliar schema.
run_check "mutation fixtures behave exactly as declared" \
    python3 "${SCRIPT_DIRECTORY}/chronicle-mutation-fixtures.py"

if [[ "${executed}" -ne "${DECLARED_CHECKS}" ]]; then
    printf '\nGATE FAIL: header declares %d checks but %d ran -- update the header\n' \
        "${DECLARED_CHECKS}" "${executed}" >&2
    failed=$((failed + 1))
fi

printf '\n===== chronicle domain gate: %d checks run, %d failed =====\n' \
    "${executed}" "${failed}"
[[ "${failed}" -eq 0 ]] || exit 1
