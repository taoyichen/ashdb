module ChronicleObjects

/*
 * Chronicle's object model checked against the REAL schema.
 *
 * ChronicleObjectsFacts.als is machine-generated from src/bin/chronicle/*.rs
 * on every gate run.  Every command below must come out UNSAT: no
 * counterexample.  A SAT verdict means the code violates the proposition.
 *
 * Note what is NOT assumed here: EncoderIsCanonical appears only as the
 * antecedent of C5.  The safety proposition C4 is checked with the encoder
 * left free, so its green says "safety survives a non-canonical encoder",
 * which is exactly the question DESIGN.md section 3b raises.
 *
 * Each assertion conjoins CorpusIsNonVacuous: if the extractor ever emits a
 * degenerate schema, the conjunction is false and every check turns SAT.
 */

open ChronicleObjectsFacts

pred CorpusIsNonVacuous {
  // The schema really was extracted, not defaulted to empty.
  #ObjectClass >= 4
  some ContentAddressedClass
  some VerifiedOnReadClass
  some HashCoveredField
  some VarintField
  some RestoreFenceStep
  ExtractedCounts.rejectedPathComponents >= 3
}

assert ChronicleC1_EveryContentAddressedClassIsVerifiedOnRead {
  CorpusIsNonVacuous and EveryContentAddressedClassIsVerifiedOnRead
}
check ChronicleC1_EveryContentAddressedClassIsVerifiedOnRead for 12 but 5 int

assert ChronicleC2_CanonicitySensitiveSurfaceIsRealAndContentAddressed {
  CorpusIsNonVacuous and CanonicitySensitiveSurfaceIsRealAndContentAddressed
}
check ChronicleC2_CanonicitySensitiveSurfaceIsRealAndContentAddressed for 12 but 5 int

assert ChronicleC3_ReadPathDoesNotEnforceCanonicity {
  CorpusIsNonVacuous and ReadPathDoesNotEnforceCanonicity
}
check ChronicleC3_ReadPathDoesNotEnforceCanonicity for 12 but 5 int

// THE HEADLINE.  No canonicity assumption in sight: safety holds anyway,
// because every content-addressed class re-hashes what it streamed.
assert ChronicleC4_NoWrongContentServedEvenWithNonCanonicalEncoder {
  CorpusIsNonVacuous and NoWrongContentServed
}
check ChronicleC4_NoWrongContentServedEvenWithNonCanonicalEncoder for 12 but 5 int

// The other half: identity DOES need the assumption.  Stated as a soundness
// implication so it is checkable here; the probe file exhibits the
// counterexample that shows the antecedent is doing real work.
assert ChronicleC5_DeduplicationHoldsWhenEncoderIsCanonical {
  CorpusIsNonVacuous and (EncoderIsCanonical implies SameContentSameDigest)
}
check ChronicleC5_DeduplicationHoldsWhenEncoderIsCanonical for 12 but 5 int

// Identity-bearing framing lives only where the key is a digest.
assert ChronicleC6_OnlyContentAddressedClassesHaveHashCoveredFields {
  CorpusIsNonVacuous and OnlyContentAddressedClassesHaveHashCoveredFields
}
check ChronicleC6_OnlyContentAddressedClassesHaveHashCoveredFields for 12 but 5 int

// SCOPE, measured rather than wished for.  C1-C6 range over the schema and
// the object relation; they return instantly, so they run at 12.  C7 and C8
// compare the TRANSITIVE CLOSURE of two graphs, and that hits a cliff:
// scope 6 finishes in 11 s, scope 7 does not finish in 200 s, and neither
// glucose nor minisat changes that (both timed out at 240 s where sat4j
// also did).  So they run at 6 and this file says so.  The gate asserts the
// scope Alloy RECORDED equals the scope declared here -- the session contract
// section 5: a parameter that claims to limit something needs evidence it
// took effect.
assert ChronicleC7_GarbageCollectionPreservesReachableSet {
  CorpusIsNonVacuous and GarbageCollectionPreservesReachableSet
}
check ChronicleC7_GarbageCollectionPreservesReachableSet for 6 but 5 int

assert ChronicleC8_GarbageCollectionPreservesWellFormedness {
  CorpusIsNonVacuous and GarbageCollectionPreservesWellFormedness
}
check ChronicleC8_GarbageCollectionPreservesWellFormedness for 6 but 5 int


// --- restore's symlink fence ---------------------------------------------

assert ChronicleC9_RestoreWritesNoContentOutsideRoot {
  CorpusIsNonVacuous and RestoreWritesNoContentOutsideRoot
}
check ChronicleC9_RestoreWritesNoContentOutsideRoot for 10 but 5 int

// The UNguarded form is false of the code (finding CH-4): create_dir_all
// runs before the fence, so a planted symlink among the parent components
// lets empty directories be created outside the root before the write is
// refused.  The probe exhibits that counterexample; here the guarded form
// is checked, so this gate is green for a true reason.
assert ChronicleC10_RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks {
  CorpusIsNonVacuous and RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks
}
check ChronicleC10_RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks for 10 but 5 int

assert ChronicleC11_RestoreFenceIsFullyEnforced {
  CorpusIsNonVacuous and RestoreFenceIsFullyEnforced
}
check ChronicleC11_RestoreFenceIsFullyEnforced for 10 but 5 int


// --- CH-2: the two varint decoders ---------------------------------------

assert ChronicleC12_TreeAndCommitParsePathsUseDifferentDecoders {
  CorpusIsNonVacuous and TreeAndCommitParsePathsUseDifferentDecoders
}
check ChronicleC12_TreeAndCommitParsePathsUseDifferentDecoders for 8 but 5 int

assert ChronicleC13_TheTreeParsingDecoderCarriesNoModelBinding {
  CorpusIsNonVacuous and TheTreeParsingDecoderCarriesNoModelBinding
}
check ChronicleC13_TheTreeParsingDecoderCarriesNoModelBinding for 8 but 5 int


// --- the write-path-only guarantee family ---------------------------------

assert ChronicleC14_WritePathOnlyGuaranteesAreNotReadPathEnforced {
  CorpusIsNonVacuous and WritePathOnlyGuaranteesAreNotReadPathEnforced
}
check ChronicleC14_WritePathOnlyGuaranteesAreNotReadPathEnforced for 8 but 5 int

assert ChronicleC15_GuaranteesThisDomainProvidesAreModelledHere {
  CorpusIsNonVacuous and GuaranteesThisDomainProvidesAreModelledHere
}
check ChronicleC15_GuaranteesThisDomainProvidesAreModelledHere for 8 but 5 int

assert ChronicleC16_TheFamilyIsARealFamily {
  CorpusIsNonVacuous and TheFamilyIsARealFamily
}
check ChronicleC16_TheFamilyIsARealFamily for 8 but 5 int
