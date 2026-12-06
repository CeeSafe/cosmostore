# ADR-0181: Java reads a deletion vector written here (M58)

**Status:** accepted, 6 Dec 2026 (the owner: "Yes, I accept ADR-0181 and close M58"), as built below and after the
M58 exit review (`docs/m58-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with the
defaults"). M58 is ADR-0180's item K (the owner: "K.").

## Context

- **M56 (ADR-0177)** made compaction write keyed deletion vectors in a v3 table with wrapped keys, as Iceberg 1.12
  writes them. They match 1.12's sources field by field, and this server's reader opens them; **Java has not read one**
  (the M56 exit review's M2).
- **When compaction writes one** (`deleteRewritesOf`, ADR-0165 §1): only in a v3 partition that holds a Parquet
  position delete file, which it turns into deletion vectors, merged with any the partition has. A partition with
  deletion vectors alone is left as it is.
- **What Iceberg 1.12 allows** (read in its 1.12.0 sources):
  - **Encryption is for v3 tables only,** checked when a table is created (`EncryptionUtil.checkCompatibility`, from
    `TableMetadata.newTableMetadata`); not when a property is set later.
  - **A v3 table takes no new Parquet position delete file:** "Must use DVs for position deletes in V3"
    (`MergingSnapshotProducer.validateDeleteFileForVersion`).
  - So ADR-0178's sketch, a v2 table of Java's with *keyed* Parquet position deletes, cannot be made: 1.12 encrypts no
    v2 table, and 1.10's keys lack the stated length 1.12 requires.
- **What remains possible:** a table written by Java as v2, in the clear, with a Parquet position delete file; then
  upgraded to v3 and given `encryption.key-id`, both of which 1.12 allows on an existing table; then one encrypted
  commit, so that its current snapshot has wrapped keys. Compaction here then turns the old plain delete file into a
  keyed deletion vector, which Java reads. This is also how a real table reaches that state: an existing table moved
  to v3 and then encrypted.

## Decision (proposed, with defaults)

1. **The check's new table, `upgraded`,** in `tools/iceberg_java12` (WrappedCheck), all by Java 1.12:
   - **v2, in the clear,** partitioned by a column `part`, `a` and `b`:
     - partition `a`: one data file of 10 rows, and a Parquet position delete file of its rows 2 and 4;
     - partition `b`: two data files of 10 rows each, which compaction merges, so that the run has a bin.
   - **Upgraded to v3** (`format-version` 3), then **`encryption.key-id`** set to the check's KMS key `orders`.
   - **One encrypted append** to partition `b` (10 rows), through `WrappedTables` as the `wrapped` table's: its list,
     manifest and data file keyed, its snapshot naming a list key, the table's KEK wrapped by this server's KMS.
   - **Before compaction,** Java reads its rows and row ids.
2. **Compaction runs** on the table, as the check runs it for `wrapped`, and the check waits for its status.
3. **After,** Java reads the table and the check asks:
   - **its rows and row ids are those read before** (partition `a`'s rows 2 and 4 still deleted);
   - **partition `a`'s delete is now a deletion vector:** one delete file, Puffin, with `key_metadata` (Java prints
     its format and whether it is keyed), and no Parquet position delete file left;
   - **its data file in partition `a` is untouched,** and partition `b`'s are merged.
4. **No change to the server unless the check finds one.** A defect it finds is fixed here, with a unit test of its
   own, in this milestone.
5. **Release:** a version (`0.12.0`) only when the server changes; otherwise M58 closes on the check alone, the release
   staying `0.11.0`.

## Slices

1. **The check** (§1 to §3), in the clear and with `ENCRYPTED=1`, in CI.
2. **Any fix it needs** (§4).
3. **The exit review** and its fixes; a version only under §5.

## For the owner

- **Go, with these defaults?** In particular §5: no release when the server does not change.

## Consequences

- **Every kind of file maintenance writes into an encrypted table here has been read by Java:** data files, Parquet
  deletes, manifests and lists (M52 to M55), and now deletion vectors.
- **The path from an existing table to an encrypted v3 one** (upgrade, then encryption) is checked end to end.
- **Not covered:** a table whose `encryption.key-id` is set but which has no encrypted commit yet. Compaction treats
  it as plain, as Java's files in it are; Java encrypts its next commit. Not a gap: what such a run writes, rows and
  deleted positions, is already in the clear in Java's own files (the M58 exit review's N2).

## As built

- **The owner:** "go with the defaults".
- **Slice 1** (`tools/iceberg_java12` WrappedCheck's `upgraded-*`, WrappedDeletes' `positions`;
  `tools/iceberg_java_check.py`), as §1 to §3, with two changes found in building it:
  - **The table is `encupgraded`:** the 1.10 check already has an `upgraded`.
  - **Partition `a`'s data file is about 2 MB, and compaction runs at a 1 MB target,** as the plain check's `dvmerge`
    does (ADR-0165): compaction rewrites any file with deletes it can take, applying them, so at 64 MB it merged `a`'s
    file and left no delete to turn into a deletion vector.
  - **Results:** Java reads the deletion vector compaction wrote, keyed, an `AGS1` stream, partition `a`'s data file
    untouched, with the same rows and row ids. 203 checks pass in the clear (192 before), 206 with `ENCRYPTED=1` (195
    before).
- **Slice 2:** none. The check found nothing in the server to fix (§4), so no release follows (§5).
- **The exit review's fixes** (`docs/m58-exit-review.md`): no defect in the server, none important in the check.
  - **M1:** every row read has a row id (the v3 append's list gives the v2-era manifests theirs), so the row-id
    comparison is not between two sets of nulls.
  - **M2, M3:** partition `a`'s file list and the key-encryption key are asked to be there, not only equal or single.
  - **N1:** partition `b`'s merged file is asked to be keyed. **N2:** the note above says why the case not covered is
    not a gap.
  - **Kept:** N3, the table's compaction left on at 1 MB, which finds nothing more to do.
