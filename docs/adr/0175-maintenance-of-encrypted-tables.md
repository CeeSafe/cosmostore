# ADR-0175: maintenance of encrypted tables (M55)

**Status:** accepted, 5 Dec 2026 (the owner: "Yes, I accept ADR-0175 and close M55."), as built below and after the
M55 exit review (`docs/m55-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with these
defaults"). M55 is ADR-0174's item I (the owner: "I.").

## Context

- **Compaction reads and writes tables their engine encrypts** (M52 to M54): Iceberg 1.10's (keys in entries,
  manifests `AGS1` streams, the manifest list plain) and 1.12's (the same, and each manifest list an `AGS1` stream under
  a key sealed under a KMS-wrapped KEK, in `encryption-keys`).
- **The other two jobs that keep a table's storage in bounds do not:**
  - **Unreferenced file removal** (ADR-0086) reads every manifest list and manifest as plain Avro. On a 1.10 table its
    run stops at the first encrypted manifest ("a manifest could not be read"), so nothing is ever removed; on a 1.12
    table, M51's guard stops it before it reads (`ENGINE_ENCRYPTED`).
  - **Snapshot management** only edits metadata. It already expires a 1.10 table's snapshots, but stops at a 1.12
    table, which has `encryption-keys` (M51's guard).
  - So an encrypted table compacted here keeps every file compaction replaced, and a 1.12 table's `encryption-keys`
    grow by a key each commit.
- **Iceberg 1.12's own expiry removes no key** (`RemoveSnapshots` and its file cleanup leave `encryption-keys` as they
  are). A key whose snapshot is gone opens nothing any reader needs.
- **What there is:** compaction's readers (`readKeyedAvro`, `wrappedKeysOf`), M51's catalog check that a key in use is
  not removed (`removeEncryptionKey`), and both Java checks' encrypted tables.

## Decision (proposed)

1. **Unreferenced file removal reads encrypted tables.**
   - **1.10's:** a manifest whose list entry has `key_metadata` is opened as an `AGS1` stream with it, at its stated
     length, as compaction opens it.
   - **1.12's:** each kept snapshot's manifest list is opened with its own key, unwrapped as compaction unwraps the
     current one (`wrappedKeysOf`, for every snapshot, not only the current). A snapshot whose list key does not open
     here ends the run with nothing deleted, as a manifest that does not read does today, its status saying why.
   - **Unchanged:** what is referenced, what is removed and when (ADR-0086), and that one unread manifest deletes
     nothing.
2. **Snapshot management runs on 1.12 tables,** expiring snapshots by the table's settings as for any other.
   - **Keys removed with them:** a manifest list key that no kept snapshot names is removed from `encryption-keys` in
     the same commit. A KEK is removed only when no key left names it and it is older than its 730 days, so that an
     engine still using it for new keys is not made to make another. M51's check (no key in use removed) holds.
   - This goes past Iceberg, which keeps them; it is what keeps a 1.12 table's metadata from growing by a key each
     commit. A table whose keys this server cannot open still has its snapshots and keys removed: neither needs a key.
3. **Unchanged:** replication still leaves tables their engine encrypts (M51); compaction as M52 to M54 left it.
4. **The checks:**
   - **Tests:** the compaction fixture's encrypted table (1.10's) and its wrapped table (1.12's), compacted, then
     their snapshots expired and their unreferenced files removed: the files compaction replaced gone, every file a
     kept snapshot names still there and opening; the 1.12 table's keys of expired snapshots gone, its KEK kept; a
     snapshot whose key does not open leaves the run with nothing deleted.
   - **The Iceberg Java checks:** in both, after compaction, snapshot management and unreferenced file removal run on
     the encrypted tables (`engenc` on 1.10, `wrapped` on 1.12); Java then reads the same rows and row ids, the
     replaced files are gone from the warehouse, and the 1.12 table has fewer keys.
5. **The release:** version 0.9.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. Unreferenced file removal reads 1.10's encrypted manifests (§1).
2. 1.12's tables: every kept snapshot's list key unwrapped for the removal (§1), and snapshot management with its
   key removal (§2).
3. The Iceberg Java checks (§4).
4. The exit review, its fixes, and `v0.9.0`.

## For the owner to decide

- **Keys removed with expired snapshots** (§2): yes (the default), or kept as Iceberg keeps them.
- Or go with these defaults.

## Consequences

- **An encrypted table is maintained here as a plain one is:** compacted, its old snapshots expired, its unreferenced
  files removed. Replication still leaves it.

## As built

- **Slices 1 and 2** (`src/s3/table_unreferenced.cee`, `table_maintenance.cee`, `table_wrapped_keys.cee`), built
  together.
  - **Unreferenced file removal:** each queued manifest list or manifest carries its key and stated length
    (`referKeyed`); a manifest named by a list entry with `key_metadata` is opened as an `AGS1` stream at the entry's
    `manifest_length` (`openKeyedStream`), and in a table with `encryption-keys` each snapshot with a `key-id` has its
    list opened with that snapshot's own key (`wrappedKeysOf`, per snapshot). A key that does not open ends the run
    with `WRAPPED_KEYS_NOT_HELD`, nothing deleted.
  - **Snapshot management** no longer leaves a table with `encryption-keys` (it reads no file), and prunes keys in the
    commit that removes snapshots (`pruneEncryptionKeys`): a key sealed under a KEK (a key with `KEY_TIMESTAMP`) that
    no snapshot left names; then a KEK that no key left names and that is 730 days old at the run's time. A key of any
    other kind is kept.
  - **Found:** a compacted table's replaced data files stay referenced after its old snapshots expire: the kept
    snapshot's manifests still name them, as deleted entries, and removal counts every entry, as it does for a plain
    table (ADR-0086). What removal frees is what only the expired snapshots named: their manifest lists and the
    manifests compaction rewrote.
  - **Tests:** a 1.10 table compacted, expired and swept: its run succeeds (it stopped at the first encrypted manifest
    before), the expired snapshot's list and old manifest go, the merged file opens. A 1.12 table: the expired
    snapshot's list key goes, the KEK stays and the kept keys open; removal without the KMS key is refused, with it the
    expired list goes. Key pruning by age and use. M51's test now expects snapshot management to expire such a table.
- **Slice 3** (`tools/iceberg_java_check.py`): both Java checks' encrypted tables maintained after their compaction.
  - `engenc` (1.10) and `wrapped` (1.12) set to keep one snapshot and expire the rest after an hour; unreferenced file
    removal enabled on the bucket after (1 + 1 days).
  - **Checked:** each expires to one snapshot; `wrapped` has fewer keys and the same KEK; each table's expired
    manifest lists are removed and its removal is `Successful`; every data file left is `PARE` and every manifest an
    `AGS1` stream; Java reads the same rows and row ids from each, the 1.12 table through its keys.
  - **Results:** 182 checks pass in the clear (171 before), and 185 with `ENCRYPTED=1` (174 before).
- **The exit review's fixes** (`docs/m55-exit-review.md`): a key another key names is kept by pruning (M1); removal's
  own status words (M2); references collected off the event loop (M3); a 1.12 list key without its stated length
  ends the removal (N2); tests of the kept list after removal and of a named key (N3); the Java check counts the
  manifests removed (N4). **Kept:** a changed `encryption.key-id` fails removal safely until the old snapshots expire
  (M4); keys pruned only in an expiry's commit (N1). Version 0.9.0.
