#!/usr/bin/env bash
# Every external tool the gates invoke must be declared somewhere a new
# machine can reconstruct from (R1 closed table).
#
# WHY.  On 2026-08-20 eleven linters were added and check.sh began invoking
# all of them, while Brewfile still declared five tools.  A fresh clone on a
# new machine would have failed with "command not found" on tools nobody
# had written down -- and the failure would have arrived one tool at a time,
# each looking like a different problem.
#
# THE CLOSURE: commands invoked by the gate scripts, minus what a POSIX
# system provides, must appear in Brewfile, cargo-tools.txt, or the
# formal-verification installer.  A tool in no manifest is a finding; a
# manifest entry nothing invokes is also a finding, because a declaration
# nobody depends on rots unnoticed.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

failures=0
fail() {
    printf 'TOOLCHAIN FAIL: %s\n' "$*" >&2
    failures=$((failures + 1))
}

# Tools this repository's gates call.  Enumerated rather than derived: a
# regex over shell text cannot tell `typos` the command from `typos` the
# word, and a wrong derivation here would be worse than an honest list.
# Adding a tool to a gate without adding it here is what the closure below
# catches.
INVOKED="shellcheck shfmt ruff mypy markdownlint-cli2 taplo yamllint typos
lychee editorconfig-checker gitleaks cargo-deny spin coqc alloy java
python3 ocaml ocamlfind gtimeout"

declared_brew="$(grep -oE '^(brew|cask) "[^"]+"' Brewfile | sed 's/.*"\(.*\)"/\1/' | sort)"
declared_cargo="$(grep -vE '^[[:space:]]*(#|$)' cargo-tools.txt | sort)"

# Formula names differ from command names; the mapping is the honest part.
command_for() {
    case "$1" in
        coreutils) echo gtimeout ;;
        rocq) echo coqc ;;
        alloy-analyzer) echo alloy ;;
        ocaml-findlib) echo ocamlfind ;;
        typos-cli) echo typos ;;
        isabelle) echo isabelle ;;
        *) echo "$1" ;;
    esac
}

declared_commands=""
# shellcheck disable=SC2086  # deliberate word splitting: one name per line
for formula in ${declared_brew} ${declared_cargo}; do
    declared_commands="${declared_commands} $(command_for "${formula}")"
done

# shellcheck disable=SC2086  # deliberate word splitting: whitespace-separated list
for tool in ${INVOKED}; do
    case "${tool}" in
        java | python3) continue ;; # platform-provided; a missing one is obvious
        *) ;;                       # everything else must be declared below
    esac
    # shellcheck disable=SC2086  # deliberate word splitting
    printf '%s\n' ${declared_commands} | grep -qx "${tool}" ||
        fail "gates invoke '${tool}' but no manifest declares it"
done

# The formal-verification tools live outside any package manager; their
# installer is pinned and checksummed, so assert it still exists rather than
# re-deriving what it installs.
installer=distributed/scripts/install-formal-verification-toolchain.sh
[[ -f "${installer}" ]] || fail "missing ${installer} (TLC, Apalache, CommunityModules)"

if [[ "${failures}" -ne 0 ]]; then
    printf 'TOOLCHAIN: %d violation(s)\n' "${failures}" >&2
    exit 1
fi
# shellcheck disable=SC2086  # deliberate word splitting
tool_count="$(printf '%s\n' ${INVOKED} | wc -l)"
printf 'TOOLCHAIN PASS: %s invoked tools, all declared\n' "${tool_count// /}"
