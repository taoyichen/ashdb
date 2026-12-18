#!/usr/bin/env bash
# Census: has any already-bound primitive been RE-IMPLEMENTED somewhere else?
#
# WHY THIS EXISTS.  A verified implementation is only worth something if it
# is the ONLY implementation.  s3 found chronicle carrying its own varint
# decoder (src/bin/chronicle/repository.rs, read_varint_hashed) whose
# overflow guard is character-for-character the same as src/varint.rs's --
# a COPY, not a shared call site.  The Rocq oracle binds the engine's copy;
# the one that actually parses tree objects is unverified, and if the two
# ever drift, nothing goes red.  That is the R5 choke-point principle
# applied to verification itself.
#
# WHAT THIS IS, HONESTLY.  A SPELLING-based detector.  It greps for the
# shapes these primitives have (7-bit group loops, the reflected CRC
# polynomial, table-driven folds).  the engineering notes records that spelling
# blocklists are un-completable in principle -- round 3 watched three
# separate spellings walk past one.  So this script CANNOT prove absence,
# and does not claim to.  What it can do, and what makes it worth running,
# is prove it is still LOOKING: four positive controls below must keep
# firing, and the script fails if any of them stops.
#
# Name resolution (the strong form, as used by clippy's disallowed-methods
# for the R5 choke) is not available here: a re-implementation defines its
# own function rather than calling a banned one, so there is no callee path
# to resolve.  That asymmetry is the reason this is a census and not a gate
# on absence.
set -uo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
RESOLVER="verification/scripts/resolve-ownership.py"

failures=0
fail() {
    failures=$((failures + 1))
    printf 'CENSUS FAIL: %s\n' "$*" >&2
}

# The primitives that currently have a verified model bound to them.  Only
# these are worth a census: a re-implementation of an UNBOUND primitive is
# just duplication, while a re-implementation of a BOUND one silently
# escapes the verification everyone believes is in force.
BOUND_ORIGINALS="src/varint.rs src/checksum.rs"

# --- the patterns ------------------------------------------------------
# Deliberately loose.  A false positive costs a line of reading; a false
# negative is the failure mode this script exists to reduce.
VARINT_DECODE_PATTERN='shift \+= 7|& 0x7[fF]\) <<|<< shift|>> 63|shift == 63'
# NO \b HERE.  git grep compiles POSIX ERE, where \b is undefined, while BSD
# grep's regcomp treats it as a word boundary -- so `>> 7\b` silently meant
# two different things in the two search modes and the census's answer
# depended on which one ran.  Measured: filesystem mode reported an extra
# hit (an xorshift RNG's `>> 7`) that git mode could not see.  the engineering notes
# already records the same engine trap for BSD sed; it is not sed-specific.
VARINT_ENCODE_PATTERN='>>= 7|>> 7[^0-9]|>> 7$|\| 0x80|\|= 0x80'
CHECKSUM_PATTERN='0xEDB8_?8320|POLYNOMIAL|TABLES\[|crc >> 8|crc >>= 8'

# Which search to use is decided ONCE, here, because `git grep` outside a
# repository is not "no matches" -- it is a failed search, and a failed
# search that looks like a clean result is precisely the shape this whole
# file exists to detect.  The domain gate's selftests run the gate inside a
# `git archive` extraction, which has no .git, and the first time check 19
# ran there ALL FOUR positive controls fired.  They were right to: the
# detector genuinely had stopped detecting.  Hence the fallback.
if git rev-parse --git-dir >/dev/null 2>&1; then
    SEARCH_MODE=git
else
    SEARCH_MODE=filesystem
fi

scan() {
    # $1 pattern.  Rust sources only, and never the verification tree (models
    # and differentials are ABOUT these primitives; they are not
    # re-implementations of them).
    local hits status
    if [[ "${SEARCH_MODE}" == git ]]; then
        hits=$(git grep -nIE "$1" -- '*.rs')
        status=$?
    else
        hits=$(grep -rnIE --include='*.rs' "$1" . 2>/dev/null | sed 's|^\./||')
        status=$?
    fi
    # grep and git grep both exit 1 for "no matches", which is a legitimate
    # answer.  Anything above 1 is the search tool itself failing, and that
    # must not be reported as an empty result.
    if [[ "${status}" -gt 1 ]]; then
        printf 'CENSUS FAIL: search exited %s in %s mode -- results are not trustworthy\n' \
            "${status}" "${SEARCH_MODE}" >&2
        exit 1
    fi
    printf '%s\n' "${hits}" | grep -v '^verification/' || true
}

classify_domain() {
    printf '%s\n' "$1" | python3 "${RESOLVER}" | awk -F'\t' '{print $2}'
}

