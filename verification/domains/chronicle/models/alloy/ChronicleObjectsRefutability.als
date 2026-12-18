module ChronicleObjectsRefutability

/*
 * ANTI-VACUITY PROBE.  Nothing about chronicle is asserted here.
 *
 * ChronicleObjects.als checks eight propositions and expects every one to be
 * UNSAT.  A proposition NO model can violate would be UNSAT too -- green for
 * a reason with nothing to do with this codebase.  So the SAME predicates,
 * imported from the same definition site, are checked over an OPEN universe
 * with no chronicle facts loaded.  Every command here must be SAT.
 *
 * The `run` commands are the opposite polarity: each proposition must also
 * be satisfiable, so a contradictory one cannot sit in the gate reddening
 * forever for a reason unrelated to the code.
 *
 * The last two commands are the ones worth reading.  They are the
 * "withdraw the assumption and see what falls over" analysis that DESIGN.md
 * section 3b demands, and their SAT verdicts are the finding, not a
 * formality.
 */

open ChronicleObjectsSignatures

sig ProbeObjectClass extends ObjectClass {}
sig ProbeEncodingField extends EncodingField {}
sig ProbeFenceStep extends FenceStep {}

fact RichUniverse {
  // A counterexample must not be the empty model: it would refute nothing.
  #ProbeObjectClass >= 3
  #ProbeEncodingField >= 4
  some ContentAddressedClass
  some VerifiedOnReadClass
  some HashCoveredField
  some VarintField
  some Encoding
  some LogicalValue
  some Digest
  some BeforeCollection.stored
}

// --- refutability: each proposition must have a counterexample ------------

assert RefutableC1 { EveryContentAddressedClassIsVerifiedOnRead }
check RefutableC1 for 6 but 5 int

assert RefutableC2 { CanonicitySensitiveSurfaceIsRealAndContentAddressed }
check RefutableC2 for 6 but 5 int

assert RefutableC3 { ReadPathDoesNotEnforceCanonicity }
check RefutableC3 for 6 but 5 int

assert RefutableC4 { NoWrongContentServed }
check RefutableC4 for 6 but 5 int

assert RefutableC5 { EncoderIsCanonical }
check RefutableC5 for 6 but 5 int

assert RefutableC5b { SameContentSameDigest }
check RefutableC5b for 6 but 5 int

assert RefutableC6 { OnlyContentAddressedClassesHaveHashCoveredFields }
check RefutableC6 for 6 but 5 int

assert RefutableC7a { CollectionOnlyDeletes }
check RefutableC7a for 6 but 5 int

assert RefutableC7b { CollectionKeepsEverythingReachable }
check RefutableC7b for 6 but 5 int

// C7 and C8 are deliberately NOT probed for refutability.  They are
// structural THEOREMS -- "a deletion that keeps every reachable object
// leaves the reachable set alone" is meant to hold in every model, so an
// open universe cannot refute them and `check` returns UNSAT.  Writing them
// as RefutableC7/C8 and demanding SAT was this model's own first mistake:
// the probe reported UNSAT and was right to.
//
// The correct non-vacuity tests for a theorem are different, and both are
// below: (a) the hypotheses are jointly satisfiable over a NON-TRIVIAL
// graph, so the theorem is not about the empty repository, and (b) each
// hypothesis is load-bearing -- drop it and a counterexample appears.

// --- consistency: each proposition must also be satisfiable ---------------

pred SatisfiableC1 { EveryContentAddressedClassIsVerifiedOnRead }
run SatisfiableC1 for 6 but 5 int

pred SatisfiableC2 { CanonicitySensitiveSurfaceIsRealAndContentAddressed }
run SatisfiableC2 for 6 but 5 int

pred SatisfiableC3 { ReadPathDoesNotEnforceCanonicity }
run SatisfiableC3 for 6 but 5 int

pred SatisfiableC4 { NoWrongContentServed }
run SatisfiableC4 for 6 but 5 int

pred SatisfiableC5 { EncoderIsCanonical }
run SatisfiableC5 for 6 but 5 int

pred SatisfiableC5b { SameContentSameDigest }
run SatisfiableC5b for 6 but 5 int

pred SatisfiableC6 { OnlyContentAddressedClassesHaveHashCoveredFields }
run SatisfiableC6 for 6 but 5 int

pred SatisfiableC7a { CollectionOnlyDeletes }
run SatisfiableC7a for 6 but 5 int

pred SatisfiableC7b { CollectionKeepsEverythingReachable }
run SatisfiableC7b for 6 but 5 int

// (a) non-vacuity: the collection theorems hold over a repository with a
// reachable graph of at least three objects, where something really was
// collected.  Without this the theorems could be about empty repositories.
pred NonTrivialCollectionScenario {
  RepositoryIsWellFormed[BeforeCollection]
  CollectionOnlyDeletes
  CollectionKeepsEverythingReachable
  GarbageCollectionPreservesReachableSet
  GarbageCollectionPreservesWellFormedness
  #reachableDigests[BeforeCollection] >= 3
  some (BeforeCollection.stored - AfterCollection.stored)
}
run NonTrivialCollectionScenario for 6 but 5 int

// --- the finding: what withdrawing the encoder assumption costs -----------

// DESIGN.md section 3b: the varint DECODER is not injective, so byte
// uniqueness is a property of the WRITE path alone.  Withdraw it, and
// deduplication -- "the same directory snapshots to the same tree hash" --
// has a counterexample.  SAT here IS the finding.
assert DeduplicationSurvivesANonCanonicalEncoder {
  (not EncoderIsCanonical) implies SameContentSameDigest
}
check DeduplicationSurvivesANonCanonicalEncoder for 6 but 5 int

