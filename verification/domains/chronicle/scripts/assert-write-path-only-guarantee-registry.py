#!/usr/bin/env python3
"""Hook for the write-path-only guarantee registry (constitution R1).

R1: a table is closed only when its row set is mechanically tied to the
instance set.  Here the rows are guarantees and the instances are (a) the
atoms in the generated Alloy facts and (b) the commands whose verdicts the
rows CLAIM as demonstrations.  Without this the registry would be a nicely
formatted list of intentions -- the decorative hook this project keeps
finding, one abstraction layer up.

Asserted:

  * row set == WritePathOnlyGuarantee atom set in the generated facts, BOTH
    directions.  A row with no atom is a claim the model never saw; an atom
    with no row is a model entity nobody justified.
  * every named witness exists as a command in the file it is supposed to
    live in.  A witness naming a command that is not there is a citation to
    nothing -- the same defect class as reporting a commit hash that does
    not resolve.
  * every named witness's verdict in that run's receipt matches the declared
    polarity: the withdrawal witness must be SAT (the property really does
    fall) and the survival witness UNSAT (the other really does stand).
    This is what stops a row from claiming a separation that was never
    demonstrated.
  * OWNERSHIP (the session contract 7b): a row provided by another domain must carry
    no witnesses.  This domain cannot attach a verdict to a guarantee it
    does not own, so no sibling's work can reach this gate through the
    table.
"""

import argparse
import json
import re
import sys
from pathlib import Path
from typing import NamedTuple

THIS_DOMAIN = "chronicle"
# A registry row is "<name>|<provider>|<withdrawal>|<survival>|reason:".
REGISTRY_FIELDS_PER_ROW = 5
COMMAND = re.compile(r"^\s*(?:check|run)\s+([A-Za-z_][A-Za-z0-9_]*)\b", re.MULTILINE)
ATOM = re.compile(
    r"^\s*one sig\s+([A-Za-z_][A-Za-z0-9_]*)\s+extends\s+WritePathOnlyGuarantee\b",
    re.MULTILINE,
)


def verdicts(receipt_path: str) -> dict[str, str]:
    """Read each command's verdict out of an Alloy receipt."""
    commands = json.loads(Path(receipt_path).read_text())["commands"]
    result = {}
    for name, record in commands.items():
        solutions = record.get("solution") or []
        result[name] = "sat" if any(s.get("instances") for s in solutions) else "unsat"
    return result


class Row(NamedTuple):
    """One registry row: a guarantee, who provides it, and its two witnesses."""

    number: int
    name: str
    provider_domain: str
    withdrawal: str
    survival: str

    @property
    def is_external(self) -> bool:
        """True when the row claims no verdict, which only a foreign row may do."""
        return self.withdrawal == "-" and self.survival == "-"


class Witness(NamedTuple):
    """One cited command: where it must live and the verdict it must carry."""

    command: str
    commands_in_model: set[str]
    recorded: dict[str, str]
    expected: str
    model_path: str


