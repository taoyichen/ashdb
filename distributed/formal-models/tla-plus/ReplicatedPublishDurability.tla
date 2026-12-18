--------------------- MODULE ReplicatedPublishDurability ---------------------
(***************************************************************************)
(* Model M3 of distributed/ARCHITECTURE.md (sections 6.5, 7.4, 17).        *)
(* v2 (spec v1.2): TWO-PHASE VISIBILITY publish.                           *)
(*                                                                         *)
(* The v1 model exposed versions per member at link time; review round 1   *)
(* finding [0] (critical) showed that this lets a snapshot reader observe  *)
(* a version that a later authoritative copy erases -- an observable       *)
(* rollback breaking invariant I4's historical form.  Spec v1.2 replaces   *)
(* the publish internals with two-phase visibility (section 6.5):          *)
(*   prepare: pending file on ALL members (invisible to readers)           *)
(*   commit:  followers first, primary last                                *)
(*   ack:     after the primary's own commit (= visible everywhere)        *)
(* plus the AUTHORITY PROMOTION rule: a reconfiguration's authority        *)
(* promotes all of its pending versions to visible.  Publish has no abort, *)
(* so promotion is always legal; any version ever observed by any reader   *)
(* was committed somewhere, hence prepared EVERYWHERE, hence at least      *)
(* pending on every possible authority -- promotion preserves it.          *)
(*                                                                         *)
(* Verified invariants (ARCHITECTURE.md section 16):                       *)
(*   I3 AckedPublishesFullyPresent (acked/stands => visible on every       *)
(*      serving member).                                                   *)
(*   I4 NoObservableRollback + AtMostOneContentPerVersion: the HISTORICAL  *)
(*      form -- an observation, once made, is never re-bound or erased     *)
(*      within the serving configuration (reader observations are a        *)
(*      history variable).                                                 *)
(*   I5 NoFalseAbsenceAdjudication (adjudicated-absent means absent from   *)
(*      visible AND pending).                                              *)
(*                                                                         *)
(* Layering note (v3, 2026-08-20): reconfiguration's CONCURRENCY is still  *)
(* model M2's coverage -- publish actions are disabled while one is in     *)
(* flight here.  What is NO LONGER collapsed is the internal order of      *)
(* section 7.2 steps 4b and 4c: promote, then freeze, then install.  The   *)
(* previous note deferred that order to M2 as well, and M2 has no pending  *)
(* versions at all (grep 'pending' finds nothing there), so the rule from  *)
(* review r2[7] had no coverage in any model -- a deferral pointing at a   *)
(* model without the concept.                                             *)
(* Retired members' directories (stale snapshot window, bounded by         *)
(* retirement) are spec section 6.5's residual, not modeled here.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    StorageNodes,       \* e.g. {s1, s2, s3}
    PublishAttempts,    \* opaque publish-attempt identifiers (= contents)
    NoAttempt,          \* model value: version slot empty
    MaxEpochNumber,     \* bound on epochs
    MaxVersionNumber    \* bound on version numbers

ASSUME NoAttempt \notin PublishAttempts

VersionNumbers == 1..MaxVersionNumber

ValidMemberSets ==
    { M \in SUBSET StorageNodes : Cardinality(M) \in {1, 2, 3} }

VARIABLES
    shardConfiguration,     \* [epoch, primary, members] -- Active only
    memberVisibleVersions,  \* node -> [version -> attempt or NoAttempt]
    memberPendingVersions,  \* node -> [version -> attempt or NoAttempt]
    publishStatus,          \* attempt -> "unstarted" | "inflight" | "acked"
                            \*            | "stands" | "absent"
    publishEpoch,           \* attempt -> epoch it was started under
    publishTargetVersion,   \* attempt -> version its prepare targeted
    publishPreparedBy,      \* attempt -> members holding the pending file
    publishCommittedBy,     \* attempt -> members that made it visible
    readerObservations,     \* history: set of [version, attempt] any
                            \* snapshot reader has ever seen (I4 witness)
    reconfiguration         \* in-flight reconfiguration, or Inactive...

allVariables == << shardConfiguration, memberVisibleVersions,
                   memberPendingVersions, publishStatus, publishEpoch,
                   publishTargetVersion, publishPreparedBy,
                   publishCommittedBy, readerObservations,
                   reconfiguration >>

--------------------------------------------------------------------------

HighestKnownVersion(node) ==
    LET occupied == { v \in VersionNumbers :
                        \/ memberVisibleVersions[node][v] /= NoAttempt
                        \/ memberPendingVersions[node][v] /= NoAttempt }
    IN IF occupied = {} THEN 0
       ELSE CHOOSE v \in occupied : \A w \in occupied : w <= v

EmptyView == [ v \in VersionNumbers |-> NoAttempt ]

(* A canonical inactive value: every field is fixed, so an idle system has *)
(* exactly ONE reconfiguration value and the added variable costs no state *)
(* while nothing is reconfiguring.                                        *)
SomeNode == CHOOSE n \in StorageNodes : TRUE

InactiveReconfiguration ==
    [ active     |-> FALSE,
      authority  |-> SomeNode,
      newMembers |-> {},
      newPrimary |-> SomeNode,
      promoted   |-> FALSE,
      frozen     |-> FALSE,
      manifest   |-> EmptyView ]

Init ==
    /\ shardConfiguration \in
           { [ epoch |-> 1, primary |-> p, members |-> M ] :
                 M \in ValidMemberSets, p \in StorageNodes }
    /\ shardConfiguration.primary \in shardConfiguration.members
    /\ memberVisibleVersions =
           [ n \in StorageNodes |-> [ v \in VersionNumbers |-> NoAttempt ] ]
    /\ memberPendingVersions =
           [ n \in StorageNodes |-> [ v \in VersionNumbers |-> NoAttempt ] ]
    /\ publishStatus = [ t \in PublishAttempts |-> "unstarted" ]
    /\ publishEpoch = [ t \in PublishAttempts |-> 0 ]
    /\ publishTargetVersion = [ t \in PublishAttempts |-> 0 ]
    /\ publishPreparedBy = [ t \in PublishAttempts |-> {} ]
    /\ publishCommittedBy = [ t \in PublishAttempts |-> {} ]
    /\ readerObservations = {}
    /\ reconfiguration = InactiveReconfiguration

(* prepare at the primary: version allocation counts visible AND pending   *)
(* (section 6.5: pending counts toward allocation, preventing same-number  *)
(* re-minting).                                                            *)
(* The version number always comes from the primary's view (the engine's   *)
(* commit protocol reads it there); WHICH member the pending first lands   *)
(* on is the prepare-ordering rule, and it must be mutable for the rule to *)
(* be testable -- the r4[1] reviewer showed a mutant deleting the ordering *)
(* staying green precisely because the model hard-coded the primary here.  *)
ClientStartsPublish(attempt, startNode) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "unstarted"
    /\ startNode \in shardConfiguration.members
    /\ startNode = shardConfiguration.primary   \* MUTATION:M3-H allow-follower-first-prepare
    /\ LET primary == startNode
           target == HighestKnownVersion(shardConfiguration.primary) + 1
       IN
         /\ target <= MaxVersionNumber
         /\ publishStatus' = [ publishStatus EXCEPT ![attempt] = "inflight" ]
         /\ publishEpoch' = [ publishEpoch EXCEPT
                ![attempt] = shardConfiguration.epoch ]
         /\ publishTargetVersion' = [ publishTargetVersion EXCEPT
                ![attempt] = target ]
         /\ publishPreparedBy' = [ publishPreparedBy EXCEPT
                ![attempt] = {primary} ]
         /\ memberPendingVersions' = [ memberPendingVersions EXCEPT
                ![primary][target] = attempt ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    publishCommittedBy, readerObservations,
                    reconfiguration >>

(* prepare-primary-first (spec 6.5, v1.4): followers may only prepare      *)
(* AFTER the primary holds the pending.  ClientStartsPublish always lands  *)
(* at the primary, so this guard is what makes the ordering rule explicit  *)
(* and mutable -- review r4[1] proved a mutant deleting the ordering       *)
(* stayed green because nothing in the model asserted it.                  *)
MemberPrepares(attempt, node) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "inflight"
    /\ publishEpoch[attempt] = shardConfiguration.epoch
    /\ node \in shardConfiguration.members
    /\ node \notin publishPreparedBy[attempt]
    /\ shardConfiguration.primary \in publishPreparedBy[attempt]
    /\ memberPendingVersions[node][publishTargetVersion[attempt]] = NoAttempt
    /\ memberVisibleVersions[node][publishTargetVersion[attempt]] = NoAttempt
    /\ memberPendingVersions' = [ memberPendingVersions EXCEPT
           ![node][publishTargetVersion[attempt]] = attempt ]
    /\ publishPreparedBy' = [ publishPreparedBy EXCEPT
           ![attempt] = @ \union {node} ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions, publishStatus,
                    publishEpoch, publishTargetVersion, publishCommittedBy,
                    readerObservations,
                    reconfiguration >>

(* commit gate: EVERY member holds the pending file; followers commit      *)
(* first.                                                                  *)
MemberCommitsAsFollower(attempt, node) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "inflight"
    /\ publishEpoch[attempt] = shardConfiguration.epoch
    /\ publishPreparedBy[attempt] = shardConfiguration.members   \* MUTATION:M3-F commit-before-prepare-all
    /\ node \in shardConfiguration.members
    /\ node /= shardConfiguration.primary
    /\ memberPendingVersions[node][publishTargetVersion[attempt]] = attempt
    /\ memberVisibleVersions' = [ memberVisibleVersions EXCEPT
           ![node][publishTargetVersion[attempt]] = attempt ]
    /\ memberPendingVersions' = [ memberPendingVersions EXCEPT
           ![node][publishTargetVersion[attempt]] = NoAttempt ]
    /\ publishCommittedBy' = [ publishCommittedBy EXCEPT
           ![attempt] = @ \union {node} ]
    /\ UNCHANGED << shardConfiguration, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    readerObservations,
                    reconfiguration >>

