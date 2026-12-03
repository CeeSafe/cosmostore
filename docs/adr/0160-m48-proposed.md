# ADR-0160: M48 proposed

**Status:** decided, 3 Dec 2026: M48 is A (the owner: "A."), designed in ADR-0161. Proposed the same day, after M47
was closed (the owner: "Go ahead with M48").

## Context

- **M47 closed** (ADR-0159): a release is a tag, published as `ghcr.io/ceesafe/cosmostore:<version>` after the S3
  and stop smokes pass against it on Linux. binfadel and hanan run `0.1.0`.
- **Production holds data nothing backs up.**
  - hanan: binfadel's ZATCA objects, 1.1 M versions, 92 GB in `/data/cosmostore/data`, on a 938 GB volume with
    683 GB free.
  - binfadel: its own, 15 GB, on a 469 GB volume with 395 GB free.
  - Neither box has a backup job (no cron entry for it, no copy elsewhere).
  - The runbook's "Backup" section says what a backup can be:
    - a copy of a stopped store;
    - a snapshot of the volume taken while the server runs.
    It also says there is "no backup command and no replication yet (M6)", which is stale: replication exists
    (ADR-0077), but only for objects written after its rule.
  - A lost volume today loses every invoice PDF the box holds. Invoices are records that must be kept.
- **What exists to build on:**
  - **Checkpoints** (ADR-0005 and later): a consistent image of the metadata, with the journal after it.
  - **The cluster's snapshots** (ADR-0058, `src/cluster/snapshot.cee`): a store copied whole to a replica that is
    behind, while the leader serves.
  - **`fsck`:** checks a store, offline.
  - **Replication** (ADR-0077): to another S3 endpoint too (`--replication-targets`). Its rules take only new versions;
    `ExistingObjectReplication` is NotImplemented.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C). They still wait for an engine that writes them through a commit
    here.
  - A Glue Data Catalog (ADR-0141).

## Decision (proposed)

1. **M48 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Backups of a running server | `cosmostore` takes a consistent backup of a running `serve` without stopping it, restores it, and checks it. The backup is the latest checkpoint and the extents it names, plus the journal to a synced point, taken while writes go on. Each box's backup is copied to the other box. **Done when:** a backup taken under load restores to a store that `fsck` passes and that holds every write acknowledged before the backup began, tested in CI with the fault injector (ADR-0004); hanan's and binfadel's backups run on a schedule, and one of each has been restored and checked on the other box |
   | B | Iceberg v3's remaining parts | Compaction's position deletes as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI |
   | C | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and on a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back |

2. **The recommendation is A.**
   - **Why A:**
     - The two boxes hold ZATCA's invoices, records a business must keep, and nothing copies them. One failed NVMe
       loses a box's invoices.
     - A copy of the files while `serve` runs is not a backup (the runbook says so), and stopping it for a copy of
       92 GB is minutes of downtime.
     - The pieces exist: checkpoints, the cluster's whole-store snapshot, `fsck`, the fault injector. A is mostly to
       put them behind one command and prove it.
   - **Why not B:** it still waits for an engine that writes those v3 features.
   - **Why not C:** it is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **How a backup is taken from a running `serve`:**
     - an admin request, so the process that owns the store takes it (a checkpoint, then the files it names);
     - or a second process reading the directory, which the store's single-owner rule (one process per store)
       forbids today.
   - **What a backup is:**
     - a directory: the checkpoint, the journal to a synced point, and the extents, hard-linked when the target is on
       the same volume (instant, and extents are not rewritten in place) or copied;
     - or one archive file, easier to ship and checksum.
   - **Getting it off the box:**
     - the backup copied to the other box (rsync over SSH, or `cosmostore`'s own replication of a backup bucket);
     - or `ExistingObjectReplication` added, with each box's buckets replicated continuously to the other.
       This keeps a second copy within seconds, but it replicates deletes too, so it is not a backup by itself.
   - **Retention:** how many backups are kept, and where (the owner's call). For example: 7 daily and 4 weekly on
     the other box.
   - **Restore:** `cosmostore restore`, or `serve` started on the backup's directory; `fsck` before and after.
   - **The boxes:** the schedule (a cron entry or a systemd timer), and any copy between them, are operations, set
     up with the owner's word per box.

## For the owner to decide

- **Which item is M48:** A (recommended), B or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:**
  - each box's store can be lost without losing its objects;
  - a backup is taken without stopping `serve`, checked, and kept on the other box;
  - the runbook's "Backup" section becomes a procedure, with a restore that has been tried.
