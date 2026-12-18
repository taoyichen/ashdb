#!/usr/bin/env python3
"""Count clippy findings per source file, from cargo's JSON diagnostic stream.

Read by verification/scripts/assert-clippy-findings-only-decrease.sh, whose
header explains why the stream is JSON and why it is produced into a private
target directory.

THE UNIT IS ONE FINDING AT ONE SITE.  --all-targets compiles a file into the
library, the binaries and the test harness, and JSON reports the same warning
once per target -- 619 occurrences for 279 findings here.  Keying on (file,
line, column, lint, text) collapses those, and it is also what the pins have
always meant.  Measured against the format this replaces: identical, 279
across the same 15 .rs files.

Diagnostics whose primary span is not a .rs file are dropped, which is the
same exclusion the previous parse made by matching only paths ending in .rs.
Today that is 3 findings clippy attributes to clippy.toml itself --
disallowed_methods pointing at its own configuration rather than at the call
site, which no per-file pin can act on.

THREE NUMBERS, NOT ONE.  The caller's anti-vacuity check needs a count taken
BEFORE each narrowing step, or it cannot tell "nothing was there" from "the
step that narrows dropped everything".  Measured the hard way: the first
version derived its total AFTER the .rs filter, so breaking that filter took
the total to zero too and the check read a clean repository.  Both sides
failed for one reason, and from either side alone it looked like success --
the same shape as the import guard in the supervision log 3w.

INPUT   argv[1] names the file holding cargo's JSON diagnostic stream.
OUTPUT  "RAW <n>", "RUST <n>", "TOTAL <n>", then one "<count> <file>" line
        per source file, sorted by file name.
EXIT    0 once the stream has been read, whatever it contained.  Deciding
        that a count is too low is the caller's job, not this program's.
"""

from __future__ import annotations

import json
import pathlib
import sys
from collections import Counter
from typing import NamedTuple

DIAGNOSTIC_LEVELS = frozenset({"warning", "error"})
EXPECTED_ARGUMENT_COUNT = 2  # the program name and the diagnostic stream


class FindingSite(NamedTuple):
    """One finding at one source location -- the unit the pins have always meant."""

    file_name: str
    line: int
    column: int
    lint: str | None
    text: str | None


class DiagnosticCounts(NamedTuple):
    """The three counts, one per narrowing step, so a broken step is visible."""

    raw: int
    rust: int
    sites: set[FindingSite]


def parse_diagnostics(stream_path: pathlib.Path) -> DiagnosticCounts:
    """Count diagnostics before the .rs filter, after it, and after de-duplication."""
    raw = 0
    rust = 0
    sites: set[FindingSite] = set()
    with stream_path.open(encoding="utf-8") as stream:
        for raw_line in stream:
            line = raw_line.strip()
            if not line.startswith("{"):
                continue
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            if record.get("reason") != "compiler-message":
                continue
            message = record.get("message") or {}
            if message.get("level") not in DIAGNOSTIC_LEVELS:
                continue
            primary = [span for span in message.get("spans") or [] if span.get("is_primary")]
            if not primary:
                continue
            raw += 1
            span = primary[0]
            name = span["file_name"]
            if not name.endswith(".rs"):
                continue
            rust += 1
            sites.add(
                FindingSite(
                    name,
                    span["line_start"],
                    span["column_start"],
                    (message.get("code") or {}).get("code"),
                    message.get("message"),
                ),
            )
    return DiagnosticCounts(raw, rust, sites)


def main() -> int:
    """Print the three counts and the per-file attribution, in one pass."""
    if len(sys.argv) != EXPECTED_ARGUMENT_COUNT:
        print("usage: count-clippy-findings.py <json-diagnostic-stream>", file=sys.stderr)
        return 2
    counts = parse_diagnostics(pathlib.Path(sys.argv[1]))
    per_file: Counter[str] = Counter(site.file_name for site in counts.sites)
    print(f"RAW {counts.raw}")
    print(f"RUST {counts.rust}")
    print(f"TOTAL {len(counts.sites)}")
    for name, count in sorted(per_file.items()):
        print(f"{count} {name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
