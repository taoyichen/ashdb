#!/bin/sh
# Spec-conformance gate (the earlier design notes §4.2, constitution R4): the
# mechanical net under the single-normative-surface rule. It catches the
# KNOWN drift classes — dead vocabulary, broken doc links, spec constants
# diverging from source. Semantic drift has NO complete mechanical guard
# (stated honestly in the spec): the same-commit rule and the standing
# "spec consistency" review lens are the real fix; this gate is the tripwire.
#
# Phased checks (the earlier design notes §8): the Error-variant/§7-matrix diff
# activates with B3 (T3 restructure), the FileClass/T1-row diff with B2.
set -eu
cd "$(dirname "$0")/.."

fail() {
    echo "spec-conformance: $*" >&2
    exit 1
}

echo "== dead vocabulary (deleted mechanisms must not be described anywhere)"
# One term per line; '#' comments. Extend this file IN THE SAME COMMIT that
# deletes a mechanism (R4).
DEAD_LIST=scripts/dead-vocabulary.txt
[ -f "${DEAD_LIST}" ] || fail "missing ${DEAD_LIST}"
STATUS=0
while IFS= read -r term; do
    case "${term}" in
        '' | '#'*) continue ;;
        *) ;; # a real dead term: fall through and scan for it
    esac
    # Scope widened (round-7): the drift that this gate exists to catch kept
    # landing in the engineering notes, the earlier design notes and the gate scripts — the three
    # places it could not see. Round 6 deleted the attribute-grep pass and
    # left 18 descriptions of it live, including the constitution's own R5.
    # Scope widened again (2026-08-17, distributed review r4[20]): the
    # distributed/ campaign is now the repository's most active drift
    # generator (five spec revisions in two days) and this gate could not
    # see a single one of its files.
    if HITS=$(grep -rn --fixed-strings -- "${term}" \
        DESIGN.md README.md docs/paper.md clippy.toml \
        src/ scripts/ tests/ distributed/ verification/ 2>/dev/null |
        grep -v '^scripts/dead-vocabulary.txt:'); then
        # Review-round triage files are FROZEN records of what was found and
        # decided; naming a deleted mechanism is their job.  The gate governs
        # LIVING documents (spec, ledger, progress, tooling, scripts, code),
        # where a dead term means someone is still teaching the dead version.
        echo "dead term still described: '${term}'"
        echo "${HITS}" | head -5
        STATUS=1
    fi
done <"${DEAD_LIST}"
[ "${STATUS}" -eq 0 ] || fail "dead vocabulary present"

echo "== rustdoc intra-doc links must resolve"
RUSTDOCFLAGS="-D rustdoc::broken-intra-doc-links" cargo doc --no-deps --quiet

echo "== spec constants match source"
# Each check: <value extracted FROM SOURCE> must appear in DESIGN.md. All
# constants are extracted, none hardcoded here (re-audit #10 — six magics
# were previously literal needles greped against DESIGN only, so a source
# change could never trip this gate).
check_spec() {
    name=$1
    needle=$2
    grep -qF -- "${needle}" DESIGN.md || fail "DESIGN.md lost or contradicts: ${name} (expected substring: ${needle})"
}
MANIFEST_VERSION=$(sed -n 's/^pub const MANIFEST_VERSION: u32 = \([0-9]*\);$/\1/p' src/manifest.rs)
[ -n "${MANIFEST_VERSION}" ] || fail "cannot extract MANIFEST_VERSION from src/manifest.rs"
check_spec "manifest format version" "manifest_version u32 =${MANIFEST_VERSION}"

require_magic() { # <human name> <source file> <const name>
    value=$(sed -n 's/^pub const '"$3"': \[u8; 8\] = \*b"\(.*\)";$/\1/p' "$2")
    [ -n "${value}" ] || fail "cannot extract $3 from $2"
    check_spec "$1" "magic \"${value}\""
}
require_magic "manifest magic" src/manifest.rs MANIFEST_MAGIC
require_magic "manifest tail magic" src/manifest.rs MANIFEST_TAIL_MAGIC
require_magic "segment magic" src/format.rs HEADER_MAGIC
require_magic "segment tail magic" src/format.rs TAIL_MAGIC
require_magic "vlog magic" src/vlog.rs VLOG_HEADER_MAGIC
require_magic "vlog tail magic" src/vlog.rs VLOG_TAIL_MAGIC

