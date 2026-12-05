# ADR-0169: compacting engine-encrypted tables (M52)

**Status:** accepted, 5 Dec 2026 (the owner: "Yes, I accept ADR-0169 and close M52."), as built below and after
the M52 exit review (`docs/m52-exit-review.md`). Proposed 4 Dec 2026; its defaults taken by the owner ("go with these
defaults"). M52 is ADR-0168's item E (the owner: "E.").

## Context

- **What M51 left** (ADR-0167): the catalog keeps a v3 table's own encryption keys, and every maintenance job leaves
  a table its engine encrypts. Such a table is never compacted, and its small files and deletes grow.
- **How Iceberg Java 1.10 encrypts a table** (read for this ADR in its jars; the details are slice 1's to pin down):
  - **The table's key:**
    - its master key lives in a KMS and is named by the table property `encryption.key-id`;
    - the engine reaches the KMS through a `KeyManagementClient`. Iceberg's own is `AwsKeyManagementClient`, AWS KMS's
      `Encrypt`, `Decrypt` and `GenerateDataKey`.
  - **The key hierarchy** (`StandardEncryptionManager`):
    - key-encryption keys are wrapped by the KMS and kept in the metadata's `encryption-keys`;
    - each file's own key is in its `key_metadata` (`StandardKeyMetadata`, an Avro record of the key, an AAD prefix
      and, for streams, the file's length).
    - **Manifest lists:** their key metadata is wrapped by a key-encryption key and kept in `encryption-keys` too,
      with `encrypted-by-id`. The snapshot names it by `key-id`.
  - **Manifests and manifest lists:** AES-GCM streams (`AGS1`: a header, then blocks each sealed with its own nonce and
    tag).
  - **Data and delete files:** Parquet's own modular encryption (`FileEncryptionProperties`, AES_GCM_V1). Its footer
    is encrypted (`PARE`), each module sealed with an AAD of the file's prefix, the module's kind and its ordinals.
  - **Its REST catalog does not wire this.** In 1.10 only the Hive catalog builds the encryption manager. An engine on
    a REST catalog wires it itself: an `EncryptingFileIO` with `StandardEncryptionManager`, its metadata committed
    through the REST client. The check does exactly that.
- **What cosmostore has:**
  - lib/std's `Aes256Gcm` (CeeSafe ADR 0135), and `--kms-key-file` keys for SSE-KMS (ADR-0126);
  - Parquet's reader and writer (ADR-0112 to ADR-0116), the Avro reader and writer, and compaction.
  - It has no KMS API. A table's engine and compaction must reach the same master key, and the KMS keys this server
    holds are the ones it can reach.

## Decision (proposed)

1. **cosmostore serves the part of AWS KMS's API that Iceberg's `AwsKeyManagementClient` uses,** over the keys of
   `--kms-key-file`.
   - **The operations:** `Encrypt`, `Decrypt` and `GenerateDataKey`, in KMS's JSON 1.1 protocol (`X-Amz-Target:
     TrentService.<op>`), signed for service `kms`.
   - **Who may call:** any key of the server's credentials, as for SSE-KMS (ADR-0126).
   - **A key's name:** its ARN, as SSE-KMS names it (`arn:aws:kms:<region>:000000000000:key/<name>`), or the bare
     name.
   - **A ciphertext blob is cosmostore's own:** a version byte, the key's name, a nonce, and the AES-256-GCM
     ciphertext and tag, with the encryption context as its AAD. It is opaque to clients, as KMS's is.
   - **Where:** at the S3 port's root, told apart by `X-Amz-Target`, as one endpoint serves S3, S3 Tables and STS
     today. An engine sets `kms.endpoint` (or `client.kms.endpoint`) to it.
2. **Compaction reads an engine-encrypted table whose master key this server holds.**
   - **Which tables:** the table's `encryption.key-id` names a key of `--kms-key-file`. Any other is left as M51 leaves
     it, and its status says the key is not held here.
   - **The key hierarchy:** unwrapped as `StandardEncryptionManager` does; slice 1 pins its formats against Java's own
     bytes.
   - **The readers:**
     - `AGS1` streams, for manifest lists and manifests;
     - Parquet's AES_GCM_V1 modular encryption, for data and delete files: the footer, the column chunks' metadata,
       and each page and page header decrypted before the existing readers see them.
     - AES_GCM_CTR_V1 (pages in CTR) is refused, leaving the table as it is; Iceberg writes AES_GCM_V1.
3. **Compaction writes what it adds encrypted, as the engine would.**
   - **Each merged data file:** Parquet AES_GCM_V1 with a new data key and AAD prefix from the KMS key. Its
     `key_metadata` is a `StandardKeyMetadata`.
   - **The new manifests and manifest list:** `AGS1` streams under new keys.
   - **The commit:** the list's key metadata wrapped and kept in `encryption-keys`, and the snapshot's `key-id`
     naming it, as Java's own commits do.
   - **Nothing it writes is in the clear.** A step that cannot encrypt leaves the table as it is.
4. **Scope:**
   - **This milestone:** compaction only.
   - **Unchanged:** snapshot management, unreferenced file removal and replication still leave an engine-encrypted
     table. They could read it now, but each is its own change.
   - **Not taken:** equality deletes in an encrypted table leave its partition as it is.
5. **The checks:**
   - **Unit tests:**
     - the KMS operations, round trip and refusals;
     - `AGS1` and Parquet modular encryption against Java's own bytes as fixtures, read and written.
   - **Iceberg Java** (`iceberg_java_check.sh`, in CI):
     - an engine wired as above, its `AwsKeyManagementClient` pointed at this server's KMS;
     - it makes an encrypted v3 table and appends small files, with a deletion vector;
     - compaction here merges them;
     - Java reads the same rows back, with their `_row_id`s;
     - every file compaction wrote is encrypted: no Parquet `PAR1` footer and no plain Avro, and none reads without
       the key.
6. **The release:** version 0.6.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. Java's formats pinned:
   - `StandardKeyMetadata`, the key hierarchy, `AGS1`, and a Parquet AES_GCM_V1 file;
   - fixtures made by Iceberg Java;
   - readers for `AGS1` and `StandardKeyMetadata`.
2. The KMS API (§1), with its tests and the AWS SDK's own client in a smoke.
3. Parquet modular encryption read (§2), against Java's fixture.
4. Compaction of an encrypted table, read side: the hierarchy unwrapped, manifests and files read, and the plan made.
5. The write side (§3): Parquet AES_GCM_V1 and `AGS1` written, the keys and the commit.
6. The Iceberg Java check (§5).
7. The exit review, its fixes, and `v0.6.0`.

## For the owner to decide

- **Go with these defaults,** or change any of them:
  - cosmostore as the KMS, over its own `--kms-key-file` keys;
  - AES_GCM_V1 only;
  - compaction only, the other jobs as M51 left them;
  - version 0.6.0.
- **It is larger than recent milestones,** seven slices. Two new codecs (`AGS1`, Parquet's modular encryption) and a
  KMS API are new surface. The KMS's key material is the same file SSE-KMS already uses.

## Consequences

- **An engine-encrypted table is compacted here,** when its engine uses this server's KMS: its files stay encrypted,
  and the engine reads them.
- **cosmostore gains a small KMS endpoint,** which any engine can use with Iceberg's own AWS client.
- **Not done:**
  - the other maintenance jobs on such tables;
  - AES_GCM_CTR_V1;
  - a KMS other than this server's.

## Revision, taken (4 Dec 2026, from slice 1's reading of Iceberg 1.10's sources; the owner: "Drop the KMS")

- **Iceberg Java 1.10 never calls its KMS when writing or reading a table.**
  - `StandardEncryptionManager.wrapKey` and `unwrapKey` are called from nowhere in Iceberg core.
  - `SnapshotProducer` writes the manifest list with the plain `FileIO`, and each snapshot's `key-id` is null.
- **How a table Java 1.10 encrypts holds its keys:**
  - each manifest is an `AGS1` stream, its own key and AAD prefix (`StandardKeyMetadata`) in its manifest list
    entry's `key_metadata`, unwrapped;
  - each data or delete file is Parquet AES_GCM_V1, its key and AAD prefix in its manifest entry's `key_metadata`;
  - the manifest list itself is plain Avro.
  - So whoever reads the manifest list has every key. The table property `encryption.key-id` names a KMS key that
    1.10 does not use.
- **So §1, cosmostore serving a KMS, is not needed to compact what an engine writes today.** It would add a network
  API and key material to no use.
  - A KMS matters only for a later Iceberg that wraps the manifest list's key (a snapshot's `key-id`,
    `encryption-keys`). That is M51's case, which stays left alone.
- **The revision (the owner's choice):**
  - drop §1;
  - compaction reads and writes Iceberg 1.10's scheme: `AGS1` manifests, Parquet AES_GCM_V1 files, and keys in
    `key_metadata`;
  - a table with `encryption-keys` or a snapshot `key-id` stays as M51 leaves it.
  - **The slices** become:
    1. formats pinned with Java fixtures;
    2. `AGS1` read and write;
    3. Parquet's modular encryption read;
    4. its write;
    5. compaction;
    6. the Iceberg Java check;
    7. the review and `v0.6.0`.

## As built

- **Slice 1** (`src/s3/table_encryption.cee`):
  - **Java's formats, as read in its 1.10 sources:**
    - `StandardKeyMetadata`: version 1, then Avro: the key, and a union of null and bytes for the AAD prefix;
    - `AGS1`: an 8-byte header (the magic, then the block size of 1 MiB, little-endian), then blocks each of a
      12-byte nonce, the ciphertext and a 16-byte tag. A block's AAD is the prefix, then the block's index as 4
      bytes little-endian. An empty stream is one empty block, and a stream ends after a full block without an
      empty one.
    - **Keys:** 16 bytes by default (`encryption.data-key-length`), with a 16-byte AAD prefix.
  - **Code:** `parseKeyMetadata`, `keyMetadataOf`, `newFileKey`, `openGcmStream` and `sealGcmStream`, with AES-256
    for now. 16-byte keys wait for CeeSafe's `Aes128Gcm` (ADR 0305, G47).
  - **Fixtures:** made by Iceberg Java 1.10 (`tools/enc_java_fixture.sh`, `src/s3/enc_java_fixtures.cee`):
    - key metadata, and `AGS1` streams under 16- and 32-byte keys;
    - Parquet AES_GCM_V1 files of five rows, for slice 3.
  - **Tests** (`src/s3/table_encryption_tests.cee`):
    - Java's key metadata read, and written back byte for byte;
    - Java's streams opened, and every changed byte, cut, wrong key or prefix refused;
    - streams of 0 bytes to 3.5 blocks round-trip, and reordered blocks are refused.
- **Slice 3** (`src/s3/parquet_encryption.cee`): Parquet's modular encryption read, as parquet-java 1.16 writes it.
  - **`decryptParquet`** makes an encrypted file (`PARE`, AES_GCM_V1, encrypted footer, columns under the footer's
    key) back into the plain Parquet file it holds:
    - the same footer and pages, decrypted;
    - each chunk's offsets moved to where its pages now are;
    - page CRCs dropped (they are of the encrypted pages), and so are page indexes and bloom filters.
    - The existing readers then take the result as any other file.
  - **Each module's AAD:** the file's (the key's AAD prefix, then `aad_file_unique`), then the module's kind, its row
    group's and column's ordinals, and a data page's ordinal. Every one is checked against Java's bytes.
  - **Refused:** AES_GCM_CTR_V1, a column under its own key, a plain footer, and a stored AAD prefix that is not the
    key's.
  - **Found in Java's files:**
    - a decrypted footer or page header is its Thrift struct followed by zeros, which parquet-java's reader ignores;
      so does this one;
    - a v2 page's levels are plain and outside every module, so nothing seals them. A changed level byte is read as
      changed, by parquet-java and here alike. That is the format's own limit.
  - **Fixtures:** Iceberg's five-row file, and parquet-java's own file of v2 pages with a dictionary, nulls, and three
    row groups of three pages a chunk.
    - Java's rows are read back from both.
    - Every changed byte is refused or changes nothing read. The exceptions are exactly the 18 unsealed level bytes.
    - The wrong key, the wrong prefix and every cut are refused.
  - **`FileCipher`** wraps the cipher, so that AES-128 is one change once CeeSafe 0.95.49 is in.
- **Slice 4** (`src/s3/parquet_encryption.cee`, writing): Parquet's modular encryption written as parquet-java writes
  it for Iceberg (`FileEncryptionProperties.builder(key).withAADPrefix(prefix).withoutAADPrefixStorage()`).
  - **The file:** AES_GCM_V1 with the footer encrypted. Every column is under the footer's key
    (ENCRYPTION_WITH_FOOTER_KEY). The AAD prefix is not stored but supplied by the reader, from `key_metadata`.
    `aad_file_unique` is 8 random bytes.
  - **Row group by row group,** as compaction writes: `sealRowGroup` takes a group's plain pages and makes each page
    header and page a module, with the AADs the reader checks. A v2 page's levels stay plain, as Java leaves them.
    Page CRCs are dropped, and a group's stored ordinal must be its place.
  - **`sealedParquetTail`** writes the crypto metadata, the footer as a module, and `PARE`.
  - **`encryptParquet`** seals a whole plain file this way.
  - **cosmostore's own writer** writes a dictionary only when every data page of its chunk uses it, and then lists
    RLE_DICTIONARY. parquet-java decides whether a chunk has a dictionary page from those encodings (or from its
    encoding stats), and so its reader looks for the right first header.
  - **Tests:** Java's two files, decrypted, sealed here, and decrypted again give the same plain file byte for byte.
    Each sealing is new, and another key does not read it. Java's reader reads what this writes in slice 6's check.
- **Slice 5** (`src/s3/table_compaction_encrypted.cee`, and compaction's plan, bins and commit): compaction of a
  table its engine encrypts as Iceberg 1.10 does.
  - **Which tables:** any whose manifest list or live entries hold `key_metadata`. A table with `encryption-keys` or
    a snapshot `key-id` is still left as M51 leaves it.
  - **The key length:** new keys take the table's `encryption.data-key-length` (16 by default). A length not written
    here leaves the table as it is, and its status says so. Until CeeSafe 0.95.50 is in, that is 16 (G47).
  - **Reading:**
    - a manifest whose list entry has a key is opened as an `AGS1` stream;
    - an encrypted data file of at most 128 MiB (`ENCRYPTED_INPUT_MAX_BYTES`) is read whole and decrypted: at
      planning for its footer, and again in the merge for its row groups;
    - such a file is only merged, never joined, and only when its pages all read here.
  - **Writing:**
    - each merged file is written encrypted under a new key, row group by row group (`sealRowGroup`), its key in its
      entry's `key_metadata`;
    - every manifest the run writes is an `AGS1` stream under a new key, its key in its list entry and its
      `manifest_length` the stream's stored length, as Iceberg Java's writer states it (`storedLength`) and its
      reader opens it by. Slice 5 first wrote the plaintext's length, from a misreading of Java's writer. Slice 6's
      check found it: Java refused such a manifest's last block;
    - the manifest list stays plain, as Java writes it.
  - **Not done in such a table:** a delete file with `key_metadata` leaves its partition as it is. Delete rewrites
    are off and joins too, since they would write in the clear.
  - **Found while testing:** a row group sealed after being encoded at offset 0 lost its dictionary page, since an
    offset below 4 is a writer's "none". Rows are now encoded at 4 before sealing. The cluster leader's steps and
    the test workload pass the merged file's key to its output, as `compactTable` does.
  - **Tests:**
    - The compaction fixture's table, encrypted as an engine makes it (data files sealed, the data manifest a stream,
      keys in entries), is compacted to one file. Decrypted, that file is byte for byte the one the same table in the
      clear is compacted into, and every manifest is encrypted with its key in its list entry.
    - A table with 16-byte keys is left with its status saying why.
- **AES-128** (CeeSafe 0.95.50, ADR 0305, G47 closed): cosmostore requires 0.95.50, and pins it in CI and
  `deploy/pins.env`. `FileCipher` takes `Aes128Gcm` for a 16-byte key and `Aes256Gcm` for a 32-byte one. A 24-byte
  key is not read here, since lib/std has no AES-192, and a table with such keys is left with its status saying so.
  - Java's 16-byte fixtures now read: its `AGS1` stream and its Parquet file.
  - Compaction's test runs under 16- and 32-byte keys.
  - A file whose `key_metadata` does not open is left as it is, and the run succeeds without it.
- **Slice 6** (`tools/iceberg_java_check.py`, `V3Check.java`, `EngineEncryptedTables.java`): the Iceberg Java
  check, an engine that encrypts as 1.10 does.
  - **The engine:** the REST catalog's table operations, with their `encryption()` a `StandardEncryptionManager` and
    their `io()` an `EncryptingFileIO`. Its KMS client refuses every call, and none came.
    - It writes three small files, each Parquet AES_GCM_V1 under a 16-byte key of its own, with its manifests
      `AGS1` streams.
    - Iceberg's `Parquet.writeData` encrypts with a file's key but leaves it out of the file's entry, since Iceberg's
      writer factories add it themselves. So the check adds it with `withKeyMetadata`.
  - **Checked:**
    - In the store, before and after compaction, every data file starts with `PARE` and every manifest with `AGS1`.
    - Compaction succeeds, and Java reads the same 30 rows from one file, its key in its entry.
    - Each row keeps the `_row_id` it had (read with the file's first row id as the reader's constant, so that ids
      not stored in the file would show as new ones).
    - Every manifest has its key, and the snapshot is a `replace`, still v3.
  - **Found:** an encrypted manifest's `manifest_length` is its stored length (see slice 5's note).
  - **Results:** 106 checks pass plain (93 before), and 109 with ENCRYPTED=1 (96 before).
- **The exit review's fixes** (`docs/m52-exit-review.md`):
  - **I1, row group ordinals:** every merged file's row groups store their ordinals, and a missing one is read as 0,
    as parquet-java does.
  - **M1, keys in memory:** `key_metadata` copies are wiped when dropped (`SecretBytes`).
  - **M2, manifest lengths:** a keyed manifest must be its stated length.
  - **N1, 24-byte keys:** a manifest under one gets the key-length status.
  - **The Java check** compacts a merged file of several row groups, and a table of 32-byte keys.
  - **Memory, kept:** an encrypted input is decrypted whole twice (planning, merge), so a merge holds about 2 × 128
    MiB at most for each such input, besides its decoded values.
