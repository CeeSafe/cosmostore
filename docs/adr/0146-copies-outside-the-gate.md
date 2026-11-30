# ADR-0146: a copy's data outside its shard's gate; the 64 MiB cap lifted (M40)

**Status:** accepted, 30 Nov 2026 (the owner: "Yes, I accept ADR-0146 and close M40"). Proposed the same day; the
owner took its defaults ("Go ahead"). M40 is ADR-0145's item A (the owner:
"Go ahead with A").

## Context

- **A write on a cluster runs under its shard's gate** (`leadWrite`, `front.cee`), one at a time. In order:
  1. **The exchange:** the shard's S3 server writes the write's extents (files of up to 64 MiB each, ADR-0061),
     syncs them, and stages its records.
  2. **`pushExtents`:** the front reads every extent the staged entries name into memory, all at once, and sends
     each to the shard's other replicas (`POST /extent`). It waits for a majority to have synced them all.
  3. **`proposeStaged`:** the entries are proposed with the write's session (ADR-0068), and the front waits for them
     to be applied.

  A PUT's body is at most 64 MiB, which bounds steps 1 and 2. A copy's is not, so M39 capped a copy at 64 MiB
  (`CLUSTER_COPY_MAX`, the owner's choice after its exit review).
- **Extents nobody names are swept** (`sweepRaftOrphans`, ADR-0061 §4) on every replica, the leader included. That
  happens once no version, upload or unapplied entry names them and the file is more than ten minutes old.
- **On `serve`, writers run side by side:** a PUT's or a copy's writer is made under the store's lock
  (`beginPut`, `beginPart`) and written without it. Only its commit takes the lock (`commitPut`, `commitPart`).
- **A write for a shard led on another node** goes to that node's peer port, and runs there as its `leadWrite`.
  Every write of a shard therefore passes through its leader's `leadWrite`.

## Decision (proposed)

1. **A copy is done in two steps at its destination's leader,** and only the second is under the gate. That covers
   CopyObject and UploadPartCopy, within a shard or across two.
   - **Prepare** (no gate):
     - the leader's `leadWrite` sends the copy to its shard's S3 server marked `x-cosmo-copy-prepare`;
     - the server plans the copy, reads the source (its own store, or a copy read, ADR-0144), and writes and syncs
       the destination's extents;
     - it finishes the writer, but does not commit;
     - it keeps what the commit needs under a token: the finished object, its checksum, metadata, encryption and
       answer fields;
     - it answers with the token and the extents' ids.
   - **Push** (no gate): the front sends those extents to the shard's other replicas one at a time, each read alone,
     never all held at once, and counts a majority as `pushExtents` does.
   - **Commit** (under the gate): the copy again, marked `x-cosmo-copy-commit` with its token. The server commits it
     as `copyObject` or `uploadPartCopy` commits now, with the destination's conditions (`If-Match`,
     `If-None-Match`), object lock and admission checked there. It stages and answers as now.
   - **Then, as any write:** `pushExtents`, which skips the extents the push step got to a majority within the last
     five minutes, then `proposeStaged`.
   - **Why the extents are pushed outside the gate:** pushing is the long part of a large write, as long as writing
     it. Under the gate it would stall the shard's other writes just as the writing does.
   - **Why five minutes:** a follower sweeps an extent nobody names once it is ten minutes old. An extent pushed
     more than five minutes before its commit is pushed again under the gate, so none is ever counted toward a
     majority that a follower may already have swept.
2. **What a prepared copy holds, and for how long** (slice 1):
   - **The S3 server keeps prepared copies in memory,** by a random 128-bit token, for at most 15 minutes
     (`PREPARED_COPY_MS`). Past that, or when its commit fails, a prepared copy is dropped: its extents are named by
     nothing, and the sweep removes them as an abandoned write's. Dropping it does no I/O.
   - **The leader's own sweep spares a copy's extents** while it writes them and while it is prepared. The store
     keeps those ids in memory (`sparedExtents`) and the sweep skips them. A restart forgets them, and the tokens
     with them, so its extents are swept as any orphan's.
   - **A token is the leader's alone.** A commit that reaches another replica, or a leader that has lost its
     prepared copy, answers 503 with `x-cosmo-copy-gone`. The front then runs the whole copy again, prepare and all,
     as it tries a write again within its wait.
