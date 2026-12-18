#!/usr/bin/env python3
"""Print TOML allowance entries that carry no reason.

An allowance is a `key = "value"` line.  A reason is a comment on the line
above or trailing the line itself -- both are how a person documents a table
row, and demanding one spelling would reject the clearer form.
"""

from __future__ import annotations

import pathlib
import re
import sys

ALLOWANCE = re.compile(r'^[A-Za-z_][A-Za-z0-9_]* = "')
EXPECTED_ARGUMENT_COUNT = 2  # the program name and the file to read


def main() -> int:
    """Read the file named on argv and print unexplained allowance lines."""
    if len(sys.argv) != EXPECTED_ARGUMENT_COUNT:
        print("usage: find-unexplained-allowances.py <toml-file>", file=sys.stderr)
        return 2
    lines = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8").splitlines()
    for index, line in enumerate(lines):
        if not ALLOWANCE.match(line):
            continue
        reason_above = index > 0 and lines[index - 1].lstrip().startswith("#")
        reason_trailing = "#" in line.split("=", 1)[1]
        if not (reason_above or reason_trailing):
            print(line.strip())
    return 0


if __name__ == "__main__":
    sys.exit(main())
