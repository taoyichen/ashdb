#!/usr/bin/env bash
# Red observation for the evidence reader (contract rows G4-G6).
#
# The reader turns what is on disk into one of a closed set of verdicts.
# Every one of those verdicts must be REACHABLE, and each must arrive with
# its own exit code -- otherwise "the domain is not green" degrades into a
# single undifferentiated red that nobody can act on, and, worse, a reader
# that is broken in the green direction looks exactly like a reader that is
# working.
#
# THE POSITIVE CONTROL IS NOT OPTIONAL.  Five reds prove nothing about a
# reader that is simply always red; case 3 exists so that the other five
# mean something.  This repository has shipped that mistake before (a probe
# harness whose criterion was inverted reported four bypasses as green), so
# every verdict below is read from the READER'S OWN exit code -- never from
# a grep over its output.
#
# Records here are published through publish-record.py, the same and only
# writer the gates use.  Building them by hand would test a format nothing
# produces.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN_ROOT="$(cd "${SCRIPT_DIRECTORY}/.." && pwd)"
DOMAIN_NAME="$(basename "${DOMAIN_ROOT}")"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"
GATE_KEY="selftest-fixture"

unset ASHDB_GATE_INPUT_MANIFEST_FILE ASHDB_GATE_SNAPSHOT_ROOT
GATE_INPUT_MANIFEST_DOMAIN_ROOT="${DOMAIN_ROOT}"
# shellcheck source=./gate-input-manifest.sh
if ! . "${SCRIPT_DIRECTORY}/gate-input-manifest.sh"; then
    exit 1
fi
# shellcheck source=./gate-evidence-record.sh
if ! . "${SCRIPT_DIRECTORY}/gate-evidence-record.sh"; then
    exit 1
fi
if ! gate_input_manifest_prepare; then
    exit 1
fi

WORK_DIRECTORY="$(mktemp -d "${TMPDIR:-/tmp}/gate-evidence-selftest-XXXXXX")"
trap 'rm -rf "${WORK_DIRECTORY}"' EXIT
export ASHDB_GATE_EVIDENCE_ROOT="${WORK_DIRECTORY}/evidence"
RECORD_DIRECTORY="${ASHDB_GATE_EVIDENCE_ROOT}/${DOMAIN_NAME}/${GATE_KEY}"

current_digest="$(gate_input_manifest_digest)"
current_count="$(gate_input_manifest_count)"
current_tools="$(gate_evidence_tool_fields "${SCRIPT_DIRECTORY}/declared-tools.txt" "${TOOLS_ROOT}")"

failures=0
checks=0

common_fields() {
    # common_fields <run-id> <digest>
    printf 'schema=1\n'
    printf 'domain=%s\n' "${DOMAIN_NAME}"
    printf 'gate=%s\n' "${DOMAIN_NAME}/scripts/${GATE_KEY}"
    printf 'run_id=%s\n' "$1"
    printf 'started_at=2026-08-20T00:00:00Z\n'
    printf 'host=selftest\n'
    printf 'pid=0\n'
    printf 'repository_root=%s\n' "${GATE_INPUT_MANIFEST_ROOT}"
    printf 'git_head=0000000000000000000000000000000000000000\n'
    printf 'git_domain_tree_state=clean\n'
    printf 'input_manifest_digest=%s\n' "$2"
    printf 'input_count=%s\n' "${current_count}"
    printf 'snapshot_root=%s\n' "${WORK_DIRECTORY}/snapshot"
    printf 'output_surface=evidence:%s\n' "${RECORD_DIRECTORY}"
    printf '%s\n' "${current_tools}"
}

publish() {
    # publish <kind> <run-id> <digest> [extra field]...
    local kind="$1" run_id="$2" digest="$3"
    shift 3
    {
        common_fields "${run_id}" "${digest}"
        printf '%s\n' "$@"
    } | python3 "${SCRIPT_DIRECTORY}/publish-record.py" \
        --kind "${kind}" --target "${RECORD_DIRECTORY}/${run_id}.${kind}" >/dev/null
}

