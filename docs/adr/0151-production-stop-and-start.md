# ADR-0151: a graceful stop, and a start that says where its time goes (M43)

**Status:** accepted, 1 Dec 2026 (the owner: "I accept ADR-0151 and closing M43"). Proposed the same day; the owner
took its defaults ("Go ahead"). M43 is the owner's choice after M42 ("Finish M42 first, then these as M43"): the
findings from `serve` in production on 1 Dec 2026, reported by another session that runs it.

## Context

- **`serve` in production** (`752eb40`, Linux, in Docker, as the container's PID 1): binfadel's ZATCA objects
  (127,488) and hanan's (1,107,876 objects, 97 GB, mostly about 17 KB each, inline).
- **Finding 1: `serve` does not stop on SIGTERM.**
  - It installs no handler for any signal. As PID 1 in a container the system's default does not apply, so it ignores
    SIGTERM: `docker stop -t 30` waited 30 s and then killed it (exit 137).
  - Outside a container a SIGTERM ends it at once, with no drain.
  - Either way every stop is a crash and every start a recovery. No data is lost, since a write is acknowledged only
    once synced (ADR-0001), and the counts and fsck came back clean.
  - The other session runs it with `--init` now, so the stop is at least prompt.
- **Finding 2: hanan's start takes about 95 s,** at 100% of one core, with no line until "serving S3". A checkpoint had
  been written just before the kill. A health check with a 30 s start period restarted it twice mid-recovery, until it
  was given 300 s. binfadel starts in about 1 s.
- **Measured here** (1 Dec 2026, macOS, `tools/scale.sh`, a SIGKILL then a launch):
  - 1,000,000 objects of 128 bytes: serving after 1.512 s (1.43 to 1.55 s in M4: no regression);
  - 200,000 objects of 17,000 bytes, inline: 0.268 s.

  So neither the object count nor the inline size explains hanan's 95 s. Its store differs in a way not yet known:
  its history, its versions, its large objects, its buckets' settings, or the machine. Nothing logs where a start's
  time goes.
- **What CeeSafe and CeeSafe.Web give:**
  - `ProcessSignals` (lib/std, CeeSafe ADR 0125, since 0.43) keeps SIGTERM and SIGINT for the program while it is
    subscribed; `waitAsync` parks a task until one comes;
  - CeeSafe.Web's `Drain`, which `serve` already makes for its server, stops its accepting and lets its exchanges
    finish when it is started.

## Decision

1. **Slice 1: a start that says where its time goes.**
   - `serve` and `node` write a line as they open a store, and one per phase, with its time:
     - the checkpoint: its LSN, its versions and bytes, and its load;
     - the journal: the records replayed and their bytes;
     - the accounting of segments;
     - the outbox;
     - the counters;
     - the sweep of orphan extents;
     - each other step `ObjectStore.open` takes.
   - **During a phase that runs past 10 s,** a line every 10 s with its progress, so an operator (or a health check's
     log) sees it is working.
   - **The last line:** "opened in N s".
   - **Then hanan's next start** (or a copy of its store, opened on another machine) names its slow phase. The other
     session is asked for its log lines, or a copy.
2. **Slice 2: a graceful stop on SIGTERM and SIGINT,** for `serve` and for `node`.
   - **Subscribed to `ProcessSignals` at start.** On the first request:
     - a line, "stopping";
     - the server's `Drain` started: no new connections, exchanges in flight let finish, for up to 20 s
       (`STOP_DRAIN_MS`);
     - the background tasks (upkeep, delivery, logs) stopped;
     - on `serve`, a checkpoint written, so the next start replays nothing;
     - a line, "stopped", and exit 0.
   - **A second request during the stop ends the process at once,** as an operator's second Ctrl+C expects.
   - **On a cluster node,** the same drain, without the checkpoint: the shard's log is its replicas'.
   - **Checked by a smoke:**
     - `serve` stopped with SIGTERM while a large PUT runs: the PUT completes or is refused, never half written;
     - the process exits 0 within the drain's time;
     - the next start replays no record and its objects are all there.
3. **Slice 3: the start made fast,** once slice 1 has named the slow phase.
   - **The fix follows the phase:** a load done in one pass, work moved after the server listens (with reads and
     writes waiting on it), or work done once and kept.
   - **Measured** against T11 (`docs/targets.md`: 3 s or less to serving at 1,000,000 objects) and against hanan's
     95 s.
   - **If hanan's lines do not come before slices 1 and 2 are done,** slice 3 is recorded for a later milestone, and
     M43 closes on 1, 2 and 4.
4. **Slice 4: the runbook, and the exit review.**
   - **The runbook says:**
     - how long a start takes and how it grows;
     - what a health check's start period should be;
     - that SIGTERM drains;
     - that `docker stop -t` should be past 20 s.
   - **The exit review,** by an independent agent reading only, with its fixes; `docs/m43-exit-review.md`.
5. **The other session is told when slices 1 and 2 ship,** so it builds them into its image.

## As built

1. **Slice 1:**
   - `StoreConfig.reportOpen`, on for `serve` and `node`, off for tests and tools. `ObjectStore.open` writes, to
     standard error, `cosmostore: store <dir>: …`:
     - `opening`;
     - `checkpoints listed in N s`;
     - `checkpoint read: V versions, B bytes in N s`;
     - `checkpoint's records counted in their segments in N s`;
     - `journal replayed: R records, B bytes in N s`;
     - `segments accounted in N s`;
     - `live extents gathered: N extents`, `extents directory listed: N names` and `orphan extents found and removed: N removed`, each `in N s` (not on a Raft log);
     - `volume measured, coded extents checked in N s`;
     - `opened in N s`.
   - **In a phase past 10 s:** the checkpoint's read, its records' count and the journal's replay each write
     `<phase>: <done> [of <total>] <unit> after N s`, every 10 s.
   - **Measured** (a million objects of 128 bytes, killed and opened): checkpoint read 0.93 s, journal 0.65 s (213,247
     records), opened in 1.64 s.
2. **Slice 2:**
   - **Subscribed after the store's open,** just before the server starts. During the open the system's default
     applies: a SIGTERM ends the process (as a container's PID 1, it is ignored until the open ends: run with an
     init, `docker run --init`).
   - **SIGHUP:** a subscription keeps it too (CeeSafe ADR 0140). Neither `serve` nor `node` stops on it: a line says it
     is ignored, since both reload their files as they change. Before M43 it ended the process.
   - **`serve`:**
     - the stop task races the upkeep; the server's run, with a grace of 20 s (`STOP_DRAIN_MS`, the limits'
       `graceMs`), ends the race when it has drained, and so cancels the upkeep;
     - then the audit log's queued lines (its writer was cancelled with the upkeep: the exit review's M2);
     - then a checkpoint under the store's lock (`stopped, a checkpoint written in N s`, or `nothing written since the
       last checkpoint`; on an error, `stopped without a checkpoint`, as the journal still holds everything);
     - a second SIGTERM or SIGINT exits 1 at once, during the drain or the checkpoint (M4).
   - **`node`:**
     - drains its front, the S3 port clients use. Its peer port, its shards' S3 servers and Raft go on, so a request
       in flight through the front reaches its shard and commits, and the other nodes' requests to the shards it
       leads are served until it ends. (As first built it drained the shards' servers too, which refused those: the
       exit review's H1.)
     - when the front has drained, however its run ended (M3), the node ends (`cosmostore: stopped`, exit 0); its
       shards write no checkpoint;
     - a second signal exits 1 at once.
   - **Checked by `tools/stop_smoke.sh`:** 22 checks. The node's stop is checked at the end of the cluster S3 smoke,
     with writes through another node during its drain.
3. **Slice 3: the slow phase, named by hanan's lines** (1 Dec 2026, on `2e4811b`): the sweep of orphan extents,
   83.7 s of an 85.8 s open.
   - **The cause:** lib/std's `Directory.list` sorts its names with an insertion sort, quadratic. The sweep lists the
     extents directory once, and hanan's holds 276,979 files: listing them here took 158 s. Everything else in the
     sweep took 35 ms. Recorded as CEESAFE_GAPS G46.
   - **The fix is CeeSafe's:** a heap sort in `Directory.list`, released in CeeSafe 0.95.40 (1 Dec 2026). CosmoStore's
     floor is 0.95.40. With it, the open lists 276,979 extent names in 1.5 s here.
   - **In production** (hanan, 1 Dec 2026, `f0ad213` on 0.95.40): opened in **2.482 s**, from 85.8 s.
     - It listed 276,996 extents in 0.268 s.
     - The checkpoint read, 2.0 s for 1.1 million versions, is now the largest phase.
     - Its journal replayed 0 records: the stop before it had drained and written a checkpoint (slice 2).
     - binfadel opens in 0.244 s.
4. **Transparent huge pages off** (the owner's suggestion, from production): `serve` and `node` call
   `ProcessMemory.disableTransparentHugePages()` first (CeeSafe ADR 0284; Linux `prctl(PR_SET_THP_DISABLE)`, nothing
   elsewhere), as cee-proxy does.
   - **hanan before it** (THP `always`, `f0ad213`): RSS 523 MB, of which AnonHugePages grew from 116 MB to 455 MB
     in the hours after the start, without RSS growing.
   - **Its request times:** HEAD p50 0.12 ms, p99 0.13 to 0.14 ms; GET of about 310 KB p50 0.54 to 0.67 ms, p99 0.96
     to 1.30 ms. Local, sequential, three rounds.
   - **After its rollout** (`fd27d80`, two hours, 1 Dec 08:48 UTC): RSS 522 MB, AnonHugePages 0, peak 538 MB.
     - HEAD p50 0.11 to 0.12 ms, p99 0.13 to 0.18 ms (3,000 per round, four rounds).
     - GET, fresh keys: p50 0.57 ms, p90 0.73 ms, p99 0.89 ms, the baseline's range. Keys read before: p50 0.32 to
       0.37 ms, faster from the page cache, not from the pages' size.
   - **So the call stays:** no measurable cost, and about 1 MB less RSS. Its use is that huge pages no longer build
     up over the hours, not a smaller process.
   - **In CosmoStore:** the sweep's lines are split, `live extents gathered`, `extents directory listed` and `orphan
     extents found and removed`, so a listing's time is its own line.

## For the owner to decide

- **The design's defaults:**
  - the drain waits up to 20 s for requests in flight;
  - `serve` writes a checkpoint as it stops;
  - slice 3 waits for hanan's lines, and is recorded for later if they do not come in M43.

## Consequences

- **A stop is a drain, not a crash:** in-flight requests finish, and a restart replays nothing on `serve`.
- **A start says what it is doing and for how long,** so a slow one is seen and its cause named.
