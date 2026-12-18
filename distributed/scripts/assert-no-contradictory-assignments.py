#!/usr/bin/env python3
r"""Structural gate: no TLA+ action may both assign a variable and freeze it.

`x' = expression /\ UNCHANGED << ... x ... >>` is not a type error and TLC
reports nothing: the conjunction is simply unsatisfiable unless the new
value happens to equal the old one, so the action silently loses reachable
behavior.  This class bit the campaign twice on 2026-08-17 (a blanket
UNCHANGED fixer disabled the enable path; the same fixer later re-created a
removed finalize guard in disguise), each time producing a smaller state
space that still looked green.

Exit 0 = clean, exit 1 = at least one contradictory action.
"""

import re
import sys
from pathlib import Path

# Comments must be stripped before ANY analysis: TLA+ prose is full of
# English possessives ("the plan's manifest") that look exactly like primed
# variables.  The first version of the assignment-side self-check reported
# fifteen such false positives on its first run -- a matcher that reads prose
# is a matcher that lies.
BLOCK_COMMENT = re.compile(r"\(\*.*?\*\)", re.DOTALL)
LINE_COMMENT = re.compile(r"\\\*[^\n]*")


def strip_comments(module_text: str) -> str:
    """Return the module text with block and line comments removed."""
    return LINE_COMMENT.sub("", BLOCK_COMMENT.sub("", module_text))


ACTION_SPLIT = re.compile(r"\n(?=[A-Za-z][A-Za-z0-9]*(?:\([^)]*\))? ==)")
# Both assignment shapes TLA+ uses: x' = e and x' \in S.  The gate also
# counts every primed occurrence and reports any it could not classify, so
# the assignment side has the same coverage self-check as the UNCHANGED side
# (review r5[7]: the first version claimed coverage it never verified).
ASSIGNMENT = re.compile(r"([a-zA-Z][a-zA-Z0-9]*)'\s*(?:=|\\in)")
PRIMED_OCCURRENCE = re.compile(r"\b([a-zA-Z][a-zA-Z0-9]*)'")
# Every UNCHANGED spelling TLA+ accepts: tuple form with or without spaces,
# and the bare single-variable form (already live in this repository).
UNCHANGED_ANY = re.compile(r"UNCHANGED\s*(?:<<(?P<tuple>[^>]*)>>|(?P<single>[A-Za-z][A-Za-z0-9]*))")
UNCHANGED_KEYWORD = re.compile(r"\bUNCHANGED\b")


def frozen_names_in(action_text: str) -> tuple[set[str], int]:
    """Return every variable frozen by ANY UnChanged in this action.

    Not just the first.  The second element is a count of matched keywords,
    so the caller can prove the matcher saw every occurrence.
    """
    frozen, matched = set(), 0
    for match in UNCHANGED_ANY.finditer(action_text):
        matched += 1
        if match.group("tuple") is not None:
            frozen |= {
                name.strip()
                for name in match.group("tuple").replace("\n", " ").split(",")
                if name.strip()
            }
        else:
            frozen.add(match.group("single"))
    return frozen, matched


def contradictions_in(
    module_text_with_comments: str,
) -> tuple[list[tuple[str, list[str]]], int]:
    """Return (findings, unmatched_keyword_count) for one module.

    Each finding is a pair: the action name and the sorted variable names
    that made it a finding.

    The second value is the gate's own coverage self-check: an UNCHANGED
    spelling this matcher does not understand must be reported rather than
    silently skipped (the spelling-set failure mode the repository's R5
    warns about, and exactly what review r4[3] found in the first version
    of this file).
    """
    module_text = strip_comments(module_text_with_comments)
    findings = []
    total_matched = 0
    for action_text in ACTION_SPLIT.split(module_text):
        action_name = action_text.strip().split("\n")[0].strip()
        frozen, matched = frozen_names_in(action_text)
        total_matched += matched
        if not frozen:
            continue
        assigned = set(ASSIGNMENT.findall(action_text))
        # Coverage self-check: a primed variable that is neither an
        # assignment we recognise nor mentioned inside an UNCHANGED tuple is
        # a shape this gate does not understand.
        primed = set(PRIMED_OCCURRENCE.findall(action_text))
        unclassified = primed - assigned - frozen
        if unclassified:
            findings.append(
                (action_name + " [unclassified primed variable(s)]", sorted(unclassified)),
            )
        overlap = sorted(assigned & frozen)
        if overlap:
            findings.append((action_name, overlap))
    unmatched = len(UNCHANGED_KEYWORD.findall(module_text)) - total_matched
    return findings, unmatched


def main(paths: list[str]) -> int:
    """Check every named module and return a process exit status."""
    failed = False
    for path in paths:
        findings, unmatched = contradictions_in(Path(path).read_text())
        for action_name, overlap in findings:
            failed = True
            print(
                f"{Path(path).name}: action {action_name} assigns and freezes {', '.join(overlap)}",
                file=sys.stderr,
            )
        if unmatched > 0:
            failed = True
            print(
                f"{Path(path).name}: {unmatched} UNCHANGED occurrence(s) this "
                f"gate could not parse -- extend the matcher instead of "
                f"letting them pass unchecked",
                file=sys.stderr,
            )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
