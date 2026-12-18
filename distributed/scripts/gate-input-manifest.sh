#!/usr/bin/env bash
# Sourced library (not an entry point): the INPUT MANIFEST of a domain gate,
# and the private SNAPSHOT the gate runs from.
#
# WHAT IT IS: every file whose bytes can change this domain's verdict, each
# with its hash.  A gate materializes exactly those paths into a private
# snapshot and re-executes itself inside it, so nothing another session does
# to the working tree afterwards can reach the run.
#
# WHY THE SET IS TOTAL RATHER THAN A LIST (2026-08-20, the defect that
# produced this file).  Both entry points in this domain used to hash a
# hand-written set of globs -- `scripts/*.sh`, `scripts/*.py`,
# `formal-models/*/*` in the full-suite gate; `*.tla`, `*.cfg` and the quota
# library in the large-run entry point -- under a comment reading "every
# file this run's verdict depends on".  That sentence was false in two
# places at once, and both omissions fed REPORTED checks:
#
#   distributed/VERIFICATION-LEDGER.md   read by assert-ledger-inventory-
#                                        matches-run.sh, whose verdict is a
#                                        PASS/FAIL line of the run
#   distributed/ARCHITECTURE.md          read by assert-map-entry-field-
#                                        closure.py, likewise
#
# An include list is the spelling set R5 forbids: it can only be patched,
# never completed, and every future input starts life outside it.  Coverage
# is therefore DEFAULT-TOTAL over the domain root and derived from git, so a
# file added tomorrow is covered without anyone remembering anything.
#
# WHY THE SNAPSHOT (supervisor ruling, 2026-08-20, G1+G9 judged as one).
# Detection was the earlier answer: fingerprint at the start, re-check
# before the summary, void if they differ.  It is the right answer only
# while a gate reads the LIVE working tree, and it charges a real price --
# any edit anywhere under the domain root kills a run in flight, including
# edits to prose the gate never reads.  the session contract 7d had rejected
# snapshotting because a WHOLE-REPOSITORY snapshot breaks gates that write
# results back.  The manifest changes what is being proposed: the snapshot
# is exactly the enumerated paths, bounded and decidable, and its digest is
# a number the run had to compute anyway.  So the run is immune rather than
# merely alert, and the output surface stays in the real tree, declared.
#
# WHAT GOES RED IF THIS IS IDLING -- asked of every mechanism here, because
# a coverage check that silently covers nothing is the exact shape of the
# defect above:
#
#   enumeration collapses (wrong root, no git, pathspec typo)
#       -> gate_input_manifest_prepare fails on the empty list
#   enumeration succeeds but hashing silently drops files
#       -> the same function compares the two stages' counts
#   the manifest gets re-narrowed to a subdirectory
#       -> gate_input_manifest_assert_covers, to which each entry point
#          passes files it demonstrably reads from OUTSIDE its own directory
#   the snapshot is not really a copy of what was measured
#       -> gate_input_manifest_verify_bytes, run inside the snapshot before
#          any work and again before the summary
#   the manifest is stable because it hashes nothing that matters
#       -> perturbation evidence in VERIFICATION-LEDGER.md: one byte into
#          the ledger changes the digest, reverting restores it
#
# The assert_covers witness list is a LOWER BOUND, never the definition of
# coverage.  That distinction is the point: a witness can be incomplete
# without being wrong, whereas an include list that is incomplete IS the
# wrong answer and says nothing about it.
#
# CONTRACT FOR CALLERS:
#   1. set GATE_INPUT_MANIFEST_DOMAIN_ROOT to the absolute domain root
#   2. source this file
#   3. call gate_input_manifest_prepare and exit non-zero if it fails.  It
#      resolves the mode (live tree or snapshot), validates non-vacuity, and
#      publishes GATE_INPUT_MANIFEST_TEXT / _ROOT / _DIGEST / _COUNT.  A
#      caller that skips it dies on an unset variable under `set -u` rather
#      than computing an empty manifest that compares equal to itself.
#
# THE OUTPUT SURFACE IS NOT AN INPUT.  Anything a gate writes back -- run
# logs, evidence records, ledger updates -- must live outside the domain
# root, or the gate would count its own products among its inputs and void
# itself (the session contract 7b, in its self-referential form).

# Set by gate_input_manifest_prepare; read by everything else here.
GATE_INPUT_MANIFEST_TEXT=""
GATE_INPUT_MANIFEST_ROOT=""

