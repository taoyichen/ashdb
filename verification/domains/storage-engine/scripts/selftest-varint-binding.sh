#!/usr/bin/env bash
# Paired red observation for the varint extraction-oracle binding.
#
# WHY IT EXISTS.  run-domain-gate.sh being green proves nothing on its
# own: a differential that compares nothing also passes.  R3 says a gate
# that has never been seen RED does not exist.  This script deliberately
# breaks src/varint.rs (and, once, the differential test itself) and
# requires the domain gate to FAIL each time.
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
ARENA="${SCRATCH_ROOT}/storage-engine-binding-selftest"
PRISTINE="${ARENA}/pristine"
WORK="${ARENA}/work"

HEAD_HASH="$(git rev-parse HEAD)"

# --- the mutation table ------------------------------------------------
# Parallel arrays.  DECLARED_MUTATIONS is checked against the number
# actually applied, so a row added without updating the count is red.
DECLARED_MUTATIONS=6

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

# 1. The continuation bit itself.
add_mutation \
    "continuation-bit-off-by-one" \
    "src/varint.rs" \
    'out.push(b | 0x80);' \
    'out.push(b | 0x40);' \
    "the differential test failed"

# 2. The tenth byte's payload guard: 1 -> 2 lets 2^64 and beyond decode.
add_mutation \
    "tenth-byte-payload-guard-widened" \
    "src/varint.rs" \
    'if shift > 63 || (shift == 63 && (b & 0x7f) > 1) {' \
    'if shift > 63 || (shift == 63 && (b & 0x7f) > 2) {' \
    "the differential test failed"

# 3. Group width on the decode side.
add_mutation \
    "decode-shift-step-eight" \
    "src/varint.rs" \
    '        shift += 7;' \
    '        shift += 8;' \
    "the differential test failed"

# 4. Group width on the encode side.
add_mutation \
    "encode-group-six-bits" \
    "src/varint.rs" \
    'let b = (v & 0x7f) as u8;' \
    'let b = (v & 0x3f) as u8;' \
    "the differential test failed"

# 5. CURSOR-ONLY mutation: every returned VALUE stays correct; only the
#    number of bytes consumed on an overflow changes.  If the
#    differential compared values alone this one would sail through, so
#    it is the probe that proves `consumed` is really being compared.
add_mutation \
    "cursor-not-advanced-past-the-overflowing-byte" \
    "src/varint.rs" \
    '        *pos += 1;
        if shift > 63 || (shift == 63 && (b & 0x7f) > 1) {
            return Err(Error::Corrupt("varint overflows u64".into()));
        }' \
    '        if shift > 63 || (shift == 63 && (b & 0x7f) > 1) {
            return Err(Error::Corrupt("varint overflows u64".into()));
        }
        *pos += 1;' \
    "the differential test failed"

# 6. VACUITY probe, aimed at the harness rather than the code: make the
#    differential test skip.  tests/varint_differential.rs passes when it
#    skips, so `cargo test` stays green -- check 9 (the receipt) is the
#    only thing standing between that and a false green.  This is the row
#    that proves it stands.
add_mutation \
    "differential-test-skips-silently" \
    "tests/varint_differential.rs" \
    '    let corpus_path = std::env::var("ASHDB_VARINT_CORPUS").ok();' \
    '    let corpus_path: Option<String> = None;' \
    "no receipt at"

# --- machinery ---------------------------------------------------------
applied=0
failures=0

fail() {
    failures=$((failures + 1))
    printf 'BINDING-SELFTEST FAIL: %s\n' "$*" >&2
}

rm -rf "${ARENA}"
mkdir -p "${PRISTINE}" || {
    echo "cannot create ${PRISTINE}" >&2
    exit 1
}
if ! git archive HEAD | tar -x -C "${PRISTINE}"; then
    echo "BINDING-SELFTEST FAIL: could not extract HEAD into ${PRISTINE}" >&2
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
working_tree_changes=$(git status --porcelain -- src tests/varint_differential.rs)
git_status_exit=$?
if [[ "${git_status_exit}" -ne 0 ]]; then
    fail "git status exited ${git_status_exit} -- the working-tree check did not run"
elif [[ -n "${working_tree_changes}" ]]; then
    fail "the repository working tree changed during the selftest"
    printf '%s\n' "${working_tree_changes}" >&2
fi

printf '\n===== varint binding selftest: %d mutations, %d failed (HEAD %s) =====\n' \
    "${applied}" "${failures}" "${HEAD_HASH}"
[[ "${failures}" -eq 0 ]] || exit 1