defaults_line() { # extract "field: value," default from Options::default in database.rs
    sed -n "s/^ *$1: \(.*\),\$/\1/p" src/database.rs | head -1
}
# Extracted from source, then REQUIRED in the spec — the old form
# ([ "$RATIO" = "3" ] && check … || true) only checked when the two already
# agreed, i.e. it could never fire (re-audit #12). The needle carries the
# ratio sentence's own context: a bare "默认 $RATIO" also matches other
# options' defaults (keep_versions 默认 2, max_runs 默认 8), so a 3→2 or
# 3→8 drift would stay green (round-2 #G).
RATIO=$(defaults_line merge_size_ratio)
[ -n "${RATIO}" ] || fail "cannot extract merge_size_ratio default from src/database.rs"
check_spec "merge ratio default" "merge_size_ratio\` × 小者，默认 ${RATIO}"
grep -q "extent_threshold_bytes" DESIGN.md || fail "spec no longer names extent_threshold_bytes"
grep -q "vlog_cap_bytes" DESIGN.md || fail "spec no longer names vlog_cap_bytes"

echo "== Error variants <-> §7b taxonomy subsections (T3 hook, two-way)"
# TWO-WAY diff scoped to the §7b SECTION, as its header claims ("diff 变体集
# vs 本节小节集"). The old form greped the WHOLE of DESIGN.md, so deleting a
# variant's subsection stayed green whenever the name appears elsewhere
# (round-2 #A: StagedValueExpired/Conflict/Io/Corrupt all do).
SECTION_7B=$(sed -n '/^## 7b\./,/^## [0-9]/p' DESIGN.md)
[ -n "${SECTION_7B}" ] || fail "cannot extract §7b section from DESIGN.md"
EVARIANTS=$(awk '/^pub enum Error \{/{f=1;next} f&&/^\}/{f=0} f' src/error.rs |
    grep -oE '^\s+[A-Z][A-Za-z]+' | tr -d ' ')
[ -n "${EVARIANTS}" ] || fail "cannot extract Error variants from src/error.rs"
for variant in ${EVARIANTS}; do
    printf '%s\n' "${SECTION_7B}" | grep -qE "^- \*\*${variant}" ||
        fail "Error::${variant} has no subsection in DESIGN.md §7b error taxonomy"
done
printf '%s\n' "${SECTION_7B}" | sed -nE 's/^- \*\*([A-Za-z]+).*/\1/p' | while IFS= read -r doc; do
    case " $(printf '%s' "${EVARIANTS}" | tr '\n' ' ') " in
        *" ${doc} "*) ;;
        *)
            echo "spec-conformance: §7b documents '${doc}' which is not an Error variant" >&2
            exit 1
            ;;
    esac
done || fail "§7b has a stale subsection (see above)"

echo "== FileClass variants <-> §6b liveness-table rows (T1 hook, two-way)"
# TWO-WAY diff scoped to §6b TABLE ROWS (header: "diff 枚举变体集 vs 本表
# 行集"). A variant must own a row (line starting "| Variant"); every ✓-row
# must be a real variant. Whole-file grep could not see a deleted row when
# the name survives elsewhere, e.g. "同 Segment 行" (round-2 #A).
SECTION_6B=$(sed -n '/^## 6b\./,/^## [0-9]/p' DESIGN.md)
[ -n "${SECTION_6B}" ] || fail "cannot extract §6b section from DESIGN.md"
# Extracted from the `file_classes!` invocation — the single list the macro
# turns into BOTH the enum and the reaper's work list (round-3 cluster K).
# The name pattern allows digits and a payload paren so a future variant
# cannot silently drop out of the extraction and un-hook the forward check
# (round-3 cluster H: `^\s+[A-Z][A-Za-z]+,` required a bare trailing comma).
VARIANT_BLOCK=$(sed -n '/^file_classes! {/,/^}/p' src/database.rs)
[ -n "${VARIANT_BLOCK}" ] || fail "cannot find the file_classes! invocation in src/database.rs"
# Tokenize on COMMAS, not lines: `A, B,` on one line defeated both the
# per-line regex and the per-line count cross-check that was documented as
# making exactly that impossible (round-7). Doc lines are dropped first.
VARIANT_TOKENS=$(printf '%s\n' "${VARIANT_BLOCK}" |
    grep -v '^[[:space:]]*///' | grep -v '^file_classes! {' | grep -v '^}' |
    tr ',' '\n' | sed -E 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -E '^[A-Z]')
VARIANTS=$(printf '%s\n' "${VARIANT_TOKENS}" | sed -E 's/\(.*//')
[ -n "${VARIANTS}" ] || fail "cannot extract FileClass variants from src/database.rs"
for variant in ${VARIANTS}; do
    printf '%s\n' "${SECTION_6B}" | grep -qE "^\| ${variant} ✓" ||
        fail "FileClass::${variant} has no ✓ row in the DESIGN.md §6b liveness table"
done
printf '%s\n' "${SECTION_6B}" | sed -nE 's/^\| ([A-Za-z]+) ✓.*/\1/p' | while IFS= read -r doc; do
    case " $(printf '%s' "${VARIANTS}" | tr '\n' ' ') " in
        *" ${doc} "*) ;;
        *)
            echo "spec-conformance: §6b has a ✓ row '${doc}' which is not a FileClass variant" >&2
            exit 1
            ;;
    esac
