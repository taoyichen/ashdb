#!/usr/bin/env python3
"""Reconcile every lint suppression against its justification file.

Reads the repository's file list on standard input, exactly as
count-lint-suppressions.py does and for the same reason: neither program
runs anything, so ruff's S603 has nothing to fire on and neither needs the
suppression that a no-suppression policy forbids.

Exits 0 with a one-line summary when every suppression has a justification
of the required weight and every justification still has a suppression to
justify.  Exits 1 with one line per finding otherwise.

A justification lives at suppressions/<domain>/<name>.md and binds itself to
one site with a marker line:

    <!-- suppression-site: <repository-relative path> | <rule> -->

The binding is a marker rather than a filename convention because a filename
cannot survive a rename of the code it describes without silently becoming
an orphan, and an orphan that still looks attached is the failure this whole
mechanism exists to prevent.
"""

from __future__ import annotations

import argparse
import importlib.util
import pathlib
import re
import sys
import unicodedata

_SPEC = importlib.util.spec_from_file_location(
    "count_lint_suppressions",
    pathlib.Path(__file__).resolve().parent / "count-lint-suppressions.py",
)
if _SPEC is None or _SPEC.loader is None:
    message = "cannot load count-lint-suppressions.py"
    raise ImportError(message)
_COUNTER = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_COUNTER)

SITE_MARKER = re.compile(
    r"<!--\s*suppression-site:\s*(?P<path>[^|]+?)\s*\|\s*(?P<rule>[^>]+?)\s*-->",
)
# Headings are written in Chinese because the justification is, and the
# fullwidth colon is spelled by codepoint so that ruff's ambiguous-character
# rule has nothing to object to -- the alternative was a suppression.
ROUND_HEADING = re.compile(
    "^###\\s*第\\s*(?P<number>\\d+)\\s*轮\\s*[—-]+\\s*视角[\uff1a:]\\s*(?P<lens>.+?)\\s*$",
    re.MULTILINE,
)
SUPPRESSIONS_ROOT = pathlib.Path("suppressions")


def count_chinese(text: str) -> int:
    """Count CJK ideographs, ignoring punctuation, Latin prose and code."""
    return sum(
        1 for character in text if "CJK UNIFIED IDEOGRAPH" in unicodedata.name(character, "")
    )


def find_weight_findings(
    document: pathlib.Path,
    text: str,
    characters: int,
    rounds: int,
) -> list[str]:
    """Report every way this justification falls short of the required price."""
    findings = []
    written = count_chinese(text)
    if written < characters:
        findings.append(f"{document}: {written} Chinese characters, {characters} required")
    recorded = ROUND_HEADING.findall(text)
    numbers = sorted(int(number) for number, _lens in recorded)
    lenses = {lens.strip() for _number, lens in recorded}
    if numbers != list(range(1, rounds + 1)):
        findings.append(f"{document}: rounds {numbers or 'none'} recorded, 1..{rounds} required")
    elif len(lenses) != rounds:
        findings.append(
            f"{document}: {len(lenses)} distinct reviewer perspectives across {rounds} "
            "rounds -- repeating a lens is not another round",
        )
    return findings


def main() -> int:
    """Reconcile suppressions against justifications; return a process status."""
    parser = argparse.ArgumentParser(
        description="Check every suppression against suppressions/, reading paths on stdin.",
    )
    parser.add_argument("--required-characters", type=int, required=True)
    parser.add_argument("--required-rounds", type=int, required=True)
    arguments = parser.parse_args()

    paths = _COUNTER.script_paths(sys.stdin.read())
    if not paths:
        message = "no file list on standard input -- pipe `git ls-files` in"
        raise SystemExit(message)
    sites = {(site.path, site.rule) for site in _COUNTER.iter_sites(paths)}

    findings: list[str] = []
    justified: dict[tuple[str, str], pathlib.Path] = {}
    for document in sorted(SUPPRESSIONS_ROOT.glob("*/*.md")):
        text = document.read_text(encoding="utf-8")
        marker = SITE_MARKER.search(text)
        if marker is None:
            findings.append(f"{document}: no suppression-site marker, so it binds to nothing")
            continue
        justified[marker.group("path"), marker.group("rule")] = document
        findings.extend(
            find_weight_findings(
                document,
                text,
                arguments.required_characters,
                arguments.required_rounds,
            ),
        )

    findings.extend(
        f"{path}: suppresses {rule} with no justification under suppressions/"
        for path, rule in sorted(sites - justified.keys())
    )
    findings.extend(
        f"{justified[key]}: justifies {key[1]} at {key[0]}, which suppresses nothing now "
        "-- delete it, the code was fixed"
        for key in sorted(justified.keys() - sites)
    )

    if findings:
        for finding in findings:
            print(f"SUPPRESSION FAIL: {finding}", file=sys.stderr)
        return 1
    print(
        f"SUPPRESSION PASS: {len(sites)} suppression(s), each justified at "
        f"{arguments.required_characters}+ Chinese characters over "
        f"{arguments.required_rounds} adversarial rounds",
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
