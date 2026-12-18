#!/usr/bin/env bash
# Run the domain gates that still ship models.
# storage-engine needs Rocq and OCaml; chronicle and architecture need
# their own checkers (Alloy, Spin) when those tools are installed.
set -uo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || exit 1

failed=0
for gate in \
    verification/domains/storage-engine/scripts/run-domain-gate.sh \
    verification/domains/chronicle/scripts/run-domain-gate.sh \
    verification/domains/architecture/scripts/run-domain-gate.sh
do
    echo "== ${gate}"
    if [[ ! -x "${gate}" ]]; then
        echo "missing ${gate}" >&2
        failed=1
        continue
    fi
    if ! "${gate}"; then
        failed=1
    fi
done
exit "${failed}"
