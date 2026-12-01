# ADR-0152: M44, after M43 (proposed)

**Status:** decided, 1 Dec 2026. The owner chose A, a ranged GET that is never cut off ("Go ahead with A"); its
design is ADR-0153.

Proposed the same day, after M43 was closed (the owner: "I accept ADR-0151 and closing M43").

## Context

- **M43 made `serve` and `node` stop on SIGTERM and open quickly** (ADR-0151). hanan opens in 2.5 s, and its stops
  write a checkpoint, so the next start replays nothing.
- **Production:** `serve` at `fd27d80` holds binfadel's ZATCA objects on hanan, as another session reported on 1 Dec
  2026. No cluster is in production yet.
- **One failure has recurred across three reviews and is still unexplained: a ranged GET cut off.**
  - M41: one run of the S3 smoke failed "its bytes", the CLI's download of a 200 MiB object.
  - M42 B5: the same check failed once more, and passed on the next run.
  - M43 B7: the CLI's download of a 512 MiB object failed in about 2 runs of 20 under load, once as
    `IncompleteRead(6291456 bytes read, 2097152 more expected)`. One 8 MiB part's answer ended 2 MiB early, and the
    object was whole.
  - Twelve downloads in a row under load did not fail, so it has not been reproduced on demand.
  - Clients see it and either try again or fail. Nothing is corrupted.
  - It is on `serve`'s GET path, which production uses.
- **Smaller recorded items, M42 and M43:**
  - M43 B1/G45: during a drain, new connections hang rather than being refused (a CeeSafe.Web change);
  - M43 B4: a request waiting out a failover at the front (8 s, 10 s) can outlast the drain's 20 s;
  - M43 B5 and B6: a snapshot install writes the open's lines; the stopping line's "20 s" is in its text;
  - M42 B3: a follower's extent install holds its store's lock while it writes and syncs 64 MiB;
  - M42 B4: on followers, a long copy's pushed extents are not spared from the sweep (unverified);
  - the tests not written, of M42 and M43.
- **Remaining from earlier milestones:** Iceberg v3's remaining parts (ADR-0137's C); a Glue Data Catalog, the
  first half of S3 Tables' migrations (ADR-0141).

## Decision (proposed)

1. **M44 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | A ranged GET is never cut off | Reproduce on demand the GET answer that ends early under load (M43 B7, M42 B5, M41), find its cause and fix it. **Done when:** a check that downloads objects of 200 MiB to 1 GiB in ranged parts under load, on `serve` and through a cluster's front, passes 200 runs without a short answer, in CI in a shorter form; a test holds the cause. |
   | B | The smaller recorded items of M42 and M43 | G45 in CeeSafe.Web (a drain stops accepting); the front's failover wait bounded by the drain; a follower's extent install without the store's lock; followers spare a long copy's extents; B5 and B6; the tests not written. **Done when:** each has a test, or is kept with its reason. |
   | C | Iceberg v3's remaining parts | Compaction's position deletes written as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | D | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - it is the only unexplained failure on the data path, seen in three milestones;
     - `serve` answers GETs in production, so its clients would hit it under load;
     - "nothing is corrupted" rests on the object being whole afterwards. Until the cause is known, the answer that
       ends early is not explained, only observed.
   - **B** is a set of narrow fixes, none of them seen in production. G45 needs a CeeSafe.Web change first.
   - **C** still waits for an engine that writes those v3 features through a commit here.
   - **D** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **Where the answer ends:** the store's read of the object's extents, the body's stream from the blocking pool to
     the connection, CeeSafe.Web's write of it (a partial write, a timeout on a slow reader, a drop at a buffer
     boundary), or the client. The 2 MiB short of an 8 MiB part points at a chunk boundary.
   - **How it is reproduced:** many concurrent ranged GETs of large objects, under the M42 load (busy processes), with
     a slow reader and a reader that pauses, counting the bytes of each answer against its `Content-Length`.
   - **How it is held:** a unit or integration test at the layer the cause is found in, and a shorter form of the
     reproduction in CI.
   - **If the cause is in CeeSafe.Web or CeeSafe:** it goes in `CEESAFE_GAPS.md` with its repro, and is fixed there,
     as G46 was.

## For the owner to decide

- **Which item is M44:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** a large download is whole on its first try under load, and the one unexplained failure on the
  data path is explained.
