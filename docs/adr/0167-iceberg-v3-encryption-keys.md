# ADR-0167: Iceberg v3's encryption keys (M51)

**Status:** accepted, 4 Dec 2026 (the owner: "I accept ADR-0167. Close M51."), as built below and after the M51 exit
review (`docs/m51-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with these
defaults"). M51 is ADR-0166's item D (the owner: "D.").

## Context

- **What v3 adds** (the table spec's encryption parts): Iceberg's own encryption, done by the engine, not the
  storage.
  - **The metadata's `encryption-keys`:** a list of keys, each with
    - `key-id` (a string);
    - `encrypted-key-metadata` (base64: the key wrapped by a KMS or by another key);
    - `encrypted-by-id` (optional: the key that wraps it);
    - `properties` (optional).
  - **A snapshot's `key-id`:** the key whose metadata unwraps its manifest list's key.
  - **The files' `key_metadata`:** a manifest list entry's (field 519) and a data or delete file's (131). Each is the
    key that decrypts that file, which the engine wrote encrypted (AES-GCM streams, or Parquet's modular encryption).
  - **The REST updates:** `add-encryption-key` (`encryption-key`) and `remove-encryption-key` (`key-id`).
- **What Iceberg Java 1.10 does:**
  - `MetadataUpdate.AddEncryptionKey` and `RemoveEncryptionKey`, serialized by the REST client;
  - `TableMetadata`'s builder adds, removes and parses `encryption-keys`.
  - **Its REST catalog does not encrypt.** `RESTTableOperations` has no encryption manager; in 1.10 only the Hive
    catalog builds one (`EncryptionUtil`).
  - So no engine here writes an encrypted table through the REST catalog yet. A client can still commit the keys,
    and snapshots that name them, through Java's own metadata builder.
- **What cosmostore does today:**
  - **The catalog:** refuses both updates, as actions it does not know. A metadata file holding `encryption-keys`
    is stored as given.
  - **The maintenance jobs** read the table's manifest lists and manifests: compaction, snapshot management,
    unreferenced file removal and replication.
    - **What an engine-encrypted file is:** bytes they cannot read.
    - **Removal is safe already:** a manifest it cannot read ends its run without deleting anything (M10's rule).
    - **The others:** fail, without saying why.
  - **At rest:** a table bucket's files are sealed with server-side encryption (ADR-0126). That is storage's, apart
    from Iceberg's own.

## Decision (proposed)

1. **The catalog keeps a v3 table's encryption keys:**
   - **`add-encryption-key`:**
     - only in a v3 table;
     - `key-id` a non-empty string not already there;
     - `encrypted-key-metadata` valid base64;
     - `encrypted-by-id`, when given, a key already there;
     - stored as given in `encryption-keys`.
   - **`remove-encryption-key`:** of a key that is there. It is refused while a snapshot still kept names it as its
     `key-id`, or another key names it as `encrypted-by-id`: removing it would leave those unreadable. Iceberg Java's
     builder does not check this; it is the catalog's to keep the table readable.
   - **`add-snapshot`:** its `key-id`, when given, must name a key of the table.
   - **The answers:** the keys are returned in the table's metadata as stored, and kept by every later commit.
2. **The maintenance jobs leave an engine-encrypted table alone, and say so.**
   - **Which tables:** a table counts as encrypted by its engine when its metadata has any `encryption-keys`, or a
     snapshot with a `key-id`.
   - **What each job does:** compaction, snapshot management, unreferenced file removal and replication run nothing
     on it. Each job's status (`GetTableMaintenanceJobStatus`, `GetTableReplicationStatus`) says "The table is
     encrypted by its engine (Iceberg's encryption keys); its files are not read here."
   - **Why the whole table:** a job that reads part of it (a key added later, older snapshots in the clear) would act
     on half of what it holds.
   - **Expiry and removal are the engine's** for such a table, as Iceberg's own maintenance procedures do it with
     the keys.
3. **The checks:**
   - **The catalog:** each update taken and refused as §1 says (unit tests).
   - **The jobs:** each leaves a table with keys alone, with its status (unit tests, and `compaction_check.py`).
   - **Iceberg Java** (`iceberg_java_check.sh`, in CI):
     - a v3 table is given a key, and a key wrapped by it, through Java's own `TableMetadata` builder and REST
       commit;
     - an append's snapshot is committed with a `key-id`;
     - the table is loaded back with the same keys, and a removal of a key in use is refused;
     - compaction leaves it, its status saying why;
     - PyIceberg 0.12 loads the table, or the check records that it cannot.
4. **The release:** version 0.5.0. The boxes hold no tables, so its deploy is the owner's call, through the
   deployment repository.

## Slices

1. The catalog's updates and checks (§1).
2. The maintenance jobs left alone, and their statuses (§2).
3. The Iceberg Java check (§3).
4. The exit review, its fixes, and `v0.5.0`.

## For the owner to decide

- **Go with these defaults,** or change any of them:
  - keys only in v3;
  - a key in use not removable;
  - every maintenance job leaves a table with keys alone;
  - version 0.5.0.

## Consequences

- **A v3 table's own encryption keys are kept by the catalog,** so an engine that encrypts through a REST catalog
  can use this one.
- **No job here reads or rewrites an engine-encrypted table.** Its compaction, expiry and replication are the
  engine's.
- **Not done:** compaction of an engine-encrypted table, which would need the table's KMS.

## As built

- **Slice 1** (`src/s3/iceberg.cee`):
  - `add-encryption-key` and `remove-encryption-key`, and `add-snapshot`'s `key-id` check, as §1 says;
  - a key's `properties` must map strings to strings;
  - test: `icebergEncryptionKeys`.
- **Slice 2:**
  - `engineEncrypted` (`src/s3/table_maintenance.cee`) is checked where each job has read the table's metadata, and
    before it reads any manifest:
    - compaction, and snapshot management: a `Failed` status with the reason;
    - unreferenced file removal: its run refused, so nothing is deleted, with the reason;
    - replication: the copy's failure.
  - Tests: `engineEncryptedTables`, `maintenanceLeavesEngineEncryptedTables`, `compactionLeavesEngineEncryptedTables`
    and `replicationLeavesEngineEncryptedTables`.
- **Slice 3** (`iceberg_java_check.py`, and `V3Check`'s `enckeys` with `org.apache.iceberg.KeyedSnapshots`):
  - **What Java commits:** two keys, the second wrapped by the first, through its own `TableMetadata` builder and REST
    commit; then a snapshot naming one by `key-id`. The snapshot's constructor is not public, hence the helper.
  - **What is checked:**
    - the table loads back with the keys and the snapshot's `key-id`;
    - removing a key in use is refused;
    - its rows read;
    - compaction's status is `Failed`, saying the table is encrypted by its engine.
  - **PyIceberg 0.12** loads such a table; the check prints whether it does.
  - **The counts:** 91 checks, and 94 with `ENCRYPTED=1`.
- **Not as §3 said:** compaction's case is in `iceberg_java_check.py`, through Iceberg Java, not in
  `compaction_check.py`.
