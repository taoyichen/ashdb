#!/usr/bin/env python3
"""Shared skeleton for the verification domains' mutation-fixture suites.

WHY THIS IS HERE AND NOT IN A DOMAIN.  A gate nobody has watched turn red
does not exist (R3), so every domain runs mutation fixtures: mutate a
sandbox copy of the tree, re-extract, and require a NAMED assertion to
redden.  The architecture and chronicle domains each grew their own copy of
that driver, the copies diverged to 15 KB against 20 KB, and nothing was
looking.  Two owners of one idea is drift with a delay fuse -- the same
judgement that kept the Alloy closure checkers from being copied, applied
after the fact to a place where the copying had already happened.

Shared tooling belongs to pipeline (the session contract 7c), so it lives here.

WHAT IS SHARED, AND WHAT DELIBERATELY IS NOT.  Every function below was
merged after diffing the two copies FUNCTION BY FUNCTION, with neither
treated as canonical.  tree_digest, build_sandbox and replace_exactly_once
were semantically identical and had drifted only in prose; the fuller
comments won, because they record why the code is shaped as it is.
run_extraction, run_alloy and the driver differed only by hardcoded domain
constants and by what each fixture KIND does after a mutation.  Nothing was
unmergeable, so nothing stayed duplicated.

Domains supply their own FIXTURES table and a HarnessConfiguration.  Those
are genuinely per-domain: they name that domain's assertions and mutate
that domain's files.

MODULE NAME uses underscores, unlike its neighbours' hyphens, because it is
imported rather than executed.
"""

import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import dataclass, field
from pathlib import Path

# --- import-time self-location assertion (supervisor, 2026-08-20) --------
#
# Domain files reach this module with sys.path.insert(0, <parents[3]>/scripts).
# That path is computed from the IMPORTING file's location, so moving a
# domain's scripts directory silently changes which harness loads -- and if
# none is found there, Python does not fail: it falls through to whatever
# else is on sys.path and imports some other file of the same name.  A
# silently-substituted harness is a fail-open in the one place every
# domain's red evidence passes through.
#
# s3 identified this and deliberately did NOT add an environment override
# for the harness location, on the grounds that a variable redirecting
# which harness loads is exactly the kind of bypass this campaign keeps
# removing.  Correct, and it left the hard edge to be closed here: the
# module asserts where it actually resolved to.  There is no way to satisfy
# this except by being the real file.
_RESOLVED = Path(__file__).resolve()
if _RESOLVED.parent.name != "scripts" or _RESOLVED.parent.parent.name != "verification":
    msg = (
        "domain_fixture_harness imported from "
        f"{_RESOLVED} -- expected <repo>/verification/scripts/.  A domain's "
        "sys.path manipulation resolved to a different file of this name; "
        "refusing to run red-evidence fixtures against a substituted harness."
    )
    raise ImportError(
        msg,
    )


@dataclass(frozen=True)
class KindSpecification:
    """What a fixture kind does after its mutation is applied.

    Three independent booleans rather than a name per behaviour: the two
    domains between them already needed five combinations, and naming each
    one separately is how the two drivers drifted in the first place.
    """

    compiles_rust: bool = False
    reextracts: bool = False
    expects_extractor_to_die: bool = False


@dataclass
class HarnessConfiguration:
    domain: str
    # Repository-relative paths copied into each sandbox.
    sandbox_contents: list[str]
    # Repository-relative paths hashed before and after the whole run.
    integrity_paths: list[str]
    # Repository-relative path of this domain's fact extractor.
    extractor: str
    # Repository-relative path the extractor writes.
    facts_relative: str
    # Repository-relative path of the Alloy model whose verdicts are read.
    model_relative: str
    # Every command the receipt must contain, so a fixture can never be
    # attributed to an assertion that did not run.
    expected_commands: list[str]
    kinds: dict[str, KindSpecification]
    extractor_arguments: list[str] = field(default_factory=list)
    # Set when the extractor shells out to cargo and needs its own target
    # directory; harmless when it does not.
    isolate_cargo_target: bool = True


def tree_digest(root: Path, relative_paths: list[str]) -> str:
    """sha256 over the bytes and names of every file under the given paths."""
    accumulator = hashlib.sha256()
    for relative in sorted(relative_paths):
        base = root / relative
        files = [base] if base.is_file() else sorted(p for p in base.rglob("*") if p.is_file())
        for path in files:
            accumulator.update(str(path.relative_to(root)).encode())
            accumulator.update(b"\0")
            accumulator.update(path.read_bytes())
            accumulator.update(b"\0")
    return accumulator.hexdigest()


