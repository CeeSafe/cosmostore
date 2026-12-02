# M45 exit review: the recorded items of M42 to M44 (2 Dec 2026)

**M45 closed, 2 Dec 2026** (the owner: "Yes, I accept ADR-0155 and close M45"), with ADR-0155 accepted.

**M45's exit (ADR-0155):**
- a stopping server refuses new connections at once (G45): CeeSafe 0.95.46's `AsyncTcpListener.stopAccepting`
  (CeeSafe ADR 0297) and CeeSafe.Web `b14efab`'s `Incoming.stop()` (Web ADR 0028);
- a draining front ends a failover's wait before its drain does (M43 B4);
- a follower installs extents without its store's lock (M42 B3), and spares a copy's for its longest wait (M42 B4);
- large peer bodies are copied off the event loop;
- the small items (M43 B5, B6) and the missing tests (M42, M43 B8).

## The review

An independent, read-only review of `4bcd620..77bc9fe`, against ADR-0155 and AGENTS.md. It found 2 important
findings, 2 minor findings and 3 nits, and checked these as fine:
- the install path apart from I1:
  - the temporary name and its nonce;
  - the header checked before anything is written;
  - write, `syncData`, close, rename, then the directory's sync;
  - `installed` pushed under the lock in the rename's step;
  - two installs of one id;
  - all I/O through `Fs` and `DurableFile`, with no new drop doing I/O;
- B4's 35 minutes (`FRONT_COPY_MS` and 5), and its test failing without the fix;
- the stop's timing: `stopEndsAt` set before the drain starts, `waitOverAt`'s units and its 0, with no off-by-one;
- `peerBody`'s threshold and its three callers;
- the stop lines, `progressAt`, and a snapshot's quiet open;
- the smokes:
  - `stop_smoke`'s refusal check (curl's exit 7 within 1 s);
  - per-run log counts;
  - `slow-put`'s "cut off";
  - `cluster_smoke`'s PIDs;
- the pins and docs: `ceesafe.toml`, CI, AGENTS.md, and the G45 and G46 rows.

| | Finding | Fixed |
|---|---|---|
| I1 | An extent's install writes into the store's extents directory without its lock; a snapshot's install, after its switch, removes the old directory and failed on a file that arrived or left meanwhile (`ENOTEMPTY`, or a `NotFound` unlink). The replica was then marked failed until a restart | The old generation's removal is best effort once the switch is done; `removeStoreDirectory` tolerates a file already gone and lists the extents again once; the next open's `removeOtherStores` removes what is left. ADR-0155's As built no longer says the lock serializes the write |
| I2 | A crash's leftover install file was removed only by the non-Raft open's sweep, so a cluster store, where every install happens, kept it for good | `removeInstallLeftovers` runs at every open; a test on a Raft store, which fails without the fix (`expected 0, got 1`) |
| M1 | A claim's gated wait (`changeClaim`) and group 0's commit wait (`group0Write`) ignored a stop's drain, so a claim during one was cut off instead of answered 503 | both use `frontWaitOver` |
| M2 | The sweep scanned every recent install for each orphan, under the store's lock; forgetting assumed the wall clock never steps back | a set of recent ids made once per sweep; `forgetInstalledBefore` looks at every entry |
| N1 | `front_tests` holds only `waitOverAt`, not that the stop sets `stopEndsAt` | kept: `stopNodeOnSignal` sets it in one line before the drain, and the smoke's forced drain exercises the path |
| N2 | The plan's "a test runs the two at once" is sequential: it imitates a snapshot by opening another directory | the new test removes a store directory with an install's file in it; the race itself is not made deterministic |
| N3 | `tls_smoke`'s 128 MiB PUT may end before the SIGTERM on a fast machine, so its stop is then not mid-PUT | kept: the check still holds the stop's exit and checkpoint; the forced drain in `stop_smoke` covers a PUT cut mid-body |

## How the fixes were checked

- `ceesafec check` and `fmt --check` are clean, with ceesafec 0.95.46 and CeeSafe.Web `b14efab`.
- The new test passes, and fails with I2's fix reverted.
- `ceesafec test`: 597 passed, 0 failed.
- Against the build with the fixes, these pass:
  - the S3 and TLS smokes;
  - the cluster smoke (6) and the cluster stream smoke (15);
  - the stop smoke (28), with its refusal at once;
  - the short-answer check (7).
