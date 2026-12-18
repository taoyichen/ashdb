------------------------- MODULE EpochFencedOwnership -------------------------
(***************************************************************************)
(* Model M2 of distributed/ARCHITECTURE.md (section 17).                   *)
(* v3 (spec v1.3): install-instance-token loop closing the wiped-member    *)
(* resurrection hole; enable-after-Active; zombie-controller deliveries.   *)
(*                                                                         *)
(* Subject: shard ownership transfer via durable epoch fencing -- the      *)
(* unified reconfiguration protocol of ARCHITECTURE.md section 7.          *)
(*                                                                         *)
(* Verified invariants (ARCHITECTURE.md section 16):                       *)
(*   I3  AckedWritesFullyPresentInServingConfiguration (v1.3: quantified   *)
(*       over SERVING members -- a not-yet-enabled member serves nothing   *)
(*       and is no observation surface) and AckedWritesRecoverable.        *)
(*   I4' UniformityAtEveryFinalize (section 6.3 no-union rule).            *)
(*   I1/I2 as node-local guards; mutations prove them load-bearing.        *)
(*   I9  Staleness harmlessness, now including ZOMBIE CONTROLLER SIDE      *)
(*       EFFECTS: install RPCs from any superseded plan can land           *)
(*       arbitrarily late, and a wiped (memoryless) node cannot refuse     *)
(*       them.  The token loop (7.3) is what keeps late enables from       *)
(*       putting such a node into service: every effective enable must     *)
(*       carry a token witnessed by a successful CAS on the current map    *)
(*       record.  Mutations M2-G (node guard off) and M2-H (enable         *)
(*       ignores token) each must turn I3 red.                             *)
(*                                                                         *)
(* Discovery note (recorded in the review log): the token        *)
(* mechanism exists BECAUSE this model's v2 draft had no green -- the      *)
(* wiped+zombie-install+late-enable path broke I3 under the v1.2 rules;    *)
(* the spec was fixed, not the invariant weakened away.                    *)
(*                                                                         *)
(* Adversary model unchanged: no fairness; stateless controllers;          *)
(* durable-only node state; DiskWipeFailure under the f < K contract.      *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    StorageNodes,        \* e.g. {s1, s2, s3}
    WriteAttempts,       \* opaque write-attempt identifiers, e.g. {w1, w2}
    MaxEpochNumber,      \* state-space bound on epoch numbers
    MaxInstallTokens     \* state-space bound on minted install tokens

ASSUME MaxEpochNumber \in Nat /\ MaxEpochNumber >= 1
ASSUME MaxInstallTokens \in Nat /\ MaxInstallTokens >= 2

NoEpoch == 0
NoToken == 0

ValidMemberSets ==
    { M \in SUBSET StorageNodes : Cardinality(M) \in {1, 2} }

MaxOf(a, b) == IF a > b THEN a ELSE b

VARIABLES
    (* ---- per-node durable state ---- *)
    nodeFenceWatermark,   \* node -> fence high-watermark (only grows)
    nodeServingEpoch,     \* node -> serving marker (set only by enable)
    nodeInstallToken,     \* node -> freshest install-instance token
    nodeAppliedWrites,    \* node -> set of writes durably applied
    nodeDiskWiped,        \* node -> whether the disk has been destroyed

    (* ---- the map entry: a linearizable CAS register ---- *)
    shardMapEntry,        \* [phase, epoch, members, nextEpoch, nextMembers,
                          \*  authority, memberTokens, retiredTokens,
                          \*  installedTokens, enableIntents]: two token
                          \*  ledgers (7.1) -- memberTokens = the current
                          \*  Active members' witnessed pairs (enable's
                          \*  justification), installedTokens = the plan
                          \*  under construction; retiredTokens feeds
                          \*  recovery and the collection gate

    (* ---- client-visible history ---- *)
    ackedWrites,
    writeAttemptEpoch,
    writeAttemptAcceptedBy,

    (* ---- history bookkeeping ---- *)
    everActiveEpochs,
    epochMemberSets,
    planHistoryRecords,   \* every authority-fixed plan: [nextEpoch,
                          \* nextMembers, authority, manifest] -- the pool
                          \* zombie install deliveries draw from (I9)
    enableAttemptHistory, \* every enable RPC ever issued: [epoch, node,
                          \* token] -- the pool zombie enable deliveries
                          \* draw from (review r2[25])
    servedPairs,          \* history: [node, epoch] pairs that genuinely
                          \* served -- what a CONFIRMATION attests to
    nextInstallToken,     \* fresh-token source (bounded for TLC)
    finalizedWithUnreadyMember, \* history: some finalize committed while a
                          \* next-member was wiped or lacked the watermark
                          \* (the family the omniscient guard used to hide)
    uniformAtEveryFinalize

allVariables == << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                   nodeAppliedWrites, nodeDiskWiped, shardMapEntry,
                   ackedWrites, writeAttemptEpoch, writeAttemptAcceptedBy,
                   everActiveEpochs, epochMemberSets, planHistoryRecords,
                   enableAttemptHistory, servedPairs, nextInstallToken,
                   finalizedWithUnreadyMember, uniformAtEveryFinalize >>

--------------------------------------------------------------------------

Init ==
    /\ shardMapEntry \in { [ phase           |-> "Active",
                             epoch           |-> 1,
                             members         |-> M,
                             nextEpoch       |-> NoEpoch,
                             nextMembers     |-> {},
                             authority       |-> {},
                             memberTokens    |-> { [ node |-> n, token |-> 1 ]
                                                     : n \in M },
                             retiredTokens   |-> {},
                             installedTokens |-> {},
                             enableIntents  |-> M,
                             enableConfirmations |-> M,
                             lastEnabledEpoch |-> 1,
                             lastConfirmedEpoch |-> 1 ]
                           : M \in ValidMemberSets }
    /\ nodeFenceWatermark =
           [ n \in StorageNodes |->
               IF n \in shardMapEntry.members THEN 1 ELSE NoEpoch ]
    /\ nodeServingEpoch = nodeFenceWatermark
    /\ nodeInstallToken =
           [ n \in StorageNodes |->
               IF n \in shardMapEntry.members THEN 1 ELSE NoToken ]
    /\ nodeAppliedWrites = [ n \in StorageNodes |-> {} ]
    /\ nodeDiskWiped = [ n \in StorageNodes |-> FALSE ]
    /\ ackedWrites = {}
    /\ writeAttemptEpoch = [ w \in WriteAttempts |-> NoEpoch ]
    /\ writeAttemptAcceptedBy = [ w \in WriteAttempts |-> {} ]
    /\ everActiveEpochs = {1}
    /\ epochMemberSets =
           [ e \in 0..MaxEpochNumber |->
               IF e = 1 THEN shardMapEntry.members ELSE {} ]
    /\ planHistoryRecords = {}
    /\ enableAttemptHistory =
           { [ epoch |-> 1, node |-> n, token |-> 1 ]
               : n \in shardMapEntry.members }
    /\ servedPairs = { [ node |-> n, epoch |-> 1 ]
                          : n \in shardMapEntry.members }
    /\ finalizedWithUnreadyMember = FALSE
    /\ nextInstallToken = 2   \* bootstrap = plan 0: initial members hold
                              \* witnessed token 1 (7.1 bootstrap rule)
    /\ uniformAtEveryFinalize = TRUE

--------------------------------------------------------------------------
(* Controller actions (stateless).                                         *)

ControllerStartsReconfiguration(newMembers) ==
    /\ shardMapEntry.phase = "Active"
    /\ shardMapEntry.epoch + 1 <= MaxEpochNumber
    /\ shardMapEntry' = [ shardMapEntry EXCEPT
                            !.phase = "Reconfiguring",
                            !.nextEpoch = shardMapEntry.epoch + 1,
                            !.nextMembers = newMembers,
                            !.authority = {},
                            !.installedTokens = {} ]
    /\ epochMemberSets' = [ epochMemberSets EXCEPT
                              ![shardMapEntry.epoch + 1] = newMembers ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

(* Replan folds the abandoned plan's installed pairs into retiredTokens   *)
(* IN THE SAME CAS (7.2 step R, v1.3): an abandoned installee may hold     *)
(* the only copy (base-model counterexample #4), and must stay findable    *)
(* and protected by the collection gate.                                   *)
ControllerReplansReconfiguration(newMembers) ==
    /\ shardMapEntry.phase = "Reconfiguring"
    /\ shardMapEntry.nextEpoch + 1 <= MaxEpochNumber
    /\ shardMapEntry' = [ shardMapEntry EXCEPT
                            !.nextEpoch = shardMapEntry.nextEpoch + 1,
                            !.nextMembers = newMembers,
                            !.authority = {},
                            (* v1.6b: fold every abandoned installee that  *)
                            (* is not a CURRENT Active member.  Excluding   *)
                            (* the NEW plan's members too (v1.5) lost data: *)
                            (* a later replan can drop such a member that   *)
                            (* was never folded, so the sole copy holder     *)
                            (* falls out of members ∪ retired ∪ plan --      *)
                            (* found by the LARGE configuration (4 nodes /   *)
                            (* 4 epochs), unreachable in the base one.       *)
                            (* Over-folding is harmless (finalize deletes    *)
                            (* rows for nodes in the new configuration);     *)
                            (* under-folding loses bytes.                    *)
                            !.retiredTokens = @ \union
                                { pair \in shardMapEntry.installedTokens :
                                    pair.node \notin shardMapEntry.members },   \* MUTATION:M2-M fold-excludes-plan-members
                            !.installedTokens = {} ]
    /\ epochMemberSets' = [ epochMemberSets EXCEPT
                              ![shardMapEntry.nextEpoch + 1] = newMembers ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

ControllerFencesOldMember(node) ==
    /\ shardMapEntry.phase = "Reconfiguring"
    /\ node \in shardMapEntry.members
    /\ ~nodeDiskWiped[node]
    /\ nodeFenceWatermark' = [ nodeFenceWatermark EXCEPT
           ![node] = MaxOf(@, shardMapEntry.nextEpoch) ]
    /\ UNCHANGED << nodeServingEpoch, nodeInstallToken, nodeAppliedWrites,
                    nodeDiskWiped, shardMapEntry, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    enableAttemptHistory, servedPairs, nextInstallToken, finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

ControllerChoosesAuthority(node) ==
    /\ shardMapEntry.phase = "Reconfiguring"
    /\ shardMapEntry.authority = {}
    /\ node \in shardMapEntry.members
    /\ nodeFenceWatermark[node] >= shardMapEntry.nextEpoch   \* MUTATION:M2-A drop-fence-gate
    /\ ~nodeDiskWiped[node]
    /\ [ node |-> node, token |-> nodeInstallToken[node] ]
           \in shardMapEntry.memberTokens                 \* MUTATION:M2-I husk-authority
    /\ shardMapEntry' = [ shardMapEntry EXCEPT !.authority = {node} ]
    /\ planHistoryRecords' = planHistoryRecords \union
           { [ nextEpoch   |-> shardMapEntry.nextEpoch,
               nextMembers |-> shardMapEntry.nextMembers,
               authority   |-> node,
               manifest    |-> nodeAppliedWrites[node] ] }
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

(* Install: watermark bump (self-fencing), authoritative replacement per   *)
(* the PLAN-FROZEN manifest (ARCHITECTURE.md 7.3: reading the authority    *)
(* live instead would let a wiped-then-zombie-restored authority feed      *)
(* different bytes to different members -- the base-model counterexample   *)
(* that forced this rule), fresh token minted on the node, and the         *)
(* (node, token) pair witnessed into the CURRENT map record.  One atomic   *)
(* action, modeling "install RPC, ack with token, then map CAS that only   *)
(* succeeds while the plan is still current".  Serving is NOT set          *)
(* (enable-after-Active).                                                  *)
ControllerInstallsNewMember(node) ==
    /\ shardMapEntry.phase = "Reconfiguring"
    /\ nextInstallToken <= MaxInstallTokens
    /\ \E planRecord \in planHistoryRecords :
         /\ planRecord.nextEpoch = shardMapEntry.nextEpoch
         /\ {planRecord.authority} = shardMapEntry.authority
         /\ node \in shardMapEntry.nextMembers
         /\ nodeAppliedWrites' = [ nodeAppliedWrites EXCEPT
                ![node] = planRecord.manifest ]   \* MUTATION:M2-C union-merge
         /\ nodeFenceWatermark' = [ nodeFenceWatermark EXCEPT
                ![node] = MaxOf(@, shardMapEntry.nextEpoch) ]
         /\ nodeInstallToken' = [ nodeInstallToken EXCEPT
                ![node] = nextInstallToken ]
         /\ nodeDiskWiped' = [ nodeDiskWiped EXCEPT ![node] = FALSE ]
    /\ shardMapEntry' = [ shardMapEntry EXCEPT
           !.installedTokens =
               { pair \in @ : pair.node /= node } \union
               { [ node |-> node, token |-> nextInstallToken ] } ]
    /\ nextInstallToken' = nextInstallToken + 1
    /\ UNCHANGED << nodeServingEpoch, ackedWrites, writeAttemptEpoch,
                    writeAttemptAcceptedBy, everActiveEpochs, epochMemberSets,
                    planHistoryRecords, finalizedWithUnreadyMember,
                    uniformAtEveryFinalize,
                    enableAttemptHistory,
                    servedPairs >>

(* A superseded plan's install RPC lands arbitrarily late, carrying its    *)
(* plan's epoch and manifest.  It re-mints the node's token but can never  *)
(* witness it into the map (its CAS would fail) -- so any enable still in  *)
(* flight carries a token this delivery just invalidated.                  *)
ZombieInstallDelivery(record, node) ==
    /\ record \in planHistoryRecords
    /\ node \in record.nextMembers
    /\ nextInstallToken <= MaxInstallTokens
    /\ nodeServingEpoch[node] < record.nextEpoch          \* MUTATION:M2-G zombie-guard-off
    /\ nodeFenceWatermark[node] <= record.nextEpoch
    /\ nodeAppliedWrites' = [ nodeAppliedWrites EXCEPT
           ![node] = record.manifest ]
    /\ nodeFenceWatermark' = [ nodeFenceWatermark EXCEPT
           ![node] = MaxOf(@, record.nextEpoch) ]
    /\ nodeInstallToken' = [ nodeInstallToken EXCEPT
           ![node] = nextInstallToken ]
    /\ nodeDiskWiped' = [ nodeDiskWiped EXCEPT ![node] = FALSE ]
    /\ nextInstallToken' = nextInstallToken + 1
    /\ UNCHANGED << nodeServingEpoch, shardMapEntry, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize,
                    enableAttemptHistory,
                    servedPairs >>

