# ADR-0155: the recorded items of M42 to M44 (M45)

**Status:** accepted, 2 Dec 2026 (the owner: "Yes, I accept ADR-0155 and close M45"). Proposed 2 Dec 2026; its
defaults taken by the owner ("Go ahead with the defaults"), slice 1's route included. M45 is ADR-0154's item A (the
owner: "A.").

## Context

The items, with what the code shows today:

- **G45, a drain's listener (M43 B1).**
  - CeeSafe.Web's `ConnectionServer.run` borrows its `Incoming` (the `Listener`) for the whole run. Its workers
    accept and then serve on the same task, so the borrow lasts as long as any connection is served.
  - When a drain starts, the workers stop accepting, but the socket stays open for up to `graceMs`. The kernel
    completes new clients' handshakes into the backlog, and nothing answers them.
  - lib/std's `AsyncTcpListener` (`lib/std/async.cee`) has `bind`, `accept` and `localAddress`, but no way to stop
    accepting or to close it while an `accept` waits. So the fix starts in lib/std.
  - On hanan, every redeploy drains: zatca's new connections in those seconds wait out their own timeout.
- **A failover's wait outlasting the drain (M43 B4).** A request at a cluster's front waits up to 8 s for a leader
  and 10 s for a commit. Begun late in the drain's 20 s, it is cut off when the grace ends.
- **A follower's extent install holds its store's lock (M42 B3)** while it writes and syncs up to 64 MiB. The load
  check did not lose an election to it, but every request to that shard's store waits behind it.
- **A long copy's pushed extents on followers (M42 B4, unverified).** On the leader, M40's fresh window spares a
  pushed extent from the orphan sweep until its commit. Followers may not keep such a window.
- **`BytesBody.of` copies a pushed peer body on the event loop (M44).** This is about 5% of a busy node's loop, in
  the same place as the hash that slice 5 of ADR-0153 moved.
- **A node's snapshot install writes the open's lines (M43 B5), and the stopping line says "20 s" in its text (M43
  B6).**
- **Tests not written:**
  - M43: the TLS server's stop, a forced drain past 20 s, `OpenReport.progress`'s throttling, and a node with no S3
    servers stopping;
  - M42: Raft's tests at 30 ticks (check-quorum and randomization), and an extent install concurrent with a
    snapshot's.
- **Kept, as recorded, by the owner's earlier choices or by design:**
  - M42 B1 and B2 (failover times; requests wait them out);
  - M43 B2 (the audit check is checked by reading);
  - M43 B3 (SIGHUP ignored).

## Decision (proposed, with defaults)

1. **Slice 1, G45: a drain refuses new connections at once.**
   - **lib/std:** `AsyncTcpListener.stopAccepting()`. It shuts the socket down for new connections, closing it as
     the runtime allows. A waiting `accept` wakes with `AsyncError.Closed`, and later ones fail at once.
     - This is a CeeSafe change with its own ADR and tests, released as the next patch (0.95.42).
     - It is made in a worktree of CeeSafe, not the shared checkout.
   - **CeeSafe.Web:** `Incoming` gains `stop()`, with a default that does nothing (a `MockIncoming` closes its queue).
     `ConnectionServer.run` calls it the moment the drain starts, before the grace.
     - Connections already accepted are served as now.
     - A Web commit, made in a worktree of CeeSafe.Web, not the shared checkout.
   - **CosmoStore:**
     - `ceesafe.toml`'s floor, CI's `CEESAFE_VERSION` and its `CEESAFE_WEB_REF` move together, after `check`, `test`
       and the smokes pass with them;
     - `tools/stop_smoke.sh` checks that a connection made during the drain is refused in under 1 s;
     - G45 is marked fixed in `CEESAFE_GAPS.md`.
   - **Default:** I make the CeeSafe and CeeSafe.Web changes and the CeeSafe release, as with G46. This needs the
     owner's OK, since it touches two other repositories.