# Digest and count are functions, not variables: a sourced library's
# variables look unused to every linter that reads it alone, and reaching
# for an exception on a lint is how exception lists start.
gate_input_manifest_digest() {
    local digest
    digest="$(shasum <<<"${GATE_INPUT_MANIFEST_TEXT}")" || return 1
    cut -d' ' -f1 <<<"${digest}"
}

gate_input_manifest_count() {
    grep -c '.' <<<"${GATE_INPUT_MANIFEST_TEXT}"
}

gate_input_manifest_paths_from_git() {
    # Tracked PLUS untracked-but-not-ignored.  Both halves are load-bearing:
    # --cached alone would miss a model file that exists on disk and has not
    # been committed yet -- precisely how the next uncovered input would
    # arrive -- while a bare find(1) sweep would pull in ignored build
    # droppings such as __pycache__ and make the digest depend on whether
    # python happened to import a script this time.
    #
    # Output is repository-relative, so a byte-identical copy of the tree
    # elsewhere yields the same manifest: the digest addresses the CONTENT,
    # not the machine it was computed on.  That property is what lets the
    # snapshot below be checked against the measurement.
    git -C "$1" ls-files --cached --others --exclude-standard -- "$2"
}

gate_input_manifest_hash_paths() (
    # gate_input_manifest_hash_paths <root> <newline-separated relative paths>
    # Prints "<sha1>  <relative path>".  Errors are NOT sent to /dev/null: a
    # file that cannot be hashed has to be audible, and the count comparison
    # in gate_input_manifest_prepare turns it into a stop.
    local root="$1" paths="$2" path status=0
    cd "${root}" || return 1
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        shasum -- "${path}" || status=1
    done <<<"${paths}"
    return "${status}"
)

gate_input_manifest_prepare() {
    local repository_root paths path_count manifest manifest_count

    if [[ -n "${ASHDB_GATE_INPUT_MANIFEST_FILE:-}" ]]; then
        # SNAPSHOT MODE: the manifest was measured by the parent process
        # against the live tree and is now authoritative.  Re-deriving it
        # here is impossible by construction -- a snapshot is not a git
        # working tree -- and that is the point, not a limitation.
        if [[ -z "${ASHDB_GATE_SNAPSHOT_ROOT:-}" ]]; then
            echo "EVIDENCE VOID: ASHDB_GATE_INPUT_MANIFEST_FILE is set without" >&2
            echo "  ASHDB_GATE_SNAPSHOT_ROOT; the manifest would describe a tree" >&2
            echo "  nobody named." >&2
            return 1
        fi
        if [[ ! -f "${ASHDB_GATE_INPUT_MANIFEST_FILE}" ]]; then
            echo "EVIDENCE VOID: manifest file ${ASHDB_GATE_INPUT_MANIFEST_FILE} is gone." >&2
            return 1
        fi
        GATE_INPUT_MANIFEST_TEXT="$(cat "${ASHDB_GATE_INPUT_MANIFEST_FILE}")"
        GATE_INPUT_MANIFEST_ROOT="${ASHDB_GATE_SNAPSHOT_ROOT}"
    else
        # LIVE MODE: measure the working tree.
        if [[ -z "${GATE_INPUT_MANIFEST_DOMAIN_ROOT:-}" ]]; then
            echo "EVIDENCE VOID: GATE_INPUT_MANIFEST_DOMAIN_ROOT is unset." >&2
            return 1
        fi
        if [[ ! -d "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}" ]]; then
            echo "EVIDENCE VOID: domain root is not a directory: ${GATE_INPUT_MANIFEST_DOMAIN_ROOT}" >&2
            return 1
        fi
        repository_root="$(git -C "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}" rev-parse --show-toplevel 2>/dev/null)"
        if [[ -z "${repository_root}" ]]; then
            echo "EVIDENCE VOID: ${GATE_INPUT_MANIFEST_DOMAIN_ROOT} is not inside a git" >&2
            echo "  working tree, so its input set cannot be enumerated." >&2
            return 1
        fi
        paths="$(gate_input_manifest_paths_from_git "${repository_root}" "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}")"
        path_count="$(grep -c '.' <<<"${paths}")"
        if [[ "${path_count}" -lt 1 ]]; then
            echo "EVIDENCE VOID: the input manifest is empty, so every integrity" >&2
            echo "  check built on it would compare nothing against nothing and pass." >&2
            return 1
        fi
        manifest="$(gate_input_manifest_hash_paths "${repository_root}" "${paths}")"
        manifest_count="$(grep -c '.' <<<"${manifest}")"
        if [[ "${manifest_count}" -ne "${path_count}" ]]; then
            echo "EVIDENCE VOID: enumerated ${path_count} input(s) but hashed ${manifest_count}." >&2
            echo "  Something under the domain root could not be read; a partial" >&2
            echo "  manifest is a partial guard.  (A path whose name forces git to" >&2
            echo "  quote it surfaces here too, and stopping is the right answer.)" >&2
            return 1
        fi
        GATE_INPUT_MANIFEST_TEXT="${manifest}"
        GATE_INPUT_MANIFEST_ROOT="${repository_root}"
    fi

    manifest_count="$(gate_input_manifest_count)"
    if [[ "${manifest_count}" -lt 1 ]]; then
        echo "EVIDENCE VOID: the input manifest is empty." >&2
        return 1
    fi
    return 0
}