ControllerFinalizesReconfiguration ==
    /\ shardMapEntry.phase = "Reconfiguring"
    /\ shardMapEntry.authority /= {}
    (* The controller may only consult MAP state at its CAS: the plan's    *)
    (* installed_tokens.  The per-node disk/watermark conjuncts that used   *)
    (* to sit here were omniscience no real controller has (review r3[2]:   *)
    (* the round-2 attempt to remove them silently missed its target and    *)
    (* the ledger certified a fix that never landed).  Their removal is     *)
    (* safe because the token loop gates SERVING, not finalizing -- and     *)
    (* the family it opens is now witnessed by a history variable below.    *)
    (* The former mutation M2-D (dropping the installed_tokens check) was   *)
    (* retired as inert by design (ledger, R3 discipline).                  *)
    /\ shardMapEntry.nextMembers \subseteq
           { pair.node : pair \in shardMapEntry.installedTokens }
    (* Uniformity is claimed for the members that can ever ENABLE at this  *)
    (* epoch: those whose freshest node token is the map-witnessed one.    *)
    (* A member wiped after its install has a stale map pair; the token    *)
    (* loop makes it permanently un-enableable at this epoch (no           *)
    (* observation surface), and recovery is the next reconfiguration --   *)
    (* found via a base-model counterexample, recorded in the ledger.      *)
    /\ finalizedWithUnreadyMember' =
           \/ finalizedWithUnreadyMember
           \/ \E n \in shardMapEntry.nextMembers :
                  \/ nodeDiskWiped[n]
                  \/ nodeFenceWatermark[n] /= shardMapEntry.nextEpoch
    /\ uniformAtEveryFinalize' =
           /\ uniformAtEveryFinalize
           /\ LET freshlyInstalled ==
                    { n \in shardMapEntry.nextMembers :
                        [ node |-> n, token |-> nodeInstallToken[n] ]
                            \in shardMapEntry.installedTokens }
              IN \A n, m \in freshlyInstalled :
                     nodeAppliedWrites[n] = nodeAppliedWrites[m]
    /\ shardMapEntry' = [ phase           |-> "Active",
                          epoch           |-> shardMapEntry.nextEpoch,
                          members         |-> shardMapEntry.nextMembers,
                          nextEpoch       |-> NoEpoch,
                          nextMembers     |-> {},
                          authority       |-> {},
                          memberTokens    |->
                              { pair \in shardMapEntry.installedTokens :
                                    pair.node \in shardMapEntry.nextMembers },
                          retiredTokens   |->
                              shardMapEntry.retiredTokens \union
                              { pair \in shardMapEntry.memberTokens :
                                    pair.node \notin shardMapEntry.nextMembers },
                          installedTokens |-> {},
                          enableIntents  |-> {},
                          enableConfirmations |-> {},
                          lastEnabledEpoch |-> shardMapEntry.lastEnabledEpoch,
                          lastConfirmedEpoch |-> shardMapEntry.lastConfirmedEpoch ]
    /\ everActiveEpochs' = everActiveEpochs \union {shardMapEntry.nextEpoch}
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    epochMemberSets, planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken >>

