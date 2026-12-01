# M43 exit review: a graceful stop, and a start that says where its time goes (1 Dec 2026)

**M43 closed, 1 Dec 2026** (the owner: "I accept ADR-0151 and closing M43"), with ADR-0151 accepted and B1 to
B8 recorded below.

**In production** (1 Dec 2026, `f0ad213` on CeeSafe 0.95.40, CosmoStore's floor since `1719df0`):
- hanan opened in 2.482 s, from 85.8 s (1.1 million versions, 276,996 extents listed in 0.268 s);
- its journal replayed nothing, as the graceful stop before it wrote a checkpoint;
- binfadel opens in 0.244 s.

**M43's exit (ADR-0151, with the owner's defaults):** `serve` and `node` stop on SIGTERM without losing what is in
flight, and a start says where its time goes, so a slow one is seen and its cause named.

## How it was checked

- **`tools/stop_smoke.sh`** (new, in CI), 22 checks:
  - SIGTERM while a 512 MiB PUT runs: the PUT completes, a new request is not served, `stopped, a checkpoint
    written`, exit 0;
  - the next start replays no record, and every object is there;
  - the audit log has the large PUT;
  - SIGHUP is ignored, SIGINT stops;
  - a second SIGTERM exits 1 at once, and the PUT it cut off is absent or whole.
- **The cluster S3 smoke's node stop:**
  - SIGTERM on node 2 while a 60 MiB PUT runs through it: the PUT completes after the signal, exit 0 in 3 to 5 s;
  - writes through node 1 to six buckets during the drain each succeed with one try;
  - restarted, node 2 serves the object; SIGHUP is ignored.
- **Mutation-checked:**
  - a drain with no grace fails the in-flight PUT;
  - no checkpoint at the stop fails "the next start replays no record";
  - the shards' servers drained again (H1) fails the cluster smoke's node stop: the node ends with exit 1 and the PUT
    through it fails. The writes through node 1 during the drain still passed under it, as they waited out node 2's
    end and the elections; they do not by themselves show H1.
- **The open's lines in production** (hanan, `2e4811b`): they named the slow phase at once (slice 3).
- **All pass:** 584 unit tests; the S3, TLS, stop, cluster S3, stream and cluster maintenance smokes; the load
  check.

## The review

An independent agent, reading only, reviewed `2e4811b` (`src`, `tools`, `.github`) against ADR-0151 and the rules.
**One High, five Mediums, six Lows.** It confirmed that the serve's checkpoint at a stop cannot race the cancelled
upkeep: an `Async.blocking` wait is not cancelled, and `beginCheckpoint` drops what a cancelled job left.

### A. Found and fixed

1. **High (H1): a node's stop refused writes routed to its shards.**
   - One drain served the front and the shards' own S3 servers. The front reaches a shard, and the other nodes reach
     the shards this node leads, through those servers, which stopped accepting.
   - A PUT still being received by the front, and every write from the other nodes to a shard this node led, failed
     for the drain's length.
   - Now only the front drains; the shards' servers and Raft go on until the node ends. Checked by the node stop in
     the cluster smoke, which fails with the shards' servers drained again.
2. **Medium (M2): the audit log lost the last requests' lines at a stop.** Its writer was cancelled with the upkeep.
   The stop now writes what is queued.
3. **Medium (M3): a front that failed during the drain ended the node with exit 1.** Now any end during a drain
   counts as drained.
4. **Medium (M4): a second signal did nothing during serve's stop checkpoint.** It now races the checkpoint and exits
   1 at once.
5. **Medium (M5): the smokes' timing.**
   - They now wait for the client's connection (`lsof`) before the signal. CI's first run of `2e4811b` failed the
     "second SIGTERM" check this way: the PUT had ended before it.
   - The node check also checks that the PUT ended after the signal.
6. **Low (L5): the outbox's time was in no phase.** It now has its own line.

### B. Recorded, not fixed

1. **New connections during a drain hang until it ends, rather than being refused** (M1). CeeSafe.Web keeps the
   listener open through the drain: CEESAFE_GAPS G45.
2. **The audit check does not discriminate:** without M2's fix it still passed, as the writer had written the line
   before it was cancelled. The fix is checked by reading only.
3. **SIGHUP no longer ends the process** (L2): a foreground run whose terminal closes keeps running. In the runbook.
4. **A request waiting out a failover at the front** (8 s for a leader, 10 for a commit) **can outlast the drain's
   20 s** (L3) and be cut off.
5. **A node's snapshot install writes the open's lines too** (L4).
6. **The stopping line says "20 s" in its text** rather than from `STOP_DRAIN_MS` (L6).
7. **A ranged GET cut off, seen in the smokes and not reproduced on demand.**
   - The CLI's download of a 512 MiB object failed in about 2 runs of 20 under load, once as `IncompleteRead(6291456
     bytes read, 2097152 more expected)`: one 8 MiB part's answer ended 2 MiB early. The object was whole.
   - It is the M41 and M42 reviews' "its bytes" failure (M42's B5), earlier than M43. Twelve downloads under load
     in a row did not fail.
   - The client sees it and tries again or fails; nothing is corrupted. To be found in a later milestone.
8. **Tests not written:**
   - the TLS server's stop (`serveTls`);
   - a forced drain, past 20 s;
   - `OpenReport.progress`'s throttling as a unit test (checked by a build with a 0.1 s interval);
   - a node with no S3 servers stopping.
