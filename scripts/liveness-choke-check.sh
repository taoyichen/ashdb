#!/bin/sh
# R5/M3 choke-point gate. THREE checks, each with a stated mechanism:
#
# Routing the filesystem primitives listed in scripts/choke-primitives.txt
# through a choke helper is enforced by NAME RESOLUTION, not by grep (the
# list is an enumeration, not "every mutating entry point" — that wording
# was struck as false in round 4 and survived here until round 8):
# clippy.toml is derived from that list and bans them crate-wide, and check.sh
# runs clippy with -D warnings, so a direct call anywhere is a build failure
# regardless of spelling, import form or alias. These three checks guard
# THAT mechanism, each covering a different way it could go dead:
#
#   1. THE BAN STILL FIRES (positive control, scripts/choke-selftest.sh).
#      Covers the CONFIG and TOOLCHAIN surface: a pruned or misspelled
#      entry, a [lints.clippy] level, a .cargo rustflag, a clippy release
#      renaming the lint, or `-D warnings` disappearing from check.sh.
#      It cannot see item-local attributes — it compiles its own crate.
#
#   2. CALL SITES, SUPPRESSION FORCED OFF. Covers what the control
#      structurally cannot: a suppression written in THIS repo's source.
#      Rather than hunting attributes (a spelling set — round 5 broke its
#      own regex widening it, and rustfmt wraps long attributes past any
#      line-based grep), re-run clippy over the real crate with
#      `--force-warn clippy::disallowed_methods`, which overrides every
#      attribute and every configured level, and require every reported
#      call site to be in an fsops module, a `#[cfg(test)]` region, or
#      tests/. 1 + 2 is the pair that closes; neither alone does.
#      (Round-3 killed the blocklist at the CALL site; round-4 showed the
#      replacement had merely moved it to the escape hatch; round-5 showed
#      the control matching clippy's own "entry does not resolve" warning as
#      a detection; round-6 removed the escape-hatch blocklist too.)
#
#   3. ERROR TRIPWIRE (M3, DESIGN.md §7b). Every category-collapse spelling
#      (`.is_err()`, `Err(_) =>`, `let _ =`) in non-test crate code must
#      carry an `error-tripwire:` note. This IS a tripwire, not a proof —
#      `.ok()` and friends are caught by the §7 contract tests and the
#      standing review lens (the earlier design notes §2.3 states the limit honestly).
#
# Test code is excluded by CONSTRUCTION: at most one `#[cfg(test)]` marker
# per file, it must introduce a trailing `mod <name> {`, and every line
# after that opening must be indented, blank, a col-0 `}`, or a col-0 `//`
# comment — under rustfmt (gate-enforced) a top-level item smuggled below
# the test module starts at column 0 and reddens the gate.
set -eu
cd "$(dirname "$0")/.."

STRAY_MARK=$(mktemp)
trap 'rm -f "$STRAY_MARK"' EXIT

echo "-- the ban still fires (positive control)"
# Config/toolchain surface — see header check 1.
scripts/choke-selftest.sh

echo "-- call sites with suppression FORCED OFF: only sanctioned files may appear"
# Round-6 removed the last blocklist in this stack. The previous form grepped
# for `allow`/`expect` ATTRIBUTES — a spelling set that (a) lost the bare
# `#[allow(warnings)]` form when round 5 "widened" it, and (b) was line-based
# while rustfmt WRAPS any attribute past ~100 columns, so the idiomatic
# `#[expect(clippy::disallowed_methods, reason = "…")]` escaped simply by
# being reformatted.
#
# So stop policing where suppressions are WRITTEN and observe where the
# banned CALLS are, with suppression forced off. `--force-warn` overrides
# every allow/expect attribute (any spelling, any group including bare
# `warnings`, wrapped or not) AND every configured level (Cargo.toml
# [lints], .cargo config) — measured against all four. What is left is a
# name-resolution fact, the file each call site lives in, and the rule is
# that it must be a sanctioned one.
FORCED=$(mktemp)
trap 'rm -f "$STRAY_MARK" "$FORCED"' EXIT
cargo clippy --all-targets --quiet --message-format=json -- \
    --force-warn clippy::disallowed_methods >"${FORCED}" 2>/dev/null || true

# JSON, not the human format: a diagnostic's primary span for
# macro-expanded code points at the macro DEFINITION, so a one-line
# `macro_rules!` parked in a sanctioned file would launder engine calls
# (round-7). The expansion chain in the JSON resolves each site to where it
# was actually WRITTEN. Python3 is already this repo's script-side tool
# (make-mutation-fixture.sh); the shipped crate stays dependency-free.
if ! python3 scripts/classify-disallowed-method-call-sites.py "${FORCED}"; then
    echo stray >>"${STRAY_MARK}"
