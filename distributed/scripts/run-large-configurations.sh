#!/usr/bin/env bash
# Regenerable entry point for the large-parameter TLC runs recorded in
# VERIFICATION-LEDGER.md (review round 1, finding [33]: a ledger green
# with no rerun path contradicts the ledger's own provenance rule).
# Runs every *_large.cfg against its module; prints the FINAL statistics
# line only (TLC progress lines carry comma-grouped digits that have
# already fooled a summary grep once -- ledger lesson, 2026-08-16).
set -uo pipefail

# BUDGETS (2026-08-20).  An unbounded "large" run is not evidence, it is a
# resource leak: the 4-nodes x 4-epochs configuration reached 15.5e9 distinct
# states with 6.4e9 still queued at depth 23, consumed 1.6 TB of TLC
# metadata, and projected past 100 days.  Exhaustive proofs live at the base
# sizes; larger sweeps are explicitly BOUNDED and reported as such.
LARGE_RUN_BUDGET_SECONDS="${LARGE_RUN_BUDGET_SECONDS:-1800}"
LARGE_RUN_DEPTH_BOUND="${LARGE_RUN_DEPTH_BOUND:-25}"
LARGE_RUN_MIN_FREE_GIGABYTES="${LARGE_RUN_MIN_FREE_GIGABYTES:-100}"

free_gigabytes() { df -g / | awk 'NR==2 {print $4}'; }

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIRECTORY="$(cd "${SCRIPT_DIRECTORY}/../formal-models/tla-plus" && pwd)"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"

# Parallelism and heap come from the quota, never from literals here
# (the session contract section 5).  This script previously asked for
# more heap than the broker grants a whole slot; the quota is the ceiling.
# shellcheck source=./tlc-resource-quota.sh
. "${SCRIPT_DIRECTORY}/tlc-resource-quota.sh"

# Every run below is depth-first (-dfid), and TLC accepts exactly ONE
# worker in that mode -- it prints its startup banner and then refuses
# (tlaplus issue 548).  Measured 2026-08-20 and pinned as a tool fact by
# selftest-tlc-resource-quota.sh, which reds if a future TLC lifts the
# restriction.  Until this was found, this script asked for every core and
# so could not complete a single large run.
tlc_restrict_worker_count_to 1

# OPTIONAL ARGUMENT: one module name, to run a single configuration.
#
# WHY: the three-configuration sweep was killed from outside this script twice
# on 2026-08-20 (about 33 and about 60 minutes in, both times during the third
# configuration; the supervisor confirms neither was its doing).  gtimeout
# bounds TLC, but nothing here can bound the death of the whole background
# task, so a sweep that keeps dying takes every configuration's result down
# with it.  Run them one at a time and a kill costs one configuration.
#
# A filtered run must never be mistakable for a full sweep, so it says so in
# its output, and the inventory pin below still checks ALL THREE exist.
SELECTED_MODULE="${1:-}"

# Inputs are fingerprinted here and rechecked at the end.  The full-suite gate
# has had this since 2026-08-20; this entry point needs it MORE, not less --
# it runs a 30-minute budget per configuration and copies each model only when
# that configuration begins, so a model edited mid-sweep is verified with
# nobody the wiser.  Live at head means the editor is in another session and
# cannot be told to wait.
#
# R2 sibling of the full-suite gate's defect: this entry point had the same
# glob-shaped fingerprint and the same false claim about it, so both are
# fixed in one commit rather than one now and one after the next audit.
# Coverage is default-total over the domain root; see gate-input-manifest.sh.
GATE_INPUT_MANIFEST_DOMAIN_ROOT="$(cd "${SCRIPT_DIRECTORY}/.." && pwd)"
# shellcheck source=./gate-input-manifest.sh
if ! . "${SCRIPT_DIRECTORY}/gate-input-manifest.sh"; then
    exit 1
fi
if ! gate_input_manifest_prepare; then
    exit 1
fi
# Idling witness: a configuration this sweep reads from outside scripts/.
if ! gate_input_manifest_assert_covers \
    "${MODELS_DIRECTORY}/EpochFencedOwnership_large.cfg"; then
    exit 1
