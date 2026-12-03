# ADR-0157: a long copy's answer whole, and the recorded items of M38 to M41 (M46)

**Status:** accepted, 3 Dec 2026 (the owner: "Yes, I accept ADR-0157 and close M46"). Proposed 2 Dec 2026; its
defaults taken by the owner ("Go ahead with these defaults"). M46 is ADR-0156's item A (the owner: "A.").

## Context

What the code shows today:

- **A long copy kept alive** (ADR-0148).
  - **On `serve`:** `keepCopyAlive` (`src/s3/copy_keepalive.cee`) races the copy (`src/s3/copy.cee`, CopyObject and
    UploadPartCopy). After `afterMs` it sends a 200 with the headers set so far, then the XML declaration, then a
    space every `afterMs`.
  - **On a cluster:** the front's `relayCopyKeptAlive` (`src/cluster/front.cee`) races the whole routed copy (prepare,
    push, commit) against `keepFrontCopyAlive`, whose 200 has only its status and content type.
- **M41 B3, the 200's missing headers:**
  - **On `serve`:** the 200 lacks `x-amz-version-id`, which is set only while the head is unsent.
  - **On a cluster:** it lacks everything the shard decides:
    - `x-amz-version-id` and `x-amz-copy-source-version-id`;
    - the encryption fields;
    - a request id.

    The commit's answer has them, but the head has gone by then.
  - **Where the version id comes from:** it is decided at commit, under the store's lock, by `versionIdFor`: the
    null id unless the bucket's versioning is Enabled then, else 16 random bytes not used by another version of the
    key. It is not the LSN.
