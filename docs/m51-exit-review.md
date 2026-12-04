# M51 exit review: Iceberg v3's encryption keys (4 Dec 2026)

**M51's exit (ADR-0167):**
- **The catalog keeps a v3 table's own encryption keys.** It takes `add-encryption-key` and `remove-encryption-key`.
  A key a snapshot or another key uses cannot be removed, and a snapshot's `key-id` must be one of the table's keys.
- **No maintenance job reads a table its engine encrypts.** Compaction, snapshot management, unreferenced file
  removal and replication each leave it alone, and their statuses say why.
- **The check:** Iceberg Java commits the keys, and a snapshot naming one, through the REST catalog, in CI.

## The review

An independent, read-only review of `cc43d55..030ef87`, against ADR-0167, the v3 spec's encryption and AGENTS.md. It
found no bug that loses data or durability: 2 important findings, 3 minor and 2 nits. It checked these as fine:
- **The updates' members, as the REST spec names them.**
- **Ordering within a commit:**
  - an id added twice;
  - a key removed, then a snapshot naming it;
  - snapshots removed, then their key;
  - an upgrade from v2, then a key.
- **Every path that reads manifests is guarded,** the cluster's steps included. The paths that read none: orphan
  removal, drop and purge, `GetTable*`, the stats.
- **A key added while compaction runs:** its commit, on the metadata it planned from, is refused.

| | Finding | Fixed |
|---|---|---|
| I1 | A snapshot's `key-id` was checked against the keys added so far. An engine that adds a snapshot, then its key, in one commit (as Iceberg's Hive catalog builds its metadata) was refused with 400 | Checked against the keys the whole commit leaves. Test: a snapshot before its key taken; one whose key the same commit removes refused |
| I2 | A table counted as encrypted only by its metadata. A live file with `key_metadata`, from an older writer or metadata an engine wrote itself, would be planned by compaction and fail it without saying why | Compaction leaves a table any of whose manifest list entries or live files has `key_metadata`, saying why. Replication copies such files byte for byte, and the others read no data file. Test: `compactionLeavesFilesWithKeyMetadata` |
| M3 | The Java check took any error as the removal's refusal | It takes only a 400 (`BadRequestException`), and reloads the table to see both keys still there |
| M4 | Removing a key that wraps another was refused only in the unit test | The Java check removes `k1` too: refused |
| M5 | ADR-0167 §3 named `compaction_check.py`, which was not changed | The ADR's as-built notes say the case is in `iceberg_java_check.py` |
| Nits | An empty `encrypted-key-metadata` was refused, though it is base64; a left table's status is written again each pass | The first fixed: taken. The second kept: the status says the same each time |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean.
- The tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes, in the clear and with `ENCRYPTED=1`.

**Accepted** (4 Dec 2026, the owner: "I accept ADR-0167. Close M51."). `v0.5.0` is tagged after CI. Its deploy to the
boxes is the owner's call, through the deployment repository, since they hold no tables.