fi
if [[ "${SELECTED_MODULE}" = "--print-input-manifest" ]]; then
    printf '%s\n' "${GATE_INPUT_MANIFEST_TEXT}"
    exit 0
fi

# Private snapshot and evidence record, for the reasons spelled out in
# run-all-formal-models.sh and gate-input-manifest.sh.  This entry point
# needs both MORE than the full-suite gate does: it budgets thirty minutes
# per configuration and copies each model only when that configuration
# begins, so a model edited mid-sweep would otherwise be verified with
# nobody the wiser.
GATE_DOMAIN_NAME="$(basename "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}")"
GATE_KEY="$(basename "$0")"
if [[ -z "${ASHDB_GATE_SNAPSHOT_ROOT:-}" ]]; then
    # shellcheck source=./gate-evidence-record.sh
    if ! . "${SCRIPT_DIRECTORY}/gate-evidence-record.sh"; then
        exit 1
    fi
    gate_snapshot_base="$(mktemp -d "${TMPDIR:-/tmp}/large-configurations-snapshot-XXXXXX")" || exit 1
    # Normalized, because TMPDIR ends in a slash on macOS and the resulting
    # `//` breaks every prefix comparison downstream (measured, not feared).
    gate_snapshot_base="$(cd "${gate_snapshot_base}" && pwd)" || exit 1
    if ! gate_input_manifest_materialize_snapshot \
        "${gate_snapshot_base}/tree" "${gate_snapshot_base}/manifest"; then
        echo "EVIDENCE VOID: could not materialize the input snapshot." >&2
        rm -rf "${gate_snapshot_base}"
        exit 1
    fi
    gate_manifest_digest="$(gate_input_manifest_digest)" || exit 1
    gate_manifest_count="$(gate_input_manifest_count)" || exit 1
    gate_evidence_directory="$(gate_evidence_record_directory "${GATE_DOMAIN_NAME}" "${GATE_KEY}")" || exit 1
    gate_run_id="$(gate_evidence_record_begin \
        "${GATE_DOMAIN_NAME}" \
        "${GATE_DOMAIN_NAME}/scripts/${GATE_KEY}" \
        "${GATE_INPUT_MANIFEST_ROOT}" \
        "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}" \
        "${gate_manifest_digest}" \
        "${gate_manifest_count}" \
        "${gate_snapshot_base}/tree" \
        "evidence:${gate_evidence_directory};scratch:${TMPDIR:-/tmp}" \
        "${SCRIPT_DIRECTORY}/declared-tools.txt" \
        "${TOOLS_ROOT}" \
        "${GATE_KEY}")"
    if [[ -z "${gate_run_id}" ]]; then
        echo "EVIDENCE VOID: could not publish the started record; refusing to run" >&2
        echo "  a sweep whose outcome nothing would be able to report." >&2
        rm -rf "${gate_snapshot_base}"
        exit 1
    fi
    echo "NOTE  evidence record ${gate_evidence_directory}/${gate_run_id}.started"
    echo "NOTE  running from snapshot ${gate_snapshot_base}/tree (${gate_manifest_count} inputs, ${gate_manifest_digest})"
    export ASHDB_GATE_SNAPSHOT_ROOT="${gate_snapshot_base}/tree"
    export ASHDB_GATE_INPUT_MANIFEST_FILE="${gate_snapshot_base}/manifest"
    export ASHDB_GATE_SNAPSHOT_BASE="${gate_snapshot_base}"
    export ASHDB_GATE_RUN_ID="${gate_run_id}"
    export ASHDB_GATE_DOMAIN_NAME="${GATE_DOMAIN_NAME}"
    export ASHDB_GATE_KEY="${GATE_KEY}"
    exec bash "${ASHDB_GATE_SNAPSHOT_ROOT}/${GATE_DOMAIN_NAME}/scripts/${GATE_KEY}" "$@"
fi

# ---- inside the snapshot ------------------------------------------------
# shellcheck source=./gate-evidence-record.sh
if ! . "${SCRIPT_DIRECTORY}/gate-evidence-record.sh"; then
    exit 1
fi
if ! gate_input_manifest_verify_bytes; then
    exit 1
