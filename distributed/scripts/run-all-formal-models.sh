#!/usr/bin/env bash
# The gate for the distributed/ formal-verification campaign.
#
# For EVERY model this script runs three kinds of evidence (R3 discipline:
# a green that was never observed red counts as nonexistent):
#   GREEN     the base model: checker exits 0, explicit success banner.
#   PROBE-RED anti-vacuity probes: an invariant NEGATING a state the model
#             must reach is checked; the checker MUST report a violation.
#             A green probe means the model never exercises that flow.
#   MUTANT-RED mutation fixtures: a marked protocol guard is weakened in a
#             scratch copy; the checker MUST report a violation of the
#             expected invariant.  Every substitution is verified to have
#             actually hit (the batch-edit lesson from the repository's
#             the engineering notes applies to model files too).
#
# Red assertions use the CHECKER'S OWN exit code plus its own violation
# banner -- never a downstream grep alone (round-3 lesson: a probe harness
# once inverted its own criterion).  TLC: exit 0 = clean, exit 12 = safety
# violation (observed 2026-08-16, recorded in VERIFICATION-LEDGER.md).
set -uo pipefail

# The state-count bookkeeping below uses an associative array (bash 4+).
# macOS ships bash 3.2 as /bin/bash; fail loudly rather than degrade into a
# silently weaker gate (the campaign's fail-closed discipline).
if [[ "${BASH_VERSINFO[0]:-0}" -lt 4 ]]; then
    echo "this gate requires bash 4+ (found ${BASH_VERSION:-unknown}); install a modern bash" >&2
    exit 1
fi

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELS_DIRECTORY="$(cd "${SCRIPT_DIRECTORY}/../formal-models" && pwd)"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"
# The files this run reads are fingerprinted now and re-checked before the
# summary.  Not hypothetical: on 2026-08-20 another session rewrote
# verification/scripts/heavy-slot-broker.sh nine minutes into a 48-minute
# run of THIS gate.  bash reads a script incrementally, so the still-running
# broker resumed at a byte offset that now landed inside different text and
# executed a fragment of a comment as a command -- "line 113: one: command
# not found", exit 127, from a file whose line 113 did not exist when the
# run started.  The gate's own verdict survived (94/94, its own summary),
# but the WRAPPER's exit code was decided by somebody else's editor.
#
# Live at head means every session shares one working tree, so "do not edit
# a script while it runs" cannot be self-enforced: the editor is in another
# session.  This detects the survivable case and voids the evidence.  It
# cannot detect the case where this file itself is corrupted mid-flight --
# that run dies where it stands.  Preventing that (re-exec from a private
# snapshot) is a campaign-wide decision about every long-running script, and
# is filed in verification/domains/distributed/a cross-domain proposal rather
# than settled unilaterally here.
#
# WHAT IS FINGERPRINTED is no longer decided here.  This gate used to hash
# three globs under a comment claiming they were every file its verdict
# depends on; two files feeding REPORTED checks sat outside them.  Coverage
# is now default-total over the domain root, derived from git, and the
# reasoning lives with the mechanism in gate-input-manifest.sh.
GATE_INPUT_MANIFEST_DOMAIN_ROOT="$(cd "${SCRIPT_DIRECTORY}/.." && pwd)"
# shellcheck source=./gate-input-manifest.sh
if ! . "${SCRIPT_DIRECTORY}/gate-input-manifest.sh"; then
    exit 1
fi
if ! gate_input_manifest_prepare; then
    exit 1
fi
# The idling witness.  Both files below are read by checks that print a
# PASS/FAIL line of this run, and both live OUTSIDE scripts/ and
# formal-models/ -- which is exactly where the old glob list stopped
# looking.  Narrowing the manifest back to a subdirectory fails here.
if ! gate_input_manifest_assert_covers \
    "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}/VERIFICATION-LEDGER.md" \
    "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}/ARCHITECTURE.md"; then
    exit 1
fi
# Arguments are rejected unless recognized.  Before this the gate ignored
# argv entirely, so a mistyped flag ran a full suite that answered a
# different question than the one asked.
case "${1:-}" in
    "") ;;
    --print-input-manifest)
        # Prints what this gate considers its inputs and exits, so the
        # manifest's coverage can be checked in a second rather than
        # inferred from a forty-eight minute run -- and so a cross-domain
        # checker can compare it against the domain's file set without
        # reimplementing this enumeration.
        printf '%s\n' "${GATE_INPUT_MANIFEST_TEXT}"
        exit 0
        ;;
    *)
        echo "usage: $(basename "$0") [--print-input-manifest]" >&2
        exit 2
        ;;
esac

# The run log is a PRECONDITION, checked here rather than only where it is
# consumed a thousand lines below.  It feeds the one check that notices a
# check going missing (the ledger registry comparison), and that check used
# to be skipped silently when the variable was unset -- so a forgotten
# environment variable removed the coverage check and the summary still said
# every check passed.  Checking it at minute zero also means a forty-eight
# minute run does not die of it at minute forty-eight.
if [[ -z "${FORMAL_MODELS_RUN_LOG:-}" ]]; then
    echo "EVIDENCE VOID: FORMAL_MODELS_RUN_LOG is unset, so the ledger's check" >&2
    echo "  registry could not be compared against this run -- the check that" >&2
    echo "  notices a missing check.  This is a precondition, not a default." >&2
    echo "  Invoke as: FORMAL_MODELS_RUN_LOG=<path> $0 2>&1 | tee <path>" >&2
    exit 1
fi

# ---- private snapshot, and the evidence record that names it -------------
#
# Everything above this point ran against the live working tree.  Everything
# below runs against a copy of exactly the manifest's paths.
#
# Supervisor ruling, 2026-08-20, contract rows G1 and G9 judged as one:
# detecting mid-run edits was the right answer only while a gate read the
# live tree, and it charged a real price -- any edit anywhere under the
# domain root killed a run in flight, including edits to prose no check ever
# reads.  CONTRACT 7d had refused snapshotting because a WHOLE-REPOSITORY
# snapshot breaks gates that write results back.  The manifest changes what
# is being proposed: the snapshot is exactly the enumerated paths, bounded
# and decidable, and its digest is a number this run had to compute anyway.
# The run becomes immune instead of merely alert.
#
# The OUTPUT surface stays in the real tree and is declared in the record:
# the run log, the evidence directory, and scratch under TMPDIR.  None of
# them lives under the domain root, so none of them is an input -- a gate
# that counted its own products among its inputs would void itself
# (CONTRACT 7b in its self-referential form).
GATE_DOMAIN_NAME="$(basename "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}")"
if [[ -z "${ASHDB_GATE_SNAPSHOT_ROOT:-}" ]]; then
    # shellcheck source=./gate-evidence-record.sh
    if ! . "${SCRIPT_DIRECTORY}/gate-evidence-record.sh"; then
        exit 1
    fi
    gate_snapshot_base="$(mktemp -d "${TMPDIR:-/tmp}/formal-models-snapshot-XXXXXX")" || exit 1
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
    GATE_KEY="$(basename "$0")"
    gate_evidence_directory="$(gate_evidence_record_directory "${GATE_DOMAIN_NAME}" "${GATE_KEY}")" || exit 1
    gate_output_surface="run-log:${FORMAL_MODELS_RUN_LOG};evidence:${gate_evidence_directory};scratch:${TMPDIR:-/tmp}"
    gate_run_id="$(gate_evidence_record_begin \
        "${GATE_DOMAIN_NAME}" \
        "${GATE_DOMAIN_NAME}/scripts/$(basename "$0")" \
        "${GATE_INPUT_MANIFEST_ROOT}" \
        "${GATE_INPUT_MANIFEST_DOMAIN_ROOT}" \
        "${gate_manifest_digest}" \
        "${gate_manifest_count}" \
        "${gate_snapshot_base}/tree" \
        "${gate_output_surface}" \
        "${SCRIPT_DIRECTORY}/declared-tools.txt" \
        "${TOOLS_ROOT}" \
        "${GATE_KEY}")"
    if [[ -z "${gate_run_id}" ]]; then
        echo "EVIDENCE VOID: could not publish the started record; refusing to run" >&2
        echo "  a gate whose outcome nothing would be able to report." >&2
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
    exec bash "${ASHDB_GATE_SNAPSHOT_ROOT}/${GATE_DOMAIN_NAME}/scripts/$(basename "$0")" "$@"
fi

# ---- inside the snapshot ------------------------------------------------
# shellcheck source=./gate-evidence-record.sh
if ! . "${SCRIPT_DIRECTORY}/gate-evidence-record.sh"; then
    exit 1
