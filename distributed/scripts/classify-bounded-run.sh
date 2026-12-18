# shellcheck shell=bash
# The verdict for ONE depth-bounded TLC run -- SOURCED, never executed.  The
# directive above is what tells shellcheck the dialect: a shebang would be a
# lie, because running this file does nothing.
#
# WHY IT IS ITS OWN FILE (2026-08-21).  It used to be defined inline in
# run-large-configurations.sh, and selftest-large-run-verdict.sh reconstructed
# it with `sed -n '/^classify_bounded_run() {/,/^}/p'` so that its cases would
# exercise "the shipped bytes rather than a copy".  That reasoning was right
# about the goal and wrong about the means: it is regex archaeology over
# sources, which is the failure mode this domain's own gates are written to
# avoid, and it had already cost one defect -- the guard protecting the
# extraction was first keyed on text INSIDE the criterion under test, so
# swapping the criterion for the red observation reported "extraction failed"
# instead of the misclassification it was meant to show.
#
# One file sourced by both sides makes the goal STRUCTURAL instead of
# reconstructed: there is nothing to extract, nothing to drift, and no guard
# needed to prove the extraction worked.  It also removed the last
# `disable=SC1091` in this domain, which existed only because the reconstructed
# copy did not exist at lint time.
#
# THE CRITERIA ARE MEASURED (2026-08-20, TLC 2.19, tiny model, -dfid 6):
#
#   outcome                   exit  "Model checking completed"  final stats line  ^Error:
#   clean bounded search        0            ABSENT                 present       absent
#   invariant violated         12            absent                 present       absent
#   refused (>1 worker)       255            absent                 ABSENT        present
#   wall-clock budget     124/143            absent                 absent        absent
#
# The point of the table is the first row.  Until it was measured, the runner
# asked for "Model checking completed. No error has been found" before printing
# PASS -- the banner breadth-first TLC prints.  Depth-first iterative deepening
# never prints it, so the PASS branch had become UNREACHABLE: a bounded run that
# completed cleanly fell through to the generic else and was reported FAIL.
# Observed on the real suite the same day (LeaseContinuityAcrossEpochHandover,
# 3,247,525 distinct states to depth 25 in 46s, exit 0, reported "FAIL").
#
# Root cause worth naming, because it produced BOTH defects the runner has had:
# -dfid changed TLC's MODE, and every criterion derived from TLC's output in the
# old mode had to be re-derived.  The change that introduced -dfid re-derived
# exactly one of the three (it added the depth-first banner assertion) and left
# the worker count and the completion banner behind.
#
# Red observation: selftest-large-run-verdict.sh, which drives real TLC into
# each outcome and checks what this function concludes.
classify_bounded_run() {
    # classify_bounded_run <tlc-exit> <log> -> violation|incomplete|pass|failed
    local tlc_exit="$1" log="$2"
    if [[ "${tlc_exit}" -eq 124 ]] || [[ "${tlc_exit}" -eq 143 ]]; then
        echo incomplete
        return 0
    fi
    if [[ "${tlc_exit}" -eq 12 ]] || grep -q 'is violated' "${log}"; then
        echo violation
        return 0
    fi
    # A clean bounded search: TLC exited 0, printed its final statistics, and
    # reported no error of its own.  All three are required -- exit 0 alone is
    # not evidence, and the refusal case proves it (exit 255 there, but a
    # future refusal that exited 0 would still lack the statistics line).
    if [[ "${tlc_exit}" -eq 0 ]] &&
        grep -qE '^[0-9]+ states generated, [0-9]+ distinct states found' "${log}" &&
        ! grep -q '^Error:' "${log}"; then
        echo pass
        return 0
    fi
    echo failed
}