def build_sandbox(repository_root: Path, sandbox: Path, sandbox_contents: list[str]) -> None:
    """Copy the named paths into the sandbox, TRACKED FILES ONLY.

    Tracked-only is the point, and s3 measured why (2026-08-20).  Copying a
    directory wholesale drags in whatever a sibling session has uncommitted
    there: a half-written tests/format_corpus.rs from s1 made architecture's
    fixtures die with "the tree does not build", and stray .gitkeep mtimes
    moved chronicle's integrity digest mid-run.  Three false reds, none
    belonging to the domain that saw them.

    With tracked-only, every sandbox is HEAD plus that domain's own
    mutation -- the property the fixtures already relied on, now enforced
    rather than assumed.  Same family as CONTRACT 7b (a generated artefact
    must be a function of the inputs its model reasons about), one layer
    down: a sandbox must be too.
    """
    listing = subprocess.run(  # noqa: S603, S607
        ["git", "ls-files"],
        cwd=repository_root,
        capture_output=True,
        text=True,
        check=True,
    )
    tracked = set(listing.stdout.split())
    for relative in sandbox_contents:
        source = repository_root / relative
        destination = sandbox / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        if source.is_dir():
            prefix = relative.rstrip("/") + "/"
            for path in sorted(tracked):
                if path.startswith(prefix):
                    target = sandbox / path
                    target.parent.mkdir(parents=True, exist_ok=True)
                    shutil.copy2(repository_root / path, target)
        elif relative in tracked:
            shutil.copy2(source, destination)
        else:
            message = f"build_sandbox: {relative} is not tracked; a sandbox must equal HEAD"
            raise RuntimeError(message)


def replace_exactly_once(path: Path, old: str, new: str) -> None:
    text = path.read_text()
    count = text.count(old)
    if count != 1:
        msg = (
            f"fixture target not unique in {path}: expected 1 occurrence of "
            f"{old!r}, found {count}.  A bulk edit or a refactor moved it -- "
            "this repository's recorded failure mode for silent text "
            "substitution.  Fix the fixture, do not weaken the assertion."
        )
        raise SystemExit(
            msg,
        )
    intended = text.replace(old, new)
    path.write_text(intended)
    # Read back and compare against the INTENDED bytes.  Checking "new is
    # present and old is absent" instead looks right and is wrong for any
    # fixture that INSERTS around its anchor -- the anchor legitimately
    # survives, and the check then reports a landed edit as failed.
    if path.read_text() != intended:
        msg = f"fixture did not land in {path}"
        raise SystemExit(msg)


def run_extraction(
    repository_root: Path, sandbox: Path, configuration: HarnessConfiguration
) -> subprocess.CompletedProcess[str]:
    # The extractor is run FROM THE REPOSITORY and pointed at the sandbox
    # with --repository-root.  Resolving it inside the sandbox instead would
    # require every domain to copy its own scripts in, and would silently
    # test whatever stale copy landed there.
    command = [
        sys.executable,
        str(repository_root / configuration.extractor),
        "--output",
        str(sandbox / configuration.facts_relative),
        "--repository-root",
        str(sandbox),
        *configuration.extractor_arguments,
    ]
    environment = dict(os.environ)
    if configuration.isolate_cargo_target:
        environment["CARGO_TARGET_DIR"] = str(sandbox / "target")
    return subprocess.run(command, capture_output=True, text=True, env=environment)


def run_cargo_check(sandbox: Path) -> subprocess.CompletedProcess[str]:
    environment = dict(os.environ)
    environment["CARGO_TARGET_DIR"] = str(sandbox / "target")
    return subprocess.run(
        ["cargo", "check", "--bins", "--quiet"],
        cwd=sandbox,
        capture_output=True,
        text=True,
        env=environment,
    )


def run_alloy(
    sandbox: Path, output_directory: Path, configuration: HarnessConfiguration
) -> dict[str, str]:
    model = sandbox / configuration.model_relative
    completed = subprocess.run(
        ["alloy", "exec", "-f", "-o", str(output_directory), str(model)],
        capture_output=True,
        text=True,
    )
    receipt = output_directory / "receipt.json"
    if not receipt.exists():
        msg = f"alloy produced no receipt for {model}:\n{completed.stdout}\n{completed.stderr}"
        raise SystemExit(
            msg,
        )
    commands = json.loads(receipt.read_text())["commands"]
    verdicts = {}
    for name, record in commands.items():
        solutions = record.get("solution") or []
        verdicts[name] = "sat" if any(s.get("instances") for s in solutions) else "unsat"
    missing = sorted(set(configuration.expected_commands) - set(verdicts))
    if missing:
        msg = (
            f"receipt is missing commands {missing}: the fixture cannot be "
            "attributed to an assertion that never ran"
        )
        raise SystemExit(
            msg,
        )
    return verdicts


# A fixture is (description, kind, mutate, expected_sat) -- read off the
# unpacking at the loop below rather than guessed.  My first annotation here
# said list[dict[str, object]] and mypy's downstream errors were the
# evidence: `mutate` came back not-callable and the expected_sat comparison
# was flagged non-overlapping, making the PASS branch unreachable.  A wrong
# annotation does not merely fail to help; it teaches the checker to
# disbelieve correct code.
Fixture = tuple[str, str, Callable[[Path], None], set[str] | None]