fi

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/large-configurations-XXXXXX")"
# The snapshot outlives nothing: it is removed with the scratch directory.
# An inline handler rather than a function because a function referenced
# only from `trap` reads as dead code to the linter, and reaching for a
# suppression to say "it is not dead" is how suppression lists start.
trap 'rm -rf "${WORK_DIRECTORY}" "${ASHDB_GATE_SNAPSHOT_BASE:-}"' EXIT

# [24] Inventory pin: the glob must find exactly these modules; a lost or
# renamed *_large.cfg would otherwise shrink coverage silently (the
# swallowed-section disease, review r3[24]).
EXPECTED_LARGE_MODULES="EpochFencedOwnership LeaseContinuityAcrossEpochHandover ReplicatedPublishDurability"
found_modules="$(for c in "${MODELS_DIRECTORY}"/*_large.cfg; do basename "${c}" _large.cfg; done | sort | tr '\n' ' ')"
expected_sorted="$(echo "${EXPECTED_LARGE_MODULES}" | tr ' ' '\n' | sort | tr '\n' ' ')"
if [[ "${found_modules}" != "${expected_sorted}" ]]; then
    echo "FAIL  large-run inventory: expected [${expected_sorted}] found [${found_modules}]" >&2
    exit 1
fi

# Verdict for ONE depth-bounded run.  Its own FILE, so the red observation
# in selftest-large-run-verdict.sh runs the same bytes this sweep runs
# rather than a copy it reconstructs; the criteria, their measurement and
# the two defects that produced them are documented there.
# shellcheck source=./classify-bounded-run.sh
if ! . "${SCRIPT_DIRECTORY}/classify-bounded-run.sh"; then
    exit 1
fi

overall_exit=0
# Counted per configuration so the evidence record can say "one of three"
# rather than a bare boolean.  mark_configuration_failed is the single place
# a configuration is declared bad, so a new failure branch cannot forget to
# count itself.
configurations_run=0
configurations_failed=0
mark_configuration_failed() {
    overall_exit="1"
    configurations_failed=$((configurations_failed + 1))
}
if [[ -n "${SELECTED_MODULE}" ]]; then
    case " ${EXPECTED_LARGE_MODULES} " in
        *" ${SELECTED_MODULE} "*) ;;
        *)
            echo "FAIL  unknown module '${SELECTED_MODULE}'; expected one of: ${EXPECTED_LARGE_MODULES}" >&2
            exit 1
            ;;
    esac
    echo "PARTIAL SWEEP: only ${SELECTED_MODULE} (the other configurations were not run)"
fi

