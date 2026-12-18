#!/usr/bin/env python3
"""Mutation fixtures for the architecture domain gate (constitution R3).

A gate nobody has watched turn red does not exist.  This script keeps that
observation MECHANICAL and repeatable instead of a one-off demonstration in
a transcript that the next session cannot re-run.

Five fixtures, in two classes:

  CODE-LEVEL (the binding evidence).  One line of real Rust, or one line of
  Cargo.toml, is changed; the graph is re-extracted from that source by the
  ordinary extractor; a NAMED assertion must turn SAT.  This is what proves
  the chain source -> extraction -> Alloy is actually connected, rather than
  the model and the code each being internally consistent about different
  worlds.

  FACT-LEVEL (weaker; proves only that the checker computes).  The generated
  facts are edited directly.  Kept because one of the two is about the
  extractor and the other is about the analyser, and a break in either would
  otherwise be silent.

Every fixture is applied in a SANDBOX COPY of the tree, never in the
repository itself.  Four sessions share one working tree (see
the session contract); a script that mutates src/ in place, even
briefly, can have its mutation captured by another session's `git add`.
The sandbox costs a directory copy and removes that hazard entirely.  The
real tree is hashed before and after anyway, and a difference is fatal.

Each fixture also runs a CONTROL first: the unmutated sandbox must be fully
green.  Without it, a SAT verdict could come from the sandbox being broken
rather than from the mutation -- red for the wrong reason still counts as
not having observed the mechanism.
"""

import re
import sys
from pathlib import Path

# Paths a sandbox needs in order to be extractable and clippy-able.
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "scripts"))
from domain_fixture_harness import (
    HarnessConfiguration,
    KindSpecification,
    replace_exactly_once,
    run_fixture_suite,
)

SANDBOX_CONTENTS = [
    "Cargo.toml",
    "Cargo.lock",
    "clippy.toml",
    "src",
    # tests/ is 196 KB and must be present: `cargo clippy --all-targets`
    # lints it, and the extractor's non-vacuity bound on the number of files
    # reporting a banned call is calibrated on the whole tree.  A sandbox
    # missing it is not a faithful copy.
    "tests",
    "scripts/choke-primitives.txt",
    "verification/domains/architecture/acknowledged-back-edges.txt",
    "verification/domains/architecture/models/alloy/ModuleDependencies.als",
    "verification/domains/architecture/models/alloy/ModuleDependenciesSignatures.als",
]

# Files whose bytes must be unchanged by this script.
INTEGRITY_PATHS = ["src", "Cargo.toml", "Cargo.lock", "clippy.toml"]

ALL_ASSERTIONS = [
    "ArchitectureA1_ModuleGraphHasNoUnregisteredCycle",
    "ArchitectureA2_AcknowledgedBackEdgesAreRealEdges",
    "ArchitectureA3_EngineDependsOnNothingAbove",
    "ArchitectureA4_ApplicationsDependOnlyOnEngineOrThemselves",
    "ArchitectureA5_FilesystemPrimitivesOnlyViaChokeModules",
    "ArchitectureA6_ChokeModuleIsUniquePerCrate",
    "ArchitectureA7_NoExternalCrates",
    "ArchitectureA8_ContainmentIsAForest",
]


# --- fixtures --------------------------------------------------------------
# Each returns (description, mutate(sandbox) -> None, expected SAT set, uses_clippy)


def fixture_code_choke(sandbox: Path) -> None:
    """Call a banned filesystem primitive outside a choke module."""
    path = sandbox / "src/bin/chronicle/repository.rs"
    replace_exactly_once(
        path,
        'let _ = crate::fsops::remove_file(&temp, "chronicle restore own-pid temp cleanup");',
        "let _ = std::fs::remove_file(&temp);",
    )


def fixture_code_cycle(sandbox: Path) -> None:
    """Introduce a module cycle between chronicle's sha256 and repository."""
    path = sandbox / "src/bin/chronicle/sha256.rs"
    replace_exactly_once(
        path,
        "const INITIAL_STATE: [u32; 8] = [",
        "pub type MutationProbeAlias = crate::repository::DynError;\n\n"
        "const INITIAL_STATE: [u32; 8] = [",
    )


def fixture_code_external_dependency(sandbox: Path) -> None:
    """Add a path dependency to Cargo.toml.

    A path dependency on a crate generated inside the sandbox: this exercises
    the real manifest surface while staying entirely offline.
    """
    vendored = sandbox / "vendor" / "mutation_probe_crate"
    (vendored / "src").mkdir(parents=True)
    (vendored / "Cargo.toml").write_text(
        '[package]\nname = "mutation_probe_crate"\nversion = "0.1.0"\n'
        'edition = "2021"\n\n[dependencies]\n',
    )
    (vendored / "src" / "lib.rs").write_text("pub fn probe() {}\n")
    replace_exactly_once(
        sandbox / "Cargo.toml",
        "[dependencies]\n",
        '[dependencies]\nmutation_probe_crate = { path = "vendor/mutation_probe_crate" }\n',
    )


