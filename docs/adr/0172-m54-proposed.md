# ADR-0172: M54 proposed

**Status:** decided, 5 Dec 2026: M54 is G, KMS-wrapped keys (the owner: "G."), designed in ADR-0173. Proposed the
same day, after M53 was closed (the owner: "Go ahead and propose M54").

## Context

- **M53 closed** (ADR-0171, `v0.7.0`): compaction does in a table Iceberg Java 1.10 encrypts what it does in a plain
  one, but for two things Java itself does not give it:
  - **deletion vectors:** Java keeps no key for those it writes in an encrypted table, so no reader can read them;
  - **KMS-wrapped keys:** Iceberg 1.10's REST catalog calls no KMS, so no engine here writes such a table yet.
- **Production:**
  - both boxes run `0.4.0`; `0.5.0` to `0.7.0` go there only by the owner's choice, through the deployment
    repository;
  - each backs up every night to the other, and mails the owner when a check fails (M48, M49).
  - This repository's part ends at the published image and the files the deployment copies (`deploy/health.py`,
    `backup.sh`, their units).
- **Still open, as in ADR-0170:**
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec. A copy that arrives whole but
    does not restore goes unseen until a restore is needed.
  - **B, a second route for the alerts** (the M49 exit review's I1). Every mail goes through hanan's mail server and
    cee-proxy.
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **D, a Glue Data Catalog** (ADR-0141).
  - **G, KMS-wrapped keys** (ADR-0170 G), waiting for an engine.
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3 and N2;
  - M48: M8 and three nits;
  - M49: I1 and three nits;
  - M50: two nits;
  - M51: one nit;
  - M52: N3 and N4;
  - M53: M4 b, f and g, N3 and N4's JSON copies.

## Decision (proposed)

1. **M54 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0168 A. `deploy/drill.sh` and its timer: each box restores the newest copy it holds from the other every week, serves it on a loopback port with no network, and compares 50 public objects byte for byte with what the other box serves now. It then removes what it made. A seventh check in `health.py`, `drill`, fails when the last drill failed or is over 8 days old. **Done when:** CI runs the drill against a good backup and a damaged one, and, once the owner has it deployed through the deployment repository, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | A Glue Data Catalog | As ADR-0158 C |
   | G | KMS-wrapped keys | As ADR-0170 G. **Done when:** an engine writes such a table through a REST catalog, which none does yet |

2. **The recommendation is A.**
   - **Why A:** the reasons of ADR-0164, 0166, 0168 and 0170 hold, and grow with each release.
     - A backup is only worth the restore it gives, and the boxes hold the owner's customers' tax invoices.
     - Four releases (0.4.0 to 0.7.0) have changed the store since the one restore, by hand, on 3 Dec; a deploy of
       any of them is a change a drill would cover.
     - It is small: M48's drill exists, `health.py` mails a failed check, and the deploy is a copy into the
       deployment repository.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not C, D or G:** no client has asked for C, D waits for a migration, and G waits for an engine. With M53
     done, the Iceberg work has no item left that does not wait for something outside this repository.
3. **For A, the questions the design ADR answers:** as ADR-0168 §3.
   - **When:** Sundays at 04:00 box time.
   - **The sample:** 50 public objects from the copy's own listing.
   - **The limits:** `nice 10`, `--cpus 2`, no drill under 20 % free, an hour at most.
   - **The image:** the one the box runs.
   - **The result:** `drill.json`, which `health.py` reads.
   - **What this repository delivers:** the script, its units, the health check and CI's drill. The deployment's copies
     are the owner's, with the owner's OK; cee-proxy-69 is told, since `health.py` and the units change.

## For the owner to decide

- **Which item is M54:** A (recommended), B, C, D or G.
- **If B:** which outside service.
- **Apart from M54:** whether to report Iceberg 1.10's two gaps upstream (a deletion vector written in an encrypted
  table keeps no key; the generic reader opens delete files without their keys). A report is public, so it is the
  owner's to send; it can be drafted here from ADR-0171's slice 1.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week. A drill that
  fails reaches the owner as any other failing check.