- **M41 B2:** on `serve`, the encryption fields and `x-amz-copy-source-version-id` are set before the race. An error
  answered within the time (a commit's PreconditionFailed, or a full store) still carries them, since a header once
  set is not removed.
- **M41 B5:** the `<Error>` written after a 200 has no `<RequestId>`.
  - On `serve`, `copyObject` and `uploadPartCopy` are not given the request's id; `S3Handler.handle` makes it.
  - On a cluster, the front makes up an `<Error>` for a 503 or 421 with no id at all.
- **M41 B1, a suspicion that holds up:**
  - The keep-alive's space is flushed by an `await` on the socket's write. `Async.race` can cancel it there when the
    copy ends.
  - The exchange clears its output buffer only after a write succeeds. Bytes that were partly sent can therefore be
    sent again by the result's flush, which breaks the chunked framing.
  - This needs a client that does not read, so that the socket is full. The front's loop has the same shape.
- **M40 B2, side-by-side copies and the store's space:**
  - A cluster's copy is admitted at its prepare, outside the shard's gate.
  - Its commit, under the gate, runs `admit` and the quota check again. But `usedBytes` counts extents only once
    their record is applied, so other prepared copies' written extents are not counted.
  - So copies prepared side by side each pass both checks and may together fill the volume.
  - Nothing reserves space anywhere. A `serve` PUT has the same window, between its admission and its commit.
- **M40 B5:** prepared copies live in `S3App.prepared`. Expired ones (15 minutes) are dropped only when another copy
  prepares or commits, and nothing drops them when the node stops leading.
- **M38 B1:** `readToEndWithin` limits each read of an old leader's whole answer (30 s idle), but not the whole.
  - Only a node from before M37 answers so; current nodes answer 200 only when framed.
  - CI's mixed run (`cluster_stream_smoke.sh`, ADR-0142 §2) still starts an old node, so the path is live in CI.
- **No check reads `x-amz-version-id`, or the encryption fields, from a kept-alive copy.** `tools/s3_raw.py`'s
  `copy_raw` returns only status, framing, spaces and element. No unit test covers the keep-alive functions.

## Decision (proposed, with defaults)

1. **Slice 1: a long copy's 200 carries what a 200 within the time carries (M41 B3, B2, B5).**
   - **The answer's headers are decided before the copy runs,** and set only when the 200 goes out or the answer
     succeeds:
     - the version id;
     - the source's version id;
     - the encryption fields.

     An error within the time therefore carries none of them (B2).
   - **The version id is drawn at the copy's start,** under the store's lock (`versionIdFor`, as now), and the
     commit uses that id.
     - A copy takes the bucket's versioning as it was when the copy began, as a PUT already under way does.
       (Corrected by the exit review's I1: a PUT decides its id at its commit. As built, the commit writes the drawn
       id only while versioning is still Enabled, and draws again otherwise.)
     - If, by the commit, another version of the key holds the id (16 random bytes, so in practice never), the
       commit fails with a 500 rather than answering an id it did not write.
   - **On a cluster,** the prepare's answer carries those headers and the shard's request id. The commit writes the
     prepared id.
     - The front's 200 waits for the prepare's answer (planning only, no data) and then carries them.
     - Should the prepare outlast `afterMs`, the 200 waits with it. Its own idle timeouts still bound it.
   - **Request ids:** the `<Error>` after a 200 carries `<RequestId>` and `<Resource>`, as `errorXml` writes them
     (B5).
     - On `serve`, the copy is given its request's id.
     - On a cluster, the front uses the prepare's id, or makes one in the server's form for an error before it.
   - **Tests:**
     - `copy_raw` returns the head's headers;
     - the S3 and cluster S3 smokes check `x-amz-version-id` (versioned and not), the source's version id and SSE-S3
       on a kept-alive copy;
     - boto3 reads the version id;
     - an error within the time has no encryption field.
2. **Slice 2: a keep-alive's write is never cut in the middle (M41 B1).**
   - The copy is raced only against the wait between spaces, not against a space's write.
   - A write that has started is allowed to finish (or time out, which ends the answer) before the result is written.
   - The same holds for the front.
   - **Test:** a raw client that stops reading until its socket is full, then reads all of it; the chunked framing is
     whole, on `serve` and through a front.
3. **Slice 3: space and prepared copies (M40 B2, B5) and the old leader's answer (M38 B1).**
   - **Reservations:** a prepared copy reserves its size in the store (`preparedBytes`, counted in `usedBytes`). It
     releases the reservation when it commits, is abandoned, or expires.
     - A second copy that would overfill the volume is refused at its prepare: InsufficientStorage, as a PUT is.
     - A `serve` PUT's window between admission and commit is kept. It is as short as the PUT's body, and the
       commit's check under the lock bounds it as on AWS, where space is not a client's concern.
   - **Prepared copies dropped on time:**
     - the node's tick drops a shard's expired prepared copies;
     - when the node stops leading a shard, it drops that shard's prepared copies and their reservations;
     - their commits then answer 503, and the client tries again.
   - **The old leader's whole answer:** bounded overall, at its body's size read at no less than 64 KiB/s, with at
     least 30 s. It is kept rather than removed, since CI's mixed run still uses it.
   - **Tests:**
     - two copies whose sum exceeds the store's capacity: one succeeds, one is refused;
     - a lost leadership drops the prepared copies;
     - the stall proxy dribbles an old leader's answer, and the read ends within its bound.
4. **Slice 4: the tests not written, of M38 to M41.** Each is written, or kept with its reason:
   - **M41:**
     - an UploadPartCopy kept alive through a front;
     - an SSE copy kept alive (slice 1);
     - `x-amz-version-id` within the time (slice 1);
     - an `<Error>` after the 200 for a leader change.
   - **M40:**
     - a leader change between prepare and commit;
     - two copies to one key at once;
     - a destination condition that fails only at the commit;
     - an upload aborted or completed between an UploadPartCopy's steps;
     - a change of the shard's group between push and commit;
     - a sweep between a commit and its persist;
     - a push slower than five minutes (kept if it needs a slowed clock that the tools do not have);
     - a run with an SDK's default timeouts (the S3 smoke's boto3, without its raised timeouts).
   - **M38:** a stall in the middle of a framed head (the stall proxy).
5. **Slice 5: an independent exit review, then its findings fixed.**
6. **Each slice is built, tested, committed and pushed on its own, with CI watched to green.**

## For the owner to decide

- **The version id drawn at the copy's start** (the default), or the 200 held until the commit, which gives up the
  keep-alive for versioned buckets. The first is AWS's behaviour as clients see it.
- **Reservations for prepared copies only** (the default), or for `serve`'s PUTs as well.
- **The old leader's answer:** bounded (the default), or the path removed along with CI's mixed run, since no
  cluster before M37 is in production.
- **Anything else:** the defaults above stand unless changed.

## Consequences

