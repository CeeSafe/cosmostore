# ADR-0162: M49 proposed

**Status:** decided, 3 Dec 2026: M49 is A, by mail only and ready for NATS later (the owner: "A with mail only, ready
for NATS later."), designed in ADR-0163. Proposed the same day, after M48 was closed (the owner: "Go ahead with M49").

## Context

- **M48 closed** (ADR-0161): each box backs up its running store every night at 02:30 and keeps the other box's
  copies (7 daily, 4 weekly); both restore drills passed. Both boxes run `v0.2.1`.
- **Nobody hears when something goes wrong.**
  - **A failed backup** writes one `FAILED` line to the box's journal (`journalctl -u cosmostore-backup`), and
    nothing else. The first anyone learns of a week of failed backups is the day a restore is needed.
  - **The other signals are also lines no one reads:**
    - the journal failing (the store then refuses writes);
    - a GET ended short (M44's line);
    - a replica marked FAILED;
    - the upkeep failing;
    - a volume filling up. Each box's backups and the other box's copies now share `/data` with the store.
  - **A box that stops sending** (powered off, its timer disabled, its key gone) leaves no line at all. Only the
    receiving box could notice that the copies stopped arriving.
  - Neither box runs a monitoring stack. hanan runs the owner's mail server (`mailserver-new`), so mail needs no
    outside service.
- **Kept from earlier milestones, with their reasons:**
  - M46: M2, M3, N2;
  - M48: M8 (one 409 for several rare cases) and three nits.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C), still waiting for an engine that writes them;
  - a Glue Data Catalog (ADR-0141).
  - `ExistingObjectReplication` (ADR-0077: NotImplemented), which copies a bucket's objects from before its rule.

## Decision (proposed)

1. **M49 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | Being told when production is wrong | Each box checks itself on a timer and mails the owner when a check fails, once per problem, and again when it clears. The checks: the server answers and its journal has not failed; the last backup is under 26 h old; the newest copy *received from the other box* is under 26 h old (a box that stopped sending is seen by its peer); `/data` has at least 15 % free; no new ended-short, replica-FAILED or upkeep-failure line since the last check. The stats endpoint reports the last backup's name and time. Plus one weekly summary, so silence means "all well" and not "the alerts broke". **Done when:** each check, made to fail on a box (a stopped timer, a full test volume, a stopped server), reaches the owner's mailbox within an hour, and its clearing too |
   | B | `ExistingObjectReplication` | A rule that copies a bucket's objects from before it, as S3 Batch Replication does, on `serve` and on a cluster. **Done when:** the CLI's rule copies a bucket's existing objects to another endpoint, each `COMPLETED`, in CI |
   | C | Iceberg v3's remaining parts | As ADR-0158 B |
   | D | A Glue Data Catalog | As ADR-0158 C |

2. **The recommendation is A.**
   - **Why A:**
     - M48's backups are only worth what someone notices when they stop.
     - The boxes hold the owner's customers' tax invoices, and today every failure is silent.
     - A is small: shell checks, the mail server already on hanan, one field in the stats.
   - **Why not B:** it is a feature no client has asked for. The boxes' buckets are already copied whole, nightly,
     by M48.
   - **Why not C or D now:** as before, C waits for an engine and D for a migration.
3. **For A, the questions the design ADR answers:**
   - **Where the mail goes,** and from which address: the owner's mailbox, through hanan's mail server (binfadel as
     an authenticated client of it), or another relay the owner names.
   - **The checks' thresholds:** 26 h for a backup or copy, 15 % free on `/data`, a check every 15 minutes.
   - **How the log lines are watched:** `docker logs --since` the last check, read for the known lines.
   - **How the stats report backups:** the last backup's name and time, so the checks and cee-proxy's Storage page
     can show them.
   - **The boxes:** the timers and the mail account are operations, done with the owner's word, per box.

## For the owner to decide

- **Which item is M49:** A (recommended), B, C or D.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:**
  - a failed backup, a box that stopped sending, a filling volume, a failed journal and the other known bad lines
    each reach the owner within the hour;
  - a weekly mail says all is well.
