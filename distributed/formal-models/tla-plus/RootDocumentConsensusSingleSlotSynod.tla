------------------ MODULE RootDocumentConsensusSingleSlotSynod ------------------
(***************************************************************************)
(* Model M1a of distributed/ARCHITECTURE.md (sections 8.2, 17).            *)
(*                                                                         *)
(* One slot of the root-document consensus: a single-decree synod          *)
(* (Paxos) whose value is a full root document.  The multi-slot            *)
(* compare-and-swap discipline layered on top is model M1b                 *)
(* (RootDocumentCompareAndSwapChain), which abstracts each slot by the     *)
(* contract verified HERE.                                                 *)
(*                                                                         *)
(* Verified invariant (ARCHITECTURE.md section 16):                        *)
(*   I8 (slot form): at most one value is ever decided for the slot, and   *)
(*   a decision, once existing, never changes (decisions are predicates    *)
(*   over an append-only message history, so permanence is structural;     *)
(*   uniqueness is the checked part).                                      *)
(*                                                                         *)
(* Adversary model:                                                        *)
(*   F-net: messages live in an unordered soup -- arbitrary delay,         *)
(*     reordering, duplication (a message can be consumed repeatedly),     *)
(*     and loss (a message may simply never be consumed).                  *)
(*   F-crash of acceptors: acceptor state (promised ballot, accepted       *)
(*     ballot/value) is DURABLE -- the daemon fsyncs before replying       *)
(*     (ARCHITECTURE.md 8.2), so crash/restart is a stutter step.  The     *)
(*     mutation fixtures M1-A / M1-D make one half of that state volatile  *)
(*     and must turn the invariant red: they are the evidence that both    *)
(*     fsyncs are load-bearing.                                            *)
(*   F-crash of proposers: proposers keep NO durable state; any proposer   *)
(*     behavior is subsumed by the free interleaving of prepare/accept     *)
(*     actions (a "restarted proposer" is just another actor picking a     *)
(*     fresh ballot).                                                      *)
(*   F-pause: no fairness assumed.                                         *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    \* @type: Set(Str);
    Acceptors,          \* control-group members, e.g. {a1, a2, a3}
    \* @type: Set(Str);
    Documents,          \* candidate root-document values, e.g. {d1, d2}
    \* @type: Str;
    NoDocument,         \* model value: "no value accepted yet"
    \* @type: Int;
    MaxBallotNumber     \* state-space bound on ballot numbers

(* Constant instantiation for the Apalache symbolic double-run (the TLC
   run instantiates via the .cfg instead; see VERIFICATION-LEDGER.md).   *)
ConstInit ==
    /\ Acceptors = { "acceptor1", "acceptor2", "acceptor3" }
    /\ Documents = { "document1", "document2" }
    /\ NoDocument = "noDocument"
    /\ MaxBallotNumber = 3

ASSUME NoDocument \notin Documents

NoBallot == 0
BallotNumbers == 1..MaxBallotNumber

MajorityQuorums ==
    { Q \in SUBSET Acceptors : 2 * Cardinality(Q) > Cardinality(Acceptors) }

VARIABLES
    (* ---- per-acceptor durable state (fsynced before every reply) ---- *)
    \* @type: Str -> Int;
    acceptorPromisedBallot,   \* acceptor -> highest ballot promised
    \* @type: Str -> Int;
    acceptorAcceptedBallot,   \* acceptor -> ballot of highest accepted value
    \* @type: Str -> Str;
    acceptorAcceptedValue,    \* acceptor -> that value (or NoDocument)

    (* ---- the message soup (append-only history) ---- *)
    \* @type: Set(Int);
    prepareMessages,          \* set of ballots for which a prepare exists
    \* @type: Set({ acceptor: Str, ballot: Int, acceptedBallot: Int, acceptedValue: Str });
    promiseMessages,          \* set of [acceptor, ballot, acceptedBallot, acceptedValue]
    \* @type: Set({ ballot: Int, value: Str });
    acceptRequestMessages,    \* set of [ballot, value]
    \* @type: Set({ acceptor: Str, ballot: Int, value: Str });
    acceptedMessages          \* set of [acceptor, ballot, value]

allVariables == << acceptorPromisedBallot, acceptorAcceptedBallot,
                   acceptorAcceptedValue, prepareMessages, promiseMessages,
                   acceptRequestMessages, acceptedMessages >>

--------------------------------------------------------------------------

Init ==
    /\ acceptorPromisedBallot = [ a \in Acceptors |-> NoBallot ]
    /\ acceptorAcceptedBallot = [ a \in Acceptors |-> NoBallot ]
    /\ acceptorAcceptedValue = [ a \in Acceptors |-> NoDocument ]
    /\ prepareMessages = {}
    /\ promiseMessages = {}
    /\ acceptRequestMessages = {}
    /\ acceptedMessages = {}

(* Any proposer may open any ballot at any time (proposer crash/restart    *)
(* and competition are free interleavings of this).                        *)
ProposerSendsPrepare(ballot) ==
    /\ ballot \notin prepareMessages
    /\ prepareMessages' = prepareMessages \union {ballot}
    /\ UNCHANGED << acceptorPromisedBallot, acceptorAcceptedBallot,
                    acceptorAcceptedValue, promiseMessages,
                    acceptRequestMessages, acceptedMessages >>

(* Durable promise: the acceptor state update and the reply are one atomic *)
(* step -- modeling "fsync, then reply".                                   *)
AcceptorPromises(acceptor, ballot) ==
    /\ ballot \in prepareMessages
    /\ ballot > acceptorPromisedBallot[acceptor]
    /\ acceptorPromisedBallot' =
           [ acceptorPromisedBallot EXCEPT ![acceptor] = ballot ]
    /\ promiseMessages' = promiseMessages \union
           { [ acceptor      |-> acceptor,
               ballot        |-> ballot,
               acceptedBallot |-> acceptorAcceptedBallot[acceptor],
               acceptedValue |-> acceptorAcceptedValue[acceptor] ] }
    /\ UNCHANGED << acceptorAcceptedBallot, acceptorAcceptedValue,
                    prepareMessages, acceptRequestMessages, acceptedMessages >>

(* The critical value-choice rule: with a quorum of promises for its       *)
(* ballot, the proposer must adopt the value of the HIGHEST accepted       *)
(* ballot among them, and may choose freely only if the quorum reports no  *)
(* prior accept at all.  One accept-request per ballot (a ballot has one   *)
(* owner who chooses once).                                                *)
ProposerSendsAcceptRequest(ballot, value) ==
    /\ ~\E request \in acceptRequestMessages : request.ballot = ballot   \* MUTATION:M1-E duplicate-ballot-proposal
    /\ \E quorum \in MajorityQuorums :
         LET quorumPromises ==
                 { m \in promiseMessages :
                       m.ballot = ballot /\ m.acceptor \in quorum }
             promisedAcceptors == { m.acceptor : m \in quorumPromises }
             priorAccepts == { m \in quorumPromises : m.acceptedBallot /= NoBallot }
         IN
           /\ promisedAcceptors = quorum
           /\ IF priorAccepts = {}                       \* MUTATION:M1-B ignore-prior-accepts
                THEN value \in Documents
                ELSE \E m \in priorAccepts :
                       /\ value = m.acceptedValue
                       /\ \A other \in priorAccepts :
                             other.acceptedBallot <= m.acceptedBallot
    /\ acceptRequestMessages' = acceptRequestMessages \union
           { [ ballot |-> ballot, value |-> value ] }
    /\ UNCHANGED << acceptorPromisedBallot, acceptorAcceptedBallot,
                    acceptorAcceptedValue, prepareMessages, promiseMessages,
                    acceptedMessages >>

(* Durable accept: again state update and announcement are one atomic      *)
(* step ("fsync, then reply").                                             *)
AcceptorAccepts(acceptor, request) ==
    /\ request \in acceptRequestMessages
    /\ request.ballot >= acceptorPromisedBallot[acceptor]   \* MUTATION:M1-C skip-promise-check
    /\ acceptorPromisedBallot' =
           [ acceptorPromisedBallot EXCEPT ![acceptor] = request.ballot ]
    /\ acceptorAcceptedBallot' =
           [ acceptorAcceptedBallot EXCEPT ![acceptor] = request.ballot ]
    /\ acceptorAcceptedValue' =
           [ acceptorAcceptedValue EXCEPT ![acceptor] = request.value ]
    /\ acceptedMessages' = acceptedMessages \union
           { [ acceptor |-> acceptor,
               ballot   |-> request.ballot,
               value    |-> request.value ] }
    /\ UNCHANGED << prepareMessages, promiseMessages, acceptRequestMessages >>

(* Disabled in the base model.  Mutation M1-A enables it: an acceptor      *)
(* restart that loses the promised ballot (promise kept only in memory,    *)
(* i.e. the promise fsync removed).  Must turn the invariant red.          *)
AcceptorRestartsLosingPromise(acceptor) ==
    /\ FALSE                                            \* MUTATION:M1-A volatile-promise
    /\ acceptorPromisedBallot' =
           [ acceptorPromisedBallot EXCEPT ![acceptor] = NoBallot ]
    /\ UNCHANGED << acceptorAcceptedBallot, acceptorAcceptedValue,
                    prepareMessages, promiseMessages, acceptRequestMessages,
                    acceptedMessages >>

(* Disabled in the base model.  Mutation M1-D enables it: an acceptor      *)
(* restart that loses the accepted ballot/value (accept fsync removed).    *)
(* Must turn the invariant red.                                            *)
AcceptorRestartsLosingAcceptedValue(acceptor) ==
    /\ FALSE                                            \* MUTATION:M1-D volatile-accept
    /\ acceptorAcceptedBallot' =
           [ acceptorAcceptedBallot EXCEPT ![acceptor] = NoBallot ]
    /\ acceptorAcceptedValue' =
           [ acceptorAcceptedValue EXCEPT ![acceptor] = NoDocument ]
    /\ UNCHANGED << acceptorPromisedBallot, prepareMessages, promiseMessages,
                    acceptRequestMessages, acceptedMessages >>

--------------------------------------------------------------------------

Next ==
    \/ \E b \in BallotNumbers : ProposerSendsPrepare(b)
    \/ \E a \in Acceptors, b \in BallotNumbers : AcceptorPromises(a, b)
    \/ \E b \in BallotNumbers, v \in Documents :
           ProposerSendsAcceptRequest(b, v)
    \/ \E a \in Acceptors, r \in acceptRequestMessages : AcceptorAccepts(a, r)
    \/ \E a \in Acceptors : AcceptorRestartsLosingPromise(a)
    \/ \E a \in Acceptors : AcceptorRestartsLosingAcceptedValue(a)

Spec == Init /\ [][Next]_allVariables

--------------------------------------------------------------------------

IsDecided(value) ==
    \E ballot \in BallotNumbers :
        \E quorum \in MajorityQuorums :
            \A acceptor \in quorum :
                [ acceptor |-> acceptor, ballot |-> ballot, value |-> value ]
                    \in acceptedMessages

TypeInvariant ==
    /\ acceptorPromisedBallot \in [ Acceptors -> 0..MaxBallotNumber ]
    /\ acceptorAcceptedBallot \in [ Acceptors -> 0..MaxBallotNumber ]
    /\ \A a \in Acceptors :
           acceptorAcceptedValue[a] \in Documents \union {NoDocument}
    /\ prepareMessages \subseteq BallotNumbers

(* Invariant I8, slot form.                                                *)
AtMostOneDecidedValue ==
    \A v1, v2 \in Documents :
        IsDecided(v1) /\ IsDecided(v2) => v1 = v2

--------------------------------------------------------------------------
(* Anti-vacuity probes (expected RED; see run-all-formal-models.sh).       *)

(* Decisions actually happen.                                              *)
SanityProbeDecisionUnreached ==
    \A v \in Documents : ~IsDecided(v)

(* Real contention is explored: a decision exists while a COMPETING        *)
(* accept-request for a different value is also in flight.                 *)
SanityProbeContendedDecisionUnreached ==
    ~( \E v \in Documents :
           /\ IsDecided(v)
           /\ \E request \in acceptRequestMessages : request.value /= v )

(* The adoption rule fires: a decided value is re-proposed under a higher  *)
(* ballot (the classic "new leader completes the old round" path).         *)
SanityProbeValueAdoptionUnreached ==
    ~( \E r1, r2 \in acceptRequestMessages :
           /\ r1.ballot < r2.ballot
           /\ r1.value = r2.value
           /\ IsDecided(r1.value) )

SymmetrySets == Permutations(Acceptors) \union Permutations(Documents)

============================================================================