- **A long copy's client learns the new version's id,** on `serve` and on a cluster, and its encryption, as within
  the time.
- **The chunked framing of a kept-alive answer holds against a slow reader.**
- **Side-by-side copies respect the store's space,** and a node that stops leading frees its prepared copies.
- **Every item recorded since M38 is fixed, tested, or kept with its reason.**

## As built

1. **Slice 1a, on `serve`:**
   - **The head:** `CopyHead` (`src/s3/copy_keepalive.cee`) holds the new version's id, the source's version and the
     encryption fields. `keepCopyAlive` sets them with its 200; a copy that succeeds within the time sets them before
     its result. They are no longer set before the copy runs, so an error within the time carries none (B2).
   - **The version id:** `drawVersionId` draws it under the store's lock before the race. The copy's
     `FinishedObject.presetVersion` carries it to the commit, where `versionIdOf` writes it, or answers
     `VersionTaken` (a 500) should another version hold it by then.
   - **Request ids:** `S3Request.requestId`; `copyFailed`'s `<Error>` has `<Resource>` and `<RequestId>` (B5).
   - **Tests:** `s3_raw.py copy-head`. The S3 smoke checks, on a kept-alive copy:
     - the early 200's version id, and that it is the one written;
     - the source's version id and SSE-S3;
     - the CLI reading the version id;
     - a part's 200 without one;
     - an `<Error>` after the 200 naming its request;
     - an error within the time without an encryption field.
   - **Found in building:** a cluster copy's prepare is not "planning only", as §1 assumed: it reads the source and
     writes the destination's extents, the long part of the copy. Slice 1b therefore adds a step before it.
2. **Slice 1b, on a cluster:**
   - **A plan before the copy.** The front's `relayCopyKeptAlive` sends the copy first with `x-cosmo-copy-plan`. The
     leader passes that to its shard's S3 server outside the gate.
   - **What the plan does** (`answerCopyPlan`): it authorizes the source as the copy does and reads its facts. For a
     source on another shard, that is a copy read with `x-cosmo-copy-facts`, which sends no bytes. The plan then
     answers:
     - the head: the encryption, as `newSeal` makes it, or the upload's for a part;
     - for an object, a version id drawn on the leader's store;
     - `x-cosmo-copy-planned`, the version id in hex, and the source's version in hex.
   - **The copy carries both.** The prepare fails with ServiceUnavailable if the source is another version by then
     (`checkPinnedSource`), and its finished object takes the version id to the commit.
   - **The front's early 200** carries the plan's head and its request id. An `<Error>` after it names that id: the
     front's own carries it, and a shard's has its `<RequestId>` rewritten to it.
   - **A refusal at the plan is the copy's answer,** within the time. An older leader runs the whole copy instead and
     answers without the plan's mark; the front relays that answer as the final one.
   - **B2 on a cluster:** the prepared commit sets the source's version and the encryption only after it succeeds.
   - **Tests:**
     - the cluster S3 smoke, through node 3 at 50 ms:
       - the early 200's version id, and that it is the one written;
       - from a versioned source, sealed: its version and SSE-S3;
       - through node 1 within the time, the CLI reading the version id;
       - an `<Error>` after the 200 naming its request;
     - unit tests of the hex ids and the request id's rewrite.
3. **Slice 2, a keep-alive's write never cut (M41 B1):**
   - `KeepAliveGate` (`src/s3/copy_keepalive.cee`) has two flags, `done` and `writing`:
     - each write (the 200 with its declaration, or a space) starts only through `startWrite`, which is false once
       the copy has ended, and ends with `endWrite`;
     - the copy's side, ended, calls `close`: it sets `done`, then waits while `writing` is set.

     Each side sets its own flag before it reads the other's, so a write under way finishes, or times out, before the
     race cancels the keep-alive, and no write starts after the copy's end.
   - It is the same on `serve` (`keepCopyAlive`, around `commitWholeObject` and `commitWholePart`) and at the front
     (`keepFrontCopyAlive`, around the copy's routing).
   - **Test:** a unit test of the gate. While a write is under way, the copy's end waits (a 30 ms timer wins the race
     against it); after `endWrite` it goes through, and no write starts after.
     - A client that stops reading until its socket fills was not made a smoke. At one space every 50 ms, filling a
       socket's buffers takes minutes; the gate makes the order hold whatever the socket does.
