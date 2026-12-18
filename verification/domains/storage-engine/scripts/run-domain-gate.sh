#!/usr/bin/env bash
# Domain gate for storage-engine.  Wired into
# verification/scripts/run-all-domain-gates.sh, which looks for exactly
# this path.
#
# It runs the whole model -> code chain for EVERY model this domain owns
# and fails if any link breaks.  Per model:
#
#   a. Rocq model compiles                       coqc <Model>.v
#   b. every proof is closed under the global    Print Assumptions over every
#      context (no Admitted, no Axiom)           EVERY proof in the file; the
#                                                vernacular list is closed, see
#                                                assert_every_proof_is_axiom_free
#   c. extraction to OCaml succeeds              coqc <Model>Extraction.v
#   d. the oracle builds                         ocamlfind ocamlopt
#   e. corpus generation succeeds                oracle corpus
#   f. the corpus is really as large as declared (walked INDEPENDENTLY, in
#      python, not trusted from the generator's own chatter)
#   g. the oracle runs over the corpus           oracle run
#   h. the Rust differential passes              cargo test --release
#   i. the receipt proves the differential was not vacuous: its counts must
#      equal the numbers python read out of the corpus
#
# Two models, nine checks each, plus one standing census:
#   1..9   varint     src/varint.rs
#   10..18 checksum   src/checksum.rs
#   19     duplicate-implementation census (see the script's own header for
#          what it can and cannot establish -- it proves it is still
#          looking, not that nothing is there)
#   20..21 Format.v compiles and is axiom-free
#   22..27 the Format test-vector-corpus binding: extract the corpus, build
#          the writer, emit it, check its size and class spread
#          INDEPENDENTLY, replay it against src/format.rs, and require a
#          receipt whose counts match.  src/format.rs became reachable when
#          src/lib.rs's `mod format;` was widened under the proved
#          visibility exemption -- an implementation tests cannot reach is
#          an implementation nobody can bind.
DECLARED_CHECKS=27

# Corpus minimum.  The model decides the vectors, so the gate checks the
# SIZE and the CLASS SPREAD from the emitted file rather than trusting the
# writer's own chatter -- a corpus that collapsed into one outcome must not
# read as a broad one.
FORMAT_MINIMUM_VECTORS=60000
FORMAT_MINIMUM_PER_CLASS=8

# WHY THE RECEIPTS EXIST.  Both differential tests pass with a printed
# notice when their environment variables are unset, so that a `cargo test`
# on a machine without Rocq does not fail.  That makes the TESTS fail-open
# on their own; this gate is what closes it.  Check i fails unless the test
# wrote a receipt whose counts match the corpus, so a silently-skipped
# differential is RED here.  (Verified: see selftest-varint-binding.sh's
# mutation 6 and selftest-checksum-binding.sh's, and the domain LEDGER.md.)

set -uo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
DOMAIN_ROOT="${REPOSITORY_ROOT}/verification/domains/storage-engine"
MODEL_DIRECTORY="${DOMAIN_ROOT}/models/rocq"
ORACLE_DIRECTORY="${DOMAIN_ROOT}/oracle"

# Corpus sizes.  These are the numbers the gate CLAIMS to run; check f
# proves each claim against the corpus itself.
VARINT_ENCODE_RANDOM_CASES=5000000
VARINT_DECODE_RANDOM_CASES=4000000
VARINT_EXHAUSTIVE_THREE_BYTE=1
VARINT_MINIMUM_TOTAL_CASES=30000000

CHECKSUM_MESSAGE_RANDOM_CASES=400000
CHECKSUM_CHAIN_RANDOM_CASES=400000
CHECKSUM_MINIMUM_MESSAGE_BYTES=50000000

CORPUS_SEED=20260820

cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

executed=0
failures=0

announce() {
    executed=$((executed + 1))
    printf '\n--- [%d/%d] %s\n' "${executed}" "${DECLARED_CHECKS}" "$1"
}

