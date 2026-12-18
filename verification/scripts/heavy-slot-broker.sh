#!/usr/bin/env bash
# CPU/memory admission control for concurrent verification sessions.
#
# WHY IT EXISTS: distributed/'s three TLC entry points used to hard-code a
# worker setting meaning "every core", one of them together with a heap
# larger than a whole slot's budget.  With four sessions live at HEAD that
# is 64 workers fighting over 16 cores on a 128 GB machine -- and every
# session then measures its own model as slower and misattributes it.
# Those three now read ASHDB_TLC_WORKERS / ASHDB_TLC_HEAP and assert, from
# TLC's own startup banner, that the limits took effect
# (distributed/scripts/tlc-resource-quota.sh).
#
# A "heavy slot" is required for anything that saturates the machine:
# exhaustive TLC, large-configuration runs, GB-scale validation, torture
# swarms.  Cheap checks (Alloy small scope, Spin, coqc, cargo test) do not
# take a slot.
#
# USAGE
#   heavy-slot-broker.sh run -- <command> [args...]
#   heavy-slot-broker.sh status
#
# The command runs with these exported, and is expected to USE them
# instead of hard-coding -workers/-Xmx:
#   ASHDB_HEAVY_SLOT        slot index that was granted
#   ASHDB_TLC_WORKERS       worker count this slot may use
#   ASHDB_TLC_HEAP          JVM max heap for this slot (e.g. 24g)
#
# Locking is BSD flock(2) via /usr/bin/lockf (macOS has no util-linux
# flock); -k keeps the lock file so the slot set is stable across runs.
set -euo pipefail

# Re-exec from a private snapshot before doing anything else.
#
# WHY.  bash reads a script by BYTE OFFSET as it executes.  Rewriting the
# file under a running shell makes it resume inside different text.
# Measured 2026-08-20: a 112-line broker was replaced by a 146-line one
# nine minutes into a 25-minute run; the shell resumed inside a new comment
# and ran a word from it -- "line 113: one: command not found", exit 127.
# The gate's own verdict survived (94/94); the WRAPPER's exit status was
# decided by another session's editor.  The dangerous mirror image is a
# mangled wrapper exiting 0 over a gate that failed.
#
# This repository already paid for "do not edit a running script" once.
# That time the author edited his own file.  Live at head puts the editor
# in ANOTHER session, so the rule cannot be self-enforced -- and a
# correctness rule that depends on someone remembering is, by this
# project's own meta-principle, not enforced at all.  Hence a copy: the
# broker is the choke point every heavy run passes through, so fixing it
# here fixes it once.
if [[ -z "${ASHDB_BROKER_SNAPSHOT:-}" ]]; then
    snapshot="$(mktemp "${TMPDIR:-/tmp}/heavy-slot-broker-snapshot-XXXXXX")"
    cat "${BASH_SOURCE[0]}" >"${snapshot}"
    chmod +x "${snapshot}"
    ASHDB_BROKER_SNAPSHOT="${snapshot}"
    ASHDB_BROKER_REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
    export ASHDB_BROKER_SNAPSHOT ASHDB_BROKER_REPOSITORY_ROOT
    # The snapshot cannot delete itself while it is the running text, so the
    # parent shell removes it after the child returns, preserving the exit.
    "${snapshot}" "$@"
    broker_status=$?
    rm -f "${snapshot}"
    exit "${broker_status}"
fi

# BASH_SOURCE now points into TMPDIR, so the root travels in the
# environment, set by the pre-snapshot parent.
REPOSITORY_ROOT="${ASHDB_BROKER_REPOSITORY_ROOT:?internal: root not exported}"
SLOT_DIRECTORY="${ASHDB_HEAVY_SLOT_DIRECTORY:-${TMPDIR:-/tmp}/ashdb-heavy-slots}"

