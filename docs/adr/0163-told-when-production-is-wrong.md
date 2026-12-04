# ADR-0163: being told when production is wrong (M49)

**Status:** accepted, 4 Dec 2026 (the owner: "I accept ADR-0163"), with the M49 exit review's I1 kept (no second
route for the mail). Proposed 3 Dec 2026; the owner named the address to mail, and its defaults stand as proposed (the owner
changed none). The address is kept in the boxes' `health.conf` only, not in this public repository. M49 is ADR-0162's
item A, by mail only, ready for NATS later (the owner: "A with
mail only, ready for NATS later. Our mailserver has transactional email feature so send mail transactionally.").

## Context

- **What can go wrong unseen** (ADR-0162): the nightly backup or its copy fails; a box stops sending (powered off,
  its timer or key gone); `/data` fills; the journal fails, after which the store refuses writes; the upkeep fails; a
  GET ends short. Today each is at most a line in a journal or a container's log.
- **The owner's mail server** runs on hanan (`/mailserver-new`, `mail.murshisoft.com`). Its transactional API is
  Postmark's:
  - `POST https://mail.murshisoft.com/postmark/email` with `X-Postmark-Server-Token` and a JSON message (From, To,
    Subject, TextBody, Tag);
  - the answer carries a `messageID` and `errorCode` 0; each message's events are kept 45 days;
  - From must be in one of the server's domains, and the message is DKIM-signed with that domain's key.
  - It is on: a request without the token answers 401. The token is `COSMOMAIL_POSTMARK_TOKEN` in hanan's
    `/mailserver-new/.env`.
- **nats-ceesafe** (asked of its session, 3 Dec 2026) is not for these boxes yet: no lame duck, no enforced limits,
  no soak or security review, no release. So the checks' results are shaped as NATS messages, for a later move, but
  go by mail.
- **What the server's logs say,** the lines a check looks for:
  - `cosmostore: the journal failed`;
  - `cosmostore: maintenance failed: `;
  - `cosmostore: a backup failed: `;
  - `ended short` (M44);
  - `cosmostore: a replica was refused` (replication, ADR-0077).
  The stats endpoint does not yet say whether the journal failed, nor the last backup.

## Decision (proposed; the defaults are marked)

1. **The stats say what a check needs** (in the binary, `v0.3.0`). `GET /_cosmostore/stats` gains:
   - `journalFailed`, true once the journal has failed;
   - `lastBackup` (the newest complete backup's name and its time, or null);
   - `backupDir`, whether `--backup-dir` is set.
2. **`deploy/health.py <config>`** (as built; `health.sh` here first) runs on each box every 15 minutes *(default)*, from `cosmostore-health.timer`.
   Each check gives `ok` or `fail` with a line of detail:
   - **server:** the stats answer through the container, within 10 s;
   - **journal:** `journalFailed` is false;
   - **backup:** `lastBackup` is under 26 h old *(default)*, and the last `cosmostore-backup.service` run ended in
     success;
   - **copy received:** the newest complete copy from the other box, in `/data/cosmostore-copies/<peer>/`, is under
     26 h old. This is how a box that stopped sending is seen: by its peer;
   - **disk:** `/data` has at least 15 % free *(default)*;
   - **log:** no `the journal failed`, `maintenance failed`, `a backup failed`, `ended short` or `a replica was
     refused` line since the check before (`docker logs --since`). Such a line fails the check for that run, with the lines as its detail.
   Each result is also one JSON message, `{"box", "check", "status", "detail", "at"}`, written as a line under the
   subject `cosmostore.<box>.health.<check>`. A later NATS publisher can take the same lines. Nothing else changes
   for that move.
3. **A mail when a check's state changes,** and only then *(default)*. It goes out when a check goes from ok to fail
   (`[cosmostore hanan] FAILING: backup`) and when it clears (`[cosmostore hanan] cleared: backup`).
   - A check still failing is mailed again every 24 h *(default)*, so it is not forgotten.
   - A **weekly summary** goes out every Monday at 08:00 box time *(default)*: every check's state, the backups and
     copies with their ages, and `/data`'s free space. Its silence would itself be the sign that the alerts broke.
   - **State:** `/var/lib/cosmostore-health/state.json` holds each check's state and when it was last mailed. A mail that
     fails (the API refuses, or cannot be reached) leaves the state as it was, so the next run mails again. Each
     failure is logged to the timer's journal.
4. **The mail goes through the transactional API:**
   - with the token, kept in the box's `health.conf` (mode 600, root's) *(default: the mail server's
     `COSMOMAIL_POSTMARK_TOKEN`)*;
   - **From** `cosmostore-alerts@murshisoft.com` *(default; the owner may name another address in one of the mail
     server's domains)*;
   - **To** the owner's address *(for the owner to give)*;
   - with the tag `cosmostore-health`;
   - each answer's `errorCode` checked, and its `messageID` logged.
   binfadel reaches the API over HTTPS like any client; nothing new is opened on either box.
5. **The proof:**
   - **`deploy/health_test.sh`** runs against a local server and a stand-in for the API, which records what it is
     sent. Each check is made to fail and then to clear:
     - the server stopped;
     - backups and copies made old by a clock the test sets;
     - a free-space threshold above what is free;
     - a log line;
     - a failed backup run.
     The test checks one mail per change, the 24-hour reminder, the weekly summary, a mail the API refuses being
     sent again, and the JSON lines. In CI.
   - A unit test of the stats' new fields.
6. **The boxes,** with the owner's word:
   - `v0.3.0` deployed;
   - `health.sh`, its config with the token, and the timer;
   - **a drill on each box,** by settings, not by harm: thresholds that cannot be met (26 h set to 0, 15 % set to
     100 %) and a wrong port for the server check. Each must reach the owner's mailbox, then clear when the
     settings return. Nothing is stopped.

## Slices

1. **The stats' fields,** with their test; `v0.3.0` tagged once CI is green.
2. **`deploy/health.sh`,** its timer and its config's example, and `deploy/health_test.sh` in CI.
3. **The boxes,** with the owner's word: deploy, install, the drill on each box, and the runbook's "Alerts".
4. **The exit review** (`docs/m49-exit-review.md`).

## For the owner to decide

- **The address the mail goes to.**
- **The defaults:**
  - From `cosmostore-alerts@murshisoft.com`;
  - a check every 15 minutes;
  - 26 h for a backup or copy;
  - 15 % free;
  - a mail on change, again every 24 h while failing;
  - the weekly summary on Mondays at 08:00.
- **Or changes to them.**

## Consequences

- **Each failure in ADR-0162's list reaches the owner within about 15 minutes** of a check seeing it: a backup the
  next morning, a box that stopped sending within a day, and a disk, a journal or a bad line at once.
  - **But only while hanan's mail server can send** (the M49 exit review's I1). Every mail goes through it, so if
    hanan, its mail server or cee-proxy is down, nothing is mailed, and binfadel's alert about a dead hanan is lost
    too. Until a second route is chosen, the weekly summary's absence by Monday noon is the sign.
- **The weekly summary** makes silence mean that all is well.
- **Moving the checks onto NATS** later means publishing the lines it already writes. The mail becomes one
  subscriber.

## As built

- **Slice 1:** `GET /_cosmostore/stats` gains:
  - `journalFailed`;
  - `backupDir`;
  - `lastBackup`: `{name, taken, takenMillis}`, read from the newest backup's `BACKUP` on a worker thread, or null.

  `tools/backup_smoke.sh` checks all three with and without `--backup-dir` (22 checks), and a store test checks
  `newestBackup`. Version 0.3.0. 618 tests and the S3, backup, cluster S3, cluster and stop smokes pass.
- **Slice 2:**
  - **`deploy/health.py`** (Python 3, which both boxes have) holds the six checks, the JSON lines, the state and the
    mail. Its config is `KEY=VALUE` lines.
  - **The log check is one-shot:** its lines are mailed once and the next run does not mail "cleared", since there
    is nothing to clear.
  - **A refusal's reason is read:** the API answers a refusal with a 4xx, and its reason is in the body, which is
    logged.
  - **The units:** `cosmostore-health.timer` every 15 minutes, and `cosmostore-health-summary.timer` on Mondays at
    08:00. Plus `deploy/health.conf.example`.
  - **`deploy/health_test.sh`,** 23 checks, in CI, with a stand-in for the API:
    - the server stopped and started;
    - the disk's threshold;
    - a reminder a day on;
    - backups and copies 27 h old, in one mail;
    - a failed backup run;
    - a bad log line, mailed once with the line;
    - a refused mail sent on the next run;
    - the weekly summary;
    - the JSON lines under `cosmostore.<box>.health.<check>`.
- **Slice 3, the boxes** (the owner: "Ye, go ahead"):
  - **`v0.3.0`** (`288948d`) published, and deployed at 22:40Z on 3 Dec: binfadel then hanan, each healthy in about
    8 s with 0 records replayed. The stats report each box's last backup.
  - **`health.py`** in `/root/cosmostore-health/` on each box. Its `health.conf` (mode 600) holds the mail token,
    piped from hanan's `/mailserver-new/.env` without being printed, and the owner's address.
  - **The first drill failed with 403 at the API:** cee-proxy, in front of the mail server, refuses Python's default
    User-Agent. `health.py` now sends `cosmostore-health/1.0`, and the test checks it.
  - **The drill on each box,** by settings with a state directory of its own, gave three mails per box: `FAILING:
    server, copy, disk`; `FAILING: backup; cleared: server, copy, disk`; `cleared: backup`. All six show
    `delivered` in the mail server's message status.
  - **`cosmostore-health.timer` and `cosmostore-health-summary.timer` are enabled on both;** their first runs found
    all six checks ok on each box.
  - **The runbook gains "Alerts".**
- **Slice 4, the exit review** (`docs/m49-exit-review.md`): 4 important findings, 8 minor and 7 nits.
  - **I2 to I4 and M5 to M11 are fixed:**
    - bad log lines mailed once a day per kind, client-side cut-offs left out;
    - a run whose mail is not sent fails, the summary is retried, and a run is limited to 5 minutes;
    - an unreadable log is unknown, and unknown for a day is mailed;
    - each check is guarded, the server is asked twice, and the stats report what they cannot tell (0.3.1).
  - **I1, the single route through hanan, is the owner's** to choose: an outside relay or a dead-man's switch.
  - `deploy/health_test.sh` has 31 checks.