done || fail "§6b has a stale ✓ row (see above)"

echo "== check.sh still wires the gates (cross-assertion)"
# MUTUAL wiring: choke-selftest.sh asserts check.sh invokes spec-conformance
# and gate-selftest; this asserts check.sh invokes liveness-choke-check.
# Round-7: choke-selftest's entry for liveness-choke-check was vacuous —
# it is reachable ONLY through the line it guards, so deleting that line
# retired the whole choke stack with every other gate green. Asserting it
# from here, invoked at a different check.sh line, means removing any single
# invocation still reddens through a survivor.
strip_comments() { sed -e 's/[[:space:]]#.*$//' -e '/^[[:space:]]*#/d' "$1"; }
strip_comments scripts/check.sh | grep -qF 'scripts/liveness-choke-check.sh' ||
    fail "scripts/check.sh no longer invokes scripts/liveness-choke-check.sh — a gate nothing calls enforces nothing"
# And the edge round 7 missed: liveness-choke-check is the ONLY caller of the
# positive control, so deleting that one line retired choke-selftest entirely
# — the dead-ban-entry bypass came back with every gate green (round-8,
# proven with a control). The wiring graph is now a CYCLE: check.sh ->
# spec-conformance asserts check.sh -> liveness-choke-check; that script ->
# choke-selftest, asserted here; choke-selftest asserts check.sh ->
# spec-conformance and -> gate-selftest. No SINGLE deletion leaves it green.
# Irreducible root, stated plainly: check.sh is the trusted entry point. A
# reviewer must still read it; nothing inside can guard its own invocation.
strip_comments scripts/liveness-choke-check.sh | grep -qF 'scripts/choke-selftest.sh' ||
    fail "scripts/liveness-choke-check.sh no longer invokes scripts/choke-selftest.sh — the positive control would be dead"

echo "== gate scripts: header self-description matches the checks they run"
# R2 response to the doc-drift tally (8 occurrences by round 6, every one
# authored by a fix that changed a mechanism and left its prose behind).
# The tractable mechanical subset: a gate script's numbered header list must
# have one entry per check it actually emits. Three of the eight instances
# were exactly this (a header claiming TWO checks while the body ran three,
# a comment describing a pass that had been deleted). The rest — categorical
# claims spread across the engineering notes / the earlier design notes / HANDOFF — have no
# mechanical guard and are named as a standing review lens instead
# (the engineering notes 工作方式 2), stated honestly rather than pretended away.
# The rule, stated as it actually is (round-7 corrected the comment, which
# claimed a script without a numbered header is "unaffected" — one `-- `
# sub-step in such a script false-REDs it): a script that emits `-- `
# sub-steps MUST carry a numbered header with the same count. It is a
# count check, so a rewritten entry that keeps the count is invisible.
for gate in scripts/*.sh; do
    declared=$(grep -c '^#   [0-9]\.' "${gate}") || declared=0
    performed=$(grep -c '^echo "-- ' "${gate}") || performed=0
    [ "${declared}" = "${performed}" ] || fail \
        "${gate} describes ${declared} check(s) in its header but runs ${performed}"
done

echo "== R5 ban list <-> choke-primitives.txt (two-way)"
# choke-primitives.txt is the single normative surface (R4); clippy.toml is
# derived from it. Both directions: a primitive dropped from clippy.toml, or
# a path added to clippy.toml that the normative list (and therefore the
# positive-control probe) does not know about, reddens here.
NORMATIVE=$(grep -vE '^[[:space:]]*(#|$)' scripts/choke-primitives.txt | LC_ALL=C sort)
CONFIGURED=$(sed -nE 's/^[[:space:]]*\{ path = "([^"]+)".*/\1/p' clippy.toml | LC_ALL=C sort)
[ -n "${NORMATIVE}" ] || fail "scripts/choke-primitives.txt lists no primitives"
[ -n "${CONFIGURED}" ] || fail "clippy.toml lists no disallowed-methods paths"
if [ "${NORMATIVE}" != "${CONFIGURED}" ]; then
    NORM_FILE=$(mktemp)
    CONF_FILE=$(mktemp)
    printf '%s\n' "${NORMATIVE}" >"${NORM_FILE}"
    printf '%s\n' "${CONFIGURED}" >"${CONF_FILE}"
    echo "spec-conformance: choke-primitives.txt (left) vs clippy.toml (right):" >&2
    diff "${NORM_FILE}" "${CONF_FILE}" >&2 || true
    rm -f "${NORM_FILE}" "${CONF_FILE}"
    fail "R5 ban list drifted from its normative source"
fi

echo "spec-conformance: green"