fi
# The copy must hold the bytes that were measured.  Checked here before any
# work and again before the summary: cheap both times, and without it the
# snapshot would be an assumption rather than a fact.
if ! gate_input_manifest_verify_bytes; then
    exit 1
fi

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/formal-models-run-XXXXXX")"
# The snapshot outlives nothing: it is removed with the scratch directory.
# An inline handler rather than a function because a function referenced
# only from `trap` reads as dead code to the linter, and reaching for a
# suppression to say "it is not dead" is how suppression lists start.
trap 'rm -rf "${WORK_DIRECTORY}" "${ASHDB_GATE_SNAPSHOT_BASE:-}"' EXIT

# Parallelism and heap come from the quota, never from literals here
# (the session contract section 5): four verification sessions share
# this machine, and a run that quietly takes every core makes every
# duration in this suite a measurement of the wrong machine.
# shellcheck source=./tlc-resource-quota.sh
. "${SCRIPT_DIRECTORY}/tlc-resource-quota.sh"

# The quota's red observation, run as a HARD PRECONDITION rather than as a
# reported check.  Two reasons it is not a reported check: the reported
# inventory is pinned against the ledger's generated registry, so a new
# PASS line here would show up as drift; and an environment precondition is
# not evidence about a model.  Its output is captured rather than printed
# for the same registry reason.  Weakening tlc-resource-quota.sh fails the
# gate here.
if ! "${SCRIPT_DIRECTORY}/selftest-tlc-resource-quota.sh" \
    >"${WORK_DIRECTORY}/tlc-resource-quota-selftest.out" 2>&1; then
    echo "RESOURCE-QUOTA  self-test failed; the quota assertion is not trustworthy:" >&2
    cat "${WORK_DIRECTORY}/tlc-resource-quota-selftest.out" >&2
    exit 1
fi
echo "NOTE  TLC resource quota: ${TLC_WORKER_COUNT} worker(s), ${TLC_MAX_HEAP} heap; $(tail -1 "${WORK_DIRECTORY}/tlc-resource-quota-selftest.out" || true)"

TLC_EXIT_CODE_CLEAN=0
TLC_EXIT_CODE_SAFETY_VIOLATION=12

failure_count=0
check_count=0
mutant_check_count=0
probe_check_count=0
base_check_count=0

# [23] Category counters (review r4[23] critical): the run's verdict must
# not rest on failure_count alone.  Deleting a probe or a mutation fixture
# would otherwise shrink the denominator and still print an all-green
# summary -- the shrinking-denominator disease that already cost this
# campaign a whole model (the swallowed M7 section).  Counting happens
# here, at the single place every check reports through, so a new check
# cannot forget to register.
# Category comes from the CALLER (which kind of assertion ran), never from
# the label text: label-prefix classification miscounted a GREEN assertion
# whose label happened to start with "mutant " and a diagnostic line, so the
# declared inventory was not decomposable per model (review r5[23]/r5[11]).
current_check_category="other"
with_category() { current_check_category="$1"; }

count_check_category() {
    case "${current_check_category}" in
        mutant) mutant_check_count=$((mutant_check_count + 1)) ;;
        probe) probe_check_count=$((probe_check_count + 1)) ;;
        base) base_check_count=$((base_check_count + 1)) ;;
        # "other" is a real category, not an oversight: checks that belong to
        # no model (the structural gate, the inventory pins) report through
        # here and are deliberately counted only in the grand total.
        *) ;;
    esac
    current_check_category="other"
}

report_pass() {
    check_count=$((check_count + 1))
    count_check_category
    echo "PASS  $1"
}
report_fail() {
    check_count=$((check_count + 1))
    count_check_category
    failure_count=$((failure_count + 1))
    echo "FAIL  $1" >&2
}

# [8] Pinned invariant inventories: a cfg that silently loses an INVARIANT
# line must FAIL here, not stay green with fewer checks.
assert_cfg_lists_invariants() {
    # assert_cfg_lists_invariants <label> <cfg-path> <inv1> [inv2 ...]
    local label="$1" cfg_path="$2"
    shift 2
    local missing=""
    for invariant_name in "$@"; do
        grep -q "^INVARIANT ${invariant_name}$" "${cfg_path}" || missing="${missing} ${invariant_name}"
    done
    if [[ -z "${missing}" ]]; then
        report_pass "${label} (invariant inventory pinned: $# invariants)"
    else
        report_fail "${label} missing INVARIANT lines:${missing}"
    fi
}

models_reported=""
mark_model_reported() { models_reported="${models_reported} $1"; }

# [21] Base state-space sizes, recorded by each base run and compared by
# every subsequent mutant run of the same module: an injection that leaves
# the state count byte-identical to the base is almost certainly inert
# (observed 2026-08-17: a contradictory UNCHANGED silently disabled an
# action and every mutant matched the base count exactly).
declare -A base_state_count=()

record_base_state_count() {
    # record_base_state_count <module> <output-file>
    local module="$1" output_file="$2" count
    count="$(grep -m1 -Eo '[0-9]+ distinct states found, 0 states left' "${output_file}" |
        grep -Eo '^[0-9]+' || echo '')"
    [[ -n "${count}" ]] && base_state_count["${module}"]="${count}"
}

assert_state_count_differs_from_base() {
    # assert_state_count_differs_from_base <label> <module> <output-file>
    local label="$1" module="$2" output_file="$3" count
    count="$(grep -m1 -Eo '[0-9]+ distinct states found, 0 states left' "${output_file}" |
        grep -Eo '^[0-9]+' || echo '')"
    # Only meaningful when the mutant ran to completion AND a base count exists.
    if [[ -n "${count}" ]] && [[ -n "${base_state_count[${module}]:-}" ]] &&
        [[ "${count}" = "${base_state_count[${module}]}" ]]; then
        # Label deliberately does NOT start with "mutant ": this is a
        # diagnostic about a fixture, not a fixture, and must not inflate
        # the mutation-fixture inventory count.
        report_fail "diagnostic for ${label}: state count equals the base (${count}) -- injection likely inert"
    fi
}

run_number=0
run_tlc() {
    # run_tlc <spec-directory> <module> <cfg-path> <output-file>
    # TLC resolves -config relative to the spec's own directory, so every
    # run gets a private scratch directory holding both the module and the
    # configuration (observed 2026-08-16: an absolute -config path fails
    # with "File not found" whenever the spec lives elsewhere).
    local spec_directory="$1" module="$2" cfg_path="$3" output_file="$4"
    local tlc_status
    run_number=$((run_number + 1))
    local run_directory="${WORK_DIRECTORY}/tlc-run-${run_number}"
    mkdir -p "${run_directory}"
    cp "${spec_directory}/${module}.tla" "${run_directory}/"
    cp "${cfg_path}" "${run_directory}/run-configuration.cfg"
    java -XX:+UseParallelGC "-Xmx${TLC_MAX_HEAP}" \
        -cp "${TOOLS_ROOT}/tla2tools.jar" \
        tlc2.TLC -workers "${TLC_WORKER_COUNT}" -deadlock \
        -metadir "${run_directory}/metadata" -cleanup \
        -config run-configuration.cfg \
        "${run_directory}/${module}" >"${output_file}" 2>&1
    tlc_status=$?
    # EVERY invocation is verified, and a breach ABORTS the run.  A breach
    # means TLC is not inside the granted slot, which makes every duration
    # recorded below a measurement of a different machine -- and this
    # campaign's standing habit is to blame the model for that.  Aborting
    # also tells the operator at run 1 instead of twenty-five minutes in.
    if ! assert_tlc_honored_resource_quota "${output_file}" "run ${run_number} (${module})"; then
        exit 1
    fi
    return "${tlc_status}"
}

assert_tlc_green() {
    # assert_tlc_green <label> <spec-directory> <module> <cfg-path>
    with_category base
    local label="$1" spec_directory="$2" module="$3" cfg_path="$4"
    local output_file="${WORK_DIRECTORY}/${label}.out"
    run_tlc "${spec_directory}" "${module}" "${cfg_path}" "${output_file}"
    local tlc_exit=$?
    if [[ "${tlc_exit}" -eq "${TLC_EXIT_CODE_CLEAN}" ]] &&
        grep -q 'Model checking completed. No error has been found' "${output_file}"; then
        local states
        # Anchor on the FINAL statistics line only: progress lines carry
        # comma-grouped digits whose tail a bare [0-9]+ match will bite
        # (the ledger's comma lesson recurred right here on 2026-08-17,
        # displaying 84,947,129 as "129").  The verdict never depended on
        # this number; the display now cannot lie either.
        states="$(grep -m1 -Eo '[0-9]+ distinct states found, 0 states left' "${output_file}" |
            grep -Eo '^[0-9]+' || echo 'n/a')"
        record_base_state_count "${module}" "${output_file}"
        report_pass "${label} (GREEN, ${states} distinct states)"
    else
        report_fail "${label} expected GREEN, got exit ${tlc_exit}; tail:"
        tail -5 "${output_file}" >&2
    fi
}

