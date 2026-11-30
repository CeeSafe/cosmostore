# M38 exit review: M37's recorded items (30 Nov 2026)

**M38 closed, 30 Nov 2026** (the owner: "Yes, I accept ADR-0142 and close M38"), with ADR-0142 accepted and B1 to
B3 recorded below.

**M38's exit (ADR-0141 item A; ADR-0142, with the owner's defaults):**
- a lookup of an id no table holds answered without a scan;
- the streamed answers' cases tested in CI: an old leader, a stalled peer, a silent peer, clients gone mid-answer;
- B7 traced;
- the copy's untested paths tested;
- B1, B3, B4 and B5 kept with their reasons.

ADR-0141 first took B, S3 Tables' migrations. AWS's model showed that a migration's source is a Glue Data Catalog
table, which CosmoStore does not have, and the owner chose A instead.

## How it was checked

- **Unit tests:**
  - slice 1: `missingIdsNotedUntilATableIsMade` (mutation-checked twice), and `tableLookupByIdMeasured`:
    - at 2,000 tables in CI, an absent id's first lookup 6.8 ms, each after it at most 1 µs;
    - at 10,000 by hand, 40 ms and 2 µs;
  - slice 3: `replicaFilePathsAgainstItsShard`, against a stand-in for the replica's shard (mutation-checked four
    times), and `replicaFinishesRacedKeepTheLater` (mutation-checked).
- **The cluster stream smoke** (`tools/cluster_stream_smoke.sh`, new), in CI on current nodes and with node 2 built
  from `c9d2f0b`. Every node's peer port is behind `tools/stall_proxy.py`. It checks:
  - a whole read through each non-leader node;
  - a stalled peer, a silent peer, and a silent peer on a HEAD;
  - 50 clients gone mid-answer, with node 1's and node 2's open files back.
- **The S3 smoke, the cluster S3 smoke (217) and the PyIceberg check (85),** on each slice's build.

## The review

An independent agent reviewed the diff `9c25229..03fc55d` (`src`, `tools`, `.github`) against ADR-0142 and the
rules, reading only. **One Medium and four Lows; nothing loses or corrupts stored data.** It could not break slice
1's claim: it traced every path into the index, a raft snapshot, a checkpoint, a truncated log and a create in
group commit.

### A. Found and fixed

1. **Medium: `routeRequest` had the gap slice 2 fixed in `routeStreamed`.**
   - It predates M38, but is the same class.
   - Its retry loop counted only its 20 ms pauses toward `FRONT_WAIT_MS`. A peer that accepted a request and
     answered nothing held a HEAD, a listing or a write with a request id for up to 100 tries of the front's
     30 s.
   - It now counts the time since it began.
   - The stream smoke's "a silent peer, a HEAD" checks it.
2. **Lows:**
   - **The smoke could pass without testing what it names, or fail at random:**
     - an election during a stall could move the shard's leader;
     - the stall also cut the shards' raft traffic.

     Now the proxy stalls only connections opened during a stall. Before each read the smoke checks that node 2
     still leads the bucket's shard, waiting up to 10 s.
   - **The old node's CI build used the head's pins,** so it would break at the next toolchain move. It now builds
     with `c9d2f0b`'s own pins, as the perf gate builds its base, cached by commit only.
   - **`catalogInstalls` counted a catalog-shaped key in any bucket,** so anyone with a bucket could keep the notes
     stale: a cost in speed, never a wrong answer. Now only a table bucket's store bucket counts.
   - **Tests the review found missing, now written:**
     - the stand-in shard checks `If-None-Match: *` on the small PUT and the completion, the upload's id on each
       part, the completion and the abort, and each part's size;
     - a refused finish leaves no metadata file;
     - node 2's open files are checked too.

### B. Recorded, not fixed

1. **An old leader's whole answer** (`readToEndWithin`) has a limit on each read but none on the whole: a node not
   yet upgraded that sends a few bytes every 29 s holds a GET. It goes once every node runs M37.
2. **Kept from ADR-0142 §4:**
   - B1, a mixed cluster's whole GETs past 64 MiB;
   - B3, the role's policies not evaluated;
   - B4, a role made through IAM seen within 2 s;
   - B5, B4's configuration window and B6's values.
3. **Tests not written:**
   - a stall in the middle of a framed head (only the first byte's wait and the body's are tested);
   - that a raft snapshot resets the missing-id notes (it opens a new store, so it does by construction).

## After the review's fixes

- **Unit tests:** 578.
- **The cluster stream smoke:** 15 checks, on current nodes and with an old node 2.
  - With `routeRequest`'s fix reverted, the silent HEAD fails: it is held 301 s, until the client gives up.
  - With the completion's `If-None-Match: *` dropped, `replicaFilePathsAgainstItsShard` fails.
- **The S3 smoke**, with its PyIceberg check (85).
- **The cluster S3 smoke:** 217.
- **CI:** green for slices 1 to 3 (`25b4cc1`, `a65cdce`, `03fc55d`), the first building the old node and running the
  stream smoke twice.
