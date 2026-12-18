#!/bin/sh
# POSITIVE CONTROL for the R5 file-mutation choke (constitution R3: a gate
# never observed red does not exist; round-4 re-audit proved four separate
# ways to silence the ban while every gate stayed green).
#
# Rather than enumerating the ways the ban could be disabled — a blocklist,
# which failed three rounds running — this asserts the ban still FIRES:
# a throwaway crate carrying this repo's clippy.toml and [lints] tables
# verbatim, plus scripts/choke-probe.rs which calls every primitive in
# scripts/choke-primitives.txt. Each primitive must appear in clippy's
# diagnostics, and -D warnings must turn that into a build failure.
#
# SCOPE, stated exactly (round-5/6 re-audit killed the earlier overclaim):
# this covers the CONFIG and TOOLCHAIN surface — a [lints.clippy] level, a
# .cargo/config rustflag, a pruned clippy.toml, a path that no longer
# resolves, a clippy version that dropped the lint. It compiles its OWN
# crate, so it CANNOT see an attribute written in this repo's source;
# liveness-choke-check.sh covers that by re-running clippy over the real
# crate with --force-warn.
set -eu
cd "$(dirname "$0")/.."

PRIMITIVES=scripts/choke-primitives.txt
PROBE=scripts/choke-probe.rs
[ -f "${PRIMITIVES}" ] || {
    echo "choke-selftest: missing ${PRIMITIVES}"
    exit 1
}
[ -f "${PROBE}" ] || {
    echo "choke-selftest: missing ${PROBE}"
    exit 1
}
[ -f clippy.toml ] || {
    echo "choke-selftest: missing clippy.toml — the R5 ban is UNCONFIGURED"
    exit 1
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "${WORK}/src"
cp clippy.toml "${WORK}/clippy.toml"
cp "${PROBE}" "${WORK}/src/main.rs"
# Carry the repo's lint configuration verbatim: a [lints.clippy] relaxation
# in Cargo.toml must reach the probe, or this control would not detect it.
{
    echo '[package]'
    echo 'name = "choke-probe"'
    echo 'version = "0.0.0"'
    echo 'edition = "2021"'
    echo '[dependencies]'
    awk '/^\[lints/{p=1} p&&/^\[/&&!/^\[lints/{p=0} p' Cargo.toml
} >"${WORK}/Cargo.toml"
# And any rustflags the repo pins for itself.
if [ -d .cargo ]; then
    cp -R .cargo "${WORK}/.cargo"
fi

OUT="${WORK}/clippy.out"
(cd "${WORK}" && cargo clippy --message-format=short >"${OUT}" 2>&1) || true
if grep -q '^error\[' "${OUT}" || grep -q 'error: could not compile' "${OUT}"; then
    echo "choke-selftest: the probe crate does not COMPILE — the control is void:"
    grep -E '^error' "${OUT}" | head -5
    exit 1
fi

# A ban entry whose path stopped resolving is DEAD: clippy says so as a plain
# warning that -D warnings does not escalate. Round-5 re-audit: the previous
# per-primitive check greped the whole output for the backticked path, and
# THIS diagnostic contains it — so a misspelled entry satisfied its own
# detection test and the primitive was unbanned crate-wide with every gate
# green. Fail on it explicitly, before the per-primitive loop.
if grep -q 'does not refer to a reachable' "${OUT}"; then
    echo "choke-selftest: clippy.toml has DEAD ban entries (path does not resolve):"
    grep 'does not refer to a reachable' "${OUT}" | head -10
    exit 1
fi

# A DUPLICATED entry displaces a primitive silently: the two-way diff sorts
# both sides so duplicates agree, and the loop below just checks the same
# path twice while the displaced one is never checked (round-6 re-audit).
DUPES=$(grep -vE '^[[:space:]]*(#|$)' "${PRIMITIVES}" | LC_ALL=C sort | uniq -d)
if [ -n "${DUPES}" ]; then
    echo "choke-selftest: duplicate entries in ${PRIMITIVES}:"
    printf '%s\n' "${DUPES}"
    exit 1
fi

MISSING=0
while IFS= read -r path; do
    case "${path}" in
        '' | '#'*) continue ;;
        *) ;; # a real primitive path: fall through and check clippy flagged it
    esac
    # Anchor on the DETECTION diagnostic, never on the bare path: other
    # clippy messages (notably the dead-entry warning above) also carry it.
    if ! grep -qF "use of a disallowed method \`${path}\`" "${OUT}"; then
        echo "choke-selftest: clippy did NOT flag ${path}"
        MISSING=$((MISSING + 1))
    fi
done <"${PRIMITIVES}"

if [ "${MISSING}" -gt 0 ]; then
    echo ""
    echo "^ ${MISSING} banned primitive(s) went undetected. The R5 choke is not"
    echo "  enforcing what it claims. Causes to check, in order: clippy.toml"
    echo "  pruned or its path misspelled (clippy reports 'does not refer to a"
    echo "  reachable function' as a plain warning); a [lints.clippy] level or"
    echo "  .cargo/config rustflag relaxing the lint; scripts/choke-probe.rs no"
    echo "  longer calling the primitive; a clippy release that renamed it."
    echo "  Full diagnostics: ${OUT} (kept only until this script exits)"
    grep -c 'disallowed method' "${OUT}" | sed 's/^/  diagnostics seen: /'
    exit 1
fi
# Reporting is not enforcing. The whole stack rests on ONE flag —
# `cargo clippy ... -D warnings` in check.sh — turning these warnings into a
# build failure; drop it and every primitive is still "flagged" and nothing
# fails (round-5 re-audit). Assert the escalation, not just the report.
if (cd "${WORK}" && cargo clippy --quiet -- -D warnings >/dev/null 2>&1); then
    echo "choke-selftest: clippy reports the primitives but -D warnings does NOT"
    echo "  fail the build — the ban is advisory. Check that nothing downgrades"
    echo "  the lint (a [lints] level, a .cargo/config rustflag, an --allow)."
    exit 1
fi
# Grep the EXECUTABLE text only: a commented-out invocation satisfied the
# previous form, so the one flag the whole ban rests on could be deleted
# with this gate green (round-6 re-audit). Same for the gate wiring — a
# gate nothing calls enforces nothing.
# Strip whole-line comments AND trailing ones: round-7 found the claim
# "executable text only" false for `some_cmd   # cargo clippy -- -D warnings`.
CHECK_CODE=$(sed -e 's/[[:space:]]#.*$//' -e '/^[[:space:]]*#/d' scripts/check.sh)
if ! printf '%s\n' "${CHECK_CODE}" | grep -qE 'clippy .*-D warnings'; then
    echo "choke-selftest: scripts/check.sh no longer RUNS clippy with -D warnings"
    echo "  — the ban would stop failing the batch gate."
    exit 1
fi
for gate in liveness-choke-check.sh spec-conformance.sh gate-selftest.sh; do
    if ! printf '%s\n' "${CHECK_CODE}" | grep -qF "scripts/${gate}"; then
        echo "choke-selftest: scripts/check.sh no longer invokes scripts/${gate}"
        echo "  — a gate nothing calls enforces nothing."
        exit 1
    fi
done

COUNT=$(grep -cvE '^[[:space:]]*(#|$)' "${PRIMITIVES}")
echo "choke-selftest: all ${COUNT} banned primitives observed flagged AND escalated"
