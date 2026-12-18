#!/bin/sh
# Safely (re)generate ONE mutation fixture for gate-selftest (the earlier design notes
# §4.1). Given a file, an OLD snippet, and a NEW snippet that disables a
# guard, this applies the mutation, captures a MINIMAL patch, asserts the
# named test goes red, then restores by the INVERSE string replace — never
# `git checkout` and never `git apply -R` of a whole-file diff, both of which
# discard unrelated uncommitted work (the trap that twice ate a batch of
# edits). The tree must be clean for the target FILE so the captured patch is
# a single hunk.
#
#   make-mutation-fixture.sh <fixture-name> <test-binary> <test-fn> <file> <old-b64> <new-b64>
#
# OLD/NEW are base64 (so multi-line snippets survive argv). Fixture lands at
# tests/fixtures/mutations/<fixture-name>.patch.
set -eu
cd "$(dirname "$0")/.."

NAME="${1:?fixture name}"
BIN="${2:?test binary}"
FN="${3:?test fn}"
FILE="${4:?source file}"
OLD=$(printf '%s' "${5:?old b64}" | base64 -d)
NEW=$(printf '%s' "${6:?new b64}" | base64 -d)
PATCH="tests/fixtures/mutations/${NAME}.patch"

# The target file must be otherwise-clean, or the captured diff would include
# unrelated edits (and reversing it would destroy them).
if ! git diff --quiet -- "${FILE}"; then
    echo "make-mutation-fixture: ${FILE} has uncommitted changes — commit them first"
    echo "  (a fixture patch must be a single hunk against a clean file)."
    exit 1
fi

# The anchor must identify ONE site: two matches is not a location.
python3 scripts/replace-snippet-in-file.py --occurrences=exactly-one \
    "${FILE}" "${OLD}" "${NEW}"

git diff -- "${FILE}" >"${PATCH}"

# A non-zero `cargo test` is NOT proof of redness: a mutation that breaks
# the BUILD, or a filter matching no test, exits non-zero too and would
# certify a vacuous fixture (round-4 fixed this in gate-selftest.sh; round-7
# found the generator that MINTS the fixtures still had it — R2 sibling).
set +e
cargo test -q --no-run --test "${BIN}" >/dev/null 2>&1
builds=$?
MUTANT_OUT=$(cargo test -q --test "${BIN}" "${FN}" 2>&1)
set -e
genuinely_red=0
if [ "${builds}" -ne 0 ]; then
    echo "${NAME}: the mutated tree does not COMPILE — the fixture would prove nothing"
elif printf '%s' "${MUTANT_OUT}" | grep -q 'test result: FAILED'; then
    genuinely_red=1
else
    printf '%s\n' "${MUTANT_OUT}" | tail -3
fi

# Restore by the INVERSE replace (safe: touches only our snippet).
python3 scripts/replace-snippet-in-file.py --occurrences=first \
    "${FILE}" "${NEW}" "${OLD}"

if ! git diff --quiet -- "${FILE}"; then
    echo "make-mutation-fixture: restore left ${FILE} dirty — inspect manually"
    exit 1
fi
if [ "${genuinely_red}" -eq 0 ]; then
    echo "${NAME}: no genuine test failure under the mutation (see above) —"
    echo "  the fixture would certify nothing; not written."
    rm -f "${PATCH}"
    exit 1
fi
echo "${NAME}: red under mutation (correct), restored clean"
