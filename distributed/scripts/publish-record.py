#!/usr/bin/env python3
"""Publish one evidence record durably and atomically.

WHY THIS EXISTS.  A gate's verdict must survive the gate.  The supervisor's
ruling of 2026-08-20 (contract row G4) moved the verdict out of the exit
code -- an exit code is decided by whatever wrapper happens to be last in
the pipeline, and this domain has twice watched a real failure arrive as a
zero.  A record on disk is only better if writing it is not itself a way to
lie: a half-written record that looks complete is exactly the residue R7
calls the most expensive defect there is.

So publication is staged-then-published, which is the same protocol this
repository's storage engine uses for the same reason: write the whole record
to a temporary file, fsync it, rename it over the target, then fsync the
directory.  A crash at any instruction boundary leaves either no target file
or the complete one; rename() gives no third outcome.

THE SCHEMA IS CLOSED AND LIVES HERE.  This is the only place a record is
written, so it is the only place the field set can be stated without two
copies drifting apart.  A record missing a required field, or carrying a key
nobody declared, is refused rather than published -- a reader must never
have to wonder whether an absent field means "not applicable" or "the writer
forgot".
"""

from __future__ import annotations

import argparse
import os
import sys
import tempfile
from pathlib import Path

# Fields every record carries, whatever kind it is.
COMMON_FIELDS = frozenset(
    {
        "schema",
        "domain",
        "gate",
        "run_id",
        "host",
        "pid",
        "repository_root",
        "git_head",
        "git_domain_tree_state",
        "input_manifest_digest",
        "input_count",
        "snapshot_root",
        "output_surface",
        "started_at",
    },
)

# Fields that appear only when the run reached its own end.
FINISHED_FIELDS = frozenset(
    {
        "finished_at",
        "exit_code",
        "verdict",
        "checks_total",
        "checks_failed",
    },
)

REQUIRED: dict[str, frozenset[str]] = {
    "started": COMMON_FIELDS,
    "finished": COMMON_FIELDS | FINISHED_FIELDS,
}

# Toolchain identity is open-ended by nature -- one triple per declared tool
# (contract row G7) -- so its keys are matched by prefix rather than
# enumerated.  Everything else must be declared above.
TOOL_KEY_PREFIX = "tool."

VERDICT_VALUES = frozenset({"green", "red"})
TREE_STATE_VALUES = frozenset({"clean", "dirty"})


def parse_fields(text: str) -> dict[str, str]:
    """Parse `key=value` lines into a mapping, rejecting anything malformed."""
    fields: dict[str, str] = {}
    for number, raw in enumerate(text.splitlines(), start=1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        if "=" not in line:
            message = f"line {number} is not key=value: {line!r}"
            raise ValueError(message)
        key, value = line.split("=", 1)
        key = key.strip()
        if not key:
            message = f"line {number} has an empty key"
            raise ValueError(message)
        if key in fields:
            message = f"line {number} repeats key {key!r}"
            raise ValueError(message)
        if "\n" in value:
            message = f"line {number} value spans lines"
            raise ValueError(message)
        fields[key] = value.strip()
    return fields


def validate(kind: str, fields: dict[str, str]) -> None:
    """Refuse to publish anything a reader could misread."""
    required = REQUIRED[kind]
    missing = sorted(required - set(fields))
    if missing:
        message = f"{kind} record is missing required field(s): {', '.join(missing)}"
        raise ValueError(message)
    allowed = REQUIRED["finished"]
    undeclared = sorted(
        key for key in fields if key not in allowed and not key.startswith(TOOL_KEY_PREFIX)
    )
    if undeclared:
        message = f"undeclared field(s): {', '.join(undeclared)}"
        raise ValueError(message)
    state = fields["git_domain_tree_state"]
    if state not in TREE_STATE_VALUES:
        message = f"git_domain_tree_state must be one of {sorted(TREE_STATE_VALUES)}, got {state!r}"
        raise ValueError(message)
    if kind == "finished" and fields["verdict"] not in VERDICT_VALUES:
        message = f"verdict must be one of {sorted(VERDICT_VALUES)}, got {fields['verdict']!r}"
        raise ValueError(message)


def publish(target: Path, text: str) -> None:
    """Write `text` to `target` so that no reader can ever see it half-written."""
    directory = target.parent
    directory.mkdir(parents=True, exist_ok=True)
    handle, staged_name = tempfile.mkstemp(dir=str(directory), prefix=f".{target.name}.staging.")
    staged = Path(staged_name)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as stream:
            stream.write(text)
            stream.flush()
            os.fsync(stream.fileno())
        staged.replace(target)
    except BaseException:
        staged.unlink(missing_ok=True)
        raise
    # The rename is durable only once the directory entry is.  Without this
    # a power cut can lose a record whose bytes were already fsynced -- the
    # exact asymmetry the engine's commit protocol exists to avoid.
    directory_descriptor = os.open(str(directory), os.O_RDONLY)
    try:
        os.fsync(directory_descriptor)
    finally:
        os.close(directory_descriptor)


def main() -> int:
    """Read key=value lines on stdin and publish them as one record."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--kind", required=True, choices=sorted(REQUIRED))
    parser.add_argument("--target", required=True, type=Path)
    arguments = parser.parse_args()
    try:
        fields = parse_fields(sys.stdin.read())
        validate(arguments.kind, fields)
    except ValueError as error:
        print(f"publish-record: refusing to publish: {error}", file=sys.stderr)
        return 2
    body = "".join(f"{key}={fields[key]}\n" for key in sorted(fields))
    publish(arguments.target, body)
    print(f"publish-record: published {arguments.kind} record {arguments.target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
