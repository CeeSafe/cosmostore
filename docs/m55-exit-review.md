# M55 exit review: maintenance of encrypted tables (5 Dec 2026)

**M55's exit (ADR-0175):**
- **Unreferenced file removal reads tables their engine encrypts:** Iceberg 1.10's manifests with their list entries'
  keys, and 1.12's lists each with its own snapshot's key. A key that does not open ends the run with nothing deleted.
- **Snapshot management expires 1.12 tables,** and removes in the same commit the list keys only expired snapshots
  used, and KEKs nothing names once 730 days old.
- **The check:** in both Iceberg Java checks, the encrypted tables compacted here have their old snapshots expired and
  their unreferenced files removed, and Java reads the same rows and row ids after, in CI.

## The review

An independent, read-only review of `7e034fd..5297a75` against ADR-0175 and AGENTS.md. It found no important bug: in
every path, an encrypted list or manifest that is missing, wrongly opened, or of the wrong length ends the removal
with nothing deleted. 4 minor findings and 4 nits.

**Checked and fine:**
- **Removal fails safe:** a snapshot naming a key in a table without keys; a snapshot without a key in a keyed table
  whose list is in fact encrypted (`Malformed`); a key that parses but is wrong (its tag); a path queued twice; an
  error part way through a manifest; `manifest_length` enforced, `MANIFEST_MAX_BYTES` on the plaintext.
- **Snapshot management:** read, prune and swap in one call under the store's lock, swapped by generation, so a commit
  meanwhile makes it wait for the next pass; snapshots kept by refs keep their keys; snapshot-log entries dropped with
  their snapshots; only old KEKs removed, an unparsable stamp kept; tables without wrapped keys unchanged.
- **Secrets and the project's rules:** keys in `SecretBytes` and `FileKey`; store I/O under `Async.blocking`.

| | Finding | Fixed |
|---|---|---|
| M1 | Pruning removed a list key no snapshot named even when another key named it as its `encrypted-by-id` (not written by 1.12, but M51's rule keeps such a key) | A key another key names is kept. Tested |
| M2 | Removal's failures said "nothing was compacted", and a 24-byte KEK got the wrong message | Removal has its own words (`REMOVAL_KEYS_NOT_HELD`, `REMOVAL_KEK_LENGTH`), to which the run adds that nothing was deleted |
| M3 | Collecting a table's references, with a key unwrapped for each snapshot, ran on the event loop | It runs under `Async.blocking` (`metadataReferencesHeld`) |
| M4 | After a table's `encryption.key-id` changes, removal fails while any kept snapshot's KEK was wrapped under the old one | Kept: it fails safe, with nothing deleted, and goes on once those snapshots expire; a KEK under a key the table no longer names is not one this server should unwrap for it |
| N1 | Keys are pruned only in a commit that expires a snapshot | Kept: an expiry is the only commit snapshot management makes, and keys left meanwhile are correct, only kept longer |
| N2 | A list key stating no length let a stream cut at a block's end read as a shorter list | A list key without its length (1.12 always states it) ends the removal |
| N3 | Test gaps | **Added:** the kept snapshot's list still there at its stated length, its keys opening; a key another key names kept. **Kept:** an older kept snapshot under another KEK (each snapshot's key is opened the same way; the Java check's tables keep one snapshot) |
| N4 | The Java check did not show the manifests compaction rewrote were removed | It counts each table's manifests before and after |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.50.
- The 665 tests pass, and so do the S3, backup and stop smokes.
- `iceberg_java_check.sh` passes: 184 checks in the clear, 187 with `ENCRYPTED=1`.

**Accepted** (5 Dec 2026, the owner: "Yes, I accept ADR-0175 and close M55."). `v0.9.0` is tagged after CI and
published (`sha256:7059a340…`). Its deploy to the boxes is the owner's call, through the deployment repository, since
they hold no tables.
