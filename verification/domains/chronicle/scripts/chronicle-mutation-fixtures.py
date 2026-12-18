#!/usr/bin/env python3
"""Mutation fixtures for the chronicle domain gate (constitution R3).

A gate nobody has watched turn red does not exist.  These fixtures keep the
red observation MECHANICAL and repeatable rather than a one-off in a
transcript the next session cannot re-run.

Two classes:

  CODE-LEVEL (the binding evidence).  One line of real Rust in
  src/bin/chronicle/repository.rs is changed; the schema is re-extracted by
  the ordinary extractor; a NAMED assertion must turn SAT (or, for the
  fail-closed fixture, the extractor must DIE).  This is the only evidence
  that source -> extraction -> Alloy is one chain and not two internally
  consistent stories about different worlds.  Each code fixture is also
  `cargo check`ed, so it is a state the crate would really build in -- a
  fixture that does not compile is not evidence about code.

  FACT-LEVEL (weaker; proves the checker computes).  The generated facts are
  edited directly.

Fixtures run in a SANDBOX COPY.  Four sessions share one working tree
(the session contract); an in-place mutation of src/ can be captured by
a sibling's `git add`.  The real tree is hashed before and after regardless.

Each fixture runs a CONTROL first: the unmutated sandbox must be fully
green, or a red below would not be attributable to the mutation.
"""

import re
import sys
from pathlib import Path

# `src` in full and Cargo.lock are here because the CODE fixtures run
# `cargo check`; the EXTRACTOR itself reads only src/bin/chronicle
# (the session contract section 7b), which is what keeps the generated facts immune
# to sibling domains.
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
    "verification/domains/chronicle/models/alloy/ChronicleObjects.als",
    "verification/domains/chronicle/models/alloy/ChronicleObjectsSignatures.als",
    "verification/domains/chronicle/MODEL-CODE-BINDING.txt",
    "verification/domains/chronicle/write-path-only-guarantees.txt",
]

INTEGRITY_PATHS = ["src/bin/chronicle", "verification/domains/chronicle"]

ALL_ASSERTIONS = [
    "ChronicleC1_EveryContentAddressedClassIsVerifiedOnRead",
    "ChronicleC2_CanonicitySensitiveSurfaceIsRealAndContentAddressed",
    "ChronicleC3_ReadPathDoesNotEnforceCanonicity",
    "ChronicleC4_NoWrongContentServedEvenWithNonCanonicalEncoder",
    "ChronicleC5_DeduplicationHoldsWhenEncoderIsCanonical",
    "ChronicleC6_OnlyContentAddressedClassesHaveHashCoveredFields",
    "ChronicleC7_GarbageCollectionPreservesReachableSet",
    "ChronicleC8_GarbageCollectionPreservesWellFormedness",
    "ChronicleC9_RestoreWritesNoContentOutsideRoot",
    "ChronicleC10_RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks",
    "ChronicleC11_RestoreFenceIsFullyEnforced",
    "ChronicleC12_TreeAndCommitParsePathsUseDifferentDecoders",
    "ChronicleC13_TheTreeParsingDecoderCarriesNoModelBinding",
    "ChronicleC14_WritePathOnlyGuaranteesAreNotReadPathEnforced",
    "ChronicleC15_GuaranteesThisDomainProvidesAreModelledHere",
    "ChronicleC16_TheFamilyIsARealFamily",
]

FACTS_RELATIVE = "verification/domains/chronicle/models/alloy/ChronicleObjectsFacts.als"
REPOSITORY_RELATIVE = "src/bin/chronicle/repository.rs"


# --- fixtures --------------------------------------------------------------


def fixture_code_remove_tree_verification(sandbox: Path) -> None:
    """Remove the tree object's content-address check.

    The tree object's content address is checked at the end marker. Take that
    check away and the tree class stops being verified-on-read.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        "if hasher.finalize() != self.expected_hash {",
        "if false {",
    )


def fixture_code_weaken_path_validation(sandbox: Path) -> None:
    """Stop rejecting `..` among restore path components.

    Drop `..` from the rejected components. The extractor's count falls below
    the floor CorpusIsNonVacuous demands.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        '.any(|component| component == ".." || component == "." || component.is_empty())',
        '.any(|component| component == "." || component.is_empty())',
    )


