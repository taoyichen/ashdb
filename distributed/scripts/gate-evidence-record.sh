#!/usr/bin/env bash
# Sourced library (not an entry point): the DURABLE VERDICT RECORD of a
# domain gate.
#
# WHY (supervisor rulings G4 and G5, 2026-08-20).  Two separate failures
# meet here.
#
# The first is that an exit code is not evidence.  It belongs to whatever
# ran last, which is not necessarily the gate: this domain has twice watched
# a real failure arrive as a zero -- once through `cmd | tail`, once when
# another session rewrote a wrapper nine minutes into a forty-eight minute
# run and the wrapper exited 127 while the gate's own verdict was 94/94.
# Hardening every pipeline against this is a spelling set (tail, grep, head,
# tee, &&, command substitution, background jobs); it cannot be completed.
# So the verdict stops being carried by the exit code: it is written down,
# and consumers read what was written.
#
# The second is R7's crash symmetry.  Sessions and machines die at arbitrary
# instruction boundaries, so the question a later reader actually has is not
# "did it pass" but "did it run at all, and is what I am looking at the
# whole story".  Residue that LOOKS like success is the most expensive
# defect this project has -- every false green it has ever had was one.
#
# THE PROTOCOL is the one the repository's own storage engine uses, for the
# same reason: staged, then published.
#
#   1. before any work:  publish <run_id>.started
#   2. do the work
#   3. at the end:       publish <run_id>.finished
#
# Each publication is a whole-file write, fsync, rename, directory fsync
# (publish-record.py), so a crash leaves either the previous state or the
# next one and never a half-written record.  The residue is therefore
# decidable, which is the whole point:
#
#   no record at all          -> the gate never ran
#   .started with no .finished-> it ran and did not finish
#   .finished                 -> it finished, and says what it decided
#
# The reader that turns those three into a verdict, plus staleness, is
# assert-gate-evidence-is-current.sh.
#
# WHERE RECORDS LIVE.  Outside the repository by default
# (${HOME}/.ashdb-gate-evidence), overridable with ASHDB_GATE_EVIDENCE_ROOT.
# Not inside the domain root: a gate's own output must never be one of its
# inputs (CONTRACT 7b), and the input manifest is total over the domain root
# so anything written there WOULD be an input.  Not committed either, and
# that is not an oversight -- a record is an observation of one run, not a
# function of the repository, so it cannot be rebuilt from the repository at
# all.  R7's first corollary is exactly this case: losing it must collapse
# to "unknown", and unknown must be red.  Losing these files costs a rerun.
# It can never buy a false green.
#
# WHAT GOES RED IF THIS IS IDLING:
#   record never written        -> the reader reports NEVER-RAN (exit 2)
#   record written but partial  -> refused at publication (closed field set
#                                  in publish-record.py), so it does not
#                                  exist rather than existing wrong
#   record kept while the inputs move on -> the reader compares the recorded
#                                  input_manifest_digest against the tree in
#                                  front of it and reports STALE (exit 4)
#   toolchain swapped underneath -> same, via the recorded tool identities
#                                  (exit 5)

GATE_EVIDENCE_SCHEMA_VERSION=1

gate_evidence_record_directory() {
    # gate_evidence_record_directory <domain> <gate-key>
    #
    # Per GATE, not per domain: this domain has two entry points that both
    # publish records, and one directory would let a cheap large-run record
    # answer a question asked about the full-suite gate.
    printf '%s\n' "${ASHDB_GATE_EVIDENCE_ROOT:-${HOME}/.ashdb-gate-evidence}/${1}/${2}"
}

gate_evidence_tool_fields() {
    # gate_evidence_tool_fields <declared-tools-file> <tools-root>
    #
    # One `tool.<name>.{path,version,sha256}` triple per DECLARED tool.  A
    # tool that cannot be resolved is recorded as absent rather than
    # skipped: "this ran without spin" and "nobody wrote down whether spin
    # was there" must not look the same to a reader.
    local file="$1" tools_root="$2"
    local name locator version_command resolved version digest
    while read -r name locator version_command; do
        case "${name}" in
            "" | \#*) continue ;;
            *) ;;
        esac
        case "${locator}" in
            command:*) resolved="$(command -v "${locator#command:}" || true)" ;;
            file:*)
                resolved="${locator#file:}"
                resolved="${resolved//@TOOLS_ROOT@/${tools_root}}"
                [[ -f "${resolved}" ]] || resolved=""
                ;;
            *)
                printf 'tool.%s.path=UNPARSABLE-LOCATOR\n' "${name}"
                continue
                ;;
        esac
        if [[ -z "${resolved}" ]]; then
            printf 'tool.%s.path=ABSENT\n' "${name}"
            printf 'tool.%s.version=ABSENT\n' "${name}"
            printf 'tool.%s.sha256=ABSENT\n' "${name}"
            continue
        fi
        version="UNAVAILABLE"
        if [[ "${version_command}" != "-" ]]; then
            # Version banners go to stdout on some tools and stderr on
            # others (java is the famous one), so both are captured.  Only
            # the first line is kept, and only printable ASCII: a record is
            # a line-oriented file and a stray newline would corrupt it.
            version="$(${version_command} 2>&1 | head -1 | tr -cd '[:print:]' || true)"
            [[ -n "${version}" ]] || version="UNAVAILABLE"
        fi
        digest="$(shasum -a 256 -- "${resolved}" | cut -d' ' -f1 || true)"
        printf 'tool.%s.path=%s\n' "${name}" "${resolved}"
        printf 'tool.%s.version=%s\n' "${name}" "${version:0:120}"
        printf 'tool.%s.sha256=%s\n' "${name}" "${digest:-UNAVAILABLE}"
    done <"${file}"
}

