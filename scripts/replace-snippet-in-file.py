#!/usr/bin/env python3
"""Replace one snippet with another inside a file, in place.

Used by scripts/make-mutation-fixture.sh for BOTH halves of a mutation: the
forward edit that disables a guard, and the inverse edit that restores it.
Restoring by string replacement is the whole safety property of that
generator -- `git checkout --` and `git apply -R` of a whole-file diff both
discard unrelated uncommitted work, and that trap has twice eaten a batch of
edits in this repository.

THE OCCURRENCE POLICY IS A REQUIRED ARGUMENT, not a default, because the two
halves genuinely differ and neither should silently inherit the other's rule:

  --occurrences=exactly-one   Refuse unless the snippet appears exactly once.
                              The forward edit uses this: an anchor matching
                              two places does not identify a site, and a
                              fixture built on it would certify nothing.
  --occurrences=first         Replace the first occurrence, with no count
                              check.  The restore uses this, and the caller
                              then asserts the file is clean against git --
                              a stronger check than counting, because it
                              catches a restore that put back the wrong text.

ARGUMENTS  <path> <old> <new>, after the policy flag.  The snippets are
           passed as argv, so the caller is responsible for decoding them
           (make-mutation-fixture.sh keeps them base64 until this point so
           multi-line snippets survive the shell).
EXIT       0 = replaced.  2 = exactly-one was required and the count was
           anything else, or the command line was malformed.
"""

from __future__ import annotations

import argparse
import os
import pathlib
import sys
import tempfile

EXACTLY_ONE = "exactly-one"
FIRST = "first"


def parse_command_line() -> argparse.Namespace:
    """Define and read this program's command line."""
    parser = argparse.ArgumentParser(
        description="Replace one snippet with another inside a file, in place.",
    )
    parser.add_argument(
        "--occurrences",
        required=True,
        choices=(EXACTLY_ONE, FIRST),
        help="whether the snippet must appear exactly once, or merely at least once",
    )
    parser.add_argument("path", type=pathlib.Path, help="the file to edit in place")
    parser.add_argument("old", help="the snippet to replace")
    parser.add_argument("new", help="the snippet to put in its place")
    return parser.parse_args()


def main() -> int:
    """Replace `old` with `new` in the named file, under the requested policy."""
    arguments = parse_command_line()
    path: pathlib.Path = arguments.path
    old: str = arguments.old
    new: str = arguments.new

    text = path.read_text(encoding="utf-8")
    if arguments.occurrences == EXACTLY_ONE:
        found = text.count(old)
        if found != 1:
            sys.stderr.write(f"anchor appears {found} times (need exactly 1)\n")
            return 2
    write_atomically(path, text.replace(old, new, 1))
    return 0


def write_atomically(path: pathlib.Path, text: str) -> None:
    """Replace `path`'s contents by rename, never by truncating it in place.

    THE REASON IS CONCURRENCY, and it is not hypothetical here.  R7 makes
    concurrent sessions the default rather than the exception: four of them
    share one worktree, and any two actions may interleave.  On 2026-08-20 a
    commit rewrote a 112-line script from 112 to 146 lines while another
    session was nine minutes into executing it.  bash does not read a script
    once; it reads it incrementally BY BYTE OFFSET, so the running shell
    resumed at its old offset inside text that had moved, landed in a comment
    that had not existed when it started, and executed a word out of it --
    `line 113: one: command not found`, exit 127.

    A truncate-and-rewrite keeps the inode, which is precisely what makes
    that reachable.  A rename does not: the running shell holds a descriptor
    on the old inode and finishes reading exactly the bytes it started with,
    while every later reader opens the new file.  The hazard stops being
    something sessions must remember to avoid and becomes something the
    editing tool cannot do -- which is the only form R7 accepts, since a rule
    executed from memory counts as not executed.

    That incident was answered at the time by having the heavy-run broker
    re-exec from a private snapshot.  That protects long runs launched
    through the broker.  It does nothing for the many short scripts one
    session runs while another edits them, and this is the other half.

    Mode is copied across because mkstemp creates at 0600, and a domain gate
    that loses its executable bit fails in a way that reads like a defect in
    the gate.
    """
    directory = path.parent
    mode = path.stat().st_mode
    handle, temporary_name = tempfile.mkstemp(dir=directory, prefix=f".{path.name}.")
    temporary_path = pathlib.Path(temporary_name)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            stream.write(text)
            # Flushed and synced before the rename, so the rename can never
            # publish a name pointing at bytes that are not on the medium.
            # An atomic swap onto an unflushed file would trade one partial
            # state for another, which is the engine's own discipline and
            # there is no reason the tools that edit the engine get to skip
            # it.
            stream.flush()
            os.fsync(stream.fileno())
        temporary_path.chmod(mode)
        temporary_path.replace(path)
    except BaseException:
        temporary_path.unlink(missing_ok=True)
        raise


if __name__ == "__main__":
    sys.exit(main())
