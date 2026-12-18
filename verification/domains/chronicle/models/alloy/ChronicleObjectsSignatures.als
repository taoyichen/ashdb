module ChronicleObjectsSignatures

/*
 * Vocabulary and propositions for chronicle's content-addressed object model.
 *
 * This file contains NO facts about chronicle.  Every atom and tuple lives in
 * ChronicleObjectsFacts.als, regenerated from src/bin/chronicle/*.rs by
 * verification/domains/chronicle/scripts/extract-chronicle-facts.py on every
 * gate run.
 *
 * The propositions are defined HERE, once, and referenced from two places:
 *
 *   ChronicleObjects.als             -- checks them against the real schema;
 *                                       every command must be UNSAT.
 *   ChronicleObjectsRefutability.als -- checks them over an OPEN universe;
 *                                       every command must be SAT.
 *
 * WHAT THIS MODEL IS ABOUT.  Chronicle keys its blob and tree objects by the
 * sha256 of their bytes.  For a TREE the bytes are a framing that contains
 * LEB128 varints (three of them: the entry path length, the entry content
 * length, and the trailing entry count -- extracted, not assumed).  DESIGN.md
 * section 3b records a fact chronicle does not own:
 *
 *     the varint ENCODER is canonical, the DECODER is not.
 *     `encode_u64(0)` is `[0x00]`, but `[0x80,0x00]` also decodes to 0.
 *     Byte-equality of logically-equal records is a property of the WRITE
 *     path; the read path neither enforces nor promises it.
 *
 * So chronicle's object IDENTITY rests on an assumption owned by a different
 * layer.  Modelling only the happy path would hide that.  Instead the
 * assumption is an explicit predicate (EncoderIsCanonical) that the checked
 * commands DO NOT assume, and the probe file demonstrates precisely what
 * withdrawing it costs: identity and deduplication break, while safety --
 * "a read never serves content that is not the preimage of the key" -- does
 * not, because every content-addressed class re-hashes what it streamed.
 */

// --- static schema, supplied by the extractor -----------------------------

abstract sig EncodingField {}
// A field encoded as a LEB128 varint: its bytes are canonical only because
// the encoder chooses the minimal form.
sig VarintField in EncodingField {}
// A field that lies inside the byte string the object's key is the hash of.
sig HashCoveredField in EncodingField {}

abstract sig ObjectClass {
  encodingFields : set EncodingField
}
// Classes whose key IS the digest of their encoding.
sig ContentAddressedClass in ObjectClass {}
// Classes whose read path re-hashes the stream and compares against the key.
sig VerifiedOnReadClass in ObjectClass {}

// Set iff chronicle's own tree varint decoder rejects non-minimal encodings.
// Extracted from its error returns; currently empty.
abstract sig CanonicityFlag {}
one sig DecoderCanonicityFlag extends CanonicityFlag {}
sig DecoderEnforcesCanonicity in CanonicityFlag {}

// The fence steps are a CLOSED enumeration in the model's vocabulary, not
// atoms the generator invents: each step does a different job, so the
// propositions have to name them.  The extractor's job is to say which ones
// the CODE still performs (RestoreFenceStep), and it DIES if any of these
// disappears from `restore` -- so the enumeration is hooked to the source
// rather than being a wish list.  A step the extractor computed but that is
// missing here fails Alloy compilation, which is the fail-closed direction.
abstract sig FenceStep {}
one sig ValidatesEntryPathStep, CanonicalisesRootStep, ComparesParentAgainstRootStep,
        WritesViaExclusiveTemporaryStep, PublishesByRenameStep extends FenceStep {}
sig RestoreFenceStep in FenceStep {}

// Which component classes validate_entry_path actually rejects.  A bare
// count cannot tell which rejections are load-bearing, so the classes are
// enumerated individually and the extractor selects the enforced subset.
abstract sig PathRejection {}
one sig RejectsAbsolutePath, RejectsParentComponent, RejectsCurrentComponent,
        RejectsEmptyComponent extends PathRejection {}
sig EnforcedRejection in PathRejection {}