report_pattern() {
    local label="$1" pattern="$2"
    printf '\n=== %s ===\n' "${label}"
    local hits files
    hits=$(scan "${pattern}")
    files=$(printf '%s\n' "${hits}" | sed 's/:.*//' | sort -u | grep -v '^$' || true)
    if [[ -z "${files}" ]]; then
        printf '  (no files matched -- suspicious, see the positive controls)\n'
        return
    fi
    while read -r file; do
        [[ -n "${file}" ]] || continue
        local domain marker
        domain=$(classify_domain "${file}")
        marker="   "
        case " ${BOUND_ORIGINALS} " in
            *" ${file} "*) marker="[*]" ;;
            *) : ;; # not a bound original: leave the marker blank
        esac
        # grep -c exits 1 when the count is zero, which here is a legitimate
        # (if surprising) outcome we want to PRINT rather than act on, so the
        # ignore is written down instead of being masked by a substitution.
        local hit_count
        hit_count=$(printf '%s\n' "${hits}" | grep -c "^${file}:") || true
        printf '  %s %-42s domain=%-15s hits=%s\n' \
            "${marker}" "${file}" "${domain}" "${hit_count}"
    done <<<"${files}"
    printf '  ([*] = the bound original itself, not a duplicate)\n'
}

report_pattern "varint DECODE shape" "${VARINT_DECODE_PATTERN}"
report_pattern "varint ENCODE / length shape" "${VARINT_ENCODE_PATTERN}"
report_pattern "CRC-32 shape" "${CHECKSUM_PATTERN}"

# --- positive controls: is the detector still detecting? ---------------
# Each control names a re-implementation or original KNOWN to exist right
# now.  If one stops being found, the pattern has rotted and every "no
# duplicates found" this script prints afterwards is worthless.
printf '\n=== positive controls (the detector must still fire on known instances) ===\n'

control() {
    local description="$1" pattern="$2" path="$3"
    if scan "${pattern}" | grep -q "^${path}:"; then
        printf '  ok   %-56s %s\n' "${description}" "${path}"
    else
        fail "positive control lost: ${description} (${path} no longer matches)"
    fi
}

# (a) The instance s3 found, in ANOTHER domain.  This is the control that
#     answers "can your search even see the thing you are claiming not to
#     have?" -- storage-engine reporting zero duplicates means nothing
#     unless the same query finds this one.
control "s3's chronicle varint decoder" "${VARINT_DECODE_PATTERN}" "src/bin/chronicle/repository.rs"
# (b),(c) the bound originals must match their own patterns.
control "the bound varint original" "${VARINT_DECODE_PATTERN}" "src/varint.rs"
control "the bound checksum original" "${CHECKSUM_PATTERN}" "src/checksum.rs"
# (d) the duplicate this census found inside storage-engine.
control "writer.rs's private varint_length" "${VARINT_ENCODE_PATTERN}" "src/writer.rs"

if [[ "${failures}" -ne 0 ]]; then
    printf '\n===== duplicate-implementation census: %d control(s) LOST =====\n' "${failures}" >&2
    exit 1
fi
# --- cross-engine agreement -------------------------------------------
# The two search modes must answer the same question.  They did not, once:
# see VARINT_ENCODE_PATTERN.  A census whose findings depend on which engine
# happened to run is not a census, so when both engines are available they
# are required to agree.
if [[ "${SEARCH_MODE}" == git ]]; then
    printf '\n=== cross-engine agreement (git grep vs filesystem grep) ===\n'
    for pattern in "${VARINT_DECODE_PATTERN}" "${VARINT_ENCODE_PATTERN}" "${CHECKSUM_PATTERN}"; do
        git_files=$(git grep -lIE "${pattern}" -- '*.rs' | grep -v '^verification/' | sort || true)
        filesystem_files=$(grep -rlIE --include='*.rs' "${pattern}" . 2>/dev/null |
            sed 's|^\./||' | grep -v '^verification/' | sort || true)
        if [[ "${git_files}" != "${filesystem_files}" ]]; then
            fail "the two search engines disagree for pattern: ${pattern}"
            diff <(printf '%s\n' "${git_files}") <(printf '%s\n' "${filesystem_files}") >&2 || true
        fi
    done
    if [[ "${failures}" -eq 0 ]]; then
        printf '  ok   all three patterns select the same files under both engines\n'
    fi
fi

if [[ "${failures}" -ne 0 ]]; then
    printf '\n===== duplicate-implementation census: %d failure(s) =====\n' "${failures}" >&2
    exit 1
fi
printf '\n===== duplicate-implementation census: 4/4 positive controls firing (%s search) =====\n' \
    "${SEARCH_MODE}"
printf 'Findings are registered in verification/domains/storage-engine/LEDGER.md.\n'
printf 'This census cannot prove absence; it proves it is still looking.\n'
