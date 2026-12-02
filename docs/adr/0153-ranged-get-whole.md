# ADR-0153: a ranged GET is never cut off (M44)

**Status:** accepted, 2 Dec 2026 (the owner: "Yes, I accept ADR-0153 and close M44"). Proposed 1 Dec 2026; the owner
took its defaults ("Go ahead"). M44 is ADR-0152's item A (the owner: "Go ahead with A"). The cut-off's cause was
not reproduced: watched on `serve`, a cluster, a Linux shadow on hanan and hanan itself (12 hours clean), it closes
as instrumented. A line that names it later starts a milestone of its own.

## Context

- **The failure** (M41, M42 B5, M43 B7): under load, the CLI's download of a large object sometimes fails. Once it
  failed as `IncompleteRead(6291456 bytes read, 2097152 more expected)`: one 8 MiB ranged part's answer ended after
  6 MiB. The stored object was whole, and the download passed on a later run. It failed in about 2 runs of 20 under
  load, and 12 runs in a row did not fail.
- **How `serve` sends a GET's body** (`getObject`, `src/s3/objects.cee`; `sendOpened`, `src/s3/sse.cee`):
  - its status, headers and `Content-Length` go first;
  - then, in a loop, it reads up to 1 MiB (`BODY_STEP`) from the `ObjectReader` through `Async.blocking`, and calls
    `exchange.write` with it.
  - 6 MiB of 8 is six whole steps, so the answer stopped between two reads.
- **Where it can stop:**
  - **The store's reader returns 0 before the planned length.** The loop then breaks without a word ("the response's
    length tells the client") and finishes the exchange short.
  - **The store's reader fails** after the headers are sent. The handler returns an error, and the connection is
    closed mid-body.
  - **CeeSafe.Web gives up on a write.** `ConnectionLimits.writeMs` is 30 s for one write. A slow reader on a loaded
    machine, or a client with eight parts in flight, could hold one write that long.
  - **The client gives up.** botocore's read timeout is 60 s between bytes. A body read waiting in a full blocking
    pool could stall that long, and the client would then close the connection itself.
  - **CeeSafe.Web or CeeSafe:** a partial write that is counted as whole, or a buffer handed back to the pool while
    it is still being written.
- **Nothing records which one it was:** a GET that ends short leaves no line on the server, and its access log line
  shows the planned length.

## Decision

1. **Slice 1: the server says when an answer ends short, and the failure is reproduced on demand.**
   - **A line for each short answer:** when a GET's body ends before its `Content-Length`, `serve` and a node's front
     write one line with the bytes sent, the bytes planned, and why: the reader ended early, the reader failed (its
     error), the write failed (its error), or the client went away.
   - **The access log** records the bytes actually sent, not the planned length.
   - **A reproduction, `tools/range_check.sh`:**
     - objects of 200 MiB, 512 MiB and 1 GiB;
     - many concurrent ranged GETs of 8 MiB parts, with and without the M42 load (busy processes);
     - one reader that is slow and one that pauses, as well as the CLI and boto3;
     - each answer's bytes counted against its `Content-Length` and compared with the object;
     - on `serve` and through a cluster's front.
   - **Done when:** the failure happens on demand, or 200 runs of the check pass without it. In the second case the
     lines stay in place, and production's lines are read for a week before the milestone is closed.
2. **Slice 2: the cause fixed, at its layer.**
   - **In CosmoStore** (the reader, the loop, the front's stream): fixed with a unit test that holds it.
   - **In CeeSafe.Web or CeeSafe:** a gap in `CEESAFE_GAPS.md` with its repro, fixed there and released, as G46 was;
     CosmoStore's floor follows.
   - **A timeout that is right but too short for a loaded server:** the limit set for large bodies, and a body read
     never waiting behind the blocking pool's queue for longer than a client's timeout. Measured.
   - **A reader that ends early is an error:** the loop no longer finishes an answer short without a word. It closes
     the connection, so the client sees a failure and tries again, and the line says why.
3. **Slice 3: held in CI.** A shorter form of `range_check.sh` (fewer and smaller objects, fewer runs) runs in CI, on
   `serve` and on a cluster.
4. **Slice 4: the runbook, the exit review and production.**
   - The runbook says what a short-answer line means and what to do about it.
   - An independent exit review, then its findings fixed.
   - The other session, which runs `serve` on hanan, is told when it ships, and asked for any short-answer lines.

5. **Added by the owner: a shard's leader holds under load on CI too** ("Yes. Fixt in M44", after the cluster load
   check failed in CI three times since M42: `b297181`, `0a3a656` and `581398f`, each an election during a copy of
   256 MiB beside busy processes, terms 8 to 10, 12 and 13, then passing on a rerun).
   - **What `581398f`'s failure shows:** two of its nodes logged a slow tick, "0 ms for its replica's lock, 0 for its
     store's, 1492 working" (2322 on the other): the time went in `tickOf`. A node ticks its shards one after another
     in one loop, so one shard's slow tick delays every shard's heartbeats on that node.
   - **The slice:** where that time goes (the tick and drain, or the upkeep that runs inside the tick every 5 s:
     checkpoint, compaction, lifecycle), then heartbeats that no shard's work can hold up.
   - **Done when:** the load check passes 20 runs in a row locally with three times the cores busy, and CI's next 10
     runs pass it, with no slow tick past 1 s on a heartbeat's path.

