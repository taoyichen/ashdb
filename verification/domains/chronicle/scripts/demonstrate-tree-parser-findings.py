#!/usr/bin/env python3
"""Reproduce the two tree-parser findings that opened the C13 round.

C13 has stood in this domain's ledger as: the decoder on the path that
parses content-address preimages has no behaviour-level model at all.
M-ARCH-2 pins the two varint implementations against each other, which is
worth having and is NOT verification -- pinning "the two agree" is not
"that one has been checked".  These are the first two things found by
reading the acceptance language of `TreeReader` closely, and BOTH are
demonstrated here rather than argued, because this repository's standing
rule is that an unmeasured claim does not exist.

FINDING 1 -- the content address is checked at end of stream, but the
effects are emitted during it.  `TreeReader`'s doc comment says every byte
is hashed and compared against the tree's key "at the end, so a tampered
tree object cannot serve a wrong listing".  True of the RETURN VALUE.  Not
true of the SIDE EFFECTS: `restore` writes and renames each entry into
place as it is yielded, so a tampered tree publishes files to disk and only
then fails.  `diff` likewise prints its lines before the check fires.  This
is the third instance of the family this repository has hit twice already
-- a guarantee that holds on one side of a boundary and not the other --
and the first one on a READ path.

FINDING 2 -- the acceptance language admits non-minimal varints, so the
encoding is not injective.  A length encoded as 0x85 0x00 decodes to the
same 5 as 0x05, and the parser takes both.  In a content-addressed store
that means one logical tree has unboundedly many valid encodings, each at
a DIFFERENT address: deduplication is defeated, and two commits over
identical trees need not share a tree hash.

Exit non-zero if either fact has stopped holding.  That is deliberate: if
this goes red, the defect may have been REPAIRED, and the ledger entry
saying it is open has gone stale.  Read the message before assuming a
regression -- the same discipline the architecture domain's defect
register runs on.

This is NOT wired into the domain gate yet: it needs the binaries built,
which the chronicle gate deliberately avoids.  Enforcement is the round's
actual deliverable -- an adversarial corpus driven through
tests/chronicle.rs, where the parser can be reached without a CLI.
"""

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

TREE_ENTRY_MARKER = 1
CANONICAL_PATH_LENGTH = 5  # "a.txt"


class FindingChangedError(RuntimeError):
    """A demonstrated fact no longer reproduces."""


def run(command: list[str], *, stdin: bytes | None = None) -> subprocess.CompletedProcess[bytes]:
    """Run one command -- THE one place this program starts one; bytes in, bytes out.

    R5 applied at file scope.  Three call sites used to reach past an
    earlier, text-only version of this helper because they needed raw bytes
    or a piped value, so the program had four ways to start a process and
    four suppressions to match.  Bytes is the shape that serves all of them;
    `run_text` decodes for the callers that want a string, in one place.

    No **kwargs passthrough: extras are named parameters, because typing a
    passthrough honestly required a `type: ignore` -- a suppression bought
    to support a parameter nothing passes.
    """
    return subprocess.run(  # noqa: S603  # argv is built here from repository paths and constants
        command,
        input=stdin,
        capture_output=True,
        check=False,
    )


def run_text(command: list[str]) -> subprocess.CompletedProcess[str]:
    """Run one command and decode its streams; THE one decoding site."""
    completed = run(command)
    return subprocess.CompletedProcess(
        command,
        completed.returncode,
        completed.stdout.decode(errors="replace"),
        completed.stderr.decode(errors="replace"),
    )


def snapshot_two_files(chronicle: Path, ashdb: Path, workspace: Path) -> tuple[Path, str, bytes]:
    """Build a two-file repository and return (database, tree key, tree bytes)."""
    source = workspace / "src"
    source.mkdir()
    (source / "a.txt").write_bytes(b"AAAAAAAA")
    (source / "b.txt").write_bytes(b"BBBBBBBB")
    database = workspace / "db"
    made = run_text([str(chronicle), "-d", str(database), "snapshot", str(source), "-m", "two"])
    if made.returncode != 0:
        message = f"HARNESS: snapshot failed:\n{made.stdout}{made.stderr}"
        raise FindingChangedError(message)
    listed = run_text([str(ashdb), "-d", str(database), "scan", "--from", "tree/", "--to", "tree0"])
    key = listed.stdout.splitlines()[0].split("\t")[0] if listed.stdout.strip() else ""
    if not key.startswith("tree/"):
        message = f"HARNESS: no tree key found; scan said {listed.stdout!r}"
        raise FindingChangedError(message)
    fetched = run([str(ashdb), "-d", str(database), "get", key, "--raw"])
    return database, key, fetched.stdout


