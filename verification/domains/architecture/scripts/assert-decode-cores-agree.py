#!/usr/bin/env python3
"""Every registered LEB128 decode site must decide identically.

Finding CH-2: chronicle carries a second implementation of the engine's
varint decoder because it has to hash each byte as it reads it.  The two
overflow guards are word-for-word the same, which is precisely the state in
which a copy is most dangerous -- it looks shared, and nothing reddens when
it stops being.  This is the check that makes them unable to drift.

WHAT IS COMPARED.  Not the function bodies: those legitimately differ in
where a byte comes from.  The DECISION CORE -- the four expressions that
together decide which byte strings are accepted and what value they denote
-- is held ONCE, here, in CORE_TEMPLATES, and every registered site must
contain exactly it, spelled with that site's own variable names.  Drift is
then not something this checker detects after the fact; it is something a
site cannot do while staying registered.

A NOTE ON HOW THIS WAS FIRST WRITTEN, because the repository's rule is that
a check added to a check must answer "what reddens when it spins".  The
first version canonicalised each site's core and then compared the sites to
each other.  Those comparisons could never fail: canonicalising maps every
site to the SAME literal text, so the comparison loop was dead code
decorating an occurrence check that was doing all the work.  The dead half
is gone rather than kept for reassurance.

WHY EXACTLY-ONE-OCCURRENCE IS THE PARSE.  Each core expression must appear
EXACTLY once in its file.  That is what makes this fail closed without
needing an AST: zero occurrences means the rule was rewritten or the
declared variable names are stale, and two occurrences mean the file grew a
second decoder that the table does not know about.  Both are failures, not
"the pattern moved".

WHAT THIS DOES NOT PROVE is that the table is COMPLETE; the table says so
itself, and says why (any search for "code shaped like a decode loop" is a
spelling set, and R5 is explicit that those cannot be completed).
"""

import argparse
import sys
from pathlib import Path
from typing import NoReturn

# A rule with one implementation site is not a rule with a drift problem;
# it is just a function.  Below two rows this checker is describing a
# non-problem and says so instead of passing vacuously.
MINIMUM_SITES = 2
REGISTRY_FIELDS_PER_ROW = 5

# The decision core, as templates over the three canonical names.  This is
# the closed set: the rule IS these four expressions, and a site that has
# lost any one of them is not implementing the same rule.
CORE_TEMPLATES = {
    "overflow guard": "if {shift} > 63 || ({shift} == 63 && ({byte} & 0x7f) > 1) {{",
    "accumulate": "{value} |= u64::from({byte} & 0x7f) << {shift};",
    "continuation test": "if {byte} & 0x80 == 0 {{",
    "shift step": "{shift} += 7;",
}
CANONICAL = {"value": "VALUE", "byte": "BYTE", "shift": "SHIFT"}


def die(message: str) -> NoReturn:
    """Refuse the run, naming what did not line up."""
    print(f"assert-decode-cores-agree: {message}", file=sys.stderr)
    sys.exit(1)


def registry_rows(registry_path: Path) -> list[tuple[str, dict[str, str]]]:
    """Parse the registry into (source-path, {role: variable-name}) rows."""
    if not registry_path.exists():
        die(f"{registry_path} is absent")
    rows = []
    for number, raw_line in enumerate(registry_path.read_text().splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fields = [field.strip() for field in line.split("|")]
        if len(fields) != REGISTRY_FIELDS_PER_ROW:
            die(
                f"{registry_path}:{number}: expected {REGISTRY_FIELDS_PER_ROW} "
                f"`|`-separated fields, got {len(fields)}",
            )
        source, value, byte, shift, reason = fields
        if not reason.startswith("reason:") or not reason[len("reason:") :].strip():
            die(f"{registry_path}:{number}: row without a reason")
        rows.append((source, {"value": value, "byte": byte, "shift": shift}))
    if len(rows) < MINIMUM_SITES:
        die(
            f"{registry_path}: {len(rows)} site(s) -- below {MINIMUM_SITES} there is "
            "no second implementation to drift, so this check would pass by "
            "describing a problem that is not there",
        )
    return rows


def assert_site_carries_the_rule(
    repository_root: Path,
    source: str,
    names: dict[str, str],
) -> None:
    """Require the site to contain each core expression exactly once."""
    path = repository_root / source
    if not path.exists():
        die(f"{source} is absent")
    text = path.read_text()
    for role, template in CORE_TEMPLATES.items():
        expression = template.format(**names)
        occurrences = text.count(expression)
        if occurrences != 1:
            die(
                f"{source}: the {role} of the decode rule occurs {occurrences} times, "
                f"expected exactly 1.\n"
                f"  looked for: {expression}\n"
                "  0 means the rule was rewritten or this row's variable names are "
                "stale; more than 1 means this file grew a second decoder the "
                "registry does not know about.  Either way the table is no longer "
                "describing the code.",
            )


def main() -> int:
    """Reconcile every registered decode site against every other."""
    parser = argparse.ArgumentParser()
    parser.add_argument("--registry", required=True)
    parser.add_argument("--repository-root", required=True)
    arguments = parser.parse_args()

    repository_root = Path(arguments.repository_root).resolve()
    rows = registry_rows(Path(arguments.registry))

    for source, names in rows:
        assert_site_carries_the_rule(repository_root, source, names)

    print(f"  {len(rows)} registered decode site(s) carry the one decision core:")
    for source, _names in rows:
        print(f"    {source}")
    for role, template in CORE_TEMPLATES.items():
        print(f"    {role}: {template.format(**CANONICAL)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
