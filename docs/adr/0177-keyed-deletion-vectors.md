# ADR-0177: keyed deletion vectors (M56)

**Status:** proposed, 5 Dec 2026. M56 is ADR-0176's item H (the owner: "H.").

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
