#!/usr/bin/env python3
"""Classify every vernacular command in a Rocq file, and name its proofs.

WHY (s1's finding, 2026-08-20, relayed by the supervisor).  `coqc` exiting
zero means the proofs were ACCEPTED.  It does not mean they were proved:
a file may declare axioms, and every theorem that rests on one is still
"accepted".  The gate that runs this domain's Rocq model reported "GREEN:
all proofs accepted", which is true and which a reader will read as
"proved".

The other half of that lesson is how NOT to fix it.  s1's own axiom check
matched proof names with `^(Theorem|Lemma|Example)` and therefore never
looked at three `Corollary` results -- one of which the ledger cited as
proved.  Adding `Corollary` to the pattern would have been the spelling-set
move: the next dialect keyword would arrive outside it just as silently.

So the keyword set here is CLOSED, and closure is enforced in the only
direction that fails safe: a vernacular command this script cannot
classify is a REFUSAL, not a skip.  Widening the set is then a deliberate,
reviewable act, and forgetting to widen it cannot pass silently.

WHAT GOES RED IF THIS IS IDLING: selftest-rocq-axiom-freedom.sh injects an
`Axiom`, an `Admitted`, and an invented vernacular keyword, and requires a
distinct refusal for each -- alongside a positive control on the unmodified
file, because three refusals prove nothing about a script that refuses
everything.
"""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass, field
from pathlib import Path

# Commands that open a proof.  These are the names Print Assumptions must
# later be asked about.
PROOF_OPENERS = frozenset(
    {
        "Corollary",
        "Example",
        "Fact",
        "Lemma",
        "Proposition",
        "Property",
        "Remark",
        "Theorem",
    },
)

# Commands that are always a finding, wherever they appear: each one either
# introduces an assumption the proofs may rest on, or abandons a proof while
# leaving the file compilable.
FORBIDDEN_ANYWHERE = frozenset(
    {
        "Abort",
        "Admitted",
        "Axiom",
        "Axioms",
        "Conjecture",
        "Parameter",
        "Parameters",
    },
)

# Assumptions that are legitimate INSIDE a Section and a finding outside it.
# Inside, `End` discharges them: the theorems become universally quantified
# over them and Print Assumptions reports a closed context.  Outside, they
# are global axioms wearing a different word.
SECTION_LOCAL_ASSUMPTIONS = frozenset(
    {
        "Context",
        "Hypotheses",
        "Hypothesis",
        "Variable",
        "Variables",
    },
)

STRUCTURAL = frozenset(
    {
        "Arguments",
        "Close",
        "End",
        "Export",
        "From",
        "Global",
        "Hint",
        "Import",
        "Local",
        "Notation",
        "Open",
        "Require",
        "Reserved",
        "Scope",
        "Section",
        "Set",
        "Unset",
    },
)

DEFINITIONAL = frozenset(
    {
        "Class",
        "CoFixpoint",
        "CoInductive",
        "Definition",
        "Fixpoint",
        "Inductive",
        "Instance",
        "Let",
        "Record",
        "Structure",
    },
)

PROOF_BODY = frozenset({"Defined", "Proof", "Qed"})

KNOWN = (
    PROOF_OPENERS
    | FORBIDDEN_ANYWHERE
    | SECTION_LOCAL_ASSUMPTIONS
    | STRUCTURAL
    | DEFINITIONAL
    | PROOF_BODY
)

KEYWORD = re.compile(r"^\s*([A-Z][A-Za-z]*)\b")
PROOF_NAME = re.compile(r"^\s*[A-Z][A-Za-z]*\s+([A-Za-z_][A-Za-z0-9_']*)")


def strip_comments(text: str) -> str:
    """Remove Rocq's nestable (* ... *) comments, preserving line structure."""
    output: list[str] = []
    depth = 0
    index = 0
    while index < len(text):
        if text.startswith("(*", index):
            depth += 1
            index += 2
        elif text.startswith("*)", index) and depth > 0:
            depth -= 1
            index += 2
        else:
            character = text[index]
            output.append(character if depth == 0 or character == "\n" else " ")
            index += 1
    return "".join(output)


