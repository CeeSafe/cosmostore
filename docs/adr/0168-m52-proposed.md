# ADR-0168: M52 proposed

**Status:** decided, 4 Dec 2026: M52 is E, compaction of engine-encrypted tables (the owner: "E."), designed in
ADR-0169. Proposed the same day, after M51 was closed (the owner: "Go ahead with M52").

## Context

- **M51 closed** (ADR-0167): the catalog keeps a v3 table's own encryption keys, and no maintenance job reads a table
  its engine encrypts. With M50 (ADR-0165), Iceberg v3 is done here, but for compacting an engine-encrypted table.
- **Production:**
  - both boxes run `0.4.0`, deployed on 4 Dec 2026 through the owner's deployment repository;
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
  - This repository's part ends at the published image and the files the deployment copies (`deploy/health.py`,
    `backup.sh`, their units).
- **Still open, as in ADR-0164 and ADR-0166:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec. A copy that arrives whole but
    does not restore goes unseen until a restore is needed.
  - **B, a second route for the alerts** (the M49 exit review's I1). Every mail goes through hanan's mail server and
    cee-proxy.
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
- **New since:** compacting an engine-encrypted table (M51's one part left). It would need the table's KMS, and no
  engine here writes such a table through a REST catalog yet.
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3 and N2;
  - M48: M8 and three nits;
  - M49: I1 and three nits;
  - M50: two nits;
  - M51: one nit.

## Decision (proposed)

1. **M52 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0166 A. `deploy/drill.sh` and its timer: each box restores the newest copy it holds from the other every week, serves it on a loopback port with no network, and compares 50 public objects byte for byte with what the other box serves now. It then removes what it made. A seventh check in `health.py`, `drill`, fails when the last drill failed or is over 8 days old. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed through the deployment repository, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | E | Compaction of engine-encrypted tables | The table's KMS named in a table property; its keys unwrapped, its files read and its merges written encrypted as Iceberg Java's `StandardEncryptionManager` does. **Done when:** an engine writes such a table through a REST catalog, which none does yet |

2. **The recommendation is A.**
   - **Why A:** it has been recommended twice, and the reasons hold.
     - A backup is only worth the restore it gives, and the boxes hold the owner's customers' tax invoices.
     - It is small: M48's drill exists, `health.py` mails a failed check, and the deploy is a copy into the
       deployment repository.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C, D or E:** no client has asked for C, D waits for a migration, and E waits for an engine.
3. **For A, the questions the design ADR answers:** as ADR-0166 §3.
   - **When:** Sundays at 04:00 box time.
   - **The sample:** 50 public objects from the copy's own listing.
   - **The limits:** `nice 10`, `--cpus 2`, no drill under 20 % free, an hour at most.
   - **The image:** the one the box runs.
   - **The result:** `drill.json`, which `health.py` reads.
   - **What this repository delivers:** the script, its units, the health check and CI's drill. The deployment's copies
     are the owner's, with the owner's OK.

## For the owner to decide

- **Which item is M52:** A (recommended), B, C, D or E.
- **If B:** which outside service.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week. A drill that
  fails reaches the owner as any other failing check.
