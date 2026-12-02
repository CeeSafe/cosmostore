# ADR-0154: M45 proposed

**Status:** decided, 2 Dec 2026: M45 is A (the owner: "A."), designed in ADR-0155. M44 closed the same day (ADR-0153 accepted).

## Context

- **M44 closed** (ADR-0153):
  - a GET that ends short writes why, and its connection is closed;
  - range checks and the short-answer check run in CI;
  - the load check's elections are fixed (ten CI runs in a row).
  - The one cut-off seen, on macOS, was not reproduced. It closes as instrumented: production writes the line if it
    happens.
- **Production:** `serve` holds binfadel's ZATCA objects on hanan (`581398f`), and no cluster is in production.
  - Redeploys there are by SIGTERM. M43 made it drain and checkpoint.
  - zatca reaches it on 127.0.0.1, without the proxy.
- **Recorded and still open:**
  - **M43 B1/G45:** during a drain, new connections hang rather than being refused. The listener stays open but
    nothing accepts, so a client waits out its own timeout, not a quick refusal it would retry elsewhere or later.
    This needs a CeeSafe.Web change. It is the one item that touches hanan's redeploys.
  - **M43 B4:** a request waiting out a failover at a cluster's front (8 s, 10 s) can outlast the drain's 20 s.
  - **M43 B5 and B6:**
    - a snapshot install writes the open's phase lines;
    - the stopping line's "20 s" is fixed in its text.
  - **M42 B3:** a follower's extent install holds its store's lock while it writes and syncs 64 MiB.
  - **M42 B4:** on followers, a long copy's pushed extents may not be spared from the sweep (unverified).
  - **M44 left:** `BytesBody.of` copies a pushed peer body on the event loop (about 5% of a busy node's loop).
  - The tests not written, of M42 and M43.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C), which wait for an engine that writes them through a commit here;
  - a Glue Data Catalog (ADR-0141), the first half of S3 Tables' migrations.

## Decision (proposed)

1. **M45 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | The recorded items of M42 to M44 | G45 in CeeSafe.Web (a drain stops accepting, so new connections are refused at once); the front's failover wait bounded by the drain; a follower's extent install without the store's lock; followers spare a long copy's extents (verified first); B5 and B6; `BytesBody.of` off the loop; the tests not written. **Done when:** each has a test, or is kept with its reason; `stop_smoke.sh` shows a connection during a drain refused in under 1 s. |
   | B | Iceberg v3's remaining parts | Compaction's position deletes as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | C | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - G45 is the only open item that production meets: every redeploy of hanan drains. While it drains, zatca's new
       connections hang until their own timeout, instead of being refused and retried.
     - The others are narrow and known, and each is a latent problem for the first cluster in production: M43 B4,
       M42 B3 and B4, `BytesBody.of`.
     - The milestones since M41 each recorded more than they closed. A closes that backlog before new surface.
   - **B** still waits for an engine that writes those v3 features through a commit here.
   - **C** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **G45:** whether CeeSafe.Web's server closes its listener when a drain begins, or accepts and answers 503 with
     `Connection: close`. It is fixed in CeeSafe.Web, recorded in `CEESAFE_GAPS.md`, and CI's pinned
     `CEESAFE_WEB_REF` moves with it.
   - **The order:** G45 first (production), then the cluster items, then the small ones and the tests.
   - **M42 B4:** verified with a test before anything is changed; kept if the sweep already spares them.

## For the owner to decide

- **Which item is M45:** A (recommended), B or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:** hanan's redeploys refuse new connections at once instead of hanging them, and the recorded
  backlog of M42 to M44 is closed or kept with reasons.