## For the owner to decide

- **The defaults above:** a line for every short answer; the reproduction on `serve` and a cluster; 200 runs as the
  bar; a week of production's lines if it is not reproduced.

## Consequences

- **The cause is known,** or the next time it happens in production, its line says where.
- **A large download is whole on its first try under load,** on `serve` and through a cluster's front.
- **Every short answer leaves a line,** so a client's report can be matched to the server's.

## As built

1. **Slice 1, the line** (`src/s3/short_answer.cee`):
   - `serve`'s GET, plain and SSE, and a cluster node's stream of a shard's answer, as the front (`front`) and as the
     leader answering a peer (`leader`), count the body's bytes they send. When the body ends before its length, they
     write one line to standard error:
     `cosmostore: GET (serve) <bucket>/<key> ended short: <sent> of <planned> bytes sent: <why>[: <detail>][ (errno N)]`.
   - **Its reasons:** the store's read ended early, or failed (its S3 code); a write to the client failed (CeeSafe.Web's
     reason); the answer's last flush failed (`finishAnswer`, after the body); the shard's answer ended early, stalled
     for `--stream-idle-ms`, or a read of it failed.
   - **`<sent>`** counts the bytes handed to the connection, which buffers them: some may not have reached the client.
     A shard's answer with no declared length (chunked) reads `of an undeclared number of bytes`.
   - **On a cluster** the line names the request's path without its query, as a presigned URL's query holds its
     credentials; for a copy, its source's.
   - **The errno:** CeeSafe names an error it does not know as `IoError.Other`, "Input/output error"; the line adds its
     number.
   - **Not done: the access log's bytes sent.** Getting the count from the GET's handler into the log's facts would
     mean threading it through the request's whole dispatch; the line says more for a short answer, and the audit log
     already marks a request whose connection failed (`aborted`). The access log's field stays `-`.
2. **Slice 1, the reproduction** (`tools/range_check.sh`, `tools/range_check.py`):
   - large objects read whole in ranged parts (8 MiB by default) by many workers at once, each on its own connection;
     each answer counted against its `Content-Length` and compared with the object;
   - readers that are fast, slow (64 KiB every 4 ms), or pause once halfway, or a mix; busy processes beside it;
   - on `serve`, or (`RANGE_CLUSTER=1`) a cluster of three, read through all three fronts in turn.
3. **What it found so far** (an M1 Mac, 1 Dec 2026):
   - **A reader that stops for 40 s** past its first megabytes is cut off by CeeSafe.Web's write limit (30 s for one
     write): `a write to the client failed: timed out`. As designed; botocore would itself give up after 60 s.
   - **Once, six answers of eight cut off at 22 to 32 MiB of 64 MiB** with `a write to the client failed:
     Input/output error`, with no reader pausing (before the line gave the errno). Not seen again in the runs after
     it: 12 of 64 MiB parts, 3 under 16 busy processes, 2 mixed of 200 MiB to 1 GiB (434 answers each), a slow one of
     1 GiB.
   - **Not ENOBUFS, as far as a probe shows:** 64 and 128 loopback senders of 1 and 8 MiB writes, without blocking,
     half to slow readers, got EAGAIN and EPIPE only.