for large_cfg in "${MODELS_DIRECTORY}"/*_large.cfg; do
    module="$(basename "${large_cfg}" _large.cfg)"
    if [[ -n "${SELECTED_MODULE}" ]] && [[ "${module}" != "${SELECTED_MODULE}" ]]; then
        continue
    fi
    configurations_run=$((configurations_run + 1))
    run_directory="${WORK_DIRECTORY}/${module}"
    mkdir -p "${run_directory}"
    cp "${MODELS_DIRECTORY}/${module}.tla" "${run_directory}/"
    cp "${large_cfg}" "${run_directory}/run-configuration.cfg"
    echo "== ${module} (large configuration)"
    # [11] The large cfg must check the SAME invariant set as the base cfg;
    # otherwise a long, expensive run can quietly verify less (review
    # r4[11]).  Compared as sorted sets so ordering may differ.
    base_invariants="$(grep '^INVARIANT ' "${MODELS_DIRECTORY}/${module}.cfg" | sort)"
    large_invariants="$(grep '^INVARIANT ' "${large_cfg}" | sort)"
    if [[ "${base_invariants}" != "${large_invariants}" ]]; then
        echo "FAIL  ${module}: large cfg checks a different invariant set than the base cfg" >&2
        diff <(echo "${base_invariants}") <(echo "${large_invariants}") >&2 || true
        mark_configuration_failed
        continue
    fi
    # Measured ONCE and reused: calling it twice let the number in the
    # message differ from the number that made the decision.
    free_gigabytes_now="$(free_gigabytes)"
    if [[ "${free_gigabytes_now}" -lt "${LARGE_RUN_MIN_FREE_GIGABYTES}" ]]; then
        echo "SKIP  ${module}: only ${free_gigabytes_now} GiB free (< ${LARGE_RUN_MIN_FREE_GIGABYTES})" >&2
        mark_configuration_failed
        continue
    fi
    # -dfid bounds the search depth; gtimeout bounds the wall clock.
    # NOT -depth: TLC ignores it in breadth-first mode (measured
    # 2026-08-20 -- depth 13 reached under "-depth 3", identical state
    # count), so the first version of this guard was decorative.  The
    # effect of -dfid is ASSERTED below, because a flag whose effect is
    # never observed is exactly the kind of decoration this campaign
    # keeps finding.
    (cd "${run_directory}" &&
        gtimeout "${LARGE_RUN_BUDGET_SECONDS}" \
            java -XX:+UseParallelGC "-Xmx${TLC_MAX_HEAP}" \
            -cp "${TOOLS_ROOT}/tla2tools.jar" \
            tlc2.TLC -workers "${TLC_WORKER_COUNT}" -deadlock \
            -dfid "${LARGE_RUN_DEPTH_BOUND}" \
            -metadir "${run_directory}/metadata" -cleanup \
            -config run-configuration.cfg \
            "${module}" >tlc.log 2>&1)
    tlc_exit=$?
    # Reclaim the state queue immediately: this is where the 1.6 TB went.
    rm -rf "${run_directory}/metadata"
    grep -E 'distinct states found, 0 states left on queue|depth of the complete' \
        "${run_directory}/tlc.log" || true
    # The quota must be observably in effect, for the same reason the
    # depth bound below must be: an unread limit is decoration.
    if ! assert_tlc_honored_resource_quota "${run_directory}/tlc.log" "${module} large run"; then
        mark_configuration_failed
        continue
    fi
    # The bound must be observably in effect (paired evidence, R3).
    if ! grep -q 'Running depth-first search' "${run_directory}/tlc.log"; then
        echo "FAIL  ${module}: -dfid did not take effect (no depth-first banner) -- the bound is decorative" >&2
        mark_configuration_failed
        continue
    fi
    case "$(classify_bounded_run "${tlc_exit}" "${run_directory}/tlc.log")" in
        pass)
            echo "PASS  ${module} depth-bounded run (dfid <= ${LARGE_RUN_DEPTH_BOUND}, no violation)"
            ;;
        violation)
            # A counterexample in a large configuration is a FINDING, not a
            # harness failure, and must not be buried in the generic branch.
            echo "FAIL  ${module}: INVARIANT VIOLATED in the large configuration -- this is a model/protocol finding:" >&2
            grep -m1 -E 'Invariant [A-Za-z]+ is violated' "${run_directory}/tlc.log" >&2
            mark_configuration_failed
            ;;
        incomplete)
            # Budget exhausted: NOT a pass and NOT a failure of the model -- an
            # honest INCOMPLETE, with the reach it achieved.
            echo "INCOMPLETE  ${module}: wall-clock budget ${LARGE_RUN_BUDGET_SECONDS}s exhausted; reached $(grep -Eo '[0-9,]+ distinct states found' "${run_directory}/tlc.log" | tail -1 || true)" >&2
            mark_configuration_failed
            ;;
        *)
            echo "FAIL  ${module} bounded run (exit ${tlc_exit}); tail:" >&2
            tail -5 "${run_directory}/tlc.log" >&2
            mark_configuration_failed
            ;;
    esac
done
# Evidence is void if the snapshot no longer holds what was measured.  A
# voided sweep publishes no finished record, so its residue reads as
# "started, never decided" -- which is what happened.
if ! gate_input_manifest_verify_bytes; then
    exit 1
fi

if [[ "${overall_exit}" -eq 0 ]]; then
    large_run_verdict=green
else
    large_run_verdict=red
fi
if ! gate_evidence_record_finish "${ASHDB_GATE_DOMAIN_NAME}" "${ASHDB_GATE_RUN_ID}" \
    "${overall_exit}" "${large_run_verdict}" "${configurations_run}" \
    "${configurations_failed}" "${ASHDB_GATE_KEY}"; then
    echo "EVIDENCE VOID: the sweep finished but its verdict could not be recorded." >&2
    exit 1
fi

exit "${overall_exit}"