(* the primary exposes LAST: its commit implies visibility everywhere.     *)
PrimaryCommitsLast(attempt) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "inflight"
    /\ publishEpoch[attempt] = shardConfiguration.epoch
    /\ publishCommittedBy[attempt] =
           shardConfiguration.members \ {shardConfiguration.primary}
    /\ memberPendingVersions[shardConfiguration.primary]
           [publishTargetVersion[attempt]] = attempt
    /\ memberVisibleVersions' = [ memberVisibleVersions EXCEPT
           ![shardConfiguration.primary][publishTargetVersion[attempt]]
               = attempt ]
    /\ memberPendingVersions' = [ memberPendingVersions EXCEPT
           ![shardConfiguration.primary][publishTargetVersion[attempt]]
               = NoAttempt ]
    /\ publishCommittedBy' = [ publishCommittedBy EXCEPT
           ![attempt] = @ \union {shardConfiguration.primary} ]
    /\ UNCHANGED << shardConfiguration, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    readerObservations,
                    reconfiguration >>

ClientReceivesPublishAck(attempt) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "inflight"
    /\ publishEpoch[attempt] = shardConfiguration.epoch
    /\ publishCommittedBy[attempt] = shardConfiguration.members   \* MUTATION:M3-C ack-below-all
    /\ publishStatus' = [ publishStatus EXCEPT ![attempt] = "acked" ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    memberPendingVersions, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy, readerObservations,
                    reconfiguration >>