gate_input_manifest_relative_paths() {
    sed -E 's/^[0-9a-f]+  //' <<<"${GATE_INPUT_MANIFEST_TEXT}"
}

gate_input_manifest_assert_covers() {
    # gate_input_manifest_assert_covers <absolute path>...
    #
    # The idling witness.  Callers pass files they read FROM OUTSIDE their
    # own directory -- exactly the class the old glob lists missed -- so that
    # re-narrowing the manifest to a subdirectory fails here loudly instead
    # of succeeding quietly.
    # Paths are NORMALIZED before the prefix is stripped.  Not defensive
    # decoration: the first end-to-end run of the snapshot died here because
    # TMPDIR ends in a slash on macOS, so the snapshot root carried a `//`
    # that `cd && pwd` had already removed from the domain root -- the
    # prefix strip then matched nothing and a covered file was reported as
    # uncovered.  Every component-level test had passed.
    local paths absolute directory base normalized relative missing=0 root
    paths="$(gate_input_manifest_relative_paths)"
    root="$(cd "${GATE_INPUT_MANIFEST_ROOT}" && pwd)" || return 1
    for absolute in "$@"; do
        directory="$(dirname "${absolute}")" || return 1
        base="$(basename "${absolute}")" || return 1
        normalized="$(cd "${directory}" && pwd)/${base}" || return 1
        relative="${normalized#"${root}"/}"
        if ! grep -qxF -- "${relative}" <<<"${paths}"; then
            echo "EVIDENCE VOID: the input manifest does not cover ${relative}," >&2
            echo "  which this run reads.  The manifest is supposed to be total" >&2
            echo "  over the domain root." >&2
            missing=1
        fi
    done
    return "${missing}"
}

gate_input_manifest_verify_bytes() {
    # Re-hash the manifest's paths under the current root and require the
    # result to be identical.  Inside a snapshot this proves the copy still
    # holds the bytes that were measured; it is cheap enough to run both
    # before any work and before the summary.
    local actual paths
    paths="$(gate_input_manifest_relative_paths)" || return 1
    actual="$(gate_input_manifest_hash_paths "${GATE_INPUT_MANIFEST_ROOT}" "${paths}")"
    if [[ "${actual}" != "${GATE_INPUT_MANIFEST_TEXT}" ]]; then
        echo "EVIDENCE VOID: the inputs under ${GATE_INPUT_MANIFEST_ROOT} no longer" >&2
        echo "  hash to the manifest this run was prepared from." >&2
        diff <(printf '%s\n' "${GATE_INPUT_MANIFEST_TEXT}") <(printf '%s\n' "${actual}") >&2 || true
        return 1
    fi
    return 0
}

gate_input_manifest_materialize_snapshot() {
    # gate_input_manifest_materialize_snapshot <snapshot-root> <manifest-file>
    #
    # Copies EXACTLY the manifest's paths, preserving repository-relative
    # structure, and writes the manifest beside the tree rather than inside
    # it (a manifest stored inside the snapshot would be a file the manifest
    # does not describe, and the byte check would have to special-case it --
    # the beginning of an exception list).
    local snapshot_root="$1" manifest_file="$2" path paths
    paths="$(gate_input_manifest_relative_paths)" || return 1
    mkdir -p "${snapshot_root}" || return 1
    while IFS= read -r path; do
        [[ -n "${path}" ]] || continue
        mkdir -p "${snapshot_root}/$(dirname "${path}")" || return 1
        cp "${GATE_INPUT_MANIFEST_ROOT}/${path}" "${snapshot_root}/${path}" || return 1
    done <<<"${paths}"
    printf '%s\n' "${GATE_INPUT_MANIFEST_TEXT}" >"${manifest_file}" || return 1
    return 0
}
