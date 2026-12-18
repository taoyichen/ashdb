module ChronicleSignatureLevelAnalysis

/*
 * Universal claims about the model's SHAPE: which fence steps are defence
 * in depth, and what the CH-2 decoder-agreement assumption buys.
 *
 * ChronicleObjectsRefutability.als shows which steps are load-bearing: drop
 * them and a counterexample appears (SAT).  The opposite question -- "this
 * rejection could be removed and the safety property would still hold" --
 * is a UNIVERSAL claim, so its commands must be UNSAT, which is why they
 * cannot live in the probe file alongside the SAT ones.
 *
 * No chronicle facts are opened.  These are statements about the fence's
 * SHAPE, quantified over every model, not about the current extracted
 * schema -- and that is deliberate: the facts file pins EnforcedRejection to
 * all four rejections, so any hypothesis about a smaller set would be
 * vacuously true there.  A vacuous green is exactly what this campaign
 * keeps catching, so the analysis is done where the sets are free.
 *
 * Every command must be UNSAT.
 */

open ChronicleObjectsSignatures

// `.` and empty components collapse under POSIX resolution and cannot move
// a path outside the root, so rejecting them is belt-and-braces for the
// content-write property: with only the absolute and `..` rejections kept,
// and the rest of the fence intact, content still cannot land outside.
assert RejectingCurrentAndEmptyComponentsIsDefenceInDepth {
  (FenceStep in RestoreFenceStep
   and EnforcedRejection = RejectsAbsolutePath + RejectsParentComponent)
    implies RestoreWritesNoContentOutsideRoot
}
check RejectingCurrentAndEmptyComponentsIsDefenceInDepth for 8 but 5 int

// Conversely, rejecting `..` IS what keeps directory creation inside the
// root for plain path-based escapes, since the mkdir precedes the fence.
// With no rejections enforced at all, and a path carrying `..`, directories
// are created outside -- so this must NOT be provable, and the command that
// IS provable is the guarded one below.
assert DirectoryCreationStaysInsideWhenParentComponentsAreRejectedAndNoSymlinksArePlanted {
  (FenceStep in RestoreFenceStep
   and RejectsAbsolutePath + RejectsParentComponent in EnforcedRejection
   and no SymlinkedParentEntry)
    implies RestoreCreatesNoDirectoryOutsideRoot
}
check DirectoryCreationStaysInsideWhenParentComponentsAreRejectedAndNoSymlinksArePlanted for 8 but 5 int


// CH-2.  With both halves assumed -- chronicle's decoder agrees with the
// engine's, and the engine's is verified -- the tree parse path inherits
// that verification.  UNSAT here says the assumption SUFFICES; the probe's
// SAT companion says it is NECESSARY.  Neither can be asked in the checked
// model: the facts pin AssumedDecoderAgreement to none, so any implication
// with it as antecedent is vacuously true there.
assert DecoderAgreementSufficesForTheTreeParsePath {
  (DecodersAgreeOnEveryInput and EngineDecoderIsVerified)
    implies TreeParsePathInheritsTheEngineVerification
}
check DecoderAgreementSufficesForTheTreeParsePath for 8 but 5 int
