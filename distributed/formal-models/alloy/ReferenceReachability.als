// Model M5 of distributed/ARCHITECTURE.md (sections 10, 16, 17).
//
// Subject: the STRUCTURAL side of garbage collection -- reference-set
// reachability (manifest -> segment -> value log), reader-lease pins, the
// two-phase trash discipline, the reap-time recheck, and the restore
// self-heal.  Small-scope exhaustive over all shapes of the reference
// graph; the TIMING side (grace windows, clocks, epochs) lives in models
// M6 and M7.
//
// Two-state inductive style: each garbage-collection or environment step
// is a predicate over (preState, postState); the checks assert that every step
// preserves the loss-tier invariant.  The stale-scan race is reified as a
// GarbageCollectionRound atom carrying the manifest set the collector
// scanned (a subset of the currently valid manifests: missed recent
// publishes -- an unreadable manifest ABORTS the round, engine fail-closed
// rule, so "subset" is the only stale shape).
//
// Two-tier pairing (same structure as model M7):
//   Loss tier:      ProtectedFilesNeverPurgedIsPreserved -- purge never
//                   destroys a protected file.  Mutation M5-B (drop the
//                   purge-time recheck) must turn exactly this red.
//   Continuity tier: TrashNeverHitsProtected -- the reap-time recheck
//                   keeps even the TRASH phase away from protected files
//                   (a protected file in trash is a reader NotFound event
//                   until healed).  Mutation M5-A (drop the reap-time
//                   recheck, keeping only the stale scan) must turn
//                   exactly this red while the loss tier STAYS green --
//                   the second grace plus purge recheck absorb the
//                   damage.  The harness asserts both directions.
//
// Run entry: distributed/scripts/run-all-formal-models.sh (alloy exec).

module ReferenceReachability

abstract sig FileIdentifier {}

sig ManifestFile extends FileIdentifier {
    referencesSegments: set SegmentFile
}
sig SegmentFile extends FileIdentifier {
    referencesValueLogs: set ValueLogFile
}
sig ValueLogFile extends FileIdentifier {}

sig ReaderLease {
    pinsManifest: one ManifestFile
}

sig StorageState {
    validManifests: set ManifestFile,
    // v1.5 (review r4[1]/r4[21]): pending versions are reference-set ROOTS
    // (spec 6.5 / 10).  Without them the model could not represent the
    // r2[4] loss scenario at all, so the pending half of I7 had no
    // structural evidence while the spec claimed M5 provided it.
    pendingManifests: set ManifestFile,
    liveFiles: set FileIdentifier,
    trashedFiles: set FileIdentifier,
    purgedFiles: set FileIdentifier,
    activeLeases: set ReaderLease
}

// The collector's stale view, reified to stay first-order.
sig GarbageCollectionRound {
    scannedManifests: set ManifestFile
}

pred WellFormed[s: StorageState] {
    no s.liveFiles & s.trashedFiles
    no s.liveFiles & s.purgedFiles
    no s.trashedFiles & s.purgedFiles
    s.validManifests in s.liveFiles
    s.pendingManifests in s.liveFiles
    no s.validManifests & s.pendingManifests
}

fun closureOf[roots: set ManifestFile]: set FileIdentifier {
    roots + roots.referencesSegments
          + roots.referencesSegments.referencesValueLogs
}

// Protection roots: valid manifests plus lease-pinned manifests (the
// acquisition handshake re-verified the pin against a then-valid
// manifest; the pin keeps protecting while the lease lives).
// The TRUTH: what the spec says must never be destroyed (invariants use
// this).  Roots = valid versions + pending versions + lease pins.
fun protectedFiles[s: StorageState]: set FileIdentifier {
    closureOf[s.validManifests + s.pendingManifests
              + s.activeLeases.pinsManifest]
}

// What the COLLECTOR consults when deciding (guards use this).  Keeping it
// separate from the truth is what makes a fixture possible at all: a
// mutation of a shared definition weakens the guard and the invariant
// equally and is therefore inert -- observed for M5-C on 2026-08-17.
fun collectorProtectedView[s: StorageState]: set FileIdentifier {
    closureOf[s.validManifests + s.pendingManifests    // MUTATION:M5-C drop-pending-roots
              + s.activeLeases.pinsManifest]
}

pred NoProtectedPurged[s: StorageState] {
    no protectedFiles[s] & s.purgedFiles
}

// ---------------------------------------------------------------------
// Garbage-collection steps.  Only reference-set files (segments, value
// logs) go through two-phase trash; version files have their own guards
// (engine section 6) and are out of scope here.

