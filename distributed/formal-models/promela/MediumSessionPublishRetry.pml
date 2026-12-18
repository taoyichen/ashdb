/*
 * Model M4 of distributed/ARCHITECTURE.md (sections 5, 17).
 *
 * Subject: the session/wire semantics of the publish verb -- the one verb
 * whose ack-loss handling is fatal if wrong (the v1-review critical: a
 * client that treats an unknown publish outcome as failure and deletes its
 * segments destroys a commit that actually landed).
 *
 * Protocol rules modeled (verb table, section 5):
 *   - publish is idempotent at the node: final absent -> apply + Published;
 *     final present with the same content -> Published (the retry answer);
 *     final present with different content -> ConflictDifferent.
 *   - the client must retry an unknown outcome until it gets a
 *     determination, across any number of session breaks; it may delete
 *     its referenced segment only after a determined CONFLICT (a
 *     determined conflict means the final slot went to someone else, so
 *     the client's segment is unreferenced garbage -- engine section 4
 *     step 5 semantics).
 *
 * Adversary: the session breaks at any moment (both channels drain --
 * requests and replies in flight are lost); a competing writer may take
 * the final slot with different content at any time; the node may "crash"
 * (equivalent to a session break here: durable state survives, in-flight
 * messages die).
 *
 * Checked properties (run entry: distributed/scripts/run-all-formal-models.sh):
 *   NoDanglingReference (LTL, the loss-tier property): if the final slot
 *     holds the client's manifest, the referenced segment exists.
 *   Conclusion soundness (inline asserts): SUCCESS is concluded only when
 *     the node durably holds the client's content; CONFLICT only when the
 *     slot went to the competitor.
 *
 * Mutations:
 *   M4-A timeout-as-failure: on a session break while awaiting the reply,
 *     conclude CONFLICT instead of retrying.  Must violate the properties.
 *   M4-B non-idempotent-node: the node answers ConflictDifferent for
 *     present-with-same-content.  Must violate the properties.
 */

mtype = { PublishRequest, PublishedReply, ConflictReply };

/* Durable node state: what the final slot holds. */
#define SLOT_EMPTY       0
#define SLOT_CLIENT      1
#define SLOT_COMPETITOR  2
byte finalSlot = SLOT_EMPTY;

/* The segment referenced by the client's manifest. */
bool segmentPresent = true;

/* Session plumbing: depth-1 channels + a break flag; on a break both
 * channels are drained by the breaker. */
chan requestChannel = [1] of { mtype };
chan replyChannel = [1] of { mtype };
bool sessionBroken = false;

/* Client conclusion bookkeeping (for asserts and probes). */
bool concludedSuccess = false;
bool concludedConflict = false;
byte retryCount = 0;

/* Anti-vacuity probe witnesses (see ltl probes at the bottom). */
bool sawReplyLostThenRetry = false;

active proctype StorageNode()
{
end_nodeLoop:
    do
    :: atomic {
           requestChannel ? PublishRequest ->
           if
           :: finalSlot == SLOT_EMPTY ->
                  finalSlot = SLOT_CLIENT;
                  if
                  :: !sessionBroken -> replyChannel ! PublishedReply
                  :: sessionBroken  -> skip   /* reply lost */
                  fi
           :: finalSlot == SLOT_CLIENT ->
                  /* the idempotent retry answer: present-with-same-content
                   * is Published, not a conflict */
                  if
                  :: !sessionBroken -> replyChannel ! PublishedReply   /* MUTATION:M4-B non-idempotent-node */
                  :: sessionBroken  -> skip
                  fi
           :: finalSlot == SLOT_COMPETITOR ->
                  if
                  :: !sessionBroken -> replyChannel ! ConflictReply
                  :: sessionBroken  -> skip
                  fi
           fi
       }
    od
}

/* A competing writer wins the CAS at most once, at any moment. */
active proctype CompetingWriter()
{
    atomic {
        finalSlot == SLOT_EMPTY -> finalSlot = SLOT_COMPETITOR
    }
}

/* The session can break at any moment; in-flight messages die.  The
 * client reconnects implicitly (sessionBroken reset) when it retries. */
active proctype SessionBreaker()
{
end_breakerLoop:
    do
    :: atomic {
           !sessionBroken ->
           sessionBroken = true;
           if :: requestChannel ? [PublishRequest] ->
                     requestChannel ? PublishRequest
              :: else -> skip
           fi;
           if :: replyChannel ? [PublishedReply] ->
                     replyChannel ? PublishedReply
              :: replyChannel ? [ConflictReply] ->
                     replyChannel ? ConflictReply
              :: else -> skip
           fi
       }
    od
}

active proctype Client()
{
    mtype reply;

sendAttempt:
    atomic {
        /* (re)connect if needed, then send */
        sessionBroken = false;
        requestChannel ! PublishRequest;
    };

awaitReply:
    if
    :: replyChannel ? reply ->
           if
           :: reply == PublishedReply ->
                  concludedSuccess = true;
                  assert(finalSlot == SLOT_CLIENT);
                  goto done
           :: reply == ConflictReply ->
                  /* determined conflict: slot went elsewhere; the
                   * client's segment is unreferenced garbage now. */
                  concludedConflict = true;
                  assert(finalSlot == SLOT_COMPETITOR);
                  segmentPresent = false;
                  goto done
           fi
    :: sessionBroken ->
           /* outcome unknown: the ONLY legal move is to retry */
           atomic {
               retryCount++;
               if
               :: finalSlot == SLOT_CLIENT -> sawReplyLostThenRetry = true
               :: else -> skip
               fi
           };
           goto sendAttempt   /* MUTATION:M4-A timeout-as-failure */
    fi;

done:
    skip
}

/* Loss-tier property: the client's published manifest never references a
 * deleted segment. */
ltl NoDanglingReference { [] ((finalSlot == SLOT_CLIENT) -> segmentPresent) }

/* Anti-vacuity probes: each claims a flow is unreachable and must be
 * REFUTED by the checker (red = the flow is real). */
ltl ProbeRetryAfterAppliedUnreached { [] !(concludedSuccess && sawReplyLostThenRetry) }
ltl ProbeCompetitorConflictUnreached { [] !(concludedConflict && finalSlot == SLOT_COMPETITOR) }
