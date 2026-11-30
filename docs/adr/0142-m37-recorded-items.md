# ADR-0142: M37's recorded items (M38)

**Status:** accepted, 30 Nov 2026 (the owner: "Yes, I accept ADR-0142 and close M38"). Proposed the same day; the
owner took its defaults ("Go ahead"). M38 is ADR-0141's item A. The owner chose "Switch to A" after B was found to need
a Glue Data Catalog.

## Context

- **M37's exit review recorded B1 to B7** (`docs/m37-exit-review.md`); ADR-0141 lists them.
- **What the code does today** (read for this ADR):
  - **B2:** `tableKeyOfId` (`src/s3/tables_replication.cee`) trusts an id's hint only after it reads the record and
    finds the id there.
    - A miss reads every table record and notes each one's id.
    - When no table holds the id, the miss forgets that id's hint and answers NotFound.
    - The next lookup of the same missing id scans again: 36 ms at 10,000 tables, under the store's hold.
  - **Every new version of a key reaches the store's index through one function,** `installVersion`
    (`src/store/object_store.cee`). That includes a put, a copy, a completed upload, a rename's move and a raft
    entry applied on a cluster. A checkpoint's recovery at open fills the index another way, but no hint exists yet
    at that point.
  - **B4:** a node takes the IAM API's records every 2 s (`credentialsForever`, `CREDENTIALS_EVERY_MS`), from its own
    replica of their shard or from a peer's. A role made through IAM is in a node's sets after that interval and the
    shard's replication lag. Until then, a replication's Put through that node refuses the role.
  - **B6:**
    - the cluster front's streamed answers (ADR-0140 §6) have no test of the cases the review fixed: an old leader's
      unframed answer (H1), and a stalled peer (M1);
    - nothing tests a client gone mid-answer;
    - three copy paths of `sendReplicaFile` have no test: the HEAD skip, the abort after a refused part, and two
      finishes raced on a cluster;
    - **the perf gate** (CI's second job) already builds a base commit beside the head, so CI has built an old
      binary before.
  - **B7:** `pipeBody` returns early when the client goes; the stream's `Client` and `ClientResponse` are then
    dropped. Whether that drop closes the connection to the shard's server or peer is CeeSafe.Web's, not yet read.

## Decision (proposed)

1. **B2, a negative hint** (slice 1):
   - **The store counts the table records it installs.** `StoreState` keeps `catalogInstalls: u64`, raised in
     `installVersion` for a key under `.s3tables/tables/`. It is kept in memory only and starts at 0 at open.
     - The store names the prefix as a constant, with a unit test that it is `tables.cee`'s `CATALOG_TABLES`.
     - A data file's write does not raise it; only a table record's does.
   - **A miss notes the id as missing, with the count.** The next lookup of that id answers NotFound at once, without
     a scan, while the count is the same. A table record installed since then (a create, a rename, a replica's
     record, a restore) makes the note stale, and the lookup scans as today.
   - **Why the count is enough:** the only way an id comes to be held is a table record installed under the prefix,
     and every installed version goes through `installVersion`. A drop or a purge only takes ids away, so a note of
     "missing" stays true through them.
   - **Bounded** as the positive hints are: the same map and the same `LOOKUP_HINTS_MAX`.
   - **Done when:**
     - a lookup of a missing id, the second time, costs what a hinted one does, measured at 2,000 tables in CI and
       10,000 by hand;
     - a test creates a table with the noted id after the note, and the lookup finds it (mutation-checked: without
       the count, it fails).
   - **As built** (slice 1):
     - `StoreState.catalogInstalls` is raised in `installVersion` for a key under `CATALOG_RECORD_PREFIX`;
     - `tableKeyOfId` notes a missing id under `missingHintName` (the hidden bucket, a 1, the id), with the count in
       decimal, and drops that note when the id is found;
     - a store is opened again for a raft snapshot (`installSnapshot`), so its count and its notes start over
       together.
     - **Tests:** `missingIdsNotedUntilATableIsMade` covers a data file's write not counted, a table made after the
       note, and a rename's move. It is mutation-checked twice: a note trusted without its count fails it, and so
       does a count never raised.
     - **Measured** (`tableLookupByIdMeasured`): at 2,000 tables, an absent id's first lookup takes 6.8 ms and each
       one after it at most 1 µs. At 10,000 tables, by hand and with other tests running, they take 40 ms and 2 µs.
2. **B6 and B7, the streamed answers' tests** (slice 2), with no hook added to the server:
   - **A mixed cluster in CI.** The cluster S3 smoke's large read runs a second time, with one node running the last
     commit before slice 1b (`c9d2f0b`). CI builds that binary as the perf gate builds its base, cached by commit.
     The read goes through a new node to a shard whose leader is the old node, and must return the same bytes (H1).
   - **A stalled peer.** A small TCP proxy (`tools/stall_proxy.py`) sits between one node's front and another's peer
     port. It forwards bytes, then stops after a given count. The read must end within `STREAM_IDLE_MS` and 5 s, and
     the node must still serve the next read. For the test, `STREAM_IDLE_MS` is set lower through a node option
     (`--stream-idle-ms`), not compiled in.
   - **A client gone mid-answer.** A client reads part of a large object and closes. The node must keep serving, and
     its open files and connections must come back to where they were (`lsof` on the node's process), over 50 such
     reads.
   - **B7 traced:** read CeeSafe.Web's `Client` and `ClientResponse` drops, and record the answer. If a dropped
     response leaves its connection open, the gap is logged in `CEESAFE_GAPS.md`, and the test above shows whether it
     leaks.
   - **As built** (slice 2):
     - `tools/cluster_stream_smoke.sh` runs three nodes, each node's peer port behind `tools/stall_proxy.py`.
     - CI runs it twice: on current nodes, then with node 2 built from `c9d2f0b`. That binary is built once and cached
       by commit.
     - **The mixed run reads 40 MiB, not 72:** an old leader answers a peer whole, up to 64 MiB (B1).
     - **The tests found three gaps the review had not.** Each is fixed and mutation-checked:
       - **A peer silent before its head held a GET for the length of a pause count.**
         - `routeStreamed` counted only its 20 ms pauses toward `FRONT_WAIT_MS`, so 100 tries.
         - Each try waited out its idle limit, about 50 minutes at 30 s.
         - It now counts the time since it began.
       - **The wait for a streamed answer's first byte was the client's default 30 s,** whatever the body's limit.
         `streamClient` now takes the idle limit for both.
       - **An old leader's whole answer was read with no limit on each read** (`readToEnd`). It is now read by
         `readToEndWithin`, with the same idle limit.
     - **`--stream-idle-ms`** (100 to 600000) sets the idle limit; `STREAM_IDLE_MS` (30 s) is the default.
     - **B7, traced:** CeeSafe.Web's `ClientResponse`, when dropped before `finish`, closes its connection, as its own
       documentation says. The smoke shows it: 50 clients gone after 1 MiB each, and node 1's open files are 54
       before and after.
     - **The proxy closes a connection that dropped bytes once the stall ends,** since its stream is no longer whole.
       A silent stall also cuts the shards' own traffic, so the next read is retried for up to 15 s.
     - **Checks:**
       - 12 on current nodes, and 12 with an old node 2;
       - three mutations, each failing it: the pause count back, the body's idle limit at 600 s, and the old leader's
         read at 600 s.
3. **B6, the copy's paths** (slice 3), each a unit test where the store allows it, or else in the PyIceberg check on
   a cluster:
   - **the HEAD skip:** a copy taken up again finds a large file already there with its length, and does not send it
     again;
   - **an upload aborted after a refused part:** no upload is left behind for the key;
   - **two finishes raced on a cluster:** the later commit's replica stays, whichever finish lands first.
   - **As built** (slice 3):
     - `sendReplicaFile` reaches the replica's shard through an interface, `ReplicaRemote`. On a node it is
       `ThroughFront`, which calls `remoteCall` as before; the tests use a stand-in.
     - **`replicaFilePathsAgainstItsShard`** checks seven cases:
       - a large file sent in three parts and completed, its bytes in order;
       - found there at its size: only the HEAD, nothing sent again;
       - another size there: failed, nothing sent over it;
       - a refused part: the upload aborted, no completion;
       - a completion's error in a 200: failed, aborted;
       - a completion answered 412: done, its upload aborted;
       - a small file: one PUT, and 412 is done.

       It is mutation-checked three times: without the HEAD skip, without the abort, and without the other-size
       refusal, it fails.
     - **`replicaFinishesRacedKeepTheLater`** checks the finish's step in both orders: the later version first and
       then the earlier (the earlier is refused), and the earlier first and then the later (both are taken). Either
       way the record ends at the later version and its metadata. Without the version guard it fails.
     - **Not raced through a live cluster:** a shard runs its `_replica/finish` calls one at a time, under its store,
       so the order of the calls is the race. The test drives both orders.
4. **Kept, with reasons** (recorded in the exit review, and in the runbook where an operator meets them):
   - **B1, a mixed cluster's whole GETs past 64 MiB:** this goes once every node runs M37. Slice 2's CI run covers
     the case M37 fixed (a new node, an old leader).
   - **B3, the role's policies:** a Put already checks that its caller may make the replicas in each destination,
     so the role grants nothing the caller lacks. AWS does not list which actions the role must allow.
   - **B4, a role made through IAM on a cluster:** this window is at most 2 s plus the IAM shard's replication lag.
     AWS's IAM is itself eventually consistent, and documents that a new role may not work at once. The runbook says
     to retry.
   - **B5, B4's configuration window and B6's values:** kept as ADR-0140 kept them.
5. **Slice 4: the exit review,** by an independent agent reading only, with its fixes; `docs/m38-exit-review.md`.

## For the owner to decide

- **The design's defaults:**
  - B4 is kept, not fixed;
  - the mixed cluster in CI is built from `c9d2f0b`, adding one cached build to CI;
  - the stall test uses a node option (`--stream-idle-ms`), not a compiled-in value.

## Consequences

- **A lookup of a missing id stops scanning the catalog** while no table record has been installed since.
- **The H1 and M1 cases are tested in CI,** as are a client gone mid-answer and the copy's three untested paths.
- **M37's other recorded items are kept, with their reasons.**
