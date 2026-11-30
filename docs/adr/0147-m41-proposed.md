# ADR-0147: M41, after M40 (proposed)

**Status:** decided, 30 Nov 2026. The owner chose A, a long copy's answer kept alive ("Go ahead with A"); its design
is ADR-0148.

Proposed the same day, after M40 was closed (the owner: "Go ahead start M41").

## Context

- **M40 let a cluster copy up to S3's 5 GiB in one CopyObject,** its data outside its shard's gate (ADR-0146).
- **M40's exit review recorded B1 to B6** (`docs/m40-exit-review.md`). First, B1: a copy answers only when it is
  done.
  - **On `serve` and on a cluster alike,** a client waits with nothing on the wire while it copies.
  - **SDKs time out:** botocore's default read timeout is 60 s, and a copy of a few GiB takes minutes here (1 GiB in
    27 to 32 s on a cluster on one machine). The SDK gives up and tries again, and each try copies the whole object
    again, while the first may still commit.
  - **AWS's answer:** for a CopyObject or an UploadPartCopy, an error found before the copy starts is a standard S3
    error. Past that, AWS answers 200 and keeps the connection alive with whitespace while it copies. An error found
    during the copy is then sent in the 200's body (`<Error>`), and SDKs read it there.
- **M40's other recorded items:**
  - B2: copies prepared side by side each pass the store's check for space;
  - B5: a node that stops leading keeps its prepared copies' small records;
  - B6: tests not written.
- **Remaining from earlier milestones:**
  - M38's and M39's smaller recorded items: an old leader's whole answer bounded overall, a directory bucket's
    session across shards, the access point's requester, and tests;
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

## Decision (proposed)

1. **M41 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | A long copy's answer kept alive, as AWS keeps it | CopyObject and UploadPartCopy answer 200 early and send whitespace while they copy; an error during the copy goes in the 200's body. On `serve` and on a cluster. M40's B2 and B5 fixed or kept with reasons. **Done when:** boto3 with its default timeouts copies a 2 GiB object in one CopyObject on `serve` and on a cluster, with one copy done, not several; a failure during a copy reaches it as the error it is. |
   | B | The smaller recorded items of M38 to M40 | An old leader's whole answer bounded overall; B2 and B5 of M40; M39's B3 and B4 decided; the tests not written. **Done when:** each has a test, or is kept with its reason. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | D | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - it is the one place an SDK, used as shipped, fails against CosmoStore where it works against AWS. A single
       CopyObject of a few GiB times out, and its retries multiply the work;
     - it is narrow: the answer of two operations, on `serve` and through the front;
     - M40 made such copies possible on a cluster, so it is where they now fail.
   - **B** is small, and each of its items is narrow.
   - **C** still waits for an engine that writes those v3 features through a commit here.
   - **D** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **When the 200 starts:** at once, or only once a copy has run past a few seconds, so a quick copy still answers
     with its standard error and all its headers.
   - **What a 200 sent early leaves out:** the headers known only at the end (`x-amz-version-id`,
     `x-amz-copy-source-version-id`, the encryption fields), and what AWS does with them. The source's facts are
     known before the copy, the destination's version only at its commit.
   - **On a cluster:** the front holds a copy's answer whole today. Its first bytes must reach the client while the
     destination's leader copies, through a peer when the leader is another node's.
   - **An error after the 200:** its `<Error>` body, which code, and that the copy left nothing behind.
   - **M40's B2 and B5.**

## For the owner to decide

- **Which item is M41:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** a single large CopyObject works with an SDK's defaults, as against AWS.
