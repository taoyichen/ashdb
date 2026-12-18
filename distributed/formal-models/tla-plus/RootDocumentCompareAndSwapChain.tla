------------------- MODULE RootDocumentCompareAndSwapChain -------------------
(***************************************************************************)
(* Model M1b of distributed/ARCHITECTURE.md (sections 8.2, 17).            *)
(*                                                                         *)
(* The compare-and-swap discipline layered over synod-per-slot: a          *)
(* proposer must (a) learn the latest decided slot, (b) propose only at    *)
(* latestKnown + 1, with the new document based on the value it learned    *)
(* at latestKnown.  Each slot itself is abstracted as a first-wins         *)
(* consensus oracle -- the contract verified by model M1a                  *)
(* (RootDocumentConsensusSingleSlotSynod).                                 *)
(*                                                                         *)
(* Verified invariants (I8, chain form):                                   *)
(*   NoSlotHoles: decided slots form a contiguous prefix.                  *)
(*   ChainLinearity: every decided document is based on the decided        *)
(*     document of the previous slot -- the CAS semantics ("expected       *)
(*     version" honored) as a global property.                             *)
(*   DecisionPermanence: a decided slot never changes (structural: the     *)
(*     oracle only fills empty slots; checked via a history variable).     *)
(*                                                                         *)
(* Adversary: proposers with arbitrarily stale knowledge, competing        *)
(* proposals, proposer crash (stateless -- knowledge re-learned).          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
    Proposers,          \* e.g. {p1, p2}
    NoValue,            \* model value: slot not decided
    MaxSlotNumber       \* bound on the document-version chain length

SlotNumbers == 1..MaxSlotNumber

(* A decided document is modeled by its provenance: who wrote it and       *)
(* which slot's document it was based on (0 = the genesis document).       *)
DocumentValues ==
    [ author : Proposers, basisSlot : 0..(MaxSlotNumber - 1) ]

VARIABLES
    decidedDocuments,     \* slot -> DocumentValues or NoValue (the oracle)
    proposerKnownSlot,    \* proposer -> highest slot it has learned decided
    everRewrittenSlot     \* history flag for DecisionPermanence

allVariables == << decidedDocuments, proposerKnownSlot, everRewrittenSlot >>

--------------------------------------------------------------------------

Init ==
    /\ decidedDocuments = [ s \in SlotNumbers |-> NoValue ]
    /\ proposerKnownSlot = [ p \in Proposers |-> 0 ]
    /\ everRewrittenSlot = FALSE

(* Learning is monotone and can lag arbitrarily (stale routing caches).    *)
ProposerLearnsNextDecidedSlot(proposer) ==
    /\ proposerKnownSlot[proposer] < MaxSlotNumber
    /\ decidedDocuments[proposerKnownSlot[proposer] + 1] /= NoValue
    /\ proposerKnownSlot' =
           [ proposerKnownSlot EXCEPT ![proposer] = @ + 1 ]
    /\ UNCHANGED << decidedDocuments, everRewrittenSlot >>

(* The CAS attempt: propose at latestKnown + 1, based on latestKnown.      *)
(* First proposal wins the slot (M1a contract); a loser's only move is to  *)
(* learn and retry -- there is no path that overwrites a decided slot.     *)
(* The document records the basis the proposer ACTUALLY used (its own      *)
(* knowledge); ChainLinearity holds because of the target-slot guard, not  *)
(* by construction of the record.                                          *)
ProposerAttemptsCompareAndSwap(proposer, targetSlot) ==
    /\ targetSlot = proposerKnownSlot[proposer] + 1   \* MUTATION:M1b-A propose-anywhere
    /\ targetSlot <= MaxSlotNumber
    /\ decidedDocuments[targetSlot] = NoValue
    /\ decidedDocuments' = [ decidedDocuments EXCEPT
           ![targetSlot] = [ author    |-> proposer,
                             basisSlot |-> proposerKnownSlot[proposer] ] ]
    /\ everRewrittenSlot' = everRewrittenSlot
    /\ UNCHANGED proposerKnownSlot

(* Disabled in the base model.  Mutation M1b-B enables an oracle that      *)
(* rewrites a decided slot -- the behavior M1a exists to exclude; the      *)
(* DecisionPermanence invariant must then turn red.                        *)
OracleRewritesDecidedSlot(proposer, slot) ==
    /\ FALSE                                          \* MUTATION:M1b-B rewrite-decided
    /\ decidedDocuments[slot] /= NoValue
    /\ decidedDocuments' = [ decidedDocuments EXCEPT
           ![slot] = [ author |-> proposer, basisSlot |-> slot - 1 ] ]
    /\ everRewrittenSlot' = TRUE
    /\ UNCHANGED proposerKnownSlot

--------------------------------------------------------------------------

Next ==
    \/ \E p \in Proposers : ProposerLearnsNextDecidedSlot(p)
    \/ \E p \in Proposers, s \in SlotNumbers :
           ProposerAttemptsCompareAndSwap(p, s)
    \/ \E p \in Proposers, s \in SlotNumbers : OracleRewritesDecidedSlot(p, s)

Spec == Init /\ [][Next]_allVariables

--------------------------------------------------------------------------

TypeInvariant ==
    /\ \A s \in SlotNumbers :
           decidedDocuments[s] \in DocumentValues \union {NoValue}
    /\ proposerKnownSlot \in [ Proposers -> 0..MaxSlotNumber ]

(* Decided slots form a contiguous prefix: no holes.                       *)
NoSlotHoles ==
    \A s \in SlotNumbers :
        decidedDocuments[s] /= NoValue =>
            \A earlier \in 1..(s - 1) : decidedDocuments[earlier] /= NoValue

(* CAS semantics: every decided document is based on its predecessor.      *)
ChainLinearity ==
    \A s \in SlotNumbers :
        decidedDocuments[s] /= NoValue =>
            decidedDocuments[s].basisSlot = s - 1

DecisionPermanence == everRewrittenSlot = FALSE

--------------------------------------------------------------------------
(* Anti-vacuity probes (expected RED).                                     *)

(* The chain actually grows to full length with both proposers authoring.  *)
SanityProbeContendedChainUnreached ==
    ~( /\ decidedDocuments[MaxSlotNumber] /= NoValue
       /\ \E s1, s2 \in SlotNumbers :
              /\ decidedDocuments[s1] /= NoValue
              /\ decidedDocuments[s2] /= NoValue
              /\ decidedDocuments[s1].author /= decidedDocuments[s2].author )

(* A stale proposer exists while the chain is ahead of it (its next CAS    *)
(* will lose) -- the retry-after-losing path is real.                      *)
SanityProbeStaleProposerUnreached ==
    ~( \E p \in Proposers :
           /\ proposerKnownSlot[p] + 1 <= MaxSlotNumber
           /\ decidedDocuments[proposerKnownSlot[p] + 1] /= NoValue )

SymmetrySets == Permutations(Proposers)

============================================================================
