#!/usr/bin/env python3
"""Verify chronicle's crash-state model, and watch each mutation fail.

The base model must satisfy all three properties.  Each mutation must break
EXACTLY the property it is declared to break -- a mutation that breaks
nothing has not been applied, and a mutation that breaks everything is not
telling you which mechanism carried the property.

TWO SELF-CHECKS, because this runner has already been wrong once:

  1. THE DEFINE REACHED THE MODEL.  Promela's preprocessor is run by SPIN,
     not by the C compiler.  Passing -D to gcc compiles a pan.c that was
     generated from the UNMUTATED model: every mutation then reports
     "errors: 0" and the whole fixture set looks green while testing
     nothing.  That is exactly what happened on the first run here.  So the
     generated pan.c is hashed, and a mutation whose pan.c is identical to
     the base one is a hard failure regardless of any verification result.

  2. THE VERDICT IS CROSS-CHECKED.  pan exits 0 whether or not it found a
     counterexample, so the exit code carries no verdict.  The `errors: N`
     count and the presence of a .trail file must agree; if they disagree
     the parse is wrong and the run fails rather than picking one.

AND THE BINDING, without which the two self-checks above only prove the
model is a consistent story: the model is HAND-WRITTEN, so its publish
order is a claim ABOUT src/bin/chronicle/repository.rs that nothing used to
check.  Before verifying anything, this runner makes the ordinary extractor
re-read the real source and report which of the model's premises still hold
there -- the extractor DIES on one that does not -- and reconciles that set
against the premises these properties lean on, in both directions.  A model
whose premises are unestablished cannot produce a meaningful green
(the session contract section 3).
"""

import hashlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

MODEL = "chronicle-crash-states.pml"
EXTRACTOR = "extract-chronicle-facts.py"

# property -> the extracted premises it leans on.  Reconciled against what
# the extractor actually established, IN BOTH DIRECTIONS: a premise the
# extractor stops checking and a premise it starts checking that no property
# here accounts for are both failures, so the two tables cannot drift.
#
# ContentPublishedByTemporaryThenRename is a DERIVED row and is marked as
# such in the ledger: its two inputs (the O_EXCL temporary and the rename)
# are fence steps the extractor already dies on further up, so it cannot be
# observed red at the premise loop.  It is listed anyway because the
# alternative -- P2 with an empty premise tuple -- would read as "P2 leans
# on nothing extracted", which is false.
PROPERTY_PREMISES = {
    "PublishedCommitIsAlwaysSupported": (
        "BlobsDurableBeforeCommitRecord",
        "TreeDurableBeforeCommitRecord",
        "NoBatchPublishedAfterCommitRecord",
    ),
    "TargetNameNeverHoldsPartialContent": ("ContentPublishedByTemporaryThenRename",),
    "ReaperNeverDeletesALiveTemporary": (
        "TemporaryNameCarriesItsOwner",
        "ReaperIgnoresTheOwnerInTheName",
    ),
}

# One source for the property names, reconciled against the model's own
# `ltl` claims below -- otherwise a fourth property added to the .pml would
# simply never be verified here, and this table's silence would read as
# "there are three".
PROPERTIES = list(PROPERTY_PREMISES)

LTL_CLAIM = re.compile(r"^\s*ltl\s+(\w+)\s*\{", re.MULTILINE)

# mutation -> the single property it must break
MUTATIONS = {
    "PUBLISH_COMMIT_BEFORE_TREE": "PublishedCommitIsAlwaysSupported",
    "WRITE_DIRECTLY_TO_TARGET": "TargetNameNeverHoldsPartialContent",
    "TWO_CONCURRENT_RESTORERS": "ReaperNeverDeletesALiveTemporary",
}

ERROR_COUNT = re.compile(r"errors:\s*(\d+)")


