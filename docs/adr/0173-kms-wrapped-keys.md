# ADR-0173: KMS-wrapped keys (M54)

**Status:** accepted, 5 Dec 2026 (the owner: "I accept ADR-0173 and close M54."), as built below and after the M54
exit review (`docs/m54-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with these
defaults"), §1's callers revised by the review. M54 is ADR-0172's item G (the owner: "G.").

## Context

- **M51 (ADR-0167):** the catalog keeps a v3 table's `encryption-keys` and each snapshot's `key-id`, and no
  maintenance job reads such a table. **M52 and M53 (ADR-0169, ADR-0171):** compaction reads and writes tables Iceberg
  Java 1.10 encrypts, whose keys are in their entries and whose manifest lists are plain.
- **G waited for an engine that writes wrapped keys.** Iceberg 1.12.0 (released since; read here from its sources)
  does, whenever a table's operations give a `StandardEncryptionManager`:
  - **The manifest list is encrypted:** an `AGS1` stream under a new key (`ManifestListWriter`).
  - **Its key is encrypted, not kept plain:** its `StandardKeyMetadata` is sealed with AES-GCM under a
    key-encryption key, with the KEK's `KEY_TIMESTAMP` property as the AAD (`EncryptionUtil.encryptManifestListKeyMetadata`).
    It goes into the metadata's `encryption-keys` under a new random id, `encrypted-by-id` the KEK's id. The snapshot's
    `key-id` names it.
  - **The KEK is wrapped by the KMS:** a random key of the data-key length, wrapped by
    `KeyManagementClient.wrapKey(key, tableKeyId)` under the table's `encryption.key-id`. It is kept in
    `encryption-keys` with `encrypted-by-id` the table key id and a `KEY_TIMESTAMP`, and reused until it is 730 days
    old (`keyEncryptionKeyID`).
  - **The KMS calls:** Iceberg's `AwsKeyManagementClient` sends AWS KMS's `Encrypt` (to wrap) and `Decrypt` (to
    unwrap), with the key id, the default algorithm, and no encryption context.
  - **The commit:** the KEK and the manifest list's key are added with `add-encryption-key` updates, in the same
    commit as the snapshot (`SnapshotProducer`), which M51's catalog already takes.
  - **Manifests and data files:** as in 1.10, each under its own key in the entry that names it.
  - **Only v3:** 1.12 refuses encryption properties on a v2 table (`EncryptionUtil.checkCompatibility`).
  - **Iceberg's REST catalog still wires no encryption itself:** an engine wraps the table's operations, as the M52
    check does.
- **This server has no KMS API.** ADR-0169 §1 designed one for M52, and it was dropped when Iceberg 1.10 turned out
  to call no KMS. With 1.12, compaction can unwrap a table's keys only if the engine wraps them with a key this
  server holds: its `--kms-key-file` keys, which SSE-KMS already uses (ADR-0126).

## Decision (proposed)

1. **cosmostore serves AWS KMS's `Encrypt` and `Decrypt`** over the keys of `--kms-key-file` (ADR-0169 §1, narrowed
   to what Iceberg calls).
   - **The protocol:** KMS's JSON 1.1 (`X-Amz-Target: TrentService.Encrypt` / `.Decrypt`), SigV4 for service `kms`,
     at the S3 port's root, told apart by its target as STS is. An engine sets `kms.endpoint` to it (`AwsProperties.KMS_ENDPOINT`).
   - **Who may call:** the account's own keys; a user, or a role's session, as its identity policies allow
     `kms:Encrypt` or `kms:Decrypt` on the key's ARN (revised by the M54 exit review's M1: "any key, as for SSE-KMS"
     did not hold, since SSE-KMS reaches a key only after S3's authorization).
   - **A key's name:** its ARN (`arn:aws:kms:<region>:000000000000:key/<name>`) or its bare name.
   - **The ciphertext blob is cosmostore's own,** opaque as KMS's: a version byte, the key's name, a 12-byte nonce,
     and the AES-256-GCM ciphertext and tag, its AAD the key's name and the encryption context. `Decrypt` checks the
     key a request names against the blob's.
   - **Bounds:** plaintext up to 4096 bytes, as KMS's `Encrypt`. Errors as KMS names them (`NotFoundException`,
     `InvalidCiphertextException`, `ValidationException`).
2. **Compaction reads a table with wrapped keys** when its `encryption.key-id` names a key this server holds.
   - The current snapshot's `key-id` names its manifest list's key; that key's `encrypted-by-id` names a KEK, whose
     own is the table's key. The KEK is unwrapped here, with no network call; the manifest list's key metadata is
     opened with it (AES-GCM, AAD the KEK's `KEY_TIMESTAMP`); the manifest list is read as an `AGS1` stream with
     that key. From there on, as M52 and M53.
   - **Left as it is, with a status saying why:** a table whose `encryption.key-id` is not a key here, or whose
     keys do not open (a missing or wrong id, a KEK without a timestamp, a tag that fails).
3. **Compaction writes as 1.12's engine does.**
   - **The manifest list:** an `AGS1` stream under a new key of the table's data-key length.
   - **Its key:** sealed under the newest KEK younger than 730 days, AAD its `KEY_TIMESTAMP`, under a new random id
     (16 bytes, base64). When there is none, a new KEK is made and wrapped here with the table's key, its
     `KEY_TIMESTAMP` the run's time, as Java's manager does.
   - **The commit:** the new keys added to `encryption-keys` and the snapshot's `key-id` set, in the same commit as
     the replace. Keys of earlier snapshots are kept: removing those no snapshot needs any more is snapshot
     management's, which still leaves such tables (below).
   - **Everything else:** as M52 and M53, every file under a new key in its entry.
4. **Scope:** compaction only. Snapshot management, unreferenced file removal and replication still leave a table with
   wrapped keys, as M51 made them, each saying why.
5. **The checks:**
   - **Tests:** the KMS API against its own blobs (wrong key, tampered blob, context); Java 1.12's KEK, key metadata
     and manifest list (fixtures from slice 1) opened here; a table with wrapped keys compacted, its new manifest
     list opened through its new keys; a table under a key not held here left with its status.
   - **The smoke:** the AWS CLI's `aws kms encrypt` and `decrypt` against `serve`.
   - **The Iceberg Java check:** a second Maven module on Iceberg 1.12.0 (`tools/iceberg_java12`), so that the 1.10
     checks keep testing what 1.10 writes. Java's engine, its `StandardEncryptionManager` given the table's keys and
     Iceberg's own `AwsKeyManagementClient` pointed at this server, writes a v3 table through the REST catalog, with
     deletes. After compaction, Java reads the same rows and row ids through the new keys, the table's KEK is the
     one Java made (reused, not a new one), and nothing in the warehouse is in the clear but the metadata.
6. **The release:** version 0.8.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. Iceberg 1.12's formats pinned: `tools/enc_java_fixture` on 1.12 writes a KEK wrapped by a test KMS client, a
   manifest list's sealed key metadata and its `AGS1` manifest list, with the keys; tests open them.
2. The KMS API (§1), with its tests and the AWS CLI in the S3 smoke.
3. Compaction reads a table with wrapped keys (§2).
4. Compaction writes and commits as 1.12 does (§3).
5. The Iceberg 1.12 Java check (§5).
6. The exit review, its fixes, and `v0.8.0`.

## For the owner to decide

- **The KMS API** (§1): served here (the default; without it no engine can wrap keys compaction can open), or not.
- **The Java check** (§5): a second module on 1.12 beside 1.10's (the default), or the whole check moved to 1.12,
  which would stop testing the tables 1.10 writes.
- **Scope** (§4): compaction only (the default), or snapshot management too, which would then remove keys no
  snapshot needs.
- Or go with these defaults.

## Consequences

- **An engine on Iceberg 1.12** that points its KMS client at this server gets its tables compacted, wrapped keys and
  all. One that uses another KMS gets them left, with a status saying so.
- **This server becomes a KMS** for its own keys: the `--kms-key-file` keys are then what every such table's keys hang
  from, as they already are for SSE-KMS. Losing that file loses those tables, as it loses SSE-KMS objects today.

## As built

- **Slice 1** (`tools/iceberg_java12`, `tools/wrapped_java_fixture.sh`, `src/s3/wrapped_java_fixtures.cee`,
  `src/s3/table_wrapped_keys.cee`): Iceberg 1.12's formats pinned against its own bytes.
  - **The module:** `tools/iceberg_java12`, Iceberg 1.12.0 and Parquet 1.17.1, beside the 1.10 one. Its
    `WrappedTables` wraps a table's operations as an engine wires 1.12's encryption: the manager made by
    `EncryptionUtil.createEncryptionManager` from the table's current `encryption-keys` and properties, made again
    whenever the metadata changes, so that it knows each commit's new keys.
  - **The fixture:** an in-memory catalog's v3 table with `encryption.key-id`, one append by Java's engine. Its KMS is
    the fixture's own, so that the KEK is known.
  - **Found:**
    - **1.12's `StandardKeyMetadata` has a third field,** `file_length` (a union of null and long). A manifest list's
      key metadata states the list's stored length, which Java opens the stream by. `parseKeyMetadata` takes it
      (1.10's records end after the AAD prefix; a record with the field and no length ends in a 0), `keyMetadataFileLength`
      reads it, and `keyMetadataWithLength` writes it.
    - **Sealing** is Iceberg's `Ciphers`: a 12-byte nonce, the ciphertext, a 16-byte tag. A manifest list's key
      metadata is sealed under the KEK with the KEK's `KEY_TIMESTAMP` text as AAD.
    - **`encryption-keys`** after one append: the KEK (`encrypted-by-id` the table's key id, a `KEY_TIMESTAMP`) and
      the manifest list's key (`encrypted-by-id` the KEK's id, no properties); the snapshot's `key-id` names the
      latter.
  - **Tests:** Java's manifest list key opened through its KEK and timestamp is the one Java opens, and the manifest
    list it opens is the one Java reads; not under another KEK, timestamp or key id; sealing here opens only with its
    AAD, a new nonce each time, under 16- and 32-byte keys.
- **Slice 2** (`src/s3/kms.cee`, routed in `server.cee`): KMS's `Encrypt` and `Decrypt` over `--kms-key-file`'s keys.
  - **Routing:** a POST to the root signed for service `kms`, beside STS and IAM; any other target is
    `UnknownOperationException`.
  - **The blob:** version 1, the key's name (its length in one byte), a 12-byte nonce, the AES-256-GCM ciphertext and
    tag. Its AAD is the key's name and the encryption context's members in their keys' order, each part's length
    before it, so that a context's order does not matter and no two contexts give the same AAD.
  - **Keys:** named by ARN or bare name, as SSE-KMS names them. A key being removed opens what it sealed but seals
    nothing new. `Decrypt` with a `KeyId` other than the blob's is `IncorrectKeyException`.
  - **Answers and errors** in KMS's JSON 1.1 shape (`__type`, `message`; `CiphertextBlob`, `Plaintext`, `KeyId` as an
    ARN, `EncryptionAlgorithm`). Only `SYMMETRIC_DEFAULT`; a plaintext of 1 to 4096 bytes.
  - **Tests:** a blob opens under its key and context only, in any member order, not with a byte changed; a key being
    removed only opens. **The S3 smoke**, through the AWS CLI: encrypt and decrypt, the key's ARN, another key, a key
    there is not, a context, and a call not served.
- **Slices 3 and 4** (`src/s3/table_wrapped_keys.cee`, compaction's plan and commit): a table with wrapped keys read and
  written as 1.12 writes it. Built together, as they share the commit.
  - **Reading:** `wrappedKeysOf` takes the table's `encryption.key-id`, a key of `--kms-key-file`; the current
    snapshot's `key-id`; the key it names; that key's KEK, whose `encrypted-by-id` must be the table's key and whose
    blob must be this server's under that key, unwrapped here; and the list key's metadata, opened under the KEK
    with its `KEY_TIMESTAMP`. The manifest list is then an `AGS1` stream, which must be the length its key metadata
    states. A table where any of this fails is left, `Failed` with `WRAPPED_KEYS_NOT_HELD`, which keeps M51's
    phrase "encrypted by its engine".
  - **Writing:** the new list sealed under a new key of the table's length, its metadata stating the stream's length;
    sealed under the KEK while it is younger than 730 days at the run's time, else under a new KEK wrapped here and
    stamped with that time; both added to `encryption-keys` and the snapshot's `key-id` set, in the replace's commit.
  - **Every key states its file's length in such a table** (found in slice 5, below): data and delete files',
    manifests' and the list's, each its stored length (`keyMetadataStating`). Tables of 1.10's shape keep 1.10's
    two-field keys.
  - **Tests:** the compaction fixture's encrypted table given 1.12's wrapped keys under `orders`: compacted, its new
    snapshot's keys open here, its list and manifests are `AGS1` streams whose keys state their lengths, its one live
    file decrypts to the plain table's merged file; a young KEK used again (3 keys), an old one replaced (4 keys, the
    new one stamped with the run's time). A table under a key not held here is left, with its status.
- **Slice 5** (`tools/iceberg_java12`'s `WrappedCheck`, `WrappedDeletes`; `tools/iceberg_java_check.sh` builds both
  modules): Iceberg 1.12's engine, through the REST catalog, with Iceberg's own `AwsKeyManagementClient` pointed at
  this server's KMS API (`kms.endpoint`).
  - **The table:** v3, `encryption.key-id` the ARN of `orders`; three files of 10 rows and an equality delete (ids 5
    and 100007), each its own commit. Java wraps one KEK through this server and reads its 28 rows.
  - **After compaction:** one data file; Java reads the same rows with the same row ids through the new keys; the
    KEK is the one Java made; the new snapshot names its new key, one key more; the list, manifests and files are
    encrypted, nothing else in the warehouse.
  - **Found, and fixed:**
    - **The catalog refused 1.12's KEK.** M51 took a key's `encrypted-by-id` only when it named another key of the
      table; 1.12's KEK names the table's KMS key, its `encryption.key-id`. Both are now taken (`encryptionKeyValid`,
      tested).
    - **1.12 reads every key's third field.** Its decoder fails on a two-field key (`EOFException`), so compaction
      writes each key with its file's length in a table with wrapped keys (above).
    - **The 1.12 module needs AWS SDK 2.41** (Iceberg 1.12's clients default to the Apache 5 HTTP client).
  - **Noted:** Iceberg 1.12 now keeps a deletion vector's key in its entry (`BaseDVFileWriter`), so M53's gap is
    Java 1.10's. Reading keyed deletion vectors stays out of M54 (ADR-0171's revision).
  - **Results:** 171 checks pass in the clear (155 before), and 174 with `ENCRYPTED=1` (158 before).
- **The exit review's fixes** (`docs/m54-exit-review.md`):
  - **I1, a KEK's stamp:** a decimal within `i64` or the table's keys do not open; its age compared without overflow.
  - **M1, who may call the KMS API:** identity policies for `kms:Encrypt` and `kms:Decrypt` on the key's ARN.
  - **M2:** a table with wrapped keys has every new file encrypted, at the table's key length, even before its entries
    hold keys.
  - **M3:** a KEK due to be replaced while its KMS key is being removed leaves the table at planning
    (`KEK_NOT_REPLACED`).
  - **M4:** the KMS API's plaintext keys held in `SecretBytes`.
  - **N1, N2:** a KMS-shaped error for a body too large; a 24-byte KEK's own status.
  - Version 0.8.0.
