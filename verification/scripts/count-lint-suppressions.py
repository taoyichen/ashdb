#!/usr/bin/env python3
r"""THE DEFINITION of lint-exceptions.txt's first three columns, and of a site.

Run with no arguments it prints "<domain> <shellcheck> <noqa> <type-ignore>"
for every domain carrying a suppression, so the register is written by a
command rather than by anyone's shell pipeline.  Run with --sites it prints
"<path>\t<rule>\t<line>" for each individual suppression, which is what the
justification auditor reconciles against suppressions/.

Both outputs come from one traversal.  Totals that could disagree with the
sites they summarise would be a second definition of the same number, and
this file exists because the repository had one of those already.

Why it exists at all: a `git ls-files ... | xargs grep -c ... | awk` chain
reported pipeline as 0/0/0 while the domain actually carried several
directives.  A false zero in the one file whose purpose is to be a watched
number is the worst possible place for a broken instrument.
"""

from __future__ import annotations

import argparse
import collections
import importlib.util
import io
import pathlib
import re
import sys
import tokenize
from typing import TYPE_CHECKING, NamedTuple

if TYPE_CHECKING:
    from collections.abc import Iterator

_SPEC = importlib.util.spec_from_file_location(
    "resolve_ownership",
    pathlib.Path(__file__).resolve().parent / "resolve-ownership.py",
)
if _SPEC is None or _SPEC.loader is None:
    message = "cannot load resolve-ownership.py"
    raise ImportError(message)
_RESOLVER = importlib.util.module_from_spec(_SPEC)
_SPEC.loader.exec_module(_RESOLVER)

# This program runs NOTHING.  It reads the file list on standard input and
# is otherwise a pure function of the bytes it is given.
#
# That is not tidiness, it is the suppression policy applied to its own
# enforcer.  Ruff's S603 fires on any subprocess call and has no code-level
# answer: a program that must run `git ls-files` can only silence it.  Under
# a policy that permits no suppression, the way out is to stop being a
# program that runs git.  The caller already has a shell and already has
# git; piping the list in costs one pipe and buys a counter that can be
# tested on a list of paths with no repository at all.

# A suppression is a DIRECTIVE, not a mention of one.  Counting by text made
# this script count its own docstring: the paragraph above names the forms it
# looks for, and each was scored as a suppression in the pipeline domain.
#
# Python is tokenised, so a form written inside a string or a docstring is a
# STRING token and is not a comment at all.  Shell has no tokeniser to hand,
# but shellcheck honours a directive only when it begins its own comment
# line, so line position is the parse fact that stands in for one -- prose
# about the mechanism is written mid-sentence and does not match.
SHELL_DIRECTIVE = re.compile(r"^\s*#\s*shellcheck\s+disable=")
COMMENT_PATTERNS = {
    "shellcheck": re.compile(r"^#\s*shellcheck\s+disable="),
    "noqa": re.compile(r"^#\s*(?:ruff:\s*)?noqa\b"),
    "type-ignore": re.compile(r"^#\s*type:\s*ignore"),
}


class Site(NamedTuple):
    """One suppression, where it is and what it silences."""

    path: str
    rule: str
    line: int


def script_paths(listing: str) -> list[str]:
    """Keep the shell and Python files out of a newline-separated file list."""
    return [
        path for path in listing.split() if path.endswith((".sh", ".py"))
    ]


def python_sites(path: str, text: str) -> Iterator[Site]:
    """Yield suppressions among a Python file's COMMENT tokens only."""
    try:
        tokens = list(tokenize.generate_tokens(io.StringIO(text).readline))
    except (tokenize.TokenError, IndentationError, SyntaxError):
        # A file that cannot be parsed cannot be counted.  Saying so beats
        # reporting zero, which is the shape this whole script prevents.
        message = f"{path}: cannot tokenise, so no count can be taken for it"
        raise ValueError(message) from None
    for token in tokens:
        if token.type != tokenize.COMMENT:
            continue
        comment = token.string.strip()
        for rule, pattern in COMMENT_PATTERNS.items():
            if pattern.search(comment):
                yield Site(path, rule, token.start[0])


def shell_sites(path: str, text: str) -> Iterator[Site]:
    """Yield shellcheck directives, which must begin their own comment line."""
    for number, line in enumerate(text.splitlines(), start=1):
        if SHELL_DIRECTIVE.search(line):
            yield Site(path, "shellcheck", number)


def iter_sites(paths: list[str]) -> Iterator[Site]:
    """Yield every suppression in the given files, in the order given."""
    for path in paths:
        text = pathlib.Path(path).read_text(encoding="utf-8", errors="replace")
        yield from (python_sites if path.endswith(".py") else shell_sites)(path, text)


def main() -> int:
    """Print per-domain totals, or the individual sites behind them."""
    parser = argparse.ArgumentParser(
        description="Count or list lint suppressions in the files listed on stdin.",
    )
    parser.add_argument(
        "--sites",
        action="store_true",
        help="list each suppression as '<path>\\t<rule>\\t<line>' instead of totals",
    )
    arguments = parser.parse_args()

    paths = script_paths(sys.stdin.read())
    if not paths:
        message = "no file list on standard input -- pipe `git ls-files` in"
        raise SystemExit(message)
    sites = list(iter_sites(paths))
    if arguments.sites:
        for site in sites:
            print(f"{site.path}\t{site.rule}\t{site.line}")
        return 0

    rules = _RESOLVER.load_ownership_rules()
    totals: dict[str, collections.Counter[str]] = collections.defaultdict(collections.Counter)
    for site in sites:
        totals[_RESOLVER.resolve(site.path, rules)][site.rule] += 1
    for domain in sorted(totals):
        counts = totals[domain]
        print(f"{domain} {counts['shellcheck']} {counts['noqa']} {counts['type-ignore']}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
