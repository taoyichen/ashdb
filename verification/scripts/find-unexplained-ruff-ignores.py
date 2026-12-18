#!/usr/bin/env python3
"""Print the entries of a ruff `ignore = [...]` list that carry no reason.

An entry with no comment is an exemption nobody has to justify, which is how
a closed table (R1) decays into a spelling set.  .ruff.toml says so itself:
"Every entry carries the reason it cannot simply be fixed".  This is the
line that makes that sentence a checked fact.

The sibling program find-unexplained-allowances.py asks the same question of
TOML `key = "value"` allowances.  They stay separate because they parse
different shapes; sharing a name-and-a-role is what the cross-domain
duplication gate explicitly permits.

INPUT   argv[1] names the ruff configuration to read.
OUTPUT  one stripped line per unexplained entry; nothing when every entry is
        justified.
EXIT    0 after a successful read, whatever it found -- the caller decides
        what an empty result means.  2 on a usage error.
"""

from __future__ import annotations

import pathlib
import re
import sys

IGNORE_LIST_START = re.compile(r"^ignore = \[")
RULE_ENTRY = re.compile(r'^\s*"[A-Z]+[0-9]*"')
EXPECTED_ARGUMENT_COUNT = 2  # the program name and the file to read


def unexplained_entries(lines: list[str]) -> list[str]:
    """Return the ignore-list entries that no neighbouring comment explains."""
    inside = False
    unexplained = []
    for index, line in enumerate(lines):
        if IGNORE_LIST_START.match(line):
            inside = True
            continue
        if inside and line.startswith("]"):
            break
        if inside and RULE_ENTRY.match(line):
            # A reason counts whether it sits above the entry or trails it on
            # the same line -- both are how a person documents a table row,
            # and insisting on one spelling would reject `"D213",  # reason`,
            # which is the clearer form for a one-line justification.  (This
            # check rejected exactly that in .ruff.toml the first time it ran.)
            reason_above = index > 0 and lines[index - 1].strip().startswith("#")
            reason_trailing = "#" in line.split(",", 1)[-1]
            if not (reason_above or reason_trailing):
                unexplained.append(line.strip())
    return unexplained


def main() -> int:
    """Read the ruff configuration named on argv and print unexplained entries."""
    if len(sys.argv) != EXPECTED_ARGUMENT_COUNT:
        print("usage: find-unexplained-ruff-ignores.py <ruff-toml-file>", file=sys.stderr)
        return 2
    lines = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
    for entry in unexplained_entries(lines):
        print(entry)
    return 0


if __name__ == "__main__":
    sys.exit(main())
