# ADR-0177: keyed deletion vectors (M56)

**Status:** accepted, 6 Dec 2026 (the owner: "Yes, I accept ADR-0177 and close M56"), as built below and after the
M56 exit review (`docs/m56-exit-review.md`). Proposed on 5 Dec 2026; its defaults taken by the owner ("go with the
defaults"). M56 is ADR-0176's item H (the owner: "H.").

## Context

- **ADR-0171** (M53) applies a table's encrypted Parquet deletes in merges, but leaves a partition with a deletion
  vector that has a key: no writer made one then, so how its size and blob would be stated could not be checked
  (its revision of §2). Java 1.10's deletion vectors in an encrypted table keep no key at all, and stay unread.
- **Iceberg 1.12 writes them with keys** (read from its sources):
  - `BaseDVFileWriter` writes its Puffin file through `Puffin.write(outputFile.encryptingOutputFile())`: an `AGS1`
    stream under the file's own key.
  - **`file_size_in_bytes` is the stored length:** `PuffinWriter.fileSize()` is now the stream's `storedLength()`
    (1.10's was the plaintext's).
  - **The entry's `key_metadata`** is the file's key with that length (`copyWithLength(size)`), as every 1.12 key
    states its file's (ADR-0173).
  - **The blob's `content_offset` and `content_size_in_bytes`** are its place in the Puffin plaintext, as the writer
    counts it before sealing.
  - **Java reads it** by opening the file as an `AesGcmInputFile` of that stored length and reading the blob from the
    plaintext (`BaseDeleteLoader.readDV`).
  - A v3 table must use deletion vectors for its position deletes, so this is how 1.12 deletes rows of an encrypted v3
    table.
- **What there is:** M53's reading and rewriting of deletion vectors (ADR-0122, ADR-0165), M52's `AGS1` streams,
  M54's 1.12 check module, and the statuses of partitions left.

## Decision (proposed)

1. **A keyed deletion vector is read and applied** (§2 of ADR-0171, revised again).
   - **Which:** a Puffin delete entry with `key_metadata` of a key read here (16 or 32 bytes), its stored size its
     `file_size_in_bytes` and, when its key states one, its key's length; the whole file at most
     `DELETE_FILE_MAX_BYTES`.
   - **How:** read whole, opened as an `AGS1` stream with its key, the blob taken from the plaintext at its offset and
     length, and read as any deletion vector (`readDeletionVector`). One that does not open leaves its bin, as a
     keyed Parquet delete does (ADR-0171 §1).
   - **Unchanged:** a deletion vector without a key whose bytes are a stream (Java 1.10's) still leaves its
     partition, with `VECTORS_WITHOUT_KEYS`.
2. **A v3 table's delete rewrites run in a table with wrapped keys** (Iceberg 1.12's), writing their deletion vectors
   as 1.12 does: one Puffin file sealed as an `AGS1` stream under a new key of the table's length; each entry's
   `file_size_in_bytes` the stored length, its `key_metadata` that key stating it, its blob's offset and length in the
   plaintext. In a 1.10-encrypted v3 table they stay off: Java 1.10 cannot read a keyed deletion vector.
3. **Unchanged:** everything else of M52 to M55.
4. **The checks:**
   - **Fixtures:** Iceberg 1.12's engine writes a deletion vector in a table it encrypts (`tools/wrapped_java_fixture`),
     with its key; tests open it and read its positions.
   - **Tests:** a wrapped v3 table with keyed deletion vectors compacted, the merged file decrypting to the one the
     same table in the clear is compacted into; a rewrite's keyed deletion vectors opened again here and read; a key
     that does not open leaving its bin.
   - **The Iceberg 1.12 Java check:** Java's engine deletes rows of the `wrapped` table with a deletion vector, as a v3
     table must; compaction applies it, and Java reads the rows left, with their row ids.
5. **The release:** version 0.10.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. 1.12's keyed deletion vector pinned: the fixture and its tests.
2. Reading and applying them in merges (§1).
3. Rewrites written keyed in tables with wrapped keys (§2).
4. The Iceberg 1.12 Java check (§4).
5. The exit review, its fixes, and `v0.10.0`.

## For the owner to decide

- **Rewrites** (§2): written keyed in 1.12's tables (the default), or left off as now, deletion vectors then only
  read and applied.
- Or go with these defaults.

## Consequences

- **Compaction takes every table Iceberg 1.10 or 1.12 encrypts,** but for 1.10's key-less deletion vectors, which no
  reader can open.

## As built

- **Slice 1** (`tools/wrapped_java_fixture`, `src/s3/wrapped_java_fixtures.cee`): Java 1.12's engine writes a deletion
  vector of the fixture table's rows 1 and 3. Its `file_size_in_bytes` (445) is its stored size and its key's length;
  its blob is at 4, of 44 bytes, in the plaintext. Iceberg's generic reader does not read the table after (it opens a
  delete file without its key, ADR-0171). **Test:** the file opens with its key and its blob deletes rows 1 and 3; not
  under another key.
- **Slice 2** (`deleteFileOf`, `mergeBin`, `keyedVectorBlob`): a keyed deletion vector is read whole, its stored size
  its entry's and its key's length, within `DELETE_FILE_MAX_BYTES`; its blob is taken from its plaintext at the
  entry's offset (`DeleteFile.blobAt`, `blobLength`) and applied as any. One that does not open fails its bin, with
  `DELETE_KEYS_NOT_READ`. **Test:** the v3 fixture's deletion vectors sealed as 1.12 seals them: compaction applies them
  as the plain table's (a's rows 0, 3, 5 and b's 1 dropped, the rest keeping their row ids) into one encrypted file;
  under another key, the partition is left with its status.
- **Slice 3** (`table_delete_rewrite.cee`, `vectorEntry`): in a v3 table with wrapped keys, delete rewrites run; a
  keyed deletion vector is read from its opened file, and the rewrite's Puffin file is sealed under its key, each
  entry's `key_metadata` that key stating the stored length (its `file_size_in_bytes` too), the blobs' places the
  plaintext's. Still off in 1.10-encrypted v3 tables. **Test:** M27's rewrite table made v3, encrypted and wrapped:
  c's position deletes become one keyed deletion vector that opens here and names c's rows 0 and 2.
- **Slice 4** (`WrappedCheck`, `WrappedDeletes.vector`, `tools/iceberg_java_check.py`): Java 1.12's engine also
  deletes the `wrapped` table's first file's rows 2 and 4 with a deletion vector, its key in its entry. Compaction
  applies it; Java reads the 26 rows left with their row ids, through the new keys. The check counts Puffin files apart
  and requires each an `AGS1` stream. **Results:** 186 checks pass in the clear (184 before), 189 with `ENCRYPTED=1`.
- **The exit review's fixes** (`docs/m56-exit-review.md`): `removed-files-size` counts a keyed deletion vector at its
  blob's length, as Iceberg does (M1, tested); the Java check asks that no delete file is left (N3); comments (N4); the
  key metadata's vector reserved so no copy of a key is left (N5). **Kept:** Java reading a deletion vector written
  here (M2: no rewrite arises in the check's table; the format matches 1.12's sources and this server's reader); one
  Puffin file opened once per vector (N1); a rewrite's unopened deletion vector leaving its partition without a status
  (N2). Version 0.10.0.
