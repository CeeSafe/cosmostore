# ADR-0170: M53 proposed

**Status:** decided, 5 Dec 2026: M53 is F, deletes in engine-encrypted tables (the owner: "F."), designed in
ADR-0171. Proposed the same day, after M52 was closed (the owner: "Go ahead and propose M53").

## Context

- **M52 closed** (ADR-0169, `v0.6.0`): compaction reads and writes tables Iceberg Java 1.10 encrypts itself, under
  16- and 32-byte keys.
  - **In such a table, compaction only merges.** A partition whose delete files are encrypted is left as it is, and
    neither joins nor delete rewrites run, since both would write in the clear.
  - **Tables whose keys a KMS wraps** are left as M51 leaves them. Iceberg 1.10's REST catalog calls no KMS, so no
    engine here writes one yet.
- **Production:**
  - both boxes run `0.4.0`; `0.5.0` and `0.6.0` go there only by the owner's choice, through the deployment
    repository;
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
  - This repository's part ends at the published image and the files the deployment copies (`deploy/health.py`,
    `backup.sh`, their units).
- **Still open, as in ADR-0168:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec. A copy that arrives whole but
    does not restore goes unseen until a restore is needed.
  - **B, a second route for the alerts** (the M49 exit review's I1). Every mail goes through hanan's mail server and
    cee-proxy.
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
- **New since:** M52's two parts left (above), as F and G.
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3 and N2;
  - M48: M8 and three nits;
  - M49: I1 and three nits;
  - M50: two nits;
  - M51: one nit;
  - M52: N3 (an encrypted input decrypted twice) and N4 (a keyed table whose files have no keys gets plain output).

## Decision (proposed)

1. **M53 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A. `deploy/drill.sh` and its timer: each box restores the newest copy it holds from the other every week, serves it on a loopback port with no network, and compares 50 public objects byte for byte with what the other box serves now. It then removes what it made. A seventh check in `health.py`, `drill`, fails when the last drill failed or is over 8 days old. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed through the deployment repository, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | F | Deletes in engine-encrypted tables | Encrypted delete files (position deletes, deletion vectors, equality deletes) read with their keys; joins and delete rewrites run in such a table, writing everything encrypted under new keys. **Done when:** in the Iceberg Java check, Java deletes rows from an encrypted table, compaction applies them, and Java reads the remaining rows and row ids, with nothing in the clear but manifest lists and metadata |
   | G | KMS-wrapped keys | As ADR-0168 E: the table's KMS named in a table property, its keys unwrapped. **Done when:** an engine writes such a table through a REST catalog, which none does yet |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164, 0166 and 0168 hold.
     - A backup is only worth the restore it gives, and the boxes hold the owner's customers' tax invoices.
     - It is small: M48's drill exists, `health.py` mails a failed check, and the deploy is a copy into the
       deployment repository.
     - It has been passed over three times for features; each milestone since has added code that a restore must
       carry back.
   - **If the owner prefers a feature, F:** it finishes what M52 began. M52's readers, sealers and Java check carry
     over, so it is about four slices. An engine-encrypted table with deletes is now only merged where it has none.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C, D or G:** no client has asked for C, D waits for a migration, and G waits for an engine.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.
   - **When:** Sundays at 04:00 box time.
   - **The sample:** 50 public objects from the copy's own listing.
   - **The limits:** `nice 10`, `--cpus 2`, no drill under 20 % free, an hour at most.
   - **The image:** the one the box runs.
   - **The result:** `drill.json`, which `health.py` reads.
   - **What this repository delivers:** the script, its units, the health check and CI's drill. The deployment's copies
     are the owner's, with the owner's OK; cee-proxy-69 is told, since `health.py` and the units change.

## For the owner to decide

- **Which item is M53:** A (recommended), B, C, D, F or G.
- **If B:** which outside service.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week. A drill that
  fails reaches the owner as any other failing check.
- **If F is chosen:** compaction does in an engine-encrypted table all it does in a plain one, but for KMS-wrapped keys.