expect_exit() {
    # expect_exit <label> <expected-code> <env-assignment-or-empty>
    #
    # The verdict is the READER'S exit code.  Nothing downstream of it is
    # allowed to decide anything -- a grep in this position is how four
    # bypass probes were once all reported as green.
    local label="$1" expected="$2" tools_root_override="$3" actual
    checks=$((checks + 1))
    if [[ -n "${tools_root_override}" ]]; then
        FORMAL_VERIFICATION_TOOLS_ROOT="${tools_root_override}" \
            "${SCRIPT_DIRECTORY}/assert-gate-evidence-is-current.sh" "${GATE_KEY}" \
            >"${WORK_DIRECTORY}/reader.out" 2>&1
    else
        "${SCRIPT_DIRECTORY}/assert-gate-evidence-is-current.sh" "${GATE_KEY}" \
            >"${WORK_DIRECTORY}/reader.out" 2>&1
    fi
    actual=$?
    if [[ "${actual}" -eq "${expected}" ]]; then
        printf 'PASS  %s -> exit %s\n' "${label}" "${actual}"
    else
        printf 'FAIL  %s -> exit %s, expected %s\n' "${label}" "${actual}" "${expected}" >&2
        sed 's/^/        /' "${WORK_DIRECTORY}/reader.out" >&2
        failures=$((failures + 1))
    fi
}

mkdir -p "${RECORD_DIRECTORY}"

# 1. Nothing on disk.  The most important case: this is what a new machine,
#    a cleared context, or a lost scratch directory looks like, and it must
#    never be mistaken for "nothing to complain about".
expect_exit "no record at all is NEVER-RAN" 2 ""

# 2. Started, never finished: the SIGKILL residue.
publish started 20260820T000001Z-1 "${current_digest}"
expect_exit "started with no finished is INCOMPLETE" 3 ""

# 3. POSITIVE CONTROL.  Without this the five reds are consistent with a
#    reader that cannot say anything else.
publish finished 20260820T000002Z-2 "${current_digest}" \
    'finished_at=2026-08-20T00:10:00Z' 'exit_code=0' 'verdict=green' \
    'checks_total=95' 'checks_failed=0'
publish started 20260820T000002Z-2 "${current_digest}"
expect_exit "finished, green, current inputs is GREEN" 0 ""

# 4. The verdict describes bytes that are no longer here.
publish finished 20260820T000003Z-3 "0000000000000000000000000000000000000000" \
    'finished_at=2026-08-20T00:10:00Z' 'exit_code=0' 'verdict=green' \
    'checks_total=95' 'checks_failed=0'
publish started 20260820T000003Z-3 "0000000000000000000000000000000000000000"
expect_exit "finished, green, foreign input digest is STALE-INPUTS" 4 ""

# 5. Inputs unchanged, toolchain swapped.  Forced by pointing the reader at
#    a different tools root, which is what a reinstall looks like from
#    inside the repository: no file git can see has moved.
publish finished 20260820T000004Z-4 "${current_digest}" \
    'finished_at=2026-08-20T00:10:00Z' 'exit_code=0' 'verdict=green' \
    'checks_total=95' 'checks_failed=0'
publish started 20260820T000004Z-4 "${current_digest}"
expect_exit "green record, different toolchain is STALE-TOOLCHAIN" 5 \
    "${WORK_DIRECTORY}/absent-tools"

# 6. A run that finished and failed.
publish finished 20260820T000005Z-5 "${current_digest}" \
    'finished_at=2026-08-20T00:10:00Z' 'exit_code=1' 'verdict=red' \
    'checks_total=95' 'checks_failed=3'
publish started 20260820T000005Z-5 "${current_digest}"
expect_exit "finished and failed is RECORDED-RED" 6 ""

# 7. The publisher refuses a record a reader could misread.  Without this,
#    "the reader never sees a partial record" is an assumption rather than
#    a property.
checks=$((checks + 1))
if printf 'schema=1\ndomain=%s\n' "${DOMAIN_NAME}" |
    python3 "${SCRIPT_DIRECTORY}/publish-record.py" --kind started \
        --target "${RECORD_DIRECTORY}/rejected.started" >/dev/null 2>&1; then
    printf 'FAIL  publisher accepted a record missing required fields\n' >&2
    failures=$((failures + 1))
else
    printf 'PASS  publisher refuses a record missing required fields\n'
fi

printf '\n== gate-evidence self-test: %s/%s cases behaved as specified ==\n' \
    "$((checks - failures))" "${checks}"
if [[ "${failures}" -gt 0 ]]; then
    printf 'RED: %s case(s) did not\n' "${failures}" >&2
    exit 1
fi
