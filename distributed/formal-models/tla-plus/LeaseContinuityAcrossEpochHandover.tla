------------------ MODULE LeaseContinuityAcrossEpochHandover ------------------
(***************************************************************************)
(* Model M7 of distributed/ARCHITECTURE.md (sections 9, 16, 17).           *)
(*                                                                         *)
(* Subject: a reader lease versus garbage collection across an epoch       *)
(* handover, under primary-local refresh (heartbeats stamp only the        *)
(* current primary's local mtime, section 5/9.1) and the cross-epoch       *)
(* re-anchoring rule (section 9.2: after an epoch install, the new         *)
(* primary reaps nothing until one full grace has passed on its own        *)
(* clock).                                                                 *)
(*                                                                         *)
(* TWO-TIER claim (sections 9.2 and 16), demonstrated as a PAIR:           *)
(*   Continuity tier (I6, invariant LeaseContinuityForCompliantReader):    *)
(*     a compliant reader's lease and pinned snapshot are never reaped.    *)
(*     Mutation M7-A (drop re-anchoring) must turn EXACTLY this red.       *)
(*   Loss tier (I7, invariant ReferencedFileNeverReaped): files            *)
(*     referenced by the latest valid version are protected by the         *)
(*     reference set alone -- independent of every clock.  It must STAY    *)
(*     green under M7-A and turn red only under M7-B (GC ignores the       *)
(*     reference set).  The harness asserts both directions.               *)
(*                                                                         *)
(* Compliance is built into the model as clock-advance guards: while the   *)
(* reader's session is live on the serving primary, that primary's clock   *)
(* cannot pass the point where the lease's apparent age would exceed       *)
(* grace/2 without a heartbeat landing first (heartbeat period grace/4     *)
(* plus one tolerated miss, engine section 6c); after a handover, the new  *)
(* primary's clock cannot pass install + grace/2 before the reader         *)
(* re-establishes.  A reader may explicitly ABANDON, which releases all    *)
(* guards -- that is the legitimately-dying-reader world, where the reap   *)
(* machinery (lease direct unlink; pinned files two-phase) must run        *)
(* (probes).                                                               *)
(*                                                                         *)
(* Clocks are per-node, independent, monotone, never compared across      *)
(* nodes by any protocol action (axiom A8).  In-domain jump budgets are    *)
(* Rocq model M6's territory.  The handover case is survivor promotion    *)
(* (recruit copies stamp fresh mtimes and are trivially safe, 6.4).       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    GraceTicks,        \* grace in clock ticks; heartbeat period = grace/4
    MaxClockTicks      \* state-space bound on each local clock

ASSUME GraceTicks >= 4 /\ MaxClockTicks >= 3 * GraceTicks

OldPrimary == "oldPrimary"
NewPrimary == "newPrimary"
Nodes == { OldPrimary, NewPrimary }

HalfGrace == GraceTicks \div 2

VARIABLES
    nodeRestartTick,     \* node -> its clock at its (single modeled)
                         \* process restart; 0 = never restarted
    epoch,               \* 1 (old primary serves) or 2 (new primary serves)
    clockAtNode,         \* node -> local clock ticks
    epochInstallTick,    \* NewPrimary's clock when it became primary
    leaseState,          \* "fresh" | "purged" (direct unlink, engine 6b)
    leaseMtimeAtNode,    \* node -> local stamp of last locally applied
                         \* heartbeat (creation stamp 0 initially, both
                         \* nodes: the lease file itself is replicated data)
    leaseTrashTick,      \* serving primary's clock at lease trashing
    pinnedFileState,     \* "present" | "trashed" | "purged": snapshot files
                         \* pinned ONLY by the lease
    pinnedTrashTick,     \* serving primary's clock at pinned-file trashing
    referencedFileState, \* "present" | "trashed" | "purged": a file
                         \* referenced by the latest valid version
    readerSessionEpoch,  \* epoch the reader's session currently targets
    readerAbandoned      \* reader gave up: compliance guards released

allVariables == << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                   leaseMtimeAtNode, leaseTrashTick, pinnedFileState,
                   pinnedTrashTick, referencedFileState, readerSessionEpoch,
                   readerAbandoned >>

ServingPrimary == IF epoch = 1 THEN OldPrimary ELSE NewPrimary

(* The section 9.2 rule, referenced by every reap/purge decision: one      *)
(* full grace after BOTH the epoch enable and the serving primary's own    *)
(* process start (v1.3b: the restart clause exists because refresh is      *)
(* non-persistent -- a crash can lose kernel-buffered mtimes, modeled as   *)
(* the restart resetting them to the creation stamp).                      *)
ReanchorSatisfied ==
    /\ \/ epoch = 1
       \/ clockAtNode[NewPrimary] - epochInstallTick >= GraceTicks   \* MUTATION:M7-A drop-reanchor
    /\ \/ nodeRestartTick[ServingPrimary] = 0
       \/ clockAtNode[ServingPrimary] - nodeRestartTick[ServingPrimary]
              >= GraceTicks                                          \* MUTATION:M7-C drop-restart-anchor

--------------------------------------------------------------------------

Init ==
    /\ nodeRestartTick = [ n \in Nodes |-> 0 ]
    /\ epoch = 1
    /\ clockAtNode = [ n \in Nodes |-> 0 ]
    /\ epochInstallTick = 0
    /\ leaseState = "fresh"
    /\ leaseMtimeAtNode = [ n \in Nodes |-> 0 ]
    /\ leaseTrashTick = 0
    /\ pinnedFileState = "present"
    /\ pinnedTrashTick = 0
    /\ referencedFileState = "present"
    /\ readerSessionEpoch = 1
    /\ readerAbandoned = FALSE

(* Clock advancement carries the compliance guards (see header).  A        *)
(* non-serving node's clock is always free; abandonment or a reaped lease  *)
(* releases everything.                                                    *)
ClockAdvances(node) ==
    /\ clockAtNode[node] < MaxClockTicks
    /\ ( \/ node /= ServingPrimary
         \/ readerAbandoned
         \/ leaseState /= "fresh"
         \/ /\ readerSessionEpoch = epoch
              \* while the session is live the reader keeps apparent age
              \* within grace/2: time cannot outrun the heartbeats
            /\ (clockAtNode[node] + 1) - leaseMtimeAtNode[node] <= HalfGrace
         \/ /\ readerSessionEpoch < epoch
              \* between install and re-establishment the reader is owed
              \* at most grace/2 of the new primary's time
            /\ (clockAtNode[node] + 1) - epochInstallTick <= HalfGrace )
    /\ clockAtNode' = [ clockAtNode EXCEPT ![node] = @ + 1 ]
    /\ UNCHANGED << nodeRestartTick, epoch, epochInstallTick, leaseState, leaseMtimeAtNode,
                    leaseTrashTick, pinnedFileState, pinnedTrashTick,
                    referencedFileState, readerSessionEpoch, readerAbandoned >>

(* Primary-local refresh: the heartbeat stamps ONLY the serving primary.   *)
ReaderHeartbeats ==
    /\ ~readerAbandoned
    /\ leaseState = "fresh"
    /\ readerSessionEpoch = epoch
    /\ leaseMtimeAtNode' = [ leaseMtimeAtNode EXCEPT
           ![ServingPrimary] = clockAtNode[ServingPrimary] ]
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseTrashTick, pinnedFileState, pinnedTrashTick,
                    referencedFileState, readerSessionEpoch, readerAbandoned >>

(* Survivor promotion: the new primary records its install tick (the      *)
(* re-anchor).  The old primary is fenced; heartbeats can no longer land   *)
(* there because the reader's session epoch is stale from here on.        *)
EpochHandoverToNewPrimary ==
    /\ epoch = 1
    /\ epoch' = 2
    /\ epochInstallTick' = clockAtNode[NewPrimary]
    /\ UNCHANGED << nodeRestartTick, clockAtNode, leaseState, leaseMtimeAtNode, leaseTrashTick,
                    pinnedFileState, pinnedTrashTick, referencedFileState,
                    readerSessionEpoch, readerAbandoned >>

(* StaleEpoch noticed; session re-established against the new primary.     *)
ReaderReestablishesSession ==
    /\ ~readerAbandoned
    /\ readerSessionEpoch < epoch
    /\ readerSessionEpoch' = epoch
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseMtimeAtNode, leaseTrashTick, pinnedFileState,
                    pinnedTrashTick, referencedFileState, readerAbandoned >>

(* The reader may give up at any moment; from here the lease must age out  *)
(* and be collected (the legitimate reap path, exercised by probes).       *)
ReaderAbandons ==
    /\ ~readerAbandoned
    /\ readerAbandoned' = TRUE
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseMtimeAtNode, leaseTrashTick, pinnedFileState,
                    pinnedTrashTick, referencedFileState, readerSessionEpoch >>

(* A single modeled process restart of either node: monotonic anchors     *)
(* reset, and the node's kernel-buffered lease mtime is lost (reverts to   *)
(* the creation stamp -- refresh is non-persistent, section 5).            *)
PrimaryProcessRestarts(node) ==
    /\ nodeRestartTick[node] = 0
    /\ clockAtNode[node] > 0
    /\ nodeRestartTick' = [ nodeRestartTick EXCEPT
           ![node] = clockAtNode[node] ]
    /\ leaseMtimeAtNode' = [ leaseMtimeAtNode EXCEPT ![node] = 0 ]
    /\ UNCHANGED << epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseTrashTick, pinnedFileState, pinnedTrashTick,
                    referencedFileState, readerSessionEpoch, readerAbandoned >>

--------------------------------------------------------------------------
(* Garbage collection at the serving primary.  Age is measured strictly    *)
(* against the serving primary's OWN clock and OWN stamps (axiom A8).      *)

(* Lease files are reaped by DIRECT unlink after grace (engine 6b Lease   *)
(* row; two-phase trash is for reference-set files only -- review [43]).   *)
GarbageCollectorUnlinksLease ==
    /\ leaseState = "fresh"
    /\ clockAtNode[ServingPrimary] - leaseMtimeAtNode[ServingPrimary]
           >= GraceTicks
    /\ ReanchorSatisfied
    /\ leaseState' = "purged"
    /\ leaseTrashTick' = clockAtNode[ServingPrimary]
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseMtimeAtNode,
                    pinnedFileState, pinnedTrashTick, referencedFileState,
                    readerSessionEpoch, readerAbandoned >>

(* Once the lease is purged the pin is gone; the snapshot's files are      *)
(* unreferenced and age-reapable (their stamps are creation-old).          *)
GarbageCollectorTrashesPinnedFile ==
    /\ pinnedFileState = "present"
    /\ leaseState = "purged"
    /\ ReanchorSatisfied
    /\ pinnedFileState' = "trashed"
    /\ pinnedTrashTick' = clockAtNode[ServingPrimary]
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseMtimeAtNode, leaseTrashTick, referencedFileState,
                    readerSessionEpoch, readerAbandoned >>

GarbageCollectorPurgesPinnedFile ==
    /\ pinnedFileState = "trashed"
    /\ clockAtNode[ServingPrimary] - pinnedTrashTick >= GraceTicks
    /\ ReanchorSatisfied
    /\ pinnedFileState' = "purged"
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseMtimeAtNode, leaseTrashTick, pinnedTrashTick,
                    referencedFileState, readerSessionEpoch, readerAbandoned >>

(* Disabled in the base model: the reference-set check is what keeps GC    *)
(* away from files referenced by the latest valid version, regardless of   *)
(* any clock reading.  Mutation M7-B removes that check; the loss-tier     *)
(* invariant must then turn red -- and must NOT turn red under M7-A.       *)
GarbageCollectorReapsReferencedFileIgnoringReferenceSet ==
    /\ FALSE                                        \* MUTATION:M7-B ignore-reference-set
    /\ referencedFileState = "present"
    /\ ReanchorSatisfied
    /\ referencedFileState' = "purged"
    /\ UNCHANGED << nodeRestartTick, epoch, clockAtNode, epochInstallTick, leaseState,
                    leaseMtimeAtNode, leaseTrashTick, pinnedFileState,
                    pinnedTrashTick, readerSessionEpoch, readerAbandoned >>

--------------------------------------------------------------------------

Next ==
    \/ \E n \in Nodes : ClockAdvances(n)
    \/ \E n \in Nodes : PrimaryProcessRestarts(n)
    \/ ReaderHeartbeats
    \/ EpochHandoverToNewPrimary
    \/ ReaderReestablishesSession
    \/ ReaderAbandons
    \/ GarbageCollectorUnlinksLease
    \/ GarbageCollectorTrashesPinnedFile
    \/ GarbageCollectorPurgesPinnedFile
    \/ GarbageCollectorReapsReferencedFileIgnoringReferenceSet

Spec == Init /\ [][Next]_allVariables

--------------------------------------------------------------------------

TypeInvariant ==
    /\ epoch \in {1, 2}
    /\ \A n \in Nodes : clockAtNode[n] \in 0..MaxClockTicks
    /\ leaseState \in { "fresh", "purged" }
    /\ pinnedFileState \in { "present", "trashed", "purged" }
    /\ referencedFileState \in { "present", "trashed", "purged" }
    /\ readerSessionEpoch \in {1, 2}

(* Continuity tier (invariant I6): a compliant (non-abandoning) reader     *)
(* keeps its lease and its pinned snapshot.                                *)
LeaseContinuityForCompliantReader ==
    ~readerAbandoned =>
        /\ leaseState = "fresh"
        /\ pinnedFileState = "present"

(* Loss tier (invariant I7): the reference set alone protects referenced   *)
(* files, whatever the clocks do.                                          *)
ReferencedFileNeverReaped == referencedFileState = "present"

--------------------------------------------------------------------------
(* Anti-vacuity probes (expected RED).                                     *)

(* The legitimate reap path runs to completion: an abandoned reader's      *)
(* lease and pinned files are fully collected.                             *)
SanityProbeAbandonedLeaseFullyCollectedUnreached ==
    ~( /\ readerAbandoned
       /\ leaseState = "purged"
       /\ pinnedFileState = "purged" )

(* Live continuation across handover: epoch 2, session re-established,    *)
(* and a heartbeat has actually landed on the new primary.                 *)
SanityProbeHandoverContinuationUnreached ==
    ~( /\ epoch = 2
       /\ readerSessionEpoch = 2
       /\ leaseState = "fresh"
       /\ leaseMtimeAtNode[NewPrimary] > 0 )

(* The pre-handover world is real too: heartbeats landed on the old        *)
(* primary before the epoch changed.                                       *)
SanityProbePreHandoverHeartbeatUnreached ==
    ~( /\ epoch = 2
       /\ leaseMtimeAtNode[OldPrimary] > 0 )

============================================================================
