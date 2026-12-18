#!/usr/bin/env bash
# Paired red observation for the src/format.rs test-vector-corpus binding.
#
# WHY IT EXISTS.  run-domain-gate.sh being green proves nothing on its
# own: a differential that compares nothing also passes.  R3 says a gate
# that has never been seen RED does not exist.  This script deliberately
# breaks src/format.rs, the MODEL, and once the replay test itself,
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
ARENA="${SCRATCH_ROOT}/storage-engine-format-selftest"
PRISTINE="${ARENA}/pristine"
WORK="${ARENA}/work"

HEAD_HASH="$(git rev-parse HEAD)"

# --- the mutation table ------------------------------------------------
# Parallel arrays.  DECLARED_MUTATIONS is checked against the number
# actually applied, so a row added without updating the count is red.
DECLARED_MUTATIONS=7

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

# 1. The unknown-flag guard: accept a bit the format reserves.
add_mutation \
    "unknown-flag-guard-widened" \
    "src/format.rs" \
    'if flags & !(FLAG_TOMBSTONE | FLAG_EXTERNAL) != 0 {' \
    'if flags & !(FLAG_TOMBSTONE | FLAG_EXTERNAL | 0x04) != 0 {' \
    "the format corpus replay failed"

# 2. The bounds test in take(): off by one, so a record may read one byte
#    past the end of its buffer.
add_mutation \
    "take-bounds-off-by-one" \
    "src/format.rs" \
    'if end > buf.len() {' \
    'if end > buf.len() + 1 {' \
    "the format corpus replay failed"

# 3. The usize overflow guard: wrapping_add cannot fail, so a hostile
#    length field stops being reported as LengthOverflow.
add_mutation \
    "checked-add-becomes-wrapping" \
    "src/format.rs" \
    '    let end = pos
        .checked_add(n)
        .ok_or_else(|| Error::Corrupt("length overflow".into()))?;' \
    '    let end = Some(pos.wrapping_add(n))
        .ok_or_else(|| Error::Corrupt("length overflow".into()))?;' \
    "the format corpus replay failed"

# 4. Key and value length fields swapped.  Both are varints, so this is
#    invisible whenever they happen to be equal -- the corpus has to carry
#    records where they differ.
add_mutation \
    "key-and-value-lengths-swapped" \
    "src/format.rs" \
    '    let klen = decode_len(buf, pos)?;
    let vlen = decode_len(buf, pos)?;' \
    '    let vlen = decode_len(buf, pos)?;
    let klen = decode_len(buf, pos)?;' \
    "the format corpus replay failed"

# 5. The timestamp width.  Only the parsed class can see this, which is why
#    that class was widened from 14 vectors to 206 before this table existed.
add_mutation \
    "timestamp-read-from-the-wrong-offset" \
    "src/format.rs" \
    'let ts = u64::from_le_bytes(take(buf, pos, 8)?.try_into().unwrap());' \
    'let ts = u64::from_le_bytes(take(buf, pos, 8)?.try_into().unwrap()).rotate_left(8);' \
    "the format corpus replay failed"

# 6. MODEL-SIDE: shrink the corpus so a whole outcome class falls below the
#    declared minimum.  The gate must refuse a corpus that stopped covering.
add_mutation \
    "corpus-loses-its-hostile-buffers" \
    "verification/domains/storage-engine/models/rocq/Format.v" \
    '    ++ hostile_buffers
    ++ flag_probes.' \
    '    ++ flag_probes.' \
    "coqc Format.v failed"

# 7. VACUITY probe, aimed at the harness: make the replay skip.  The test
#    PASSES when it skips, so `cargo test` stays green and only the gate's
#    receipt check stands between that and a false green.
add_mutation \
    "corpus-replay-skips-silently" \
    "tests/format_corpus.rs" \
    '    let corpus_path = std::env::var("ASHDB_FORMAT_CORPUS").ok();' \
    '    let corpus_path: Option<String> = None;' \
    "no format receipt at"

# --- machinery ---------------------------------------------------------
applied=0
failures=0

fail() {
    failures=$((failures + 1))
    printf 'FORMAT-BINDING-SELFTEST FAIL: %s\n' "$*" >&2
}

rm -rf "${ARENA}"
mkdir -p "${PRISTINE}" || {
    echo "cannot create ${PRISTINE}" >&2
    exit 1
}
if ! git archive HEAD | tar -x -C "${PRISTINE}"; then
    echo "FORMAT-BINDING-SELFTEST FAIL: could not extract HEAD into ${PRISTINE}" >&2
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
working_tree_changes=$(git status --porcelain -- src tests/format_corpus.rs verification/domains/storage-engine/models/rocq)
git_status_exit=$?
if [[ "${git_status_exit}" -ne 0 ]]; then
    fail "git status exited ${git_status_exit} -- the working-tree check did not run"
elif [[ -n "${working_tree_changes}" ]]; then
    fail "the repository working tree changed during the selftest"
    printf '%s\n' "${working_tree_changes}" >&2
fi

printf '\n===== format binding selftest: %d mutations, %d failed (HEAD %s) =====\n' \
    "${applied}" "${failures}" "${HEAD_HASH}"
[[ "${failures}" -eq 0 ]] || exit 1
