# ADR-0139: M37, after table replication (proposed)

**Status:** decided, 30 Nov 2026. The owner chose A, M36's recorded items with B1 first ("A", after asking which
was recommended); its design is ADR-0140.

Proposed the same day, after M36 was closed (the owner: "continue").

## Context

- **S3 Tables' API is served here in full but for migrations** (M36, ADR-0138): a table bucket's or table's replicas
  in another table bucket, read-only, copied after each commit, on `serve` and across a cluster's shards.
- **M36's exit review recorded seven items** (`docs/m36-exit-review.md`):
  - **B1:** on a cluster, a replica's files over 64 MiB fail the copy with their reason. Data files are often larger,
    so a real table's replication across shards stops at its first large file;
  - **B2:** a configuration's `role` is checked for its shape only, and copies run as the server;
  - **B3:** `tableKeyOfId` reads every table record under one hold, for each status, configuration and copy call;
  - **B4:** two narrow races: a file's HEAD and the finish are two requests on a cluster, and a Delete between
    `replicationStillNames` and the finish still gets one last replica made;
  - **B5:** `write.*.path` values an engine set itself under another id are left naming the source;
  - **B6:** values the model does not give, chosen here (a Put's `status`, `managedByService`);
  - **B7:** the review's other missing tests (a real engine's position deletes, two concurrent copies on a cluster, a
    client outside the cluster sending the replica's header or paths).
- **Remaining from earlier milestones:**
  - S3 Tables' migrations, six `…TableMigration` calls (ADR-0125), the last of its API not served;
  - Iceberg v3's remaining parts (deletion vectors written by compaction, multi-argument transforms, lineage on
    branches), ADR-0137's C.

## Decision (proposed)

1. **M37 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | M36's recorded items, B1 first | A cluster's replica files over 64 MiB sent in parts, as S3's replicas go (ADR-0078 §4) (B1); tables found by id through an index, not a scan (B3); B4's races closed in the finish's step; B7's tests; B2, B5 and B6 fixed or kept with their reasons. **Done when:** a table with a 1 GiB data file replicates across a cluster's shards and PyIceberg reads it; the replication calls on a table bucket of 10,000 tables hold the store for a time that does not grow with the catalog, measured; each fix has a test. |
   | B | S3 Tables' migrations | The six migration calls, answered as AWS answers them, on `serve` and a cluster. **Done when:** the CLI and boto3 see AWS's answers, and S3 Tables' API is served here in full. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |

2. **The recommendation is A.**
   - **Why A:**
     - B1 is the one recorded item a deployment meets at once: replication on a cluster works only for tables whose
       files are all under 64 MiB, which few real tables are;
     - its pieces are built: S3's replicas already send a large object as a multipart upload across shards (ADR-0078
       §4), and the copy already runs on the source's leader through the node's front;
     - B3's scan costs every replication call a hold that grows with the catalog, the cost M36's slice 0 removed from
       the orphan sweep; the index is small next to it;
     - B4's races and B7's tests sit in the same code, so they are cheapest while it is open.
   - **B** is small but its value is low: migrations are seldom used, and what they move (tables from a general
     purpose bucket's Iceberg files) a client can already do through the catalog.
   - **C** still waits for an engine that writes those v3 features through a commit here; Iceberg Java's check writes
     a deletion vector, but compaction writing them is a format change in the page writer, its own milestone.
3. **For A, the questions the design ADR answers:**
   - **The parts:** their size, where an unfinished upload's parts go when the copy fails or its leader changes, and
     whether a large file's parts are checked against its length and checksum before the finish;
   - **The index:** kept in the store's records with the table's, or rebuilt in memory at start, and how it stays
     right across a rename, a drop and a purge;
   - **B2's role:** checked against this server's identities, or kept as a shape, with the reason;
   - **B5:** rewritten when the replica's metadata names another id's warehouse, or refused at the copy with its
     reason.

## For the owner to decide

- **Which item is M37:** A (recommended), B or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **For A,** replication on a cluster serves real tables, whatever their files' sizes, and M36's recorded items are
  closed or kept with their reasons.
- **For B,** S3 Tables' API is served here in full.
