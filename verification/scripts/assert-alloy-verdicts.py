#!/usr/bin/env python3
"""Decide an Alloy run from the analyzer's OWN structured receipt.

`alloy exec` exits 0 whether or not a counterexample was found, so the exit
code carries no verdict.  The verdict is in receipt.json: a command that was
satisfied has a `solution` entry containing `instances`; an unsatisfied one
has no solution at all.  This script reads that, never the human-readable
stdout -- deciding red/green by grepping a tool's prose is the failure mode
this repository has recorded twice (a `| grep -q` whose polarity was inverted,
and a positive control that matched clippy's own "does not resolve" warning
as a detection).

Closure, both directions, so a command cannot go missing unnoticed:

  * every `check`/`run` command written in the .als file must appear in the
    receipt (a command that never ran cannot be counted as passing), and
  * every command in the receipt must appear in the .als file (the receipt
    must not be from some other model), and
  * the command count must meet a declared minimum (an .als with its
    commands deleted must not pass by having nothing to disagree with).

Usage:
  assert-alloy-verdicts.py --model M.als --receipt r.json \
      --expect check=unsat --expect run=sat --minimum-commands 8
"""

import argparse
import json
import re
import sys
from pathlib import Path

COMMAND_PATTERN = re.compile(
    r"^\s*(check|run)\s+([A-Za-z_][A-Za-z0-9_]*)\b",
    re.MULTILINE,
)

# `check Name for 12 but 5 int` -- the declared scope and integer bitwidth.
SCOPE_PATTERN = re.compile(
    r"^\s*(?:check|run)\s+([A-Za-z_][A-Za-z0-9_]*)\s+for\s+(\d+)"
    r"(?:\s+but\s+(\d+)\s+int)?",
    re.MULTILINE,
)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--model", required=True)
    parser.add_argument("--receipt", required=True)
    parser.add_argument("--expect", action="append", default=[])
    parser.add_argument("--minimum-commands", type=int, required=True)
    arguments = parser.parse_args()

    expectations = {}
    for item in arguments.expect:
        kind, _, verdict = item.partition("=")
        if kind not in ("check", "run") or verdict not in ("sat", "unsat"):
            print(f"bad --expect {item!r}", file=sys.stderr)
            return 2
        expectations[kind] = verdict
    if not expectations:
        print("no --expect given", file=sys.stderr)
        return 2

    model_path = Path(arguments.model)
    receipt_path = Path(arguments.receipt)
    if not receipt_path.exists():
        print(
            f"FAIL: {receipt_path} does not exist -- alloy produced no receipt, "
            "so nothing was verified",
            file=sys.stderr,
        )
        return 1

    model_text = model_path.read_text()
    declared_scopes = {
        name: (int(overall), int(bitwidth) if bitwidth else None)
        for name, overall, bitwidth in SCOPE_PATTERN.findall(model_text)
    }
    declared = {}
    for kind, name in COMMAND_PATTERN.findall(model_text):
        if name in declared:
            print(
                f"FAIL: {model_path} declares command {name!r} twice; receipt "
                "keys are names, so the verdicts would be indistinguishable",
                file=sys.stderr,
            )
            return 1
        declared[name] = kind

    receipt = json.loads(receipt_path.read_text())
    commands = receipt.get("commands")
    if not isinstance(commands, dict):
        print(f"FAIL: {receipt_path} has no `commands` object", file=sys.stderr)
        return 1

    failures = []

    missing = sorted(set(declared) - set(commands))
    extra = sorted(set(commands) - set(declared))
    if missing:
        failures.append(f"declared but never ran: {', '.join(missing)}")
    if extra:
        failures.append(f"in receipt but not in the model: {', '.join(extra)}")

    if len(declared) < arguments.minimum_commands:
        failures.append(
            f"{model_path} declares {len(declared)} commands, "
            f"minimum is {arguments.minimum_commands}",
        )

    for name in sorted(set(declared) & set(commands)):
        kind = declared[name]
        if kind not in expectations:
            failures.append(f"{name}: `{kind}` commands are not expected in this model")
            continue
        # the session contract section 5: a parameter that claims to limit something
        # needs evidence it took effect.  A scope silently not applying is
        # exactly the `-depth` under BFS failure this campaign already hit,
        # so compare the scope Alloy RECORDED against the one declared.
        if name in declared_scopes:
            wanted_overall, wanted_bitwidth = declared_scopes[name]
            actual_overall = commands[name].get("overall")
            actual_bitwidth = commands[name].get("bitwidth")
            if actual_overall != wanted_overall:
                failures.append(
                    f"{name}: declared scope {wanted_overall}, Alloy recorded {actual_overall}",
                )
            if wanted_bitwidth is not None and actual_bitwidth != wanted_bitwidth:
                failures.append(
                    f"{name}: declared bitwidth {wanted_bitwidth}, "
                    f"Alloy recorded {actual_bitwidth}",
                )
        else:
            failures.append(
                f"{name}: no explicit `for <scope>` in {model_path.name}; "
                "an implicit scope cannot be verified to have applied",
            )
        solutions = commands[name].get("solution") or []
        satisfied = any(solution.get("instances") for solution in solutions)
        observed = "sat" if satisfied else "unsat"
        expected = expectations[kind]
        marker = "ok  " if observed == expected else "FAIL"
        print(f"  {marker} {kind:5s} {name:60s} expected {expected}, got {observed}")
        if observed != expected:
            failures.append(f"{name}: expected {expected}, got {observed}")

    if failures:
        print(f"\nFAIL ({model_path}):", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1

    print(f"  all {len(declared)} command(s) as expected  [{model_path}]")
    return 0


if __name__ == "__main__":
    sys.exit(main())