def iterate_commands(text: str) -> list[tuple[int, str]]:
    """Yield (line number, line) for every line that BEGINS a command.

    Tactic scripts inside a proof are not vernacular, so classifying every
    line would invent findings.  A command ends at a period that ends a
    line; whatever follows starts the next one.
    """
    commands: list[tuple[int, str]] = []
    at_command_start = True
    for number, line in enumerate(text.splitlines(), start=1):
        stripped = line.strip()
        if at_command_start and stripped:
            commands.append((number, line))
        if stripped.endswith("."):
            at_command_start = True
        elif stripped:
            at_command_start = False
    return commands


def finding_for(name: str, number: int, keyword: str, section_depth: int) -> str | None:
    """Return the reason this keyword stops the gate, or None if it is fine."""
    if keyword not in KNOWN:
        return (
            f"{name}:{number}: unclassifiable vernacular {keyword!r}. Widen the "
            "closed set in this script deliberately, or fix the file."
        )
    if keyword in FORBIDDEN_ANYWHERE:
        return f"{name}:{number}: {keyword} makes the proofs conditional"
    if keyword in SECTION_LOCAL_ASSUMPTIONS and section_depth == 0:
        return f"{name}:{number}: {keyword} outside any Section is a global assumption"
    return None


def continue_proof(name: str, number: int, keyword: str, findings: list[str]) -> bool:
    """Handle a command seen inside a proof; return whether the proof is still open."""
    if keyword in {"Qed", "Defined"}:
        return False
    if keyword in FORBIDDEN_ANYWHERE:
        findings.append(f"{name}:{number}: {keyword} inside a proof")
        return False
    return True


def open_proof(name: str, number: int, keyword: str, line: str, collected: list[str]) -> str | None:
    """Record the name of a proof being opened, or say why it cannot be read."""
    named = PROOF_NAME.match(line)
    if named is None:
        return f"{name}:{number}: {keyword} without a readable name"
    collected.append(named.group(1))
    return None


@dataclass
class Classification:
    """What one file's scan has accumulated so far."""

    name: str
    proofs: list[str] = field(default_factory=list)
    findings: list[str] = field(default_factory=list)


def advance(
    state: Classification,
    number: int,
    line: str,
    keyword: str,
    section_depth: int,
) -> tuple[int, bool]:
    """Handle one command seen OUTSIDE a proof; return (section depth, proof open)."""
    finding = finding_for(state.name, number, keyword, section_depth)
    if finding is not None:
        state.findings.append(finding)
        return section_depth, False
    if keyword == "Section":
        return section_depth + 1, False
    if keyword == "End":
        return max(0, section_depth - 1), False
    if keyword in PROOF_OPENERS:
        unnamed = open_proof(state.name, number, keyword, line, state.proofs)
        if unnamed is not None:
            state.findings.append(unnamed)
        return section_depth, True
    return section_depth, False


def classify(path: Path) -> tuple[list[str], list[str]]:
    """Return (proof names, findings) for one Rocq file."""
    text = strip_comments(path.read_text(encoding="utf-8"))
    state = Classification(name=path.name)
    proofs = state.proofs
    findings = state.findings
    section_depth = 0
    in_proof = False
    for number, line in iterate_commands(text):
        match = KEYWORD.match(line)
        if match is None:
            if not in_proof:
                findings.append(f"{path.name}:{number}: cannot classify: {line.strip()[:70]}")
            continue
        keyword = match.group(1)
        if in_proof:
            in_proof = continue_proof(path.name, number, keyword, findings)
            continue
        section_depth, in_proof = advance(state, number, line, keyword, section_depth)
    if in_proof:
        findings.append(f"{path.name}: a proof was still open at end of file")
    if not proofs and not findings:
        findings.append(f"{path.name}: no proofs found -- this check would have nothing to check")
    return proofs, findings


def main() -> int:
    """Print one proof name per line, or the findings that stop the gate."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path)
    arguments = parser.parse_args()
    proofs, findings = classify(arguments.file)
    for finding in findings:
        print(f"FINDING  {finding}", file=sys.stderr)
    if findings:
        return 1
    for proof in proofs:
        print(proof)
    return 0


if __name__ == "__main__":
    sys.exit(main())