4. **Slice 3, space and prepared copies, and the old leader's answer:**
   - **M40 B2, reservations:**
     - the store has `reservedBytes`, counted in `usedBytes`, so `admit` and the volume's estimate both see them;
     - before a prepare copies, `reserveCopy` admits its size and reserves it at once, under the store's lock;
     - the reservation is kept with the prepared copy and let go when it is taken for its commit (before the commit's
       own admission, which counts it as written), when its copy fails, when it expires, or when it is dropped;
     - a `serve` PUT is not reserved, as decided.
   - **M40 B5, prepared copies dropped:** `S3App.prepared` is shared with the node's `ShardSlot`. Every upkeep tick
     (5 s), `dropPrepared` lets the expired ones go, or all of them when the node no longer leads the shard, with
     their extents unspared and their reservations released.
   - **M38 B1:** `readToEndWithin` also stops at `wholeReadAllowedMs`: 30 s, and a second for each 64 KiB that came.
     Each read waits for the shorter of its idle limit and the time left.
   - **Tests** (all unit tests):
     - two copies side by side, past the capacity together: the second is refused until the first lets go;
     - expiry returns its reservations, and a lost leadership takes every prepared copy;
     - the whole read's bound.

     The stall proxy's dribble of an old leader's answer was not made a smoke, since it would need an old node
     answering whole. The bound is a pure function of the bytes received.
5. **Slice 4, the tests not written:** `s3_raw.py copy-during` sends a long copy, waits for its early 200 (so the copy
   is still running), makes another request, then reads the copy's answer.
   - **Written:**

     | Test | On `serve` | Through a front |
     |---|---|---|
     | M41: an UploadPartCopy kept alive, completed and read back | (since M41) | the cluster S3 smoke |
     | M41: an SSE copy kept alive; `x-amz-version-id` within the time | slice 1a | slice 1b |
     | M40: a destination condition that fails only at the commit: a write of the key during the copy, then `PreconditionFailed` after the 200, and the write stands | S3 smoke | cluster S3 smoke |
     | M40: an upload aborted during its part's copy: `NoSuchUpload` after the 200 | S3 smoke | cluster S3 smoke |
     | M40: two copies to one key at once: both whole, and the key holds one of them | S3 smoke | cluster S3 smoke |
     | M40: a run with an SDK's default timeouts | the CLI's copies in the keep-alive sections | (the same) |
     | M38: a peer stopped in the middle of its framed head (40 bytes): no 200, ended within the idle limits | | cluster stream smoke |

   - **Found by them:** a part whose upload was aborted while it was written answered `InvalidPart`, not
     `NoSuchUpload`. `putPartWith` checked the part's checksum against the upload's algorithm before it checked the
     upload, and a gone upload has no algorithm. It now checks the upload first, with a store test. This predates
     M46: any UploadPart with a checksum met it.
   - **Kept, with their reasons:**
     - **A leader change between prepare and commit, and the `<Error>` after a 200 for one (M40, M41):** the smoke
       cannot time a node's kill between two steps. A new leader finds no prepared copy, and its commit answers 503
       (`commitPreparedObject`). The front then writes its `<Error>` after the 200, as for any 503 (slice 1b). Neither
       is tested on its own.
     - **A change of the shard's group between push and commit (M40):** it needs a membership change timed inside a
       copy. The commit's check of the group is unchanged since M40.
     - **A sweep forced between a commit and its persist (M40):** the store's part is unit-tested (M40); the rest is
       timing.
     - **A push slower than five minutes (M40):** it needs a slowed clock the tools do not have.
6. **Slice 5, the exit review** (`docs/m46-exit-review.md`): 1 important finding, 3 minor and 3 nits.
   - **I1, fixed:** a null id drawn before versioning was enabled replaced the key's null version at the commit. A
     drawn id is now written only while versioning is still Enabled.
   - **M1, fixed:** a prepare's reservation leaked on failures before it was listed.
   - **N1 and N3, fixed.**
   - **Kept, with their reasons:**
     - **M2:** an older leader in a rolling upgrade writes its own id.
     - **M3:** a versioned source written between the plan and the prepare answers 503, for the client to try
       again, rather than a head naming a version that was not copied.
     - **N2:** the drop pass's `leads` read at a change of leader.
