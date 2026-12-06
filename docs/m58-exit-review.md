# M58 exit review: Java reads a deletion vector written here (6 Dec 2026)

**M58's exit (ADR-0181):**
- **Java 1.12 reads a keyed deletion vector this server's compaction wrote:** in `encupgraded`, a table Java wrote
  as v2 in the clear with a Parquet position delete, then upgraded to v3, encrypted and appended to. Compaction turns
  the old delete into a deletion vector, an `AGS1` stream with its key, and Java reads the same rows and row ids
  through it. In CI.
- **The server is unchanged:** the check found nothing to fix, so no release follows (ADR-0181 §5).

## The review

An independent, read-only review of `94fe32d..47c9653` against ADR-0181 and Iceberg 1.12.0's sources. It found no
defect in the server and nothing important in the check: 3 minor findings, where a check could pass vacuously, and 3
nits.

**Checked and fine:**
- **The deletion vector is the server's:** Java writes no Puffin file in any phase of the table.
- **It is applied:** rows 2 and 4 of partition `a` stay deleted, and it is then their file's only delete.
- **Partition `a`'s file is untouched:** its path is the same before and after.
- **Delete files come from the current snapshot's scan;** a Parquet delete left live would fail the check.
- **The ADR's reading of 1.12 holds:**
  - encryption is checked against the format version only when a table is made (`EncryptionUtil.java:205`, from
    `TableMetadata.java:146`);
  - v3 refuses Parquet position deletes (`MergingSnapshotProducer.java:306`).
- **The 1 MB target cannot pass falsely:** were `a`'s file merged, no deletion vector would be written.
- **No interference with the rest of the check.**

| | Finding | Fixed |
|---|---|---|
| M1 | The row-id comparison would pass were every id null (read as -1) both times | Every row read is asked to have a row id: 38 rows, none without |
| M2 | An empty list of partition `a`'s files would compare equal | Printed as `none`, and asked not to be |
| M3 | "One key-encryption key" counted an empty list as one (here and in `wrapped`) | Asked to be there and single |
| N1 | Nothing asked that partition `b`'s merged file is keyed | Asked |
| N2 | The case ADR-0181 leaves uncovered, a table with a key id but no encrypted commit, wanted its reason | Noted: what such a run writes is in the clear in Java's own files already |
| N3 | The table's compaction stays on at 1 MB | Kept: a partition with a deletion vector alone is left, so it finds nothing more |

## How the fixes were checked

- `iceberg_java_check.sh` passes: 204 checks in the clear, 207 with `ENCRYPTED=1`.
- No server code changed: `ceesafec check`, the tests and the smokes are as at `v0.11.0`.

**Accepted** (6 Dec 2026, the owner: "Yes, I accept ADR-0181 and close M58"). There is no release for M58: the
server is unchanged, and `v0.11.0` stays the newest.
