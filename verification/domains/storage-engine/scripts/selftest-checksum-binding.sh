#!/usr/bin/env bash
# Paired red observation for the CRC-32 extraction-oracle binding.
#
# WHY IT EXISTS.  run-domain-gate.sh being green proves nothing on its
# own: a differential that compares nothing also passes.  R3 says a gate
# that has never been seen RED does not exist.  This script deliberately
# breaks src/checksum.rs, the MODEL, and once the differential test itself,
# and requires the domain gate to FAIL each time.
#
# WHAT THE VERDICT IS.  The gate's own EXIT CODE, never a grep on its
# output -- this project has produced four false greens by reading a
# pipeline's exit status instead of the thing under test.  The log is
# then inspected only to confirm it went red for the RIGHT REASON, which
# is a refinement of the verdict, not the verdict.
#
# WHERE IT RUNS.  In a throwaway extraction of HEAD outside the
# repository, never in the shared working tree: three other sessions are
# live at HEAD and a mutation window in src/ would be visible to them.
# The cost is that only COMMITTED code is exercised, which is what a red
# observation should be citing anyway.
set -uo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

if SCRATCH_ROOT="$("${REPOSITORY_ROOT}/verification/scripts/scratch-ramdisk.sh" path 2>/dev/null)"; then
    :
else
    SCRATCH_ROOT="${TMPDIR:-/tmp}"
fi
ARENA="${SCRATCH_ROOT}/storage-engine-checksum-selftest"
PRISTINE="${ARENA}/pristine"
WORK="${ARENA}/work"

HEAD_HASH="$(git rev-parse HEAD)"

# --- the mutation table ------------------------------------------------
# Parallel arrays.  DECLARED_MUTATIONS is checked against the number
# actually applied, so a row added without updating the count is red.
DECLARED_MUTATIONS=9

mutation_names=()
mutation_files=()
mutation_before=()
mutation_after=()
mutation_reason=()

add_mutation() {
    mutation_names+=("$1")
    mutation_files+=("$2")
    mutation_before+=("$3")
    mutation_after+=("$4")
    mutation_reason+=("$5")
}

# 1. The generator polynomial itself.
add_mutation \
    "generator-polynomial-one-bit-off" \
    "src/checksum.rs" \
    'const POLYNOMIAL: u32 = 0xEDB8_8320;' \
    'const POLYNOMIAL: u32 = 0xEDB8_8321;' \
    "the checksum differential test failed"

# 2. The byte-at-a-time remainder path.
add_mutation \
    "remainder-path-shifts-seven" \
    "src/checksum.rs" \
    'crc = (crc >> 8) ^ TABLES[0][((crc ^ u32::from(byte)) & 0xFF) as usize];' \
    'crc = (crc >> 7) ^ TABLES[0][((crc ^ u32::from(byte)) & 0xFF) as usize];' \
    "the checksum differential test failed"

# 3. FAST-PATH-ONLY mutation: swaps two slicing-by-8 tables, which changes
#    nothing for messages shorter than eight bytes.  It is the probe that
#    proves the corpus really drives long inputs and not just short ones.
add_mutation \
    "slicing-by-eight-table-swapped" \
    "src/checksum.rs" \
    'crc = TABLES[7][(low & 0xFF) as usize]' \
    'crc = TABLES[6][(low & 0xFF) as usize]' \
    "the checksum differential test failed"

# 4. The final complement.
add_mutation \
    "final-complement-dropped" \
    "src/checksum.rs" \
    '    !crc32_update(!0u32, bytes)' \
    '    crc32_update(!0u32, bytes)' \
    "the checksum differential test failed"

# 5. MODEL-SIDE, aimed at detection capability: repoint the model at the
#    reflected CRC-16/ARC generator.  The published check vectors and the
#    burst independence fact must both refuse it.
add_mutation \
    "model-repointed-at-a-degree-sixteen-generator" \
    "verification/domains/storage-engine/models/rocq/Checksum.v" \
    'Definition polynomial : word := 3988292384.' \
    'Definition polynomial : word := 40961.' \
    "coqc Checksum.v failed"

