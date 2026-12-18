#!/usr/bin/env python3
"""Extract chronicle's object model FROM THE REAL SOURCE and emit Alloy facts.

INPUT SURFACE (the session contract section 7b): `src/bin/chronicle/*.rs`
and nothing else.  Every file read here belongs to this domain, so a sibling
session's commit can never redden this domain's "committed facts match the
regenerated ones" check.  That rule exists because s3's architecture gate
was reddened by s1 adding a test file; do not widen this list without
re-reading section 7b.

METHOD.  Function bodies are located by tree-sitter (ast-grep gives exact
byte ranges for `function_item` nodes); inside a located range, a CLOSED set
of recognised statement shapes is matched.  An unrecognised statement that
touches a buffer under study is FATAL, not skipped.  That is the honest
form of an enumeration: it cannot claim completeness, but it refuses to
model what it does not understand, so a new field or a new check shows up as
a dead extractor rather than as a silently unchanged model.

WHAT IS EXTRACTED, and why each fact is load-bearing:

  object classes + key derivation
      `blob/<hex>` and `tree/<hex>` are keyed by a content hash;
      `commit/<seq:020>` and `ref/main` are not.  This is the namespace the
      whole content-addressing argument ranges over.

  hash-covered encodings, field by field
      The tree object's bytes ARE its key's preimage.  Every varint field
      inside that byte string makes the tree's identity depend on the
      ENCODER being canonical -- a property chronicle does not own and the
      read path does not enforce (DESIGN.md section 3b).  The commit record
      also carries varints, but its key is a sequence number, so its
      identity does not depend on them.  That asymmetry is the point of the
      model, so it is extracted rather than asserted.

  content-address verification on read
      Which reader re-hashes what it streamed and compares against the key.

  decoder rejection set
      The error returns of chronicle's own tree varint decoder.  It rejects
      overflow and truncation; it does NOT reject a redundant zero group.
      Extracted so that "the read path does not enforce canonicity" is a
      fact about the source, not a claim in a comment.

  restore fence
      The path components `validate_entry_path` rejects, plus the runtime
      checks `restore` performs.

  crash-model premises
      The order in which snapshot_directory_inner makes things durable, and
      whether the restore temporary reaper looks at the owner its
      temporaries' names carry.  These are the premises the Promela model
      (M-CHRON-3) is built on; a violated one is FATAL, because a crash
      model whose premises the code has abandoned verifies a world that no
      longer exists.
"""

import argparse
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NamedTuple, NoReturn

CHRONICLE_SOURCE_DIRECTORY = "src/bin/chronicle"

# Non-vacuity floors.  They exist so that a broken parse emits nothing and
# dies, rather than emitting an empty model that satisfies every check.
MINIMUM_OBJECT_CLASSES = 4
MINIMUM_TREE_FIELDS = 6
MINIMUM_COMMIT_FIELDS = 5
MINIMUM_REJECTED_COMPONENTS = 3
# A binding-table row is "<source-path> <model-path> <binding-form>".
BINDING_TABLE_FIELDS_PER_ROW = 3
# A registry row is "<name>|<provider>|<withdrawal>|<survival>|reason:".
REGISTRY_FIELDS_PER_ROW = 5
# A family with one member is a bespoke assumption wearing a general name.
MINIMUM_FAMILY_MEMBERS = 2
# The batches snapshot_directory_inner is modelled as publishing before the
# commit record.  A CLOSED set: a batch outside it is fatal, not ignored.
MODELLED_PUBLISH_BATCHES = ("blob_batch", "tree_batch")


def die(message: str) -> NoReturn:
    """Refuse to emit facts, naming what could not be understood."""
    print(f"extract-chronicle-facts: {message}", file=sys.stderr)
    sys.exit(1)


