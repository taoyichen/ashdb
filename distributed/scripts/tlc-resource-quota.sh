# shellcheck shell=bash
# TLC resource quota -- SOURCED, never executed.  The directive above is
# what tells shellcheck the dialect: a shebang would be a lie, because
# running this file does nothing.
#
# This is the single site that decides how much of the machine one TLC
# invocation may take, AND the single site that proves the decision took
# effect.  Every script in this directory that starts TLC sources it.
#
# WHY IT EXISTS (the session contract section 5): four verification
# sessions work live at HEAD on one 16-core box.  Each TLC invocation here
# used to hard-code a worker setting meaning "every core", so four
# concurrent runs put 64 workers on 16 cores -- and each session would then
# have measured its own model as slower and blamed the model rather than
# the contention.  Parallelism and heap now come from the heavy-slot broker
# (verification/scripts/heavy-slot-broker.sh) via ASHDB_TLC_WORKERS and
# ASHDB_TLC_HEAP.
#
# WHY THE READ-BACK ASSERTION (constitution R3, and the scar recorded in
# run-large-configurations.sh): a flag that claims to limit something is
# not evidence until its effect has been read back out of the tool's own
# output.  TLC accepted `-depth` silently and ignored it in breadth-first
# mode for a whole round -- the bound was decoration.  Nothing here may
# repeat that.  assert_tlc_honored_resource_quota parses the worker count
# and the heap size out of TLC's own startup banner and compares them with
# what was requested.
#
# A pleasant consequence: if a caller ever regresses to a worker argument
# meaning "every core", the assertion reds, because the observed count then
# equals the core count instead of the requested count.  (On a machine
# whose core count happens to equal the requested worker count that
# particular regression would pass unnoticed; the explicit-argument form is
# still the thing that must be written.)
#
# SCOPE.  This asserts what TLC WAS GIVEN, not that TLC then did useful
# work: the startup banner is printed before TLC validates flag
# combinations (measured -- depth-first mode with more than one worker
# prints the banner and then refuses, tlaplus issue 548).  Callers must
# still judge the run itself by its own completion banner and exit code.
#
# The quota is a CEILING.  A caller that must use fewer workers than the
# grant lowers the request through tlc_restrict_worker_count_to, so the
# assertion keeps comparing against what was actually asked for.
#
# RED OBSERVATION: distributed/scripts/selftest-tlc-resource-quota.sh --
# real TLC runs in both search modes, differential cases, and fail-closed
# inputs, each judged by this function's own exit code.  It found two live
# defects in this file on its first run (2026-08-20).
# run-all-formal-models.sh executes it as a hard precondition, so weakening
# this file fails the campaign gate instead of going unnoticed.

# Conservative defaults for an unbrokered run.  Deliberately NOT a value
# meaning "every core": a default that saturates the machine is exactly
# what the quota exists to prevent, and an unset variable must not be the
# way back in.
TLC_WORKER_COUNT="${ASHDB_TLC_WORKERS:-4}"
TLC_MAX_HEAP="${ASHDB_TLC_HEAP:-24g}"

# The JVM reports slightly LESS than -Xmx as its maximum heap (under
# ParallelGC one survivor space is not counted: 24g requested, 21845MB
# reported -- measured 2026-08-20 on this machine).  The heap check is
# therefore a band rather than an equality.  It is still tight enough that
# a wrong order of magnitude, or a request the JVM silently clamped, cannot
# hide inside it.
TLC_HEAP_LOWER_BAND_PERCENT=70
TLC_HEAP_UPPER_BAND_PERCENT=100

tlc_heap_specification_to_megabytes() {
    # tlc_heap_specification_to_megabytes <spec>   e.g. 24g, 4096m
    # Refuses to guess: a unitless or malformed request is an error, not a
    # default.  Printing nothing and returning 1 is what makes the caller
    # fail closed.
    local specification="$1"
    if [[ "${specification}" =~ ^([0-9]+)([gGmM])$ ]]; then
        case "${BASH_REMATCH[2]}" in
            g | G) printf '%s' "$((BASH_REMATCH[1] * 1024))" ;;
            m | M) printf '%s' "${BASH_REMATCH[1]}" ;;
            # Unreachable: the regex above admits only g/G/m/M.  Present so
            # that widening the regex without widening this case fails loudly
            # instead of silently printing nothing.
            *) return 1 ;;
        esac
        return 0
    fi
    return 1
}