# 6. MODEL-SIDE, aimed at the sharpness of the detection claim: widen the
#    burst window by one bit.  If 32 were not the exact limit this would
#    still pass, and the computed fact would be worth nothing.
add_mutation \
    "burst-window-widened-to-thirty-three" \
    "verification/domains/storage-engine/models/rocq/Checksum.v" \
    'forallb (fun r => vectors_are_independent (burst_window_vectors 32 r)) (seq 0 8).' \
    'forallb (fun r => vectors_are_independent (burst_window_vectors 33 r)) (seq 0 8).' \
    "coqc Checksum.v failed"

# 8. MODEL-SIDE, aimed at the NEW bridge: shift the window by one byte.
#    burst_window_vectors's formula was derived by hand and the bridge ties
#    it to the CRC of an actual byte pattern; if that tie is loose, this
#    off-by-one goes unnoticed and the burst theorem is about the wrong
#    windows.  the_burst_basis_matches_everywhere must refuse it.
add_mutation \
    "burst-window-byte-count-off-by-one" \
    "verification/domains/storage-engine/models/rocq/Checksum.v" \
    'Definition window_byte_count (r : nat) : nat := S (Nat.div (r + 31) 8).' \
    'Definition window_byte_count (r : nat) : nat := S (Nat.div (r + 32) 8).' \
    "coqc Checksum.v failed"

# 9. MODEL-SIDE, aimed at the design decision the bridge rests on: break
#    the UNVERIFIED inverse search by augmenting with zeros instead of the
#    identity.  The claim being tested is "a bug in the search cannot
#    produce a false theorem, only a failed check" -- so the file must stop
#    compiling, at every_burst_window_is_certified, rather than quietly
#    proving something.
add_mutation \
    "inverse-search-augmented-with-zeros" \
    "verification/domains/storage-engine/models/rocq/Checksum.v" \
    '  let augmented := map (fun i => (nth i rows 0, 2 ^ N.of_nat i)) (seq 0 32) in' \
    '  let augmented := map (fun i => (nth i rows 0, 0)) (seq 0 32) in' \
    "coqc Checksum.v failed"

# 7. VACUITY probe, aimed at the harness rather than the code: make the
#    differential test skip.  tests/checksum_differential.rs PASSES when it
#    skips, so `cargo test` stays green under it and only the gate's
#    receipt check stands between that and a false green.
add_mutation \
    "differential-test-skips-silently" \
    "tests/checksum_differential.rs" \
    '    let corpus_path = std::env::var("ASHDB_CHECKSUM_CORPUS").ok();' \
    '    let corpus_path: Option<String> = None;' \
    "no checksum receipt at"

# --- machinery ---------------------------------------------------------
applied=0
failures=0

fail() {
    failures=$((failures + 1))
    printf 'CHECKSUM-BINDING-SELFTEST FAIL: %s\n' "$*" >&2
}

rm -rf "${ARENA}"
mkdir -p "${PRISTINE}" || {
    echo "cannot create ${PRISTINE}" >&2
    exit 1
}
if ! git archive HEAD | tar -x -C "${PRISTINE}"; then
    echo "CHECKSUM-BINDING-SELFTEST FAIL: could not extract HEAD into ${PRISTINE}" >&2
    exit 1
fi
cp -R "${PRISTINE}" "${WORK}" || {
    echo "cannot copy pristine tree" >&2
    exit 1
}

# Baseline: the gate must be GREEN on the unmutated tree, otherwise every
# red below would be uninformative.
printf '\n=== baseline: unmutated HEAD %s ===\n' "${HEAD_HASH}"
if "${WORK}/verification/domains/storage-engine/scripts/run-domain-gate.sh" >"${ARENA}/baseline.log" 2>&1; then
    printf '    GREEN as required\n'
else
    fail "the gate is not green on unmutated HEAD -- nothing below means anything"
    sed -n '1,40p' "${ARENA}/baseline.log" >&2
fi