def function_ranges(repository_root: Path, relative_path: str) -> dict[str, tuple[int, int]]:
    """Name -> (start, end) byte range, from tree-sitter function_item nodes."""
    rule = "id: extract\nlanguage: rust\nrule:\n  kind: function_item\n"
    completed = subprocess.run(  # noqa: S603  # the argv is built here from repository paths, never from user input
        [
            "/usr/bin/env",
            "ast-grep",
            "scan",
            "--inline-rules",
            rule,
            "--json=compact",
            relative_path,
        ],
        cwd=repository_root,
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        die(f"ast-grep failed on {relative_path}: {completed.stderr.strip()}")
    ranges: dict[str, tuple[int, int]] = {}
    for match in json.loads(completed.stdout or "[]"):
        name_match = re.match(r"^(?:pub\s+)?fn\s+([A-Za-z_][A-Za-z0-9_]*)", match["text"])
        if not name_match:
            continue
        name = name_match.group(1)
        span = (match["range"]["byteOffset"]["start"], match["range"]["byteOffset"]["end"])
        # Nested helpers can repeat a name; keep the OUTERMOST occurrence and
        # fail loudly on a genuine duplicate rather than picking silently.
        if name in ranges:
            existing = ranges[name]
            if span[0] >= existing[0] and span[1] <= existing[1]:
                continue
            if existing[0] >= span[0] and existing[1] <= span[1]:
                ranges[name] = span
                continue
            die(f"{relative_path}: two functions named {name!r}; cannot attribute facts")
        ranges[name] = span
    return ranges


def body_of(source_bytes: bytes, ranges: dict[str, tuple[int, int]], name: str, where: str) -> str:
    """Return the BODY of a named function, sliced by byte offset."""
    if name not in ranges:
        die(
            f"{where}: no function named {name!r}.  It was renamed or removed; "
            "the extractor models named functions and refuses to guess.",
        )
    start, end = ranges[name]
    # ast-grep reports BYTE offsets.  This file's comments contain em dashes,
    # so byte offsets and character indices drift apart; slicing a `str` with
    # them silently returns a window shifted into the NEXT function (observed
    # while building this extractor).  Slice bytes, then decode.
    item = source_bytes[start:end].decode()
    # Return the BODY, not the whole item: the signature would otherwise be
    # glued to the first statement by the `;`-splitting below and reported as
    # an unrecognised buffer operation.  The first `{` of a `function_item`
    # opens the body (return types and generics use angle brackets).
    brace = item.find("{")
    if brace == -1:
        die(f"{where}: function {name!r} has no body")
    return item[brace + 1 :]


# --- encoding grammars ------------------------------------------------------

# The closed set of operations that may append to a byte buffer under study.
BUFFER_OPERATION_PATTERNS = [
    (
        re.compile(r"^varint::encode_u64\(\s*(?P<value>.+?),\s*&mut\s+(?P<buffer>\w+)\s*\)$"),
        "varint",
    ),
    (re.compile(r"^(?P<buffer>\w+)\.push\(\s*(?P<value>.+?)\s*\)$"), "byte"),
    (re.compile(r"^(?P<buffer>\w+)\.extend_from_slice\(\s*(?P<value>.+?)\s*\)$"), "bytes"),
]
BUFFER_NEUTRAL_PATTERNS = [
    re.compile(r"^(?P<buffer>\w+)\.clear\(\)$"),
    re.compile(r"^let mut (?P<buffer>\w+) = Vec::new\(\)$"),
    re.compile(r"^let mut (?P<buffer>\w+): Vec<u8> = Vec::new\(\)$"),
]


def buffer_statements(body: str, buffer_name: str) -> list[str]:
    """Return the `;`-separated statements of a body that mention the buffer.

    The source is rustfmt-clean (gate-enforced), but a call can still be
    wrapped across lines, so the body is flattened before it is split.
    `;`-splitting leaves the closing braces of the preceding block glued to
    the front of the next statement, and the tail expression of a block
    (`out }`) leaves one at the end; both ends are stripped.  Stripping only
    braces keeps the fail-closed property: `if cond { buffer.push(x)` still
    does not match any pattern and is still fatal.
    """
    flattened = re.sub(r"\s+", " ", body)
    statements = []
    for raw_statement in flattened.split(";"):
        statement = raw_statement.strip().rstrip("?").strip()
        if buffer_name in statement:
            statements.append(statement.strip("{} \t"))
    return statements


def appended_field(statement: str, buffer_name: str) -> tuple[str, str] | None:
    """Return the (kind, value) this statement appends, or None if it appends nothing."""
    for pattern, kind in BUFFER_OPERATION_PATTERNS:
        match = pattern.match(statement)
        if match and match.group("buffer") == buffer_name:
            return (kind, match.group("value").strip())
    return None


def appends_nothing(statement: str, buffer_name: str) -> bool:
    """Whether this statement is a RECOGNISED non-appending use of the buffer.

    Recognised, not merely non-matching: everything else is fatal, which is
    what keeps an unmodelled field out of a hash-covered encoding.
    """
    for pattern in BUFFER_NEUTRAL_PATTERNS:
        match = pattern.match(statement)
        if match and match.group("buffer") == buffer_name:
            return True
    # Reads of the buffer that do not append to it.
    return (
        re.match(rf"^\w+\.update\(\s*&{buffer_name}\s*\)$", statement) is not None
        or re.match(rf"^\w+\.write_all\(\s*&{buffer_name}\s*\)$", statement) is not None
        or statement == buffer_name
    )


def encoding_fields(body: str, buffer_name: str, where: str) -> list[tuple[str, str]]:
    """Ordered fields appended to `buffer_name`, fail-closed on the unknown."""
    fields = []
    for statement in buffer_statements(body, buffer_name):
        field = appended_field(statement, buffer_name)
        if field is not None:
            fields.append(field)
        elif not appends_nothing(statement, buffer_name):
            die(
                f"{where}: unrecognised statement touching {buffer_name!r}: "
                f"{statement[:120]!r}.  Extend the recogniser deliberately -- do "
                "not let an unmodelled field into a hash-covered encoding.",
            )
    return fields


def buffer_is_hash_covered_and_stored(body: str, buffer_name: str) -> tuple[bool, bool]:
    """Whether a byte buffer is fed to a hasher and written to the spool."""
    flattened = re.sub(r"\s+", " ", body)
    hashed = re.search(rf"\w+\.update\(\s*&{buffer_name}\s*\)", flattened) is not None
    stored = re.search(rf"\w+\.write_all\(\s*&{buffer_name}\s*\)", flattened) is not None
    return hashed, stored


class Source(NamedTuple):
    """The one Rust file this extractor reads, with its tree-sitter ranges."""

    relative: str
    text: str
    data: bytes
    ranges: dict[str, tuple[int, int]]

    def body(self, name: str) -> str:
        """Return the body of one named function of this file."""
        return body_of(self.data, self.ranges, name, self.relative)


class Fence(NamedTuple):
    """What restore's escape fence performs, and in which order."""

    rejected_components: list[str]
    rejects_absolute: bool
    path_rejections: dict[str, bool]
    checks: dict[str, bool]
    directory_creation_precedes_root_check: bool
    restore_flat: str


class ExtractedSchema(NamedTuple):
    """Every fact the Alloy emission is a function of, and nothing else.

    The emission below reads ONLY these fields.  That is the point of the
    container: a fact that reaches the .als file without passing through
    here does not exist, so the generated artefact cannot quietly acquire an
    input surface outside the one this domain reasons about (the session contract
    section 7b).
    """

    object_classes: dict[str, dict[str, object]]
    tree_fields: list[tuple[str, str]]
    commit_fields: list[tuple[str, str]]
    verified_on_read: dict[str, bool]
    decoder_rejections: list[str]
    decoder_enforces_canonicity: bool
    tree_path_uses_own_decoder: bool
    commit_path_uses_engine_decoder: bool
    tree_decoder_is_model_bound: bool
    rejected_components: list[str]
    rejects_absolute: bool
    fence_checks: dict[str, bool]
    path_rejections: dict[str, bool]
    directory_creation_precedes_root_check: bool
    crash_model_premises: dict[str, tuple[bool, str]]
    guarantees: list[tuple[str, str, str, str, bool]]


def parse_arguments() -> argparse.Namespace:
    """Read the output path, the repository root, and the premises path."""
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True)
    parser.add_argument("--repository-root", default=None)
    # The crash-model premises are written for the Promela runner rather
    # than into the Alloy facts: they are premises of a different tool's
    # model, and an atom no Alloy proposition mentions would be dead weight
    # in a file whose whole point is that every atom is load-bearing.
    parser.add_argument("--crash-premises", default=None)
    return parser.parse_args()


