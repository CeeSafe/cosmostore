# M42 exit review: a shard's leader that holds while its node is busy (1 Dec 2026)

**M42 closed, 1 Dec 2026** (the owner: "Yes, I accept ADR-0150 and close M42"), with ADR-0150 accepted and B1 to
B6 recorded below.

**M42's exit (ADR-0149 item A; ADR-0150, with the owner's defaults and the owner's "3 s"):** a cluster keeps its
shards' leaders while its nodes are busy, so a large write no longer costs the writes beside it.

## How it was checked

- **`tools/cluster_load_check.sh`** (new, in CI), on one machine of 8 cores with twice the cores in busy processes:
  - copies of 70, 100 and 256 MiB between two shards (checked to be two), each answered;
  - a small write beside each;
  - no change of any shard's term during them;
  - then a shard's leader killed, and one write sent with no retry, waiting for the new leader and written (5 s).
- **The 1 s election timeout fails it:** every copy refused, terms 9 to 21. With the 3 s timeout it passes, run
  twice.
- **Mutation-checked:** with the front's 2 s wait back, the write during the failover fails.
- **A dead leader replaced, by hand** (five rounds): 1.5 to 1.8 s before, 4.2 to 7.7 s after.
- **Every unit test, the S3 smoke, the cluster S3 smoke, the stream smokes and the cluster maintenance smoke.**

## The review

An independent agent, reading only, reviewed the diff `2536499..96ca5c9` (`src`, `tools`, `.github`) against
ADR-0150, ADR-0061 and the rules. **One High, four Mediums, five Lows.**

### A. Found and fixed

1. **High (H1): a follower's extent install without the store's lock raced a snapshot's install.**
   - The snapshot's install removes the old store's directory. A push or a repair fetch holding that directory's
     path could write into it after it was listed. Its removal then failed, and the node's replica of the shard
     stopped until a restart.
   - M42 had moved the install out of the store's lock, which did not change the elections. It is reverted: installs
     and fetches are under the store's lock again, as before M42.
   - The same revert closes M3: a push and a repair fetch of one extent racing.
2. **Medium (M1): requests during a failover were answered 503.** The front waited 2 s for a leader (`FRONT_WAIT_MS`),
   and a failover now takes 3 to 6 s. It waits 8 s, and 10 s for a commit (`FRONT_COMMIT_MS`). The load check checks
   it.
3. **Medium (M2): the cluster S3 smoke's write right after its leader's kill** relied on the CLI's tries outlasting a
   failover. With the front's 8 s wait, one try does.
4. **Medium (M4): the load check could pass or fail for the wrong reason.**
   - It summed terms from one node's status; it now takes each shard's highest term from every node.
   - It assumed its two buckets were on two shards; it now checks.
5. **Low (L1): the load check's cleanup.** Busy processes are started with `exec`, so their PIDs are theirs to kill.
6. **Found while checking the fixes: the stream smoke assumed a 1 s failover.**
   - With a 3 s timeout the first node up tends to lead every shard, so node 2 could lead none. Node 2 is now started
     first.
   - A stalled or silent peer's read is tried again within the front's wait, now 8 s, so its time limits allow for
     that wait.

### B. Recorded, not fixed

1. **A dead leader is replaced in 3 to 6 s (measured up to 7.7 s), not 1 to 2.** The owner's choice: requests wait it
   out (A.2).
2. **A leader cut off from its followers steps down after 3 s, not 1** (L2). Reads stay safe (ReadIndex); writes wait
   out `FRONT_COMMIT_MS`.
3. **A follower's extent install still holds its store's lock while it writes and syncs 64 MiB.** At 3 s that did not
   cost an election in the load check. Making it safe without the lock means serializing it with a snapshot's install
   (a lock per extent directory, or a write under a temporary name and a rename).
4. **On followers, a long copy's pushed extents are not spared** from the sweep (L5, earlier than M42, unverified): the
   sweep's ten minutes outlast a copy's push and commit, as M40's fresh window keeps them.
5. **One run of the S3 smoke failed M41's "its bytes"** (the CLI's download of a kept-alive copy of 200 MiB, then a
   compare). It passed on the next run. The download likely failed rather than the bytes differing, but this is not
   shown. M42 does not touch `serve`.
6. **Tests not written:**
   - the unit tests of Raft and replicas still run with 10 ticks, so nothing covers 30's check-quorum or randomization;
   - an extent install concurrent with a snapshot's install.

## After the review's fixes

- **Unit tests:** 582.
- **The S3 smoke**, on its second run.
- **The cluster S3 smoke:** 249.
- **The stream smokes:** 15 and 15.
- **The cluster maintenance smoke.**
- **The load check:** 10 checks, run three times.
- **CI:** green for slices 1 to 3 (`96ca5c9`), its load check passing on a CI runner.
