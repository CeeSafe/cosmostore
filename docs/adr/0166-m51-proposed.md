# ADR-0166: M51 proposed

**Status:** decided, 4 Dec 2026: M51 is D, v3's encryption keys (the owner: "D."), designed in ADR-0167. Proposed
the same day, after M50 was closed (the owner: "Go ahead with M51").

## Context

- **M50 closed** (ADR-0165): Iceberg v3's remaining parts, released as `v0.4.0`. v3's `encryption-keys` are not done.
- **Production has moved.** Since 4 Dec 2026, both boxes run their services from the owner's deployment repository:
  - one compose project per box, each image pinned by digest;
  - `deploy/health.py`, `deploy/backup.sh` and their units copied into it;
  - every deploy with the owner's OK.
  - **This repository's part ends at the published image.** It hands over a release's digest, and says when one of
    those files changes. The boxes run `0.3.1`.
- **Still open from ADR-0164**, which the owner passed over for D:
  - **A, restore drills on a timer.** A copy has been restored once, by hand, on 3 Dec. Today a copy that arrives
    whole but does not restore goes unseen until a restore is needed.
  - **B, a second route for the alerts** (the M49 exit review's I1). Every mail goes through hanan's mail server and
    cee-proxy.
  - **C, `ExistingObjectReplication`** (ADR-0077: NotImplemented).
  - **E, a Glue Data Catalog** (ADR-0141).
- **New since:** v3's `encryption-keys`, M50's one part left. A table's `encryption-keys` and its files' `key_metadata`
  are Iceberg's own encryption, done by the engine. cosmostore already seals every file of a table bucket with
  server-side encryption (ADR-0126).
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3 and N2;
  - M48: M8 and three nits;
  - M49: I1 and three nits;
  - M50: two nits.

## Decision (proposed)

1. **M51 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | As ADR-0164 A. `deploy/drill.sh` and its timer: each box restores the newest copy it holds from the other every week, serves it on a loopback port with no network, and compares a sample of public objects byte for byte with what the other box serves now. It then removes what it made. A seventh check in `health.py`, `drill`, fails when the last drill failed or is over 8 days old. **Done when:** CI runs the drill against a backup and a deliberately damaged copy, and, once the owner deploys it through the deployment repository, a drill on each box passes from its timer |
   | B | A second route for the alerts | As ADR-0164 B: a relay outside hanan or a dead-man's switch, the owner naming the service |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | v3's `encryption-keys` | The catalog keeps a v3 table's `encryption-keys` (add and remove by the REST updates) and returns them. Compaction leaves alone any file with `key_metadata`, since it cannot read an engine's encryption. **Done when:** Iceberg Java's encrypted v3 table, if its 1.10 writes one through the REST catalog, is made, appended to and read back here |
   | E | A Glue Data Catalog | As ADR-0158 C |

2. **The recommendation is A.**
   - **Why A:**
     - A backup is only worth the restore it gives, and the boxes hold the owner's customers' tax invoices.
     - A is small: M48's drill exists, `health.py` already mails a failed check, and the deploy is now a copy into
       the deployment repository.
   - **Why not B first:** it needs an outside service the owner chooses.
   - **Why not D now:** no engine here writes Iceberg's own encryption through a REST catalog yet. ADR-0126 already
     seals each table's files at rest.
   - **Why not C or E:** no client has asked for C, and E waits for a migration.
3. **For A, the questions the design ADR answers:**
   - **When:** Sundays at 04:00 box time, after the 02:30 backups have arrived.
   - **The sample:** 50 objects from the copy's own listing of public buckets, so new invoices are sampled too.
   - **The limits:**
     - `nice 10` and `--cpus 2`;
     - no drill when `/data` has under 20 % free;
     - an hour at most.
   - **The image:** the one the box runs, so the drill also checks that the current release reads the copy.
   - **How the result reaches `health.py`:** a `drill.json` that the drill writes and the check reads.
   - **What this repository delivers:** the script, its units, the health check and CI's drill. The deployment
     repository's copies and their install are the owner's, done with the owner's OK.

## For the owner to decide

- **Which item is M51:** A (recommended), B, C, D or E.
- **If B:** which outside service.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** each copy is proved to restore and to serve what production serves, every week. A drill that
  fails reaches the owner as any other failing check.