# Budget for a 16-core / 128 GB machine, leaving room for the OS, editors
# and the sessions' own cheap work.  Override via environment when the
# machine changes; do not edit these in place per-session.
HEAVY_SLOT_COUNT="${ASHDB_HEAVY_SLOT_COUNT:-3}"
WORKERS_PER_SLOT="${ASHDB_WORKERS_PER_SLOT:-4}"
HEAP_PER_SLOT="${ASHDB_HEAP_PER_SLOT:-24g}"
ACQUIRE_POLL_SECONDS="${ASHDB_SLOT_POLL_SECONDS:-5}"

command -v /usr/bin/lockf >/dev/null 2>&1 || {
    echo "heavy-slot-broker: /usr/bin/lockf not found (this script is macOS/BSD)" >&2
    exit 1
}

mkdir -p "${SLOT_DIRECTORY}"

usage() {
    sed -n '2,30p' "$0" >&2
    exit 2
}

# Re-entrant arm: the broker re-invokes itself under the slot lock so the
# holder record and its cleanup live inside the locked region.  This MUST
# precede the argument parsing below, or the re-invocation falls into
# usage() and every brokered command exits 2 (observed 2026-08-20).
if [[ "${1:-}" = "__execute_all" ]]; then
    shift
    for slot_index in $(seq 1 "${HEAVY_SLOT_COUNT}"); do
        printf '%s pid=%s [exclusive] %s\n' "${ASHDB_SESSION:-unlabelled}" "$$" "$*" \
            >"${SLOT_DIRECTORY}/slot-${slot_index}.holder"
    done
    trap 'for slot_index in $(seq 1 "$HEAVY_SLOT_COUNT"); do rm -f "$SLOT_DIRECTORY/slot-$slot_index.holder"; done' EXIT
    export ASHDB_HEAVY_SLOT=all ASHDB_TLC_WORKERS="${WORKERS_PER_SLOT}" ASHDB_TLC_HEAP="${HEAP_PER_SLOT}"
    "$@"
    exit $?
fi

if [[ "${1:-}" = "__execute" ]]; then
    slot_file="$2"
    shift 2
    printf '%s pid=%s %s\n' "${ASHDB_SESSION:-unlabelled}" "$$" "$*" >"${slot_file}.holder"
    trap 'rm -f "$slot_file.holder"' EXIT
    exec "$@"
fi

# --exclusive: take EVERY slot and hand out the whole machine budget.
# s2 measured the standing quota at 1.94x wall clock on the distributed
# suite (25m06s -> 48m48s), which is the right price when four sessions
# compete and pure waste when one session has the box.  Exclusivity is the
# honest fix: the grant is still an explicit number, so the "did the limit
# take effect" assertions keep working -- unlike letting TLC pick.
EXCLUSIVE=no
if [[ "${1:-}" = run ]] && [[ "${2:-}" = "--exclusive" ]]; then
    EXCLUSIVE=yes
    WORKERS_PER_SLOT=$((WORKERS_PER_SLOT * HEAVY_SLOT_COUNT))
    set -- run "${@:3}"
fi

case "${1:-}" in
    status)
        printf 'heavy slots: %d (workers/slot %d, heap/slot %s) in %s\n' \
            "${HEAVY_SLOT_COUNT}" "${WORKERS_PER_SLOT}" "${HEAP_PER_SLOT}" "${SLOT_DIRECTORY}"
        for index in $(seq 1 "${HEAVY_SLOT_COUNT}"); do
            slot_file="${SLOT_DIRECTORY}/slot-${index}"
            if /usr/bin/lockf -k -t 0 "${slot_file}" true 2>/dev/null; then
                printf '  slot %d: free\n' "${index}"
                continue
            fi
            # A holder record outlives its process: SIGKILL, or the
            # exclusive path (which used to skip the recording arm
            # entirely) leave stale text behind.  s2 measured status
            # naming a pid that had exited an hour earlier, so a session
            # asking "who owns the machine" would wait on a corpse.
            # Never report a record without checking the pid is alive.
            holder_text=""
            if [[ -s "${slot_file}.holder" ]]; then
                holder_pid=$(sed -nE 's/.*pid=([0-9]+).*/\1/p' "${slot_file}.holder")
                if [[ -n "${holder_pid}" ]] && kill -0 "${holder_pid}" 2>/dev/null; then
                    holder_text=" ($(cat "${slot_file}.holder"))"
                else
                    holder_text=" (held; recorded holder pid ${holder_pid:-unknown} is not alive -- stale record)"
                fi
            else
                holder_text=" (held; no holder record)"
            fi
            printf '  slot %d: BUSY%s\n' "${index}" "${holder_text}"
        done
        exit 0
        ;;
    run) shift ;;
    *) usage ;;
