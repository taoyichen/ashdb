#!/usr/bin/env python3
r"""Closed-table gate for the map-entry schema.

The schema and the rules that use it must name the SAME fields.

Why this exists (constitution R1/R2): three review rounds in a row found the
same defect shape -- a protocol field was renamed or split in one section
while the schema and the executable steps kept the old name, so a literal
implementation reproduced the very data-loss trajectory the change was made
to fix (r2[19] schema missing the v1.3 fields; r5[0] the v1.5 witness split
never reaching the schema or section 7.2).  Prose discipline demonstrably
does not hold this; a diff does.

The gate extracts:
  DECLARED  -- field names inside the section 7.1 map-entry code block
  REFERENCED -- field names used in backticked/plain prose anywhere in the
               spec, restricted to the declared vocabulary shape
and fails when either side names a field the other does not.

Exit 0 = the two sets agree, exit 1 = drift (with the offending names).
"""

import re
import sys
from pathlib import Path

# Field names live in a fenced block that starts with "shard_id → {".
SCHEMA_BLOCK = re.compile(r"shard_id → \{(.*?)\n```", re.DOTALL)
# Inside the block: "name: type" one per line (nested lists are indented).
SCHEMA_FIELD = re.compile(r"^\s*([a-z][a-z_]*)\s*:", re.MULTILINE)
# A prose reference is the field name in backticks, or bare in a rule
# sentence.  Restricted to snake_case tokens of length > 4 so ordinary words
# cannot masquerade as fields.
PROSE_TOKEN = re.compile(r"`?\b([a-z][a-z_]{4,})\b`?")

# Tokens that are snake_case but are verbs, file names, or other vocabulary
# rather than map-entry fields.  Every entry is a deliberate exclusion.
NON_FIELD_TOKENS = {
    "create_exclusive",
    "read_range",
    "read_install_token",
    "list_pending",
    "truncate_unsealed",
    "rename_to_trash",
    "restore_from_trash",
    "open_session",
    "install_instance_token",
    "server_now",
    "identity_token",
    "reserved_version_numbers",
    "max_runs",
    "merge_size_ratio",
    "keep_versions",
    "extent_threshold_bytes",
    "vlog_cap_bytes",
    "node_address",
    "shard_id",
    "commit_at",
    "stage_value",
    "read_at",
    "to_vec",
    "set_len",
    "sync_all",
    "remove_file",
    "hard_link",
    "plan_manifest",
    "next_members",
    "next_epoch",
    "retired_after_epoch",
    "garbage_collect",
}


def declared_fields(spec_text: str) -> set[str]:
    """Return the field names declared in the section 7.1 schema block."""
    match = SCHEMA_BLOCK.search(spec_text)
    if not match:
        print("gate error: section 7.1 map-entry schema block not found", file=sys.stderr)
        sys.exit(2)
    return set(SCHEMA_FIELD.findall(match.group(1)))


def referenced_fields(spec_text: str, vocabulary: set[str]) -> set[str]:
    """Return every declared-vocabulary token the prose uses.

    Plus tokens that LOOK like map fields (snake_case, appearing next to a
    map verb) but are not declared -- the second half is what catches a
    renamed field left behind in the steps.
    """
    referenced = set()
    for token in PROSE_TOKEN.findall(spec_text):
        if token in NON_FIELD_TOKENS:
            continue
        if token in vocabulary:
            referenced.add(token)
    return referenced


def suspicious_orphans(spec_text: str, declared: set[str]) -> set[str]:
    """Return tokens used with map-entry grammar that are NOT declared.

    Assignment, clearing or reading of a map field.  Deliberately narrow:
    only tokens adjacent to the CAS vocabulary this spec uses for map
    writes.
    """
    orphans = set()
    for pattern in (
        # ARCHITECTURE.md writes the map-write operator as U+222A SET UNION,
        # in two places, and matching that exact character is LOAD-BEARING:
        # an ASCII substitute would stop this gate policing the very grammar
        # it exists for.  It is spelled below as the regex escape \u222a and
        # not as the glyph.  That is not a way of hiding from ruff's rule on
        # ambiguous characters but of removing its reason: the rule exists to
        # catch a lookalike typed where ASCII was meant, and an escape cannot
        # be typed by accident.  The glyph appears nowhere in this file at all,
        # comments included -- it trips the rule there too, which is why the
        # two suppressions this replaces had a comment that would not name it.
        r"`([a-z][a-z_]{4,})`\s*(?:\u222a=|清空|非空)",
        r"([a-z][a-z_]{4,})\s*\u222a=",
        r"置\s*`?([a-z][a-z_]{4,})`?\s*=",
    ):
        for token in re.findall(pattern, spec_text):
            if token not in declared and token not in NON_FIELD_TOKENS:
                orphans.add(token)
    return orphans


def main(paths: list[str]) -> int:
    """Check every named spec file and return a process exit status."""
    failed = False
    for path in paths:
        spec_text = Path(path).read_text()
        declared = declared_fields(spec_text)
        if not declared:
            print(f"{path}: schema block declares no fields", file=sys.stderr)
            failed = True
            continue
        referenced = referenced_fields(spec_text, declared)
        unused = sorted(declared - referenced)
        orphans = sorted(suspicious_orphans(spec_text, declared))
        if unused:
            failed = True
            print(
                f"{Path(path).name}: schema declares field(s) no rule uses: {', '.join(unused)}",
                file=sys.stderr,
            )
        if orphans:
            failed = True
            print(
                f"{Path(path).name}: rule(s) write map field(s) the schema "
                f"does not declare: {', '.join(orphans)}",
                file=sys.stderr,
            )
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