// Set iff `create_dir_all(parent)` runs BEFORE the canonicalised parent is
// compared against the root -- extracted from the order of the two calls in
// `restore`, not asserted.  It is why the fence pins the WRITE while the
// directory-creation side effect has already happened.
// ==========================================================================
// CH-2: two varint decoders, one verified
// ==========================================================================
//
// chronicle parses tree objects with its OWN decoder (TreeReader::
// read_varint_hashed) because it must feed the hasher as it reads; commit
// records go through the engine's ashdb::varint::decode_u64.  The overflow
// guards agree today, character for character -- but by COPY, not by a
// shared site.  Nothing reddens if they drift.
//
// This matters because of what is verified.  s1's Rocq oracle binds the
// ENGINE's decoder.  The decoder that actually parses tree objects, the
// bytes whose sha256 is the object's key, is unbound.  So "the tree parse
// path is as trustworthy as the verified one" rests on an assumption
// nothing mechanical guarantees: that the two implementations agree.
//
// Handled the same way as encoder canonicity (C5): the assumption is a
// named predicate, the checked commands do not assume it, and its
// consequences are exhibited rather than asserted.
//
// R5 generalised to verification itself: a verified implementation is only
// worth anything while it is the ONLY implementation.

abstract sig VarintDecoder {}
one sig EngineVarintDecoder, TreeParsingVarintDecoder extends VarintDecoder {}

// Which decoder sits on which parse path -- extracted from repository.rs.
sig DecoderOnTreeParsePath   in VarintDecoder {}
sig DecoderOnCommitParsePath in VarintDecoder {}

// Decoders this domain's MODEL-CODE-BINDING table binds to a model.  The
// engine's binding is deliberately NOT extracted (it is s1's fact, and
// reading it would couple this gate to that domain); it enters as the
// assumption EngineDecoderIsVerified below.
sig ModelBoundDecoder in VarintDecoder {}

abstract sig AgreementFlag {}
one sig DecodersAgreeFlag extends AgreementFlag {}
// THE ASSUMPTION: chronicle's decoder and the engine's accept the same
// inputs and return the same values.  Nothing mechanical asserts this.
sig AssumedDecoderAgreement in AgreementFlag {}
// The other half, owned by the storage-engine domain.
sig AssumedEngineDecoderVerification in AgreementFlag {}

abstract sig OrderingFlag {}
one sig CreationBeforeCheckFlag extends OrderingFlag {}
sig DirectoryCreationPrecedesRootCheck in OrderingFlag {}

one sig ExtractedCounts {
  rejectedPathComponents : Int
}

// --- objects --------------------------------------------------------------

sig Digest {}
sig LogicalValue {
  // The encodings the WRITE path may produce for this value.  More than one
  // means the encoder is not canonical.
  producedEncodings : some Encoding
}
sig Encoding {
  class      : one ObjectClass,
  meaning    : one LogicalValue,
  digest     : one Digest,
  references : set Digest
}

abstract sig Repository {
  stored : Digest -> lone Encoding,
  head   : lone Digest
}
one sig BeforeCollection, AfterCollection extends Repository {}

fact HashIsCollisionFree {
  // sha256 idealised as injective.  Stated, not assumed silently: every
  // proposition below is relative to it, and the ledger records it as the
  // model's one idealisation.
  all disj first, second: Encoding | first.digest != second.digest
}

fact ProducedEncodingsMeanTheirValue {
  all value: LogicalValue, encoding: value.producedEncodings |
    encoding.meaning = value
}

fact BlobsReferenceNothing {
  // Only framed objects carry references; raw blob bytes cannot.
  all encoding: Encoding |
    no encoding.class.encodingFields implies no encoding.references
}

// What a read at key `key` in `repository` actually hands back.  For a class
// whose read path verifies the content address, a wrongly-filed object is
// refused rather than served.
fun served[repository: Repository, key: Digest]: lone Encoding {
  { encoding: repository.stored[key] |
      encoding.class in VerifiedOnReadClass implies encoding.digest = key }
}

// Digest -> Digest, one join rather than a comprehension.  The set-builder
// form made Alloy expand a computed relation underneath a transitive
// closure and the GC command did not finish in 300 s; this is the same
// relation written as `stored . references` and it returns in seconds.
fun referenceStep[repository: Repository]: Digest -> Digest {
  repository.stored . references
}

fun reachableDigests[repository: Repository]: set Digest {
  repository.head.*(referenceStep[repository])
}

// --- propositions ---------------------------------------------------------

// Extracted-schema propositions.

// Nothing may be keyed by its own digest unless the read path checks it.
pred EveryContentAddressedClassIsVerifiedOnRead {
  ContentAddressedClass in VerifiedOnReadClass
}

// The canonicity-sensitive surface is exactly the varints inside a hashed
// preimage, it is NOT empty, and it belongs to a content-addressed class.
// Non-emptiness is the point: if it were empty the dependency would be
// imaginary and every statement about it would hold vacuously.
pred CanonicitySensitiveSurfaceIsRealAndContentAddressed {
  some (VarintField & HashCoveredField)
  all field: VarintField & HashCoveredField |
    some class: ContentAddressedClass | field in class.encodingFields
}

