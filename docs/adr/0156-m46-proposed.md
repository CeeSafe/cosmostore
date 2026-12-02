# ADR-0156: M46 proposed

**Status:** decided, 2 Dec 2026: M46 is A (the owner: "A."), designed in ADR-0157. Proposed the same day, after M45
was closed (the owner: "Go ahead win M46").

## Context

- **M45 closed** (ADR-0155):
  - a stopping server refuses new connections at once (G45: CeeSafe 0.95.46, CeeSafe.Web `b14efab`);
  - the recorded items of M42 to M44 are fixed, tested or kept with their reasons.
- **Production:** `serve` holds binfadel's ZATCA objects on hanan, which runs `2d18eaf`; no cluster is in production.
  hanan refuses new connections at once during a stop only once it is redeployed with M45's build. That redeploy is
  an operation, not a milestone, and waits for the owner's word.
- **Recorded and still open:** the smaller items of M38 to M41. They were offered as option B in ADR-0149 and
  ADR-0152 and not chosen; M42 and M44 fixed the two larger ones (M41's B4, a leader lost under load, and M40's B1,
  a large copy's answer).
  - **M41 B3:** a 200 sent early (a long copy kept alive) lacks headers known only at the end. On `serve` there is no
    `x-amz-version-id`. On a cluster, none of the shard's headers are sent: the version ids and the encryption
    fields. A client of a versioned bucket does not learn the new version's id.
  - **M41 B2:** on `serve`, a copy's encryption fields are set before it runs, so an error answered within the time
    may carry them.
  - **M41 B5:** an `<Error>` sent after a 200 has no request id.
  - **M41 B1 (a suspicion):** a copy that ends while its keep-alive waits on a full socket might send buffered bytes
    twice, but only to a client that does not read.
  - **M40 B2:** a copy's admission is checked outside the shard's gate, so copies prepared side by side may together
    pass the store's space check, as two PUTs on `serve` may.
  - **M40 B5:** a node that stops leading keeps its prepared copies' small records until it leads and copies again,
    or restarts.
  - **M38 B1:** an old leader's whole answer (`readToEndWithin`, `src/cluster/front.cee`) has a limit on each read
    but none overall. It goes once every node runs M37 or later.
  - **The tests not written:**
    - from M41: an UploadPartCopy kept alive through a cluster's front, an SSE copy kept alive, `x-amz-version-id`
      on a copy within the time, an `<Error>` after the 200 for a leader change;
    - from M40: a leader change between prepare and commit, two copies to one key at once, a destination condition
      that fails only at the commit, a run with an SDK's default timeouts, and four more;
    - from M38: a stall in the middle of a framed head.
- **Remaining from earlier milestones:**
  - Iceberg v3's remaining parts (ADR-0137's C), which wait for an engine that writes them through a commit here;
  - a Glue Data Catalog (ADR-0141), the first half of S3 Tables' migrations.

## Decision (proposed)

1. **M46 is one of these items,** each its own design ADR with its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | The recorded items of M38 to M41 | M41 B3: a 200 sent early carries the version id, and on a cluster the shard's headers, decided before the copy runs or sent as AWS does; B2 and B5; B1 checked with a client that does not read; M40 B2, admission inside the gate; M40 B5, prepared copies dropped when leadership is lost; M38 B1, an old leader's whole answer bounded overall, or kept since every node runs M37 or later; the tests not written. **Done when:** each has a test, or is kept with its reason; boto3 and the CLI read `x-amz-version-id` from a long copy on `serve` and on a cluster. |
   | B | Iceberg v3's remaining parts | Compaction's position deletes as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |
   | C | A Glue Data Catalog | Glue's databases, tables and partitions, as a Hive table is registered, on `serve` and a cluster. **Done when:** the CLI and boto3 register a Hive table of Parquet files and read it back; migrations follow as their own milestone. |

2. **The recommendation is A.**
   - **Why A:**
     - M41 B3 is visible to clients now: a long copy into a versioned bucket answers without its new version's id,
       on `serve` as on a cluster. It is the one open item a client sees, and hanan runs `serve`.
     - M40 B2 can overfill a volume when copies run side by side, and B5 holds memory on a node that lost its
       leadership.
     - The rest are small. With M45, A clears every item recorded since M38 before new surface is added.
   - **B** still waits for an engine that writes those v3 features through a commit here; none does yet.
   - **C** is large, and worth it only if migrations are wanted.
3. **For A, the questions the design ADR answers:**
   - **M41 B3:** whether the version id is decided before the copy runs, so the 200's headers carry it, or the 200
     waits for it. AWS sends its headers at once, so the first way is the likely one. On a cluster, whether the shard
     sends its headers ahead of the keep-alive.
   - **M40 B2:** the admission inside the gate, or a reservation of the copy's size taken at prepare and released at
     commit or expiry.
   - **M38 B1:** kept if no mixed cluster of nodes before M37 can still exist, since none is in production.
   - **The order:** M41 B3 first (clients), then M40 B2 and B5, then the small items and the tests.

## For the owner to decide

- **Which item is M46:** A (recommended), B or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If A is chosen:**
  - a long copy into a versioned bucket tells its client the new version's id;
  - side-by-side copies respect the store's space;
  - the recorded backlog since M38 is closed or kept with reasons.
