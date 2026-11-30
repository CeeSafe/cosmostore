# ADR-0149: M42, after M41 (proposed)

**Status:** decided, 1 Dec 2026. The owner chose A, a shard's leader that holds while its node is busy ("Go ahead
with A"); its design is ADR-0150.

Proposed the same day, after M41 was closed (the owner: "Go ahead start M42").

## Context

- **M41 kept a long copy's answer alive** (ADR-0148), so an SDK's default timeouts copy a large object in one
  CopyObject, once, on `serve` and on a cluster.
- **M41's exit review recorded B1 to B6** (`docs/m41-exit-review.md`). Two of them are larger than the rest:
  - **B4: under a heavy load, a shard's leader changes mid-copy.**
    - Found while checking M41: with a load average past 40 (other builds on the machine), or with 16 busy processes
      started on purpose, a copy of 70 MiB or more between two shards answered 503.
    - Debug lines showed why: by its commit, its node no longer led the shard (421), so the leader had changed while
      its extents were written and pushed.
    - Clients try again on a 503, and the CLI did, so the smokes passed before M41. M41's raw checks, which do not
      try again, made it visible.
    - It is so for any large write, not only copies: a leader's elections are lost while its node is busy writing and
      pushing extents of up to 64 MiB.
    - Not yet known: whether a node's Raft ticks and heartbeats wait behind its blocking pool (extent writes, syncs and
      reads) or behind its CPU, and whether the election timeout is too short for a busy node.
  - **B3: a 200 sent early lacks headers known only at the end:** `x-amz-version-id` everywhere, and on a cluster
    the source's version id and the encryption fields too.
- **Production:** `serve` at `752eb40` holds binfadel's ZATCA objects (127,488 objects), as another session reported
  on 1 Dec 2026. No cluster is in production yet.
- **Remaining from earlier milestones:**
  - M38 to M40's smaller recorded items;
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

## Decision (proposed)

1. **M42 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | A shard's leader holds while its node is busy | Find why a busy node loses its shards' leadership during large writes, and fix it. **Done when:** with 16 busy processes on the machine, copies of 70 MiB to 1 GiB between two shards and their concurrent small writes see no change of leader and no 503, measured; a dead leader is still replaced in the time it is now. |
   | B | The smaller recorded items of M38 to M41 | M41's B3 (the headers of a 200 sent early: the destination's version decided before the copy, or its header kept), an old leader's whole answer bounded overall, and the tests not written. **Done when:** each has a test, or is kept with its reason. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | D | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - a cluster that changes leader whenever a node is busy writing is unavailable exactly when it is loaded: each
       change fails the writes in flight, and the next large write may change it again;
     - it was seen, reproduced on purpose and narrowed to the leader's loss (ADR-0148's as-built notes); its cause is
       the milestone's first slice;
     - a cluster is the next step past `serve`, which is now in production.
   - **B** is narrow, and its largest item is a header that a HEAD gives back.
   - **C** still waits for an engine that writes those v3 features through a commit here.
   - **D** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **What stalls a busy leader:**
     - its Raft tick and its sends of heartbeats and appends, measured against the blocking pool's queue, the CPU, and
       the extent pushes' use of the peer connections;
     - and its followers': a follower installing a 64 MiB extent may miss its leader's heartbeats, and start an
       election.
   - **The fix that follows:** the tick and the heartbeats off the paths a large write fills (their own thread or
     pool, or their own connections), the election timeout fitted to a busy node, or extent pushes paced. Each is
     measured.
   - **How it is held:** a test that loads a cluster as M41's check did, and counts its leader changes.

## For the owner to decide

- **Which item is M42:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** a cluster keeps its leaders while its nodes are busy, and a large write no longer costs the
  writes beside it.
