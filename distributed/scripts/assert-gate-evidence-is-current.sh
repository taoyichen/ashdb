#!/usr/bin/env bash
# Reader for this domain's gate evidence: turns what is on disk into one of
# a CLOSED set of verdicts, and refuses to guess.
#
# WHY IT EXISTS (R7, contract row G5).  A later session -- after a reboot, a
# cleared context, a different person, a different model -- needs to answer
# "is this domain's gate green right now?" without spending forty-eight
# minutes to find out, and without being able to fool itself.  The only
# honest answers are these, and each is reachable:
#
#   exit 0  GREEN            a finished record, verdict green, and the inputs
#                            and toolchain it names are the ones in front of us
#   exit 2  NEVER-RAN        no record of any kind
#   exit 3  INCOMPLETE       a started record with no finished record: the run
#                            was killed, so nobody knows what it would have said
#   exit 4  STALE-INPUTS     a finished record whose input manifest digest is
#                            not the tree's digest now
#   exit 5  STALE-TOOLCHAIN  inputs match but a declared tool changed
#   exit 6  RECORDED-RED     a finished record that says the gate failed
#   exit 1  usage or internal error
#
# EVERY non-zero code is a refusal to call the domain green.  That direction
# is deliberate and is the whole of R7's first corollary: evidence cannot be
# reconstructed from the repository, so losing it must collapse to "unknown",
# and unknown must be red.  Losing records costs a rerun; it must never buy
# a green.
#
# WHAT GOES RED IF THIS IS IDLING: selftest-gate-evidence.sh drives all six
# outcomes and requires each to arrive with its own exit code -- including
# the green one, because five reds prove nothing about a reader that is
# simply always red.
set -uo pipefail

SCRIPT_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOMAIN_ROOT="$(cd "${SCRIPT_DIRECTORY}/.." && pwd)"
DOMAIN_NAME="$(basename "${DOMAIN_ROOT}")"
TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"

# This reader measures the LIVE tree, never a snapshot: it is asking whether
# a past verdict still describes what is here now.  Inheriting a snapshot
# pointer from a caller would make it compare the snapshot to itself.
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

# Which gate's evidence is being read.  Defaults to the domain gate; the
# argument exists because the large-configuration entry point publishes its
# own records and they answer a different question.
GATE_KEY="${1:-run-all-formal-models.sh}"
record_directory="$(gate_evidence_record_directory "${DOMAIN_NAME}" "${GATE_KEY}")"

newest_run_id() {
    # Run ids sort lexicographically because they begin with a UTC timestamp
    # in a fixed-width form.  Both kinds are considered: a started record
    # newer than the newest finished one means a run died after this
    # domain's last complete verdict, and that must win -- fail-closed.
    find "${record_directory}" -maxdepth 1 -type f \
        \( -name '*.started' -o -name '*.finished' \) -print 2>/dev/null |
        sed -E 's|.*/||' |
        sed -nE 's/\.(started|finished)$//p' |
        sort -u |
        tail -1
}

field_of() {
    # field_of <file> <key>
    sed -nE "s/^$2=(.*)$/\1/p" "$1" | head -1
}

run_id="$(newest_run_id)"
if [[ -z "${run_id}" ]]; then
    echo "NEVER-RAN  no evidence record for ${DOMAIN_NAME}/${GATE_KEY} under ${record_directory}"
    echo "  The gate has not run on this machine, or the records were lost."
    echo "  Unknown is red by construction (the engineering notes R7); rerun the gate."
    exit 2
fi

finished_record="${record_directory}/${run_id}.finished"
started_record="${record_directory}/${run_id}.started"
if [[ ! -f "${finished_record}" ]]; then
    echo "INCOMPLETE  run ${run_id} published a started record and no finished record."
    echo "  It was killed, or voided itself, before it decided anything.  Started at:"
    echo "    $(field_of "${started_record}" started_at || true)"
    echo "    snapshot: $(field_of "${started_record}" snapshot_root || true)"
    exit 3
fi

recorded_digest="$(field_of "${finished_record}" input_manifest_digest)"
current_digest="$(gate_input_manifest_digest)"
if [[ "${recorded_digest}" != "${current_digest}" ]]; then
    echo "STALE-INPUTS  run ${run_id} verified a different tree than this one."
    echo "  recorded input manifest digest: ${recorded_digest}"
    echo "  the digest of ${DOMAIN_ROOT} now: ${current_digest}"
    echo "  The verdict is about bytes that are no longer here; rerun the gate."
    exit 4
fi

recorded_tools="$(grep -E '^tool\.' "${finished_record}" | sort)"
current_tools="$(gate_evidence_tool_fields "${SCRIPT_DIRECTORY}/declared-tools.txt" "${TOOLS_ROOT}" | sort)"
if [[ "${recorded_tools}" != "${current_tools}" ]]; then
    echo "STALE-TOOLCHAIN  run ${run_id} used a different toolchain than the one installed now."
    diff <(printf '%s\n' "${recorded_tools}") <(printf '%s\n' "${current_tools}") || true
    echo "  No manifest can cover tools outside the repository; this is how a"
    echo "  swap is detected instead of being invisible."
    exit 5
fi

verdict="$(field_of "${finished_record}" verdict)"
if [[ "${verdict}" != "green" ]]; then
    echo "RECORDED-RED  run ${run_id} finished and failed."
    echo "  exit_code=$(field_of "${finished_record}" exit_code || true)" \
        "checks_failed=$(field_of "${finished_record}" checks_failed || true)" \
        "of $(field_of "${finished_record}" checks_total || true)"
    exit 6
fi

tree_state="$(field_of "${finished_record}" git_domain_tree_state)"
echo "GREEN  run ${run_id}: $(field_of "${finished_record}" checks_total || true) checks," \
    "0 failed, inputs and toolchain unchanged since."
echo "  finished_at=$(field_of "${finished_record}" finished_at || true)" \
    "git_head=$(field_of "${finished_record}" git_head || true)" \
    "tree=${tree_state}"
if [[ "${tree_state}" != "clean" ]]; then
    echo "  NOTE: the domain had uncommitted changes when this ran, so the verdict"
    echo "  is real but belongs to NO COMMIT.  It cannot be cited as 'green at HEAD'."
fi
exit 0
