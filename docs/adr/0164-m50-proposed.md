# ADR-0164: M50 proposed

**Status:** decided, 4 Dec 2026: M50 is D, Iceberg v3's remaining parts (the owner: "D."), designed in ADR-0165.
Proposed the same day, after M49 was closed (the owner: "Go ahead with M50").

## Context

- **M49 closed** (ADR-0163):
  - each box checks itself every 15 minutes and mails the owner on a change, with a weekly summary on Mondays;
  - both boxes run `v0.3.1`;
  - every 02:30, each box backs up its store and sends it to the other (M48, ADR-0161).
- **A copy has been restored only once.**
  - **What the checks prove:** M49's copy check proves that a copy arrived whole: its `BACKUP` file is there and it is
    under 26 h old.
  - **What they do not prove:** that the copy restores, opens and serves what production serves.
  - **The one proof:** M48's drill (`/root/cosmostore-backup/drill.sh`, run once by hand on 3 Dec) restored each copy
    and compared 50 public invoice PDFs byte for byte.
  - **What could break it unseen:** a bug in a later release's backup, a disk error on the receiving box, or rsync
    linking a damaged file from the previous copy. Any of these would go unseen until the day a restore is needed.
  - **What a drill costs:** `cosmostore restore` hard-links the copy's files where it can, so a drill takes no space
    beyond the open's own writes.
- **The alerts have one route** (the M49 exit review's I1, kept). Every mail goes through hanan's mail server and
  cee-proxy. If hanan is down, neither box can mail, and only the missing Monday summary says so.
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3 and N2;
  - M48: M8 and three nits;
  - M49: I1 and three nits.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C), still waiting for an engine that writes them;
  - a Glue Data Catalog (ADR-0141);
  - `ExistingObjectReplication` (ADR-0077: NotImplemented).

## Decision (proposed)

1. **M50 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Restore drills on a timer | Each box restores the newest copy it holds from the other box every week, onto its own `/data` and with no network. It opens the copy, checks it, serves it on a loopback port, and compares a sample of public objects byte for byte with what the other box serves now. It then removes everything the drill made. The result is a seventh check in `health.py`, `drill`, which fails when the last drill failed or is over 8 days old, and is mailed as the others are. The weekly summary names the last drill. **Done when:** a drill runs on each box from its timer and passes, and a drill made to fail (a damaged copy in a test directory) is mailed |
   | B | A second route for the alerts | The alerts can still reach the owner when hanan, its mail server or cee-proxy is down. Either binfadel mails through a relay outside hanan, or an outside dead-man's switch is pinged by each run and alerts when the pings stop. **Done when:** with hanan's mail API made unreachable from binfadel (a drill by settings), binfadel's alert still reaches the owner |
   | C | `ExistingObjectReplication` | As ADR-0162 B |
   | D | Iceberg v3's remaining parts | As ADR-0158 B |
   | E | A Glue Data Catalog | As ADR-0158 C |

2. **The recommendation is A.**
   - **Why A:**
     - A backup is only worth the restore it gives, and the boxes hold the owner's customers' tax invoices.
     - Today a copy that arrives whole but does not restore goes unseen.
     - A is small: M48's drill already exists, and `health.py` already mails a failed check.
   - **Why not B first:** B needs an outside service the owner chooses: a relay account, or a dead-man's switch such as
     healthchecks.io. Its gap shows only when hanan is down, which the owner would also learn from ZATCA's invoice
     links. B can follow as a small milestone once the owner names the service.
   - **Why not C, D or E now:** as before. No client has asked for C, D waits for an engine, and E waits for a
     migration.
3. **For A, the questions the design ADR answers:**
   - **When:** weekly, on Sunday at 04:00 box time, after the 02:30 backups have arrived.
   - **The sample:** how many objects to compare (50, as M48's drill), and from where. The keys come from the copy's
     own listing of public buckets, not a file kept by hand, so new invoices are sampled too.
   - **The limits:**
     - **CPU and I/O:** a drill runs at `nice 10` and `--cpus 2`, as M48's did;
     - **Space:** the drill stops before it starts when `/data` has under 20 % free;
     - **Time:** a drill is ended after an hour.
   - **The image:** a drill restores with the image the box runs, so it also checks that the current release reads
     the copy.
   - **How the result reaches `health.py`:** a small result file, `drill.json`, that the drill writes and the check
     reads.
   - **The boxes:** the drill's timer and script are installed with the owner's word, per box.

## For the owner to decide

- **Which item is M50:** A (recommended), B, C, D or E.
- **If B, now or later:** which outside service, a mail relay or a dead-man's switch.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:**
  - each copy is proved to restore and to serve what production serves, every week, on both boxes;
  - a drill that fails reaches the owner as any other failing check.
