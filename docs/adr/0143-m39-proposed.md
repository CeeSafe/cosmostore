# ADR-0143: M39, after M38 (proposed)

**Status:** decided, 30 Nov 2026. The owner chose A, copies between buckets of two shards ("Go ahead with A"); its
design is ADR-0144.

Proposed the same day, after M38 was closed (the owner: "Go ahead start M39").

## Context

- **M38 closed M37's recorded items** (ADR-0142):
  - a lookup of an id no table holds is answered without a scan;
  - the cluster front's streamed answers are tested in CI, and three gaps those tests found are fixed;
  - the front's whole-answer routing counts its tries' time;
  - the copy's untested paths are tested.
- **M38's exit review recorded three items** (`docs/m38-exit-review.md`):
  - B1: an old leader's whole answer has no limit on the whole;
  - B2: ADR-0142 §4's kept items;
  - B3: two tests not written.
- **A gap on a cluster since M6, found while choosing:** a copy whose source bucket is on another shard is refused.
  - The front answers NotImplemented to a CopyObject or an UploadPartCopy whose `x-amz-copy-source` names a bucket
    of another shard (`src/cluster/front.cee`, ADR-0060's "later work").
  - The copy runs on the destination's shard, whose store does not hold the source.
  - With 8 shards, most pairs of buckets are on two shards. So on a cluster, copying between buckets mostly fails:
    `aws s3 cp s3://a/k s3://b/k`, `aws s3 sync s3://a s3://b`, and an SDK's managed copy, which is UploadPartCopy
    for a large object.
  - The cluster S3 smoke checks the refusal ("CopyObject between buckets of two shards: not yet").
- **What a cross-shard copy can build on:**
  - the front already reads any object of any size from its shard's leader, streamed (ADR-0140 §6);
  - S3's replication into a cluster already writes through a node's own front (ADR-0078 §4);
  - table replication sends large files as uploads of parts across shards (ADR-0140 §1).
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C): deletion vectors written by compaction, multi-argument transforms,
    lineage on branches;
  - S3 Tables' migrations, which need a Glue Data Catalog first (ADR-0141).

## Decision (proposed)

1. **M39 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Copies between buckets of two shards on a cluster | CopyObject and UploadPartCopy whose source is another shard's bucket, of any size, with what a copy within a shard has: a version, a range for a part, the source's conditions, the metadata and tagging directives, encryption of source and destination. **Done when:** the cluster S3 smoke's "not yet" check becomes copies that work; `aws s3 cp` and `aws s3 sync` between two shards' buckets, and an SDK's multipart copy of an object over 64 MiB, give the source's bytes; the S3 smoke's copy checks pass through a cluster. |
   | B | M38's recorded items | An old leader's whole answer bounded overall; the two tests not written. **Done when:** each has a test. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | D | A Glue Data Catalog, the first half of S3 Tables' migrations | Glue's databases, tables and partitions as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - it is the one plain S3 call a cluster still refuses, and an ordinary one: most copies between two buckets
       fail today, including `aws s3 sync` between buckets;
     - its pieces are built: a streamed read of any object through any node, and writes through the node's own
       front;
     - it closes ADR-0060's "later work", open since M6.
   - **B** is small, and its items appear only while nodes are being upgraded.
   - **C** still waits for an engine that writes those v3 features through a commit here. Compaction writing deletion
     vectors is a format change in the page writer.
   - **D** is large, and is worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **Where the copy runs:**
     - the front, reading the source as a client and writing the destination;
     - or the destination's leader, reading the source through its node's front;
     - and how a large copy's bytes stream rather than being held whole.
   - **What a copy keeps exact:**
     - the source's metadata, content type and checksums;
     - its version;
     - the conditions (`x-amz-copy-source-if-*`) read at the source;
     - the ETag a copy answers;
     - a part's range.
   - **Authorization:** the caller checked for reading the source and writing the destination, as on `serve`.
   - **Encryption:** a sealed source (SSE-S3, SSE-KMS, SSE-C with its key given) read in the clear, and the
     destination sealed as its request and bucket ask.
   - **Failure:** a source changed or gone mid-copy, a leader lost, and what a client sees.

## For the owner to decide

- **Which item is M39:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** a cluster serves copies between any two buckets, as `serve` does.
