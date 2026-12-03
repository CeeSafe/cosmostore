# ADR-0161: backups of a running server (M48)

**Status:** accepted, 3 Dec 2026 (the owner: "Yes, I accept ADR-0161 and close M48"). Proposed 3 Dec 2026; its
defaults taken by the owner ("Go ahead with these defaults."). M48 is ADR-0160's item A (the owner: "A.").

## Context

- **Nothing backs up the two boxes' stores** (ADR-0160):
  - hanan: 92 GB, 1.1 M versions of ZATCA's objects;
  - binfadel: 15 GB.
  Each `/data` volume has room for several backups and for the other box's backups (683 GB and 395 GB free).
- **What a store is on disk** (`serve`):
  - **A checkpoint** (`ckpt-<L>.ck`, ADR-0005) holds the whole state after LSN L: buckets, and every version with
    its locator. A checkpoint commits the staged batch and seals the active segment S. So every record up to L is in
    a segment before S, and every write acknowledged before it began is in it (ADR-0001: a write is acknowledged
    only once its batch is synced).
  - **Sealed segments** are never written again. Compaction deletes whole segments, never edits one (ADR-0005
    §10). The inline payloads a checkpoint's locators name are in segments before S.
  - **Extents** (`ext-<id>.ce`) are written once and only ever unlinked, when their version is dead and no reader
    pins them (`reapExtents`, ADR-0007). An extent that is unlinked while another name of it exists keeps its bytes.
  - So a checkpoint, the segments before its S, and the extents it names are a store as of L. These files never
    change in place, so a hard link to each is a consistent copy, taken while the server writes. This is the
    cluster's snapshot (ADR-0058 §9), plus extents.
- **CeeSafe 0.95.46 has hard links:** `File.link` (CeeSafe ADR 0255). Its new name is durable once its directory is
  synced.
- **The admin API** (`/_cosmostore/...`, ADR-0054) takes any signed key. `cosmostore admin` signs with a credentials
  file's first key.
- **`fsck <dir>`** checks a store offline.

## Decision (proposed; the defaults are marked)