def demonstrate_effects_precede_verification(
    chronicle: Path,
    ashdb: Path,
    workspace: Path,
) -> str:
    """Restore from a tampered tree; report what reached disk before the check."""
    database, key, tree = snapshot_two_files(chronicle, ashdb, workspace)
    hash_a = hashlib.sha256(b"AAAAAAAA").digest()
    hash_b = hashlib.sha256(b"BBBBBBBB").digest()
    if tree.count(hash_a) != 1 or tree.count(hash_b) != 1:
        message = (
            "HARNESS: expected exactly one occurrence of each blob hash in the "
            f"tree object, found {tree.count(hash_a)} and {tree.count(hash_b)}"
        )
        raise FindingChangedError(message)
    # Swap the two content hashes.  Both blobs stay genuine and pass their own
    # content-address check; only the TREE is forged, and it keeps its old key,
    # so the key no longer equals sha256(bytes).
    placeholder = b"\x00" * 32
    tampered = (
        tree.replace(hash_a, placeholder).replace(hash_b, hash_a).replace(placeholder, hash_b)
    )
    if len(tampered) != len(tree) or tampered == tree:
        message = "HARNESS: the swap did not produce a distinct, same-length object"
        raise FindingChangedError(message)
    stored = run([str(ashdb), "-d", str(database), "put", key, "-"], stdin=tampered)
    if stored.returncode != 0:
        message = f"HARNESS: storing the tampered object failed: {stored.stderr!r}"
        raise FindingChangedError(message)

    output = workspace / "out"
    output.mkdir()
    restored = run_text([str(chronicle), "-d", str(database), "restore", "latest", str(output)])
    landed = {path.name: path.read_bytes() for path in sorted(output.iterdir()) if path.is_file()}
    if restored.returncode == 0:
        message = (
            "the tampered tree was restored WITHOUT any error -- the "
            "content-address check itself has stopped firing, which is a "
            "bigger finding than the one this function was written for"
        )
        raise FindingChangedError(message)
    if landed.get("a.txt") != b"BBBBBBBB":
        message = (
            "restore no longer publishes the swapped content before failing: "
            f"a.txt holds {landed.get('a.txt')!r}.  If the effects are now "
            "withheld until the tree verifies, THE DEFECT WAS REPAIRED and "
            "the ledger entry describing it is stale."
        )
        raise FindingChangedError(message)
    return (
        f"restore exited {restored.returncode} with "
        f"{restored.stderr.strip().splitlines()[-1] if restored.stderr.strip() else '(no message)'}"
        f" -- and a.txt on disk holds {landed['a.txt']!r}, b.txt {landed['b.txt']!r}"
    )


def demonstrate_non_minimal_encoding(chronicle: Path, ashdb: Path, workspace: Path) -> str:
    """Store a non-minimally encoded tree under its own key; report acceptance."""
    database, key, tree = snapshot_two_files(chronicle, ashdb, workspace)
    if not tree.startswith(bytes([TREE_ENTRY_MARKER, CANONICAL_PATH_LENGTH])):
        message = (
            "HARNESS: the tree object does not open with an entry marker and a "
            f"one-byte path length; it starts {tree[:2]!r}"
        )
        raise FindingChangedError(message)
    # 0x05 -> 0x85 0x00: the same length 5, spelled with a redundant
    # continuation byte.  Everything else is untouched.
    overlong = tree[:1] + b"\x85\x00" + tree[2:]
    address = hashlib.sha256(overlong).hexdigest()
    stored = run([str(ashdb), "-d", str(database), "put", f"tree/{address}", "-"], stdin=overlong)
    if stored.returncode != 0:
        message = f"HARNESS: storing the re-encoded object failed: {stored.stderr!r}"
        raise FindingChangedError(message)
    verified = run_text([str(chronicle), "-d", str(database), "verify"])
    if verified.returncode != 0:
        message = (
            "verify now REJECTS the non-minimally encoded tree: "
            f"{verified.stdout}{verified.stderr}".strip()
            + ".  If the parser has started demanding minimal encodings, the "
            "encoding is injective now and the ledger entry is stale."
        )
        raise FindingChangedError(message)
    return (
        f"verify exited 0 on both objects -- the same listing is addressed "
        f"both at {key.removeprefix('tree/')[:16]}... and at {address[:16]}..."
    )


def main() -> int:
    """Reproduce both findings, or report which one stopped reproducing."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary-directory", type=Path, required=True)
    parsed = parser.parse_args()
    directory: Path = parsed.binary_directory.resolve()
    chronicle, ashdb = directory / "chronicle", directory / "ashdb"
    for binary in (chronicle, ashdb):
        if not binary.is_file() or not os.access(binary, os.X_OK):
            print(
                f"HARNESS: {binary} is missing or not executable -- build with "
                "`cargo build --bins` first; nothing was measured",
                file=sys.stderr,
            )
            return 1

    demonstrations = (
        (
            "effects are emitted before the content address is checked",
            demonstrate_effects_precede_verification,
        ),
        ("the acceptance language admits non-minimal varints", demonstrate_non_minimal_encoding),
    )
    try:
        for title, demonstrate in demonstrations:
            scratch = Path(tempfile.mkdtemp(prefix="ashdb-c13-"))
            try:
                detail = demonstrate(chronicle, ashdb, scratch)
            finally:
                shutil.rmtree(scratch, ignore_errors=True)
            print(f"  REPRODUCED  {title}")
            print(f"              {detail}")
    except FindingChangedError as changed:
        print(f"demonstrate-tree-parser-findings: {changed}", file=sys.stderr)
        return 1
    print(f"\n  both C13 findings still reproduce ({len(demonstrations)} of 2)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