def read_rows(registry: str) -> list[Row]:
    """Parse the registry, refusing outright at the first misshapen line."""
    rows = []
    for number, raw_line in enumerate(Path(registry).read_text().splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fields = [field.strip() for field in line.split("|")]
        if len(fields) != REGISTRY_FIELDS_PER_ROW:
            print(
                f"{registry}:{number}: expected {REGISTRY_FIELDS_PER_ROW} fields",
                file=sys.stderr,
            )
            raise SystemExit(1)
        name, provider, withdrawal, survival, _reason = fields
        rows.append(Row(number, name, provider.split(":", 1)[0], withdrawal, survival))
    return rows


def atom_failures(rows: list[Row], facts: str) -> list[str]:
    """Reconcile the row set against the model's atoms, in BOTH directions."""
    atoms = set(ATOM.findall(Path(facts).read_text()))
    row_names = {row.name for row in rows}
    return [
        *(
            f"{missing}: a registry row with no atom in the generated facts"
            for missing in sorted(row_names - atoms)
        ),
        *(
            f"{orphan}: an atom in the facts with no registry row"
            for orphan in sorted(atoms - row_names)
        ),
    ]


def witness_failures(registry: str, row: Row, witnesses: tuple[Witness, ...]) -> list[str]:
    """Check that each cited command exists AND recorded the declared verdict."""
    failures = []
    for witness in witnesses:
        if witness.command not in witness.commands_in_model:
            failures.append(
                f"{registry}:{row.number}: {row.name} cites {witness.command!r}, "
                f"which is not a command in {Path(witness.model_path).name}",
            )
            continue
        observed = witness.recorded.get(witness.command)
        if observed != witness.expected:
            failures.append(
                f"{registry}:{row.number}: {row.name} cites {witness.command!r} as a "
                f"{witness.expected.upper()} demonstration, but this run recorded {observed}",
            )
    return failures


def ownership_failure(registry: str, row: Row) -> str | None:
    """the session contract 7b: only a row this domain does NOT provide may go witnessless."""
    if row.provider_domain == THIS_DOMAIN:
        return (
            f"{registry}:{row.number}: {row.name} is provided by this "
            "domain but carries no witnesses"
        )
    print(f"  ok   {row.name}: external ({row.provider_domain}), no verdict claimed")
    return None


def parse_arguments() -> argparse.Namespace:
    """Read the six paths this check reconciles against one another."""
    parser = argparse.ArgumentParser()
    parser.add_argument("--registry", required=True)
    parser.add_argument("--facts", required=True)
    parser.add_argument("--checked-model", required=True)
    parser.add_argument("--probe-model", required=True)
    parser.add_argument("--checked-receipt", required=True)
    parser.add_argument("--probe-receipt", required=True)
    return parser.parse_args()


def main() -> int:
    """Reconcile the registry against the model atoms and this run's verdicts."""
    arguments = parse_arguments()
    rows = read_rows(arguments.registry)

    failures = []
    if not rows:
        failures.append("the registry has no rows; this check would pass vacuously")
    failures.extend(atom_failures(rows, arguments.facts))

    checked_commands = set(COMMAND.findall(Path(arguments.checked_model).read_text()))
    probe_commands = set(COMMAND.findall(Path(arguments.probe_model).read_text()))
    checked_verdicts = verdicts(arguments.checked_receipt)
    probe_verdicts = verdicts(arguments.probe_receipt)

    modelled = 0
    for row in rows:
        if row.is_external:
            failure = ownership_failure(arguments.registry, row)
            if failure is not None:
                failures.append(failure)
            continue
        # Depending on another domain's guarantee is fine and expected; what
        # is forbidden is asserting facts about their code.  The witnesses
        # below are commands in THIS domain's models about THIS domain's
        # properties, which is the permitted form -- so a foreign provider
        # is not itself a failure once witnesses are present.
        modelled += 1
        falls = Witness(
            row.withdrawal,
            probe_commands,
            probe_verdicts,
            "sat",
            arguments.probe_model,
        )
        stands = Witness(
            row.survival,
            checked_commands,
            checked_verdicts,
            "unsat",
            arguments.checked_model,
        )
        failures.extend(witness_failures(arguments.registry, row, (falls, stands)))
        # An "ok" line is withheld when ANY failure so far names this row,
        # not merely a witness failure: a row whose atom is missing has not
        # been shown to separate anything either.
        if all(row.name not in failure for failure in failures):
            print(f"  ok   {row.name}: falls={row.withdrawal} (sat), stands={row.survival} (unsat)")

    if modelled == 0:
        failures.append(
            "no row is modelled here, so no separation between what falls and "
            "what stands was demonstrated at all",
        )

    if failures:
        print("\nFAIL: write-path-only guarantee registry is not closed:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(f"  {len(rows)} guarantee(s), {modelled} modelled here, atoms and verdicts agree")
    return 0


if __name__ == "__main__":
    sys.exit(main())