def locate_repository(explicit: str | None) -> Path:
    """Resolve the repository root, asking git when it was not given."""
    repository_root = Path(
        explicit
        or subprocess.run(
            ["/usr/bin/env", "git", "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip(),
    ).resolve()
    if shutil.which("ast-grep") is None:
        die("ast-grep not on PATH (brew install ast-grep)")
    return repository_root


def read_source(repository_root: Path) -> Source:
    """Read repository.rs and locate every function in it, or refuse."""
    relative = f"{CHRONICLE_SOURCE_DIRECTORY}/repository.rs"
    path = repository_root / relative
    if not path.exists():
        die(f"{relative} is absent")
    data = path.read_bytes()
    return Source(relative, data.decode(), data, function_ranges(repository_root, relative))


def extract_object_classes(source: Source) -> dict[str, dict[str, object]]:
    """Extract the four object classes and whether each key is its content's hash."""
    key_functions = {
        "Blob": ("blob_key", True),
        "Tree": ("tree_key", True),
        "Commit": ("commit_key", False),
    }
    object_classes: dict[str, dict[str, object]] = {}
    for class_name, (function_name, expected_content_addressed) in key_functions.items():
        body = source.body(function_name)
        literal = re.search(r'format!\("([^"]+)"\)', body)
        if not literal:
            die(f"{function_name}: no format! key literal found")
        template = literal.group(1)
        prefix = template.split("{", 1)[0]
        # A key is content-addressed when its variable part is a hex digest.
        content_addressed = "hex" in template
        if content_addressed != expected_content_addressed:
            die(
                f"{function_name}: key template {template!r} disagrees with the "
                f"extractor's expectation (content-addressed={expected_content_addressed}). "
                "The key schema changed; update the model deliberately.",
            )
        object_classes[class_name] = {
            "prefix": prefix,
            "template": template,
            "content_addressed": content_addressed,
        }

    reference_literal = re.search(r'pub const MAIN_REF: &str = "([^"]+)"', source.text)
    if not reference_literal:
        die("MAIN_REF constant not found")
    object_classes["Reference"] = {
        "prefix": reference_literal.group(1),
        "template": reference_literal.group(1),
        "content_addressed": False,
    }

    if len(object_classes) < MINIMUM_OBJECT_CLASSES:
        die(f"{len(object_classes)} object classes, expected >= {MINIMUM_OBJECT_CLASSES}")

    return object_classes


def extract_tree_fields(source: Source) -> list[tuple[str, str]]:
    """Extract the ordered fields of the hash-covered tree encoding."""
    snapshot_body = source.body("snapshot_directory_inner")
    tree_fields = encoding_fields(snapshot_body, "entry_bytes", "snapshot_directory_inner")
    tree_hashed, tree_stored = buffer_is_hash_covered_and_stored(snapshot_body, "entry_bytes")
    if not tree_hashed:
        die("the tree entry buffer is never fed to a hasher: the model's premise is false")
    if not tree_stored:
        die("the tree entry buffer is never written to the spool: the model's premise is false")
    if len(tree_fields) < MINIMUM_TREE_FIELDS:
        die(f"{len(tree_fields)} tree fields, expected >= {MINIMUM_TREE_FIELDS}")

    return tree_fields


def extract_commit_fields(source: Source) -> list[tuple[str, str]]:
    """Extract the ordered fields of the commit record, which is NOT hash-covered."""
    commit_body = source.body("encode_commit")
    commit_fields = encoding_fields(commit_body, "out", "encode_commit")
    commit_hashed, _ = buffer_is_hash_covered_and_stored(commit_body, "out")
    if commit_hashed:
        die(
            "encode_commit now feeds a hasher: the commit record used to be "
            "keyed by sequence only.  The asymmetry this model is about has "
            "changed; revisit it deliberately.",
        )
    if len(commit_fields) < MINIMUM_COMMIT_FIELDS:
        die(f"{len(commit_fields)} commit fields, expected >= {MINIMUM_COMMIT_FIELDS}")

    return commit_fields


def extract_verified_on_read(source: Source) -> dict[str, bool]:
    """Extract, per class, whether the read path recomputes and COMPARES the digest."""
    readers = {"Blob": "read_blob_into", "Tree": "next_entry", "Commit": "decode_commit"}
    verified_on_read: dict[str, bool] = {}
    for class_name, function_name in readers.items():
        body = source.body(function_name)
        flattened = re.sub(r"\s+", " ", body)
        # A verification is a finalize() whose result is COMPARED.
        verified_on_read[class_name] = (
            re.search(r"\.finalize\(\)\s*(!=|==)", flattened) is not None
            or re.search(r"to_hex\(&\w*\.?finalize\(\)\)\s*(!=|==)", flattened) is not None
        )

    return verified_on_read


def extract_decoder_rejections(source: Source) -> tuple[list[str], bool]:
    """Extract what chronicle's own varint decoder rejects, and whether that is canonicity."""
    decoder_body = source.body("read_varint_hashed")
    decoder_rejections = sorted(set(re.findall(r'Err\("([^"]+)"', decoder_body)))
    canonicity_words = ("redundant", "canonical", "minimal", "overlong", "non-minimal")
    decoder_enforces_canonicity = any(
        word in rejection.lower() for rejection in decoder_rejections for word in canonicity_words
    )

    return decoder_rejections, decoder_enforces_canonicity


def extract_decoder_paths(source: Source) -> tuple[bool, bool]:
    """Extract which varint decoder sits on the tree path and which on the commit path."""
    # chronicle parses tree objects with its OWN varint decoder, because it
    # must feed the hasher as it reads; commit records go through the
    # engine's.  Which decoder sits on which path is extracted, so that
    # pointing TreeReader at ashdb::varint::decode_u64 would dissolve CH-2
    # and this model would notice.
    #
    # INPUT SURFACE: repository.rs and this domain's own binding table only
    # (the session contract section 7b).  Deliberately NOT read: the storage-engine
    # domain's MODEL-CODE-BINDING.txt.  Whether the ENGINE's decoder has a
    # verified model is s1's fact, and reading it here would make a
    # graduation in that domain redden this gate.  The engine side enters
    # the model as a named assumption instead.
    tree_reader_body = source.body("next_entry")
    tree_reader_flat = re.sub(r"\s+", " ", tree_reader_body)
    decode_commit_body = source.body("decode_commit")
    decode_commit_flat = re.sub(r"\s+", " ", decode_commit_body)

    tree_path_uses_own_decoder = (
        "read_varint_hashed()" in tree_reader_flat and "varint::decode_u64" not in tree_reader_flat
    )
    commit_path_uses_engine_decoder = "varint::decode_u64" in decode_commit_flat
    if not tree_path_uses_own_decoder and not commit_path_uses_engine_decoder:
        die(
            "neither varint decoder could be located on its expected path; the CH-2 model is stale",
        )

    return tree_path_uses_own_decoder, commit_path_uses_engine_decoder


def read_decoder_binding(repository_root: Path) -> bool:
    """Whether THIS domain's binding table binds repository.rs to a model."""
    binding_table = (
        repository_root / "verification" / "domains" / "chronicle" / "MODEL-CODE-BINDING.txt"
    )
    if not binding_table.exists():
        die(f"{binding_table} is absent; the decoder's binding status is unobservable")
    tree_decoder_is_model_bound = False
    for raw_line in binding_table.read_text().splitlines():
        line = raw_line.strip()
        if line.startswith("#") or not line:
            continue
        fields = line.split()
        if len(fields) >= BINDING_TABLE_FIELDS_PER_ROW and fields[0].endswith(
            "bin/chronicle/repository.rs",
        ):
            tree_decoder_is_model_bound = fields[2] != "NONE"

    return tree_decoder_is_model_bound


def extract_restore_fence(source: Source) -> Fence:
    """Extract the steps restore's fence performs, and the one order that matters."""
    validate_body = source.body("validate_entry_path")
    rejected_components = sorted(set(re.findall(r'component == "([^"]*)"', validate_body)))
    if "is_empty()" in validate_body:
        rejected_components = sorted(set(rejected_components) | {"<empty>"})
    rejects_absolute = "starts_with('/')" in validate_body
    if len(rejected_components) < MINIMUM_REJECTED_COMPONENTS:
        die(
            f"{len(rejected_components)} rejected path components "
            f"({rejected_components}), expected >= {MINIMUM_REJECTED_COMPONENTS}",
        )
    if not rejects_absolute:
        die("validate_entry_path no longer rejects absolute paths")

    restore_body = source.body("restore")
    restore_flat = re.sub(r"\s+", " ", restore_body)
    fence_checks = {
        "ValidatesEntryPath": "validate_entry_path(" in restore_flat,
        "CanonicalisesRoot": "canonicalize()" in restore_flat,
        "ComparesParentAgainstRoot": "starts_with(&canonical_root)" in restore_flat,
        "WritesViaExclusiveTemporary": "create_new_write(" in restore_flat,
        "PublishesByRename": "fsops::rename(" in restore_flat,
    }
    for name, present in fence_checks.items():
        if not present:
            die(f"restore no longer performs the {name} step: the fence model is stale")

    # ORDER, not just presence.  `create_dir_all(parent)` runs BEFORE
    # `parent.canonicalize()` and the root comparison, so the fence pins the
    # WRITE but the directory-creation side effect has already happened by
    # the time it fires.  That is why rejecting `..` in validate_entry_path
    # is load-bearing even though the root comparison would catch the write.
    # Extracted rather than asserted: reorder the two calls and this flips.
    creation_position = restore_flat.find("create_dir_all(parent")
    root_check_position = restore_flat.find("starts_with(&canonical_root)")
    if creation_position < 0 or root_check_position < 0:
        die("cannot locate the parent-creation / root-comparison pair in restore")
    directory_creation_precedes_root_check = creation_position < root_check_position

    # Which rejections validate_entry_path actually enforces, as classes the
    # fence model can reason about (the bare count cannot distinguish which
    # ones are load-bearing).
    path_rejections = {
        "RejectsAbsolutePath": rejects_absolute,
        "RejectsParentComponent": ".." in rejected_components,
        "RejectsCurrentComponent": "." in rejected_components,
        "RejectsEmptyComponent": "<empty>" in rejected_components,
    }

    return Fence(
        rejected_components,
        rejects_absolute,
        path_rejections,
        fence_checks,
        directory_creation_precedes_root_check,
        restore_flat,
    )


def extract_crash_premises(source: Source, fence: Fence) -> dict[str, tuple[bool, str]]:
    """Re-establish the Promela model's premises, or refuse to describe this tree."""
    fence_checks = fence.checks
    restore_flat = fence.restore_flat
    # The Promela model in models/promela/chronicle-crash-states.pml is
    # HAND-WRITTEN: its Snapshotter makes blobs durable, then the tree, then
    # the commit record.  Its property P1 is a statement about repository.rs
    # only while repository.rs publishes in that order, and nothing used to
    # connect the two -- so a reordering of the Rust would have left the
    # model happily verifying a world the code had left.  That is exactly
    # the "self-consistent model that constrains no code" the session contract
    # section 3 calls worth zero.
    #
    # These premises are therefore EXTRACTED, and a violated premise is
    # FATAL rather than emitted as `false`: unlike the restore fence, whose
    # two orderings are both modelled, only one publish order is modelled --
    # the other one IS the mutation (-DPUBLISH_COMMIT_BEFORE_TREE).  A model
    # that no longer describes the code must be revised deliberately.
    #
    # PROXY, named because it is one: order here is TEXTUAL position within
    # one function body, which equals execution order only because the
    # publish sites lie on the single straight-line path through
    # snapshot_directory_inner.  The check is written so that assumption is
    # tested rather than trusted: EVERY commit site is located and the set
    # of batch names is closed, so a fourth publication appearing anywhere
    # -- including after the commit record -- is a failure and not an
    # unnoticed exception.  The restore-fence ordering above uses the same
    # proxy.
    snapshot_body = source.body("snapshot_directory_inner")
    snapshot_flat = re.sub(r"\s+", " ", snapshot_body)
    record_publications = [
        match.start() for match in re.finditer(r"database\.commit_at\(", snapshot_flat)
    ]
    if len(record_publications) != 1:
        die(
            f"snapshot_directory_inner has {len(record_publications)} commit_at call(s); "
            "the crash model names exactly one point at which the commit record "
            "and the ref become visible together",
        )
    record_publication = record_publications[0]
    batch_publications = [
        (match.start(), match.group(1))
        for match in re.finditer(r"database\.commit\(&(\w+)\)", snapshot_flat)
    ]
    unrecognised_batches = sorted(
        {name for _position, name in batch_publications} - set(MODELLED_PUBLISH_BATCHES),
    )
    if unrecognised_batches:
        die(
            f"snapshot_directory_inner commits unrecognised batch(es) "
            f"{unrecognised_batches}; the crash model reasons over a closed set of "
            "publications and refuses to ignore one it was not written for",
        )
    published_before_record = {
        name for position, name in batch_publications if position < record_publication
    }
    published_after_record = sorted(
        {name for position, name in batch_publications if position > record_publication},
    )

    # P3's premise is finding CH-5: the temporary's name identifies its owner
    # and the reaper does not look.  Both halves are extracted, because
    # FIXING CH-5 would make -DTWO_CONCURRENT_RESTORERS stop describing the
    # code just as surely as breaking P1 would.
    reaper_body = source.body("reap_restore_temps")
    reaper_flat = re.sub(r"\s+", " ", reaper_body)
    reaper_prefix_match = re.search(r'starts_with\("([^"]+)"\)', reaper_flat)
    if not reaper_prefix_match:
        die("reap_restore_temps no longer selects temporaries by a name prefix")
    reaper_prefix = reaper_prefix_match.group(1)
    temporary_name_match = re.search(
        r'"([^"]*)"\s*,\s*std::process::id\(\)',
        restore_flat,
    )
    if temporary_name_match and not temporary_name_match.group(1).startswith(reaper_prefix):
        die(
            f"restore names its temporaries {temporary_name_match.group(1)!r} but the "
            f"reaper selects on {reaper_prefix!r}: the reaper no longer reaps them at "
            "all, so P3 is about two unrelated mechanisms",
        )

    crash_model_premises = {
        "BlobsDurableBeforeCommitRecord": (
            "blob_batch" in published_before_record,
            (
                "P1 assumes the blobs a commit record names are already durable "
                "when the record becomes visible"
            ),
        ),
        "TreeDurableBeforeCommitRecord": (
            "tree_batch" in published_before_record,
            (
                "P1 assumes the tree object a commit record names is already "
                "durable when the record becomes visible"
            ),
        ),
        "NoBatchPublishedAfterCommitRecord": (
            not published_after_record,
            (
                f"{published_after_record} become durable after the commit record, "
                "so a kill in between leaves a record referring to absent objects"
            ),
        ),
        "ContentPublishedByTemporaryThenRename": (
            fence_checks["WritesViaExclusiveTemporary"] and fence_checks["PublishesByRename"],
            (
                "P2 assumes content reaches its final name only by rename(2) from "
                "an O_EXCL temporary"
            ),
        ),
        "TemporaryNameCarriesItsOwner": (
            temporary_name_match is not None,
            (
                "P3 and finding CH-5 are about a reaper that ignores ownership "
                "information the name actually carries"
            ),
        ),
        "ReaperIgnoresTheOwnerInTheName": (
            "std::process::id()" not in reaper_flat,
            (
                "the reaper is now scoped to its own process, so CH-5 is fixed and "
                "-DTWO_CONCURRENT_RESTORERS no longer mutates anything real"
            ),
        ),
    }
    for premise, (holds, why) in sorted(crash_model_premises.items()):
        if not holds:
            die(
                f"crash-model premise {premise} no longer holds of "
                f"{source.relative}: {why}.  models/promela/"
                "chronicle-crash-states.pml verifies a world this code has left; "
                "revise the model deliberately rather than outliving it.",
            )

    return crash_model_premises


def read_guarantee_registry(repository_root: Path) -> list[tuple[str, str, str, str, bool]]:
    """Read the write-path-only guarantee family, refusing a malformed row."""
    # The registry is the normative surface; this reads it and turns it into
    # atoms so the model and the table cannot drift apart (the gate asserts
    # both directions).  The one thing NOT taken from the registry is
    # whether the read path enforces the constraint: for the varint row that
    # is an extracted code fact (does chronicle's tree decoder reject a
    # non-minimal encoding?), and deriving it from the table instead would
    # let a wrong row assert itself true.
    registry_path = (
        repository_root
        / "verification"
        / "domains"
        / "chronicle"
        / "write-path-only-guarantees.txt"
    )
    if not registry_path.exists():
        die(f"{registry_path} is absent")
    guarantees: list[tuple[str, str, str, str, bool]] = []
    for number, raw_line in enumerate(registry_path.read_text().splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fields = [field.strip() for field in line.split("|")]
        if len(fields) != REGISTRY_FIELDS_PER_ROW:
            die(
                f"{registry_path}:{number}: expected "
                f"{REGISTRY_FIELDS_PER_ROW} `|`-separated fields, got {len(fields)}",
            )
        name, provider, withdrawal, survival, reason = fields
        if not reason.startswith("reason:") or not reason[len("reason:") :].strip():
            die(f"{registry_path}:{number}: row without a reason")
        if ":" not in provider:
            die(f"{registry_path}:{number}: provider must be <domain>:<path>")
        provider_domain = provider.split(":", 1)[0]
        modelled_here = withdrawal != "-" or survival != "-"
        if modelled_here and (withdrawal == "-" or survival == "-"):
            die(
                f"{registry_path}:{number}: a modelled row needs BOTH witnesses; "
                "one of the two alone cannot separate what falls from what stands",
            )
        if provider_domain == "chronicle" and not modelled_here:
            die(
                f"{registry_path}:{number}: this domain provides {name!r} and "
                "depends on it, so it must be modelled here",
            )
        guarantees.append((name, provider_domain, withdrawal, survival, modelled_here))
    if len(guarantees) < MINIMUM_FAMILY_MEMBERS:
        die(
            f"{registry_path}: {len(guarantees)} row(s) -- a 'family' with fewer "
            "than two members is a bespoke assumption wearing a general name",
        )

    return guarantees


def extract_schema(repository_root: Path, source: Source) -> ExtractedSchema:
    """Derive every fact, in the order the sections above establish them."""
    fence = extract_restore_fence(source)
    decoder_rejections, decoder_enforces_canonicity = extract_decoder_rejections(source)
    tree_path_uses_own_decoder, commit_path_uses_engine_decoder = extract_decoder_paths(source)
    return ExtractedSchema(
        object_classes=extract_object_classes(source),
        tree_fields=extract_tree_fields(source),
        commit_fields=extract_commit_fields(source),
        verified_on_read=extract_verified_on_read(source),
        decoder_rejections=decoder_rejections,
        decoder_enforces_canonicity=decoder_enforces_canonicity,
        tree_path_uses_own_decoder=tree_path_uses_own_decoder,
        commit_path_uses_engine_decoder=commit_path_uses_engine_decoder,
        tree_decoder_is_model_bound=read_decoder_binding(repository_root),
        rejected_components=fence.rejected_components,
        rejects_absolute=fence.rejects_absolute,
        fence_checks=fence.checks,
        path_rejections=fence.path_rejections,
        directory_creation_precedes_root_check=fence.directory_creation_precedes_root_check,
        crash_model_premises=extract_crash_premises(source, fence),
        guarantees=read_guarantee_registry(repository_root),
    )


def provenance_lines(schema: ExtractedSchema) -> list[str]:
    """Emit the header comments: what was extracted, and how much of it."""
    object_classes = schema.object_classes
    tree_fields = schema.tree_fields
    commit_fields = schema.commit_fields
    decoder_rejections = schema.decoder_rejections
    tree_path_uses_own_decoder = schema.tree_path_uses_own_decoder
    commit_path_uses_engine_decoder = schema.commit_path_uses_engine_decoder
    tree_decoder_is_model_bound = schema.tree_decoder_is_model_bound
    rejected_components = schema.rejected_components
    rejects_absolute = schema.rejects_absolute
    directory_creation_precedes_root_check = schema.directory_creation_precedes_root_check
    crash_model_premises = schema.crash_model_premises
    lines: list[str] = []
    add = lines.append
    add("// GENERATED BY verification/domains/chronicle/scripts/extract-chronicle-facts.py")
    add("// DO NOT EDIT.  Every atom below comes from src/bin/chronicle/*.rs.")
    add("//")
    add("// No commit hash is stamped here: the gate regenerates this file and")
    add("// requires it to be byte-identical to the committed copy, which a")
    add("// per-commit stamp would make impossible.  Provenance goes to stdout.")
    add(f"// object classes: {len(object_classes)}")
    add(
        f"// tree-object fields (hash-covered): {len(tree_fields)}, "
        f"of which varint: {sum(1 for kind, _ in tree_fields if kind == 'varint')}",
    )
    add(
        f"// commit-record fields (NOT hash-covered): {len(commit_fields)}, "
        f"of which varint: {sum(1 for kind, _ in commit_fields if kind == 'varint')}",
    )
    add(f"// tree varint decoder rejections: {decoder_rejections}")
    add(
        f"// rejected path components: {rejected_components}; "
        f"rejects absolute paths: {rejects_absolute}",
    )
    add(
        f"// restore creates parent directories before the root comparison: "
        f"{directory_creation_precedes_root_check}",
    )
    add(f"// crash-model premises established: {sorted(crash_model_premises)}")
    add(
        f"// tree parse path uses chronicle's own varint decoder: "
        f"{tree_path_uses_own_decoder}; commit parse path uses the engine's: "
        f"{commit_path_uses_engine_decoder}; chronicle's decoder model-bound: "
        f"{tree_decoder_is_model_bound}",
    )
    return lines


def declaration_lines(schema: ExtractedSchema) -> list[str]:
    """Emit the module header and one atom per class and per encoding field."""
    object_classes = schema.object_classes
    tree_fields = schema.tree_fields
    commit_fields = schema.commit_fields
    lines: list[str] = []
    add = lines.append
    add("module ChronicleObjectsFacts")
    add("")
    add("open ChronicleObjectsSignatures")
    add("")

    for class_name, information in sorted(object_classes.items()):
        add(
            f"one sig {class_name}Class extends ObjectClass {{}} "
            f"// key `{information['template']}`",
        )
    add("")

    for index, (kind, value) in enumerate(tree_fields):
        add(f"one sig TreeField{index:02d} extends EncodingField {{}} // {kind}: {value}")
    for index, (kind, value) in enumerate(commit_fields):
        add(f"one sig CommitField{index:02d} extends EncodingField {{}} // {kind}: {value}")
    add("")

    return lines


def encoding_fact_lines(schema: ExtractedSchema) -> list[str]:
    """Emit the atom sets about keys, encodings and the varint decoder."""
    object_classes = schema.object_classes
    tree_fields = schema.tree_fields
    commit_fields = schema.commit_fields
    verified_on_read = schema.verified_on_read
    decoder_enforces_canonicity = schema.decoder_enforces_canonicity
    lines: list[str] = []
    add = lines.append
    tree_atoms = [f"TreeField{index:02d}" for index in range(len(tree_fields))]
    commit_atoms = [f"CommitField{index:02d}" for index in range(len(commit_fields))]
    varint_atoms = [
        f"TreeField{index:02d}" for index, (kind, _) in enumerate(tree_fields) if kind == "varint"
    ] + [
        f"CommitField{index:02d}"
        for index, (kind, _) in enumerate(commit_fields)
        if kind == "varint"
    ]

    add(
        "  ContentAddressedClass = "
        + " + ".join(
            sorted(
                f"{name}Class" for name, info in object_classes.items() if info["content_addressed"]
            ),
        ),
    )
    add(
        "  VerifiedOnReadClass = "
        + (
            " + ".join(
                sorted(f"{name}Class" for name, verified in verified_on_read.items() if verified),
            )
            or "none"
        ),
    )
    add("")
    add("  TreeClass.encodingFields = " + " + ".join(tree_atoms))
    add("  CommitClass.encodingFields = " + " + ".join(commit_atoms))
    add("  BlobClass.encodingFields = none // raw file bytes: no framing at all")
    add("  ReferenceClass.encodingFields = none // decimal sequence text")
    add("")
    add("  VarintField = " + (" + ".join(sorted(varint_atoms)) or "none"))
    add("")
    add("  // A class's key is the hash of its encoding, so every field of that")
    add("  // encoding is inside the hashed preimage.")
    add(
        "  HashCoveredField = "
        + (
            " + ".join(sorted(tree_atoms))
            if object_classes["Tree"]["content_addressed"]
            else "none"
        ),
    )
    add("")
    add("  // Chronicle's tree varint decoder rejects overflow and truncation")
    add("  // only; a redundant zero group decodes to the same value.")
    add(
        "  DecoderEnforcesCanonicity = "
        + ("DecoderCanonicityFlag" if decoder_enforces_canonicity else "none"),
    )
    add("")
    return lines


def fence_and_family_fact_lines(schema: ExtractedSchema) -> list[str]:
    """Emit the atom sets about the restore fence and the guarantee family."""
    decoder_enforces_canonicity = schema.decoder_enforces_canonicity
    tree_path_uses_own_decoder = schema.tree_path_uses_own_decoder
    commit_path_uses_engine_decoder = schema.commit_path_uses_engine_decoder
    tree_decoder_is_model_bound = schema.tree_decoder_is_model_bound
    rejected_components = schema.rejected_components
    fence_checks = schema.fence_checks
    path_rejections = schema.path_rejections
    directory_creation_precedes_root_check = schema.directory_creation_precedes_root_check
    guarantees = schema.guarantees
    lines: list[str] = []
    add = lines.append
    for name, present in sorted(fence_checks.items()):
        add(f"  // restore performs {name}: {present}")
    add(
        "  RestoreFenceStep = "
        + " + ".join(sorted(f"{name}Step" for name, present in fence_checks.items() if present)),
    )
    add(f"  ExtractedCounts.rejectedPathComponents = {len(rejected_components)}")
    add("")
    add("  // The write-path-only guarantee family (registry:")
    add("  // verification/domains/chronicle/write-path-only-guarantees.txt).")
    add(
        "  ProvidedByThisDomain = "
        + (
            " + ".join(
                sorted(name for name, domain, _w, _s, _m in guarantees if domain == "chronicle"),
            )
            or "none"
        ),
    )
    add(
        "  ModelledHere = "
        + (
            " + ".join(sorted(name for name, _d, _w, _s, modelled in guarantees if modelled))
            or "none"
        ),
    )
    # Read-path enforcement is a CODE fact, not a registry claim.  Only the
    # varint row has an extractable signal; the decoder-agreement row has no
    # runtime cross-check at all and the external row is not ours to judge.
    add(
        "  ReadPathEnforcesTheConstraint = "
        + ("ByteUniquenessOfEqualRecords" if decoder_enforces_canonicity else "none"),
    )
    add("")
    add("  // CH-2: which decoder sits on which parse path.")
    add(
        "  DecoderOnTreeParsePath = "
        + ("TreeParsingVarintDecoder" if tree_path_uses_own_decoder else "EngineVarintDecoder"),
    )
    add(
        "  DecoderOnCommitParsePath = "
        + (
            "EngineVarintDecoder" if commit_path_uses_engine_decoder else "TreeParsingVarintDecoder"
        ),
    )
    add(
        f"  // repository.rs binding in this domain's table: "
        f"{'bound' if tree_decoder_is_model_bound else 'NONE'}",
    )
    add(
        "  ModelBoundDecoder = "
        + ("TreeParsingVarintDecoder" if tree_decoder_is_model_bound else "none"),
    )
    add("")
    add(
        "  EnforcedRejection = "
        + (
            " + ".join(sorted(name for name, present in path_rejections.items() if present))
            or "none"
        ),
    )
    add("  // restore calls create_dir_all(parent) before comparing the")
    add(f"  // canonicalised parent against the root: {directory_creation_precedes_root_check}")
    add(
        "  DirectoryCreationPrecedesRootCheck = "
        + ("CreationBeforeCheckFlag" if directory_creation_precedes_root_check else "none"),
    )
    return lines


def guarantee_lines(schema: ExtractedSchema) -> list[str]:
    """Emit one atom per row of the write-path-only guarantee registry."""
    guarantees = schema.guarantees
    lines: list[str] = []
    add = lines.append
    add("")
    for name, domain, _w, _s, _m in sorted(guarantees):
        add(f"one sig {name} extends WritePathOnlyGuarantee {{}} // provided by {domain}")
    add("")

    # The FenceStep and PathRejection atoms are declared in the SIGNATURES
    # module, not here: the propositions must name them individually, and a
    # generated atom cannot be referenced by a hand-written proposition.
    # This file only selects which of them the code still performs.  A name
    # computed here but absent there fails Alloy compilation -- fail-closed.
    add("")

    return lines


def generated_fact_lines(schema: ExtractedSchema) -> list[str]:
    """Emit the one fact block: which atom sets the real code puts things in."""
    return [
        "fact GeneratedChronicleFacts {",
        *encoding_fact_lines(schema),
        *fence_and_family_fact_lines(schema),
        "}",
    ]


def emit_facts(schema: ExtractedSchema) -> list[str]:
    """Assemble the whole generated module, in the order Alloy needs to read it."""
    return [
        *provenance_lines(schema),
        *declaration_lines(schema),
        *generated_fact_lines(schema),
        *guarantee_lines(schema),
    ]


def publish(output_path: Path, lines: list[str]) -> None:
    """Write the facts the way the code this domain verifies must write.

    Stream into a neighbour, then rename(2).  Writing straight at the final
    name meant a kill mid-write left a truncated .als there, and `git
    status` reported that identically to the facts having drifted for a real
    reason -- two causes, one observation, which is the reconstructibility
    defect the crash model registered.

    The leftover after a kill is deliberately NOT git-ignored.  It is
    visible, its name says what produced it, and the untracked-file gate
    surfaces it.  Hiding it would trade a truncated artefact for an
    invisible one and lose the attribution that motivated the change.
    """
    output_path.parent.mkdir(parents=True, exist_ok=True)
    staging = output_path.with_name(f".{output_path.name}.staged")
    staging.write_text("\n".join(lines) + "\n")
    staging.replace(output_path)


def write_crash_premises(premises_path: Path, premises: dict[str, tuple[bool, str]]) -> None:
    """Write the ESTABLISHED premises for the Promela runner to reconcile.

    Every name written here has been checked to HOLD above; the file is a
    list of established premises, not a table of verdicts.  The Promela
    runner reconciles it against the premises its properties lean on, in
    both directions.
    """
    premises_path.parent.mkdir(parents=True, exist_ok=True)
    premises_path.write_text("".join(f"{name}\n" for name in sorted(premises)))


def report(repository_root: Path, output_path: Path, schema: ExtractedSchema) -> None:
    """Print the provenance of this run: the HEAD it read and what it found."""
    head = subprocess.run(
        ["/usr/bin/env", "git", "rev-parse", "HEAD"],
        cwd=repository_root,
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    tree_fields, commit_fields = schema.tree_fields, schema.commit_fields
    print(f"extract-chronicle-facts: source tree at HEAD {head or '(unknown)'}")
    print(
        f"extract-chronicle-facts: {len(schema.object_classes)} object classes, "
        f"{len(tree_fields)} hash-covered tree fields "
        f"({sum(1 for k, _ in tree_fields if k == 'varint')} varint), "
        f"{len(commit_fields)} commit fields "
        f"({sum(1 for k, _ in commit_fields if k == 'varint')} varint), "
        f"decoder rejections {schema.decoder_rejections}, "
        f"{len(schema.rejected_components)} rejected path components -> {output_path}",
    )


def main() -> None:
    """Extract chronicle's object schema and write the Alloy facts."""
    arguments = parse_arguments()
    repository_root = locate_repository(arguments.repository_root)
    source = read_source(repository_root)
    schema = extract_schema(repository_root, source)
    output_path = Path(arguments.output)
    publish(output_path, emit_facts(schema))
    if arguments.crash_premises:
        write_crash_premises(Path(arguments.crash_premises), schema.crash_model_premises)
    report(repository_root, output_path, schema)


if __name__ == "__main__":
    main()