(* enable-after-Active with the token match (7.3): the carried token must  *)
(* be the pair the CURRENT record witnessed AND still be the node's        *)
(* freshest -- a zombie install in between invalidates it.                 *)
(* Step 6b, first half (v1.4, review r3[6] critical): the controller       *)
(* records the enable WITNESS in the map BEFORE sending the RPC.  This      *)
(* buys witness COMPLETENESS (nothing can serve epoch e unless              *)
(* lastEnabledEpoch >= e was recorded first) at the cost of witness         *)
(* truthfulness (a recorded witness may never have enabled) -- the safe     *)
(* direction, since the generational gate only becomes more conservative.   *)
ControllerRecordsEnableWitness(node) ==
    /\ shardMapEntry.phase = "Active"
    /\ node \in shardMapEntry.members
    /\ node \notin shardMapEntry.enableIntents
    /\ shardMapEntry' = [ shardMapEntry EXCEPT
           !.enableIntents = @ \union {node},
           !.lastEnabledEpoch = MaxOf(@, shardMapEntry.epoch) ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    enableAttemptHistory, servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember, uniformAtEveryFinalize >>

(* Step 6b, second half: the RPC itself.                                    *)
ControllerEnablesMember(node) ==
    /\ shardMapEntry.phase = "Active"
    /\ node \in shardMapEntry.members
    /\ node \in shardMapEntry.enableIntents      \* MUTATION:M2-K witness-after-enable
    /\ ~nodeDiskWiped[node]
    /\ nodeFenceWatermark[node] = shardMapEntry.epoch
    /\ [ node |-> node, token |-> nodeInstallToken[node] ]
           \in shardMapEntry.memberTokens                  \* MUTATION:M2-H enable-ignores-token
    /\ nodeServingEpoch' = [ nodeServingEpoch EXCEPT
           ![node] = shardMapEntry.epoch ]
    /\ servedPairs' = servedPairs \union
           { [ node |-> node, epoch |-> shardMapEntry.epoch ] }
    /\ enableAttemptHistory' = enableAttemptHistory \union
           { [ epoch |-> shardMapEntry.epoch, node |-> node,
               token |-> nodeInstallToken[node] ] }
    /\ UNCHANGED << shardMapEntry, nodeFenceWatermark, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    nextInstallToken, finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