def fixture_code_tree_key_stops_being_content_addressed(sandbox: Path) -> None:
    """Make the tree key stop being a content hash.

    The extractor must DIE rather than model a schema it was not written for.
    A silently-adapted model is the decorative hook this project keeps
    catching.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        'format!("tree/{tree_hex}").into_bytes()',
        'let _ = tree_hex;\n    format!("tree/fixed").into_bytes()',
    )


def fixture_facts_decoder_claims_canonicity(sandbox: Path) -> None:
    """Claim in the facts that the tree decoder rejects non-minimal encodings."""
    replace_exactly_once(
        sandbox / FACTS_RELATIVE,
        "DecoderEnforcesCanonicity = none",
        "DecoderEnforcesCanonicity = DecoderCanonicityFlag",
    )


def fixture_facts_commit_field_becomes_hash_covered(sandbox: Path) -> None:
    """Put a commit-record field inside the hashed preimage."""
    path = sandbox / FACTS_RELATIVE
    text = path.read_text()
    match = re.search(r"^  HashCoveredField = (.*)$", text, re.MULTILINE)
    if not match:
        msg = "no HashCoveredField assignment in the facts"
        raise SystemExit(msg)
    replace_exactly_once(path, match.group(0), match.group(0) + " + CommitField00")


def fixture_facts_vacuous_path_rejection_count(sandbox: Path) -> None:
    """Drop the rejected-component count below its floor.

    The extractor has its own floor and refuses to emit a schema with too few
    rejected components (fixture 2 shows that). CorpusIsNonVacuous carries
    the same floor into Alloy, so a facts file that somehow got past the
    extractor still cannot satisfy the propositions vacuously. This exercises
    that second line.
    """
    path = sandbox / FACTS_RELATIVE
    match = re.search(
        r"^  ExtractedCounts\.rejectedPathComponents = \d+$",
        path.read_text(),
        re.MULTILINE,
    )
    if not match:
        msg = "no rejectedPathComponents assignment in the facts"
        raise SystemExit(msg)
    replace_exactly_once(
        path,
        match.group(0),
        "  ExtractedCounts.rejectedPathComponents = 2",
    )


def fixture_code_remove_root_comparison(sandbox: Path) -> None:
    """Remove restore's canonical-parent-versus-root comparison.

    The fence step that pins the write inside the root. The extractor is
    written to DIE when a fence step disappears, so this is an extractor-dies
    fixture rather than an Alloy red -- fail-closed at the extraction
    boundary, which is the earlier and better place.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        "if !canonical_parent.starts_with(&canonical_root) {",
        "if false {",
    )


def fixture_facts_drop_root_comparison_step(sandbox: Path) -> None:
    """Drop the root-comparison step from the fence facts.

    Same weakening expressed in the facts, so the Alloy consequence is
    visible: without the root comparison, content can land outside.
    """
    path = sandbox / FACTS_RELATIVE
    match = re.search(r"^  RestoreFenceStep = (.*)$", path.read_text(), re.MULTILINE)
    if not match:
        msg = "no RestoreFenceStep assignment in the facts"
        raise SystemExit(msg)
    remaining = [
        step.strip()
        for step in match.group(1).split("+")
        if step.strip() != "ComparesParentAgainstRootStep"
    ]
    replace_exactly_once(path, match.group(0), "  RestoreFenceStep = " + " + ".join(remaining))


def fixture_code_graduate_the_repository_binding(sandbox: Path) -> None:
    """Graduate repository.rs in this domain's binding table.

    CH-13 reads this domain's own binding table. Graduating repository.rs
    would make chronicle's tree-parsing decoder model-bound -- which is
    exactly the state that would dissolve CH-2, and the model should notice
    rather than keep asserting the old fact.
    """
    path = sandbox / "verification/domains/chronicle/MODEL-CODE-BINDING.txt"
    replace_exactly_once(
        path,
        "src/bin/chronicle/repository.rs  NONE  NONE",
        "src/bin/chronicle/repository.rs  models/alloy/ChronicleObjects.als  test-vector-corpus",
    )


def fixture_facts_both_paths_share_a_decoder(sandbox: Path) -> None:
    """Claim the tree and commit parse paths run the same decoder."""
    replace_exactly_once(
        sandbox / FACTS_RELATIVE,
        "DecoderOnTreeParsePath = TreeParsingVarintDecoder",
        "DecoderOnTreeParsePath = EngineVarintDecoder",
    )