assert_tlc_red() {
    # assert_tlc_red <label> <spec-directory> <module> <cfg-path>
    #                <invariant-regex> [min-trace-states]
    # min-trace-states (default 1): probes pass 2 so that a probe violated by
    # the INITIAL state -- witnessing zero reachability, the degeneration this
    # campaign hit twice by hand -- fails instead of counting as evidence
    # (review r5[17]).
    local label="$1" spec_directory="$2" module="$3" cfg_path="$4" invariant_regex="$5"
    local min_trace_states="${6:-1}"
    local output_file="${WORK_DIRECTORY}/${label}.out"
    run_tlc "${spec_directory}" "${module}" "${cfg_path}" "${output_file}"
    local tlc_exit=$?
    local trace_states
    trace_states="$(grep -cE '^State [0-9]+: ' "${output_file}")"
    if [[ "${tlc_exit}" -eq "${TLC_EXIT_CODE_SAFETY_VIOLATION}" ]] &&
        grep -Eq "Invariant (${invariant_regex}) is violated" "${output_file}" &&
        [[ "${trace_states}" -ge "${min_trace_states}" ]]; then
        report_pass "${label} (RED as expected: $(grep -m1 -Eo "Invariant [A-Za-z]+ is violated" "${output_file}" || true))"
    else
        report_fail "${label} expected RED on (${invariant_regex}) with >= ${min_trace_states} trace state(s), got exit ${tlc_exit} and ${trace_states} state(s); tail:"
        tail -5 "${output_file}" >&2
    fi
}

make_probe_cfg() {
    # make_probe_cfg <base-cfg> <probe-invariant-name> -> path of generated cfg
    local base_cfg="$1" probe_name="$2"
    local probe_cfg="${WORK_DIRECTORY}/probe-${probe_name}.cfg"
    # Replace ALL INVARIANT lines with the single probe invariant.
    {
        grep -v '^INVARIANT' "${base_cfg}"
        echo "INVARIANT ${probe_name}"
    } >"${probe_cfg}"
    echo "${probe_cfg}"
}

prepare_mutant() {
    # prepare_mutant <spec-dir> <filename> <mutation-id> <perl-substitution> <must-appear-regex>
    # Copies the spec file into a scratch dir, applies the substitution
    # keyed on the MUTATION marker, and verifies the edit actually landed.
    # Prints the scratch dir on success; returns 1 on a missed injection.
    local spec_directory="$1" file_name="$2" mutation_id="$3"
    local perl_substitution="$4" must_appear_regex="$5"
    local mutant_directory="${WORK_DIRECTORY}/mutant-${mutation_id}"
    mkdir -p "${mutant_directory}"
    cp "${spec_directory}/${file_name}" "${mutant_directory}/"
    # [22] the marker must occur EXACTLY once: a second occurrence (e.g. the
    # same token quoted in a comment) makes perl rewrite both sites and can
    # produce a duplicate definition instead of a mutation (observed
    # 2026-08-17 on M2-E).
    local marker_hits
    marker_hits="$(grep -c "MUTATION:${mutation_id}" "${mutant_directory}/${file_name}")"
    if [[ "${marker_hits}" -ne 1 ]]; then
        echo "mutation ${mutation_id}: marker occurs ${marker_hits} times (must be exactly 1)" >&2
        return 1
    fi
    # [round-6 debt] The must-appear regex has to WITNESS the injection, so
    # it must not already match before the edit.  Measured 2026-08-20: 15 of
    # the 29 TLA+ fixtures named an action or definition that the unmutated
    # file already contains, so the "substitution missed" check below could
    # not fire for them -- the marker-residue check was carrying the whole
    # load alone.  That gap matters because the two checks fail differently:
    # marker-residue catches a substitution that did not match; must-appear
    # catches one that matched and produced the WRONG text (the perl
    # delimiter accident recorded in the ledger for M2-M is exactly that
    # shape).  Asserting non-match here turns "this regex is a witness" from
    # a convention into a fact, for every fixture that will ever be added.
    if grep -Eq "${must_appear_regex}" "${mutant_directory}/${file_name}"; then
        echo "mutation ${mutation_id}: must-appear regex matches the UNMUTATED file -- it cannot witness the injection" >&2
        return 1
    fi
    perl -i -pe "${perl_substitution}" "${mutant_directory}/${file_name}"
    if grep -q "MUTATION:${mutation_id}" "${mutant_directory}/${file_name}"; then
        echo "mutation ${mutation_id}: marker still present -- substitution missed" >&2
        return 1
    fi
    if ! grep -Eq "${must_appear_regex}" "${mutant_directory}/${file_name}"; then
        echo "mutation ${mutation_id}: mutated text not found -- substitution missed" >&2
        return 1
    fi
    echo "${mutant_directory}"
}

assert_mutant_red() {
    # assert_mutant_red <spec-dir> <module> <cfg> <mutation-id> <perl-substitution>
    #                   <must-appear-regex> <invariant-regex>
    local spec_directory="$1" module="$2" cfg_path="$3" mutation_id="$4"
    local perl_substitution="$5" must_appear_regex="$6" invariant_regex="$7"
    local mutant_directory
    if ! mutant_directory="$(prepare_mutant "${spec_directory}" "${module}.tla" \
        "${mutation_id}" "${perl_substitution}" "${must_appear_regex}")"; then
        report_fail "mutant ${mutation_id} injection"
        return
    fi
    with_category mutant
    assert_tlc_red "mutant ${mutation_id}" "${mutant_directory}" "${module}" "${cfg_path}" \
        "${invariant_regex}"
    assert_state_count_differs_from_base "mutant ${mutation_id}" "${module}" \
        "${WORK_DIRECTORY}/mutant ${mutation_id}.out"
}

# ---- Spin (Promela) helpers -------------------------------------------
# Spin's pan verifier exits 0 whether or not it found a violation; the
# checker's own verdict is the "errors: N" line it prints (observed
# 2026-08-16).  Green asserts "errors: 0"; red asserts a nonzero count --
# still the checker's own banner, never a downstream reinterpretation.

run_spin() {
    # run_spin <spec-directory> <pml-file> <ltl-property> <output-file>
    # Discriminating WHICH property reddened (review r5[3] critical): pan
    # prints "assertion violated  !( <negated formula> )" for a never-claim
    # violation and "assertion violated (<expression>)" for an in-model
    # assert.  assert_spin_red therefore takes the expected kind and checks
    # the printed expression's shape.  (-A, tried first, was wrong: in this
    # Spin it suppresses claim violations too -- verified 2026-08-17.)
    # -a completes the verification for claims carrying accept labels.
    local spec_directory="$1" pml_file="$2" ltl_property="$3" output_file="$4"
    run_number=$((run_number + 1))
    local run_directory="${WORK_DIRECTORY}/spin-run-${run_number}"
    mkdir -p "${run_directory}"
    cp "${spec_directory}/${pml_file}" "${run_directory}/"
    (cd "${run_directory}" &&
        spin -search -a -ltl "${ltl_property}" "${pml_file}") >"${output_file}" 2>&1
}

assert_spin_green() {
    # assert_spin_green <label> <spec-directory> <pml-file> <ltl-property>
    with_category base
    local label="$1" spec_directory="$2" pml_file="$3" ltl_property="$4"
    local output_file="${WORK_DIRECTORY}/${label}.out"
    run_spin "${spec_directory}" "${pml_file}" "${ltl_property}" "${output_file}"
    # Completeness matters: a truncated search also prints errors: 0
    # (review finding [24]) -- require the full-statistics banner and the
    # absence of every truncation marker pan can emit.
    if grep -q 'errors: 0' "${output_file}" &&
        grep -q 'State-vector' "${output_file}" &&
        ! grep -Eq 'Search not completed|max search depth too small|error,' "${output_file}"; then
        report_pass "${label} (GREEN, $(grep -m1 -Eo '[0-9]+ states, stored' "${output_file}" || true))"
    else
        report_fail "${label} expected GREEN (errors: 0, complete search); tail:"
        tail -5 "${output_file}" >&2
    fi
}

