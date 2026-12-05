# ADR-0171: deletes in engine-encrypted tables (M53)

**Status:** accepted, 5 Dec 2026 (the owner: "Ye, I accept ADR-0171 and close M53."), as built below and after the
M53 exit review (`docs/m53-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with these
defaults"), §2 revised in slice 2. M53 is ADR-0170's item F (the owner: "F.").

## Context

- **M52 (ADR-0169)** compacts a table Iceberg Java 1.10 encrypts, but only by merging:
  - a delete file with `key_metadata` is not read (`deleteFileOf`), so its partition is left as it is;
  - delete rewrites (ADR-0120) and joins (row groups copied without decoding) are off in such a table, since both
    would write in the clear.
- **What Iceberg 1.10's sources show** (`iceberg-core` 1.10.0):
  - **Parquet delete files are encrypted as data files are.** `PositionDeleteWriter` and `EqualityDeleteWriter`
    take the output's key and set it in the entry (`withEncryptionKeyMetadata`): Parquet AES_GCM_V1, the key in the
    entry's `key_metadata`, which M52 already reads.
  - **Which deletes a table has:** a v2 table has Parquet position deletes; a v3 table must use deletion vectors for
    them (`MergingSnapshotProducer.validateNewDeleteFile`). Both may have Parquet equality deletes. Encryption is
    allowed in both versions, and a v2 manifest list has `key_metadata` too.
  - **A deletion vector is written encrypted but its key is not kept.** `BaseDVFileWriter` writes its Puffin file
    through `Puffin.write(EncryptedOutputFile)`, so as an `AGS1` stream. But `createDV` sets no key metadata in the
    entry, and records the plaintext's size. Its reader opens a file without a key as plain, so Java cannot read its
    own deletion vectors in an encrypted table. Slice 1 checks this with Java's engine before anything relies on it
    (it does: see "As built").
- **What compaction has:** M52's keyed Parquet reader and sealer, row group by row group; ADR-0114's application of
  deletes in a merge; ADR-0120's rewrite of a partition's position deletes; ADR-0165's deletion vectors.

## Decision (proposed)

1. **Encrypted Parquet delete files are read.** A position or equality delete file with `key_metadata`, within
   `DELETE_FILE_MAX_BYTES`, is read whole and opened with its key (`openKeyedParquet`), then read as a plain one. A
   merge applies it as ADR-0114 applies any delete, and the merged file is written encrypted, as in M52.
   - A key that does not open, or of a length not read here (24), leaves the partition as it is, with a status.
2. **Deletion vectors in an encrypted table:**
   - **one with `key_metadata`** (none yet, but a later Java's fix would add it) is read as an `AGS1` stream with
     that key, its blob's offset and length in the plaintext, within `DELETE_FILE_MAX_BYTES`;
   - **one without** whose bytes are an `AGS1` stream, as Java 1.10 writes them, leaves its partition as it is, with
     a status that names the cause: no reader, Java's included, has its key;
   - **one without whose bytes are a plain Puffin file** is read as today.
3. **Delete rewrites run in an encrypted table** (ADR-0120): a partition's position delete files, in a v2 table, are
   rewritten as one Parquet file sealed under a new key (`sealRowGroup`), its key in its entry. In a v3 table the
   rewrite writes deletion vectors, so it stays off there until a Java writes a keyed one that Java reads; its
   status says so.
4. **Joins run in an encrypted table:** a row group is copied without decoding its pages. Each module (page
   headers, pages, dictionary, column and offset indexes) is opened with its input's key and AAD and sealed under
   the output's key, with the output's ordinals. Where a join would not run in a plain table, it does not here.
5. **Unchanged:** a table with wrapped keys (M51), the 128 MiB bound on an encrypted input, and the manifest list
   written plain.
6. **The checks:**
   - **Tests:** an encrypted position delete and an equality delete applied in a merge, compared with the same
     table in the clear; a rewrite sealed and read back; a join re-sealed whose output, decrypted, holds its
     inputs' row groups with their ordinals (not the plain join's bytes: sealing drops page CRCs and indexes, the M53
     exit review's M4 f); a key that does not open; a deletion vector without a key left with its status.
   - **The Iceberg Java check:** Java's own engine encrypts a v2 table (position and equality deletes) and a v3 one
     (equality deletes), and deletes rows. After compaction, Java reads the rows left, with their row ids in v3,
     and the table's storage holds nothing in the clear but manifest lists and metadata.
   - **Slice 1's finding** on deletion vectors is checked in CI: Java's engine writes one in an encrypted v3 table,
     and compaction leaves its partition with the status.
7. **The release:** version 0.7.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. Java's delete files pinned: `tools/enc_java_fixture` writes an encrypted position delete, an equality delete and
   a deletion vector as Java's engine writes them, and checks whether Java reads each back. Their bytes become
   fixtures; this ADR is revised if Java's behaviour differs from §2.
2. Encrypted delete files read and applied in merges (§1, §2), with their statuses.
3. Delete rewrites sealed (§3).
4. Joins re-sealed (§4).
5. The Iceberg Java check (§6).
6. The exit review, its fixes, and `v0.7.0`.

## For the owner to decide

- **Deletion vectors without a key** (§2): leave their partitions with a status (the default), or report it to
  Iceberg as a bug in its 1.10 writer as well. Reading them without a key is not possible, since the key exists
  only in the writer's memory.
- **Joins** (§4): in M53 (the default), or left for later, as they are only faster, not needed.
- Or go with these defaults.

## Consequences

- **A v2 table its engine encrypts** is compacted here as a plain one is: deletes applied, position deletes
  rewritten, row groups joined.
- **A v3 one** has its equality deletes applied; its deletion vectors wait for a Java that keeps their keys.
- **Still not done:** KMS-wrapped keys (ADR-0170's G).

## Revision, taken in slice 2 (5 Dec 2026)

- **§2, a deletion vector with `key_metadata`: not read, its partition left.** No writer makes one yet, Java 1.10's
  included (slice 1). So how one would state its size (the stream's stored length, or its plaintext's as Java states
  a key-less one) and where its blob lies cannot be checked against anything. Reading one on a guess could apply
  the wrong positions. Its partition is left as it is until a writer makes one, which a later milestone checks.
- **The status of a run that leaves a partition for a deletion vector that does not read,** in a table its engine
  encrypts, is `Successful` with `VECTORS_WITHOUT_KEYS` as its `failureMessage`: the run did what it could, and the
  message says why the rest was left.

## As built

- **Slice 1** (`tools/enc_java_fixture/org/apache/iceberg/data/EncDeleteProbe.java`, run by
  `tools/enc_java_fixture.sh`; `src/s3/enc_java_delete_fixtures.cee`): Iceberg Java 1.10's engine writes delete
  files in tables it encrypts (an in-memory catalog's, wrapped as the Java check wraps its own,
  `EngineEncryptedTables`), through its own writer factories (`GenericFileWriterFactory`, `BaseDVFileWriter`), and
  reads them back. Its findings, kept at the head of the fixtures file:
  - **v2:** the position and the equality delete files are Parquet AES_GCM_V1 (`PARE`), each with a 36-byte
    `key_metadata`, their `file_size_in_bytes` their stored size. §1 holds.
  - **Iceberg's generic reader cannot read them.** `IcebergGenerics` opens a delete file by its path alone
    (`GenericDeleteFilter.getInputFile`), so without its key: "Trying to read file with encrypted footer. No keys
    available". Spark's readers open every file a task names with its key (`BaseReader`'s `bulkDecrypt` over
    `referencedFiles`), so they do. Read that way (a delete filter that opens each delete file with its key), Java
    reads the six rows left of ten: position deletes 1 and 3, equality deletes 105 and 107. Slice 5's Java check
    reads as Spark does.
  - **v3:** the deletion vector is an `AGS1` stream of 458 bytes, its entry without `key_metadata` and its
    `file_size_in_bytes` 422 (the Puffin plaintext's). Java does not read the table back, with its key or without
    ("Invalid bitmap data length"). §2 holds: no reader has the key, which was only in the writer's memory.
  - **Here already:** such a deletion vector's stated size is not its stored one, so `deleteFileOf` does not read it
    and its partition is left as it is. Slice 2 gives that its status.
  - **Tests** (`src/s3/table_deletes_encrypted_tests.cee`): Java's encrypted position deletes and equality deletes
    open with their entries' keys and read as plain ones (not without their keys, nor under another file's); the data
    file they name opens with its own; the deletion vector is an `AGS1` stream, not a Puffin file.
- **Slice 2** (`deleteFileOf`, `mergeBin`; `src/s3/table_compaction_encrypted.cee`): encrypted Parquet delete files
  read and applied in merges.
  - **Which:** a position or equality delete file whose entry has `key_metadata` with a key of 16 or 32 bytes. Its
    stored size must be its stated one, and it is at most `DELETE_FILE_MAX_BYTES`, as a plain one. A key of 24
    bytes, or `key_metadata` that does not parse, leaves its partition as it is.
  - **Reading:** it is read whole, as a plain Parquet delete file already is, then opened with its key
    (`openKeyedParquet`). One that does not open leaves its bin, so its partition's files are not merged without
    it.
  - **Deletion vectors:** one with `key_metadata` is not read (the revision above). In a table its engine
    encrypts, a deletion vector without one that does not read leaves its partition, and the run's status, still
    `Successful`, says why (`VECTORS_WITHOUT_KEYS`).
  - **Tests:**
    - The compaction fixture's table, encrypted, its position and equality delete files sealed under keys of
      their own: compacted, the merged file decrypts to the one the same table in the clear is compacted into,
      with the same live files.
    - Its delete files under another key than their entries', and its position delete file replaced by Java's
      deletion vector (slice 1's bytes, its stated size 422): the partition is left as it is, and for the
      deletion vector the status says why.
- **Slice 3** (`src/s3/table_delete_rewrite.cee`): position deletes rewritten in a v2 table its engine encrypts.
  - **Reading:** each keyed delete file opened with its key, as in a merge.
  - **Writing:** the rewritten file is sealed under a new key of the table's length, row group by row group
    (`flushGroup` with the rewrite's sealer, so each group's ordinal is stored, in the clear too) and with an
    encrypted footer. Its entry, copied from the first file it replaces, takes the new key in place of that
    file's.
  - **v3:** rewrites are not made in such a table, as they would write deletion vectors. No status is written for
    that: nothing is left undone that changes what a reader reads.
  - **Test:** the delete rewrite's table (ADR-0120), its data and delete files encrypted: the rewritten file is
    `PARE`, its 16-byte key in its entry, and it decrypts to the file the same table in the clear is rewritten
    into (c's positions 0 and 2).
- **Slice 4** (`joinSealed`, `prepareBin`, planning): joins in a table its engine encrypts.
  - **When:** as in a plain table: a bin of files whose pages do not read here (planned so), or whose merge fails
    (the async runner's fallback). Not in a v3 table, nor with a delete applying, as before. An encrypted file
    whose pages do not read is now planned to be joined; M52 left it out.
  - **How:** each input is read whole (at most `ENCRYPTED_INPUT_MAX_BYTES`, plain ones too) and opened with its key.
    Each of its row groups is sealed at its place in the joined file under the bin's new key (`sealRowGroup`, as
    `encryptParquet` seals a whole file): every page header and page a module with the joined file's ordinals,
    without decoding a page. The footer is the first input's with every group, sealed. Page indexes and bloom
    filters are dropped, as when any file is sealed here.
  - **Test** (`compactionJoinsEncryptedFiles`, through the async runner): the join fallback's table encrypted
    under 16- and 32-byte keys, its second file with a page that does not read. It is joined into one `PARE` file
    under a new key; decrypted, two row groups of 46 rows, their ordinals 0 and 1, the first group's values
    FLAT_IDS's.
- **Slice 5** (`V3Check.java`'s `engdel` phases, `org/apache/iceberg/data/EncryptedDeletes.java`,
  `tools/iceberg_java_check.py`): the Iceberg Java check, Java's engine writing deletes in tables it encrypts
  through the REST catalog (`EngineEncryptedTables`), with its own writer factories.
  - **Reading as Spark does:** a delete filter that opens each delete file with its key (slice 1: Iceberg's generic
    reader cannot).
  - **`engdel2` (v2):** three files of 10 rows, then two position delete files (rows 1 and 3 of the first file, row
    2 of the second) and an equality delete file (id 200005), each its own commit. Java reads the 26 rows left.
    After compaction: one data file, Java reads the same 26 rows, the snapshot a replace, and every data file, delete
    file and manifest left is encrypted, with its key in its entry.
  - **`engdel3` (v3):** the same three files and an equality delete file (ids 5 and 100007). After compaction, one
    file, the same 28 rows, each with the row id it had.
  - **`engdv` (v3):** a deletion vector of the first file's rows 2 and 4, as Java writes it: no key, and Java does
    not read its own table. Compaction succeeds and leaves the table as it is, its status naming the deletion
    vectors.
  - **In every table:** nothing in the warehouse but data and delete files, manifests, manifest lists and metadata
    (and `engdv`'s Puffin file), and nothing in the clear but the manifest lists and metadata.
  - **Not in the Java check:** a rewrite (slice 3) leaves a rewritten file only when a live data file is not
    compacted in the same run, which Java's three small files do not give; the unit test covers it.
  - **Results:** 150 checks pass in the clear (123 before), and 153 with `ENCRYPTED=1` (126 before).
- **The exit review's fixes** (`docs/m53-exit-review.md`):
  - **M1, statuses for delete keys:** a delete file whose key is not read here (24 bytes, or `key_metadata` that does
    not parse) or does not open it leaves its partition with `DELETE_KEYS_NOT_READ` in the run's status.
  - **M2, the deletion-vector status told by its bytes:** only a key-less Puffin entry whose stored size is not its
    stated one and whose object begins `AGS1` sets `VECTORS_WITHOUT_KEYS`.
  - **M3:** in such a table, a file whose pages do not read (to be joined, read whole) is planned only up to
    `ENCRYPTED_INPUT_MAX_BYTES`, plain or not.
  - **N1, N2:** the Java check's delete-key check holds only of delete files there are; a sealed join's
    `column_sizes` are left out.
  - **Tests:** a keyed delete with a broken page (neither merged nor joined), a join of an encrypted file and a plain
    one, a 24-byte delete key, and the key-less deletion vector with its blob's entry fields.
  - Version 0.7.0.