def fixture_code_publish_a_batch_after_the_commit_record(sandbox: Path) -> None:
    """Make a blob batch durable AFTER the commit record.

    The Promela crash model (M-CHRON-3) is hand-written, so its publish
    order is a CLAIM about repository.rs. This is the fixture that makes the
    claim falsifiable: with a batch published after the commit record, a
    kill in between leaves a record naming objects that are not there, and
    the extractor must DIE rather than hand the crash model premises the
    code no longer honours.

    Aimed at the ORDER rather than at the presence of a call, because the
    order is the half nothing checked before.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        "match database.commit_at(&final_batch, base_version) {\n"
        "            Ok(_) => {\n"
        "                return Ok(SnapshotOutcome {",
        "match database.commit_at(&final_batch, base_version) {\n"
        "            Ok(_) => {\n"
        "                database.commit(&blob_batch)?;\n"
        "                return Ok(SnapshotOutcome {",
    )


def fixture_code_scope_the_restore_reaper_to_its_own_process(sandbox: Path) -> None:
    """Make the restore temporary reaper look at the owner in the name.

    This is finding CH-5 being FIXED, and it must redden just as loudly as
    P1 being broken: with an owner-scoped reaper the mutation
    -DTWO_CONCURRENT_RESTORERS stops mutating anything real, so the model
    would keep reporting that P3 fails under concurrency for a reason the
    code no longer has.

    A model can be outlived by a repair as easily as by a regression; only
    one of those two directions is usually watched for.
    """
    replace_exactly_once(
        sandbox / REPOSITORY_RELATIVE,
        '.is_some_and(|name| name.starts_with(".chronicle-restore-") && name.ends_with(".tmp"))',
        '.is_some_and(|name| name.starts_with(".chronicle-restore-") '
        "&& name.contains(&std::process::id().to_string()) "
        '&& name.ends_with(".tmp"))',
    )


REGISTRY_RELATIVE = "verification/domains/chronicle/write-path-only-guarantees.txt"


def fixture_domain_drop_the_external_family_member(sandbox: Path) -> None:
    """Delete the family row this domain does not own.

    Delete the row this domain does not own. Two members remain and both are
    modelled here, so the family stops spanning more than one provider --
    which is the difference between a family and a pair of bespoke
    assumptions with a shared heading.
    """
    path = sandbox / REGISTRY_RELATIVE
    text = path.read_text()
    match = re.search(r"^BlockExtentDeterminedByLength \|.*$", text, re.MULTILINE)
    if not match:
        msg = "the external family row is not where the fixture expects it"
        raise SystemExit(msg)
    replace_exactly_once(path, match.group(0) + "\n", "")


def fixture_domain_unmodel_an_owned_guarantee(sandbox: Path) -> None:
    """Leave a guarantee this domain provides unmodelled.

    Mark a guarantee this domain PROVIDES as carrying no witnesses. The
    extractor must refuse: depending on something we own and have not
    modelled is exactly what the registry exists to prevent.
    """
    path = sandbox / REGISTRY_RELATIVE
    text = path.read_text()
    match = re.search(
        r"^DecoderSemanticAgreement \| ([^|]*)\|[^|]*\|[^|]*\|(.*)$",
        text,
        re.MULTILINE,
    )
    if not match:
        msg = "the owned family row is not where the fixture expects it"
        raise SystemExit(msg)
    replace_exactly_once(
        path,
        match.group(0),
        f"DecoderSemanticAgreement | {match.group(1)}| - | - |{match.group(2)}",
    )


FIXTURES = [
    (
        "CODE: the tree object's content-address check removed",
        "code",
        fixture_code_remove_tree_verification,
        {
            "ChronicleC1_EveryContentAddressedClassIsVerifiedOnRead",
            "ChronicleC4_NoWrongContentServedEvenWithNonCanonicalEncoder",
        },
    ),
    # Classified as extractor-dies, not as an Alloy red, because that is
    # what was OBSERVED: the extractor's own floor on the number of rejected
    # components fires first and it refuses to emit a weakened schema.
    # Recording the expectation I originally guessed would have been a
    # fixture that passes for the wrong reason.
    (
        "CODE: `..` dropped from the restore path rejections",
        "code-extractor-dies",
        fixture_code_weaken_path_validation,
        None,
    ),
    (
        "CODE: the tree key stops being a content hash",
        "code-extractor-dies",
        fixture_code_tree_key_stops_being_content_addressed,
        None,
    ),
    (
        "FACTS: the rejected-path-component count falls below the floor",
        "facts",
        fixture_facts_vacuous_path_rejection_count,
        set(ALL_ASSERTIONS),
    ),
    (
        "FACTS: the tree varint decoder claims to enforce canonicity",
        "facts",
        fixture_facts_decoder_claims_canonicity,
        {"ChronicleC3_ReadPathDoesNotEnforceCanonicity"},
    ),
    (
        "FACTS: a commit-record field becomes hash-covered",
        "facts",
        fixture_facts_commit_field_becomes_hash_covered,
        {
            "ChronicleC2_CanonicitySensitiveSurfaceIsRealAndContentAddressed",
            "ChronicleC6_OnlyContentAddressedClassesHaveHashCoveredFields",
        },
    ),
    (
        "CODE: restore's canonical-parent-vs-root comparison removed",
        "code-extractor-dies",
        fixture_code_remove_root_comparison,
        None,
    ),
    (
        "FACTS: the root-comparison fence step dropped",
        "facts",
        fixture_facts_drop_root_comparison_step,
        {
            "ChronicleC9_RestoreWritesNoContentOutsideRoot",
            "ChronicleC11_RestoreFenceIsFullyEnforced",
        },
    ),
    (
        "DOMAIN FILE: repository.rs graduated in this domain's binding table",
        "domain-file",
        fixture_code_graduate_the_repository_binding,
        {"ChronicleC13_TheTreeParsingDecoderCarriesNoModelBinding"},
    ),
    (
        "FACTS: both parse paths share one decoder",
        "facts",
        fixture_facts_both_paths_share_a_decoder,
        {"ChronicleC12_TreeAndCommitParsePathsUseDifferentDecoders"},
    ),
    (
        "DOMAIN FILE: the external family member deleted from the registry",
        "domain-file",
        fixture_domain_drop_the_external_family_member,
        {"ChronicleC16_TheFamilyIsARealFamily"},
    ),
    (
        "DOMAIN FILE: a guarantee this domain provides left unmodelled",
        "domain-file-extractor-dies",
        fixture_domain_unmodel_an_owned_guarantee,
        None,
    ),
    # The two crash-model premise fixtures. Both are extractor-dies rather
    # than Alloy reds: the premises belong to the Promela model, and the
    # extractor is where this domain refuses to describe a source tree its
    # models have stopped being about.
    (
        "CODE: a blob batch made durable after the commit record",
        "code-extractor-dies",
        fixture_code_publish_a_batch_after_the_commit_record,
        None,
    ),
    (
        "CODE: the restore temporary reaper scoped to its own process",
        "code-extractor-dies",
        fixture_code_scope_the_restore_reaper_to_its_own_process,
        None,
    ),
]


CONFIGURATION = HarnessConfiguration(
    domain="chronicle",
    sandbox_contents=SANDBOX_CONTENTS,
    integrity_paths=INTEGRITY_PATHS,
    extractor="verification/domains/chronicle/scripts/extract-chronicle-facts.py",
    facts_relative=FACTS_RELATIVE,
    model_relative="verification/domains/chronicle/models/alloy/ChronicleObjects.als",
    expected_commands=ALL_ASSERTIONS,
    # This domain's extractor is tree-sitter only and never invokes cargo,
    # so code fixtures are compiled explicitly to prove they are a state the
    # crate could really be in.
    kinds={
        "code": KindSpecification(compiles_rust=True, reextracts=True),
        "facts": KindSpecification(),
        "domain-file": KindSpecification(reextracts=True),
        "code-extractor-dies": KindSpecification(
            compiles_rust=True,
            reextracts=True,
            expects_extractor_to_die=True,
        ),
        "domain-file-extractor-dies": KindSpecification(
            reextracts=True,
            expects_extractor_to_die=True,
        ),
    },
    isolate_cargo_target=False,
)


def main() -> int:
    """Run this domain's mutation fixtures through the shared harness."""
    return run_fixture_suite(CONFIGURATION, FIXTURES)


if __name__ == "__main__":
    sys.exit(main())