assert_spin_red() {
    # assert_spin_red <label> <spec-directory> <pml-file> <ltl-property>
    # The red must come from the CLAIM under test, not from an unrelated
    # in-model assert that Spin happened to hit first (review r5[3]).
    # <expected-kind> is "claim" (the never-claim under test) or "assert"
    # (an in-model assert()).  Spin prints the NEGATED FORMULA "!(...)" for
    # the former and the model's own expression for the latter, and halts at
    # the FIRST error -- so every fixture must declare which red it earns or
    # it can be credited to a property it never exercised (review r5[3]).
    local label="$1" spec_directory="$2" pml_file="$3" ltl_property="$4"
    local expected_kind="${5:-claim}"
    local output_file="${WORK_DIRECTORY}/${label}.out"
    run_spin "${spec_directory}" "${pml_file}" "${ltl_property}" "${output_file}"
    local violated_expression observed_kind
    violated_expression="$(grep -m1 -Eo 'assertion violated[[:space:]]+.*' "${output_file}" |
        sed -E 's/assertion violated[[:space:]]+//')"
    if [[ "${violated_expression:0:2}" = "!(" ]]; then
        observed_kind="claim"
    elif [[ -n "${violated_expression}" ]]; then
        observed_kind="assert"
    else
        observed_kind="none"
    fi
    if grep -Eq 'errors: [1-9]' "${output_file}" &&
        [[ "${observed_kind}" = "${expected_kind}" ]]; then
        report_pass "${label} (RED as expected: ${observed_kind} violated)"
    else
        report_fail "${label} expected a ${expected_kind} red; observed ${observed_kind} (${violated_expression:-no violation})"
        tail -5 "${output_file}" >&2
    fi
}

assert_spin_mutant_red() {
    with_category mutant
    # assert_spin_mutant_red <spec-dir> <pml-file> <mutation-id>
    #                        <perl-substitution> <must-appear-regex> <ltl-property>
    local spec_directory="$1" pml_file="$2" mutation_id="$3"
    local perl_substitution="$4" must_appear_regex="$5" ltl_property="$6"
    local expected_kind="${7:-claim}"
    local mutant_directory
    if ! mutant_directory="$(prepare_mutant "${spec_directory}" "${pml_file}" \
        "${mutation_id}" "${perl_substitution}" "${must_appear_regex}")"; then
        report_fail "mutant ${mutation_id} injection"
        return
    fi
    assert_spin_red "mutant ${mutation_id}" "${mutant_directory}" "${pml_file}" \
        "${ltl_property}" "${expected_kind}"
}

# Paired self-test FIRST (R3): prove the structural gate still catches
# tuple-form and bare-form contradictions and reports spellings it cannot
# parse, before trusting its verdict on the real modules.
if "${SCRIPT_DIRECTORY}/selftest-contradictory-assignment-gate.sh" \
    >"${WORK_DIRECTORY}/gate-selftest.out" 2>&1; then
    report_pass "structural gate self-test (4 synthetic cases)"
else
    report_fail "structural gate self-test failed:"
    cat "${WORK_DIRECTORY}/gate-selftest.out" >&2
fi

# Closed-table gate (review r5[0]): the map-entry schema and the rules that
# read/write it must name the same fields.  Three rounds running, a field
# rename or split landed in one section and not the schema or the steps.
if python3 "${SCRIPT_DIRECTORY}/assert-map-entry-field-closure.py" \
    "${SCRIPT_DIRECTORY}/../ARCHITECTURE.md"; then
    report_pass "field-closure gate: schema fields == fields the rules use"
else
    report_fail "field-closure gate: schema/rule field drift (see above)"
fi

