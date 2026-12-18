#!/usr/bin/env python3
"""Classify every forced clippy::disallowed_methods call site as sanctioned or stray.

Read by scripts/liveness-choke-check.sh, whose header explains why the ban is
enforced by NAME RESOLUTION rather than by grep, and why a forced re-run is
the only thing that can see a suppression written in this repository's own
source.

WHY JSON, NOT THE HUMAN FORMAT.  A diagnostic's primary span for
macro-expanded code points at the macro DEFINITION, so a one-line
`macro_rules!` parked in a sanctioned file would launder engine calls
(round-7).  The expansion chain in the JSON resolves each site to where it
was actually WRITTEN.

INPUT   argv[1] names the file holding the JSON output of
        `cargo clippy --all-targets --message-format=json --
         --force-warn clippy::disallowed_methods`.
OUTPUT  the tally on success, or the offending call sites and why they are
        not sanctioned.  Everything goes to stdout, as the calling gate
        collects one stream.
EXIT    0 = every reported call site is sanctioned.  1 = a stray call site,
        a vacuous scan, or a diagnostic that reached no verdict.
"""

from __future__ import annotations

import json
import pathlib
import sys
from typing import TYPE_CHECKING, Any, NamedTuple

if TYPE_CHECKING:
    from collections.abc import Iterable, Iterator

JsonObject = dict[str, Any]

SANCTIONED_FILES = ("src/fsops.rs", "src/bin/chronicle/fsops.rs")
TEST_MODULE_MARKER = "#[cfg(test)]"
DISALLOWED_METHODS = "clippy::disallowed_methods"
STRAY_EXPLANATION = "banned filesystem primitive called outside an fsops module"
EXPECTED_ARGUMENT_COUNT = 2  # the program name and the diagnostic stream


class StrayCallSite(NamedTuple):
    """A banned call written somewhere the choke point does not sanction."""

    path: str
    line: int
    text: str


class Tally(NamedTuple):
    """The verdict, plus the counts that prove the scan was not vacuous."""

    sanctioned: int
    diagnostics: int
    strays: list[StrayCallSite]
    witnesses: set[str]


def root_file(span: JsonObject) -> tuple[str, int]:
    """Where the code was written: walk out of every macro expansion."""
    while span.get("expansion"):
        span = span["expansion"]["span"]
    return span["file_name"], span["line_start"]


def test_region_start(path: str) -> int | None:
    """Return the line number of the file's `#[cfg(test)]` marker, if it has one."""
    try:
        with pathlib.Path(path).open(encoding="utf-8") as handle:
            for number, line in enumerate(handle, 1):
                if line.rstrip("\n") == TEST_MODULE_MARKER:
                    return number
    except OSError:
        return None
    return None


def disallowed_method_messages(stream: Iterable[str]) -> Iterator[JsonObject]:
    """Yield the message of every clippy::disallowed_methods diagnostic in the stream."""
    for raw in stream:
        line_text = raw.strip()
        if not line_text.startswith("{"):
            continue
        try:
            record = json.loads(line_text)
        except json.JSONDecodeError:
            continue
        message = record.get("message") or {}
        if (message.get("code") or {}).get("code") == DISALLOWED_METHODS:
            yield message


def is_sanctioned(path: str, line: int) -> bool:
    """Whether a banned call written at this location is permitted to exist."""
    if path in SANCTIONED_FILES:
        return True
    if path.startswith("tests/"):
        return True
    if path.startswith("src/"):
        # The cfg(test) line-number sanction is only SOUND where the
        # structural rules in the calling gate (one marker, trailing
        # `mod x {`, nothing at column 0 after it) are enforced -- and those
        # run over src/ only.  Applying it to any other target would sanction
        # on an unchecked assumption (round-7).
        marker = test_region_start(path)
        return marker is not None and line > marker
    return False


def classify(stream_path: pathlib.Path) -> Tally:
    """Sort every reported call site into sanctioned or stray."""
    sanctioned = 0
    diagnostics = 0
    strays: list[StrayCallSite] = []
    witnesses: set[str] = set()
    with stream_path.open(encoding="utf-8") as stream:
        for message in disallowed_method_messages(stream):
            diagnostics += 1
            for span in message.get("spans", []):
                if not span.get("is_primary"):
                    continue
                path, line = root_file(span)
                if is_sanctioned(path, line):
                    if path in SANCTIONED_FILES:
                        witnesses.add(path)
                    sanctioned += 1
                else:
                    strays.append(StrayCallSite(path, line, message.get("message", "")))
    return Tally(sanctioned, diagnostics, strays, witnesses)


def report_vacuous_scan(missing: list[str]) -> None:
    """Say that the scan saw none of the calls the fsops modules exist to make."""
    print(
        "liveness-choke: the forced scan reported NO banned call in "
        + ", ".join(missing)
        + " — modules that exist to make them.",
    )
    print("  The scan is vacuous and its verdict means nothing. Check that")
    print("  clippy still knows --force-warn clippy::disallowed_methods and")
    print("  that nothing caps lints.")


def main() -> int:
    """Classify the stream named on argv and print the verdict."""
    if len(sys.argv) != EXPECTED_ARGUMENT_COUNT:
        print("usage: classify-disallowed-method-call-sites.py <json-diagnostic-stream>")
        return 2
    tally = classify(pathlib.Path(sys.argv[1]))

    # NON-VACUITY WITNESS. A scan reporting nothing reads as "clean", so if
    # the forced lint stops resolving (a clippy rename, --cap-lints, a typo)
    # the whole anti-suppression layer becomes a silent no-op — the round-5
    # disease on the detector itself. The fsops modules exist to call these
    # primitives, so the scan MUST see them; if it does not, nothing it says
    # is trustworthy.
    missing = [name for name in SANCTIONED_FILES if name not in tally.witnesses]
    if missing:
        report_vacuous_scan(missing)
        return 1

    # Every diagnostic must reach a verdict. A message whose spans carry no
    # primary would be dropped in silence, so the constitution's second
    # anti-vacuity claim ("分类计数核对") needs this line to be true — round-8
    # found it credited in three documents and implemented nowhere, because
    # the shell version that had it was replaced wholesale by this classifier.
    reached_a_verdict = tally.sanctioned + len(tally.strays)
    if reached_a_verdict != tally.diagnostics:
        print(
            f"liveness-choke: {tally.diagnostics} diagnostic(s) but "
            f"{reached_a_verdict} reached a verdict — the classifier is "
            "dropping call sites.",
        )
        return 1

    for stray in tally.strays:
        print(f"{stray.path}:{stray.line}: {STRAY_EXPLANATION}")
        print(f"  {stray.text}")
    if tally.strays:
        return 1
    print(f"   {tally.sanctioned} call site(s), all sanctioned ({tally.diagnostics} classified)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