// The read path does not enforce canonicity -- so identity cannot lean on it.
pred ReadPathDoesNotEnforceCanonicity {
  no DecoderEnforcesCanonicity
}

// Object propositions.

// A read never serves an object that is not the preimage of the key it was
// asked for.  This is SAFETY, and it must not depend on EncoderIsCanonical.
pred NoWrongContentServed {
  all repository: Repository, key: Digest, encoding: served[repository, key] |
    encoding.class in ContentAddressedClass implies encoding.digest = key
}

// The assumption chronicle inherits from the varint encoder.
pred EncoderIsCanonical {
  all value: LogicalValue | one value.producedEncodings
}

// Deduplication and "unchanged" detection both rest on this.
pred SameContentSameDigest {
  all value: LogicalValue, disj first, second: value.producedEncodings |
    first.digest = second.digest
}

// The asymmetry the extractor exposes: the commit record carries three
// varints too, but its key is a sequence number, so its identity does not
// depend on the encoder.  Phrased over the schema in general, since the
// class atoms themselves live in the generated facts file.
//
// (This replaced an earlier "same digest implies same content", which the
// refutability probe correctly reported as UNSAT: it is entailed by
// HashIsCollisionFree, so it was a restatement of the model's own
// idealisation rather than a fact about chronicle.)
pred OnlyContentAddressedClassesHaveHashCoveredFields {
  all class: ObjectClass |
    some (class.encodingFields & HashCoveredField) implies class in ContentAddressedClass
}

// Object graph.

// Helpers (parameterised).  These describe a repository STATE; they are
// hypotheses, not claims.  Alloy will happily invent a repository whose head
// points at nothing, and asserting no-dangling unconditionally just reports
// that invented repository -- an artefact of an under-constrained model, not
// a fact about chronicle (observed: C7 came out SAT for exactly this reason).
pred NoDanglingReferenceIn[repository: Repository] {
  all key: reachableDigests[repository] | some repository.stored[key]
}

pred ObjectsAreFiledUnderTheirDigestIn[repository: Repository] {
  all key: Digest, encoding: repository.stored[key] |
    encoding.class in ContentAddressedClass implies encoding.digest = key
}

pred RepositoryIsWellFormed[repository: Repository] {
  NoDanglingReferenceIn[repository]
  ObjectsAreFiledUnderTheirDigestIn[repository]
}

// Garbage collection deletes; it never adds or rewrites, and it never moves
// the head.
pred CollectionOnlyDeletes {
  AfterCollection.stored in BeforeCollection.stored
  AfterCollection.head = BeforeCollection.head
}

// The engine's contract: everything reachable survives.
pred CollectionKeepsEverythingReachable {
  all key: reachableDigests[BeforeCollection] |
    AfterCollection.stored[key] = BeforeCollection.stored[key]
}

// A collection that keeps every reachable object leaves the reachable SET
// unchanged.  Not immediate: reachability is a fixpoint, so keeping the
// reachable objects has to be enough to keep the WALK that finds them.
pred GarbageCollectionPreservesReachableSet {
  (RepositoryIsWellFormed[BeforeCollection]
   and CollectionOnlyDeletes
   and CollectionKeepsEverythingReachable)
  implies
  reachableDigests[AfterCollection] = reachableDigests[BeforeCollection]
}

// ...and leaves the repository well-formed, so `verify` still passes.
pred GarbageCollectionPreservesWellFormedness {
  (RepositoryIsWellFormed[BeforeCollection]
   and CollectionOnlyDeletes
   and CollectionKeepsEverythingReachable)
  implies
  RepositoryIsWellFormed[AfterCollection]
}


// ==========================================================================
// restore's symlink fence
// ==========================================================================
//
// chronicle's only SAFETY property: restoring a commit must not write, or
// create directories, outside the output root -- even when the database has
// been tampered with and even when the output tree already contains
// symlinks planted by someone else.
//
// The real sequence in `restore` (src/bin/chronicle/repository.rs) is:
//
//     validate_entry_path(entry.path)          -- reject `..`, `.`, empty, absolute
//     target = output_root.join(entry.path)
//     create_dir_all(target.parent())          -- SIDE EFFECT, happens first
//     canonical_parent = target.parent().canonicalize()
//     canonical_parent.starts_with(canonical_root)  -- the fence
//     create_new(temp)                         -- O_EXCL, refuses a planted temp
//     write content, then rename(temp, target) -- replaces the name, never follows it
//
// Modelling the ORDER matters: because the mkdir precedes the fence, the
// two safety properties below are carried by DIFFERENT steps.