# Structural gate over every TLA+ module before any model runs: an action
# that both assigns a variable and freezes it silently loses behavior while
# staying "green" (bit the campaign twice on 2026-08-17).
if python3 "${SCRIPT_DIRECTORY}/assert-no-contradictory-assignments.py" \
    "${MODELS_DIRECTORY}"/tla-plus/*.tla; then
    report_pass "structural gate: no action assigns and freezes the same variable"
else
    report_fail "structural gate: contradictory assign+freeze found (see above)"
fi

echo "== model M2: EpochFencedOwnership =="
mark_model_reported M2
M2_DIRECTORY="${MODELS_DIRECTORY}/tla-plus"
M2_MODULE="EpochFencedOwnership"
M2_CFG="${M2_DIRECTORY}/${M2_MODULE}.cfg"

assert_cfg_lists_invariants "M2 invariant inventory" "${M2_CFG}" \
    TypeInvariant ServingNeverExceedsWatermark \
    WitnessCompletenessForServingMembers \
    WitnessTruthfulnessForConfirmations \
    AckedWritesFullyPresentInServingConfiguration AckedWritesRecoverable \
    UniformityAtEveryFinalize

assert_tlc_green "M2 base" "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}"

for probe in SanityProbeFullLifecycleUnreached \
    SanityProbeCrossEpochSurvivalUnreached \
    SanityProbeReplanUnreached \
    SanityProbeHealthyConfigurationAfterFormerMemberLostDiskUnreached \
    SanityProbeZombieStruckMemberUnreached \
    SanityProbeFinalizeWithUnreadyMemberUnreached; do
    probe_cfg="$(make_probe_cfg "${M2_CFG}" "${probe}")"
    with_category probe
    assert_tlc_red "M2 probe ${probe}" "${M2_DIRECTORY}" "${M2_MODULE}" "${probe_cfg}" "${probe}" 2
done

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-A" \
    's{.*MUTATION:M2-A.*}{    /\\ TRUE \\* mutated-M2-A}' \
    'mutated-M2-A' \
    'AckedWritesRecoverable'

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-B" \
    's{.*MUTATION:M2-B.*}{    /\\ nodeFenceWatermark\[node\] >= epoch}' \
    'nodeFenceWatermark\[node\] >= epoch' \
    'AckedWritesRecoverable'

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-C" \
    's{.*MUTATION:M2-C.*}{                ![node] = @ \\union planRecord.manifest ]}' \
    '= @ .union planRecord.manifest' \
    'UniformityAtEveryFinalize'

# M2-D (finalize-early) was RETIRED 2026-08-17: under the v1.3 token loop
# the finalize inventory check is liveness-tier -- the mutant explored to
# completion (116,549,587 distinct states, depth 29, v1.3-era model) with every safety
# invariant green, because un-installed members can never enable.  A
# mutation that cannot red is a dead check (R3); the finalize-early damage
# class is covered by M2-H (enable without the token witness).
# M2-E targets the WHOLE named durability guard: the fresh-token pair
# requirement subsumes the ~wiped conjunct (an observed inert conjunct-level
# mutation, 2026-08-17; ledger "defanged mutations" lesson), so the fixture
# rewrites the whole named guard's definition head to TRUE.
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-E" \
    's{.*MUTATION:M2-E.*}{WipeGuardHolds(node) ==\n    TRUE \\/}' \
    'TRUE ..$' \
    'AckedWritesRecoverable'

# M2-F..I: the v1.3 token-loop obligations, each proven load-bearing.
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-F" \
    's{.*MUTATION:M2-F.*}{    /\\ writeAttemptAcceptedBy[attempt] /= {}}' \
    'writeAttemptAcceptedBy\[attempt\] /= \{\}' \
    'AckedWritesFullyPresentInServingConfiguration'

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-G" \
    's{.*MUTATION:M2-G.*}{    /\\ TRUE \\* mutated-M2-G}' \
    'mutated-M2-G' \
    'AckedWritesFullyPresentInServingConfiguration'

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-H" \
    's{.*MUTATION:M2-H.*}{           \\in [ node : StorageNodes, token : 0..MaxInstallTokens ]}' \
    'node : StorageNodes, token : 0..MaxInstallTokens' \
    'AckedWritesFullyPresentInServingConfiguration'

assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-I" \
    's{.*MUTATION:M2-I.*}{           \\in [ node : StorageNodes, token : 0..MaxInstallTokens ]}' \
    'node : StorageNodes, token : 0..MaxInstallTokens' \
    'AckedWritesRecoverable'

# M2-M: the replan fold restricted to nodes outside the NEW plan as well --
# the pre-v1.6b rule.  A later replan then drops such a member that was never
# folded, so the sole copy holder falls out of members ∪ retired ∪ plan.
# FOUND BY A LARGER CONFIGURATION (the base 3-epoch space cannot reach it:
# it needs three successive plans), so this fixture runs against the
# 4-epoch sweep cfg -- a bug that only a bigger parameter reaches gets a
# fixture at that parameter, or the regression is not covered.
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" \
    "${M2_DIRECTORY}/${M2_MODULE}_large.cfg" "M2-M" \
    's#.*MUTATION:M2-M.*#                                    /\\ pair.node \\notin newMembers /\\ pair.node \\notin shardMapEntry.members },#' \
    'notin newMembers' \
    'AckedWritesRecoverable'

# M2-K: reverting the v1.4 witness ordering (enable without a recorded
# witness) breaks witness completeness -- the premise the generational gate
# of 7.1 rule 2 rests on (review r3[6]).
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-K" \
    's{.*MUTATION:M2-K.*}{    /\\ TRUE \\* mutated-M2-K}' \
    'mutated-M2-K' \
    'WitnessCompletenessForServingMembers'

# M2-L: v1.4's single-field witness (confirmations recorded before the RPC,
# i.e. equal to intents) breaks truthfulness and thus the cleanup gate --
# the regression review r4[0] found in my own round-3 fix.
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-L" \
    's{.*MUTATION:M2-L.*}{    /\\ TRUE \\* mutated-M2-L}' \
    'mutated-M2-L' \
    'WitnessTruthfulnessForConfirmations'

# M2-J: a replayed enable RPC must die on the token match (review r2[25]).
assert_mutant_red "${M2_DIRECTORY}" "${M2_MODULE}" "${M2_CFG}" "M2-J" \
    's{.*MUTATION:M2-J.*}{    /\\ TRUE \\* mutated-M2-J}' \
    'mutated-M2-J' \
    'AckedWritesFullyPresentInServingConfiguration'

echo
echo "== model M1a: RootDocumentConsensusSingleSlotSynod =="
mark_model_reported M1a
M1A_DIRECTORY="${MODELS_DIRECTORY}/tla-plus"
M1A_MODULE="RootDocumentConsensusSingleSlotSynod"
M1A_CFG="${M1A_DIRECTORY}/${M1A_MODULE}.cfg"

assert_cfg_lists_invariants "M1a invariant inventory" "${M1A_CFG}" \
    TypeInvariant AtMostOneDecidedValue

assert_tlc_green "M1a base" "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}"

for probe in SanityProbeDecisionUnreached \
    SanityProbeContendedDecisionUnreached \
    SanityProbeValueAdoptionUnreached; do
    probe_cfg="$(make_probe_cfg "${M1A_CFG}" "${probe}")"
    with_category probe
    assert_tlc_red "M1a probe ${probe}" "${M1A_DIRECTORY}" "${M1A_MODULE}" "${probe_cfg}" "${probe}" 2
done

# M1-A / M1-D: acceptor durability is load-bearing in BOTH halves --
# losing either the promised ballot or the accepted value across a restart
# breaks decision uniqueness (this is why the daemon fsyncs before reply).
assert_mutant_red "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}" "M1-A" \
    's{.*MUTATION:M1-A.*}{    /\\ TRUE \\* mutated-M1-A}' \
    'mutated-M1-A' \
    'AtMostOneDecidedValue'

assert_mutant_red "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}" "M1-B" \
    's{.*MUTATION:M1-B.*}{           /\\ IF TRUE}' \
    'IF TRUE' \
    'AtMostOneDecidedValue'

assert_mutant_red "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}" "M1-C" \
    's{.*MUTATION:M1-C.*}{    /\\ TRUE \\* mutated-M1-C}' \
    'mutated-M1-C' \
    'AtMostOneDecidedValue'

# M1-E: ballot reuse with a different value -- exactly what an un-fsynced
# proposer counter (section 8.2) admits.  Round-2 triage claimed this had
# landed; it never did (review r3[0]), and the ledger counted it anyway.
assert_mutant_red "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}" "M1-E" \
    's{.*MUTATION:M1-E.*}{    /\\ TRUE \\* mutated-M1-E}' \
    'mutated-M1-E' \
    'AtMostOneDecidedValue'

assert_mutant_red "${M1A_DIRECTORY}" "${M1A_MODULE}" "${M1A_CFG}" "M1-D" \
    's{.*MUTATION:M1-D.*}{    /\\ TRUE \\* mutated-M1-D}' \
    'mutated-M1-D' \
    'AtMostOneDecidedValue'

echo
echo "== model M1b: RootDocumentCompareAndSwapChain =="
mark_model_reported M1b
M1B_DIRECTORY="${MODELS_DIRECTORY}/tla-plus"
M1B_MODULE="RootDocumentCompareAndSwapChain"
M1B_CFG="${M1B_DIRECTORY}/${M1B_MODULE}.cfg"

assert_cfg_lists_invariants "M1b invariant inventory" "${M1B_CFG}" \
    TypeInvariant NoSlotHoles ChainLinearity DecisionPermanence

assert_tlc_green "M1b base" "${M1B_DIRECTORY}" "${M1B_MODULE}" "${M1B_CFG}"

for probe in SanityProbeContendedChainUnreached \
    SanityProbeStaleProposerUnreached; do
    probe_cfg="$(make_probe_cfg "${M1B_CFG}" "${probe}")"
    with_category probe
    assert_tlc_red "M1b probe ${probe}" "${M1B_DIRECTORY}" "${M1B_MODULE}" "${probe_cfg}" "${probe}" 2
done

assert_mutant_red "${M1B_DIRECTORY}" "${M1B_MODULE}" "${M1B_CFG}" "M1b-A" \
    's{.*MUTATION:M1b-A.*}{    /\\ targetSlot \\in SlotNumbers}' \
    'targetSlot .in SlotNumbers' \
    'NoSlotHoles'

assert_mutant_red "${M1B_DIRECTORY}" "${M1B_MODULE}" "${M1B_CFG}" "M1b-B" \
    's{.*MUTATION:M1b-B.*}{    /\\ TRUE \\* mutated-M1b-B}' \
    'mutated-M1b-B' \
    'DecisionPermanence'

echo
echo "== model M3: ReplicatedPublishDurability =="
mark_model_reported M3
M3_DIRECTORY="${MODELS_DIRECTORY}/tla-plus"
M3_MODULE="ReplicatedPublishDurability"
M3_CFG="${M3_DIRECTORY}/${M3_MODULE}.cfg"

assert_cfg_lists_invariants "M3 invariant inventory" "${M3_CFG}" \
    TypeInvariant AckedPublishesFullyPresent AckedImpliesPrimaryVisible \
    AtMostOneContentPerVersion NoFalseAbsenceAdjudication NoObservableRollback \
    DistinctAttemptsUseDistinctVersionsWithinEpoch PrimaryHoldsEveryLivePending

assert_tlc_green "M3 base" "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}"

for probe in SanityProbeRollingCommitUnreached \
    SanityProbeObservationBeforeAckUnreached \
    SanityProbePromotionSurvivalUnreached \
    SanityProbeAbsentThenProgressUnreached; do
    probe_cfg="$(make_probe_cfg "${M3_CFG}" "${probe}")"
    with_category probe
    assert_tlc_red "M3 probe ${probe}" "${M3_DIRECTORY}" "${M3_MODULE}" "${probe_cfg}" "${probe}" 2
done

# M3-A is the v4 review finding formalized: scanning only above the target
# misses the attempt's own landing.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-A" \
    's{.*MUTATION:M3-A.*}{        /\\ v > publishTargetVersion[attempt]}' \
    'v > publishTargetVersion\[attempt\]' \
    'NoFalseAbsenceAdjudication'

# M3-B union-merge, two-phase form: two-phase visibility DEFANGED the
# classic visible-union bug (visible => prepared everywhere => promoted,
# so a visible extra cannot exist -- the original mutation became inert,
# observed 2026-08-17).  The residue lives in KEPT PENDING slots of a
# reused member; the mutation keeps them instead of clearing.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-B" \
    's{.*MUTATION:M3-B.*}{                      THEN memberPendingVersions[n]}' \
    'THEN memberPendingVersions\[n\]' \
    'PrimaryHoldsEveryLivePending'

# M3-C premature ack: under primary-LAST commit ordering, "primary has
# committed" is equivalent to all-committed (the original mutation was
# inert, observed 2026-08-17); the genuine early-ack disease is acking on
# the FIRST commit, which breaks the ack contract AckedImpliesPrimaryVisible.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-C" \
    's{.*MUTATION:M3-C.*}{    /\\ publishCommittedBy[attempt] /= {}}' \
    'publishCommittedBy\[attempt\] /= \{\}' \
    'AckedImpliesPrimaryVisible'

# M3-D adjudicating in a live epoch (timeout-as-outcome).
# M3-D is the ONE fixture whose target is not a single invariant, and the
# two-element set is measured, not hedged: across three full runs (16
# workers, then 4 workers twice) TLC reported AckedImpliesPrimaryVisible
# once and AckedPublishesFullyPresent twice.  The mutation breaks both, and
# which one TLC reports first depends on the exploration order, which the
# random seed and the worker count both perturb.  Pinning it to whichever
# one a single run happened to show would have made the gate flaky; pinning
# it to the whole safety list -- what it did until 2026-08-20 -- credited it
# with any of seven.  If a future run reds on something outside this set,
# that is not a flake to widen away: it means the fixture breaks a third
# property and the claim needs re-deriving.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-D" \
    's{.*MUTATION:M3-D.*}{    /\\ TRUE \\* mutated-M3-D}' \
    'mutated-M3-D' \
    'AckedImpliesPrimaryVisible|AckedPublishesFullyPresent'

# M3-E dropping authority promotion: an observed version can vanish.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-E" \
    's{.*MUTATION:M3-E.*}{                   ELSE NoAttempt ]}' \
    'ELSE NoAttempt \]' \
    'NoObservableRollback'

# M3-G (promotion overwriting an occupied version slot) was RETIRED on
# 2026-08-17, immediately after the new state-count-equality check flagged
# it: in this model a node never holds a visible AND a pending entry at the
# same version (prepare requires both slots empty; commit renames), so the
# occupancy branch is unreachable and the mutation explored exactly the base
# state space.  The spec rule stays (cheap defense in depth for the
# cross-generation leftover it targets); covering it needs cross-generation
# pending retention in the model -- recorded as a round-4 debt in the
# ledger rather than left as a fixture that cannot red (R3).
# M3-H: deleting the prepare-primary-first ordering (review r4[1]) -- the
# rule the GC reference-set completeness argument rests on.  A reviewer
# demonstrated a mutant of exactly this shape staying green before
# PrimaryHoldsEveryLivePending existed.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-H" \
    's{.*MUTATION:M3-H.*}{    /\\ TRUE \\* mutated-M3-H}' \
    'mutated-M3-H' \
    'PrimaryHoldsEveryLivePending'

# M3-F committing before prepare reached every member.
# M3-I: section 7.2's 4b-before-4c ordering (review r2[7], which changed the
# spec text and had NO model anywhere until 2026-08-20 -- M2 has the frozen
# manifest but no pending versions, M3 had promotion but no frozen manifest,
# and M3's own header deferred the interleavings to M2).  Removing the guard
# lets the manifest be frozen while the authority still holds pending, so the
# members install without those versions while the authority keeps them.  The
# counterexample is that exact shape: freeze at state 7 with no promotion
# before it, install at state 8, and a version a reader had already observed
# is gone.
#
# Deliberately NOT pinned to a "frozen => promoted" state invariant.  That was
# written first, and it made this fixture red on TypeInvariant in three states
# -- the mutated guard caught by its own restatement, before any damage.  A
# fixture that only proves its own injection landed proves nothing about why
# the rule exists.
assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-I" \
    's{.*MUTATION:M3-I.*}{    /\\ TRUE \\* mutated-M3-I}' \
    'mutated-M3-I' \
    'NoObservableRollback'

assert_mutant_red "${M3_DIRECTORY}" "${M3_MODULE}" "${M3_CFG}" "M3-F" \
    's{.*MUTATION:M3-F.*}{    /\\ TRUE \\* mutated-M3-F}' \
    'mutated-M3-F' \
    'NoObservableRollback'

echo "== model M4: MediumSessionPublishRetry (Spin) =="
mark_model_reported M4
M4_DIRECTORY="${MODELS_DIRECTORY}/promela"
M4_FILE="MediumSessionPublishRetry.pml"

assert_spin_green "M4 base NoDanglingReference" "${M4_DIRECTORY}" "${M4_FILE}" \
    "NoDanglingReference"

# The in-model assert()s (conclusion soundness) are checked in their own run
# WITHOUT -A: the claim runs are isolated with -A, so without this the
# asserts would no longer be exercised at all (review r5[3]).
with_category base
run_number=$((run_number + 1))
m4_assert_directory="${WORK_DIRECTORY}/spin-asserts-${run_number}"
mkdir -p "${m4_assert_directory}"
cp "${M4_DIRECTORY}/${M4_FILE}" "${m4_assert_directory}/"
if (cd "${m4_assert_directory}" && spin -search "${M4_FILE}") \
    >"${m4_assert_directory}/out.txt" 2>&1 &&
    grep -q 'errors: 0' "${m4_assert_directory}/out.txt"; then
    report_pass "M4 base in-model asserts (no -A)"
else
    report_fail "M4 base in-model asserts (no -A) expected errors: 0:"
    tail -5 "${m4_assert_directory}/out.txt" >&2
fi

with_category probe
assert_spin_red "M4 probe ProbeRetryAfterAppliedUnreached" "${M4_DIRECTORY}" \
    "${M4_FILE}" "ProbeRetryAfterAppliedUnreached"
with_category probe
assert_spin_red "M4 probe ProbeCompetitorConflictUnreached" "${M4_DIRECTORY}" \
    "${M4_FILE}" "ProbeCompetitorConflictUnreached"

# M4-A: the v1-review critical, formalized -- treating an unknown publish
# outcome as failure (and deleting the referenced segment) destroys a
# commit that actually landed.
assert_spin_mutant_red "${M4_DIRECTORY}" "${M4_FILE}" "M4-A" \
    's{.*MUTATION:M4-A.*}{           concludedConflict = true; segmentPresent = false; goto done}' \
    'segmentPresent = false; goto done' \
    'NoDanglingReference'

# M4-B: a node that answers present-with-same-content with a conflict
# (idempotency removed) pushes the client into a false-failure deletion.
# Its red comes from the CLIENT'S CONCLUSION ASSERT, not from the
# dangling-reference claim -- Spin halts at the first error and the assert
# fires first, so crediting it to the claim (as this fixture did until
# 2026-08-20) claims coverage it never earned (review r5[3] critical).
# Declared as an assert-kind fixture; the claim side of the same disease is
# covered by M4-A.
assert_spin_mutant_red "${M4_DIRECTORY}" "${M4_FILE}" "M4-B" \
    's{.*MUTATION:M4-B.*}{                  :: !sessionBroken -> replyChannel ! ConflictReply /* mutated-M4-B */}' \
    'mutated-M4-B' \
    'NoDanglingReference' 'assert'

