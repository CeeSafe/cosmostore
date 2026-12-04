# M49 exit review: being told when production is wrong (4 Dec 2026)

**M49's exit (ADR-0163):**
- **Each box checks itself every 15 minutes:** the server, the journal, the last backup and its run, the copy
  received from the other box, the free space on `/data`, and the log's bad lines.
- **It mails the owner on each change** through the mail server's transactional API: again every 24 h while a check
  fails, and a weekly summary on Mondays.
- **Each result is also a JSON line** under `cosmostore.<box>.health.<check>`, for a NATS publisher later.
- **Both boxes run `v0.3.0`** with the checks on. A drill by settings gave six mails, all `delivered`.

## The review

An independent, read-only review of `4c6eb12..655b35f`, against ADR-0163 and AGENTS.md. It found 4 important
findings, 8 minor ones and 7 nits, and checked these as fine:
- **The token:** it goes in a header only; it is not in argv, the JSON lines or a mail.
- **Commands:** no shell, and the `{since}` it fills is a time the script writes itself.
- **The state:** its directory is 0700, and it is written atomically.
- **The state machine:** first run, failure, reminder, cleared, unknown, and a mail not sent changing nothing.
- **The copy check:** complete only with its `BACKUP`, which rsync sends last.
- **The backup check:** the backup's age and the unit's last result together.
- **The rest:** `newestBackup` on a worker thread, the stats only for long-term keys, and the test count.

| | Finding | Fixed |
|---|---|---|
| I1 | Every mail goes through hanan (`mail.murshisoft.com`). If hanan, its mail server or cee-proxy is down, neither box can mail, so binfadel's "copy" alert about a dead hanan is lost too. The ADR's "a box that stopped sending is seen within a day" is wrong for hanan | **Kept, for the owner:** a second route needs an outside relay or a dead-man's switch, which the owner chooses. Meanwhile the weekly summary's silence is the sign (the runbook says so), and the ADR's consequence is corrected |
| I2 | The log check could mail every 15 minutes: `ended short` also matches a client's own cut-off (a write or last flush to the client failed), and a replica refused repeats on every retry | Client-side cut-offs are left out. Each kind of bad line is mailed at most once per 24 h with its count, the rest counted until then. Tests: the same kind again within a day, no mail; a client's cut-off, no mail |
| I3 | A mail not sent left the run's exit status 0, so systemd showed nothing, and a failed weekly summary was never tried again | A run whose mail is not sent exits 1. The summary's unit has `Restart=on-failure` every 15 minutes. Test: the API refusing makes the run fail |
| I4 | A run that hangs (DNS, a dripping proxy) blocked every later one, the oneshot units having no time limit | `TimeoutStartSec=5min` on both units |
| M5 | `docker logs` failing read as "no bad line", and the window moved on | A failing log command is `unknown`, and the window stays. Test |
| M6 | `record()` (the JSON lines) ran before the mail, so a full disk could crash the run before it mailed | Its error is printed and the run goes on |
| M7 | An unexpected value (stats that are not an object, bad UTF-8) could crash the whole run | Every check is guarded (an exception gives `unknown`), and the output is decoded with `errors="replace"` |
| M8 | A check stuck at `unknown` was never mailed | `unknown` for 24 h is mailed as failing ("cannot be told for …"), then cleared. Tests |
| M9 | The log window began at the run's start, not at the read's | The next run reads from when this run's read began. A line may be read twice, never lost. Test |
| M10 | A backup directory error failed the whole stats answer (hiding the journal), and a lock error said `journalFailed: false` | `lastBackup` null with `lastBackupError`, and `journalFailed` null when it cannot be told (0.3.1). `health.py` reads both |
| M11 | A server slow every other run alternated FAILING and cleared | The stats are asked a second time after 5 s before the server is failing |
| M12 | Tests not written: the window, a failed log command, unknown, the journal failing | The first three are written (31 checks now). The journal cannot be made to fail without harm; its reading of the stats is the server check's |
| Nits | The ADR named `health.sh` and `state`; the summary lacked the copies' ages; `Persistent=` on the 15-minute timer did nothing; `b["name"]` unguarded | Fixed. Kept: a copy dated in the future by the peer's clock; a misnamed backup unit reads "success" (its age check still holds); only `/data` is watched, not `/` |

## How the fixes were checked

- `deploy/health_test.sh`: 31 checks.
- `ceesafec check` and `fmt --check` are clean; the tests and the smokes pass (below).

## Deployed (4 Dec 2026)

- **`v0.3.1`** (tag of `463f4e6`, its release run green, `ghcr.io/ceesafe/cosmostore:0.3.1`) runs on both boxes
  since 08:15Z, by the runbook's steps: healthy, opened in 2.9 s (hanan) and 0.3 s (binfadel), and anonymous HEAD and
  GET of public invoice PDFs all 200 (HEAD p50 0.12 and 0.13 ms).
- **The reviewed `health.py` and its four units** are installed on both, the old script kept as
  `health.py.bak-pre-review`. systemd shows the 5-minute limit and the summary's restart every 15 minutes. A run by
  hand gave all six checks `ok` on each box, exit 0.

**Accepted** (4 Dec 2026, the owner: "I accept ADR-0163"), with I1 kept: no second route was chosen, so the missing
Monday summary is the sign that the alerts broke.