pred GarbageCollectorTrashesFile[preState, postState: StorageState,
                                 target: FileIdentifier,
                                 round: GarbageCollectionRound] {
    round.scannedManifests in preState.validManifests
    target in SegmentFile + ValueLogFile
    target in preState.liveFiles
    // reference set computed from the STALE scan (plus current leases):
    target not in closureOf[round.scannedManifests
                            + preState.activeLeases.pinsManifest]
    // the reap-time recheck against the CURRENT world:
    target not in collectorProtectedView[preState]   // MUTATION:M5-A drop-reap-recheck
    postState.liveFiles = preState.liveFiles - target
    postState.trashedFiles = preState.trashedFiles + target
    postState.purgedFiles = preState.purgedFiles
    postState.validManifests = preState.validManifests
    postState.pendingManifests = preState.pendingManifests
    postState.activeLeases = preState.activeLeases
}

pred GarbageCollectorPurgesFile[preState, postState: StorageState,
                                target: FileIdentifier] {
    target in preState.trashedFiles
    // the purge-time recheck (second phase of two-phase discipline):
    target not in collectorProtectedView[preState]   // MUTATION:M5-B drop-purge-recheck
    postState.purgedFiles = preState.purgedFiles + target
    postState.trashedFiles = preState.trashedFiles - target
    postState.liveFiles = preState.liveFiles
    postState.validManifests = preState.validManifests
    postState.pendingManifests = preState.pendingManifests
    postState.activeLeases = preState.activeLeases
}

pred GarbageCollectorRestoresFile[preState, postState: StorageState,
                                  target: FileIdentifier] {
    target in preState.trashedFiles
    // The collector heals what ITS OWN view says is protected (v1.6, review
    // r5[16]): consulting the truth function here gave the implementation
    // omniscience it does not have, and made the guard/truth split
    // incomplete -- the very distinction that lets M5-C be a live fixture.
    target in collectorProtectedView[preState]
    postState.liveFiles = preState.liveFiles + target
    postState.trashedFiles = preState.trashedFiles - target
    postState.purgedFiles = preState.purgedFiles
    postState.validManifests = preState.validManifests
    postState.pendingManifests = preState.pendingManifests
    postState.activeLeases = preState.activeLeases
}

// ---------------------------------------------------------------------
// Environment steps.

// The pre-publish liveness protocol (engine section 4) passed BEFORE a
// racing rename: references were alive at touch time, so at publish time
// they are live or -- in the residual race window -- freshly trashed,
// but can never be purged (a purge lies a full second grace beyond the
// point where the touch would have started failing).
pred WriterPublishesManifest[preState, postState: StorageState,
                             published: ManifestFile] {
    published not in preState.validManifests
    published not in preState.purgedFiles
    published not in preState.trashedFiles
    closureOf[published] - published
        in (preState.liveFiles + preState.trashedFiles)
    postState.validManifests = preState.validManifests + published
    // commit: the pending becomes visible
    postState.pendingManifests = preState.pendingManifests - published
    postState.liveFiles = preState.liveFiles + published
    postState.trashedFiles = preState.trashedFiles
    postState.purgedFiles = preState.purgedFiles
    postState.activeLeases = preState.activeLeases
}

// prepare (spec 6.5): a pending manifest appears, its closure alive.
pred WriterPreparesPendingManifest[preState, postState: StorageState,
                                   prepared: ManifestFile] {
    prepared not in preState.validManifests
    prepared not in preState.pendingManifests
    prepared not in preState.purgedFiles
    // create_exclusive gives a fresh name: prepare can never land on a
    // name that is currently trashed (that would make the post state
    // non-well-formed -- the counterexample this model produced on first
    // run, and a modeling bug in the step rather than a protocol hole).
    prepared not in preState.trashedFiles
    closureOf[prepared] - prepared in preState.liveFiles
    postState.pendingManifests = preState.pendingManifests + prepared
    postState.liveFiles = preState.liveFiles + prepared
    postState.validManifests = preState.validManifests
    postState.trashedFiles = preState.trashedFiles
    postState.purgedFiles = preState.purgedFiles
    postState.activeLeases = preState.activeLeases
}

// A version superseded and aged out: it leaves the valid set and its
// version file is deleted directly (never trashed -- engine section 6).
pred ManifestBecomesInvalidAndIsDeleted[preState, postState: StorageState,
                                        manifest: ManifestFile] {
    manifest in preState.validManifests
    manifest not in preState.activeLeases.pinsManifest
    postState.validManifests = preState.validManifests - manifest
    postState.pendingManifests = preState.pendingManifests
    postState.liveFiles = preState.liveFiles - manifest
    postState.purgedFiles = preState.purgedFiles + manifest
    postState.trashedFiles = preState.trashedFiles
    postState.activeLeases = preState.activeLeases
}