# ---- Alloy helpers ----------------------------------------------------
# `alloy exec -o <dir>` writes receipt.json naming the executed command,
# plus one "<Command>-solution-N.md" per found solution.  Verdicts
# (observed 2026-08-16):
#   executed + no counterexample/instance: receipt.json only
#   executed + counterexample/instance:    receipt.json + solution file(s)
#   command name typo:                     NO receipt.json (exit still 0!)
# The receipt check is what keeps a misspelled command from silently
# passing (the round-5 fail-open disease).

run_alloy() {
    # run_alloy <spec-directory> <alloy-model-file> <command-name> -> prints output dir
    # NOTE: this function is called inside $(...) command substitution, i.e.
    # a subshell -- a shared counter would NOT persist across calls and every
    # run would collide in one directory (observed 2026-08-16: alloy refuses
    # a nonempty results dir, leaving a STALE receipt that one assertion
    # accepted as green).  mktemp gives each run a genuinely fresh directory,
    # which is also what makes the receipt trustworthy as evidence.
    local spec_directory="$1" alloy_model_file="$2" command_name="$3"
    local run_directory
    run_directory="$(mktemp -d "${WORK_DIRECTORY}/alloy-run-XXXXXX")"
    cp "${spec_directory}/${alloy_model_file}" "${run_directory}/"
    (cd "${run_directory}" &&
        gtimeout 600 alloy exec -q -f -c "${command_name}" -o results "${alloy_model_file}" \
            >alloy.log 2>&1)
    echo "${run_directory}"
}

alloy_receipt_names_command() {
    # <run-directory> <command-name>
    [[ -f "$1/results/receipt.json" ]] &&
        grep -q "\"name\":\"$2\"" "$1/results/receipt.json"
}

assert_alloy_check_green() {
    # assert_alloy_check_green <label> <spec-directory> <alloy-model-file> <command>
    with_category base
    local label="$1" run_directory
    run_directory="$(run_alloy "$2" "$3" "$4")"
    if alloy_receipt_names_command "${run_directory}" "$4" &&
        ! ls "${run_directory}/results/"*-solution-* >/dev/null 2>&1; then
        report_pass "${label} (GREEN: executed, no counterexample)"
    else
        report_fail "${label} expected GREEN (receipt + no solution); dir listing:"
        ls "${run_directory}/results" >&2 2>/dev/null || echo "no results dir" >&2
    fi
}

assert_alloy_solution_red() {
    # assert_alloy_solution_red <label> <spec-directory> <alloy-model-file> <command>
    # RED = counterexample for a check, or instance for a run/probe.
    local label="$1" run_directory
    run_directory="$(run_alloy "$2" "$3" "$4")"
    if alloy_receipt_names_command "${run_directory}" "$4" &&
        ls "${run_directory}/results/"*-solution-* >/dev/null 2>&1; then
        report_pass "${label} (RED/SAT as expected: solution emitted)"
    else
        report_fail "${label} expected a solution; dir listing:"
        ls "${run_directory}/results" >&2 2>/dev/null || echo "no results dir" >&2
    fi
}

