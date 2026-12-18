#!/usr/bin/env bash
# Prove the linters are still configured at maximum strictness (R1).
#
# WHY THIS EXISTS.  Four config files declare "everything on, nothing
# excused".  Nothing stops an edit from quietly relaxing one, and a relaxed
# linter reports fewer findings -- which looks exactly like progress.  This
# is the same shape as every other idle-check this campaign has caught, so
# it gets the same treatment: the setting is a checked fact, not a claim.
#
# THE STRONGEST CHECK HERE is the shellcheck one.  The enabled optional
# checks are compared against `shellcheck --list-optional` -- the tool's own
# enumeration -- so a shellcheck release that ADDS an optional check turns
# this red until the new check is enabled and its findings dealt with.  New
# checks arrive switched ON.  That is not hypothetical: the hand-written
# list in the first draft of .shellcheckrc was already missing two of the
# eleven on the day it was written, and this comparison is what found it.
set -euo pipefail

REPOSITORY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "${REPOSITORY_ROOT}" || {
    echo "cannot cd to ${REPOSITORY_ROOT}" >&2
    exit 1
}

failures=0
fail() {
    printf 'LINT-STRICTNESS FAIL: %s\n' "$*" >&2
    failures=$((failures + 1))
}

require_line() {
    local file="$1" pattern="$2" description="$3"
    [[ -f "${file}" ]] || {
        fail "missing ${file}"
        return
    }
    grep -qE -- "${pattern}" "${file}" || fail "${file}: ${description}"
}

# --- 1. shellcheck ------------------------------------------------------
require_line .shellcheckrc '^severity=style$' 'severity must be style (the lowest threshold, i.e. no filter)'
require_line .shellcheckrc '^external-sources=true$' 'external-sources must be true, or sourced files go unchecked'
require_line .shellcheckrc '^source-path=SCRIPTDIR$' 'source-path must be SCRIPTDIR, or the verdict depends on CWD'

if grep -qE '^[[:space:]]*disable=' .shellcheckrc; then
    fail '.shellcheckrc carries a global disable -- suppressions belong at their site, with a reason'
fi

available_optional="$(shellcheck --list-optional | awk '/^name:/ { print $2 }' | sort)"
enabled_optional="$(awk -F= '/^enable=/ { print $2 }' .shellcheckrc | sort)"
if [[ "${available_optional}" != "${enabled_optional}" ]]; then
    missing="$(comm -23 <(printf '%s\n' "${available_optional}") <(printf '%s\n' "${enabled_optional}") | tr '\n' ' ')"
    unknown="$(comm -13 <(printf '%s\n' "${available_optional}") <(printf '%s\n' "${enabled_optional}") | tr '\n' ' ')"
    [[ -z "${missing}" ]] || fail ".shellcheckrc does not enable: ${missing}"
    [[ -z "${unknown}" ]] || fail ".shellcheckrc enables checks shellcheck does not offer: ${unknown}"
fi

# --- 2. ruff ------------------------------------------------------------
require_line .ruff.toml '^select = \["ALL"\]$' 'lint.select must be exactly ["ALL"]'

# --- 3. mypy ------------------------------------------------------------
require_line mypy.ini '^strict = True$' 'strict must be True'
require_line mypy.ini '^enable_error_code = .*ignore-without-code' 'ignore-without-code must be on, so no bare "# type: ignore" survives'

# --- 4. markdownlint ----------------------------------------------------
require_line .markdownlint-cli2.yaml '^  default: true$' 'default must be true (every rule, including future ones)'

# --- 4b. the checkers that reach file types no language linter reads -----
require_line .editorconfig '^root = true$' 'must be the root config, or files above it escape'
require_line .editorconfig '^insert_final_newline = true$' 'final-newline rule must apply to every file'
require_line .editorconfig '^trim_trailing_whitespace = true$' 'trailing-whitespace rule must apply to every file'
require_line .editorconfig '^charset = utf-8$' 'encoding must be pinned for every file'
require_line deny.toml '^multiple-versions = "deny"$' 'the zero-dependency tripwire must stay armed'
require_line deny.toml '^wildcards = "deny"$' 'wildcard dependency versions must stay denied'
require_line deny.toml '^unknown-registry = "deny"$' 'unknown registries must stay denied'

# Every typos allowance must say which word it protects and why: a spell
# checker whose dictionary is padded with unexplained entries stops being
# able to find real mistakes.
unexplained_typos="$(python3 verification/scripts/find-unexplained-allowances.py _typos.toml)"
if [[ -n "${unexplained_typos}" ]]; then
    fail "_typos.toml allowances with no reason:"
    printf '%s\n' "${unexplained_typos}" | sed 's/^/    /' >&2
fi

# --- 5. every excused rule must carry a reason --------------------------
# An entry with no comment above it is an exemption nobody has to justify,
# which is how a closed table becomes a spelling set.
unexplained="$(python3 verification/scripts/find-unexplained-ruff-ignores.py .ruff.toml)"
if [[ -n "${unexplained}" ]]; then
    fail "ruff ignore entries with no reason on the preceding line:"
    printf '%s\n' "${unexplained}" | sed 's/^/    /' >&2
fi

if [[ "${failures}" -ne 0 ]]; then
    printf 'LINT-STRICTNESS: %d violation(s)\n' "${failures}" >&2
    exit 1
fi
optional_count="$(printf '%s\n' "${enabled_optional}" | wc -l)"
optional_count="${optional_count// /}"
printf 'LINT-STRICTNESS PASS: shellcheck %s optional checks (all of them), ruff ALL, mypy strict, markdownlint default\n' \
    "${optional_count}"
