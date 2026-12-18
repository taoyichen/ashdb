#!/usr/bin/env python3
"""Extract the ashdb module dependency graph and emit Alloy facts.

Everything below comes FROM THE REAL SOURCE.

Nothing in the output is hand-written.  Every atom and every tuple below is
derived from one of four observable surfaces:

  1. Cargo.toml            -- the crate set ([lib] implied by src/lib.rs,
                              plus every [[bin]] target) and the declared
                              dependency tables.
  2. Cargo.lock            -- the resolved package set (the real answer to
                              "zero external dependencies"; a dependency can
                              reach the lock through a path/patch that the
                              manifest tables do not spell).
  3. tree-sitter (ast-grep) -- `mod` declarations, `use` declarations and
                              scoped paths, parsed, not grepped.  Rust `use`
                              forms this project actually contains include
                              alias (`as`), nested groups and `self`;
                              a regex over lines gets those wrong, and
                              "spelling sets do not close" is this repo's
                              most-repeated lesson (the engineering notes R5).
  4. clippy name resolution -- which modules call a banned filesystem
                              primitive, via
                              `--force-warn clippy::disallowed_methods`
                              over the real crate.  Same mechanism
                              scripts/liveness-choke-check.sh uses, and for
                              the same reason: it is a NAME RESOLUTION fact,
                              immune to import form, alias and spelling.
                              (Surface 4 is skipped with --no-clippy, which
                              the domain gate never passes.)

Output: an Alloy module of pure facts, consumed by ModuleDependencies.als.

Fail-closed: every step that could silently produce an empty or partial
graph asserts a non-vacuity witness before writing anything.  A generator
that quietly emits nothing would make every downstream `check` pass, which
is exactly the decorative hook this project keeps catching.
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
from collections.abc import Iterator
from pathlib import Path
from typing import Any, NoReturn

# --- non-vacuity witnesses -------------------------------------------------
# Lower bounds, not exact counts: the graph is expected to grow.  They exist
# so that a broken parse, a moved directory or a silently-failing ast-grep
# reddens instead of emitting an empty (and therefore trivially valid) model.
MINIMUM_CRATES = 3
MINIMUM_MODULES = 15
MINIMUM_DEPENDENCY_EDGES = 30
MINIMUM_CHOKE_CALL_SITES = 5
# A `use` path must have at least a head and one more segment before it can
# name a module inside a crate.
MINIMUM_PATH_SEGMENTS = 2

STANDARD_LIBRARY_CRATES = {"std", "core", "alloc", "proc_macro", "test"}
PATH_KEYWORDS = {"crate", "self", "super", "Self"}


def die(message: str) -> NoReturn:
    """Refuse to emit facts, naming what could not be understood."""
    print(f"extract-module-graph: {message}", file=sys.stderr)
    sys.exit(1)


# ---------------------------------------------------------------------------
# Surface 1 + 2: Cargo
# ---------------------------------------------------------------------------


def manifest_lines(text: str) -> Iterator[tuple[str, str]]:
    """Yield (table, line) for every non-empty, comment-stripped manifest line.

    One walk, used by each of the three readers below.  It used to be two
    near-identical hand-rolled walks inside one function, which is how the
    dead `if ... endswith("dependencies"): pass` branch below could sit in
    the middle of the first one without anybody seeing it.
    """
    current_table = None
    for raw_line in text.splitlines():
        line = raw_line.split("#", 1)[0].strip()
        if not line:
            continue
        if line.startswith("["):
            current_table = line.strip("[]").strip()
            if current_table == "[bin":  # never: '[[bin]]' strips to 'bin'
                die("unexpected table header form")
            continue
        if current_table is not None:
            yield current_table, line


def declared_dependencies_of(text: str) -> list[str]:
    """Every name declared in any table whose name ends in `dependencies`.

    The shapes this covers, named rather than bracketed so they read as
    prose and not as commented-out code: plain dependencies,
    dev-dependencies, build-dependencies, the per-target form under a cfg
    predicate, and the workspace form.
    """
    names = []
    for table, line in manifest_lines(text):
        if table.split(".")[-1].endswith("dependencies"):
            key = line.split("=", 1)[0].strip().strip('"')
            if key:
                names.append(key)
    return sorted(set(names))


def binary_targets(text: str) -> list[tuple[str, str]]:
    """Return the [[bin]] targets as (name, path); one without a path is fatal."""
    targets: list[list[str | None]] = []
    for table, line in manifest_lines(text):
        if table != "bin":
            continue
        key, _, value = line.partition("=")
        if key.strip() == "name":
            targets.append([value.strip().strip('"'), None])
        elif key.strip() == "path":
            if not targets:
                die("[[bin]] path before name")
            targets[-1][1] = value.strip().strip('"')
    for name, path in targets:
        if path is None:
            die(f"[[bin]] target {name!r} has no explicit path")
    return [(str(name), str(path)) for name, path in targets]


def package_name_of(text: str) -> str:
    """Return the [package] name, or refuse: everything else is derived from it."""
    package_name = None
    for table, line in manifest_lines(text):
        if table == "package" and line.startswith("name"):
            package_name = line.split("=", 1)[1].strip().strip('"')
    if package_name is None:
        die("Cargo.toml has no [package] name")
    return package_name


def parse_cargo_manifest(
    repository_root: Path,
) -> tuple[list[tuple[str, str, str | None]], list[str], str]:
    """Return (crate_targets, declared_dependencies, package_name).

    crate_targets: list of (crate_identifier, root_source_path, extern_name)
    where extern_name is the name other crates can `use` (the library only --
    a binary target is not nameable from a `use` path, and this package has a
    binary target whose NAME COLLIDES with the library's, so the identifier
    and the extern name must be kept apart).

    declared_dependencies: sorted list of names in any [*dependencies*] table.

    Deliberately a small hand parser rather than a TOML library: the shipped
    crate is dependency-free by policy and this script must run on a bare
    machine.  It is strict -- an unrecognised table shape stops the run
    instead of being skipped, so the manifest cannot grow a dependency in a
    shape this parser silently ignores.
    """
    text = (repository_root / "Cargo.toml").read_text()
    package_name = package_name_of(text)
    library_name = package_name.replace("-", "_")
    resolved: list[tuple[str, str, str | None]] = [
        (f"{name.replace('-', '_')}_binary", path, None) for name, path in binary_targets(text)
    ]
    if not (repository_root / "src" / "lib.rs").exists():
        die("src/lib.rs is absent: this extractor assumes an implicit [lib] target")
    resolved.insert(0, (library_name, "src/lib.rs", library_name))

    identifiers = [identifier for identifier, _, _ in resolved]
    if len(set(identifiers)) != len(identifiers):
        die(f"crate identifiers collide: {identifiers}")

    return resolved, declared_dependencies_of(text), package_name


def parse_cargo_lock(repository_root: Path, package_name: str) -> list[str] | None:
    """Return every package in Cargo.lock other than this package."""
    lock_path = repository_root / "Cargo.lock"
    if not lock_path.exists():
        return None  # reported by the caller; not silently treated as "none"
    packages = []
    for line in lock_path.read_text().splitlines():
        stripped = line.strip()
        if stripped.startswith("name") and "=" in stripped:
            packages.append(stripped.split("=", 1)[1].strip().strip('"'))
    return sorted({p for p in packages if p != package_name})


# ---------------------------------------------------------------------------
# Surface 3: tree-sitter via ast-grep
# ---------------------------------------------------------------------------


def ast_grep_nodes(
    repository_root: Path,
    kind: str,
    paths: list[str],
) -> list[tuple[str, int, int, str]]:
    """All nodes of one tree-sitter kind, as (file, start, end, text)."""
    rule = f"id: extract\nlanguage: rust\nrule:\n  kind: {kind}\n"
    completed = subprocess.run(  # noqa: S603  # the argv is built here from repository paths, never from user input
        ["/usr/bin/env", "ast-grep", "scan", "--inline-rules", rule, "--json=compact", *paths],
        cwd=repository_root,
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        die(f"ast-grep failed for kind {kind}: {completed.stderr.strip()}")
    try:
        matches = json.loads(completed.stdout or "[]")
    except json.JSONDecodeError as exc:
        die(f"ast-grep produced non-JSON for kind {kind}: {exc}")
    return [
        (
            m["file"],
            m["range"]["byteOffset"]["start"],
            m["range"]["byteOffset"]["end"],
            m["text"],
        )
        for m in matches
    ]


def test_module_ranges(repository_root: Path, paths: list[str]) -> dict[str, list[tuple[int, int]]]:
    """Byte ranges of `#[cfg(test)] mod ... { ... }` regions, per file.

    Test code is out of scope for the architecture propositions (the choke
    point explicitly sanctions it, and test modules `use super::*`, which
    would add self-edges).  The exclusion is measured and reported so it
    cannot silently swallow a whole file.
    """
    ranges: dict[str, list[tuple[int, int]]] = {}
    file_texts = {}
    for file_name, start, end, _text in ast_grep_nodes(
        repository_root,
        "mod_item",
        paths,
    ):
        if file_name not in file_texts:
            file_texts[file_name] = (repository_root / file_name).read_bytes()
        preceding = file_texts[file_name][:start].rstrip()
        if preceding.endswith(b"#[cfg(test)]"):
            ranges.setdefault(file_name, []).append((start, end))
    return ranges


def inside_excluded_range(
    ranges: dict[str, list[tuple[int, int]]],
    file_name: str,
    start: int,
) -> bool:
    """Whether a byte offset falls inside an excluded region of a file."""
    return any(low <= start < high for low, high in ranges.get(file_name, ()))


# ---------------------------------------------------------------------------
# Module tree
# ---------------------------------------------------------------------------


def module_file_for(declaring_file: str, module_name: str) -> list[Path]:
    """Resolve `mod <name>;` to a file, both Rust layouts."""
    directory = Path(declaring_file).parent
    stem = Path(declaring_file).stem
    candidates = []
    if stem in ("lib", "main", "mod"):
        candidates.append(directory / f"{module_name}.rs")
        candidates.append(directory / module_name / "mod.rs")
    else:
        candidates.append(directory / stem / f"{module_name}.rs")
        candidates.append(directory / stem / module_name / "mod.rs")
    return candidates


def declared_submodules(
    excluded_ranges: dict[str, list[tuple[int, int]]],
    mod_items: list[tuple[str, int, int, str]],
) -> dict[str, list[str]]:
    """Per file, the names its `mod x;` declarations introduce.

    `mod name;` (no body) is a file-backed declaration.  A `mod name {` with
    a body outside #[cfg(test)] is an inline module; this repository has
    none, and rather than model one wrongly the extractor stops.
    """
    declarations_by_file: dict[str, list[str]] = {}
    for file_name, start, _end, text in mod_items:
        if inside_excluded_range(excluded_ranges, file_name, start):
            continue
        match = re.match(
            r"^(?:pub(?:\s*\([^)]*\))?\s+)?mod\s+([A-Za-z_][A-Za-z0-9_]*)\s*(;|\{)",
            text,
        )
        if not match:
            die(f"unparsed mod item in {file_name}: {text[:60]!r}")
        if match.group(2) == "{":
            die(
                f"inline non-test module `{match.group(1)}` in {file_name}: the "
                "extractor models file-backed modules only; extend it before "
                "adding inline modules",
            )
        declarations_by_file.setdefault(file_name, []).append(match.group(1))
    return declarations_by_file


def child_module_file(repository_root: Path, file_name: str, child_name: str) -> str:
    """Return the file a `mod child_name;` in file_name resolves to, or refuse."""
    for candidate in module_file_for(file_name, child_name):
        if (repository_root / candidate).exists():
            return str(candidate)
    die(
        f"`mod {child_name};` in {file_name} resolves to no file "
        "(a #[path] attribute? the extractor does not model one)",
    )


def build_module_tree(
    repository_root: Path,
    crate_targets: list[tuple[str, str, str | None]],
    excluded_ranges: dict[str, list[tuple[int, int]]],
    mod_items: list[tuple[str, int, int, str]],
) -> tuple[dict[str, str], list[tuple[str, str]], dict[tuple[str, str], str]]:
    """Walk `mod x;` declarations from every crate root.

    Returns (modules, containment) where modules maps a module identifier
    "<crate>::<path>" to its file, and containment is a list of
    (parent_identifier, child_identifier).
    """
    declarations_by_file = declared_submodules(excluded_ranges, mod_items)

    modules = {}
    containment = []
    file_to_module = {}

    for crate_name, root_path, _extern_name in crate_targets:
        root_identifier = f"{crate_name}::crate"
        pending = [(root_identifier, root_path)]
        while pending:
            identifier, file_name = pending.pop(0)
            if identifier in modules:
                continue
            modules[identifier] = file_name
            file_to_module[(crate_name, file_name)] = identifier
            for child_name in sorted(declarations_by_file.get(file_name, [])):
                child_file = child_module_file(repository_root, file_name, child_name)
                child_identifier = f"{crate_name}::{child_name}"
                containment.append((identifier, child_identifier))
                pending.append((child_identifier, child_file))

    return modules, containment, file_to_module


# ---------------------------------------------------------------------------
# Path resolution
# ---------------------------------------------------------------------------


def split_top_level(text: str) -> list[str]:
    """Split on commas that are not inside a `{...}` group."""
    parts: list[str] = []
    depth = 0
    current: list[str] = []
    for character in text:
        if character == "{":
            depth += 1
        elif character == "}":
            depth -= 1
        if character == "," and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(character)
    parts.append("".join(current))
    return [p.strip() for p in parts if p.strip()]


def expand(text: str) -> list[str]:
    """Expand one use-tree node, recursing into its group if it has one."""
    text = text.strip()
    text = re.sub(r"\s+as\s+[A-Za-z_][A-Za-z0-9_]*$", "", text)
    brace = text.find("{")
    if brace == -1:
        return [text]
    prefix = text[:brace].strip()
    if not text.rstrip().endswith("}"):
        die(f"unbalanced use group: {text!r}")
    inner = text.rstrip()[brace + 1 : -1]
    return [
        prefix.rstrip(":") if expanded == "self" else prefix + expanded
        for part in split_top_level(inner)
        for expanded in expand(part)
    ]


def expand_use_tree(path_text: str) -> list[str]:
    """Expand a Rust use tree into flat paths.

    `use a::b::{c, d::{e, self}}` -> a::b::c, a::b::d::e, a::b::d
    Alias clauses are stripped; `*` is kept as a segment so the caller sees
    the glob rather than silently losing the prefix.
    """
    body = path_text.strip()
    body = re.sub(r"^pub(\s*\([^)]*\))?\s+", "", body)
    body = re.sub(r"^use\s+", "", body)
    body = body.rstrip().rstrip(";").strip()
    return [re.sub(r"\s+", "", p) for p in expand(body)]


class Resolver:
    """Resolves a Rust path to the module or crate it names."""

    def __init__(
        self,
        extern_names: list[str],
        modules: dict[str, str],
        reexports: dict[str, dict[str, str]],
    ) -> None:
        """Build the crate, module and re-export tables used by resolve()."""
        # Only crates that are nameable from a `use` path.  Binary targets are
        # not, so their identifiers must NOT be here: if they were, a module
        # named after a binary would be misresolved to that binary's root.
        self.crate_names = set(extern_names)
        # module short name -> identifier, per crate
        self.by_crate: dict[str, dict[str, str]] = {}
        for identifier in modules:
            crate_name, _, short = identifier.partition("::")
            self.by_crate.setdefault(crate_name, {})[short] = identifier
        # crate -> {re-exported item name: defining module identifier}, read
        # off the crate root's `pub use` declarations.  Without this, every
        # `crate::Result` / `ashdb::Database` would land on the root facade
        # and manufacture a dependency cycle through it that does not exist
        # in the code -- the model would then be reporting its own artefact.
        self.reexports = reexports
        self.unresolved_root_items: set[str] = set()

    def head_redirects(self, head: str, source_crate: str) -> bool:
        """Whether this head segment continues into a crate rather than settling here."""
        return head in {"crate", "self"} or (head in self.crate_names and head != source_crate)

    def redirect_crate(self, head: str, source_crate: str) -> str:
        """Return the crate a redirecting head segment names."""
        return source_crate if head in {"crate", "self"} else head

    def settled_keyword(
        self,
        segments: list[str],
        source_crate: str,
        source_module: str,
    ) -> tuple[str, str] | None:
        """Return the resolution a KEYWORD head settles alone, or None if it redirects.

        One return per resolution rule here and in the two methods below;
        collapsing them would hide which rule resolved the path.
        """
        head = segments[0]
        if head in STANDARD_LIBRARY_CRATES:
            return ("std", head)
        if head == "self" and len(segments) == 1:
            return ("module", source_module)
        if head == "super":
            # This tree is one level deep; `super` from a leaf is the root.
            return ("module", f"{source_crate}::crate")
        if head == "Self":
            return ("unresolved", head)
        return None

    def settled_in_scope(self, head: str, source_crate: str) -> tuple[str, str] | None:
        """Return what an in-scope name settles, or None if the head redirects."""
        if self.head_redirects(head, source_crate):
            return None
        if head in self.by_crate.get(source_crate, {}):
            # Uniform path / in-scope module of this crate.
            return ("module", self.by_crate[source_crate][head])
        return ("foreign_candidate", head)

    def resolve_within_crate(self, target_crate: str, rest: list[str]) -> tuple[str, str]:
        """Resolve the segments after a redirecting head, inside the crate it named."""
        if not rest:
            return ("module", f"{target_crate}::crate")
        first = rest[0]
        table = self.by_crate.get(target_crate, {})
        if first in table:
            return ("module", table[first])
        # An item in the crate root's namespace.  Follow the root's `pub use`
        # re-export to the module that actually defines it; only fall back to
        # the root when the root really is the defining site.
        reexported = self.reexports.get(target_crate, {}).get(first)
        if reexported is not None:
            return ("module", reexported)
        self.unresolved_root_items.add(f"{target_crate}::{first}")
        return ("module", f"{target_crate}::crate")

    def resolve(self, path: str, source_crate: str, source_module: str) -> tuple[str, str]:
        """Resolve a path to a module, a crate, or nothing resolvable.

        The third case is a type, trait, enum variant, primitive or local
        item.

        Returns ("module", identifier) | ("foreign", name) | ("std", name) |
                ("unresolved", first_segment)
        """
        segments = [s for s in path.split("::") if s]
        if not segments:
            return ("unresolved", "")
        head = segments[0]
        settled = self.settled_keyword(segments, source_crate, source_module)
        if settled is None:
            settled = self.settled_in_scope(head, source_crate)
        if settled is not None:
            return settled
        return self.resolve_within_crate(self.redirect_crate(head, source_crate), segments[1:])


# ---------------------------------------------------------------------------
# Surface 4: clippy name resolution for the choke point
# ---------------------------------------------------------------------------


def run_forced_clippy(repository_root: Path) -> str:
    """Run clippy with the ban forced on, and refuse anything but real JSON.

    Forcing the lint overrides item-local `allow`/`expect` and every
    configured lint level, so a suppression cannot hide a call site from
    this extraction.
    """
    environment = dict(os.environ)
    target_directory = os.environ.get("CARGO_TARGET_DIR")
    if target_directory:
        environment["CARGO_TARGET_DIR"] = target_directory
    completed = subprocess.run(
        [
            "/usr/bin/env",
            "cargo",
            "clippy",
            "--all-targets",
            "--quiet",
            "--message-format=json",
            "--",
            "--force-warn",
            "clippy::disallowed_methods",
        ],
        cwd=repository_root,
        capture_output=True,
        text=True,
        env=environment,
        check=False,
    )
    if completed.returncode != 0:
        die(
            "cargo clippy exited "
            f"{completed.returncode}: the tree does not build, so its choke "
            "surface is unobservable and no facts may be emitted.\n"
            f"{completed.stderr[-2000:]}",
        )
    if not completed.stdout.strip():
        die(
            "clippy produced no JSON at all -- the choke surface would be "
            f"empty and every choke check would pass vacuously.\n{completed.stderr[-2000:]}",
        )
    return completed.stdout


def written_at(span: dict[str, Any]) -> dict[str, Any]:
    """Follow a macro expansion chain back to where the call was WRITTEN.

    A macro parked in a sanctioned file must not launder an engine call
    (the round-7 lesson already encoded in scripts/liveness-choke-check.sh).
    """
    while span.get("expansion"):
        span = span["expansion"]["span"]
    return span


def choke_diagnostics(clippy_output: str) -> Iterator[tuple[str, dict[str, Any]]]:
    """Yield (diagnostic text, primary span) for each disallowed_methods report."""
    for line in clippy_output.splitlines():
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        message = record.get("message")
        if not isinstance(message, dict):
            continue
        if (message.get("code") or {}).get("code") != "clippy::disallowed_methods":
            continue
        for span in message.get("spans", []):
            if span.get("is_primary"):
                yield message.get("message", ""), written_at(span)


def choke_call_sites(
    repository_root: Path,
    banned_paths: list[str],
    excluded_ranges: dict[str, list[tuple[int, int]]],
) -> tuple[dict[str, set[str]], dict[str, set[str]], set[str]]:
    """Files that call a banned filesystem primitive, by NAME RESOLUTION."""
    sites: dict[str, set[str]] = {}
    sites_in_test_regions: dict[str, set[str]] = {}
    for text, span in choke_diagnostics(run_forced_clippy(repository_root)):
        file_name = span.get("file_name")
        if not file_name:
            continue
        # `#[cfg(test)]` regions are sanctioned by the choke rule itself
        # (scripts/liveness-choke-check.sh: fsops module, #[cfg(test)]
        # region, or tests/).  Excluding them here keeps the Alloy fact
        # faithful to the rule -- and the count of what was excluded is
        # emitted as a receipt so the exclusion cannot quietly swallow a
        # whole file.
        in_test = inside_excluded_range(excluded_ranges, file_name, span.get("byte_start", -1))
        table = sites_in_test_regions if in_test else sites
        table.setdefault(file_name, set()).add(text)

    # Non-vacuity: the diagnostic wording must actually name banned
    # primitives, otherwise we are counting some other lint's output.
    banned_leaf_names = {p.rsplit("::", 1)[-1] for p in banned_paths}
    observed_names = {
        name
        for texts in list(sites.values()) + list(sites_in_test_regions.values())
        for text in texts
        for name in banned_leaf_names
        if name in text
    }
    if not observed_names:
        die(
            "clippy reported no `disallowed_methods` diagnostic naming any "
            "primitive from scripts/choke-primitives.txt -- the ban is not "
            "firing, so this extraction proves nothing",
        )
    return sites, sites_in_test_regions, observed_names


# ---------------------------------------------------------------------------
# Alloy emission
# ---------------------------------------------------------------------------


def alloy_atom_name(identifier: str) -> str:
    """Turn a module identifier into a legal Alloy atom name."""
    crate_name, _, short = identifier.partition("::")

    def camel(text: str) -> str:
        return "".join(part.capitalize() for part in text.split("_"))

    return f"{camel(crate_name)}_{camel(short)}"


def main() -> None:  # noqa: C901,PLR0912,PLR0915  # a linear extraction pipeline; splitting it would hide the ORDER facts are derived in, which is what the model depends on; same: one branch per recognised construct, and an unrecognised one must be fatal rather than folded into a default; same: the statement count is the number of extracted facts, not tangled control flow
    """Extract the module graph and write the Alloy facts."""
    parser = argparse.ArgumentParser()
    parser.add_argument("--output", required=True)
    parser.add_argument(
        "--no-clippy",
        action="store_true",
        help="skip surface 4; the domain gate never passes this",
    )
    parser.add_argument("--repository-root", default=None)
    arguments = parser.parse_args()

    repository_root = Path(
        arguments.repository_root
        or subprocess.run(
            ["/usr/bin/env", "git", "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip(),
    ).resolve()

    if shutil.which("ast-grep") is None:
        die("ast-grep not on PATH (brew install ast-grep)")

    crate_targets, declared_dependencies, package_name = parse_cargo_manifest(
        repository_root,
    )
    if len(crate_targets) < MINIMUM_CRATES:
        die(f"found {len(crate_targets)} crate targets, expected >= {MINIMUM_CRATES}")
    library_name = crate_targets[0][0]
    locked_packages = parse_cargo_lock(repository_root, package_name)
    if locked_packages is None:
        die("Cargo.lock is absent: the resolved dependency set is unobservable")

    source_paths = ["src"]
    excluded_ranges = test_module_ranges(repository_root, source_paths)
    mod_items = ast_grep_nodes(repository_root, "mod_item", source_paths)
    modules, containment, _file_to_module = build_module_tree(
        repository_root,
        crate_targets,
        excluded_ranges,
        mod_items,
    )
    if len(modules) < MINIMUM_MODULES:
        die(f"found {len(modules)} modules, expected >= {MINIMUM_MODULES}")

    file_to_identifier = {}
    for identifier, file_name in modules.items():
        if file_name in file_to_identifier:
            die(f"two modules claim {file_name}")
        file_to_identifier[file_name] = identifier

    use_nodes = ast_grep_nodes(repository_root, "use_declaration", source_paths)

    # Re-export table, from each crate ROOT's `pub use` declarations only.
    module_short_names: dict[str, dict[str, str]] = {}
    for identifier in modules:
        crate_name, _, short = identifier.partition("::")
        module_short_names.setdefault(crate_name, {})[short] = identifier
    root_files = {path: crate for crate, path, _ in crate_targets}
    reexports: dict[str, dict[str, str]] = {}
    for file_name, start, _end, text in use_nodes:
        if inside_excluded_range(excluded_ranges, file_name, start):
            continue
        maybe_crate_name = root_files.get(file_name)
        if maybe_crate_name is None:
            continue
        crate_name = maybe_crate_name
        if not re.match(r"^\s*pub(\s*\([^)]*\))?\s+use\b", text):
            continue
        for path in expand_use_tree(text):
            segments = [s for s in path.split("::") if s]
            if len(segments) < MINIMUM_PATH_SEGMENTS:
                continue
            head = segments[0]
            if head in ("crate", "self"):
                segments = segments[1:]
                if len(segments) < MINIMUM_PATH_SEGMENTS:
                    continue
                head = segments[0]
            defining = module_short_names.get(crate_name, {}).get(head)
            if defining is not None:
                reexports.setdefault(crate_name, {})[segments[-1]] = defining
    if not reexports.get(library_name):
        die(
            f"crate root of `{library_name}` re-exports nothing -- the re-export "
            "table is empty, which would silently route every root-level item "
            "back to the facade and fabricate cycles",
        )

    resolver = Resolver(
        [extern for _, _, extern in crate_targets if extern is not None],
        modules,
        reexports,
    )

    dependency_edges = set()
    foreign_crates = set()
    glob_imports = []

    for file_name, start, _end, text in use_nodes:
        if inside_excluded_range(excluded_ranges, file_name, start):
            continue
        maybe_identifier = file_to_identifier.get(file_name)
        if maybe_identifier is None:
            die(f"use declaration in unmapped file {file_name}")
        identifier = maybe_identifier
        source_crate = identifier.partition("::")[0]
        for path in expand_use_tree(text):
            resolved_path = path
            if path.endswith("::*") or path == "*":
                glob_imports.append((file_name, path))
                resolved_path = path.rsplit("::", 1)[0] if "::" in path else path
            kind, value = resolver.resolve(resolved_path, source_crate, identifier)
            if kind == "module":
                if value != identifier:
                    dependency_edges.add((identifier, value))
            elif kind == "foreign_candidate":
                # A `use` path head that is neither std, nor a keyword, nor a
                # first-party crate, nor a module in scope, is an external
                # crate.  This is the syntactic half of the zero-dependency
                # proposition; Cargo.lock is the other half.
                foreign_crates.add(value)

    # Inline scoped paths (`crate::fsops::rename(...)`, `ashdb::varint::…`).
    # Only heads that resolve to a known crate or module produce edges: the
    # rest are types, traits, enum variants and primitives.  This can only
    # ADD edges, so it cannot weaken acyclicity or layering.
    for kind_name in ("scoped_identifier", "scoped_type_identifier"):
        for file_name, start, _end, text in ast_grep_nodes(
            repository_root,
            kind_name,
            source_paths,
        ):
            if inside_excluded_range(excluded_ranges, file_name, start):
                continue
            maybe_identifier = file_to_identifier.get(file_name)
            if maybe_identifier is None:
                continue
            identifier = maybe_identifier
            source_crate = identifier.partition("::")[0]
            cleaned = re.sub(r"\s+", "", text)
            if not re.match(r"^[A-Za-z_][A-Za-z0-9_:<>,'&\[\]\s]*$", cleaned):
                continue
            head = cleaned.split("::", 1)[0]
            if (
                head in PATH_KEYWORDS
                or head in STANDARD_LIBRARY_CRATES
                or head in resolver.crate_names
                or head in resolver.by_crate.get(source_crate, {})
            ):
                resolved_kind, value = resolver.resolve(
                    cleaned.split("<")[0],
                    source_crate,
                    identifier,
                )
                if resolved_kind == "module" and value != identifier:
                    dependency_edges.add((identifier, value))

    if len(dependency_edges) < MINIMUM_DEPENDENCY_EDGES:
        die(
            f"found {len(dependency_edges)} dependency edges, expected "
            f">= {MINIMUM_DEPENDENCY_EDGES}",
        )

    # Acknowledged back edges: the normative registry of edges permitted to
    # close a cycle.  A row naming an edge that is not in the real graph is
    # fatal -- the registry describes NOW, never history.
    registry_path = (
        repository_root
        / "verification"
        / "domains"
        / "architecture"
        / "acknowledged-back-edges.txt"
    )
    acknowledged = set()
    for number, raw_line in enumerate(registry_path.read_text().splitlines(), 1):
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if "reason:" not in line:
            die(f"{registry_path}:{number}: registration without a `reason:`")
        edge_text = line.split("reason:", 1)[0].strip()
        if "->" not in edge_text:
            die(f"{registry_path}:{number}: not an `A -> B` edge")
        source, _, target = edge_text.partition("->")
        edge = (source.strip(), target.strip())
        if edge not in dependency_edges:
            die(
                f"{registry_path}:{number}: registers {edge[0]} -> {edge[1]}, "
                "which is not an edge of the extracted graph (stale row: "
                "delete it)",
            )
        acknowledged.add(edge)

    banned_paths = [
        line.strip()
        for line in (repository_root / "scripts" / "choke-primitives.txt").read_text().splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]
    if not banned_paths:
        die("scripts/choke-primitives.txt lists no primitives")

    choke_sites: dict[str, set[str]] = {}
    choke_sites_in_tests: dict[str, set[str]] = {}
    observed_primitive_names: set[str] = set()
    if not arguments.no_clippy:
        choke_sites, choke_sites_in_tests, observed_primitive_names = choke_call_sites(
            repository_root,
            banned_paths,
            excluded_ranges,
        )
        total_files = len(choke_sites) + len(choke_sites_in_tests)
        if total_files < MINIMUM_CHOKE_CALL_SITES:
            die(
                f"clippy reported banned calls in only {total_files} files, "
                f"expected >= {MINIMUM_CHOKE_CALL_SITES}",
            )

    # A call site is either in a first-party module (an architecture fact) or
    # in tests/ (out of the module graph; the choke sanctions it separately).
    calling_modules = set()
    test_tree_sites: set[str] = set()
    for file_name in sorted(choke_sites):
        maybe_identifier = file_to_identifier.get(file_name)
        if maybe_identifier is not None:
            calling_modules.add(maybe_identifier)
        elif file_name.startswith(("tests/", "scripts/")):
            test_tree_sites.add(file_name)
        else:
            die(f"banned-primitive call site in unmapped file {file_name}")

    if not arguments.no_clippy and not calling_modules:
        die(
            "no first-party module outside #[cfg(test)] calls any banned "
            "primitive -- fsops itself must, so the choke surface has gone "
            "silent and `CallsFilesystemPrimitive in ChokeModule` would hold "
            "vacuously",
        )

    # `fsops` is the sanctioned choke module.  Membership is derived from the
    # module NAME, which is what DESIGN.md §6b and the engineering notes R5 name.
    choke_modules = {identifier for identifier in modules if identifier.endswith("::fsops")}
    if not choke_modules:
        die("no module named `fsops` found; the choke proposition is unstatable")

    # The layer of a module is decided by which crate target it belongs to --
    # a fact read off Cargo.toml, not a judgement.  The library IS the engine;
    # a binary target is application code above it.
    layer_of = {}
    for identifier in modules:
        crate_name = identifier.partition("::")[0]
        if crate_name == library_name:
            layer_of[identifier] = "EngineLayer"
        elif crate_name.startswith("chronicle"):
            layer_of[identifier] = "ChronicleLayer"
        else:
            layer_of[identifier] = "CommandLineLayer"

    head_commit = subprocess.run(
        ["/usr/bin/env", "git", "rev-parse", "HEAD"],
        cwd=repository_root,
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()

    lines: list[str] = []
    add = lines.append
    add("// GENERATED BY verification/domains/architecture/scripts/extract-module-graph.py")
    add("// DO NOT EDIT.  Every atom below comes from the real source tree.")
    #
    # Deliberately NO commit hash in this file.  The gate regenerates it and
    # then requires the result to be byte-identical to the committed copy;
    # stamping HEAD in here would make the artefact change on every commit
    # and the drift check could never be green.  Provenance is printed to
    # the gate's stdout and recorded in LEDGER.md, where history belongs
    # (R4: the normative surface describes now, the ledger describes history).
    add(
        f"// crates: {len(crate_targets)}  modules: {len(modules)}  "
        f"dependency edges: {len(dependency_edges)}",
    )
    add(
        f"// banned filesystem primitives listed: {len(banned_paths)}; "
        f"distinct primitives clippy actually reported: {len(observed_primitive_names)}",
    )
    add(f"// #[cfg(test)] regions excluded: {sum(len(v) for v in excluded_ranges.values())}")
    add(f"// glob imports seen: {len(glob_imports)}")
    add(f"// acknowledged back edges registered: {len(acknowledged)}")
    add(
        f"// banned-primitive call sites inside #[cfg(test)] regions "
        f"(sanctioned, excluded): {len(choke_sites_in_tests)} file(s)",
    )
    add("module ModuleDependenciesFacts")
    add("")
    add("open ModuleDependenciesSignatures")
    add("")

    for crate_name, root_path, extern_name in crate_targets:
        add(
            f"// crate {crate_name} rooted at {root_path}"
            + (f" (nameable as `{extern_name}`)" if extern_name else " (binary target)"),
        )
    add("")

    for identifier in sorted(modules):
        atom = alloy_atom_name(identifier)
        add(f"one sig {atom} extends Module {{}} // {modules[identifier]}")
    add("")

    foreign_names = sorted(
        foreign_crates | set(declared_dependencies) | set(locked_packages),
    )
    foreign_atoms = []
    for name in foreign_names:
        atom = "Foreign_" + "".join(p.capitalize() for p in re.split(r"[-_]", name))
        foreign_atoms.append(atom)
        add(f"one sig {atom} extends ForeignCrate {{}} // {name}")
    if not foreign_names:
        add("// No ForeignCrate atoms: Cargo.toml declares no dependency,")
        add("// Cargo.lock resolves no other package, and no `use` path head")
        add("// names a crate that is neither std nor first-party.")
    add("")

    add("fact GeneratedGraph {")
    for identifier in sorted(modules):
        atom = alloy_atom_name(identifier)
        targets = sorted(alloy_atom_name(t) for (s, t) in dependency_edges if s == identifier)
        add(f"  {atom}.dependsOn = " + (" + ".join(targets) if targets else "none"))
    add("")
    for identifier in sorted(modules):
        add(f"  {alloy_atom_name(identifier)}.layer = {layer_of[identifier]}")
    add("")
    parents: dict[str, list[str]] = {}
    for parent, child in containment:
        parents.setdefault(parent, []).append(child)
    for identifier in sorted(modules):
        children = sorted(alloy_atom_name(c) for c in parents.get(identifier, []))
        add(
            f"  {alloy_atom_name(identifier)}.contains = "
            + (" + ".join(children) if children else "none"),
        )
    add("")
    for identifier in sorted(modules):
        targets = sorted(alloy_atom_name(t) for (s, t) in acknowledged if s == identifier)
        add(
            f"  {alloy_atom_name(identifier)}.acknowledgedBackEdge = "
            + (" + ".join(targets) if targets else "none"),
        )
    add("")
    # `abstract` alone does NOT pin a sig that has no children: Alloy will
    # invent ForeignCrate atoms up to the scope and every `no ForeignCrate`
    # check comes out SAT for a reason unrelated to the code (observed while
    # building this model).  The set is therefore pinned explicitly, exactly
    # like every other relation in this file.
    add(
        "  ForeignCrate = " + (" + ".join(foreign_atoms) if foreign_atoms else "none"),
    )
    add(
        "  CrateRoot = "
        + " + ".join(
            sorted(alloy_atom_name(f"{crate}::crate") for crate, _, _ in crate_targets),
        ),
    )
    add(
        "  ChokeModule = "
        + (" + ".join(sorted(alloy_atom_name(m) for m in choke_modules)) or "none"),
    )
    add(
        "  CallsFilesystemPrimitive = "
        + (" + ".join(sorted(alloy_atom_name(m) for m in calling_modules)) or "none"),
    )
    add("}")
    add("")
    add("// --- extraction receipts (comments, for the ledger) ---")
    for item in sorted(resolver.unresolved_root_items):
        add(f"// root-namespace item with no re-export found, edge kept on the facade: {item}")
    for file_name in sorted(choke_sites_in_tests):
        add(f"// banned-primitive call site in a #[cfg(test)] region: {file_name}")
    # Call sites under tests/ are deliberately NOT listed in this artefact.
    # They are outside the module graph and participate in no assertion, but
    # they belong to another domain's files: listing them made this generated
    # file change whenever a sibling session added a test, so the gate's
    # "committed facts match the regenerated ones" check reddened for work
    # that has nothing to do with the architecture (observed 2026-08-20, live
    # at head).  The artefact is a function of exactly the inputs the model
    # reasons about; the enumeration goes to stdout instead.  Classification
    # is unchanged -- a banned call in an unmapped, non-tests file is still
    # fatal.
    for file_name, path in sorted(glob_imports):
        add(f"// glob import: {file_name}: {path}")
    add("")

    output_path = Path(arguments.output)
    output_path.parent.mkdir(parents=True, exist_ok=True)
    # Stream into a neighbour, then rename(2) -- the same publish discipline
    # the chronicle restore path is held to, now applied to the artefact
    # that verifies it.  See the sibling extractor for the full reasoning
    # and for why the leftover is deliberately not git-ignored.
    staging = output_path.with_name(f".{output_path.name}.staged")
    staging.write_text("\n".join(lines) + "\n")
    staging.replace(output_path)

    print(f"extract-module-graph: source tree at HEAD {head_commit or '(unknown)'}")
    if test_tree_sites:
        print(
            f"extract-module-graph: {len(test_tree_sites)} file(s) under tests/ "
            "call a banned primitive (outside the module graph, sanctioned by "
            "the choke rule): " + ", ".join(sorted(test_tree_sites)),
        )
    print(
        f"extract-module-graph: {len(crate_targets)} crates, {len(modules)} modules, "
        f"{len(dependency_edges)} dependency edges, "
        f"{len(calling_modules)} module(s) calling banned primitives, "
        f"{len(foreign_crates | set(declared_dependencies) | set(locked_packages))} "
        f"foreign crate(s) -> {output_path}",
    )


if __name__ == "__main__":
    main()