(* A superseded enable RPC lands arbitrarily late.  Node-side guard        *)
(* (7.3): watermark match AND the carried token must still be the node's   *)
(* freshest -- any install in between re-minted it (review r2[25]).        *)
ZombieEnableDelivery(record) ==
    /\ record \in enableAttemptHistory
    /\ nodeFenceWatermark[record.node] = record.epoch
    /\ nodeInstallToken[record.node] = record.token   \* MUTATION:M2-J zombie-enable-token-off
    /\ ~nodeDiskWiped[record.node]
    /\ nodeServingEpoch' = [ nodeServingEpoch EXCEPT
           ![record.node] = record.epoch ]
    /\ UNCHANGED << nodeFenceWatermark, nodeInstallToken, nodeAppliedWrites,
                    nodeDiskWiped, shardMapEntry, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    enableAttemptHistory, servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

(* Step 6c (v1.6, review r5[15]): the CONFIRMATION is its own CAS, taken   *)
(* only after the node genuinely serves.  Keeping it in the same atomic     *)
(* step as the service transition made WitnessTruthfulnessForConfirmations  *)
(* true by construction -- one writer, one step, nothing to interleave.     *)
(* As a separate action guarded by actual service, the invariant becomes    *)
(* falsifiable, and mutation M2-L (confirm on intent instead of service)    *)
(* reds it.                                                                 *)
ControllerRecordsEnableConfirmation(node) ==
    /\ shardMapEntry.phase = "Active"
    /\ node \in shardMapEntry.members
    /\ node \notin shardMapEntry.enableConfirmations
    /\ nodeServingEpoch[node] = shardMapEntry.epoch   \* MUTATION:M2-L confirm-without-service
    /\ shardMapEntry' = [ shardMapEntry EXCEPT
           !.enableConfirmations = @ \union {node},
           !.lastConfirmedEpoch = MaxOf(@, shardMapEntry.epoch) ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, ackedWrites,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    enableAttemptHistory, servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember, uniformAtEveryFinalize >>