esac

# Not `A && shift || usage`: that runs usage whenever shift fails too,
# which is the exact A-&&-B-||-C trap the engineering notes warns about.
if [[ "${1:-}" = "--" ]]; then shift; else usage; fi
[[ $# -gt 0 ]] || usage

# Hold every slot for the duration, so nothing else can start heavy work.
# Nested lockf calls: each acquires one slot and runs the next.
acquire_all_and_run() {
    local index=1 rest
    if [[ "${index}" -gt "${HEAVY_SLOT_COUNT}" ]]; then return 0; fi
    local command=("$@")
    for index in $(seq "${HEAVY_SLOT_COUNT}" -1 1); do
        command=(/usr/bin/lockf -k "${SLOT_DIRECTORY}/slot-${index}" "${command[@]}")
    done
    "${command[@]}"
}

acquire_and_run() {
    local index slot_file
    while true; do
        for index in $(seq 1 "${HEAVY_SLOT_COUNT}"); do
            slot_file="${SLOT_DIRECTORY}/slot-${index}"
            # 2>/dev/null: lockf narrates every failed try; the loop
            # already reports the interesting case ("all slots busy").
            if /usr/bin/lockf -k -t 0 "${slot_file}" \
                env ASHDB_HEAVY_SLOT="${index}" \
                ASHDB_TLC_WORKERS="${WORKERS_PER_SLOT}" \
                ASHDB_TLC_HEAP="${HEAP_PER_SLOT}" \
                "${REPOSITORY_ROOT}/verification/scripts/heavy-slot-broker.sh" \
                __execute "${slot_file}" "$@" 2>/dev/null; then
                return 0
            else
                local status=$?
                # 75 (EX_TEMPFAIL) is lockf's "already locked"; anything
                # else is the command's own exit status and must surface.
                [[ "${status}" -eq 75 ]] || return "${status}"
            fi
        done
        printf 'heavy-slot-broker: all %d slots busy, retrying in %ss\n' \
            "${HEAVY_SLOT_COUNT}" "${ACQUIRE_POLL_SECONDS}" >&2
        sleep "${ACQUIRE_POLL_SECONDS}"
    done
}

if [[ "${EXCLUSIVE}" = yes ]]; then
    # Route through __execute_all so every slot gets a holder record.  The
    # old path handed `env` straight to the lockf chain and never reached
    # the recording arm, so status reported stale text for slot 1, someone
    # else's smoke test for slot 2, and nothing at all for slot 3 -- while
    # a fourth pid actually held the machine.
    # The multiplied grant must travel in the environment: __execute_all is
    # a FRESH invocation whose $1 is "__execute_all", so it never sees
    # --exclusive and would recompute the per-slot default.  Observed: a
    # 12-worker exclusive run handing the command 4.
    ASHDB_WORKERS_PER_SLOT="${WORKERS_PER_SLOT}" \
        acquire_all_and_run "${REPOSITORY_ROOT}/verification/scripts/heavy-slot-broker.sh" \
        __execute_all "$@"
else
    acquire_and_run "$@"
fi
