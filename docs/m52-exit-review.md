# M52 exit review: compacting tables their engine encrypts (5 Dec 2026)

**M52's exit (ADR-0169):**
- **A table Iceberg Java 1.10 encrypts is compacted here.** Its manifests are AES-GCM streams (`AGS1`), its data files
  Parquet AES_GCM_V1, and each file's key is in the entry that names it (`key_metadata`). Compaction reads them with
  those keys, merges, and writes the merged file and every manifest it writes encrypted, each under a new key.
- **Keys of 16 and 32 bytes** (Iceberg's default and AES-256). The 16-byte ones need lib/std's `Aes128Gcm`, which
  CeeSafe 0.95.50 added (ADR 0305, G47).
- **Unchanged:** a table with wrapped keys (`encryption-keys`, a snapshot `key-id`) is left as M51 leaves it.
- **The check:** Iceberg Java's own engine (`StandardEncryptionManager`, `EncryptingFileIO`) writes such tables
  through the REST catalog. After compaction, Java reads the same rows and row ids, in CI.

## The review

An independent, read-only review of `fbdb516~1..dc8d7fd`. It checked against ADR-0169, AGENTS.md, and Iceberg 1.10's
and parquet-java 1.16's own sources. It found 1 important bug, 4 minor findings and 4 nits.

**Checked and fine:**
- **`AGS1`:** the block size and header, the block AAD (prefix + LE32 index), the empty stream, and no trailing empty
  block.
- **`StandardKeyMetadata`:** read and written.
- **Every module AAD:**
  - the footer's;
  - the ordinals, LE16;
  - the page ordinal, which counts data pages only;
  - the dictionary header's AAD, chosen as Java chooses it, for cosmostore's own files too.
- **v2 pages:** their levels plain, their `compressed_page_size` as Java counts it.
- **Untrusted lengths:** each bounded.
- **`file_size_in_bytes`:** the encrypted length.
- **No path writes in the clear:** all three manifest writes, no joins, no delete rewrites, the cluster leader's
  steps, and a template's `key_metadata` replaced.
- **Keys and nonces:** fresh for every file and manifest.
- **The M51 guard** runs first.
- **Row lineage** is kept.
- **The project's rules:** I/O and blocking work as they require.

| | Finding | Fixed |
|---|---|---|
| I1 | A merged encrypted file stored no row group ordinal. parquet-java takes a group's ordinal only from its footer and reads a group without one as 0, so every group after the first would fail its tag checks in Java and Spark. cosmostore's reader took the group's place instead, and the Java check's merged file had one group, so neither saw it | `sealRowGroup` stores each group's ordinal; plain merges store theirs too, as parquet-java's writer does. The reader takes a missing ordinal as 0, as Java does. Test: `encryptedParquetStoresOrdinals`. The Java check's `engenc` table now has 3 files of 40,000 rows and 1 MB row groups, and parquet-java counts several groups in the merged file |
| M1 | Keys were wiped only inside `FileKey`. Every `key_metadata` copy compaction held (inputs, bins, outputs, sealed manifests) was a plain vector, and `newFileKey` dropped a filled key unwiped when its second random fill failed | Every such copy is `SecretBytes`, wiped on drop; `newFileKey` holds its key in a `FileKey` from the start. **Kept:** the keys inside the manifests compaction reads stay in their decoded records, as every other manifest field does |
| M2 | A keyed manifest's stored length was not compared with its `manifest_length`, and `AGS1` cannot tell a stream cut at a block's end | A keyed manifest must be exactly its stated length (Java opens it by that length), or the run fails as for a manifest that does not read |
| M3 | Test gaps: several row groups, a bin of one plain file and one encrypted, a partition with a keyed delete file, 32-byte keys written and read by Java | Tests: the end-to-end compaction test runs a mixed bin too, and `compactionLeavesPartitionsOfKeyedDeletes`. The Java check adds `engenc32` (32-byte keys) and the row groups of I1. (A file whose `key_metadata` does not open was already tested: `compactionLeavesFilesWithKeyMetadata`) |
| M4 | The Java check looked at the first 4 bytes of `.parquet` and `.avro` objects only | It also requires that the table's warehouse holds nothing but data files, manifests, manifest lists and metadata |
| N1 | A manifest under a 24-byte key failed the run as "manifests could not be read" | It says the key length is not written here (`ENGINE_KEY_LENGTH`) |
| N2 | `keyLengthWritten` made a key to answer | It checks the length: 16 or 32 |
| N3 | An encrypted input is read and decrypted whole twice, at planning and in the merge: about 2 × 128 MiB at most for each | Kept, and noted in ADR-0169 |
| N4 | A table with `encryption.key-id` set, but whose files have no keys yet, gets plain output | Kept: whether a table is encrypted is decided by its files. An engine that does not wire encryption (Iceberg's REST catalog in 1.10 does not) could not read encrypted output, and a table whose engine does encrypt has keys in its entries from its first write |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 644 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 123 checks in the clear, 126 with `ENCRYPTED=1`.
  - `engenc`: three files of 40,000 rows under 16-byte keys are merged into one file of several row groups. Java
    reads every row with its row id.
  - `engenc32`: the same under 32-byte keys.

**Accepted** (5 Dec 2026, the owner: "Yes, I accept ADR-0169 and close M52."). `v0.6.0` is tagged after CI. Its
deploy to the boxes is the owner's call, through the deployment repository, since they hold no tables.