echo
echo "== model M5: ReferenceReachability (Alloy) =="
mark_model_reported M5
M5_DIRECTORY="${MODELS_DIRECTORY}/alloy"
M5_FILE="ReferenceReachability.als"

assert_alloy_check_green "M5 base loss-tier" "${M5_DIRECTORY}" "${M5_FILE}" \
    "ProtectedFilesNeverPurgedIsPreserved"
assert_alloy_check_green "M5 base continuity-tier" "${M5_DIRECTORY}" "${M5_FILE}" \
    "TrashNeverHitsProtected"

for probe in RaceWindowPublishReferencingTrashed \
    RestoreHealsProtectedTrashedFile \
    PurgeCompletesForUnprotectedFile \
    PendingOnlyReferencedSegmentExists; do
    with_category probe
    assert_alloy_solution_red "M5 probe ${probe}" "${M5_DIRECTORY}" "${M5_FILE}" "${probe}"
done

# Two-tier pairing, all four directions asserted (ARCHITECTURE.md 16):
# M5-A (drop the reap-time recheck) reds ONLY the continuity tier;
# M5-B (drop the purge-time recheck) reds ONLY the loss tier.
M5A_DIRECTORY="$(prepare_mutant "${M5_DIRECTORY}" "${M5_FILE}" "M5-A" \
    's{.*MUTATION:M5-A.*}{    // mutated-M5-A: reap-time recheck removed}' \
    'mutated-M5-A')" || report_fail "mutant M5-A injection"
if [[ -n "${M5A_DIRECTORY:-}" ]]; then
    with_category mutant
    assert_alloy_solution_red "mutant M5-A continuity-tier red" \
        "${M5A_DIRECTORY}" "${M5_FILE}" "TrashNeverHitsProtected"
    with_category mutant
    assert_alloy_check_green "M5 paired-evidence M5-A loss-tier stays green" \
        "${M5A_DIRECTORY}" "${M5_FILE}" "ProtectedFilesNeverPurgedIsPreserved"
fi

# M5-C: removing pending manifests from the reference roots (review
# r4[1]/r4[21]) -- the loss-tier evidence for the pending half of I7.
M5C_DIRECTORY="$(prepare_mutant "${M5_DIRECTORY}" "${M5_FILE}" "M5-C" \
    's{.*MUTATION:M5-C.*}{    closureOf[s.validManifests}' \
    'closureOf\[s.validManifests$')" || report_fail "mutant M5-C injection"
if [[ -n "${M5C_DIRECTORY:-}" ]]; then
    with_category mutant
    assert_alloy_solution_red "mutant M5-C loss-tier red" \
        "${M5C_DIRECTORY}" "${M5_FILE}" "ProtectedFilesNeverPurgedIsPreserved"
fi

M5B_DIRECTORY="$(prepare_mutant "${M5_DIRECTORY}" "${M5_FILE}" "M5-B" \
    's{.*MUTATION:M5-B.*}{    // mutated-M5-B: purge-time recheck removed}' \
    'mutated-M5-B')" || report_fail "mutant M5-B injection"
if [[ -n "${M5B_DIRECTORY:-}" ]]; then
    with_category mutant
    assert_alloy_solution_red "mutant M5-B loss-tier red" \
        "${M5B_DIRECTORY}" "${M5_FILE}" "ProtectedFilesNeverPurgedIsPreserved"
    with_category mutant
    assert_alloy_check_green "M5 paired-evidence M5-B continuity-tier stays green" \
        "${M5B_DIRECTORY}" "${M5_FILE}" "TrashNeverHitsProtected"
fi

# ---- Rocq helpers -----------------------------------------------------
# For a prover, GREEN = coqc accepts every proof (exit 0); RED = coqc
# itself rejects a mutated (wrong) claim (nonzero exit + an Error line).
# In-file anti-vacuity lives in the .v file itself: premises_are_
# satisfiable + the *_is_tight witness theorems (see the file header).

assert_rocq_green() {
    # assert_rocq_green <label> <spec-directory> <v-file>
    with_category base
    local label="$1" spec_directory="$2" v_file="$3"
    run_number=$((run_number + 1))
    local run_directory="${WORK_DIRECTORY}/rocq-run-${run_number}"
    mkdir -p "${run_directory}"
    cp "${spec_directory}/${v_file}" "${run_directory}/"
    if (cd "${run_directory}" && coqc "${v_file}") \
        >"${run_directory}/coqc.log" 2>&1; then
        report_pass "${label} (GREEN: all proofs accepted)"
    else
        report_fail "${label} expected GREEN; coqc said:"
        tail -5 "${run_directory}/coqc.log" >&2
    fi
}

assert_rocq_mutant_red() {
    with_category mutant
    # assert_rocq_mutant_red <spec-dir> <v-file> <mutation-id>
    #                        <perl-substitution> <must-appear-regex>
    local spec_directory="$1" v_file="$2" mutation_id="$3"
    local perl_substitution="$4" must_appear_regex="$5"
    local mutant_directory
    if ! mutant_directory="$(prepare_mutant "${spec_directory}" "${v_file}" \
        "${mutation_id}" "${perl_substitution}" "${must_appear_regex}")"; then
        report_fail "mutant ${mutation_id} injection"
        return
    fi
    if (cd "${mutant_directory}" && coqc "${v_file}") \
        >"${mutant_directory}/coqc.log" 2>&1; then
        report_fail "mutant ${mutation_id} expected RED; coqc accepted the mutated claim"
    elif grep -Eq 'Cannot find witness|Tactic failure' "${mutant_directory}/coqc.log"; then
        # [21] any parse error would also exit nonzero; require the PROOF
        # failure signature (lia refusing the widened budget), so a drifted
        # substitution that merely breaks syntax cannot pose as the red.
        report_pass "mutant ${mutation_id} (RED as expected: $(grep -m1 -Eo 'Error.*' "${mutant_directory}/coqc.log" | head -c 60 || true))"
    else
        report_fail "mutant ${mutation_id}: coqc failed without an Error line; tail:"
        tail -5 "${mutant_directory}/coqc.log" >&2
    fi
}

echo
assert_file_contains_properties() {
    # assert_file_contains_properties <label> <file> <name...>
    # [9] Property inventories for checkers that have no .cfg: a probe,
    # theorem, or LTL property deleted from the source must FAIL the run
    # instead of silently shrinking coverage.
    # The pattern must match a DEFINITION, not any mention: a name that
    # survives only inside a comment would otherwise satisfy the pin while
    # the property itself is gone (review r4[2]).  Definition shapes:
    #   Promela/Alloy: `ltl NAME`, `pred NAME`, `assert NAME`, `run NAME`,
    #                  `check NAME`
    #   Rocq:          `Theorem NAME`, `Lemma NAME`, `Corollary NAME`
    local label="$1" file_path="$2"
    shift 2
    local missing=""
    for property_name in "$@"; do
        grep -Eq "^[[:space:]]*(ltl|pred|assert|run|check|Theorem|Lemma|Corollary)[[:space:]]+${property_name}\b" \
            "${file_path}" || missing="${missing} ${property_name}"
    done
    if [[ -z "${missing}" ]]; then
        report_pass "${label} (property inventory pinned: $# properties)"
    else
        report_fail "${label} missing properties:${missing}"
    fi
}

assert_file_contains_properties "M4 property inventory" \
    "${MODELS_DIRECTORY}/promela/MediumSessionPublishRetry.pml" \
    NoDanglingReference ProbeRetryAfterAppliedUnreached \
    ProbeCompetitorConflictUnreached

assert_file_contains_properties "M5 property inventory" \
    "${MODELS_DIRECTORY}/alloy/ReferenceReachability.als" \
    ProtectedFilesNeverPurgedIsPreserved TrashNeverHitsProtected \
    RaceWindowPublishReferencingTrashed RestoreHealsProtectedTrashedFile \
    PurgeCompletesForUnprotectedFile PendingOnlyReferencedSegmentExists

assert_file_contains_properties "M6 property inventory" \
    "${MODELS_DIRECTORY}/rocq/ClockWindowArithmetic.v" \
    garbage_collector_soundness writer_trigger_completeness \
    reaper_window_exhausted_by_wait premises_are_satisfiable \
    forward_jump_budget_is_tight trigger_threshold_is_tight