// A canonical filesystem location -- symlinks already resolved.
sig Location { container: lone Location }
one sig OutputRoot extends Location {}

fun insideOutputRoot: set Location { OutputRoot.*~container }

sig RestoreEntry {
  // Where this entry's parent directory canonicalises to, and what a
  // symlink planted at the final name would point at.
  canonicalParent : one Location,
  leafTarget      : one Location
}

// Shapes an entry's path may have.  These come from a possibly tampered
// database, so nothing constrains them a priori.
sig AbsolutePathEntry     in RestoreEntry {}
sig ParentComponentEntry  in RestoreEntry {}
sig CurrentComponentEntry in RestoreEntry {}
sig EmptyComponentEntry   in RestoreEntry {}
// Hazards planted in the output tree by someone else.
sig SymlinkedParentEntry  in RestoreEntry {}
sig SymlinkAtLeafEntry    in RestoreEntry {}
sig PlantedTemporaryEntry in RestoreEntry {}

fact PathResolutionIsPosix {
  // The model's second idealisation, stated rather than assumed: a RELATIVE
  // path with no `..` component, joined onto the root and containing no
  // symlinked component, canonicalises to somewhere inside the root.
  // `.` and empty components collapse and cannot escape, which is why they
  // are absent from this antecedent -- and that is what makes the model able
  // to say their rejection is defence in depth rather than load-bearing.
  all entry: RestoreEntry |
    (entry not in AbsolutePathEntry
     and entry not in ParentComponentEntry
     and entry not in SymlinkedParentEntry)
      implies entry.canonicalParent in insideOutputRoot
}

// The entries validate_entry_path turns away.  A FUNCTION returning the
// set, not a parameterised predicate: it computes a set, and the two
// functions below consume it as one.
fun rejectedByValidation: set RestoreEntry {
  ValidatesEntryPathStep in RestoreFenceStep implies
    ((AbsolutePathEntry     & (RejectsAbsolutePath     in EnforcedRejection implies RestoreEntry else none))
     + (ParentComponentEntry  & (RejectsParentComponent  in EnforcedRejection implies RestoreEntry else none))
     + (CurrentComponentEntry & (RejectsCurrentComponent in EnforcedRejection implies RestoreEntry else none))
     + (EmptyComponentEntry   & (RejectsEmptyComponent   in EnforcedRejection implies RestoreEntry else none)))
  else none
}

// Entries whose parent directories get created.  The mkdir precedes the
// fence, so ONLY validation can stop it.
fun directoriesCreatedFor: set RestoreEntry {
  { entry: RestoreEntry |
      entry not in rejectedByValidation
      and (DirectoryCreationPrecedesRootCheck = none implies
             (ComparesParentAgainstRootStep in RestoreFenceStep implies
                entry.canonicalParent in insideOutputRoot)) }
}

// Entries whose content actually gets written.
fun contentWrittenFor: set RestoreEntry {
  { entry: RestoreEntry |
      entry not in rejectedByValidation
      and (ComparesParentAgainstRootStep in RestoreFenceStep implies
             entry.canonicalParent in insideOutputRoot)
      and (WritesViaExclusiveTemporaryStep in RestoreFenceStep implies
             entry not in PlantedTemporaryEntry) }
}

// Where the bytes land.  temp + rename replaces the final NAME without
// following it, so a planted symlink at the leaf cannot redirect the write;
// without that pair, the write follows the leaf symlink.
fun landingLocation[entry: RestoreEntry]: one Location {
  (WritesViaExclusiveTemporaryStep in RestoreFenceStep
   and PublishesByRenameStep in RestoreFenceStep)
    implies entry.canonicalParent
    else (entry in SymlinkAtLeafEntry implies entry.leafTarget
          else entry.canonicalParent)
}

// SAFETY 1: no content is ever written outside the output root.
pred RestoreWritesNoContentOutsideRoot {
  all entry: contentWrittenFor | landingLocation[entry] in insideOutputRoot
}

// SAFETY 2, the strong form.  This is FALSE of the code -- see finding CH-4
// in LEDGER.md.  It is kept as a named predicate so the probe can exhibit
// the counterexample rather than leaving the gap in prose.
pred RestoreCreatesNoDirectoryOutsideRoot {
  all entry: directoriesCreatedFor | entry.canonicalParent in insideOutputRoot
}

