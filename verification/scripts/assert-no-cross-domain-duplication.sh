#!/usr/bin/env bash
# Cross-domain duplication gate (R1 closed table).
#
# WHY.  A file living in two domains has two owners, and two owners of one
# idea is drift with a delay fuse.  The shared Alloy checkers taught this
# once -- chronicle's gate could be reddened by an architecture edit, and
# s3 rejected copying them precisely because two closure checkers drift.
# Then it happened anyway, unseen, in a second place: architecture's and
# chronicle's selftest-red-observations.py share six function names
# (build_sandbox, main, replace_exactly_once, run_alloy, run_extraction,
# tree_digest) and have diverged to 15 KB against 20 KB.  Nobody noticed,
# because nothing was looking.
#
# Second occurrence of one mechanism is this project's threshold for
# mechanising it (the engineering notes engineering principle 8), so the rule stops
# being advice here.
#
# THE CLOSED TABLE.  Some basenames are per-domain BY DESIGN -- each domain
# owns its charter, its ledger, its proposals, its binding rows, its gate.
# They are listed below, and the list is the whole exemption mechanism:
# anything else appearing under two or more verification/domains/<d>/ trees
# is a finding.  Adding a name here is a deliberate, reviewable act; there
# is no pattern, no wildcard, and no "it's fine because it diverged".
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

# Intentionally per-domain.  One line per name, with the reason it is here.
PER_DOMAIN_BY_DESIGN="
CHARTER.md               each domain states its own scope and tool assignment
LEDGER.md                each domain owns its own red/green evidence
a cross-domain proposal      each domain files its own cross-domain requests
MODEL-CODE-BINDING.txt   each domain owns the rows that unfreeze its own code
run-domain-gate.sh       each domain's gate is its own entry point
.gitkeep                 directory placeholder
"

ASHDB_PER_DOMAIN_BY_DESIGN="${PER_DOMAIN_BY_DESIGN}" \
    python3 verification/scripts/find-forked-domain-files.py