// Lease acquisition handshake: the pin targets a currently valid
// manifest (create -> re-verify -> else retry; section 9.3).
pred ReaderAcquiresLease[preState, postState: StorageState, lease: ReaderLease] {
    lease not in preState.activeLeases
    lease.pinsManifest in preState.validManifests
    postState.activeLeases = preState.activeLeases + lease
    postState.validManifests = preState.validManifests
    postState.pendingManifests = preState.pendingManifests
    postState.liveFiles = preState.liveFiles
    postState.trashedFiles = preState.trashedFiles
    postState.purgedFiles = preState.purgedFiles
}

pred ReaderLeaseExpires[preState, postState: StorageState, lease: ReaderLease] {
    lease in preState.activeLeases
    postState.activeLeases = preState.activeLeases - lease
    postState.validManifests = preState.validManifests
    postState.pendingManifests = preState.pendingManifests
    postState.liveFiles = preState.liveFiles
    postState.trashedFiles = preState.trashedFiles
    postState.purgedFiles = preState.purgedFiles
}

pred AnyStep[preState, postState: StorageState] {
    some target: FileIdentifier, round: GarbageCollectionRound |
        GarbageCollectorTrashesFile[preState, postState, target, round]
    or some target: FileIdentifier |
        GarbageCollectorPurgesFile[preState, postState, target]
    or some target: FileIdentifier |
        GarbageCollectorRestoresFile[preState, postState, target]
    or some published: ManifestFile |
        WriterPublishesManifest[preState, postState, published]
    or some prepared: ManifestFile |
        WriterPreparesPendingManifest[preState, postState, prepared]
    or some manifest: ManifestFile |
        ManifestBecomesInvalidAndIsDeleted[preState, postState, manifest]
    or some lease: ReaderLease |
        ReaderAcquiresLease[preState, postState, lease]
    or some lease: ReaderLease |
        ReaderLeaseExpires[preState, postState, lease]
}

// ---------------------------------------------------------------------
// Checks.

// Loss tier: every step preserves "no protected file is purged".
assert ProtectedFilesNeverPurgedIsPreserved {
    all preState, postState: StorageState |
        (WellFormed[preState] and NoProtectedPurged[preState]
             and AnyStep[preState, postState])
            implies (WellFormed[postState] and NoProtectedPurged[postState])
}

// Continuity tier: the trash phase itself never touches a file the
// CURRENT world protects (the reap-time recheck is what makes the stale
// scan harmless).
assert TrashNeverHitsProtected {
    all preState, postState: StorageState, target: FileIdentifier,
            round: GarbageCollectionRound |
        (WellFormed[preState]
             and GarbageCollectorTrashesFile[preState, postState, target, round])
            implies target not in protectedFiles[preState]
}

check ProtectedFilesNeverPurgedIsPreserved for 6 but 2 StorageState, 2 GarbageCollectionRound
check TrashNeverHitsProtected for 6 but 2 StorageState, 2 GarbageCollectionRound

// ---------------------------------------------------------------------
// Anti-vacuity probes: `run` commands that must find an instance
// (SAT = the modeled flow is real).

// The residual race window is representable: a freshly published valid
// manifest referencing a trashed segment.
pred RaceWindowPublishReferencingTrashed[preState, postState: StorageState,
                                         published: ManifestFile] {
    WellFormed[preState] and NoProtectedPurged[preState]
    WriterPublishesManifest[preState, postState, published]
    some published.referencesSegments & preState.trashedFiles
}
run RaceWindowPublishReferencingTrashed for 5 but 2 StorageState

// The restore self-heal actually fires on such a file.
pred RestoreHealsProtectedTrashedFile[preState, postState: StorageState,
                                      target: FileIdentifier] {
    WellFormed[preState] and NoProtectedPurged[preState]
    target in protectedFiles[preState]
    GarbageCollectorRestoresFile[preState, postState, target]
}
run RestoreHealsProtectedTrashedFile for 5 but 2 StorageState

// An unprotected file really can complete the full two-phase death.
pred PurgeCompletesForUnprotectedFile[preState, postState: StorageState,
                                      target: FileIdentifier] {
    WellFormed[preState] and NoProtectedPurged[preState]
    GarbageCollectorPurgesFile[preState, postState, target]
}
run PurgeCompletesForUnprotectedFile for 5 but 2 StorageState

// The r2[4] scenario is representable at all: a segment referenced ONLY by
// a pending manifest (nothing valid reaches it).  Mutation M5-C removes
// pendings from the roots and must then let it be purged.
pred PendingOnlyReferencedSegmentExists[preState: StorageState] {
    WellFormed[preState]
    NoProtectedPurged[preState]
    some segment: SegmentFile |
        segment in closureOf[preState.pendingManifests]
        and segment not in closureOf[preState.validManifests]
        and segment in preState.liveFiles
}
run PendingOnlyReferencedSegmentExists for 5 but 1 StorageState
