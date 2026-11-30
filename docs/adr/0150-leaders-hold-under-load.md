# ADR-0150: a shard's leader holds while its node is busy (M42)

**Status:** proposed, 1 Dec 2026. M42 is ADR-0149's item A (the owner: "Go ahead with A").

## Context

- **How a node keeps its shards' leadership** (`src/cluster/node.cee`, `raft.cee`):
  - **One loop, `tickForever`, ticks every shard of the node in turn, every 100 ms** (`NODE_TICK_MS`). For each
    shard it:
    - waits for the replica's lock, then the store's;
    - runs `tickOf` on the blocking pool (the Raft tick, the drain of the messages to send, and every few ticks the
      upkeep: the sweep, re-wraps, the IAM bucket);
    - then queues the messages.
  - **A leader sends heartbeats every tick** (`heartbeatTicks: 1`).
  - **A follower starts an election after 10 ticks without one** (`electionTicks: 10`), about a second.
  - **The loop logs a tick that took over a second,** with where its time went.
- **Measured** (1 Dec 2026; three nodes on one machine, 16 busy processes started beside them; one copy at a time
  between two shards):
  - the shards' terms went 9 → 13 → 17 → 19 across copies of 70, 100 and 256 MiB: about four elections a copy;
  - each copy answered 503, its commit finding its node no longer led;
  - the slow ticks logged on the leader's node:
    - 1,005 ms and 1,326 ms waiting for a replica's lock;
    - 1,223 ms inside `tickOf`.
- **What the measurement points at** (read from the code, to be confirmed):
  1. **One loop for every shard:** a tick that waits stops every other shard's heartbeats too.
  2. **Blocking work under a replica's lock.** `pushExtents` takes the replica's lock, then the store's, and persists
     the journal (`stagedExtents` → `persistEntries`, an fsync) while holding both. Under load an fsync takes
     seconds, and the tick waits for the replica's lock that long. There are 17 places that take a replica's lock.
  3. **The upkeep inside the tick:** the sweep lists the extent directory, and a re-wrap reads and writes records, on
     the same blocking pool and under the same locks as the heartbeat.
  4. **An election after one second** leaves no room for an fsync or a busy pool on a loaded machine.

## Decision (proposed)

1. **Slice 1: measure where the leader's time goes.**
   - **A lock held long is logged with its holder:** a replica's or a store's lock held over 300 ms names who held it
     and for how long, as the slow tick is logged now.
   - **The load check** (`tools/cluster_load_check.sh`):
     - starts a cluster and `BUSY` busy processes;
     - runs copies of 70 MiB to 1 GiB between two shards, with small writes beside them;
     - reports the shards' term changes, the 503s, and the long holds.
   - **Slice 1's numbers decide slice 2's fixes:** each fix below is kept only if the check shows it counts.
2. **Slice 2: the fixes** (in this order, each measured):
   - **No blocking I/O under a replica's lock.**
     - `pushExtents` reads the last index under it, then lets it go before it persists and reads.
     - The 17 places are read the same way: a replica's lock guards the Raft state only.
     - The journal's persist runs under the store's lock alone.
   - **Each shard ticked by its own task,** so one shard's wait does not stop another's heartbeats.
   - **The upkeep out of the tick:** run by its own task every few seconds, so a sweep or a re-wrap never delays a
     heartbeat.
   - **The election timeout, only if the above is not enough:** raised from 1 s to at most 3 s (30 ticks). A dead
     leader is then replaced within about 3 s instead of 1. The owner decides before it is changed.
3. **Slice 3: held by a test.**
   - **In CI:** the load check with 4 busy processes (a CI runner has few cores), failing on any term change during
     its copies.
   - **By hand:** with 16 busy processes.
   - **And:** a leader killed is replaced within the time measured before M42.
4. **Slice 4: the exit review,** by an independent agent reading only, with its fixes; `docs/m42-exit-review.md`.

## For the owner to decide

- **The design's defaults:**
  - slice 1 measures before any fix;
  - the election timeout stays at 1 s unless the other fixes are not enough, and is then raised only with the owner's
    word;
  - the load check runs in CI with 4 busy processes.

## Consequences

- **A busy node keeps its shards' leadership,** so a large write no longer fails the writes beside it.
- **Long lock holds on a cluster are logged with their holder,** which an operator can read.
