#!/usr/bin/env bash
# Clippy ratchet: findings may fall, never rise, and a graduated file must
# reach zero.
#
# Cargo.toml enables every clippy group, which is 384 findings on code that
# is frozen -- a file whose MODEL-CODE-BINDING row is NONE cannot be
# edited, so the findings on it cannot be fixed without breaking the rule
# that code comes after a verified model.  Denying them would redden every
# gate over code nobody may touch; ignoring them would waste the strictest
# setting the toolchain has.  The ratchet is the third option.
#
# TWO ASSERTIONS, and the second is what stops this becoming a floor:
#   1. no file's count exceeds its pinned value;
#   2. a file whose binding is NOT NONE must be at zero.  Unfreezing a file
#      and leaving its findings behind would let the pin outlive the reason
#      it existed.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

RATCHET=clippy-ratchet.txt
[[ -f "${RATCHET}" ]] || {
    echo "RATCHET FAIL: missing ${RATCHET}" >&2
    exit 1
}

# WHY JSON, AND WHY A PRIVATE TARGET DIRECTORY (s1 measured this, 2026-08-20).
# --message-format governs diagnostics cargo emits FRESHLY; cached ones are
# replayed in whatever format the run that filled the directory asked for.
# So the same tree at the same HEAD gave two different verdicts depending on
# who had last warmed CARGO_TARGET_DIR: exit 1 with "30 violations, 286
# findings" against exit 0 with 279.  A gauge whose answer depends on cache
# provenance is not measuring the tree.
#
# Both halves are needed.  The private directory makes the cache's
# provenance this script's own; JSON makes the parse independent of
# rendering, so a replay in human format cannot silently stop matching.
: "${CARGO_TARGET_DIR:=${TMPDIR:-/tmp}/ashdb-clippy-ratchet-target}"
export CARGO_TARGET_DIR

diagnostics="$(mktemp)"
trap 'rm -f "${diagnostics}"' EXIT
cargo clippy --all-targets --quiet --message-format=json >"${diagnostics}" 2>/dev/null || true

# Count the diagnostics and attribute them in one pass, so the two numbers
# cannot disagree about what they read.
counted="$(python3 verification/scripts/count-clippy-findings.py "${diagnostics}")"

raw_diagnostics="$(printf '%s\n' "${counted}" | awk '$1 == "RAW" { print $2 }')"
rust_diagnostics="$(printf '%s\n' "${counted}" | awk '$1 == "RUST" { print $2 }')"
total_diagnostics="$(printf '%s\n' "${counted}" | awk '$1 == "TOTAL" { print $2 }')"
current="$(printf '%s\n' "${counted}" | awk '$1 != "RAW" && $1 != "RUST" && $1 != "TOTAL"')"

# ANTI-VACUITY.  A parse that yields nothing used to print a note and let
# every pin compare against zero -- a broken parse made the ratchet GREEN,
# which is worse than the two verdicts that started this.  Nothing parsed
# out of a non-empty diagnostic stream is now a failure, not a note.
if [[ "${raw_diagnostics:-0}" -gt 0 && "${rust_diagnostics:-0}" -eq 0 ]]; then
    echo "RATCHET FAIL: clippy reported ${raw_diagnostics} diagnostic(s), none of them" >&2
    echo "  against a .rs file.  Either the source-file filter is broken -- in which" >&2
    echo "  case every pin would be compared against zero and this would pass -- or" >&2
    echo "  the Rust sources really did reach zero while other findings remain, which" >&2
    echo "  is a good problem and wants a human, not a green." >&2
    exit 1
fi
if [[ "${rust_diagnostics:-0}" -gt 0 && (-z "${current}" || "${total_diagnostics:-0}" -eq 0) ]]; then
    echo "RATCHET FAIL: ${rust_diagnostics} .rs diagnostic(s) collapsed to no findings --" >&2
    echo "  the de-duplication or the attribution is broken." >&2
    exit 1
fi
[[ "${raw_diagnostics:-0}" -gt 0 ]] || echo "RATCHET NOTE: clippy reported no findings at all"

failures=0
while read -r pinned path; do
    [[ -n "${pinned:-}" ]] || continue
    case "${pinned}" in
        \#*) continue ;;
        *) ;; # a count: fall through to the comparison below
    esac
    actual="$(printf '%s\n' "${current}" | awk -v p="${path}" '$2 == p { print $1 }')"
    actual="${actual:-0}"
    if [[ "${actual}" -gt "${pinned}" ]]; then
        echo "RATCHET FAIL: ${path} rose from ${pinned} to ${actual}" >&2
        failures=$((failures + 1))
    fi
done < <(grep -vE '^[[:space:]]*(#|$)' "${RATCHET}" || true) # empty table is caught above

# NOT-FROZEN files must be clean.  s1's generalisation: frozen-or-not is the
# real line and bound-or-not was a special case of it.  tests/ was never
# frozen, so its 24 findings had no more excuse than the bound files' 13 --
# and no clause said so until now.  A file is frozen exactly when a binding
# table says NONE for it; everything else is editable and therefore has no
# excuse.
while read -r source model _form; do
    [[ -n "${source:-}" ]] || continue
    [[ "${model}" != NONE ]] || continue
    actual="$(printf '%s\n' "${current}" | awk -v p="${source}" '$2 == p { print $1 }')"
    if [[ -n "${actual}" ]] && [[ "${actual}" -gt 0 ]]; then
        echo "RATCHET FAIL: ${source} is BOUND but still has ${actual} clippy finding(s)" >&2
        echo "    a graduated file must reach zero, or the pin outlives its reason" >&2
        failures=$((failures + 1))
    fi
done < <(grep -hvE '^[[:space:]]*(#|$)' verification/domains/*/MODEL-CODE-BINDING.txt || true) # absence is caught by the binding gate

# Any tracked .rs file with NO binding row at all is not frozen either --
# tests/ and scripts/ live here.  They get the same zero requirement.
frozen="$(grep -hvE '^[[:space:]]*(#|$)' verification/domains/*/MODEL-CODE-BINDING.txt |
    awk '$2 == "NONE" { print $1 }' | sort || true)"
while read -r count path; do
    [[ -n "${count:-}" ]] || continue
    printf '%s\n' "${frozen}" | grep -qx "${path}" && continue
    if [[ "${count}" -gt 0 ]]; then
        echo "RATCHET FAIL: ${path} is not frozen but has ${count} clippy finding(s)" >&2
        failures=$((failures + 1))
    fi
done < <(printf '%s\n' "${current}")

total="$(printf '%s\n' "${current}" | awk '{ s += $1 } END { print s + 0 }')"
if [[ "${failures}" -ne 0 ]]; then
    echo "RATCHET: ${failures} violation(s); ${total} findings total" >&2
    exit 1
fi
printf 'RATCHET PASS: %s clippy findings, none above its pin, every bound file at zero\n' "${total}"
