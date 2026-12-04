# M50 exit review: Iceberg v3's remaining parts (4 Dec 2026)

**M50's exit (ADR-0165):**
- **Deletion vectors written:** in a v3 table, compaction replaces a partition's position delete files with deletion
  vectors.
  - It writes one vector for each data file it leaves, in one Puffin file.
  - A file's vector holds all its deletes, as v3's readers apply them.
- **Multi-argument transforms:** the catalog takes their `source-ids` in a v3 table's specs and sort orders.
- **Lineage on branches:** proved by Iceberg Java's check, with no new code.
- **The checks:**
  - in CI, `tools/iceberg_java_check.sh` checks each part with Iceberg Java 1.10 and PyIceberg 0.12;
  - the writers' bytes are compared with Java's own.

## The review

An independent, read-only review of `55d8054..8454f9c`, against ADR-0165, the v3 and Puffin specs, and AGENTS.md. It
found no important findings, 4 minor ones and 3 nits. It checked these as fine:
- **The roaring writer:** its cookie and count, each container's key and cardinality, an array up to 4096 values and
  a bitmap from 4097, a full chunk, and keys from positions at or past 2^31 and 2^32.
- **The vector's framing and Puffin footer:** as the specs and Java's.
- **The vectors' semantics:**
  - sequence numbers and partitions;
  - a file's vector applied alone;
  - several vectors for one file unioned;
  - a vector of a file not live dropped;
  - the new vector's sequence number at or above every data file's.
- **The commit:** each entry, the schema given v3's fields, the manifest list's counts, and the summary's
  `added-dvs`, `removed-dvs` and totals.
- **The rest:**
  - the Puffin file is deleted when the commit fails;
  - the cluster's steps and encryption are unchanged;
  - v2 tables' rewrites are unchanged;
  - AGENTS.md's rules are kept.

| | Finding | Fixed |
|---|---|---|
| M1 | `add-spec` and `add-sort-order` checked no field's sources: a v3 table took `source-ids` of `[]`, `[999]` or `["x"]`. A field with both `source-id` and `source-ids` was taken, even in a v2 create | Both updates check every field against the current schema's columns. A field with both members is refused, and so is `source-ids` before v3. Tests: five updates refused |
| M2 | The vectors' Java check waited for compaction without asserting it ended, so a vector written beside a Parquet delete file still live could pass | Asserted: no Parquet position delete file is left |
| M3 | The branch check did not wait for `main`'s compaction, so "b reads as before" could hold of a table left as it was. The ADR said Java reads the rows' `_row_id`s, but it reads each file's first row id and rows | The check waits for a `replace` on `main` and asserts it. The ADR says what is read |
| M4 | In v3 every partition with a position delete file is read each run. One that cannot be converted (a `row` column, a row naming another partition's file) is read again each run, and could hold the run's rows from the partitions after it | In a v3 table the first partition taken turns with the run's time |
| Nits | A new vector's size counted as its whole Puffin file's, unlike a removed one's and Java's; the bitmap's offsets, which no reader here uses, untested for several containers; `created-by` is `cosmostore`, not its version; `createdAsV3` takes `== 3` where another check takes `>= 3` | The first two fixed: the blob's size, and a test of three containers' offsets. The last two kept: the version is not known to `src/s3`, and a create takes only 2 or 3 |

## Found by the checks after the review

- **A commit from older metadata on another ref was refused, not retried.**
  - Iceberg Java appended to branch `b` while compaction committed a replace on `main`. Its snapshot's sequence
    number was then at or below the table's last, which the catalog refused as a bad update (400).
  - **Two causes:**
    - a stale sequence number was refused as a bad update;
    - the commit answered every refusal of its updates with 400. So a stale `first-row-id`, which ADR-0122 §2 made a
      conflict, was a 400 too.
  - **Now both are a conflict (409, `CommitFailedException`),** which Iceberg's client retries on the new metadata.
  - **Tests:** `icebergV3Tables`; Iceberg Java's branch check, run three times.

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean.
- The tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes, in the clear and with `ENCRYPTED=1`.

**Accepted** (4 Dec 2026, the owner: "Yes, I accept ADR-0165 and close M50"). `v0.4.0` is tagged. Its deploy to
the boxes is the owner's call, through the deployment repository, since the boxes hold no tables.