(* A snapshot reader observes any VISIBLE version at any serving member    *)
(* (pending files never appear in list results).  Observations are the    *)
(* history against which I4's historical form is checked.                  *)
ReaderObservesVersion(node, version) ==
    /\ ~reconfiguration.active
    /\ node \in shardConfiguration.members
    /\ memberVisibleVersions[node][version] /= NoAttempt
    /\ readerObservations' = readerObservations \union
           { [ version |-> version,
               attempt |-> memberVisibleVersions[node][version] ] }
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    memberPendingVersions, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy,
                    reconfiguration >>

AttemptVisibleInServingConfiguration(attempt) ==
    \E node \in shardConfiguration.members, v \in VersionNumbers :
        /\ \/ memberVisibleVersions[node][v] = attempt
           \/ memberPendingVersions[node][v] = attempt
        /\ TRUE                                   \* MUTATION:M3-A scan-above-target-only

ClientAdjudicatesSuspendedPublish(attempt) ==
    /\ ~reconfiguration.active
    /\ publishStatus[attempt] = "inflight"
    /\ publishEpoch[attempt] < shardConfiguration.epoch   \* MUTATION:M3-D adjudicate-live-epoch
    /\ IF AttemptVisibleInServingConfiguration(attempt)
         THEN publishStatus' = [ publishStatus EXCEPT ![attempt] = "stands" ]
         ELSE publishStatus' = [ publishStatus EXCEPT ![attempt] = "absent" ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    memberPendingVersions, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy, readerObservations,
                    reconfiguration >>

(* Reconfiguration, section 7.2 steps 4/4b/4c/5, in the ORDER the spec     *)
(* mandates.  Concurrency with publishes is still M2's coverage (publish   *)
(* actions are disabled while reconfiguration.active), but the internal    *)
(* order is open here, because that is the rule under test:               *)
(*                                                                         *)
(*   4   begin: controller fixes the authority, the new members and the    *)
(*       new primary (map CAS in the spec)                                 *)
(*   4b  the authority promotes ALL its pending versions to visible        *)
(*   4c  ONLY THEN is the authority's manifest frozen into the plan record *)
(*   5   members install from the FROZEN manifest, and the epoch advances  *)
(*                                                                         *)
(* Freezing before promoting makes every authority that carries pending    *)
(* freeze a manifest missing the versions about to be promoted, so the     *)
(* members install without them while the authority keeps them -- review   *)
(* r2[7], which changed the spec text and until now had no model anywhere. *)
ControllerBeginsReconfiguration(newMembers, newPrimary, authorityNode) ==
    /\ ~reconfiguration.active
    /\ shardConfiguration.epoch + 1 <= MaxEpochNumber
    /\ newMembers \in ValidMemberSets
    /\ newPrimary \in newMembers
    /\ authorityNode \in shardConfiguration.members
    /\ reconfiguration' = [ active     |-> TRUE,
                            authority  |-> authorityNode,
                            newMembers |-> newMembers,
                            newPrimary |-> newPrimary,
                            promoted   |-> FALSE,
                            frozen     |-> FALSE,
                            manifest   |-> EmptyView ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    memberPendingVersions, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy, readerObservations >>

(* Step 4b.  Promotion with the section 6.5 OCCUPANCY CHECK (visible wins   *)
(* over a same-numbered pending, which can only be an older-generation      *)
(* leftover).  NOT mutation-covered here and deliberately so: in this       *)
(* model a node never holds visible and pending at the same version         *)
(* (prepare needs both slots empty, commit renames), so the branch is       *)
(* unreachable and a mutation of it is inert -- caught by the               *)
(* state-count-equality check on 2026-08-17 and retired per R3.             *)
(* Covering it needs cross-generation pending retention (round-4 debt).     *)
AuthorityPromotesPendingVersions ==
    /\ reconfiguration.active
    /\ ~reconfiguration.promoted
    /\ LET authorityNode == reconfiguration.authority
           promotedView ==
             [ v \in VersionNumbers |->
                 IF memberVisibleVersions[authorityNode][v] /= NoAttempt
                   THEN memberVisibleVersions[authorityNode][v]
                   ELSE memberPendingVersions[authorityNode][v] ]   \* MUTATION:M3-E drop-promotion
       IN
         /\ memberVisibleVersions' = [ memberVisibleVersions EXCEPT
                ![authorityNode] = promotedView ]
         (* A pending slot is cleared BECAUSE it became visible, never       *)
         (* independently.  Clearing unconditionally (the first version of   *)
         (* this action) turned mutation M3-E from "promotion did not        *)
         (* happen" into "the pending files were destroyed" -- a different,  *)
         (* louder fault that would have credited the fixture with covering  *)
         (* a rule it no longer exercised.                                   *)
         /\ memberPendingVersions' = [ memberPendingVersions EXCEPT
                ![authorityNode] = [ v \in VersionNumbers |->
                    IF promotedView[v] /= NoAttempt
                      THEN NoAttempt
                      ELSE memberPendingVersions[authorityNode][v] ] ]
    /\ reconfiguration' = [ reconfiguration EXCEPT !.promoted = TRUE ]
    /\ UNCHANGED << shardConfiguration, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy, readerObservations >>

(* Step 4c.  The guard below IS the ordering rule: freezing is legal only   *)
(* once promotion has happened.  Deleting it is mutation M3-I.              *)
ControllerFreezesAuthorityManifest ==
    /\ reconfiguration.active
    /\ ~reconfiguration.frozen
    /\ reconfiguration.promoted                    \* MUTATION:M3-I freeze-before-promotion
    /\ reconfiguration' = [ reconfiguration EXCEPT
           !.frozen = TRUE,
           !.manifest = memberVisibleVersions[reconfiguration.authority] ]
    /\ UNCHANGED << shardConfiguration, memberVisibleVersions,
                    memberPendingVersions, publishStatus, publishEpoch,
                    publishTargetVersion, publishPreparedBy,
                    publishCommittedBy, readerObservations >>

(* Step 5.  Members install from the FROZEN manifest -- never from the      *)
(* authority read live (7.3: a live read lets a wiped-then-restored         *)
(* authority feed different bytes to different members).  Extras on reused  *)
(* members are quarantined, never merged (6.3).                             *)
MembersInstallFromFrozenManifest ==
    /\ reconfiguration.active
    /\ reconfiguration.frozen
    /\ memberVisibleVersions' =
           [ n \in StorageNodes |->
               IF n \in reconfiguration.newMembers
                 THEN reconfiguration.manifest
                 ELSE memberVisibleVersions[n] ]
    (* pendings of the incoming group are CLEARED, never kept: a reused    *)
    (* member's stale pending is exactly the union-disease residue         *)
    (* two-phase visibility leaves possible (visible extras cannot exist:  *)
    (* visible => prepared everywhere => promoted).                        *)
    /\ memberPendingVersions' =
           [ n \in StorageNodes |->
               IF n \in reconfiguration.newMembers
                 THEN EmptyView                          \* MUTATION:M3-B union-merge
                 ELSE memberPendingVersions[n] ]
    /\ shardConfiguration' = [ epoch   |-> shardConfiguration.epoch + 1,
                               primary |-> reconfiguration.newPrimary,
                               members |-> reconfiguration.newMembers ]
    /\ reconfiguration' = InactiveReconfiguration
    /\ UNCHANGED << publishStatus, publishEpoch, publishTargetVersion,
                    publishPreparedBy, publishCommittedBy,
                    readerObservations >>

--------------------------------------------------------------------------

Next ==
    \/ \E t \in PublishAttempts, n \in StorageNodes :
           ClientStartsPublish(t, n)
    \/ \E t \in PublishAttempts, n \in StorageNodes : MemberPrepares(t, n)
    \/ \E t \in PublishAttempts, n \in StorageNodes :
           MemberCommitsAsFollower(t, n)
    \/ \E t \in PublishAttempts : PrimaryCommitsLast(t)
    \/ \E t \in PublishAttempts : ClientReceivesPublishAck(t)
    \/ \E n \in StorageNodes, v \in VersionNumbers :
           ReaderObservesVersion(n, v)
    \/ \E t \in PublishAttempts : ClientAdjudicatesSuspendedPublish(t)
    \/ \E M \in ValidMemberSets, p \in StorageNodes, a \in StorageNodes :
           ControllerBeginsReconfiguration(M, p, a)
    \/ AuthorityPromotesPendingVersions
    \/ ControllerFreezesAuthorityManifest
    \/ MembersInstallFromFrozenManifest

Spec == Init /\ [][Next]_allVariables

--------------------------------------------------------------------------

TypeInvariant ==
    /\ shardConfiguration.epoch \in 1..MaxEpochNumber
    /\ shardConfiguration.members \in ValidMemberSets
    /\ shardConfiguration.primary \in shardConfiguration.members
    /\ \A n \in StorageNodes, v \in VersionNumbers :
           /\ memberVisibleVersions[n][v] \in PublishAttempts \union {NoAttempt}
           /\ memberPendingVersions[n][v] \in PublishAttempts \union {NoAttempt}
    /\ \A t \in PublishAttempts :
           publishStatus[t] \in { "unstarted", "inflight", "acked",
                                  "stands", "absent" }
    /\ reconfiguration.active \in BOOLEAN
    /\ reconfiguration.promoted \in BOOLEAN
    /\ reconfiguration.frozen \in BOOLEAN
    /\ reconfiguration.authority \in StorageNodes
    /\ reconfiguration.newMembers \in ValidMemberSets \union {{}}
    /\ reconfiguration.newPrimary \in StorageNodes
    /\ \A v \in VersionNumbers :
           reconfiguration.manifest[v] \in PublishAttempts \union {NoAttempt}
    (* NO clause here restating "frozen => promoted".  It was written, and  *)
    (* it made mutation M3-I red on TypeInvariant in three states -- the     *)
    (* mutated guard caught by its own restatement, before any damage        *)
    (* occurred.  That is a fixture proving the mutation was applied, not    *)
    (* that the rule matters.  The rule has to earn its place by the harm    *)
    (* its absence causes, which is what M3-I is pinned to instead.          *)

(* The ack contract (engine semantics): an acked publish is VISIBLE at    *)
(* the primary -- primary-last commit ordering delivers this; an ack       *)
(* issued on any earlier commit breaks it (mutation M3-C).                 *)
AckedImpliesPrimaryVisible ==
    \A t \in PublishAttempts :
        publishStatus[t] \in { "acked", "stands" } =>
            memberVisibleVersions[shardConfiguration.primary]
                [publishTargetVersion[t]] = t

AckedPublishesFullyPresent ==
    \A t \in PublishAttempts :
        publishStatus[t] \in { "acked", "stands" } =>
            \A n \in shardConfiguration.members :
                \/ memberVisibleVersions[n][publishTargetVersion[t]] = t
                \/ memberPendingVersions[n][publishTargetVersion[t]] = t

(* I4, current-configuration form: one content per version across          *)
(* visible AND pending in the serving group.                               *)
AtMostOneContentPerVersion ==
    \A v \in VersionNumbers :
        Cardinality( ( { memberVisibleVersions[n][v] :
                             n \in shardConfiguration.members }
                       \union
                       { memberPendingVersions[n][v] :
                             n \in shardConfiguration.members } )
                     \ {NoAttempt} ) <= 1

(* The structural property GC completeness rests on (spec 10, v1.5,        *)
(* review r4[1]): every live pending anywhere in the group is also a       *)
(* pending (or already-committed version) at the primary.  Mutation M3-H   *)
(* deletes the prepare ordering and must turn this red.                    *)
PrimaryHoldsEveryLivePending ==
    \A n \in shardConfiguration.members, v \in VersionNumbers :
        memberPendingVersions[n][v] /= NoAttempt =>
            \/ memberPendingVersions[shardConfiguration.primary][v]
                   = memberPendingVersions[n][v]
            \/ memberVisibleVersions[shardConfiguration.primary][v]
                   = memberPendingVersions[n][v]

(* I4's allocation clause (v1.4, review r3[20]): WITHIN one epoch the      *)
(* primary serializes allocation over visible UNION pending, so two live    *)
(* attempts of that epoch never share a version number.  Across epochs a    *)
(* number abandoned by an adjudicated-absent attempt MAY be reused -- that  *)
(* is the designed path (6.5/7.4), and NoObservableRollback is what keeps   *)
(* reuse away from anything a reader ever saw.                              *)
DistinctAttemptsUseDistinctVersionsWithinEpoch ==
    \A t1, t2 \in PublishAttempts :
        ( /\ t1 /= t2
          /\ publishTargetVersion[t1] /= 0
          /\ publishTargetVersion[t2] /= 0
          /\ publishEpoch[t1] = publishEpoch[t2] )
            => publishTargetVersion[t1] /= publishTargetVersion[t2]

(* I4, HISTORICAL form (the v1.2 payoff): an observation, once made, is    *)
(* never re-bound to different bytes and never erased from the serving     *)
(* configuration -- every serving member holds it visible, or still holds  *)
(* its pending file (mid-rolling-commit).                                  *)
NoObservableRollback ==
    \A observation \in readerObservations :
        \A n \in shardConfiguration.members :
            \/ memberVisibleVersions[n][observation.version]
                   = observation.attempt
            \/ /\ memberVisibleVersions[n][observation.version] = NoAttempt
               /\ memberPendingVersions[n][observation.version]
                      = observation.attempt

NoFalseAbsenceAdjudication ==
    \A t \in PublishAttempts :
        publishStatus[t] = "absent" =>
            \A n \in shardConfiguration.members, v \in VersionNumbers :
                /\ memberVisibleVersions[n][v] /= t
                /\ memberPendingVersions[n][v] /= t

--------------------------------------------------------------------------
(* Anti-vacuity probes (expected RED).                                     *)

(* The rolling-commit intermediate state is real: a follower already       *)
(* exposes what the primary still holds pending.                           *)
SanityProbeRollingCommitUnreached ==
    ~( \E t \in PublishAttempts, n \in StorageNodes :
           /\ publishTargetVersion[t] \in VersionNumbers
           /\ n \in shardConfiguration.members
           /\ n /= shardConfiguration.primary
           /\ memberVisibleVersions[n][publishTargetVersion[t]] = t
           /\ memberPendingVersions[shardConfiguration.primary]
                  [publishTargetVersion[t]] = t )

(* A reader observes a version BEFORE its publish is acked (legal under    *)
(* two-phase visibility -- and the reason promotion must exist).           *)
SanityProbeObservationBeforeAckUnreached ==
    ~( \E t \in PublishAttempts :
           /\ publishStatus[t] = "inflight"
           /\ \E o \in readerObservations : o.attempt = t )

(* The promotion path runs: an attempt that was never acked in its own     *)
(* epoch survives a reconfiguration and is adjudicated as standing.        *)
SanityProbePromotionSurvivalUnreached ==
    ~( \E t \in PublishAttempts :
           /\ publishStatus[t] = "stands"
           /\ publishEpoch[t] < shardConfiguration.epoch )

(* The absent path still exists and the world moves on.                    *)
SanityProbeAbsentThenProgressUnreached ==
    ~( \E lost, later \in PublishAttempts :
           /\ publishStatus[lost] = "absent"
           /\ publishStatus[later] = "acked"
           /\ publishEpoch[later] > publishEpoch[lost] )

SymmetrySets ==
    Permutations(StorageNodes) \union Permutations(PublishAttempts)

============================================================================