echo "== model M6: ClockWindowArithmetic (Rocq) =="
mark_model_reported M6
M6_DIRECTORY="${MODELS_DIRECTORY}/rocq"
M6_FILE="ClockWindowArithmetic.v"

assert_rocq_green "M6 base" "${M6_DIRECTORY}" "${M6_FILE}"

# Widening the forward-jump budget to grace/2 must make the soundness
# proof unprovable -- lia itself refuses (the tightness theorem in the
# file exhibits the concrete counterexample this admits).
assert_rocq_mutant_red "${M6_DIRECTORY}" "${M6_FILE}" "M6-A" \
    's{.*MUTATION:M6-A.*}{      0 <= forward_jump_error <= 2 * quarter ->   (* mutated-M6-A *)}' \
    'mutated-M6-A'

echo
echo "== model M7: LeaseContinuityAcrossEpochHandover =="
mark_model_reported M7
# RESTORED 2026-08-17: the d64a6aa harness rewrite replaced the M3 section
# by text range "model M3" .. "model M4" and silently swallowed M7, which
# sat between them -- caught by review round 2 finding [0] (the model
# itself stayed healthy; the gate hole was total).  The model-inventory
# pin below (finding [18]) exists so a section loss of this kind can
# never again leave the summary green.
M7_DIRECTORY="${MODELS_DIRECTORY}/tla-plus"
M7_MODULE="LeaseContinuityAcrossEpochHandover"
M7_CFG="${M7_DIRECTORY}/${M7_MODULE}.cfg"

assert_cfg_lists_invariants "M7 invariant inventory" "${M7_CFG}" \
    TypeInvariant LeaseContinuityForCompliantReader ReferencedFileNeverReaped

assert_tlc_green "M7 base" "${M7_DIRECTORY}" "${M7_MODULE}" "${M7_CFG}"

for probe in SanityProbeAbandonedLeaseFullyCollectedUnreached \
    SanityProbeHandoverContinuationUnreached \
    SanityProbePreHandoverHeartbeatUnreached; do
    probe_cfg="$(make_probe_cfg "${M7_CFG}" "${probe}")"
    with_category probe
    assert_tlc_red "M7 probe ${probe}" "${M7_DIRECTORY}" "${M7_MODULE}" "${probe_cfg}" "${probe}" 2
done

# Two-tier pair: M7-A (drop re-anchoring) reds ONLY the continuity tier
# (regex accepts nothing else); M7-B (ignore the reference set) reds only
# the loss tier.  Honesty note (round-1 [18], round-2 [9]): M7's
# loss-tier BASE green is by-construction; the non-vacuous two-tier
# pairing evidence lives in M5.
# The re-anchor disjunct now sits inside a nested bullet list; the
# replacement must keep the 7-space bullet alignment (TLA is indentation-
# sensitive; a 4-space replacement parse-errored -- exit 150, 2026-08-17).
assert_mutant_red "${M7_DIRECTORY}" "${M7_MODULE}" "${M7_CFG}" "M7-A" \
    's{.*MUTATION:M7-A.*}{       \\/ TRUE \\* mutated-M7-A}' \
    'mutated-M7-A' \
    'LeaseContinuityForCompliantReader'

# M7-C: dropping the process-restart anchor lets kernel-buffered mtime
# loss reap a compliant reader's lease right after a primary restart
# (9.2 restart clause; review r2[16]).
assert_mutant_red "${M7_DIRECTORY}" "${M7_MODULE}" "${M7_CFG}" "M7-C" \
    's{.*MUTATION:M7-C.*}{              >= 0}' \
    '>= 0' \
    'LeaseContinuityForCompliantReader'

assert_mutant_red "${M7_DIRECTORY}" "${M7_MODULE}" "${M7_CFG}" "M7-B" \
    's{.*MUTATION:M7-B.*}{    /\\ TRUE \\* mutated-M7-B}' \
    'mutated-M7-B' \
    'ReferencedFileNeverReaped'

MODEL_INVENTORY_EXPECTED="M2 M1a M1b M3 M4 M5 M6 M7"

# [18] Model-inventory pin: every expected model section must have marked
# itself above; a swallowed section fails the run loudly instead of
# shrinking the denominator (the exact failure mode of the lost M7
# section, review round 2 finding [0]).
for expected_model in ${MODEL_INVENTORY_EXPECTED}; do
    case " ${models_reported} " in
        *" ${expected_model} "*)
            report_pass "model-inventory pin: ${expected_model} section ran"
            ;;
        *)
            report_fail "model-inventory pin: ${expected_model} section MISSING from this run"
            ;;
    esac
done
# [23] Declared coverage.  Changing these constants is a deliberate,
# reviewable act; a check that vanishes fails the run instead of shrinking
# the total silently.
EXPECTED_MUTANT_CHECKS=36
EXPECTED_PROBE_CHECKS=24
EXPECTED_BASE_CHECKS=12

assert_category_count() {
    # assert_category_count <label> <actual> <expected>
    if [[ "$2" -eq "$3" ]]; then
        report_pass "check-inventory: $1 = $3"
    else
        report_fail "check-inventory: $1 = $2, expected $3 (coverage changed: restore the missing check or update the constant deliberately)"
    fi
}

assert_category_count "mutation fixtures" "${mutant_check_count}" "${EXPECTED_MUTANT_CHECKS}"
assert_category_count "anti-vacuity probes" "${probe_check_count}" "${EXPECTED_PROBE_CHECKS}"
assert_category_count "model baselines" "${base_check_count}" "${EXPECTED_BASE_CHECKS}"

# Ledger registry must equal the inventory of checks that actually ran
# (review r5[6]).  Runs LAST, after every other check has printed its line:
# it consumes this run's own output, so anything emitted after it would be
# invisible to it and show up as spurious drift (observed 2026-08-20 when
# the three category assertions still came after it).  The only line it
# cannot see is its own, which inventory_from_log excludes explicitly.
#
# Absence of the log is EVIDENCE VOID, not a skip.  It used to be a skip:
# forget the environment variable and the one check that notices a check
# going missing silently did not run, while the summary still said every
# check passed.  A gate whose coverage depends on the caller remembering an
# environment variable is a gate that reports green when nobody remembered.
# Hard exit rather than a reported failure, because the reported inventory
# is what this very check pins.
if [[ ! -f "${FORMAL_MODELS_RUN_LOG}" ]]; then
    echo "EVIDENCE VOID: FORMAL_MODELS_RUN_LOG=${FORMAL_MODELS_RUN_LOG} is not a" >&2
    echo "  readable file, so the ledger's check registry was never compared" >&2
    echo "  against this run.  It was set at startup, so either the tee that" >&2
    echo "  writes it was never started or the file was removed mid-run." >&2
    exit 1
fi
if "${SCRIPT_DIRECTORY}/assert-ledger-inventory-matches-run.sh" \
    "${FORMAL_MODELS_RUN_LOG}" >"${WORK_DIRECTORY}/ledger-inv.out" 2>&1; then
    report_pass "$(cat "${WORK_DIRECTORY}/ledger-inv.out" || true)"
else
    report_fail "ledger registry vs run inventory:"
    cat "${WORK_DIRECTORY}/ledger-inv.out" >&2
fi

# Evidence is void if the snapshot no longer holds what was measured.
# Deliberately NOT a reported check: the reported inventory is pinned
# against the ledger registry, and this is a statement about the run's
# integrity, not about a model.  A voided run publishes NO finished record,
# so what it leaves behind reads as "started, never decided" -- which is
# exactly what happened.
if ! gate_input_manifest_verify_bytes; then
    exit 1
fi

echo
echo "== summary: $((check_count - failure_count))/${check_count} checks passed =="

# The verdict goes to disk before it goes to the exit code.  An exit code
# belongs to whichever process ran last, and this domain has twice watched a
# real failure arrive as a zero; a reader that wants to know whether this
# domain is green reads the record (assert-gate-evidence-is-current.sh).
if [[ "${failure_count}" -gt 0 ]]; then
    gate_verdict=red
    gate_exit_code=1
else
    gate_verdict=green
    gate_exit_code=0
fi
if ! gate_evidence_record_finish "${ASHDB_GATE_DOMAIN_NAME}" "${ASHDB_GATE_RUN_ID}" \
    "${gate_exit_code}" "${gate_verdict}" "${check_count}" "${failure_count}" \
    "${ASHDB_GATE_KEY}"; then
    echo "EVIDENCE VOID: the run finished but its verdict could not be recorded," >&2
    echo "  so no later reader can be told what it decided." >&2
    exit 1
fi

if [[ "${failure_count}" -gt 0 ]]; then
    echo "RED HARNESS FAILURE: ${failure_count} check(s) failed" >&2
    exit 1
fi
echo "all formal-model evidence checks passed"