4. **In production** (the other session, 1 Dec 2026): hanan runs `581398f` since 12:09:14Z; its store opened in 2.56 s
   (277,130 extents). No `ended short` line, no storage error yet; HEAD 300/300 and GET 50/50 answered 200.
   - **A shadow on hanan** (the owner's OK, 1 Dec 2026, 15:56Z): `1946aea` built for Linux (Debian's 6.1 kernel,
     ext4 on NVMe), on a fresh store of its own in a container with no network, 3 CPUs at nice 10; production's
     store, port and proxy untouched. The range check on `serve` (objects of 64 MiB to 1 GiB, 3 rounds, 16 mixed
     readers): 483 answers, none short; on a cluster of three: 66, none short; `short_answer_check.sh`: 7 of 7.
     Production's CPU pressure peaked at 9%, its HEADs under 0.6 ms. A heavier run (32 fast readers) was left out,
     as it would have pushed production past the shadow's own 3% quiet limit.
5. **Slice 5, a shard's leader under load: the cause.**
   - **The slow tick's line, split:** its time before its blocking thread ran, its tick and drain, its upkeep, and
     after, before the loop went on. Locally, with 24 busy processes (three times the cores), the load check failed
     2 runs of 3 (terms 8 to 14 and 15), and every slow tick was 1.3 to 2.8 s **before the loop went on**: the tick's
     thread ran at once, its work took 0 ms, and the event loop was busy elsewhere.
   - **Sampled** (macOS `sample`, every node, during a failing run): about half of the main thread's busy samples
     were SHA-256 in `peerSignature`, signing a peer request (`openRaw`, an extent pushed or a write forwarded) and
     checking one (`checkPeerRequest` in the peer handler). A copy pushes extents of up to 64 MiB; each was hashed
     whole on the sender's event loop and on each receiver's, and every task on that loop, a node's ticks and
     heartbeats among them, waited.
6. **Slice 5, the fix:**
   - `peerBodyHash`: a body of 256 KiB or more (`PEER_HASH_INLINE`) is hashed on a blocking thread; signing
     (`signRequestOfHash`) and checking (`checkPeerRequestOfHash`) take the hash. The signed lines are unchanged, so
     nodes of either version agree (a test: the same signature in line and by hash).
   - Used by the front's `openRaw`, a Raft batch's `postBatch`, and the peer handler's check.
   - `cluster_load_check.sh` prints every slow tick, pass or fail.
   - **Measured:** 20 runs in a row of the load check with 24 busy processes passed, with no slow tick at all;
     the cluster stream (15), S3 (255) and cluster (5) smokes pass.
   - **In CI:** ten runs in a row of the load check passed: 45889d9 to c2b08ed, then three reruns of c2b08ed (three
     more GitHub never started, for want of a macOS runner, not counted). Before the fix it had failed three times
     since M42.
   - **Left:** `BytesBody.of` still copies a pushed body on the event loop (about 5% of its busy samples).
7. **Slice 3, in CI:** after the load check, `range_check.sh` on `serve` (objects of 64 and 200 MiB, two rounds, 16
   workers, mixed readers: 66 answers) and on a cluster of three (one round through the three fronts: 33 answers),
   about 30 s in all. A short, wrong or failed answer fails the job, and the server's lines say why.
8. **Slice 2, a reader that ends early:** CeeSafe.Web already closes an HTTP/1.1 connection whose answer is shorter
   than its `Content-Length` (`Exchange.finish`), and one whose handler fails after its head; CosmoStore serves only
   HTTP/1.1. So a client is told at once, and never reads the next answer as the rest of this one.
   `tools/short_answer_check.sh` (in CI) proves it: a 64 MiB object with half of one extent file cut away, then GET
   with a small object's GET after it on the same curl. 7 checks:
   - the body is cut off within a second, and curl sees the connection closed;
   - the small object comes whole on a new connection;
   - the server writes its line and goes on serving.
   Mutation-checked: with a failed read ending the body as an early end does (`break`, then `finish`), the 7 still
   pass, so both ways a body can end short close the connection. **The cut-off's cause** (item 3) waits, until
   about 8 Dec 2026, for a line with its errno, here or on hanan; with none, it is recorded as instrumented, not
   reproduced, and a cause seen later is a milestone of its own.
9. **Slice 4, the exit review** (`docs/m44-exit-review.md`): nothing important; its minor findings fixed:
   - **A peer request's headers are checked before its body is hashed** (`peerPrecheck`: its cluster, sender, time and
     the form of its nonce and signature), so an unsigned large body sent to a peer port costs no hash on the blocking
     threads a node's ticks need.
   - **The last flush and the inline object** write a line too (above), and a chunked answer's line no longer says
     `of 0`.
   - **Nits:** a failed tick's line splits its time right; a copy's line names its source; `range_check.py` counts a
     refused connection as FAILED; `range_check.sh` cleans up on INT and TERM; the runbook.