--------------------------------------------------------------------------
(* Client actions (staleness adversary, I9).                               *)

ClientStartsWriteAttempt(attempt, epoch) ==
    /\ writeAttemptEpoch[attempt] = NoEpoch
    /\ epoch \in everActiveEpochs
    /\ writeAttemptEpoch' = [ writeAttemptEpoch EXCEPT ![attempt] = epoch ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, shardMapEntry,
                    ackedWrites, writeAttemptAcceptedBy, everActiveEpochs,
                    epochMemberSets, planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

MemberAcceptsWrite(attempt, node) ==
    LET epoch == writeAttemptEpoch[attempt] IN
    /\ epoch /= NoEpoch
    /\ node \in epochMemberSets[epoch]
    /\ nodeFenceWatermark[node] = epoch     \* MUTATION:M2-B accept-past-fence
    /\ nodeServingEpoch[node] = epoch
    /\ ~nodeDiskWiped[node]
    /\ node \notin writeAttemptAcceptedBy[attempt]
    /\ writeAttemptAcceptedBy' = [ writeAttemptAcceptedBy EXCEPT
           ![attempt] = @ \union {node} ]
    /\ nodeAppliedWrites' = [ nodeAppliedWrites EXCEPT
           ![node] = @ \union {attempt} ]
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeDiskWiped, shardMapEntry, ackedWrites,
                    writeAttemptEpoch, everActiveEpochs, epochMemberSets,
                    planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