def fixture_facts_reverse_dependency(sandbox: Path) -> None:
    """Make an engine module depend on a chronicle module.

    ChronicleBinary_Sha256 has no outgoing edges, so this violates the
    layering direction WITHOUT also creating a cycle: the fixture stays
    attributable to exactly one assertion.
    """
    path = sandbox / "verification/domains/architecture/models/alloy/ModuleDependenciesFacts.als"
    replace_exactly_once(
        path,
        "Ashdb_Error.dependsOn = none",
        "Ashdb_Error.dependsOn = ChronicleBinary_Sha256",
    )


def fixture_facts_vacuous_corpus(sandbox: Path) -> None:
    """Empty the choke surface so the corpus goes degenerate.

    If the extractor ever emitted an empty choke surface, every assertion
    would hold vacuously. CorpusIsNonVacuous is conjoined into all eight
    precisely so that this reddens instead; here that guard is exercised.
    """
    path = sandbox / "verification/domains/architecture/models/alloy/ModuleDependenciesFacts.als"
    text = path.read_text()
    match = re.search(r"^  CallsFilesystemPrimitive = .*$", text, re.MULTILINE)
    if not match:
        msg = "no CallsFilesystemPrimitive assignment in the facts"
        raise SystemExit(msg)
    replace_exactly_once(path, match.group(0), "  CallsFilesystemPrimitive = none")


def fixture_facts_empty_back_edge_registry(sandbox: Path) -> None:
    """Withdraw the acknowledged back-edge registration.

    Withdrawing the acknowledgement must expose the cycle finding A-1
    records. Without this fixture the registry could be hiding nothing at all
    and A1 would be green either way -- an exemption nobody has seen do any
    work is indistinguishable from an exemption that is not needed.
    """
    path = sandbox / "verification/domains/architecture/models/alloy/ModuleDependenciesFacts.als"
    text = path.read_text()
    match = re.search(r"^  \w+\.acknowledgedBackEdge = (?!none).*$", text, re.MULTILINE)
    if not match:
        msg = (
            "no non-empty acknowledgedBackEdge assignment in the facts: "
            "either the registry is empty (then A-1 is fixed and this fixture "
            "should be removed) or the emission broke"
        )
        raise SystemExit(
            msg,
        )
    replace_exactly_once(
        path,
        match.group(0),
        re.sub(r"= .*$", "= none", match.group(0)),
    )


FIXTURES = [
    (
        "CODE: a choke-point bypass in chronicle::repository",
        "code",
        fixture_code_choke,
        {"ArchitectureA5_FilesystemPrimitivesOnlyViaChokeModules"},
    ),
    (
        "CODE: a dependency cycle chronicle::sha256 <-> chronicle::repository",
        "code",
        fixture_code_cycle,
        {"ArchitectureA1_ModuleGraphHasNoUnregisteredCycle"},
    ),
    (
        "CODE: an external crate in Cargo.toml [dependencies]",
        "code",
        fixture_code_external_dependency,
        {"ArchitectureA7_NoExternalCrates"},
    ),
    (
        "FACTS: an engine module depending on a chronicle module",
        "facts",
        fixture_facts_reverse_dependency,
        {"ArchitectureA3_EngineDependsOnNothingAbove"},
    ),
    (
        "FACTS: the back-edge registry emptied (finding A-1 is a real cycle)",
        "facts",
        fixture_facts_empty_back_edge_registry,
        {"ArchitectureA1_ModuleGraphHasNoUnregisteredCycle"},
    ),
    (
        "FACTS: an empty choke surface (the vacuity guard)",
        "facts",
        fixture_facts_vacuous_corpus,
        set(ALL_ASSERTIONS),
    ),
]


CONFIGURATION = HarnessConfiguration(
    domain="architecture",
    sandbox_contents=SANDBOX_CONTENTS,
    integrity_paths=INTEGRITY_PATHS,
    extractor="verification/domains/architecture/scripts/extract-module-graph.py",
    facts_relative="verification/domains/architecture/models/alloy/ModuleDependenciesFacts.als",
    model_relative="verification/domains/architecture/models/alloy/ModuleDependencies.als",
    expected_commands=ALL_ASSERTIONS,
    kinds={
        # This domain's extractor shells out to clippy itself, so a code
        # fixture that does not compile is caught by re-extraction and needs
        # no separate cargo check.
        "code": KindSpecification(reextracts=True),
        "facts": KindSpecification(),
    },
)


def main() -> int:
    """Run this domain's mutation fixtures through the shared harness."""
    return run_fixture_suite(CONFIGURATION, FIXTURES)


if __name__ == "__main__":
    sys.exit(main())