2. **Slice 2: the cluster's items.**
   - **M43 B4:** the front bounds a failover's wait by the drain. Once the drain begins, a wait that would run past
     the grace's end, less 2 s, answers `503 ServiceUnavailable` with `Retry-After: 1` instead. A test drains a front
     while a leader is missing.
   - **M42 B3:** a follower installs an extent under a temporary name in its extents directory, then renames it in
     and syncs the directory, outside the store's lock. A per-store install lock serializes it with a snapshot's
     install, which writes the same directory. A test runs the two at once (M42's missing test).
   - **M42 B4:** first a test that holds a copy's push past the sweep's window on a follower.
     - If the extent is swept, followers keep the leader's fresh window for pushed extents.
     - If it is not, B4 closes as verified.
   - **`BytesBody.of`:** the pushed body moves into the request without a copy, if CeeSafe.Web's body API allows
     it. Otherwise the copy runs on the blocking pool for a body of 256 KiB or more, as the hash does.
3. **Slice 3: the small items and the tests.**
   - **M43 B5:** a snapshot install opens its store without the open's lines.
   - **M43 B6:** the stopping line's number comes from `STOP_DRAIN_MS`.
   - **M43 B8's four tests.**
   - **Raft's tests at 30 ticks:** the existing tests stay at 10 for speed. New ones at 30 cover check-quorum and
     the randomized election timeout.
4. **Slice 4: an independent exit review, then its findings fixed.**
5. **Each slice is built, tested, committed and pushed on its own, with CI watched to green.** Slice 1 waits on the
   CeeSafe release; slices 2 and 3 do not, and may go first.

## For the owner to decide

- **Slice 1's route:** I change lib/std and CeeSafe.Web and release CeeSafe 0.95.42 (the default), or G45 is
  handed to whoever keeps those repositories and slice 1 waits for it.
- **Anything else:** the defaults above stand unless changed.

## Consequences

- hanan's redeploys refuse new connections at once, so zatca retries immediately instead of waiting out its timeout
  (once hanan runs a build with slice 1).
- A follower's store answers while an extent installs, and a draining front no longer cuts off a failover's wait.
- The backlog of M42 to M44 is closed or kept with its reasons.

## As built

1. **Slice 1, G45: a drain refuses new connections at once.**
   - **CeeSafe 0.95.46** (ADR 0297, accepted by the owner): `AsyncTcpListener.stopAccepting()` closes the listening
     socket through a shared borrow. A waiting `accept` wakes with `Closed`, and later ones fail at once.
     - It was released through CeeSafe's `release.yml`, on the tag `v0.95.46`, 2 Dec 2026. The version is 0.95.46
       rather than this ADR's 0.95.42, since other releases came first.
     - Windows, the interpreter, CosmoOS and freestanding builds answer `Unsupported`, and the drain goes on as before.
   - **CeeSafe.Web `b14efab`** (Web ADR 0028, accepted by the owner): `Incoming.stop()`, which `ConnectionServer.run`
     calls as the drain starts. `Listener` stops accepting; `MockIncoming` closes its queue.
   - **CosmoStore:**
     - `ceesafe.toml` requires 0.95.46;
     - CI installs v0.95.46 and builds against Web `b14efab`;
     - `tools/stop_smoke.sh` checks that a connection made during the drain is refused within 1 s (curl's exit 7).
     - The old build fails that check (curl's exit 28, a timeout); the new one passes it.
2. **Slice 2, the cluster's items:**
   - **M43 B4:** `stopEndsAt` on the node is set when a stop's drain begins (its start and `STOP_DRAIN_MS`). Every
     failover wait (`frontWaitOver`: the leader's 8 s, the commit's 10 s, a claim's gated wait and its group 0 commit,
     the last two added after the exit review) ends 2 s before it and answers its 503, as a wait that times out does. A test holds the timing (`waitOverAt`).
   - **M42 B3:** an extent pushed or fetched is planned under the store's lock (`planExtentInstall`), written and
     synced without it under `ext-<id>.ce.install-<random>` (`writeExtentInstall`), then renamed in under the lock
     (`finishExtentInstall`).
     - The rename checks the store's extents directory has not changed. A snapshot's install takes the same lock and
       switches the directory, so the store's lock serializes the rename and the switch.
     - The write is not serialized with the switch: it can put its file into the old directory while the install
       removes it (the exit review's I1). So that removal is best effort once the switch is done, tolerates a file
       already gone and lists the extents again once; the next open's `removeOtherStores` removes what is left. No
       separate install lock was needed.
     - The open removes a crash's leftover temporary files, on every store, a cluster's included (the exit review's
       I2), and only the open: a periodic sweep could otherwise remove one mid-write.
     - A test covers the rename, a refused extent, a snapshot between write and rename, and a leftover; another, a
       cluster store's leftover and a store directory removed with an install's file in it.
   - **M42 B4, verified:** a follower spared a pushed extent only by its file's 10 minutes, so a copy committing
     later lost it there; followers fetched it back. Now a follower spares an extent installed from a peer for 35
     minutes (a copy's 30 and 5 more). The installs are forgotten past that; the sweep looks them up in a set it makes
     once. A test fails without it.
   - **`BytesBody.of`:** CeeSafe.Web's body has no owned constructor, so the copy of a body of 256 KiB or more runs on
     the blocking pool (`peerBody`): an extent push, a Raft batch, a rebalance's move.
3. **Slice 3, the small items and the tests:**
   - **M43 B5:** a snapshot install opens its store quietly.
   - **M43 B6:** the stopping and cut-off lines take their seconds from `STOP_DRAIN_MS` (a test).
   - **M43 B8's tests:**
     - `OpenReport`'s throttle, a unit test at given times (`progressAt`);
     - a forced drain in `stop_smoke.sh`: a PUT sent over 40 s is cut off at 20 s, and the server says so,
       checkpoints and exits 0;
     - the TLS server's stop in `tls_smoke.sh`, with a 128 MiB PUT in flight;
     - a node with no S3 servers stopping, in `cluster_smoke.sh`.
   - **M42's tests:**
     - Raft at 30 ticks: a follower campaigns at a random tick in [30, 60);
     - a leader that hears its quorum keeps leading, and one cut off steps down within two election timeouts;
     - an extent install against a snapshot's (above).
