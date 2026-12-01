# ADR-0153: a ranged GET is never cut off (M44)

**Status:** proposed, 1 Dec 2026; its defaults taken by the owner ("Go ahead"). M44 is ADR-0152's item A (the owner:
"Go ahead with A").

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
     reason); the shard's answer ended early, stalled for `--stream-idle-ms`, or a read of it failed.
   - **On a cluster** the line names the request's path without its query, as a presigned URL's query holds its
     credentials.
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

