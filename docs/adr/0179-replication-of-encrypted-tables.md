# ADR-0179: replication of encrypted tables (M57)

**Status:** accepted, 6 Dec 2026 (the owner: "Yes, I accept ADR-0179 and close M57"), as revised and built below and
after the M57 exit review (`docs/m57-exit-review.md`). Proposed the same day; its defaults taken by the owner ("go with
the defaults"). M57 is ADR-0178's item J (the owner: "J.").

## Context

- **Table replication** (ADR-0138, ADR-0140) copies a table to a replica in another table bucket: data, equality
  delete and statistics files as they are; position delete files and deletion vectors rewritten, since they name data
  files' paths; then manifests, manifest lists and the metadata, each rewritten to name the replica's paths and the
  sizes of what was rewritten (`replica_files.cee`). On `serve` the destination is a table bucket of the same store; on
  a cluster, of another shard of it (ADR-0140 slice 3).
- **It leaves a table its engine encrypts** (M51, `ENGINE_ENCRYPTED`): its manifests, from which the replica's are
  written, are not read.
- **What an encrypted table holds** (M52 to M56): data and delete files under keys of their own, in their entries;
  manifests `AGS1` streams under keys in their list entries; for Iceberg 1.12's, manifest lists `AGS1` streams under keys
  sealed under a KMS-wrapped KEK in `encryption-keys`, each snapshot naming its list's key; every 1.12 key stating its
  file's stored length.
- **What the server has for it:** every reader and sealer of those (compaction's), and the server's KMS keys, which a
  table's `encryption.key-id` names and which a replica in the same store, or another shard of it, holds too.

## Decision (proposed)

1. **Files copied as they are stay as they are, keys and all.** An encrypted data file or equality delete file names no
   path: its bytes, its entry's `key_metadata` and its size are copied unchanged. Its key opens it in the replica as in
   the source.
2. **Files rewritten are opened with their keys and sealed again under new ones** (superseded by the revision below:
   under the same keys, a stream's AAD prefix its own), as compaction writes them:
   - **a position delete file** (Parquet AES_GCM_V1): opened, its `file_path` column swapped, sealed under a new key,
     its entry's `key_metadata` and `file_size_in_bytes` the new file's;
   - **a deletion vector** with a key (Iceberg 1.12's): its Puffin file opened, its footer's path swapped, sealed as an
     `AGS1` stream under a new key stating the stored length; its blobs keep their places in the plaintext. One without
     a key whose bytes are a stream (Java 1.10's) fails the copy, its status saying why: no reader has its key;
   - **a manifest:** opened with its list entry's key, its paths swapped, sealed under a new key; the list entry's
     `key_metadata` (stating the length, for a 1.12 table) and `manifest_length` the new file's.
3. **A 1.12 table's manifest lists and keys:**
   - each snapshot's list is opened through its own key (`wrappedKeysOf`, as unreferenced file removal does), its paths
     swapped, and sealed under a new key;
   - **the replica has keys of its own** (superseded by the revision below: its source's KEK and list key ids): a new KEK, wrapped by the server's KMS key that the table's
     `encryption.key-id` names (the replica keeps that property), stamped with the copy's time; each snapshot's list key
     sealed under it; the replica's `encryption-keys` those keys alone, and each snapshot's `key-id` its new list key's.
     The source's keys are not copied: a replica's keys open its own files only;
   - a table whose `encryption.key-id` is not a key this server holds fails the copy, its status saying why, as
     compaction leaves it.
4. **A copy taken up again** after it was cut short writes what it rewrites again under new keys, as it does now: a file
   the replica already has (a data file copied as it is) is not copied again.
5. **Unchanged:** a plain table's replication, ADR-0138's ordering (files bottom up, the replica's record last), and the
   replica's own encryption (SSE) of every file it writes.
6. **The checks:**
   - **Tests:** the compaction fixture's encrypted table (1.10's) and its wrapped table (1.12's) replicated: every file
     the replica names is in its warehouse, the copied ones byte for byte the source's, the rewritten ones opening
     under their new keys and naming the replica's paths; a 1.12 replica's keys its own, its lists opening through them;
     a key not held here, and Java 1.10's key-less deletion vector, failing the copy with their statuses.
   - **The Iceberg Java checks:** `engenc` (1.10) and `wrapped` (1.12, with its deletes and deletion vector) replicated
     to a second table bucket; Java reads each replica's rows and row ids as its source's, through the replica's keys.
7. **The release:** version 0.11.0. The boxes hold no tables, so its deploy is the owner's call.

## Slices

1. Rewrites under keys (§1, §2): 1.10's encrypted tables replicated.
2. 1.12's tables (§3): lists, the replica's KEK and keys.
3. The Iceberg Java checks (§6).
4. The exit review, its fixes, and `v0.11.0`.

## For the owner to decide

- **Whose KMS key a replica's keys hang from** (§3): the source's `encryption.key-id`, a key of this server's (the
  default), or one named in the replication configuration, which would need that configuration to name one.
- Or go with these defaults.

## Consequences

- **Every maintenance job takes tables their engine encrypts,** Iceberg 1.10's and 1.12's.
- **A replica's files are under its source's keys** (as revised): a reader of a replica's metadata can open the source's
  files that share them; each rewritten stream has an AAD prefix of its own, so no block of one opens in another.

## Revision, taken in slice 1 (6 Dec 2026): the replica under its source's keys

- **§2 and §3's "new keys" and "keys of its own" are revised:** a file rewritten is sealed again under the **same** key,
  with new nonces; a 1.12 replica keeps its source's KEK and list key ids.
- **Why:** replication runs at each commit and takes up a copy cut short, keeping every file the replica already has
  and writing the replica's metadata from its source's each time. Under new keys, a file a live replica already names
  would either be left under a key its new metadata no longer names, or written again under a new key while the live
  metadata still names the old: either way a replica that does not read, between copies or for good. Under the
  source's keys every copy, whole or taken up, agrees with every other.
- **What changes for the replica:** where a 1.12 key states its file's length, the replica's states its own file's:
  a rewritten file's or manifest's entry key, and each list key, its metadata sealed again under the same KEK with its
  stamp as AAD. The replica's `encryption-keys` are its source's, those list keys' metadata excepted.
- **What it gives up:** a replica's keys are not its own; a reader of a replica's metadata can open the source's files
  that share its keys. Data files copied as they are shared their keys already (§1).

## As built

- **Slices 1 and 2** (`src/s3/replica_keys.cee`, `table_replication.cee`, `replica_files.cee`):
  - **The copy's keys:** a 1.12 table's lists' keys unwrapped at the copy's start, per snapshot (`replicaListKeys`), a
    table whose keys do not open failing with `REPLICA_KEYS_NOT_HELD`; each manifest's key and stated length taken from
    its list entry; each file's from its manifest entry.
  - **Rewrites:** a keyed position delete file opened, swapped and sealed again under its key (`keyedReplicaBytes`); a
    keyed deletion vector's Puffin file the same, as an `AGS1` stream; a keyed manifest or list written again and
    sealed as a stream under its key. Java 1.10's key-less deletion vector fails the copy with `REPLICA_KEYLESS_VECTOR`.
  - **Lengths:** a rewritten entry's key that states a length states the replica's file's (`restateKeyLength`); each
    1.12 list key sealed again stating the replica's list's (`restateListKeys`).
  - **Tests:** Iceberg 1.10's encrypted table (data files, position and equality deletes keyed, its data manifest a
    stream) replicated twice: the replica names only its own paths, every file opens with its key, its position delete
    names the replica's data file. 1.12's wrapped table replicated twice: its list opens through the replica's keys and
    its data files open. Java 1.10's key-less deletion vector fails the copy with its reason. M51's test now gives its
    snapshot a key that does not open, and the copy fails as before.
- **Slice 3** (`tools/iceberg_java_check.py`): `engenc` and `wrapped` replicated, by table, to a second table bucket;
  Java reads each replica's rows and row ids as its source's (the 1.12 replica through its keys, its KEK its source's).
  **Results:** 192 checks pass in the clear (186 before), 195 with `ENCRYPTED=1` (189 before).
- **The exit review's fixes** (`docs/m57-exit-review.md`):
  - **M1, a stream's prefix its own:** a manifest, list or deletion vector rewritten for a replica is sealed under its
    source's key with an AAD prefix derived from it and the replica's path (the first 16 bytes of HMAC-SHA256 under
    the key, `replicaStreamKey`), stated in the replica's key metadata. So no block of the source's stream, or of
    another, opens in the replica's, and every copy of it, whole or taken up, is sealed alike. Position delete files,
    Parquet, keep their keys: each sealing draws its own `aad_file_unique`.
  - **M2:** a test of keyed deletion vectors replicated: the replica's opens with its key, names no source path inside,
    states its stored length, and its source's stream does not open under it.
  - **N1:** two lists under one key id refuse the copy. **N6:** the paragraphs the revision replaced are marked.
  - **Kept:** N2 (a manifest named under two keys), N3 (its status words), N4 (per-snapshot unwrapping, linear lookups),
    N5 (a replaced key's text not wiped, as compaction's).
  - Version 0.11.0.