3. **The cap is lifted** (slice 2):
   - one copy is of up to S3's 5 GiB (`MAX_PUT_BYTES`) on a cluster, as on `serve`; `CLUSTER_COPY_MAX` goes;
   - the front waits up to 30 minutes for a copy (`FRONT_COPY_MS`), its commit within its usual 30 s.
   - **Why 30 minutes:** a 5 GiB copy at the 10 to 25 MiB/s measured on one machine (ADR-0145) takes 3.5 to 8.5
     minutes; 30 minutes is room for a slower disk or a busier machine.
4. **The source's conditions and the destination's:**
   - **The source's** are checked when it is read (prepare), against the version read. It stays pinned while it is
     read, so a copy is of one version (ADR-0144 §5).
   - **The destination's** are checked at its commit, as a PUT's are: a write to the destination between the two
     is seen by them.
5. **M39's B3 and B4: kept, with reasons.**
   - **B3:** a directory bucket's CreateSession session is its bucket's, checked on its shard, so a session for the
     destination says nothing at the source's shard. A cross-shard copy for a directory bucket goes signed by its key.
   - **B4:** which requester checks a copy's source through a destination's access point is `serve`'s behaviour
     too. Changing it changes `serve`; it is recorded for the access points' own review.
6. **Checks** (slices 1 and 2):
   - **Unit:**
     - a prepared copy committed;
     - expired, and its extents spared until then, swept after;
     - a commit with an unknown token answered "gone";
     - a destination condition failed at the commit, with nothing staged.
   - **The cluster S3 smoke:**
     - one CopyObject of 1 GiB within a bucket and between two shards, its bytes the source's;
     - while one runs, small PUTs to the same shard answered in under a second each, measured;
     - the M39 cap's checks reversed: the 100 MiB copy now works;
     - the leader of the destination's shard killed after the prepare, and the client's retry copies it.
   - **As built** (slices 1 and 2, built as one):
     - **`src/s3/copy_prepared.cee`** holds the copy's two steps, marked by the front:
       - `copyPhaseOf` (only on a cluster);
       - `PreparedCopy`, with `keepPrepared`, `takePrepared` and `takeExpired`;
       - `commitPreparedObject` and `commitPreparedPart`.
     - **`runCopy` spares a first step's extents as its writer makes them** (`ObjectWriter.extentCount` and
       `extentIds`). It lets them go again if the copy fails.
     - **The store's `sparedExtents`,** which `sweepRaftOrphans` skips.
     - **In the front:**
       - `leadWrite` sends a copy to `leadCopy`;
       - `leadCopy` answers a copy done before from its session, prepares, then pushes with `pushIds`;
       - `leadGated` (`leadWrite`'s old body) commits.
     - **`pushExtents` and `pushIds` read each extent when they send it, one at a time per peer, never all at once.**
       That holds for every write, not only copies.
     - **A commit that finds no prepared copy is ServiceUnavailable,** with no field of its own. The client tries
       again, as for any 503 of a write.
     - **The cap is gone,** with `CLUSTER_COPY_MAX`. A copy read checks its size against S3's 5 GiB.
     - **Measured by hand** (three nodes, one machine):
       - one CopyObject of 1 GiB took 26.9 s within a bucket and 31.8 s between two shards, its bytes the
         source's;
       - meanwhile, small PUTs to the same shard went on, the slowest of twenty 3.6 to 4 s (a disk shared by three
         nodes writing a gibibyte each), none held for the copy's length;
       - the destination's leader killed four seconds into a 512 MiB copy: the client's retry copied it in 24 s,
         its bytes the source's.
7. **Slice 3: the exit review,** by an independent agent reading only, with its fixes; `docs/m40-exit-review.md`.

## For the owner to decide

- **The design's defaults:**
  - a prepared copy kept 15 minutes;
  - extents pushed more than 5 minutes before the commit pushed again;
  - the front waits 30 minutes for a copy.

## Consequences

- **A cluster takes a copy of any size S3 takes,** as `serve` does.
- **A copy holds its shard's gate only for its commit:** writes to the shard go on while it reads and writes.
- **A leader holds a prepared copy's state in memory,** lost on a restart or a change of leader. The copy is then
  done again, never committed half.
