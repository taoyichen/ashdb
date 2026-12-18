#!/usr/bin/env python3
"""Decide whether a staged diff changes only item visibility.

THE PROOF.  Take the staged diff with zero context.  Strip visibility
prefixes from every removed and every added line.  The two multisets must be
equal: every added line must be some removed line with its visibility
changed, and nothing else may appear.  A single altered token anywhere else
breaks the equality, so a behaviour change cannot ride along.

Why the exemption this serves exists at all is in the header of
verification/scripts/assert-staged-diff-is-visibility-only.sh, which is this
program's only caller.

INPUT   argv[1] names the path being judged, and is used only in messages.
        The diff itself arrives on standard input and must be zero-context
        (`git diff --cached -U0`) output.  The caller takes that
        measurement and hands it over, so the diff judged here is the same
        one the caller already reported on; reading the index a second time
        would let it change in between.
OUTPUT  the verdict.  A pass goes to stdout, every refusal to stderr.
EXIT    0 = visibility-only.  1 = anything else, including a diff that moves
        no visibility at all -- the question is "has the exemption been
        earned", and an unearned exemption is a refusal, not a pass.
        2 = usage error.
"""

from __future__ import annotations

import re
import sys

# Visibility spellings Rust accepts, plus the attribute normally paired with
# widening an item for tests without advertising it.
VISIBILITY = re.compile(
    r"\b(?:pub\s*\(\s*(?:crate|super|self|in\s+[A-Za-z_][A-Za-z0-9_:]*)\s*\)|pub)\s+",
)
DOC_HIDDEN = re.compile(r"#\[doc\(hidden\)\]\s*")
EXPECTED_ARGUMENT_COUNT = 2  # the program name and the path being judged


def normalise(line: str) -> str:
    """Strip visibility prefixes and #[doc(hidden)], leaving the item itself."""
    return VISIBILITY.sub("", DOC_HIDDEN.sub("", line)).strip()


def split_diff(diff_text: str) -> tuple[list[str], list[str]]:
    """Return the removed and the added lines of a zero-context diff."""
    removed: list[str] = []
    added: list[str] = []
    for line in diff_text.splitlines():
        if line.startswith(("---", "+++")):
            continue
        if line.startswith("-"):
            removed.append(line[1:])
        elif line.startswith("+"):
            added.append(line[1:])
    return removed, added


def main() -> int:
    """Judge the diff on standard input against the path named on argv."""
    if len(sys.argv) != EXPECTED_ARGUMENT_COUNT:
        print(
            "usage: check-staged-diff-is-visibility-only.py <path>  (diff on stdin)",
            file=sys.stderr,
        )
        return 2
    target_path = sys.argv[1]
    removed, added = split_diff(sys.stdin.read())

    if not removed and not added:
        print(f"{target_path}: staged diff is empty", file=sys.stderr)
        return 1

    if sorted(map(normalise, removed)) != sorted(map(normalise, added)):
        print(f"{target_path}: staged diff is NOT visibility-only", file=sys.stderr)
        for line in removed:
            print(f"    -{line}", file=sys.stderr)
        for line in added:
            print(f"    +{line}", file=sys.stderr)
        return 1

    if removed == added:
        print(f"{target_path}: staged diff changes no visibility", file=sys.stderr)
        return 1

    print(f"{target_path}: visibility-only ({len(added)} line(s))")
    return 0


if __name__ == "__main__":
    sys.exit(main())
