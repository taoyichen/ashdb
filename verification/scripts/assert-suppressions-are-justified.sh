#!/usr/bin/env bash
# Every lint suppression in this repository must be justified, at a price
# set deliberately above the price of fixing the code.
#
# THE POLICY (user instruction, 2026-08-21): no suppression, no ignore, no
# disabling or skipping of any check.  Where a suppression genuinely cannot
# be removed, it needs a justification file under suppressions/<domain>/,
# containing at least 10,000 Chinese characters of argument and ten rounds
# of adversarial review.  The cost is the mechanism: writing ten thousand
# characters and surviving ten rounds is meant to be harder than
# restructuring the code, so the honest path is also the cheap one.
#
# Today's evidence that it usually IS cheaper: three SC2016 suppressions in
# torture-swarm.sh were deleted outright by turning single-quoted container
# bodies into quoted heredocs and passing host values as environment.  The
# suppressions had each carried a plausible written reason for months.
#
# WHAT THIS GATE CAN AND CANNOT CHECK -- stated here rather than implied.
# It checks that a suppression has a file, that the file argues at the
# required length in the required script, that ten rounds are recorded with
# ten DISTINCT reviewer perspectives, and that no file survives its
# suppression.  It CANNOT check that the ten rounds happened, that the
# reviewers were independent, or that the argument is any good.  Those reach
# only the standing review perspectives.  A green here means "the price was
# paid on paper", never "this suppression is justified".
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}
. "${REPOSITORY_ROOT}/verification/scripts/require-git-repository.sh"

REQUIRED_CHINESE_CHARACTERS=10000
REQUIRED_REVIEW_ROUNDS=10

# The auditor runs nothing itself, so the file list comes from here; see
# count-lint-suppressions.py's header for why neither program may.
report="$(git ls-files | python3 verification/scripts/audit-suppression-justifications.py \
    --required-characters "${REQUIRED_CHINESE_CHARACTERS}" \
    --required-rounds "${REQUIRED_REVIEW_ROUNDS}")" || {
    printf '%s\n' "${report}" >&2
    echo "SUPPRESSION-GATE FAIL: see the findings above" >&2
    exit 1
}
printf '%s\n' "${report}"