def run_fixture_suite(configuration: HarnessConfiguration, fixtures: Sequence[Fixture]) -> int:
    """Drive one domain's fixtures.  Returns a process exit status."""
    repository_root = Path(
        subprocess.run(
            ["git", "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip(),
    ).resolve()

    unknown = sorted({kind for _d, kind, _m, _e in fixtures} - set(configuration.kinds))
    if unknown:
        print(f"fixture kinds with no specification: {unknown}", file=sys.stderr)
        return 1

    digest_before = tree_digest(repository_root, configuration.integrity_paths)
    print(f"  repository digest before: {digest_before}")

    failures = []
    for description, kind, mutate, expected_sat in fixtures:
        specification = configuration.kinds[kind]
        print(f"\n  === fixture: {description} ===")
        prefix = f"ashdb-{configuration.domain}-fixture-"
        with tempfile.TemporaryDirectory(prefix=prefix) as scratch:
            sandbox = Path(scratch) / "tree"
            sandbox.mkdir()
            build_sandbox(repository_root, sandbox, configuration.sandbox_contents)

            # CONTROL: the untouched sandbox must be entirely green, or a red
            # below would not be attributable to the mutation.
            completed = run_extraction(repository_root, sandbox, configuration)
            if completed.returncode != 0:
                failures.append(f"{description}: CONTROL extraction failed\n{completed.stderr}")
                print(f"    FAIL control extraction: {_reason(completed.stderr, sandbox)}")
                continue
            control = run_alloy(sandbox, Path(scratch) / "control-out", configuration)
            control_sat = {n for n, v in control.items() if v == "sat"}
            if control_sat:
                failures.append(
                    f"{description}: CONTROL sandbox is already red: {sorted(control_sat)}",
                )
                print(f"    FAIL control: sandbox red before mutation: {sorted(control_sat)}")
                continue
            print(f"    control: all {len(control)} assertions unsat")

            mutate(sandbox)

            if specification.compiles_rust:
                build = run_cargo_check(sandbox)
                if build.returncode != 0:
                    failures.append(
                        f"{description}: the mutated tree does not compile, so it is "
                        f"not a state the code could really be in\n{build.stderr[-1500:]}",
                    )
                    print(f"    FAIL cargo check: {build.stderr.strip()[-300:]}")
                    continue
                print("    mutated tree compiles")

            if specification.reextracts:
                completed = run_extraction(repository_root, sandbox, configuration)
                if specification.expects_extractor_to_die:
                    if completed.returncode == 0:
                        failures.append(
                            f"{description}: the extractor accepted a state it was "
                            "not written for instead of dying",
                        )
                        print("    FAIL: extractor did not die")
                    else:
                        print(f"    PASS: extractor died -- {_reason(completed.stderr, sandbox)}")
                    continue
                if completed.returncode != 0:
                    failures.append(
                        f"{description}: extraction failed after mutation\n{completed.stderr}",
                    )
                    print(
                        f"    FAIL extraction after mutation: {_reason(completed.stderr, sandbox)}"
                    )
                    continue

            # Only the extractor-dies kinds legitimately carry no expected
            # SAT set, and they have all `continue`d by now.  Reaching here
            # with None is a fixture-table mistake, so say so and attribute
            # it, rather than crashing three lines down inside sorted().
            # This guard is also what lets the annotation stay honest: the
            # alternative was a cast, and a cast would put the wrong type
            # back -- see the note above `Fixture`, where exactly that cost
            # this repository a PASS branch it could never reach.
            if expected_sat is None:
                failures.append(
                    f"{description}: reached the assertion comparison with no "
                    f"expected SAT set, though kind {kind!r} declares "
                    f"expects_extractor_to_die={specification.expects_extractor_to_die}",
                )
                print("    FAIL: fixture declares no expected SAT set")
                continue

            mutated = run_alloy(sandbox, Path(scratch) / "mutated-out", configuration)
            observed_sat = {n for n, v in mutated.items() if v == "sat"}
            for name in configuration.expected_commands:
                print(f"      {'SAT ' if mutated[name] == 'sat' else 'unsat'} {name}")
            if observed_sat == expected_sat:
                print(f"    PASS: reddened exactly {sorted(expected_sat)}")
            else:
                failures.append(
                    f"{description}: expected SAT {sorted(expected_sat)}, "
                    f"observed {sorted(observed_sat)}",
                )
                print(
                    f"    FAIL: expected SAT {sorted(expected_sat)}, "
                    f"observed {sorted(observed_sat)}",
                )

    digest_after = tree_digest(repository_root, configuration.integrity_paths)
    print(f"\n  repository digest after:  {digest_after}")
    if digest_after != digest_before:
        failures.append(
            f"the repository tree changed while running the fixtures: "
            f"{digest_before} -> {digest_after}",
        )

    if failures:
        print("\nFAIL: mutation fixtures did not behave as declared:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(f"\n  all {len(fixtures)} mutation fixture(s) behaved as declared")
    return 0


def _reason(text: str, sandbox: Path) -> str:
    """The REASON a subprocess failed, not a prefix of it.

    These messages begin with an absolute sandbox path, so a short
    truncation shows the path and hides the cause -- a chronicle fixture
    once read as 'died of a missing file' when it had died of the condition
    under test.  A read-back that does not cover the field being reported is
    not a read-back.
    """
    return text.strip().replace(str(sandbox), "<sandbox>")
