# M56 exit review: keyed deletion vectors (6 Dec 2026)

**M56's exit (ADR-0177):**
- **Iceberg 1.12's keyed deletion vectors are read and applied:** each Puffin file, an `AGS1` stream of the stored
  length its entry and key state, opened with its key, its blob taken from the plaintext.
- **A v3 table with wrapped keys has its delete rewrites** write deletion vectors keyed, as 1.12 does. Still off in
  1.10-encrypted v3 tables, which Java 1.10 could not read.
- **The check:** Java 1.12's engine deletes rows of its encrypted v3 table with a deletion vector; after compaction Java
  reads the rows left, with their row ids, in CI.

## The review

An independent, read-only review of `95aea46..f1c2172` against ADR-0177, AGENTS.md and Iceberg 1.12.0's sources. It
found nothing that brings deleted rows back or deletes rows that should stay: 1 minor finding of code, 1 of evidence,
and 5 nits.

**Checked and fine:**
- **Offsets and sizes match Java 1.12:** `file_size_in_bytes` and the key's length the stored length
  (`PuffinWriter.fileSize()` is `storedLength()`), the blob's offset the plaintext's; read and written so here.
- **Bounds:** the whole file within `DELETE_FILE_MAX_BYTES`, the stream opened within it, the blob checked against the
  plaintext.
- **Failures leave things as they are:** a deletion vector `deleteFileOf` refuses blocks its partition; one whose key
  does not open fails its bin or leaves its rewrite's partition.
- **No plain deletion vector in an encrypted table,** and none keyed in a 1.10-encrypted v3 table.
- **The other readers of a delete file's range** are only the two that now read the whole file, and the summary's
  size (M1). **Sequence-number rules** unchanged. **Secrets** wiped.

| | Finding | Fixed |
|---|---|---|
| M1 | `removed-files-size` counted a keyed deletion vector at its whole Puffin file's size, once for each vector in it, where Iceberg counts its blob | Counted at its blob's length (`blobLength`). Tested: the removed size is the data files' and the two blobs' |
| M2 | Java 1.12 never reads a deletion vector written here: the check's `wrapped` table has no position delete file for a rewrite to turn into one | Kept, as evidence not a bug: the entries match 1.12's sources field by field (above), and this server's reader opens them (`rewritesWriteKeyedDeletionVectors`). A v3 table of Java's has no Parquet position deletes to rewrite, so the check would need a v2 table upgraded, with a data file compaction leaves |
| N1 | Each keyed deletion vector of one Puffin file reads and opens the file again | Kept: memory stays at about two copies; a cache by file for a bin or rewrite is noted for when it matters |
| N2 | A rewrite whose keyed deletion vector does not open leaves its partition without a status, and has no test | Kept: it leaves the partition, as any rewrite that does not read does; the merge's status covers the same file |
| N3 | The Java check did not ask that no delete file is left after compaction | It does: `delete-files` 0 |
| N4 | Two comments said v3 rewrites are never made in an encrypted table | Reworded |
| N5 | The key metadata's vector could grow and leave a copy of the key unwiped | It reserves room for all of it first |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 668 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 186 checks in the clear, 189 with `ENCRYPTED=1`.

**Accepted** (6 Dec 2026, the owner: "Yes, I accept ADR-0177 and close M56"). `v0.10.0` is tagged after CI and
published (`sha256:937c969f…`). Its deploy to the boxes is the owner's call, through the deployment repository, since
they hold no tables.