def build(workspace: Path, model_path: Path, define: str | None = None) -> str:
    """Spin -a (with the define, if any) then compile pan; return pan.c digest."""
    for stale in list(workspace.glob("pan*")) + list(workspace.glob("*.trail")):
        stale.unlink()
    # `/usr/bin/env` for the same reason as the compile below, and for one
    # more: ruff cannot see argv[0] when the list is built up in pieces, so
    # a bare "spin" here was a partial executable path that the instrument
    # structurally could not report.  The suppression count was lower than
    # the danger count at this site, which is the worse of the two errors.
    command = ["/usr/bin/env", "spin"]
    if define:
        command.append(f"-D{define}")
    command += ["-a", str(model_path.name)]
    generated = subprocess.run(command, cwd=workspace, capture_output=True, text=True, check=False)  # noqa: S603  # the argv is built here from repository paths, never from user input
    pan_source = workspace / "pan.c"
    if not pan_source.exists():
        msg = f"spin produced no pan.c:\n{generated.stdout}\n{generated.stderr}"
        raise SystemExit(msg)
    compiled = subprocess.run(
        ["/usr/bin/env", "gcc", "-O2", "-o", "pan", "pan.c"],
        cwd=workspace,
        capture_output=True,
        text=True,
        check=False,
    )
    if compiled.returncode != 0:
        msg = f"compiling pan failed:\n{compiled.stderr}"
        raise SystemExit(msg)
    return hashlib.sha256(pan_source.read_bytes()).hexdigest()