1. **A backup is a directory of hard links, taken by the server** *(default)*.
   - `serve --backup-dir <dir>` names where backups go. It must be on the store's volume, since a link cannot cross
     volumes. On both boxes it is `/data/cosmostore/backups`, beside `data/`.
   - Each backup is `<backup-dir>/<UTC time>-<L>/`, holding:
     - `ckpt-<L>.ck`;
     - the segments before its S;
     - `extents/`, holding the extents the checkpoint names;
     - `BACKUP`: L, the time, `cosmostore`'s version, and each file's name and size.
   - Such a directory opens as a store: `serve` or `fsck` on it work as on the original.
   - **Taking one:**
     1. take a checkpoint (the usual stepped one, ADR-0028), which gives L, S and the versions;
     2. under the store's lock, link the checkpoint and the segments before S (hundreds of files, milliseconds);
     3. without the lock, link the extents in steps, while a **backup hold** stops two things:
        - `reapExtents` unlinking an extent that died after L (it defers them all, then reaps when the hold ends);
        - compaction deleting a segment before S;
     4. sync every directory of the backup, then write `BACKUP`, sync it, and sync the backup's directory again.
        No directory is renamed (as built; slice 1).
     - A backup is complete only once its `BACKUP` is whole, ending with its `end` line. A crash or error leaves a
       directory without one, which is never listed and which the next backup removes.
   - **The cost:** about 280,000 links on hanan, a few seconds, and no bytes written but the checkpoint's. A backup
     keeps the extents it names on disk until it is removed, so the store's deletes free their space only then.
     The store's own space accounting does not count a backup.
   - **The rule kept:** the I/O goes through `Fs` (a `link` added there, with the crash model tracking a link as
     durable only after its directory's sync, as for a rename). Store calls go through `Async.blocking`.
   - *The other way:* a copy of every file, or one archive. That works across volumes, but means 92 GB written per
     backup on hanan. The off-box copy (§3) already gives a second volume.
2. **The API and the CLI:**
   - `POST /_cosmostore/backup` takes one and answers its name, L, file count and bytes, when it is done.
   - `GET /_cosmostore/backups` lists them.
   - `cosmostore admin <endpoint> <credentials-file> backup | backups` calls them.
   - **Only the credentials file's first key** may take a backup *(default)*, as only it signs a cluster's own
     calls. Any other signed key gets AccessDenied.
   - **One backup at a time.** A second one, while one runs, is 409 (OperationAborted).
   - **`--backup-keep <n>`** (default 2) removes the oldest backups past n, after a new one completes. Local
     backups are for a quick restore; the off-box copies are the ones kept long.
   - `serve` without `--backup-dir` answers 501 NotImplemented, and so does `node` (no cluster is in production;
     a cluster's backup is its own design).
3. **Off the box: rsync to the other box, kept there by date** *(default)*. `deploy/backup.sh` runs on the host
   from a timer:
   1. `docker exec cosmostore cosmostore admin http://127.0.0.1:<port> /data/cosmostore/credentials backup`;
   2. `rsync -aH --link-dest=<the previous copy>` of the new backup to the other box. Extents that both copies hold
      are linked there too, so each day sends only the new extents, and the receiving side keeps one copy of each
      extent across all its backups;
   3. on the other box: keep 7 daily and 4 weekly copies *(default)*, and remove the rest;
   4. log one line per run, and exit non-zero on any failure. The timer's journal shows it.
   - **The transport:** SSH as a dedicated user, `cosmobackup`, on the receiving box. Its `authorized_keys` entry
     allows only `rrsync` into `/data/backups/<sending box>`, from the sending box's address.
   - **The schedule:** daily at 02:30 box time *(default)*, a quiet hour.
   - *The other way:* `ExistingObjectReplication`, with each box's buckets replicated continuously to the other.
     That copies deletes too, so it is not a backup by itself, and it is more to build.
4. **Restoring:**
   - `cosmostore restore <backup> <new-store-dir>` checks the backup and copies it into a new directory (links if
     on the same volume). The check is `fsck`'s, plus `BACKUP`'s file list. The server is then pointed at it:
     `command:` in the compose file.
   - The runbook gains "Backups and restores": where they are, how to take one by hand, how to restore, and how to
     run a drill.
5. **The proof:**
   - **Store tests:**
     - a backup while writes go on holds every write acknowledged before it began, and none acknowledged after
       its checkpoint;
     - it opens, and `fsck` passes on it;
     - the fault sweep (ADR-0004) crashes at every step of a backup; afterwards the store opens unchanged, and
       only a complete backup is listed;
     - a dead extent is not unlinked during a backup's hold.
   - **`tools/backup_smoke.sh`,** in CI and in the release's check:
     - PUTs, small and large, keep going while a backup is taken through `cosmostore admin`;
     - the backup is restored and served;
     - every object acknowledged before the backup reads back, byte for byte;
     - `backups` lists it, and `--backup-keep` removes the oldest.
   - **`deploy/backup.sh`** is tested against two local directories in place of two boxes.
6. **The boxes,** each with the owner's word:
   - a release with backups (`v0.2.0`) deployed, with `--backup-dir` and `--backup-keep` in `command:`;
   - `cosmobackup` and its `rrsync` key on each receiving box;
   - the timer on each sending box;
   - a first backup each way;
   - **a restore drill:** each box's latest copy is restored on the other box into a scratch directory and checked
     with `fsck`, with a sample of its keys read from a throwaway server on 127.0.0.1 and compared with production.
     The scratch directory is removed afterwards.

## Slices

1. **The store's backup:**
   - `Fs.link` and the crash model;
   - the backup hold;
   - `ObjectStore.backup`;
   - the tests and the fault sweep.
2. **`serve`'s side:**
   - `--backup-dir` and `--backup-keep`;
   - the two admin calls and their CLI;
   - `cosmostore restore`;
   - `tools/backup_smoke.sh` in CI and in the release's check;
   - the runbook.
3. **`deploy/backup.sh`,** tested locally, and the `v0.2.0` release.
4. **The boxes,** with the owner's word: deploy `0.2.0`, the users, the keys and the timers, the first backups,
   the drill.
5. **The exit review** (`docs/m48-exit-review.md`).

## For the owner to decide

- **The defaults:**
  - hard links on the store's volume;
  - only the credentials file's first key takes a backup;
  - 2 kept locally;
  - rsync over SSH as `cosmobackup` with `rrsync`;
  - 7 daily and 4 weekly copies kept on the other box;
  - daily at 02:30 box time;
  - `node` refused for now.
- **Or changes to them.**

## Consequences

- **Each box's store survives the loss of its volume:** the other box holds up to 11 dated copies, each restorable
  and checked.
- **A backup costs seconds and almost no bytes on the box.** It holds deleted objects' extents until it is removed,
  so space frees later than it does today: about two days later, with `--backup-keep 2`.
- **A restore has been tried** before it is needed.
- **The boxes trust each other a little:** each can write into one directory on the other, and nothing else.

## As built

- **Slice 1, the store's backup:**
  - **`Fs`:**
    - `Fs.link` (`IoOp.Link`, a fault point). The crash model tracks a link like a rename that keeps its source:
      the new name holds the source's synced length, and is durable once its directory is synced.
    - `Fs.exists`, read-only.
  - **`ObjectStore`:**
    - `beginBackup` starts the hold and the backup's checkpoint. When something was written since the newest
      checkpoint, that checkpoint is a job whose steps note every extent they encode (`CheckpointJob.collect`), with
      the uploads' parts noted at its start. When nothing was written, the extents the store names now, which are
      that checkpoint's. A second backup is `BackupBusy`; a cluster shard's store is `BackupNotSupported`.
    - `backupFiles` links the checkpoint and the segments before S, and writes S's 64-byte header as an empty
      segment. Recovery needs segment S to exist, and the backup holds none of its records.
    - `endBackup` ends the hold: the extents retired meanwhile join the deferred ones and are reaped. During the
      hold, `reapExtents` and `reapDeferred` unlink nothing, and compaction removes no segment.
    - `backup(...)` runs the whole thing in a row, as `checkpoint()` does. The server drives the same steps with its
      lock released between them (slice 2).
  - **`BackupJob`** (`src/store/backup.cee`):
    - it links the extents, deduplicated, a step at a time without the store;
    - its `finish` syncs `extents/` and the backup's directory, then writes `BACKUP` and syncs it and the directory;
    - it removes the oldest complete backups past `keep`, and any backup left without a whole `BACKUP`.
    - `BACKUP` holds the tool, L, S, the time taken, each file's name and size, and the extents' count.
    - Names are `<YYYYMMDD>T<HHMMSS>Z-<L as 16 hex>`, in UTC.
  - **The design changed in one point:** completion is a whole `BACKUP`, not a rename of `<name>.partial`. The
    crash model tracks paths, so a renamed directory's children escaped it. With the rename, removing the sync of
    `extents/` passed the crash sweep.
  - **Tests** (`src/store/backup_tests.cee`, 10):
    - a backup opens as the store it was taken of: byte for byte, with the upload's part, `verify` clean, no
      orphan extent, a later write absent;
    - the case with nothing new since the checkpoint;
    - an empty store's backup;
    - the hold, with an extent-backed key replaced and two deleted between the backup's steps;
    - `BackupBusy`;
    - the kept count, and a backup left part way removed;
    - the UTC names;
    - four fault sweeps (once, sticky, torn, crash). The crash sweep cuts the store and its backups together, and
      also crashes after a finished backup, which must survive whole.
  - **Mutants checked:** each of these fails a test:
    - no hold;
    - no S header;
    - no sync of `extents/`;
    - no sync of `BACKUP`'s data.

    One survives: no sync of the backup's directory before `BACKUP` is written. The model syncs a directory's
    entries all or none, so it cannot lose the links while keeping `BACKUP`, as a real file system may. That sync
    is kept.
- **Slice 2, `serve`'s side:**
  - **Options:** `--backup-dir` and `--backup-keep` (1 to 1000, default 2).
  - **`Backups`** (`src/s3/backups.cee`), shared by the app and the upkeep, holds the directory, the count kept, a
    gate and a running flag.
    - The upkeep's round (checkpoint, compaction, `upkeep`) holds the gate throughout, and a backup holds it for its
      whole run. So a backup's checkpoint never meets the upkeep's: two checkpoint jobs at once would end one
      another's snapshot of the index.
    - A round that holds the gate and finds the store's hold still on ends it. Such a hold is one whose request went
      away part way (`endStrayHold`), since a drop may not take a lock.
  - **`POST /_cosmostore/backup`** runs the store's steps:
    - `beginBackup` under the lock;
    - the checkpoint's steps under the lock, their I/O without;
    - `backupFiles` under the lock;
    - the extents' links and the finish on a worker thread without the lock;
    - `endBackup` under the lock.
    It answers the name, LSN, files, bytes, extents and milliseconds, and logs a line. Its codes:
    - another key: AccessDenied;
    - a backup running: 409 OperationAborted, a new code;
    - no `--backup-dir`, or a node: 501 NotImplemented.
  - **`GET /_cosmostore/backups`** lists the complete backups with what their `BACKUP` says.
  - **`cosmostore admin … backup | backups`**. A backup's call may take 30 minutes, where the other calls' limit is
    60 s.
  - **`cosmostore restore <backup> <new-dir>`:**
    - it checks the backup: `BACKUP` whole, each listed file there with its size, the extents' count;
    - it links what the store never writes again, or copies it across volumes, and always copies the segment replay
      starts in, which the restored store appends to;
    - it syncs, then runs `fsck`'s check on the new store.
  - **`tools/backup_smoke.sh`,** 18 checks, in CI and in the release's Linux check:
    - a backup while PUTs and a replace and a delete go on;
    - restored, checked and served on another port: every object acknowledged before it reads back byte for byte,
      the replaced key holds a whole version, the deleted one is gone;
    - a write to the restored store leaves the backup unchanged;
    - `backups`, the count kept, another key refused, NotImplemented without `--backup-dir`.
  - **The runbook's "Backups and restores"** replaces "Backup".
- **Slice 3, off the box:**
  - **`deploy/backup.sh <config>`** takes a backup through the container (`docker exec cosmostore cosmostore
    admin … backup`), then sends it to the other box:
    - with `rsync -aH --link-dest=../<the newest complete copy there>`, everything but `BACKUP`, then `BACKUP`;
    - a copy there is complete exactly when its `BACKUP` is.
    - It then keeps the newest copy of each of the last 7 days and 4 ISO weeks, removing the rest and any copy left
      part way. It does this with an rsync of an empty directory, `--delete`, the kept ones excluded, so the
      receiving key needs nothing but rsync through `rrsync`.
    - It logs one line, or a `FAILED` line and status 1.
  - **`deploy/cosmostore-backup.service` and `.timer`:** daily at 02:30 box time, `Persistent`, at nice 10 and idle
    I/O. Plus `deploy/backup.conf.example`.
  - **`deploy/backup_test.sh`,** 16 checks in CI, against a local server and a local directory as the other box:
    - a copy arrives whole and restores clean;
    - the second copy's extents are the first's files (one inode), and only the new ones travel;
    - retention over 60 dated copies keeps one a day for 7 days plus up to 4 weeks, and removes a part-way copy;
    - a server that is down fails the run with a line and changes nothing there.
  - **Version 0.2.0,** for the release `v0.2.0` the boxes take in slice 4.
- **Slice 4, the boxes** (the owner: "Go ahead"):
  - **`v0.2.0`** (`4a89571`) was the first tag through ADR-0159's CI gate and single-image push:
    `ghcr.io/ceesafe/cosmostore:0.2.0`, after the S3, stop and backup smokes passed on Linux.
  - **binfadel** (14:35:25Z) and **hanan** (14:42:25Z) run it:
    - `command:` adds `--backup-dir /data/cosmostore/backups --backup-keep 2`;
    - healthy in about 8 s; 0 journal records replayed; opened in 0.26 s and 2.90 s;
    - HEAD and GET latencies as before, invoice links 200, zatca without storage errors;
    - backups of the compose files `docker-compose.yml.bak-20261203-cosmostore-0.1.0`.
  - **The receiving side differs from §3 in one point:** copies go to `/data/cosmostore-copies/<sending box>`, not
    `/data/backups/<box>`, since hanan's `/data/backups` holds other archives (CosmoKvD's, July 2026).
    - Each box has a `cosmobackup` system user. Its `authorized_keys` holds the other box's new ed25519 key with
      `from="<that box's address>",command="/usr/bin/rrsync /data/cosmostore-copies/<that box>",restrict`.
    - Tested both ways: rsync lists, and a shell command is refused by rrsync.
    - Each sender knows the receiver's ed25519 host key, and the script checks it strictly.
  - **The first runs, by hand:**
    - **binfadel's:** a backup of 32,800 extents and 1.1 GB of checkpoint and segments in 0.4 s; 15 GB sent to
      hanan in 279 s.
    - **hanan's:** 278,243 extents and 9.8 GB in 6.1 s; 92 GB sent to binfadel in 27.6 min.
    - The first try on binfadel failed: `backup.sh` read the backup's name with a pattern that took no hex letters,
      which binfadel's LSN has. It now parses the answer as JSON (`af8f861`).
  - **The drills,** each box's copy on the other box, in a scratch directory removed afterwards:
    - **binfadel's on hanan:** restored and checked, 127,941 objects and 15.9 GB with no problem, in 44 s. A
      throwaway server on 127.0.0.1 answered 50 of 50 sampled invoice PDFs byte for byte as binfadel does.
    - **hanan's on binfadel:** 1,112,984 objects and 97.4 GB with no problem, in 480 s; 50 of 50 as hanan
      serves them. That drill runs detached (`/root/cosmostore-backup/drill.sh`), since an SSH session dropped
      the first try.
  - **`cosmostore-backup.timer` is enabled on both:** daily at 02:30 box time, the first run on 4 Dec 2026.
- **Slice 5, the exit review** (`docs/m48-exit-review.md`): 2 important findings, 8 minor and 7 nits.
  - **I1, fixed:** `--link-dest=../<name>`, which rrsync refuses, would have failed every run from the second on.
    It is now `/<name>`, tested through rrsync, installed on both boxes, and proved by a second run on each.
  - **I2, fixed:** retention could remove good copies after one failed check. It now lists once, stops on an error,
    and removes only what it saw.
  - **M1 to M7, fixed** in the binary (0.2.1):
    - a pruning error no longer fails a complete backup;
    - restore takes only a store's own file names and requires its replay segment, and removes a target it failed
      to finish;
    - pruning removes `BACKUP` first, and the sweeps now prune;
    - order by LSN;
    - a stale snapshot is ended;
    - `--backup-dir` is probed at start.
  - **M8 kept** with its reason.
