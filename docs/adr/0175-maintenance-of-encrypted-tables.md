# ADR-0175: maintenance of encrypted tables (M55)

**Status:** proposed, 5 Dec 2026. M55 is ADR-0174's item I (the owner: "I.").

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
