# ADR-0165: Iceberg v3's remaining parts (M50)

**Status:** accepted, 4 Dec 2026 (the owner: "Yes, I accept ADR-0165 and close M50"), as built below and after the
M50 exit review (`docs/m50-exit-review.md`). Proposed the same day; its defaults taken by the owner ("Go ahead with
these defaults."). M50 is ADR-0164's item D (the owner: "D.").

## Context

- **What M28 built** (ADR-0122) for v3 tables:
  - a client can make, upgrade and write v3 tables here, and the catalog keeps `next-row-id`;
  - compaction keeps each row's `_row_id` and `_last_updated_sequence_number`;
  - compaction reads and applies deletion vectors (`src/s3/table_deletion_vectors.cee`).
- **What M28 left out** (ADR-0122's consequences, the M28 exit review):
  - **Deletion vectors are never written.** In a v3 table, M27's rewrite of a partition's position delete files
    (ADR-0120) writes nothing. It only removes them when no row they name is kept (`writes: plan.formatVersion < 3`,
    `src/s3/table_delete_rewrite.cee`).
    - So a table upgraded from v2 keeps its many position delete files until each data file they name is merged away.
      Every reader then reads them all.
    - And a data file with both a v2 position delete file and a deletion vector stays so. v3 wants at most one
      deletion vector a file.
  - **Multi-argument transforms:**
    - v3's partition and sort fields may name their sources as `source-ids`, an array, in place of `source-id`.
    - The catalog refuses such a field: `sourcesKnown` in `src/s3/iceberg.cee` wants `source-id`, and so does S3
      Tables' `CreateTable` (`src/s3/tables.cee`).
    - No transform in the spec takes several arguments yet. The spec only lets a v3 table carry such a field.
  - **Lineage on branches other than `main`:**
    - `next-row-id` is the table's, so the catalog already advances it for a snapshot of any branch (the add-snapshot
      update does not look at refs).
    - Nothing checks that a branch's rows get ids that no other branch's rows have, or that a reader sees them.
    - Compaction runs on `main` only, as S3 Tables' does.
- **Why it waited, and why it need not now:**
  - ADR-0137 and ADR-0158 held this item until an engine wrote these features. PyIceberg 0.12 still writes none.
  - **Iceberg Java 1.10, already in CI:** `tools/iceberg_java_check.sh` uses it. It writes deletion vectors through
    `BaseDVFileWriter` and commits to branches (`toBranch`).
  - **Multi-argument fields:** a spec holding one is committed as JSON through the REST catalog's updates, as any
    client sends it.
- **Encryption keys** (v3's `encryption-keys`) were not in this item, and are not in M50.

## Decision (proposed)

1. **Deletion vectors written by compaction (v3 tables):**
   - **When:** where M27's rewrite would write a merged position delete file in a v2 table, in a v3 table it writes
     deletion vectors instead.
     - It writes one for each live data file that keeps rows and has deletes.
     - The vectors go as blobs of one Puffin file for the partition.
     - Its triggers are M27's: two or more delete files for a file, or delete files naming files not live.
   - **What a vector holds:** for each data file, its v2 position deletes and its existing deletion vector, together.
   - **The commit:** removes the partition's position delete files and the vectors replaced, and adds the new
     entries.
     - Each new entry has content 1, format `puffin`, `referenced_data_file`, `content_offset`,
       `content_size_in_bytes`, and `record_count` set to the vector's cardinality.
     - Its partition and spec are its data file's.
     - The rule of at most one vector a data file holds after the commit.
   - **The writers:**
     - **The roaring bitmap:** in its portable format. Each 2^16-value container is an array when it holds 4096 or
       fewer values, else a bitmap. Runs are not written (cookie 12346); Iceberg Java and PyIceberg read every
       container kind.
     - **The `deletion-vector-v1` framing:** the inverse of the reader that exists.
     - **The Puffin file:** the magic `PFA1`, the blobs, and the footer. The footer is the magic, an uncompressed JSON
       `FileMetadata`, its 4-byte length, 4 bytes of flags (0) and the magic.
       - **Each blob's metadata:** `type` `deletion-vector-v1`, `fields` `[2147483645]` (`_pos`), `snapshot-id` and
         `sequence-number` -1, `offset`, `length`, and `properties` with `referenced-data-file` and `cardinality`.
       - **The file's properties:** `created-by` set to `cosmostore <version>`.
     - Every writer is checked against its reader: a round trip for any position set, a fuzz target, and a fixture of
       Java's own bytes.
   - **Kept as is:** a partition whose vector does not read stays as it is (M28's rule).
2. **Multi-argument transforms (v3 tables):**
   - **What the catalog takes:** a partition or sort field with `source-ids`, a non-empty array of known column ids,
     in place of `source-id`. It takes them only in a v3 table: in v1 and v2 they are refused as now.
     - It stores such fields as given and returns them as stored.
     - **S3 Tables' `CreateTable`:** its metadata stays v2-shaped, `source-id` only, as S3 Tables' API defines it.
   - **Compaction** never evaluates a transform: it groups files by their entries' partition values.
     - **Partitioning:** a spec with a multi-argument field needs nothing new.
     - **Sorting:** a table whose sort order has a field it cannot evaluate (multi-argument, or a transform not known
       here) is left as it is. Its files are not merged, and the compaction status says why. Merging them unsorted
       would break the writer's promise.
3. **Lineage on branches:**
   - No new code is expected: `next-row-id` is the table's, whatever the ref.
   - The check makes it a fact:
     - Iceberg Java appends to `main` and to a branch, in turns;
     - the ids each snapshot is given never overlap;
     - Java reads each branch's rows with their `_row_id`s;
     - compaction of `main` keeps them.
   - **Replication** (ADR-0138) copies `next-row-id` with the metadata; the check reads a replica's ids too.
4. **The checks,** added to `tools/iceberg_java_check.sh` (in CI):
   - **Deletion vectors:**
     - a v2 table with position delete files is upgraded to v3;
     - Java adds a deletion vector to one of its files, so that file has both;
     - compaction here then writes vectors in their place;
     - Iceberg Java and PyIceberg read the same rows as before, each with its `_row_id`;
     - Java's `TableScan` plans each data file with at most one delete file.
   - **Multi-argument fields:**
     - a v3 table's spec and sort order with a `source-ids` field are committed by the REST update;
     - Java loads them;
     - compaction leaves the sorted table alone and says why.
     - If Iceberg Java 1.10 cannot load such a field, the check reads the stored JSON instead, and the ADR's as-built
       notes say so.
   - **Branches:** as §3.
5. **The release:** version 0.4.0. The boxes serve ZATCA's objects and hold no tables, so deploying it there is the
   owner's call. The release is the same image either way.

## Slices

1. The roaring, deletion vector and Puffin writers, with their round trips, fuzz target and Java fixture (§1's
   writers).
2. Compaction writes deletion vectors in v3 tables (§1).
3. Multi-argument fields in the catalog, and compaction's rule for sort orders it cannot evaluate (§2).
4. The Iceberg Java checks for §1 to §3, with lineage on branches (§3, §4).
5. The exit review, its fixes, and `v0.4.0`.

## For the owner to decide

- **Go with these defaults,** or change any of them:
  - vectors written where M27 would write position deletes;
  - no run containers;
  - sorted tables with a sort field compaction cannot evaluate left alone;
  - no new code for branches unless the check finds a gap;
  - encryption keys left out.

## Consequences

- **A v3 table's deletes become deletion vectors** as compaction passes, including an upgraded v2 table's old position
  deletes. Each data file then has at most one, as v3 wants.
- **The catalog takes every v3 partition and sort field the spec defines.**
- **Lineage holds across branches,** checked with Iceberg Java.
- **Still not done:** v3's `encryption-keys`.

## As built

- **Slice 1** (the writers, `src/s3/table_deletion_vectors.cee`):
  - `deletionVectorBlob`, `writePortableBitmap` and `puffinOfVectors`;
  - Java's fixtures, made by `tools/dv_java_fixture.sh` from Iceberg 1.10's own `BitmapPositionDeleteIndex` and
    `PuffinWriter` (`src/s3/dv_java_fixtures.cee`);
  - the tests (`src/s3/table_dv_writer_tests.cee`):
    - a bitmap container and an array are Java's bytes, byte for byte;
    - Java's run containers and its empty bitmaps between keys are read;
    - 400 random position sets of every container's shape round-trip;
    - the Puffin footer's blob metadata is Java's, member for member.
  - **Not Java's:** Java writes an empty bitmap for every key below the highest. cosmostore writes only the keys it
    holds, which Java reads too (the count of bitmaps is the keys written). A huge stray position then costs one bitmap,
    not 2^32 positions' worth of empty ones.
  - **Iceberg's `_pos`:** its field id is 2147483645. M28's pyroaring fixture named 2147483545, `_pos` of a position
    delete file. Readers ignore `fields`, so it changed nothing.
- **Slice 2** (compaction writes deletion vectors, `src/s3/table_delete_rewrite.cee`):
  - **Which partitions:** in a v3 table, a partition with a Parquet position delete file is read whatever its
    number of files (M27's triggers were for v2). Its vectors are read with it, and a vector alone in its partition
    is left.
  - **Which rows:** a data file with a vector that applies keeps only its vector's positions, and its Parquet
    position deletes are dropped.
    - **Why:** v3's readers apply only a file's vector, which must hold all of its deleted positions. Iceberg Java
      1.10 reads a file with both by its vector alone, as the Java check showed.
    - **So does a bin's merge:** a merged file has only its vector's rows dropped (`v3BinAppliesOnlyTheVector`).
      Before, both kinds were applied, unlike Java.
  - **The commit:**
    - the vectors go in one `compacted-deletes-<uuid>.puffin`, one ADDED entry each, at the largest sequence
      number of the files they replace;
    - the delete manifest takes v3's fields 142 to 145 when the template manifest lacks them (an upgraded table's,
      `withDeletionVectorSchema`);
    - the summary counts them as `added-dvs`, and not in `added-position-delete-files`.
  - **Where this matters:** compaction rewrites any file it can take that has deletes, applying them. So vectors are
    written only for files it leaves: those at 75 % of the target size or above, or not readable here.
  - **Tests:** `v3PositionDeletesBecomeVectors` (manifests v3's and still v2's), `v3VectorsMergedWithPositionDeletes`
    and `v3BinAppliesOnlyTheVector`.
- **Slice 3** (multi-argument fields, `src/s3/iceberg.cee`):
  - **The catalog:**
    - a create takes `source-ids` in a v3 table's spec and write order;
    - `add-spec` and `add-sort-order` take them once the table is v3, and refuse them before;
    - an empty array, or one naming a column the schema has not, is refused (`icebergMultiArgumentFields`).
  - **Compaction needed nothing.** It groups by the entries' partition values and never sorts: a merged file's
    `sort_order_id` is null. So §2's rule, a sorted table left alone, has nothing to act on.
  - **Iceberg Java 1.10 and PyIceberg 0.12 read only `source-id`.** Neither can load a table with such a field, so
    the check reads it as the REST catalog returns it (§4's fallback).
- **Slice 4** (`tools/iceberg_java_check.py`, `V3Check`'s `dvmerge-*` and `branches` phases):
  - **Vectors:**
    - a v2 table's position deletes are written by Java's own position writer, and the table upgraded;
    - Java adds a vector for a 2 MB file that already has a position delete file;
    - compaction merges the small files and makes the large one's two delete files one vector;
    - Java and PyIceberg read the same rows before and after;
    - every data file then has one delete at most, and the snapshot counts `added-dvs` 1.
  - **Branches:**
    - `main` and branch `b` are appended to in turns;
    - their rows are read by ref, and no two data files' row ids overlap: each file's first row id and rows, from
      which a reader gives each row its `_row_id`. The rows' `_row_id`s are not read by Java here, as compaction's
      merged file's are in the v3 table's check;
    - after `main`'s compaction, `b` reads as before.
    - **Not checked:** a replica's ids on a branch. Replication copies `next-row-id` with the metadata, and the
      existing replication checks read a replica's rows.
  - **Multi-argument fields:** a v3 create with `source-ids` is taken and read back as given, and a v2 one refused,
    through the REST catalog.
