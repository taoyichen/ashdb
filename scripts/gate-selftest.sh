#!/bin/sh
# Gate the gates (the earlier design notes §4.1, constitution R3): evidence
# generators that have never been observed RED are not evidence.
#
#   gate-selftest.sh quick   pairing check + every mutation fixture turns
#                            its paired test red (local, run by check.sh)
#   gate-selftest.sh full    quick + inject a compile error into a scratch
#                            copy and assert all four gate scripts exit
#                            non-zero (containers; run before releases/S7)
#
# Honest residual (the earlier design notes §4.1): fixtures can go stale like any
# test; the specific-error-string assertions inside the adversarial tests
# and the standing "gate effectiveness" review lens are the backstops.
#
# To (re)generate a fixture use scripts/make-mutation-fixture.sh, which
# restores by the INVERSE string replace. NEVER `git checkout -- <file>` NOR
# `git apply -R` of a `git diff -- <file>`: when the file has other
# uncommitted changes, both discard that work (the trap that twice ate a
# batch of edits). A fixture patch must be captured against a CLEAN file.
set -eu
cd "$(dirname "$0")/.."
export ASHDB_GATE_SELFTEST=1

MODE="${1:-quick}"
MUTATIONS_DIR=tests/fixtures/mutations

fail() {
    echo "gate-selftest: $*" >&2
    exit 1
}

echo "== pairing: every adversarial test has a mutation fixture (and back)"
TESTS_LIST=$(mktemp)
FIXTURES_LIST=$(mktemp)
trap 'rm -f "$TESTS_LIST" "$FIXTURES_LIST"' EXIT
for f in tests/adversarial_*.rs; do
    base=$(basename "${f}" .rs)
    awk -v base="${base}" '
        /^#\[test\]/ { armed=1; next }
        armed && /^fn [a-z0-9_]+\(/ {
            name=$2; sub(/\(.*/, "", name)
            print base "__" name
            armed=0
        }' "${f}"
done | sort >"${TESTS_LIST}"
for p in "${MUTATIONS_DIR}"/*.patch; do
    basename "${p}" .patch
done | sort >"${FIXTURES_LIST}"
if ! diff -u "${TESTS_LIST}" "${FIXTURES_LIST}"; then
    fail "adversarial tests and mutation fixtures out of pairing (left: tests, right: fixtures)"
fi
PAIR_COUNT=$(wc -l <"${TESTS_LIST}" | tr -d ' ')
echo "   ${PAIR_COUNT} pairs"

# Crafted-byte tests belong in adversarial files where pairing is enforced.
STRAYS=$(grep -l "fn hostile_" tests/*.rs 2>/dev/null | grep -v "adversarial_" || true)
if [ -n "${STRAYS}" ]; then
    echo "WARNING: hostile-input tests outside tests/adversarial_*.rs (unpaired):"
    echo "${STRAYS}"
fi

echo "== mutations: each fixture must turn its paired test RED"
PRE_STATE=$(git diff | shasum)
CURRENT_PATCH=""
revert_current() {
    if [ -n "${CURRENT_PATCH}" ]; then
        git apply -R "${CURRENT_PATCH}" 2>/dev/null || true
    fi
    rm -f "${TESTS_LIST}" "${FIXTURES_LIST}"
}
trap revert_current EXIT
for p in "${MUTATIONS_DIR}"/*.patch; do
    name=$(basename "${p}" .patch)
    file=${name%%__*}
    test_fn=${name#*__}
    CURRENT_PATCH="${p}"
    git apply "${p}" || fail "fixture ${name} no longer applies (stale anchor — regenerate it)"
    # A non-zero `cargo test` is NOT proof of redness: a mutation that breaks
    # the BUILD, or a filter that matches no test, also exits non-zero and
    # would score as "red" while pinning nothing (round-4 re-audit). Demand a
    # compiling mutant and a genuine test failure.
    if ! cargo test -q --no-run --test "${file}" >/dev/null 2>&1; then
        git apply -R "${p}"
        fail "${name}: the mutated tree does not COMPILE — the fixture proves nothing"
    fi
    MUTANT_OUT=$(cargo test -q --test "${file}" "${test_fn}" 2>&1 || true)
    case "${MUTANT_OUT}" in
        *"test result: FAILED"*) ;;
        *)
            git apply -R "${p}"
            echo "${MUTANT_OUT}" | tail -5
            fail "${name}: no genuine test failure under its mutation — the guard it claims to pin is untested"
            ;;
    esac
    git apply -R "${p}"
    CURRENT_PATCH=""
    echo "   ${name}: red under mutation (correct)"
done
POST_STATE=$(git diff | shasum)
[ "${PRE_STATE}" = "${POST_STATE}" ] || fail "working tree changed across mutation loop — manual repair needed"

if [ "${MODE}" = "quick" ]; then
    echo "gate-selftest: quick green (${PAIR_COUNT} pairs verified red-capable)"
    exit 0
fi
[ "${MODE}" = "full" ] || fail "unknown mode '${MODE}' (quick|full)"

echo "== gates can fail: compile error in a scratch copy must redden all four"
SCRATCH=$(mktemp -d)
git ls-files -z | tar --null -T - -cf - | tar -xf - -C "${SCRATCH}"
printf '\ncompile_error!("gate-selftest: this build must fail");\n' >>"${SCRATCH}/src/lib.rs"
(cd "${SCRATCH}" && git init -q && git add -A && git commit -qm "gate-selftest scratch")

# A non-zero exit is not by itself proof the gate SAW the compile error: a
# missing docker socket, an absent toolchain or a usage error also exit
# non-zero, and this loop would score them as "observed red" while
# discarding the output that says otherwise. Round 4 fixed this in the
# mutation loop above and round 7 in make-mutation-fixture.sh; round 8
# found the same defect still here — the third sibling of one class, which
# is exactly what R2 exists to prevent. Require evidence the gate actually
# reached and reported the injected failure.
for gate in "sh scripts/check.sh" \
    "sh scripts/linux-test.sh" \
    "sh scripts/torture-swarm.sh" \
    "sh scripts/gb-validate.sh ${SCRATCH}"; do
    echo "   expecting failure: ${gate}"
    GATE_OUT="${SCRATCH}/.gate-out"
    if (cd "${SCRATCH}" && eval "${gate}" >"${GATE_OUT}" 2>&1); then
        rm -rf "${SCRATCH}"
        fail "gate '${gate}' exited GREEN on a build that cannot compile"
    fi
    if ! grep -q 'gate-selftest: this build must fail' "${GATE_OUT}"; then
        echo "   --- last 15 lines of that run ---"
        tail -15 "${GATE_OUT}"
        rm -rf "${SCRATCH}"
        fail "gate '${gate}' exited non-zero WITHOUT reporting the injected compile error — it failed for some other reason (missing docker/toolchain?), so nothing was observed red"
    fi
done
rm -rf "${SCRATCH}"
echo "gate-selftest: full green — all four gates were observed red"