def established_premises(workspace: Path) -> set[str]:
    """Re-extract from the real source; return the premises that still hold.

    The extractor is this domain's fail-closed boundary.  It refuses to
    describe a source tree whose publish order the crash model no longer
    describes, so a reordering of repository.rs stops this runner BEFORE it
    verifies anything -- rather than leaving it verifying an order the code
    has abandoned.
    """
    scripts = Path(__file__).resolve().parent
    root = scripts.parents[3]
    premises_path = workspace / "crash-premises.txt"
    completed = subprocess.run(  # noqa: S603  # the argv is built here from repository paths, never from user input
        [
            sys.executable,
            str(scripts / EXTRACTOR),
            "--repository-root",
            str(root),
            "--output",
            str(workspace / "facts-for-premises.als"),
            "--crash-premises",
            str(premises_path),
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        msg = (
            "the extractor refuses to describe the current source, so this "
            "model has no established premises to verify against:\n"
            f"{completed.stdout}{completed.stderr}"
        )
        raise SystemExit(msg)
    if not premises_path.exists():
        msg = f"the extractor exited 0 but wrote no {premises_path.name}"
        raise SystemExit(msg)
    return {line.strip() for line in premises_path.read_text().splitlines() if line.strip()}


def verify(workspace: Path, property_name: str) -> bool:
    """Return True when the property HOLDS (no counterexample)."""
    for stale in workspace.glob("*.trail"):
        stale.unlink()
    completed = subprocess.run(  # noqa: S603  # the argv is built here from repository paths, never from user input
        ["./pan", "-a", "-N", property_name],
        cwd=workspace,
        capture_output=True,
        text=True,
        check=False,
    )
    matches = ERROR_COUNT.findall(completed.stdout)
    if not matches:
        msg = (
            f"cannot find an error count in pan's output for {property_name}:\n"
            f"{completed.stdout[-2000:]}"
        )
        raise SystemExit(
            msg,
        )
    errors = int(matches[-1])
    trails = list(workspace.glob("*.trail"))
    if (errors > 0) != bool(trails):
        msg = (
            f"{property_name}: pan reported errors={errors} but "
            f"{len(trails)} trail file(s) -- the two disagree, so this "
            "runner cannot say what happened"
        )
        raise SystemExit(
            msg,
        )
    return errors == 0


def reconcile_ltl_claims(model_path: Path) -> None:
    """Refuse unless the model's `ltl` claims are exactly this runner's table."""
    claimed = set(LTL_CLAIM.findall(model_path.read_text()))
    if claimed == set(PROPERTIES):
        return
    msg = (
        "the model's ltl claims and this runner's property table "
        "disagree, so something would go unverified:\n"
        f"  in the model, not verified here: {sorted(claimed - set(PROPERTIES))}\n"
        f"  verified here, not in the model: {sorted(set(PROPERTIES) - claimed)}"
    )
    raise SystemExit(msg)


def reconcile_premises(workspace: Path) -> set[str]:
    """Refuse unless the premises the model leans on are the ones re-extracted."""
    established = established_premises(workspace)
    declared = {premise for row in PROPERTY_PREMISES.values() for premise in row}
    if established != declared:
        msg = (
            "the model's premises and the extractor's disagree, so this "
            "model is not known to be about the current code:\n"
            f"  the model leans on, but the extractor did not establish: "
            f"{sorted(declared - established)}\n"
            f"  the extractor established, but no property accounts for: "
            f"{sorted(established - declared)}"
        )
        raise SystemExit(msg)
    print(f"  {len(established)} premises re-established from the real source:")
    for name in PROPERTIES:
        print(f"    {name} <- {', '.join(PROPERTY_PREMISES[name])}")
    return declared


def verify_base_model(workspace: Path, model_path: Path) -> tuple[str, list[str]]:
    """Verify every property against the unmutated model; return pan.c's digest."""
    digest = build(workspace, model_path)
    failures = []
    print("  base model:")
    for name in PROPERTIES:
        holds = verify(workspace, name)
        print(f"    {'holds ' if holds else 'FAILS '} {name}")
        if not holds:
            failures.append(f"base model: {name} does not hold")
    return digest, failures


def verify_mutation(
    workspace: Path,
    model_path: Path,
    mutation: str,
    base_digest: str,
) -> list[str]:
    """Watch one mutation break its own property and leave the others alone."""
    expected_broken = MUTATIONS[mutation]
    print(f"  mutation -D{mutation} (must break {expected_broken}):")
    if build(workspace, model_path, define=mutation) == base_digest:
        print("    FAIL: define did not reach spin (pan.c unchanged)")
        return [
            (
                f"{mutation}: the generated pan.c is byte-identical to the "
                "base one, so the define never reached the model -- every "
                "verification below would be about the UNMUTATED model"
            ),
        ]
    failures = []
    for name in PROPERTIES:
        holds = verify(workspace, name)
        should_hold = name != expected_broken
        print(
            f"    {'ok  ' if holds == should_hold else 'FAIL'} {name}: "
            f"{'holds' if holds else 'fails'}",
        )
        if holds != should_hold:
            failures.append(
                f"{mutation}: {name} "
                f"{'held' if holds else 'failed'} but should have "
                f"{'held' if should_hold else 'failed'}",
            )
    return failures


def main() -> int:
    """Verify the crash model, then watch each mutation break its property."""
    for tool in ("spin", "gcc"):
        if shutil.which(tool) is None:
            print(f"{tool} is not on PATH", file=sys.stderr)
            return 1

    model_path = Path(__file__).resolve().parents[1] / "models" / "promela" / MODEL
    if not model_path.exists():
        print(f"{model_path} is missing", file=sys.stderr)
        return 1

    failures = []
    with tempfile.TemporaryDirectory(prefix="ashdb-chronicle-promela-") as scratch:
        workspace = Path(scratch)
        shutil.copy2(model_path, workspace / model_path.name)
        reconcile_ltl_claims(model_path)
        declared = reconcile_premises(workspace)
        base_digest, base_failures = verify_base_model(workspace, model_path)
        failures.extend(base_failures)
        for mutation in MUTATIONS:
            failures.extend(verify_mutation(workspace, model_path, mutation, base_digest))

    if failures:
        print("\nFAIL: crash model did not behave as declared:", file=sys.stderr)
        for failure in failures:
            print(f"  - {failure}", file=sys.stderr)
        return 1
    print(
        f"\n  all {len(PROPERTIES)} properties hold on the base model over "
        f"{len(declared)} premises re-established from the real source; "
        f"each of the {len(MUTATIONS)} mutations broke exactly the "
        "declared one",
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