// SAFETY 2, the form that actually holds.  `create_dir_all(parent)` runs
// BEFORE the canonicalised parent is compared against the root, so when the
// output tree already contains a symlink among an entry's parent
// components, the directories are created through it and only then does the
// fence refuse the write.  Content never escapes (that is C9); empty
// directories can.  Stating the guarded version is what makes the gate green
// for a true reason instead of red for a known one.
pred RestoreCreatesNoDirectoryOutsideRootAbsentPlantedSymlinks {
  no SymlinkedParentEntry implies RestoreCreatesNoDirectoryOutsideRoot
}

// The extracted fence really is the whole set the model reasons about.
pred RestoreFenceIsFullyEnforced {
  some RestoreFenceStep
  some EnforcedRejection
  FenceStep in RestoreFenceStep
  PathRejection in EnforcedRejection
}


// --- CH-2 propositions ----------------------------------------------------

// Extracted fact: the two parse paths really do run different decoders.
pred TreeAndCommitParsePathsUseDifferentDecoders {
  some DecoderOnTreeParsePath
  some DecoderOnCommitParsePath
  DecoderOnTreeParsePath != DecoderOnCommitParsePath
}

// Extracted fact, and the uncomfortable one: the decoder on the path whose
// bytes ARE the content address carries no model binding in this domain.
pred TheTreeParsingDecoderCarriesNoModelBinding {
  no (DecoderOnTreeParsePath & ModelBoundDecoder)
}

// The assumption, named so it can be withdrawn.
pred DecodersAgreeOnEveryInput {
  some AssumedDecoderAgreement
}

pred EngineDecoderIsVerified {
  some AssumedEngineDecoderVerification
}

// Decoders whose behaviour is actually pinned: one that carries a model
// binding of its own, the engine's when it is verified, and chronicle's
// ONLY by riding on agreement with a verified engine decoder.
fun trustedDecoders: set VarintDecoder {
  ModelBoundDecoder
  + (EngineDecoderIsVerified implies EngineVarintDecoder else none)
  + ((DecodersAgreeOnEveryInput and EngineDecoderIsVerified)
       implies TreeParsingVarintDecoder else none)
}

// What the assumption buys.  The first draft of this predicate had
// `DecoderOnTreeParsePath in VarintDecoder` as its consequent, which is
// true by declaration -- a tautology, and the probe reported UNSAT and was
// right to.  Third time the probe has caught a decorative proposition of
// mine; it earns its place.
pred TreeParsePathInheritsTheEngineVerification {
  DecoderOnTreeParsePath in trustedDecoders
}


// ==========================================================================
// The WRITE-PATH-ONLY GUARANTEE family
// ==========================================================================
//
// C4/C5 and C12/C13 turned out to be the same shape twice, and a third
// instance exists in another domain.  Rather than invent a bespoke
// assumption each time, the shape gets a name:
//
//   a property P holds only because the WRITE path obeys a constraint C
//   that the READ path neither enforces nor promises.  Withdraw C and P
//   falls; properties carried by a check the read path really performs
//   stand.
//
// Atoms come from write-path-only-guarantees.txt, which also names, per
// row, the command whose SAT verdict shows what falls and the command whose
// UNSAT verdict shows what stands.  The gate reconciles rows against atoms
// in both directions and against the recorded verdicts, so a row cannot
// claim a demonstration that never ran.
//
// OWNERSHIP: a guarantee provided by another domain is recorded with no
// witnesses, and the registry hook refuses to let this domain attach a
// verdict to it.  That is the session contract 7b as a gate rule instead of a habit.

abstract sig WritePathOnlyGuarantee {}

// Provided by code this domain owns.
sig ProvidedByThisDomain in WritePathOnlyGuarantee {}
// Has both witnesses, i.e. this domain models a property resting on it.
sig ModelledHere in WritePathOnlyGuarantee {}
// EXTRACTED FROM CODE, not from the registry: does the read path actually
// enforce the constraint?  A row for which it does is not a member of this
// family any more and belongs out of the table.
sig ReadPathEnforcesTheConstraint in WritePathOnlyGuarantee {}

// The defining property of the family.  If the read path started enforcing
// a constraint, the guarantee would no longer be write-path-only.
pred WritePathOnlyGuaranteesAreNotReadPathEnforced {
  no ReadPathEnforcesTheConstraint
}

// A guarantee this domain both provides and depends on must be modelled
// here; leaving it unmodelled would be depending on something we own and
// have not checked.
pred GuaranteesThisDomainProvidesAreModelledHere {
  ProvidedByThisDomain in ModelledHere
}

// A family of one is a bespoke assumption wearing a general name.  Two
// members and at least one modelled here is the floor.
pred TheFamilyIsARealFamily {
  #WritePathOnlyGuarantee >= 2
  some ModelledHere
  some (WritePathOnlyGuarantee - ModelledHere)
}
