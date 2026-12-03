# M48 exit review: backups of a running server (3 Dec 2026)

**M48 closed, 3 Dec 2026** (the owner: "Yes, I accept ADR-0161 and close M48"), with ADR-0161 accepted.

**M48's exit (ADR-0161):**
- **`serve --backup-dir` takes a backup without stopping:** hard links to its checkpoint, the segments before it and
  the extents it names, under a hold that keeps them from removal. A backup is complete once its `BACKUP` is whole.
- **`cosmostore restore`** checks a backup and restores it, then checks the new store as `fsck` does.
- **Each box sends its backup to the other every night** (`deploy/backup.sh`, `cosmostore-backup.timer`), as a
  `cosmobackup` user limited by rrsync. 7 daily and 4 weekly copies are kept there.
- **Both boxes run `v0.2.0`.** Both restore drills passed: each box's copy restored on the other, checked, served,
  and 50 of 50 sampled invoice PDFs byte for byte.

## The review

An independent, read-only review of `5ca9597..d17126f`, against ADR-0161 and AGENTS.md. It found 2 important
findings, 8 minor ones and 7 nits, and checked these as fine:
- **Consistency:**
  - The hold is set under the lock before the checkpoint fixes its LSN, and the uploads' extents are noted at the
    job's start.
  - On the path with nothing new since the last checkpoint, the replay segment holds no records, so its header is
    right.
  - Raft stores are refused.
- **The hold:** every unlink of an extent or a segment honours it, or cannot name a checkpointed file; a link to a
  file removed early fails the backup.
- **Gate and lock:** one order everywhere; every error path ends the hold; `endStrayHold`'s reasoning holds; the
  running flag's drop does no I/O.
- **Durability:** the syncs before and after `BACKUP`, and `trackLinked` against the crash model.
- **Restore:** it copies the replay segment, and no store path writes a sealed file in place.
- **The rest:** the API's checks and codes, the retention algorithm, and strict host keys.

| | Finding | Fixed |
|---|---|---|
| I1 | `backup.sh` named the previous copy `--link-dest=../<name>`, which rrsync refuses. The first runs had no previous copy, so every run from the second on, from 4 Dec at 02:30, would have failed. `backup_test.sh` used a local destination, without rrsync | `--link-dest=/<name>` for a remote destination: rrsync anchors a leading `/` at its restricted root (checked in both boxes' rrsync). `backup_test.sh` now runs twice through rrsync, with an "ssh" that runs it as `authorized_keys` does; the old `..` fails it. Installed on both boxes, and a second run by hand on each linked to the first: binfadel's in 6 s, hanan's in 41 s |
| I2 | One failed check of a copy's `BACKUP`, each over a connection of its own with errors dropped, counted that copy incomplete, and retention's `--delete` removed it | One listing (`rsync -r --list-only`, the copies and their `BACKUP`s), and the run stops on any listing error. Retention removes only what that listing showed, by name, either complete and past retention or without a `BACKUP`; everything else is excluded |
| M1 | A pruning error after `BACKUP` was synced failed the backup, and its abandon removed the backup just completed | Pruning's errors no longer fail it; the next backup prunes. The once-sweep, which now prunes, fails with the old code |
| M2 | `restore` trusted `BACKUP`'s names (`../x`), and with no `segment` line it took segment 0, so it would have linked the real replay segment | Only `ckpt-<16 hex>.ck` and `seg-<16 hex>.cj` are taken, and only extent names in `extents/`. The `lsn` and `segment` lines are required, and the replay segment must be listed. A test doctors `BACKUP` four ways |
| M3 | A failed restore left a partial directory, which a retry refused and someone might serve | The target is removed on any failure after it is made |
| M4 | Pruning had no sync between removing a backup's `BACKUP` and the rest. Pruning was never swept, since the sweep kept two | `BACKUP` is unlinked and its directory synced first. The sweeps now keep one, so each round's backup prunes an older one under faults |
| M5 | Names come from the wall clock and pruning sorted by name: a clock stepped back made the new backup the "oldest" | Sorted by LSN, then time; a test |
| M6 | A cancelled backup could leave the index's snapshot on until the next due checkpoint | `endStrayHold` also ends a snapshot no job is writing (`endStaleSnapshot`), with the gate held |
| M7 | `--backup-dir` on another volume failed every backup with a 500 | `serve` checks it at start: a probe file linked into it, then both removed; another volume stops `serve` with a line. A test |
| M8 | BackupBusy (409) also covers "stopping" and a name taken | Kept: each is rare, and a retry answers it |
| Nits | `BACKUP_KEEP` took `MAINTAIN_EVERY_MS`'s comment; an `Fs.exists` error read "exists already"; `GET backups` was open to any long-term key; the runbook said a backup always writes a checkpoint | Fixed. Kept: a `BACKUP` over 1 MiB reads as incomplete (about 117 files now); a local DEST with `:` (only `user@host:` is remote now); the admin's stderr in the FAILED line |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean.
- 13 backup tests pass, the sweeps now pruning. Two mutants each fail a test:
  - a pruning error that fails the backup;
  - `..` in `--link-dest` (in `backup_test.sh`).
- `deploy/backup_test.sh`: 18 checks, two of them through rrsync.
- On the boxes: `backup.sh` with I1 and I2 fixed is installed, and a second run on each linked to the first.

**For the owner:**
- M1 to M7 are in the binary. They reach the boxes with the next release (`v0.2.1`), a deploy as today's.
- Then accept ADR-0161 and close M48.