fi

echo "-- error tripwire (M3): category-collapse spellings must be annotated"
TRIPWIRE_PATTERN='\.is_err\(\)|Err\(_\) =>|let _ ='
TRIPWIRE_TOKENS='error-tripwire:'

# scan_region <file> <scan_lines> <pattern> <tokens-regex> <label>
scan_region() {
    f=$1
    scan_lines=$2
    pattern=$3
    tokens=$4
    label=$5
    head -n "${scan_lines}" "${f}" | grep -nE "${pattern}" | cut -d: -f1 |
        while IFS= read -r ln; do
            # The token may sit on the line itself or on an adjacent PURE-comment
            # line (rustfmt relocates trailing comments); a code line carrying a
            # trailing token is itself a guarded site and cannot cover a
            # neighbour.
            self=$(sed -n "${ln}p" "${f}")
            prevline=$(sed -n "$((ln - 1))p" "${f}" | sed 's/^[[:space:]]*//')
            nextline=$(sed -n "$((ln + 1))p" "${f}" | sed 's/^[[:space:]]*//')
            ok=""
            if printf '%s' "${self}" | grep -qE "${tokens}"; then ok=1; fi
            case "${prevline}" in
                '//'*) if printf '%s' "${prevline}" | grep -qE "${tokens}"; then ok=1; fi ;;
                *) ;; # not a comment line, so it cannot carry the reason
            esac
            case "${nextline}" in
                '//'*) if printf '%s' "${nextline}" | grep -qE "${tokens}"; then ok=1; fi ;;
                *) ;; # not a comment line, so it cannot carry the reason
            esac
            if [ -z "${ok}" ]; then
                echo "${f}:${ln} [${label}]: $(printf '%s' "${self}" | sed 's/^[[:space:]]*//')"
                echo stray >>"${STRAY_MARK}"
            fi
        done
}

find src -name '*.rs' | LC_ALL=C sort | while IFS= read -r f; do
    markers=$(grep -c '^#\[cfg(test)\]' "${f}") || true
    if [ "${markers}" -gt 1 ]; then
        echo "liveness-choke: ${f} has ${markers} '#[cfg(test)]' markers — the gate can"
        echo "  only bound ONE trailing test module; restructure the file."
        echo stray >>"${STRAY_MARK}"
        continue
    fi
    if [ "${markers}" -eq 1 ]; then
        limit=$(grep -n '^#\[cfg(test)\]' "${f}" | head -1 | cut -d: -f1)
        after=$(sed -n "$((limit + 1))p" "${f}")
        if ! printf '%s\n' "${after}" | grep -qE '^mod [a-z_][a-z0-9_]* \{$'; then
            echo "liveness-choke: ${f}:${limit}: '#[cfg(test)]' not followed by a"
            echo "  'mod <name> {' test module — the gate cannot bound the test region."
            echo stray >>"${STRAY_MARK}"
            continue
        fi
        if ! awk -v start="$((limit + 1))" '
            NR > start && $0 != "" && $0 !~ /^[ \t]/ && $0 !~ /^}[ \t]*$/ && $0 !~ /^\/\// {
                print FILENAME ":" NR ": engine code below the test module escapes the gate:"
                print "  " $0
                bad = 1
            }
            END { exit bad }' "${f}"; then
            echo stray >>"${STRAY_MARK}"
            continue
        fi
        scan_lines=$((limit - 1))
    else
        scan_lines=$(wc -l <"${f}")
    fi
    scan_region "${f}" "${scan_lines}" "${TRIPWIRE_PATTERN}" "${TRIPWIRE_TOKENS}" error-tripwire
done

if [ -s "${STRAY_MARK}" ]; then
    echo "^ choke-point violation(s)."
    echo "  [call site] only fsops modules and test code may call a banned"
    echo "  primitive; everything else routes through fsops. Suppressing the"
    echo "  lint does not help — this check forces it back on."
    echo "  [error-tripwire] a .is_err()/Err(_) =>/let _ = on a protocol path must"
    echo "  not collapse error categories (DESIGN.md §7b); annotate the conscious"
    echo "  decision with 'error-tripwire: <reason>'."
    exit 1
fi
echo "choke points (positive control + forced call-site scan + error tripwire): clean"
