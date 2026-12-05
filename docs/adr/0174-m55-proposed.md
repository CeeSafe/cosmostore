# ADR-0174: M55 proposed

**Status:** decided, 5 Dec 2026: M55 is I, maintenance of encrypted tables (the owner: "I."), designed in ADR-0175.
Proposed the same day, after M54 was closed (the owner: "Go ahead and propose M55").

## Context

- **M52 to M54 closed** (ADR-0169, 0171, 0173; `v0.6.0` to `v0.8.0`): compaction reads and writes tables their engine
  encrypts, as Iceberg 1.10 and 1.12 write them, deletes and wrapped keys included. Only compaction does.
  - **Snapshot management and unreferenced file removal still leave every such table** (M51, ADR-0167 §2). Its
    snapshots never expire, so the files compaction replaces are never removed: an encrypted table compacted here
    keeps every file it ever had, and its `encryption-keys` grow by one key a commit.
  - **Replication leaves them too.**
  - **Keyed deletion vectors:** Iceberg 1.12 keeps a deletion vector's key in its entry (`BaseDVFileWriter`), which
    1.10 did not; compaction leaves their partitions (ADR-0171's revision), so a v3 table 1.12 encrypts, with deletes,
    is not compacted where it has them.
- **Production:**
  - both boxes run `0.4.0`; `0.5.0` to `0.8.0` go there only by the owner's choice, through the deployment
    repository;
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
- **Still open, as in ADR-0172:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec.
  - **B, a second route for the alerts** (the M49 exit review's I1).
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
- **New since:** the two gaps above, as H and I.
- **Kept from earlier milestones, with their reasons:** as ADR-0172, and M54's N3 and N4's two tests.

## Decision (proposed)

1. **M55 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A: each box restores the newest copy it holds from the other every week, serves it on a loopback port, and compares 50 public objects byte for byte with what the other box serves now; a seventh `health.py` check fails on a failed or stale drill. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | H | Keyed deletion vectors | A deletion vector whose entry has a key, as Iceberg 1.12 writes it, read with that key and applied in merges; a v3 table's rewrites write them keyed, as 1.12 does. **Done when:** in the Iceberg 1.12 check, Java deletes rows of an encrypted v3 table with deletion vectors, compaction applies them, and Java reads the rows left |
   | I | Snapshot management and unreferenced file removal of encrypted tables | Both jobs run on tables their engine encrypts, 1.10's and 1.12's: snapshots expire by the table's settings, the files no snapshot names are removed, and a wrapped key no kept snapshot or key needs is removed from `encryption-keys` (Iceberg 1.12's own expiry
removes none, found in ADR-0175's reading: this is the server's choice, made there). Reading manifests with their keys, as compaction does. **Done when:** in both Java checks, an encrypted table compacted here then has its old snapshots expired and their files removed, Java reading the same rows after, its keys fewer |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164 to 0172 hold. A backup is only worth the restore it gives; five releases
     (0.4.0 to 0.8.0) have changed the store since the one restore, by hand; and it is small.
   - **If the owner prefers a feature, I:** without it, an encrypted table that compaction here makes smaller in files
     grows without end in storage and keys, since nothing removes what compaction replaced. It finishes what M52 to M54
     began, more than H, whose tables are only those 1.12 writes with deletion vectors.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C or D:** no client has asked for C; D waits for a migration.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3 (Sundays at 04:00; 50 public objects; `nice 10`,
   `--cpus 2`, no drill under 20 % free, an hour at most; the image the box runs; `drill.json`; the deployment's
   copies the owner's, cee-proxy-69 told).

## For the owner to decide

- **Which item is M55:** A (recommended), B, C, D, H or I.
- **If B:** which outside service.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week.
- **If I is chosen:** an encrypted table is maintained here as a plain one is, but for replication.
