# M40 exit review: a copy's data outside its shard's gate (30 Nov 2026)

**M40 closed, 30 Nov 2026** (the owner: "Yes, I accept ADR-0146 and close M40"), with ADR-0146 accepted and B1 to
B6 recorded below.

**M40's exit (ADR-0145 item A; ADR-0146, with the owner's defaults):**
- on a cluster a copy is prepared and pushed outside its shard's one-write-at-a-time gate, and committed under it;
- the 64 MiB cap M39 set is lifted to S3's 5 GiB.

## How it was checked

- **Unit tests:**
  - `sparedExtentsSurviveTheSweep`: a copy's extents spared while held; released while an entry is staged and not
    yet durable, still spared; swept once the log is durable past the release point. Mutation-checked: a sweep that
    ignores the release point fails it.
  - `preparedCopiesExpire`.
- **The cluster S3 smoke:** one CopyObject of 256 MiB into each of two shards' buckets, its bytes the source's, with
  small writes to its shard answered while it ran. Mutation-checked: with copies back under the gate, none was.
- **By hand** (three nodes, one machine):
  - one CopyObject of 1 GiB, 26.9 s within a bucket and 31.8 s between two shards;
  - the destination's leader killed four seconds into a 512 MiB copy: the client's retry copied it in 24 s, its bytes
    the source's.
- **The S3 smoke** with PyIceberg (85), the stream smokes, and every unit test.

## The review

An independent agent reviewed the diff `ed1d7f1..93e7f0a` (`src`, `tools`) against ADR-0146, ADR-0061 and the
rules, reading only. **Two Highs, five Mediums, three Lows.** It found no way for a client to set or reuse a copy's
step fields or token.

### A. Found and fixed

1. **High (H1): a copy's pushed extents could be swept on a follower before its record came.**
   - The five minutes after which the commit pushes them again were counted from the push's end.
   - A follower's sweep counts each extent's age from its arrival, so a slow push plus a long wait for the gate could
     pass its ten minutes.
   - The age is now counted from before the first extent goes.
   - The skip also holds only while the shard's group is the one pushed to.
2. **High (H2): the leader could sweep a committed copy's own extents** between staging its record and persisting it.
   - The S3 server let them go at the commit, while the sweep spares only the extents of entries already durable.
   - Now the front releases them after the commit, at a point in the log (`releaseSpared`).
   - The sweep spares them until the log is durable through that point; after that, the entry that names them spares
     them.
3. **Medium (M1): spared extents leaked.**
   - A leader that lost leadership, a push that failed, or a commit refused kept a copy's extents spared until a
     restart.
   - The front now releases them on every path after the prepare, whatever came of it.
4. **Medium (M5): extents were read under the store's lock to be pushed,** holding the shard's other writes and reads
   for each read. They are now read without it (`readExtentFile`). An extent's file does not change once synced, and
   one being pushed is named or spared.
5. **Found while checking the fixes: an extent's push to a follower was given a small request's 30 s.** A 64 MiB
   extent written and synced on a node at a load average past 100 missed it, so both 256 MiB copies in the smoke
   answered 503 after five tries. Each push now has 2 minutes (`EXTENT_PUSH_MS`). The same copies passed at a lower
   load before and after.
6. **Lows:**
   - L1: a prepared copy's age is on the monotonic clock, so a step of the wall clock does not keep or drop it;
   - L2: a copy forwarded from another node is waited for past the leader's own waits.

### B. Recorded, not fixed

1. **A large CopyObject answers only when it is done** (M2). An SDK's default read timeout (botocore's 60 s) runs out
   on one of a few GiB here, and its retries each prepare the copy again while the first may still commit.
   - AWS answers such a copy 200 at once and sends spaces while it copies.
   - The runbook says to raise the client's read timeout for large copies, or to use a multipart copy (the CLI and
     managed transfers do).
2. **A copy's admission is checked outside the gate** (M3). Copies prepared side by side may each pass the store's
   check for space and together exceed it, as two PUTs on `serve` may.
3. **SSE-C on a cluster** (M4): a prepared copy's answer does not echo the customer key's MD5. A cluster's S3 port
   takes no SSE-C (no TLS), so no prepared copy has one.
4. **A prepared copy outlived by its commit:**
   - if the push and the wait for the gate pass its 15 minutes, its commit answers 503, and the client tries again;
   - a client's retry after its commit prepares again before its session is found (L3); the second prepared copy
     waits out its 15 minutes, its extents spared, then is swept.
5. **Prepared copies in memory are dropped only when another copy runs on the node** (their extents are released by
   the front). A node that stops leading keeps their small records until it leads and copies again, or restarts.
6. **Tests not written:**
   - a push slower than five minutes;
   - a sweep forced between a commit and its persist (the unit test covers the store's part);
   - a change of leader between prepare and commit, beyond the by-hand kill;
   - an upload aborted or completed between an UploadPartCopy's two steps;
   - two copies to one key at once;
   - a destination condition that held at the prepare and fails at the commit;
   - a change of the shard's group between push and commit;
   - a run with an SDK's default timeouts.

## After the review's fixes

- **Unit tests:** 582, `tableLookupByIdMeasured` rerun at a lower load (it failed once at a load average of 111).
- **The S3 smoke** with PyIceberg (85).
- **The cluster S3 smoke:** 243, with 11 and 7 small writes answered during the 256 MiB copies.
- **The stream smokes:** 15 and 15.
- **CI:** green for slices 1 and 2 (`93e7f0a`).
