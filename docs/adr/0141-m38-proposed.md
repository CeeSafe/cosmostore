# ADR-0141: M38, after M37 (proposed)

**Status:** proposed, 30 Nov 2026, after M37 was closed (the owner: "Go ahead start M38").

## Context

- **M37 closed M36's recorded items** (ADR-0140):
  - a cluster's replica files of any size are sent in parts;
  - a GET's answer is streamed through a cluster's front, of any size;
  - tables are found by id through verified hints;
  - a replication's role must be one the server has;
  - foreign write paths are dropped from a replica.
- **M37's exit review recorded seven items** (`docs/m37-exit-review.md`):
  - **B1:** while some nodes are not upgraded, a whole GET past 64 MiB through an old node, or from an old leader,
    fails as before M37. It goes once every node runs M37;
  - **B2:** a lookup of an id that no table holds scans the catalog each time (36 ms at 10,000 tables, under the
    hold), by a caller authorized for that table's ARN. A negative hint would end it;
  - **B3:** the role's policies are not evaluated, and copies run as the server. A Put already checks that its caller
    may make the replicas in each destination (`checkReplicationDestinations`), so the role grants nothing the caller
    lacks;
  - **B4:** on a cluster, a Put may refuse a role made through IAM until the node's roles reload;
  - **B5:** B4's configuration window and B6's values (a Put's `status`, `managedByService`) are kept;
  - **B6:** tests not written: a mixed cluster in CI, a client or peer stalling mid-stream, a resumed copy finding a
    large file already there, an upload aborted after a refused part, and two finishes racing on a cluster;
  - **B7:** not traced: that dropping a stream's `Client` early closes its connection.
- **Remaining from earlier milestones:**
  - **S3 Tables' migrations:** six `…TableMigration` calls (ADR-0125), the last of its API not served;
  - **Iceberg v3's remaining parts** (ADR-0137's C):
    - deletion vectors written by compaction;
    - multi-argument transforms;
    - lineage on branches.

## Decision (proposed)

1. **M38 is one of these items,** each with its own design ADR and its slices.

   | # | Item | Done when |
   |---|---|---|
   | A | M37's recorded items | B2's negative hint; B4's roles read fresh on a cluster's Put; B6's tests (a mixed cluster in CI first); B7 traced. B3 is evaluated, or kept with its reason. **Done when:** a lookup of a missing id costs what a hinted one does, measured; each item has a test. |
   | B | S3 Tables' migrations | The six migration calls, answered as AWS answers them, on `serve` and on a cluster. **Done when:** the AWS CLI and boto3 get AWS's answers, and S3 Tables' API is served here in full. |
   | C | Iceberg v3's remaining parts | Compaction writes its position deletes as deletion vectors in a v3 table; multi-argument transforms; lineage on branches. **Done when:** Iceberg Java reads each, in CI. |

2. **The recommendation is B.**
   - **Why B:**
     - it is the one piece of S3 Tables' API not served, so a client calling it gets an error today;
     - it is bounded: six calls on catalog code that M30 to M37 built and tested;
     - when it is done, S3 Tables is served here in full, a clear place to stand.
   - **Why not A:**
     - none of M37's items is a gap a deployment meets in steady state:
       - B1 goes away once every node is upgraded;
       - B2 costs time only on a lookup of an id that no table holds, by an authorized caller;
       - B3 grants nothing, since the caller's own rights to each destination are checked;
     - its tests are worth writing, but they are cheapest the next time that code is opened.
   - **Why not C:**
     - it still waits for an engine that writes these v3 features through a commit here;
     - compaction writing deletion vectors is a format change in the page writer, its own milestone.
3. **For B, the questions the design ADR answers:**
   - **What each of the six calls takes and answers,** read from AWS's API reference and its model, and which of
     them AWS answers synchronously or as a job with a status;
   - **What a migration moves:**
     - which Iceberg files of a general purpose bucket it reads;
     - whether they are copied into the table bucket's warehouse or referenced in place;
     - how an encrypted source or destination is handled;
   - **Across a cluster:** a source bucket and a destination table bucket on different shards, as M36's replicas go;
   - **Failure:** a migration that stops halfway, what is left behind, and how its status says so.

## For the owner to decide

- **Which item is M38:** A, B (recommended) or C.

## Consequences

- **One design ADR follows the choice,** with its slices.
- **If B is chosen,** S3 Tables' API is served here in full.
- **If A is chosen,** M37's recorded items are closed, or kept with their reasons.