for index in "${!mutation_names[@]}"; do
    name="${mutation_names[${index}]}"
    file="${mutation_files[${index}]}"
    before="${mutation_before[${index}]}"
    after="${mutation_after[${index}]}"
    reason="${mutation_reason[${index}]}"

    printf '\n=== mutation %d: %s (%s) ===\n' "$((index + 1))" "${name}" "${file}"

    original_digest="$(shasum -a 256 "${PRISTINE}/${file}" | awk '{print $1}')"

    # Apply by exact string replacement, then PROVE it landed: this
    # project has been bitten by silent no-op replacements more than once.
    #
    # Apply AND verify inside one python program on purpose.  This step
    # was originally "python replaces, grep -F verifies", and grep -F
    # given a MULTI-LINE pattern treats each line as a separate
    # alternative -- so the statement-reordering mutation below, whose
    # moved line still occurs elsewhere in the file, was reported as
    # "original text is still present" and silently skipped (observed
    # 2026-08-20, caught only because the applied-count tally is checked).
    # Substring identity is not a line-oriented question; keep grep out.
    if ! MUTATION_BEFORE="${before}" MUTATION_AFTER="${after}" python3 - "${WORK}/${file}" <<'PY'; then
import os, sys, pathlib
path = pathlib.Path(sys.argv[1])
before = os.environ["MUTATION_BEFORE"]
after = os.environ["MUTATION_AFTER"]
text = path.read_text()
occurrences = text.count(before)
if occurrences != 1:
    raise SystemExit(f"target text occurs {occurrences} times, expected exactly 1")
path.write_text(text.replace(before, after))
verified = path.read_text()
if after not in verified:
    raise SystemExit("replacement text is absent from the file after the edit")
if before in verified:
    raise SystemExit("original text is still present after the edit")
print(f"    applied and read back ({len(before)} chars -> {len(after)} chars)")
PY
        fail "${name}: could not apply the mutation"
        continue
    fi
    applied=$((applied + 1))

    "${WORK}/verification/domains/storage-engine/scripts/run-domain-gate.sh" \
        >"${ARENA}/mutation-$((index + 1)).log" 2>&1
    gate_status=$?

    if [[ "${gate_status}" -eq 0 ]]; then
        fail "${name}: the gate stayed GREEN under a deliberate defect"
    else
        if grep -qF -- "${reason}" "${ARENA}/mutation-$((index + 1)).log"; then
            printf '    RED as required (gate exit %d, reason matched: %s)\n' "${gate_status}" "${reason}"
        else
            fail "${name}: the gate went red (exit ${gate_status}) but not for the expected reason '${reason}'"
            grep '^STORAGE-ENGINE GATE FAIL' "${ARENA}/mutation-$((index + 1)).log" >&2
        fi
    fi

    cp "${PRISTINE}/${file}" "${WORK}/${file}"
    restored_digest="$(shasum -a 256 "${WORK}/${file}" | awk '{print $1}')"
    if [[ "${restored_digest}" != "${original_digest}" ]]; then
        fail "${name}: ${file} was not restored byte for byte"
    fi
done

if [[ "${applied}" -ne "${DECLARED_MUTATIONS}" ]]; then
    fail "header declares ${DECLARED_MUTATIONS} mutations but ${applied} were applied"
fi

# The shared working tree must be untouched by all of the above.
# Captured into a variable rather than substituted into the test, so that a
# FAILING `git status` is distinguishable from a CLEAN one.  Inside `[[ -n
# "$(...)" ]]` the two are identical -- both produce the empty string -- and
# the selftest would have reported "working tree unchanged" because its check
# broke.  That is the same fail-open shape this campaign keeps finding
# elsewhere, in the script whose whole job is to catch it.
working_tree_changes=$(git status --porcelain -- src tests/checksum_differential.rs verification/domains/storage-engine/models/rocq)
git_status_exit=$?
if [[ "${git_status_exit}" -ne 0 ]]; then
    fail "git status exited ${git_status_exit} -- the working-tree check did not run"
elif [[ -n "${working_tree_changes}" ]]; then
    fail "the repository working tree changed during the selftest"
    printf '%s\n' "${working_tree_changes}" >&2
fi

printf '\n===== checksum binding selftest: %d mutations, %d failed (HEAD %s) =====\n' \
    "${applied}" "${failures}" "${HEAD_HASH}"
[[ "${failures}" -eq 0 ]] || exit 1