fail() {
    failures=$((failures + 1))
    printf 'STORAGE-ENGINE GATE FAIL: %s\n' "$*" >&2
}

# Build products live OUTSIDE the repository: they must never become
# untracked files that other gates then have to ignore.
if BUILD_ROOT="$("${REPOSITORY_ROOT}/verification/scripts/scratch-ramdisk.sh" path 2>/dev/null)"; then
    BUILD_DIRECTORY="${BUILD_ROOT}/storage-engine-domain-gate"
else
    BUILD_DIRECTORY="${TMPDIR:-/tmp}/ashdb-storage-engine-domain-gate"
fi
rm -rf "${BUILD_DIRECTORY}"
mkdir -p "${BUILD_DIRECTORY}" || {
    echo "cannot create ${BUILD_DIRECTORY}" >&2
    exit 1
}
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-${BUILD_DIRECTORY}/cargo-target}"

for tool in coqc ocamlfind cargo python3; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "STORAGE-ENGINE GATE FAIL: ${tool} not on PATH (refusing to pass without it)" >&2
        exit 1
    fi
done

cp "${MODEL_DIRECTORY}"/*.v "${BUILD_DIRECTORY}/"
cp "${ORACLE_DIRECTORY}"/*.ml "${BUILD_DIRECTORY}/"

# ---- the axiom-freedom check, and why its keyword list is CLOSED -------
#
# This check used to scrape '^(Theorem|Lemma|Example)'.  Rocq has more
# vernaculars than that, and on 2026-08-20 Checksum.v had THREE Corollary
# proofs -- including flipping_one_bit_of_any_message_changes_the_crc, a
# result the ledger cites as proved -- that the scrape never looked at.
# The count it printed (66) was true about the names it scraped and silent
# about the ones it did not, which is the shape of every failure this
# campaign keeps finding.
#
# Widening the list is not the fix; a wider list is still a list.  The fix
# is the CLOSURE check below: every line-initial vernacular in the file
# must fall in one of the three sets, so a proof written with a keyword
# this gate has never heard of makes it RED instead of invisible.
PROOF_VERNACULARS='Theorem|Lemma|Corollary|Remark|Fact|Proposition|Property|Example'
# Declaring any of these introduces an assumption, which is exactly what
# "closed under the global context" is supposed to rule out.
ASSUMPTION_VERNACULARS='Axiom|Parameter|Conjecture|Hypothesis|Variable|Admitted'
# Everything else these files legitimately use.  Membership here is a claim
# that the vernacular introduces NO proof obligation.
BENIGN_VERNACULARS='Definition|Fixpoint|Inductive|CoInductive|Record|Notation|Reserved|From|Require|Import|Export|Include|Local|Global|Section|End|Module|Proof|Qed|Defined|Abort|Set|Unset|Arguments|Extraction|Extract|Separate|Recursive|Hint|Opaque|Transparent|Ltac|Instance|Existing|Class|Coercion|Context|Print|Compute|Check|Search|Open|Close|Declare|Scope|Add|Generalizable|Derive|Register|Let|Time|Program|Next|Obligation|Functional'

assert_every_proof_is_axiom_free() {
    local model="$1" minimum="$2"
    local file="${MODEL_DIRECTORY}/${model}.v"

    announce "Print Assumptions over every proof in ${model}.v"

    local unknown
    unknown=$(grep -oE '^[A-Z][A-Za-z]*' "${file}" | sort -u |
        grep -vE "^(${PROOF_VERNACULARS}|${ASSUMPTION_VERNACULARS}|${BENIGN_VERNACULARS})\$" || true)
    if [[ -n "${unknown}" ]]; then
        fail "${model}.v uses vernacular(s) this gate cannot classify: ${unknown//$'\n'/ }"
        return
    fi

    local assumptions
    assumptions=$(grep -nE "^(${ASSUMPTION_VERNACULARS})\b" "${file}" || true)
    if [[ -n "${assumptions}" ]]; then
        fail "${model}.v declares an assumption: ${assumptions//$'\n'/ | }"
        return
    fi

    # The list of names is DERIVED from the file, not maintained by hand, so
    # a newly added proof cannot escape this check by being forgotten.
    local names count
    names=$(grep -oE "^(${PROOF_VERNACULARS}) [A-Za-z_][A-Za-z_0-9]*" "${file}" | awk '{print $2}')
    count=$(printf '%s\n' "${names}" | grep -c . || true)
    if [[ "${count}" -lt "${minimum}" ]]; then
        fail "only ${count} proofs found in ${model}.v -- the name scrape is broken"
        return
    fi

    {
        echo "Require Import ${model}."
        printf '%s\n' "${names}" | while read -r name; do
            [[ -n "${name}" ]] || continue
            echo "Print Assumptions ${model}.${name}."
        done
    } >"${BUILD_DIRECTORY}/CheckAssumptions${model}.v"

    if (cd "${BUILD_DIRECTORY}" && coqc "CheckAssumptions${model}.v" >"assumptions-${model}.log" 2>&1); then
        local closed axioms
        closed=$(grep -c '^Closed under the global context$' "${BUILD_DIRECTORY}/assumptions-${model}.log" || true)
        axioms=$(grep -c '^Axioms:' "${BUILD_DIRECTORY}/assumptions-${model}.log" || true)
        if [[ "${closed}" -ne "${count}" ]] || [[ "${axioms}" -ne 0 ]]; then
            fail "${model}: ${closed}/${count} proofs closed under the global context, ${axioms} with axioms"
        else
            printf '    ok (%d proofs, all closed under the global context)\n' "${closed}"
        fi
    else
        fail "${model}: Print Assumptions run failed"
        sed -n '1,40p' "${BUILD_DIRECTORY}/assumptions-${model}.log" >&2
    fi
}

# ---- reusable per-model checks a..d ------------------------------------
# $1 model basename, $2 extraction driver basename, $3 extracted .ml,
# $4 oracle source, $5 oracle binary
check_model_compiles_and_extracts() {
    local model="$1" driver="$2" extracted="$3" oracle_source="$4" oracle_binary="$5"

    announce "coqc ${model}.v"
    if (cd "${BUILD_DIRECTORY}" && coqc "${model}.v" >"coqc-${model}.log" 2>&1); then
        local coqc_version
        coqc_version=$(coqc --version | head -1) || true
        printf '    ok (%s)\n' "${coqc_version}"
    else
        fail "coqc ${model}.v failed"
        sed -n '1,40p' "${BUILD_DIRECTORY}/coqc-${model}.log" >&2
    fi

    assert_every_proof_is_axiom_free "${model}" 25

    announce "extraction to OCaml (${driver}.v)"
    if (cd "${BUILD_DIRECTORY}" && coqc "${driver}.v" >"extraction-${model}.log" 2>&1) &&
        [[ -f "${BUILD_DIRECTORY}/${extracted}.ml" ]] && [[ -f "${BUILD_DIRECTORY}/${extracted}.mli" ]]; then
        local extracted_lines
        extracted_lines=$(wc -l <"${BUILD_DIRECTORY}/${extracted}.ml" | tr -d ' ') || true
        printf '    ok (%s lines of OCaml)\n' "${extracted_lines}"
    else
        fail "extraction of ${model} failed"
        sed -n '1,40p' "${BUILD_DIRECTORY}/extraction-${model}.log" >&2
    fi

    announce "building the ${model} oracle (ocamlfind ocamlopt)"
    if (cd "${BUILD_DIRECTORY}" &&
        ocamlfind ocamlopt "${extracted}.mli" "${extracted}.ml" "${oracle_source}" \
            -o "${oracle_binary}" >"ocaml-${model}.log" 2>&1) &&
        [[ -x "${BUILD_DIRECTORY}/${oracle_binary}" ]]; then
        local ocaml_version
        ocaml_version=$(ocamlfind ocamlopt -version 2>/dev/null | tail -1) || true
        printf '    ok (%s)\n' "${ocaml_version}"
    else
        fail "${model} oracle build failed"
        sed -n '1,40p' "${BUILD_DIRECTORY}/ocaml-${model}.log" >&2
    fi
}

# ======================= 1..9  varint ==================================
check_model_compiles_and_extracts Varint Extraction varint_model oracle.ml varint_oracle

VARINT_CORPUS="${BUILD_DIRECTORY}/varint.corpus"
VARINT_ORACLE_OUTPUT="${BUILD_DIRECTORY}/varint.oracle"
VARINT_RECEIPT="${BUILD_DIRECTORY}/varint.receipt"

announce "generating the varint corpus"
if [[ -x "${BUILD_DIRECTORY}/varint_oracle" ]] &&
    "${BUILD_DIRECTORY}/varint_oracle" corpus "${VARINT_CORPUS}" \
        "${VARINT_ENCODE_RANDOM_CASES}" "${VARINT_DECODE_RANDOM_CASES}" \
        "${VARINT_EXHAUSTIVE_THREE_BYTE}" "${CORPUS_SEED}"; then
    varint_corpus_bytes=$(wc -c <"${VARINT_CORPUS}" | tr -d ' ') || true
    printf '    ok (%s bytes)\n' "${varint_corpus_bytes}"
else
    fail "varint corpus generation failed"
fi

announce "varint corpus header says it is at least ${VARINT_MINIMUM_TOTAL_CASES} cases"
varint_counts=""
if [[ -f "${VARINT_CORPUS}" ]]; then
    varint_counts=$(
        python3 - "${VARINT_CORPUS}" <<'PY'
import struct, sys
with open(sys.argv[1], "rb") as handle:
    if handle.read(8) != b"ASHVARC1":
        raise SystemExit("bad corpus magic")
    encode_count, = struct.unpack("<I", handle.read(4))
    handle.seek(8 + 4 + encode_count * 8)
    decode_count, = struct.unpack("<I", handle.read(4))
print(f"{encode_count} {decode_count}")
PY
    )
fi
if [[ -z "${varint_counts}" ]]; then
    fail "could not read the varint corpus header"
    varint_encode_cases=0
    varint_decode_cases=0
else
    varint_encode_cases=$(printf '%s' "${varint_counts}" | awk '{print $1}')
    varint_decode_cases=$(printf '%s' "${varint_counts}" | awk '{print $2}')
    varint_total=$((varint_encode_cases + varint_decode_cases))
    if [[ "${varint_total}" -lt "${VARINT_MINIMUM_TOTAL_CASES}" ]]; then
        fail "varint corpus holds ${varint_total} cases, below the declared minimum ${VARINT_MINIMUM_TOTAL_CASES}"
    else
        printf '    ok (%d encode + %d decode = %d cases)\n' \
            "${varint_encode_cases}" "${varint_decode_cases}" "${varint_total}"
    fi
fi

announce "running the extracted varint oracle over the corpus"
if [[ -f "${VARINT_CORPUS}" ]] && "${BUILD_DIRECTORY}/varint_oracle" run "${VARINT_CORPUS}" "${VARINT_ORACLE_OUTPUT}"; then
    varint_result_bytes=$(wc -c <"${VARINT_ORACLE_OUTPUT}" | tr -d ' ') || true
    printf '    ok (%s bytes of results)\n' "${varint_result_bytes}"
else
    fail "varint oracle run failed"
fi

announce "cargo test --release --test varint_differential"
rm -f "${VARINT_RECEIPT}"
if ASHDB_VARINT_CORPUS="${VARINT_CORPUS}" \
    ASHDB_VARINT_ORACLE_OUTPUT="${VARINT_ORACLE_OUTPUT}" \
    ASHDB_VARINT_RECEIPT="${VARINT_RECEIPT}" \
    cargo test --release --test varint_differential -- --nocapture >"${BUILD_DIRECTORY}/cargo-varint.log" 2>&1; then
    grep '^varint differential' "${BUILD_DIRECTORY}/cargo-varint.log" | sed 's/^/    /'
else
    fail "the differential test failed"
    sed -n '1,60p' "${BUILD_DIRECTORY}/cargo-varint.log" >&2
fi

announce "varint receipt matches the corpus header"
if [[ ! -f "${VARINT_RECEIPT}" ]]; then
    fail "no receipt at ${VARINT_RECEIPT} -- the differential did not run"
else
    receipt_encode=$(awk -F= '$1 == "encode_cases" { print $2 }' "${VARINT_RECEIPT}")
    receipt_decode=$(awk -F= '$1 == "decode_cases" { print $2 }' "${VARINT_RECEIPT}")
    receipt_mismatches=$(awk -F= '$1 == "mismatches" { print $2 }' "${VARINT_RECEIPT}")
    if [[ "${receipt_encode:-x}" != "${varint_encode_cases}" ]] ||
        [[ "${receipt_decode:-x}" != "${varint_decode_cases}" ]]; then
        fail "varint receipt says ${receipt_encode:-?}/${receipt_decode:-?} cases, corpus says ${varint_encode_cases}/${varint_decode_cases}"
    elif [[ "${receipt_mismatches:-x}" != "0" ]]; then
        fail "varint receipt reports ${receipt_mismatches:-?} mismatches"
    else
        varint_digest=$(awk -F= '$1 == "digest" { print $2 }' "${VARINT_RECEIPT}") || true
        printf '    ok (%s encode + %s decode cases compared, digest %s)\n' \
            "${receipt_encode}" "${receipt_decode}" \
            "${varint_digest}"
    fi
fi

# ======================= 10..18  checksum ==============================
check_model_compiles_and_extracts Checksum ChecksumExtraction checksum_model \
    checksum_oracle.ml checksum_oracle

CHECKSUM_CORPUS="${BUILD_DIRECTORY}/checksum.corpus"
CHECKSUM_ORACLE_OUTPUT="${BUILD_DIRECTORY}/checksum.oracle"
CHECKSUM_RECEIPT="${BUILD_DIRECTORY}/checksum.receipt"

announce "generating the checksum corpus"
if [[ -x "${BUILD_DIRECTORY}/checksum_oracle" ]] &&
    "${BUILD_DIRECTORY}/checksum_oracle" corpus "${CHECKSUM_CORPUS}" \
        "${CHECKSUM_MESSAGE_RANDOM_CASES}" "${CHECKSUM_CHAIN_RANDOM_CASES}" "${CORPUS_SEED}"; then
    checksum_corpus_bytes=$(wc -c <"${CHECKSUM_CORPUS}" | tr -d ' ') || true
    printf '    ok (%s bytes)\n' "${checksum_corpus_bytes}"
else
    fail "checksum corpus generation failed"
fi

announce "checksum corpus really holds at least ${CHECKSUM_MINIMUM_MESSAGE_BYTES} message bytes"
# Walked record by record, not read from a header: the byte total is the
# number that says how much of the slicing-by-8 path was actually driven,
# and no header carries it.
checksum_counts=""
if [[ -f "${CHECKSUM_CORPUS}" ]]; then
    checksum_counts=$(
        python3 - "${CHECKSUM_CORPUS}" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
if data[:8] != b"ASHCRCC1":
    raise SystemExit("bad corpus magic")
offset = 8
message_count, = struct.unpack_from("<I", data, offset); offset += 4
total = 0
for _ in range(message_count):
    length, = struct.unpack_from("<I", data, offset); offset += 4 + length
    total += length
chain_count, = struct.unpack_from("<I", data, offset); offset += 4
for _ in range(chain_count):
    offset += 4
    length, = struct.unpack_from("<I", data, offset); offset += 4 + length
    total += length
if offset != len(data):
    raise SystemExit(f"corpus has {len(data) - offset} trailing byte(s)")
print(f"{message_count} {chain_count} {total}")
PY
    )
fi
if [[ -z "${checksum_counts}" ]]; then
    fail "could not walk the checksum corpus"
    checksum_message_cases=0
    checksum_chain_cases=0
    checksum_message_bytes=0
else
    checksum_message_cases=$(printf '%s' "${checksum_counts}" | awk '{print $1}')
    checksum_chain_cases=$(printf '%s' "${checksum_counts}" | awk '{print $2}')
    checksum_message_bytes=$(printf '%s' "${checksum_counts}" | awk '{print $3}')
    if [[ "${checksum_message_bytes}" -lt "${CHECKSUM_MINIMUM_MESSAGE_BYTES}" ]]; then
        fail "checksum corpus holds ${checksum_message_bytes} message bytes, below the declared minimum ${CHECKSUM_MINIMUM_MESSAGE_BYTES}"
    else
        printf '    ok (%d messages + %d chain cases, %d message bytes)\n' \
            "${checksum_message_cases}" "${checksum_chain_cases}" "${checksum_message_bytes}"
    fi
fi

announce "running the extracted checksum oracle over the corpus"
if [[ -f "${CHECKSUM_CORPUS}" ]] &&
    "${BUILD_DIRECTORY}/checksum_oracle" run "${CHECKSUM_CORPUS}" "${CHECKSUM_ORACLE_OUTPUT}"; then
    checksum_result_bytes=$(wc -c <"${CHECKSUM_ORACLE_OUTPUT}" | tr -d ' ') || true
    printf '    ok (%s bytes of results)\n' "${checksum_result_bytes}"
else
    fail "checksum oracle run failed"
fi

announce "cargo test --release --test checksum_differential"
rm -f "${CHECKSUM_RECEIPT}"
if ASHDB_CHECKSUM_CORPUS="${CHECKSUM_CORPUS}" \
    ASHDB_CHECKSUM_ORACLE_OUTPUT="${CHECKSUM_ORACLE_OUTPUT}" \
    ASHDB_CHECKSUM_RECEIPT="${CHECKSUM_RECEIPT}" \
    cargo test --release --test checksum_differential -- --nocapture >"${BUILD_DIRECTORY}/cargo-checksum.log" 2>&1; then
    grep '^checksum differential' "${BUILD_DIRECTORY}/cargo-checksum.log" | sed 's/^/    /'
else
    fail "the checksum differential test failed"
    sed -n '1,60p' "${BUILD_DIRECTORY}/cargo-checksum.log" >&2
fi

announce "checksum receipt matches the walked corpus"
if [[ ! -f "${CHECKSUM_RECEIPT}" ]]; then
    fail "no checksum receipt at ${CHECKSUM_RECEIPT} -- the differential did not run"
else
    receipt_messages=$(awk -F= '$1 == "message_cases" { print $2 }' "${CHECKSUM_RECEIPT}")
    receipt_chains=$(awk -F= '$1 == "chain_cases" { print $2 }' "${CHECKSUM_RECEIPT}")
    receipt_bytes=$(awk -F= '$1 == "message_bytes" { print $2 }' "${CHECKSUM_RECEIPT}")
    receipt_mismatches=$(awk -F= '$1 == "mismatches" { print $2 }' "${CHECKSUM_RECEIPT}")
    if [[ "${receipt_messages:-x}" != "${checksum_message_cases}" ]] ||
        [[ "${receipt_chains:-x}" != "${checksum_chain_cases}" ]] ||
        [[ "${receipt_bytes:-x}" != "${checksum_message_bytes}" ]]; then
        fail "checksum receipt says ${receipt_messages:-?}/${receipt_chains:-?}/${receipt_bytes:-?}, corpus walk says ${checksum_message_cases}/${checksum_chain_cases}/${checksum_message_bytes}"
    elif [[ "${receipt_mismatches:-x}" != "0" ]]; then
        fail "checksum receipt reports ${receipt_mismatches:-?} mismatches"
    else
        checksum_single_bit=$(awk -F= '$1 == "single_bit_cases_proved" { print $2 }' "${CHECKSUM_RECEIPT}") || true
        checksum_bursts=$(awk -F= '$1 == "burst_cases_sampled_proved_class" { print $2 }' "${CHECKSUM_RECEIPT}") || true
        printf '    ok (%s messages, %s chain cases, %s bytes; %s single-bit flips and %s burst samples, both PROVED classes)\n' \
            "${receipt_messages}" "${receipt_chains}" "${receipt_bytes}" \
            "${checksum_single_bit}" "${checksum_bursts}"
    fi
fi

# ======================= 19  duplicate-implementation census ===========
# A verified implementation is only worth something if it is the ONLY
# implementation.  This check fails when the census loses a positive
# control, i.e. when it has stopped being able to see re-implementations
# it is known to be able to see.  It does NOT fail on finding one -- the
# findings are registered in LEDGER.md, and src/ is frozen.
announce "duplicate-implementation census (positive controls still firing)"
if "${DOMAIN_ROOT}/scripts/census-duplicate-implementations.sh" >"${BUILD_DIRECTORY}/census.log" 2>&1; then
    grep -E '^  (ok|\[\*\]|    )' "${BUILD_DIRECTORY}/census.log" | sed 's/^/  /' | tail -12
    grep 'positive controls firing' "${BUILD_DIRECTORY}/census.log" | sed 's/^/    /'
else
    fail "the duplicate-implementation census lost a positive control"
    grep '^CENSUS FAIL' "${BUILD_DIRECTORY}/census.log" >&2
fi

# ======================= 20..21  Format model (unbound) ================
announce "coqc Format.v"
if (cd "${BUILD_DIRECTORY}" && coqc Format.v >coqc-Format.log 2>&1); then
    printf '    ok\n'
else
    fail "coqc Format.v failed"
    sed -n '1,40p' "${BUILD_DIRECTORY}/coqc-Format.log" >&2
fi

assert_every_proof_is_axiom_free Format 15

# ======================= 22..27  Format corpus binding =================
FORMAT_CORPUS="${BUILD_DIRECTORY}/format.corpus"
FORMAT_RECEIPT="${BUILD_DIRECTORY}/format.receipt"

announce "extracting the Format corpus (FormatExtraction.v)"
if (cd "${BUILD_DIRECTORY}" && coqc FormatExtraction.v >extraction-Format.log 2>&1) &&
    [[ -f "${BUILD_DIRECTORY}/format_model.ml" ]]; then
    format_model_lines=$(wc -l <"${BUILD_DIRECTORY}/format_model.ml" | tr -d ' ') || true
    printf '    ok (%s lines of OCaml)\n' "${format_model_lines}"
else
    fail "extraction of Format failed"
    sed -n '1,40p' "${BUILD_DIRECTORY}/extraction-Format.log" >&2
fi

announce "building the Format corpus writer"
if (cd "${BUILD_DIRECTORY}" &&
    ocamlfind ocamlopt format_model.mli format_model.ml format_corpus.ml \
        -o format_corpus >ocaml-Format.log 2>&1) &&
    [[ -x "${BUILD_DIRECTORY}/format_corpus" ]]; then
    printf '    ok\n'
else
    fail "Format corpus writer build failed"
    sed -n '1,40p' "${BUILD_DIRECTORY}/ocaml-Format.log" >&2
fi

announce "emitting the Format corpus"
if [[ -x "${BUILD_DIRECTORY}/format_corpus" ]] &&
    "${BUILD_DIRECTORY}/format_corpus" write "${FORMAT_CORPUS}"; then
    format_corpus_bytes=$(wc -c <"${FORMAT_CORPUS}" | tr -d ' ') || true
    printf '    ok (%s bytes)\n' "${format_corpus_bytes}"
else
    fail "Format corpus emission failed"
fi

announce "corpus really holds >= ${FORMAT_MINIMUM_VECTORS} vectors, every class >= ${FORMAT_MINIMUM_PER_CLASS}"
# Walked here, in python, from the file itself: the writer's own summary is
# not evidence about the writer.
format_counts=""
if [[ -f "${FORMAT_CORPUS}" ]]; then
    format_counts=$(
        python3 - "${FORMAT_CORPUS}" <<'PY'
import struct, sys
data = open(sys.argv[1], "rb").read()
if data[:8] != b"ASHFMTC1":
    raise SystemExit("bad corpus magic")
offset = 8
count, = struct.unpack_from("<I", data, offset); offset += 4
classes = [0] * 8
def blob(o):
    n, = struct.unpack_from("<I", data, o)
    return o + 4 + n
for _ in range(count):
    offset = blob(offset)
    offset += 4
    tag = data[offset]; offset += 1
    classes[tag] += 1
    if tag == 0:
        offset += 1
        offset = blob(offset)
        offset = blob(offset)
        offset += 12
    elif tag == 2:
        offset += 1
if offset != len(data):
    raise SystemExit(f"corpus has {len(data) - offset} trailing byte(s)")
print(count, *classes[:6])
PY
    )
fi
if [[ -z "${format_counts}" ]]; then
    fail "could not walk the Format corpus"
    format_vectors=0
else
    format_vectors=$(printf '%s' "${format_counts}" | cut -d' ' -f1)
    thin=""
    for class_index in 1 2 3 4 5 6; do
        population=$(printf '%s' "${format_counts}" | cut -d' ' -f$((class_index + 1)))
        if [[ "${population}" -lt "${FORMAT_MINIMUM_PER_CLASS}" ]]; then
            thin="${thin} class$((class_index - 1))=${population}"
        fi
    done
    if [[ "${format_vectors}" -lt "${FORMAT_MINIMUM_VECTORS}" ]]; then
        fail "Format corpus holds ${format_vectors} vectors, below ${FORMAT_MINIMUM_VECTORS}"
    elif [[ -n "${thin}" ]]; then
        fail "Format corpus classes below ${FORMAT_MINIMUM_PER_CLASS}:${thin}"
    else
        format_class_spread=$(printf '%s' "${format_counts}" | cut -d' ' -f2-) || true
        printf '    ok (%s vectors; classes %s)\n' "${format_vectors}" "${format_class_spread}"
    fi
fi

announce "cargo test --release --test format_corpus"
rm -f "${FORMAT_RECEIPT}"
if ASHDB_FORMAT_CORPUS="${FORMAT_CORPUS}" \
    ASHDB_FORMAT_RECEIPT="${FORMAT_RECEIPT}" \
    cargo test --release --test format_corpus -- --nocapture >"${BUILD_DIRECTORY}/cargo-format.log" 2>&1; then
    grep '^format corpus' "${BUILD_DIRECTORY}/cargo-format.log" | sed 's/^/    /'
else
    fail "the format corpus replay failed"
    sed -n '1,60p' "${BUILD_DIRECTORY}/cargo-format.log" >&2
fi

announce "Format receipt matches the walked corpus"
if [[ ! -f "${FORMAT_RECEIPT}" ]]; then
    fail "no format receipt at ${FORMAT_RECEIPT} -- the replay did not run"
else
    receipt_vectors=$(awk -F= '$1 == "vectors" { print $2 }' "${FORMAT_RECEIPT}")
    receipt_mismatches=$(awk -F= '$1 == "mismatches" { print $2 }' "${FORMAT_RECEIPT}")
    if [[ "${receipt_vectors:-x}" != "${format_vectors}" ]]; then
        fail "format receipt says ${receipt_vectors:-?} vectors, corpus walk says ${format_vectors}"
    elif [[ "${receipt_mismatches:-x}" != "0" ]]; then
        fail "format receipt reports ${receipt_mismatches:-?} mismatches"
    else
        printf '    ok (%s vectors replayed)\n' "${receipt_vectors}"
    fi
fi

if [[ "${executed}" -ne "${DECLARED_CHECKS}" ]]; then
    fail "header declares ${DECLARED_CHECKS} checks but ${executed} ran -- update the header"
fi

printf '\n===== storage-engine domain gate: %d checks, %d failed =====\n' "${executed}" "${failures}"
[[ "${failures}" -eq 0 ]] || exit 1