tlc_request_quota() {
    # tlc_request_quota <workers> <heap-specification>
    # Callers set the request through this, never by assigning the globals:
    # an assignment at the call site is invisible to any reader (human or
    # linter) who cannot see this file, and it is one more place that could
    # spell a variable name wrong.
    TLC_WORKER_COUNT="$1"
    TLC_MAX_HEAP="$2"
}

tlc_restrict_worker_count_to() {
    # tlc_restrict_worker_count_to <maximum>
    # Lowers the request; never raises it.  A caller with a tool-imposed
    # ceiling of its own (depth-first mode supports exactly one worker)
    # calls this instead of writing a literal, so it can never exceed the
    # broker's grant no matter what the grant is.
    local maximum="$1"
    if [[ "${TLC_WORKER_COUNT}" -gt "${maximum}" ]]; then
        TLC_WORKER_COUNT="${maximum}"
    fi
}

assert_tlc_honored_resource_quota() {
    # assert_tlc_honored_resource_quota <tlc-output-file> [context-label]
    #
    # Returns 0 only when TLC's own banner reports EXACTLY the requested
    # worker count and a heap inside the band.  Returns 1 otherwise --
    # including when the file carries no banner at all, because "cannot be
    # verified" and "verified" must never share an exit code.
    local output_file="$1" context="${2:-tlc run}"
    local banner requested_megabytes observed_workers observed_megabytes
    local lower_bound upper_bound

    if ! printf '%s' "${TLC_WORKER_COUNT}" | grep -Eq '^[1-9][0-9]*$'; then
        printf 'RESOURCE-QUOTA  %s: worker request "%s" is not a positive integer\n' \
            "${context}" "${TLC_WORKER_COUNT}" >&2
        return 1
    fi
    if ! requested_megabytes="$(tlc_heap_specification_to_megabytes "${TLC_MAX_HEAP}")"; then
        printf 'RESOURCE-QUOTA  %s: heap request "%s" is unparseable (want e.g. 24g or 4096m)\n' \
            "${context}" "${TLC_MAX_HEAP}" >&2
        return 1
    fi

    if [[ ! -f "${output_file}" ]]; then
        printf 'RESOURCE-QUOTA  %s: no TLC output file at %s\n' "${context}" "${output_file}" >&2
        return 1
    fi
    # TLC prints ONE startup line naming the mode, the worker count, the
    # core count and the heap.  The pattern is mode-agnostic (both
    # "breadth-first search Model-Checking" and "depth-first search
    # Model-Checking" match, and both are exercised by the self-test), and
    # it accepts the SINGULAR "1 worker" -- TLC switches to the singular for
    # one worker, so the plural-only pattern this started as classified
    # every single-worker run as unverifiable.  That defect was found by
    # the self-test's own differential case, not by reading the code.
    banner="$(grep -m1 -E '^Running .*Model-Checking .*with [0-9]+ workers? on [0-9]+ cores with [0-9]+MB heap' \
        "${output_file}" || true)"
    if [[ -z "${banner}" ]]; then
        printf 'RESOURCE-QUOTA  %s: TLC printed no worker/heap banner, so the quota is UNVERIFIABLE; tail of %s:\n' \
            "${context}" "${output_file}" >&2
        tail -5 "${output_file}" >&2
        return 1
    fi

    observed_workers="$(printf '%s' "${banner}" | sed -E 's/.*with ([0-9]+) workers? on .*/\1/')"
    observed_megabytes="$(printf '%s' "${banner}" | sed -E 's/.*cores with ([0-9]+)MB heap.*/\1/')"

    if [[ "${observed_workers}" -ne "${TLC_WORKER_COUNT}" ]]; then
        printf 'RESOURCE-QUOTA  %s: requested %s worker(s), TLC reports %s -- the limit did not take effect\n' \
            "${context}" "${TLC_WORKER_COUNT}" "${observed_workers}" >&2
        printf '                banner: %s\n' "${banner}" >&2
        return 1
    fi

    lower_bound=$((requested_megabytes * TLC_HEAP_LOWER_BAND_PERCENT / 100))
    upper_bound=$((requested_megabytes * TLC_HEAP_UPPER_BAND_PERCENT / 100))
    if [[ "${observed_megabytes}" -lt "${lower_bound}" ]] || [[ "${observed_megabytes}" -gt "${upper_bound}" ]]; then
        printf 'RESOURCE-QUOTA  %s: requested %s (%sMB), TLC reports %sMB, outside the accepted band %s..%sMB\n' \
            "${context}" "${TLC_MAX_HEAP}" "${requested_megabytes}" "${observed_megabytes}" \
            "${lower_bound}" "${upper_bound}" >&2
        printf '                banner: %s\n' "${banner}" >&2
        return 1
    fi

    return 0
}