// ...and the other half: with the SAME assumption withdrawn, safety is
// still refutable only by removing the read-path verification, not by the
// encoder.  A universe where every content-addressed class IS verified has
// no NoWrongContentServed counterexample even when the encoder is free --
// so this must be UNSAT-free, i.e. its NEGATION here is what is SAT: there
// exists a universe, with verification removed, where content is misserved.
assert SafetyNeedsTheReadPathVerification {
  (not EveryContentAddressedClassIsVerifiedOnRead) implies NoWrongContentServed
}
check SafetyNeedsTheReadPathVerification for 6 but 5 int

// (b) each hypothesis is load-bearing.  Drop "keeps everything reachable"
// and the reachable set can change; drop "only deletes" and the result can
// stop being well-formed.  Both must be SAT.
assert TheKeepReachableHypothesisIsLoadBearing {
  (RepositoryIsWellFormed[BeforeCollection] and CollectionOnlyDeletes)
    implies reachableDigests[AfterCollection] = reachableDigests[BeforeCollection]
}
check TheKeepReachableHypothesisIsLoadBearing for 5 but 5 int

assert TheOnlyDeletesHypothesisIsLoadBearing {
  (RepositoryIsWellFormed[BeforeCollection] and CollectionKeepsEverythingReachable)
    implies RepositoryIsWellFormed[AfterCollection]
}
check TheOnlyDeletesHypothesisIsLoadBearing for 5 but 5 int


// --- restore's symlink fence ----------------------------------------------

assert RefutableC9 { RestoreWritesNoContentOutsideRoot }
check RefutableC9 for 6 but 5 int

assert RefutableC10 { RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks }
check RefutableC10 for 6 but 5 int

assert RefutableC11 { RestoreFenceIsFullyEnforced }
check RefutableC11 for 6 but 5 int

pred SatisfiableC9 { RestoreWritesNoContentOutsideRoot }
run SatisfiableC9 for 6 but 5 int

pred SatisfiableC10 { RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks }
run SatisfiableC10 for 6 but 5 int

pred SatisfiableC11 { RestoreFenceIsFullyEnforced }
run SatisfiableC11 for 6 but 5 int

// FINDING CH-4, as a command rather than a sentence.  With the whole fence
// in place, a planted symlink among an entry's parent components still lets
// `create_dir_all` make directories outside the root, because the mkdir
// precedes the root comparison.  SAT here IS the finding.
assert RestoreCreatesNoDirectoryOutsideRootEvenWithPlantedSymlinks {
  RestoreFenceIsFullyEnforced implies RestoreCreatesNoDirectoryOutsideRoot
}
check RestoreCreatesNoDirectoryOutsideRootEvenWithPlantedSymlinks for 6 but 5 int

// Which fence steps are LOAD-BEARING for the content-write property.  Each
// must be SAT: drop the step and a counterexample appears.
assert TheRootComparisonIsLoadBearing {
  (ComparesParentAgainstRootStep not in RestoreFenceStep)
    implies RestoreWritesNoContentOutsideRoot
}
check TheRootComparisonIsLoadBearing for 6 but 5 int

assert TheTemporaryAndRenamePairIsLoadBearing {
  (WritesViaExclusiveTemporaryStep not in RestoreFenceStep
   or PublishesByRenameStep not in RestoreFenceStep)
    implies RestoreWritesNoContentOutsideRoot
}
check TheTemporaryAndRenamePairIsLoadBearing for 6 but 5 int


// --- CH-2 -----------------------------------------------------------------

assert RefutableC12 { TreeAndCommitParsePathsUseDifferentDecoders }
check RefutableC12 for 6 but 5 int

assert RefutableC13 { TheTreeParsingDecoderCarriesNoModelBinding }
check RefutableC13 for 6 but 5 int

pred SatisfiableC12 { TreeAndCommitParsePathsUseDifferentDecoders }
run SatisfiableC12 for 6 but 5 int

pred SatisfiableC13 { TheTreeParsingDecoderCarriesNoModelBinding }
run SatisfiableC13 for 6 but 5 int

pred SatisfiableDecoderAgreement { DecodersAgreeOnEveryInput }
run SatisfiableDecoderAgreement for 6 but 5 int

pred SatisfiableEngineDecoderVerification { EngineDecoderIsVerified }
run SatisfiableEngineDecoderVerification for 6 but 5 int

// FINDING CH-2, as a command.  Withdraw the agreement assumption and the
// tree parse path no longer inherits the engine's verification -- exactly
// the shape of C5, where withdrawing encoder canonicity costs identity.
assert TreeParsePathIsVerifiedWithoutAssumingAgreement {
  (not DecodersAgreeOnEveryInput) implies TreeParsePathInheritsTheEngineVerification
}
check TreeParsePathIsVerifiedWithoutAssumingAgreement for 6 but 5 int


// --- the write-path-only guarantee family ---------------------------------

assert RefutableC14 { WritePathOnlyGuaranteesAreNotReadPathEnforced }
check RefutableC14 for 6 but 5 int

assert RefutableC15 { GuaranteesThisDomainProvidesAreModelledHere }
check RefutableC15 for 6 but 5 int

assert RefutableC16 { TheFamilyIsARealFamily }
check RefutableC16 for 6 but 5 int

pred SatisfiableC14 { WritePathOnlyGuaranteesAreNotReadPathEnforced }
run SatisfiableC14 for 6 but 5 int

pred SatisfiableC15 { GuaranteesThisDomainProvidesAreModelledHere }
run SatisfiableC15 for 6 but 5 int

pred SatisfiableC16 { TheFamilyIsARealFamily }
run SatisfiableC16 for 6 but 5 int
