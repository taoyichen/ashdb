/*
 * chronicle: state legality after a kill at any point.
 *
 * The engine's premise is that the process dies at arbitrary instants
 * (the engineering notes).  chronicle's Alloy models are all STRUCTURAL -- they say what
 * a well-formed repository looks like, not what survives a SIGKILL halfway
 * through publishing one.  This model covers that gap for the three verbs.
 *
 * WHAT IS MODELLED, from src/bin/chronicle/repository.rs:
 *
 *   snapshot_directory_inner  blobs are committed in batches; then the tree
 *                             object; then the commit record AND the ref
 *                             move as ONE batch through commit_at.  The
 *                             order is the whole crash-safety argument.
 *   restore                   content is streamed into an O_EXCL temporary
 *                             and published with rename(2), so a kill
 *                             mid-stream cannot leave a truncated file at
 *                             the final name.
 *   reap_restore_temps        run at the start of every restore, it deletes
 *                             EVERY `.chronicle-restore-*.tmp` under the
 *                             output tree -- not only its own.
 *
 * Three mutations, selected with -D, each of which must make exactly one
 * property fail.  A property nobody has watched fail does not exist (R3).
 *
 *   PUBLISH_COMMIT_BEFORE_TREE   publish the commit record before the tree
 *   WRITE_DIRECTLY_TO_TARGET     drop the temporary+rename pair
 *   TWO_CONCURRENT_RESTORERS     run a second restore into the same output
 *                                directory -- NOT a mutation of the code but
 *                                of an ASSUMPTION the code states in a
 *                                comment and does not enforce (finding CH-5)
 *
 * NOT MODELLED, stated so the green is not read as wider than it is:
 * concurrent snapshotters.  Their mutual exclusion is the engine's
 * commit_at/OCC, which belongs to the storage-engine domain.  One
 * snapshotter here.
 */

#define BLOB_BATCH_COUNT     2
#define RESTORE_ENTRY_COUNT  2

#ifdef TWO_CONCURRENT_RESTORERS
#define RESTORER_COUNT 2
#else
#define RESTORER_COUNT 1
#endif

/* ---- durable repository state: what a kill leaves behind ---- */
bool blobBatchDurable[BLOB_BATCH_COUNT];
bool treeObjectDurable = false;
bool commitAndReferenceDurable = false;   /* commit record + ref, ONE batch */

/* ---- restore output tree ---- */
bool targetHoldsPartialContent = false;

/* ---- temporary-file lifecycle, indexed by restorer ---- */
bool temporaryLive[2];
bool liveTemporaryWasReaped[2];

#define allBlobBatchesDurable (blobBatchDurable[0] && blobBatchDurable[1])

/*
 * P1.  A commit record is never durable before the tree and blobs it
 * references.  This is the entire reason a killed snapshot leaves only
 * invisible garbage instead of a dangling commit.
 */
ltl PublishedCommitIsAlwaysSupported {
  [] (commitAndReferenceDurable -> (treeObjectDurable && allBlobBatchesDurable))
}

/*
 * P2.  The final name never holds a partially written file.  A truncated
 * file at the final name would be byte-for-byte indistinguishable from a
 * short complete one.
 */
ltl TargetNameNeverHoldsPartialContent {
  [] (!targetHoldsPartialContent)
}

/*
 * P3.  The temporary reaper never deletes a temporary another live restore
 * is still using.  Holds for a single restorer; see CH-5.
 */
ltl ReaperNeverDeletesALiveTemporary {
  [] (!liveTemporaryWasReaped[0] && !liveTemporaryWasReaped[1])
}

active proctype Snapshotter() {
  byte batch = 0;
  do
  :: batch < BLOB_BATCH_COUNT ->
       if :: goto snapshotterKilled :: skip fi;
       blobBatchDurable[batch] = true;      /* database.commit(blob_batch) */
       batch++
  :: else -> break
  od;

#ifdef PUBLISH_COMMIT_BEFORE_TREE
  if :: goto snapshotterKilled :: skip fi;
  commitAndReferenceDurable = true;
  if :: goto snapshotterKilled :: skip fi;
  treeObjectDurable = true;
#else
  if :: goto snapshotterKilled :: skip fi;
  treeObjectDurable = true;                 /* database.commit(tree_batch) */
  if :: goto snapshotterKilled :: skip fi;
  commitAndReferenceDurable = true;         /* commit_at: record + ref together */
#endif

snapshotterKilled:
  skip
}

active [RESTORER_COUNT] proctype Restorer() {
  byte me = _pid - 1;                       /* Snapshotter is _pid 0 */
  byte other = 0;
  byte entry = 0;

  /*
   * reap_restore_temps: every `.chronicle-restore-*.tmp` in the output tree
   * is deleted, whoever owns it.  The per-entry temporary name DOES carry
   * the pid, but the reaper does not look at it.  Contrast the spool reaper
   * in snapshot_directory, which is deliberately scoped to `spool-<pid>-`
   * "so a CONCURRENT snapshotter's in-progress spool is never deleted".
   */
  do
  :: other < RESTORER_COUNT ->
       if
       :: temporaryLive[other] ->
            temporaryLive[other] = false;
            liveTemporaryWasReaped[other] = true
       :: else -> skip
       fi;
       other++
  :: else -> break
  od;

  do
  :: entry < RESTORE_ENTRY_COUNT ->
       if :: goto restorerKilled :: skip fi;
       temporaryLive[me] = true;            /* create_new_write: O_EXCL */
       if :: goto restorerKilled :: skip fi;

#ifdef WRITE_DIRECTLY_TO_TARGET
       targetHoldsPartialContent = true;
       if :: goto restorerKilled :: skip fi;
       targetHoldsPartialContent = false;
#else
       /* content streams into the temporary; the final name is untouched */
       if :: goto restorerKilled :: skip fi;
       /* rename(2) publishes atomically and never follows the final name */
#endif
       temporaryLive[me] = false;
       entry++
  :: else -> break
  od;

restorerKilled:
  skip
}