gate_evidence_record_begin() {
    # gate_evidence_record_begin <domain> <gate-path> <repository-root>
    #   <domain-root> <manifest-digest> <input-count> <snapshot-root>
    #   <output-surface> <declared-tools-file> <tools-root>
    #
    # Publishes the STARTED record and echoes the run id.  Called by the
    # parent process, against the LIVE tree, before the snapshot is entered:
    # git state cannot be read from inside a snapshot, and a record that
    # appears only after the work would answer the wrong question.
    local domain="$1" gate="$2" repository_root="$3" domain_root="$4"
    local digest="$5" count="$6" snapshot_root="$7" output_surface="$8"
    local tools_file="$9" tools_root="${10}" gate_key="${11}"
    local directory run_id head dirty tree_state fields now host

    directory="$(gate_evidence_record_directory "${domain}" "${gate_key}")"
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
    host="$(hostname)" || return 1
    run_id="$(date -u +%Y%m%dT%H%M%SZ)-$$" || return 1
    head="$(git -C "${repository_root}" rev-parse HEAD 2>/dev/null || echo UNKNOWN)"
    dirty="$(git -C "${repository_root}" status --porcelain -- "${domain_root}" 2>/dev/null || true)"
    # Scoped to the domain root on purpose.  Another domain's uncommitted
    # work cannot change this gate's inputs, and calling every run dirty
    # because a neighbour is mid-edit would make the field meaningless --
    # live at head, that is most of the time.
    if [[ -n "${dirty}" ]]; then
        tree_state=dirty
    else
        tree_state=clean
    fi

    fields="$(
        printf 'schema=%s\n' "${GATE_EVIDENCE_SCHEMA_VERSION}"
        printf 'domain=%s\n' "${domain}"
        printf 'gate=%s\n' "${gate}"
        printf 'run_id=%s\n' "${run_id}"
        printf 'started_at=%s\n' "${now}"
        printf 'host=%s\n' "${host}"
        printf 'pid=%s\n' "$$"
        printf 'repository_root=%s\n' "${repository_root}"
        printf 'git_head=%s\n' "${head}"
        printf 'git_domain_tree_state=%s\n' "${tree_state}"
        printf 'input_manifest_digest=%s\n' "${digest}"
        printf 'input_count=%s\n' "${count}"
        printf 'snapshot_root=%s\n' "${snapshot_root}"
        printf 'output_surface=%s\n' "${output_surface}"
        gate_evidence_tool_fields "${tools_file}" "${tools_root}"
    )"

    printf '%s\n' "${fields}" |
        python3 "$(dirname "${BASH_SOURCE[0]}")/publish-record.py" \
            --kind started --target "${directory}/${run_id}.started" >/dev/null || return 1
    printf '%s\n' "${run_id}"
}

gate_evidence_record_finish() {
    # gate_evidence_record_finish <domain> <run-id> <exit-code> <verdict>
    #   <checks-total> <checks-failed> <gate-key>
    #
    # The finished record is the started record plus the outcome.  It is
    # built by READING the started record rather than by recomputing the
    # common fields: recomputation is how two descriptions of one run drift,
    # and half of these fields cannot be recomputed from inside a snapshot
    # at all.
    local domain="$1" run_id="$2" exit_code="$3" verdict="$4"
    local total="$5" failed="$6" gate_key="$7"
    local directory started started_text now
    directory="$(gate_evidence_record_directory "${domain}" "${gate_key}")"
    started="${directory}/${run_id}.started"
    if [[ ! -f "${started}" ]]; then
        echo "gate-evidence: no started record at ${started}; refusing to invent one" >&2
        return 1
    fi
    started_text="$(cat "${started}")" || return 1
    now="$(date -u +%Y-%m-%dT%H:%M:%SZ)" || return 1
    {
        printf '%s\n' "${started_text}"
        printf 'finished_at=%s\n' "${now}"
        printf 'exit_code=%s\n' "${exit_code}"
        printf 'verdict=%s\n' "${verdict}"
        printf 'checks_total=%s\n' "${total}"
        printf 'checks_failed=%s\n' "${failed}"
    } | python3 "$(dirname "${BASH_SOURCE[0]}")/publish-record.py" \
        --kind finished --target "${directory}/${run_id}.finished" >/dev/null || return 1
    return 0
}