(* The all-ack rule.  Mutation M2-F weakens it to partial acceptance --    *)
(* the fence-any-one theorem's load-bearing premise (finding [32]).        *)
ClientReceivesAck(attempt) ==
    /\ writeAttemptEpoch[attempt] /= NoEpoch
    /\ writeAttemptAcceptedBy[attempt] = epochMemberSets[writeAttemptEpoch[attempt]]   \* MUTATION:M2-F ack-below-all
    /\ attempt \notin ackedWrites
    /\ ackedWrites' = ackedWrites \union {attempt}
    /\ UNCHANGED << nodeFenceWatermark, nodeServingEpoch, nodeInstallToken,
                    nodeAppliedWrites, nodeDiskWiped, shardMapEntry,
                    writeAttemptEpoch, writeAttemptAcceptedBy,
                    everActiveEpochs, epochMemberSets, planHistoryRecords,
                    enableAttemptHistory, servedPairs, nextInstallToken, finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

--------------------------------------------------------------------------

(* The f < K durability contract, as one named guard so the mutation can   *)
(* remove it wholesale (the M2-E fixture below).                          *)
WipeGuardHolds(node) ==                                 \* MUTATION:M2-E wipe-guard-off
    \E survivor \in StorageNodes \ {node} :
        /\ ~nodeDiskWiped[survivor]
        /\ \/ [ node |-> survivor, token |-> nodeInstallToken[survivor] ]
                  \in shardMapEntry.memberTokens
           \/ [ node |-> survivor, token |-> nodeInstallToken[survivor] ]
                  \in shardMapEntry.installedTokens

(* The f < K durability contract counts FRESH-TOKEN members (7.3 counting *)
(* rule): a zombie-revived husk is a process, not a replica -- treating it *)
(* as a survivor let the last real copy be wiped (the base-model           *)
(* counterexample that forced the counting rule into the spec).            *)
DiskWipeFailure(node) ==
    /\ ~nodeDiskWiped[node]
    (* Retired copies NEVER count here: they cover only acks up to their   *)
    (* own retirement generation, and a fully-accepted write of a later    *)
    (* generation may still ack afterwards (in-flight acks are invisible   *)
    (* to operations) -- the base-model counterexample that reverted an    *)
    (* attempted retired-tier disjunct.  The retired ledger serves         *)
    (* recovery (authority for stuck husks) and the collection gate only.  *)
    (* NOTE: the fresh-token requirement subsumes the ~wiped check (a      *)
    (* wiped node's token resets to NoToken, which no ledger pair carries  *)
    (* under plan-0 bootstrap) -- so the mutation target is the WHOLE      *)
    (* named guard WipeGuardHolds, not a single conjunct: a conjunct-level *)
    (* mutation was observed inert on 2026-08-17 (ledger, "defanged        *)
    (* mutations" lesson).                                                 *)
    /\ WipeGuardHolds(node)
    /\ nodeDiskWiped' = [ nodeDiskWiped EXCEPT ![node] = TRUE ]
    /\ nodeFenceWatermark' = [ nodeFenceWatermark EXCEPT ![node] = NoEpoch ]
    /\ nodeServingEpoch' = [ nodeServingEpoch EXCEPT ![node] = NoEpoch ]
    /\ nodeInstallToken' = [ nodeInstallToken EXCEPT ![node] = NoToken ]
    /\ nodeAppliedWrites' = [ nodeAppliedWrites EXCEPT ![node] = {} ]
    /\ UNCHANGED << shardMapEntry, ackedWrites, writeAttemptEpoch,
                    writeAttemptAcceptedBy, everActiveEpochs, epochMemberSets,
                    planHistoryRecords, enableAttemptHistory,
                    servedPairs, nextInstallToken,
                    finalizedWithUnreadyMember,
                    uniformAtEveryFinalize >>

--------------------------------------------------------------------------

Next ==
    \/ \E M \in ValidMemberSets : ControllerStartsReconfiguration(M)
    \/ \E M \in ValidMemberSets : ControllerReplansReconfiguration(M)
    \/ \E n \in StorageNodes : ControllerFencesOldMember(n)
    \/ \E n \in StorageNodes : ControllerChoosesAuthority(n)
    \/ \E n \in StorageNodes : ControllerInstallsNewMember(n)
    \/ \E r \in planHistoryRecords, n \in StorageNodes :
           ZombieInstallDelivery(r, n)
    \/ \E r \in enableAttemptHistory : ZombieEnableDelivery(r)
    \/ ControllerFinalizesReconfiguration
    \/ \E n \in StorageNodes : ControllerRecordsEnableWitness(n)
    \/ \E n \in StorageNodes : ControllerEnablesMember(n)
    \/ \E n \in StorageNodes : ControllerRecordsEnableConfirmation(n)
    \/ \E w \in WriteAttempts, e \in 1..MaxEpochNumber :
           ClientStartsWriteAttempt(w, e)
    \/ \E w \in WriteAttempts, n \in StorageNodes : MemberAcceptsWrite(w, n)
    \/ \E w \in WriteAttempts : ClientReceivesAck(w)
    \/ \E n \in StorageNodes : DiskWipeFailure(n)

Spec == Init /\ [][Next]_allVariables

--------------------------------------------------------------------------

TypeInvariant ==
    /\ nodeFenceWatermark \in [ StorageNodes -> 0..MaxEpochNumber ]
    /\ nodeServingEpoch \in [ StorageNodes -> 0..MaxEpochNumber ]
    /\ nodeInstallToken \in [ StorageNodes -> 0..MaxInstallTokens ]
    /\ nodeAppliedWrites \in [ StorageNodes -> SUBSET WriteAttempts ]
    /\ nodeDiskWiped \in [ StorageNodes -> BOOLEAN ]
    /\ shardMapEntry.phase \in { "Active", "Reconfiguring" }
    /\ shardMapEntry.epoch \in 0..MaxEpochNumber
    /\ shardMapEntry.members \in SUBSET StorageNodes
    /\ shardMapEntry.nextEpoch \in 0..MaxEpochNumber
    /\ shardMapEntry.nextMembers \in SUBSET StorageNodes
    /\ \/ shardMapEntry.authority = {}
       \/ \E n \in StorageNodes : shardMapEntry.authority = {n}
    /\ ackedWrites \in SUBSET WriteAttempts
    /\ writeAttemptEpoch \in [ WriteAttempts -> 0..MaxEpochNumber ]
    /\ writeAttemptAcceptedBy \in [ WriteAttempts -> SUBSET StorageNodes ]
    /\ everActiveEpochs \in SUBSET (1..MaxEpochNumber)
    /\ nextInstallToken \in 1..(MaxInstallTokens + 1)
    /\ uniformAtEveryFinalize \in BOOLEAN

ServingNeverExceedsWatermark ==
    \A n \in StorageNodes : nodeServingEpoch[n] <= nodeFenceWatermark[n]

(* I3, serving form (v1.3): every acked write is present on every SERVING  *)
(* member of the active configuration.                                     *)
AckedWritesFullyPresentInServingConfiguration ==
    shardMapEntry.phase = "Active" =>
        \A w \in ackedWrites :
            \A n \in shardMapEntry.members :
                ( /\ ~nodeDiskWiped[n]
                  /\ nodeServingEpoch[n] = shardMapEntry.epoch )
                    => w \in nodeAppliedWrites[n]

(* v1.3 quantification domain (7.1 rules): the map still POINTS at the    *)
(* holder -- current members, not-yet-collected retired members (the       *)
(* collection gate keeps their directories alive while the configuration   *)
(* is a stuck husk), or the members of the plan under construction.        *)
(* Node identity, not token freshness: a stale token merely means the      *)
(* holder needs a re-install before serving or being auto-chosen as        *)
(* authority (liveness), never that the bytes are gone.  Token freshness   *)
(* remains the criterion in the WIPE guard (conservative direction) and    *)
(* in the authority gate (mutation M2-I).                                  *)
(* Witness completeness (v1.4, review r3[6]): nothing serves an epoch the  *)
(* map has not already recorded as enabled.  This is the premise the        *)
(* generational gate of section 7.1 rule 2 rests on; mutation M2-K reverts  *)
(* the ordering and must turn it red.                                       *)
WitnessCompletenessForServingMembers ==
    \A n \in StorageNodes :
        nodeServingEpoch[n] <= shardMapEntry.lastEnabledEpoch

(* Witness truthfulness (v1.5, review r4[0]): a recorded CONFIRMATION      *)
(* implies the node genuinely serves this epoch.  This is the premise the  *)
(* retirement cleanup gate rests on -- the opposite polarity from I11's    *)
(* completeness, which is why v1.4's single field could not serve both.    *)
WitnessTruthfulnessForConfirmations ==
    shardMapEntry.phase = "Active" =>
        \A n \in shardMapEntry.enableConfirmations :
            [ node |-> n, epoch |-> shardMapEntry.epoch ] \in servedPairs

AckedWritesRecoverable ==
    \A w \in ackedWrites :
        \E n \in StorageNodes :
            /\ ~nodeDiskWiped[n]
            /\ w \in nodeAppliedWrites[n]
            /\ \/ n \in shardMapEntry.members
               \/ n \in { pair.node : pair \in shardMapEntry.retiredTokens }
               \/ /\ shardMapEntry.phase = "Reconfiguring"
                  /\ n \in shardMapEntry.nextMembers

UniformityAtEveryFinalize == uniformAtEveryFinalize = TRUE

(* NOTE (v1.6, review r5[29]): the former AllInvariants conjunction was    *)
(* deleted -- it was a third, unhooked copy of the invariant inventory      *)
(* (the .cfg lists invariants individually so a violation names one, and    *)
(* the harness pins the .cfg's list).  A copy nothing checks is drift       *)
(* waiting to happen.                                                       *)

SymmetrySets == Permutations(StorageNodes) \union Permutations(WriteAttempts)

--------------------------------------------------------------------------
(* Anti-vacuity probes (expected RED; see run-all-formal-models.sh).       *)

SanityProbeFullLifecycleUnreached ==
    ~( /\ ackedWrites /= {}
       /\ shardMapEntry.phase = "Active"
       /\ shardMapEntry.epoch = MaxEpochNumber
       /\ \E n \in shardMapEntry.members :
              nodeServingEpoch[n] = shardMapEntry.epoch )

SanityProbeCrossEpochSurvivalUnreached ==
    ~( /\ shardMapEntry.phase = "Active"
       /\ \E w \in ackedWrites : writeAttemptEpoch[w] < shardMapEntry.epoch )

SanityProbeReplanUnreached ==
    ~( /\ shardMapEntry.phase = "Reconfiguring"
       /\ shardMapEntry.nextEpoch >= shardMapEntry.epoch + 2
       /\ ackedWrites /= {} )

(* Renamed and sharpened (v1.5, review r4[24]): the old name promised     *)
(* "wipe revival" but the body was satisfied by wiping a bystander that    *)
(* had never been a member -- witnessing nothing about recovery.  The      *)
(* real content is: the group is healthy and serving at a later epoch      *)
(* WHILE a FORMER member (a node the map still tracks as retired) has      *)
(* lost its disk.  A genuine per-node wipe history would need another      *)
(* state variable; this formulation gets the same witness out of state     *)
(* the model already carries.                                              *)
SanityProbeHealthyConfigurationAfterFormerMemberLostDiskUnreached ==
    ~( /\ ackedWrites /= {}
       /\ shardMapEntry.phase = "Active"
       /\ \A m \in shardMapEntry.members : ~nodeDiskWiped[m]
       /\ \E n \in StorageNodes :
              /\ nodeDiskWiped[n]
              /\ n \in { pair.node : pair \in shardMapEntry.retiredTokens } )

(* A zombie delivery has actually struck a CURRENT member (its freshest    *)
(* token is unwitnessed) while data is at stake -- the state the token     *)
(* loop must keep out of service.                                          *)
SanityProbeZombieStruckMemberUnreached ==
    ~( /\ ackedWrites /= {}
       /\ shardMapEntry.phase = "Active"
       /\ \E n \in shardMapEntry.members :
              /\ ~nodeDiskWiped[n]
              /\ [ node |-> n, token |-> nodeInstallToken[n] ]
                     \notin shardMapEntry.memberTokens )

(* The family the omniscient finalize guard used to hide: a finalize that  *)
(* commits while some next-member is wiped or lacks the watermark.  The     *)
(* previous probe here was strictly weaker than                            *)
(* SanityProbeZombieStruckMemberUnreached and therefore witnessed nothing   *)
(* new (review r3[2]); this one is history-based and specific.             *)
SanityProbeFinalizeWithUnreadyMemberUnreached ==
    finalizedWithUnreadyMember = FALSE

============================================================================
