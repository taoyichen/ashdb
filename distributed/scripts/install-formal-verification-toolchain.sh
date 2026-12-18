#!/usr/bin/env bash
# Reconstruct the non-Homebrew half of the formal-verification toolchain.
# Homebrew half lives in the repo-root Brewfile (spin, rocq, alloy-analyzer,
# isabelle). This script is idempotent; versions are pinned and checksummed.
# Single normative list of tools: distributed/TOOLING.md.
set -euo pipefail

TOOLS_ROOT="${FORMAL_VERIFICATION_TOOLS_ROOT:-${HOME}/formal-verification-tools}"
mkdir -p "${TOOLS_ROOT}"
cd "${TOOLS_ROOT}"

# CommunityModules is NOT fetched (review r3[23]): no model imports it, it
# is deliberately kept off the TLC classpath (its bundled tlc2 classes
# shadow TLC 2.19's), and pinning a sha against a rolling "latest" URL is a
# guaranteed future false failure.  A model that genuinely needs it should
# add a pinned-tag fetch at that time.
#
# v1.7.4 is the stable tag whose asset is TLC 2.19 (the campaign's checker).
# Do NOT pin the v1.8.0 tag: it is a ROLLING nightly whose jar is rebuilt
# continually, so its checksum cannot be pinned (discovered when the fresh-
# install test of this script mismatched -- review round 1, finding [25]'s
# fresh-path lesson).
TLA_TOOLS_VERSION="v1.7.4"
TLA_TOOLS_SHA256="936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
APALACHE_VERSION="0.61.0"
APALACHE_SHA256="68fb56dd9d053cf21d692fd7ec3fbaaeba1395661ec7434fa2b4c47e6fc432b8"

fetch_and_verify() {
    # fetch_and_verify <output-file> <url> <expected-sha256>
    # A file that fails verification is DELETED before erroring, so a
    # partial or corrupted download cannot brick every future rerun
    # (review round 1, finding [25]).
    local output_file="$1" url="$2" expected_sha256="$3"
    if [[ ! -f "${output_file}" ]]; then
        echo "downloading ${output_file}"
        if ! curl -fsSL -o "${output_file}" "${url}"; then
            rm -f "${output_file}"
            echo "download failed for ${output_file}" >&2
            exit 1
        fi
    fi
    local actual_sha256
    actual_sha256="$(shasum -a 256 "${output_file}" | awk '{print $1}')"
    if [[ "${actual_sha256}" != "${expected_sha256}" ]]; then
        rm -f "${output_file}"
        echo "sha256 mismatch for ${output_file} (corrupt download removed; rerun):" >&2
        echo "  expected ${expected_sha256}" >&2
        echo "  actual   ${actual_sha256}" >&2
        exit 1
    fi
}

fetch_and_verify tla2tools.jar \
    "https://github.com/tlaplus/tlaplus/releases/download/${TLA_TOOLS_VERSION}/tla2tools.jar" \
    "${TLA_TOOLS_SHA256}"

fetch_and_verify "apalache-${APALACHE_VERSION}.tgz" \
    "https://github.com/apalache-mc/apalache/releases/download/v${APALACHE_VERSION}/apalache-${APALACHE_VERSION}.tgz" \
    "${APALACHE_SHA256}"
if [[ ! -d "apalache-${APALACHE_VERSION}" ]]; then
    tar xzf "apalache-${APALACHE_VERSION}.tgz"
fi

echo "smoke tests:"
# TLC's -h exits nonzero by design; under pipefail the naive `cmd | grep`
# would fail the pipeline even when the banner is present (review round 1,
# finding [23] -- the original smoke test could never pass).  Capture the
# output first, then judge it.
tlc_help_output="$(java -cp "${TOOLS_ROOT}/tla2tools.jar" tlc2.TLC -h 2>&1 || true)"
if ! grep -m1 -q 'Version' <<<"${tlc_help_output}"; then
    echo "TLC smoke test failed" >&2
    exit 1
fi
grep -m1 'Version' <<<"${tlc_help_output}"
"${TOOLS_ROOT}/apalache-${APALACHE_VERSION}/bin/apalache-mc" version || {
    echo "Apalache smoke test failed" >&2
    exit 1
}
echo "formal-verification toolchain OK at ${TOOLS_ROOT}"
