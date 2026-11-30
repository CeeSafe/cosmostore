# ADR-0145: M40, after M39 (proposed)

**Status:** decided, 30 Nov 2026. The owner chose A, a copy's data outside its shard's gate ("Go ahead with A"); its
design is ADR-0146.

Proposed the same day, after M39 was closed (the owner: "Go ahead start M40").

## Context

- **M39 made a cluster copy between any two buckets** (ADR-0144). One copy is of 64 MiB at most there, by the owner's
  cap after its exit review. A larger object goes by multipart copy.
- **Why the cap:** a shard takes one write at a time (its *gate*, `leadWrite`), and a copy holds the gate for as
  long as it runs. A long copy would stall every other write to its shard.
- **What the cap leaves out:** a single CopyObject past 64 MiB, which S3 takes up to 5 GiB. Code that calls
  CopyObject itself does this, not through a managed transfer: a "rename" by copy and delete, or an SDK's plain
  `copy_object`. On a cluster it gets InvalidRequest; on `serve` it works.
- **M39's exit review recorded B1 to B9** (`docs/m39-exit-review.md`), first B1: a copy's data written outside the
  gate, its commit only under it, which would lift the cap. Also:
  - B3: a cross-shard copy with a directory bucket's session token is refused;
  - B4: through an access point, the source is checked as the narrowed requester within a shard, as the plain one
    across two;
  - B8: a large table's replica once failed to copy under a load average past 100;
  - B9: tests not written.
- **Measured today** (three nodes on one machine, load average about 11):
  - a PUT of 60 MiB: 3.5 to 4.8 s;
  - a CLI multipart upload of 200 MiB: 17.8 s;
  - a GET of 200 MiB: 1.3 s;
  - a copy of 60 MiB: 2.4 s, within a bucket or between two shards.

  M39's slower numbers (37.5 s for 200 MiB) were taken under a load average past 100. Writes cost three replicas'
  disk on one machine here; this does not show a defect of its own.
- **Remaining from earlier milestones:**
  - M38's recorded items (an old leader's whole answer bounded overall, two tests);
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

## Decision (proposed)

1. **M40 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | A copy's data outside its shard's gate; the 64 MiB cap lifted | A copy's bytes written while other writes to its shard go on, and only its staging and commit under the gate. CopyObject and UploadPartCopy up to S3's 5 GiB on a cluster, within a shard or across two. **Done when:** a single 1 GiB CopyObject on a cluster, within a shard and across two, gives the source's bytes; while it runs, other writes to its shard are answered at their usual pace, measured; M39's B3 and B4 decided. |
   | B | M38's and M39's smaller recorded items | An old leader's whole answer bounded overall; B3 and B4; the tests not written in M38 and M39. **Done when:** each has a test, or is kept with its reason. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | D | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - the cap is the one place a cluster still answers an ordinary S3 call differently from `serve`. Code that
       copies a large object with one CopyObject works on `serve` and fails on a cluster;
     - it is the cap's own recorded way out (M39's B1);
     - a write's two halves are already apart: its extents are written, then pushed to a majority, before its
       records are proposed (ADR-0061 §1). Today both halves run under the gate, which a PUT's 64 MiB body bounds;
       a copy would be the first write to do its first half outside it.
   - **B** is small, and each of its items is narrow: an upgrade window, a directory bucket's session, an access
     point's narrowing.
   - **C** still waits for an engine that writes those v3 features through a commit here.
   - **D** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **How a shard writes a copy's bytes before the gate:** a request of its own that writes the destination's
     extents and keeps them pinned, then a commit under the gate that stages and proposes the version, as a PUT's.
   - **What a copy left half done leaves:** extents never committed, reaped as an abandoned PUT's are.
   - **Conditions:**
     - the destination's `If-Match` / `If-None-Match`, checked at the commit;
     - the source's, checked when it is read;
     - between the two, what a client may see.
   - **The front's wait,** and what a client sees when the copy outlives its leader.
   - **M39's B3 and B4:** a directory bucket's session across shards, and the requester a source is checked as.

## For the owner to decide

- **Which item is M40:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** a cluster takes every copy `serve` takes, and a long copy no longer holds its shard's other
  writes.
