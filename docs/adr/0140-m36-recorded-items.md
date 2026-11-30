# ADR-0140: M36's recorded items, large files first (M37)

**Status:** accepted, 30 Nov 2026 (the owner: "Accept", asked whether they accept ADR-0140 and close M37).
Proposed 30 Nov 2026. M37 is ADR-0139's item A (the owner: "A", after asking which was recommended).

## Context

- **M36's exit review recorded B1 to B7** (`docs/m36-exit-review.md`); ADR-0139 lists them.
- **What the code does today** (read for this ADR):
  - **B1:** `prepareSourcePlain` (`src/cluster/tables_replication_cluster.cee`) fails a copy whose data file is over
    `REPLICA_CLUSTER_FILE_MAX` (64 MiB, the front's `FRONT_MAX_BODY`). Every file goes as one PUT through the node's
    front with `If-None-Match: *`; a 412 means a copy taken up again found it there. Rewritten files (delete files,
    manifests, lists) are built in memory and sent the same way, so a rewritten file over 64 MiB fails too.
  - **S3's replicas already send parts** across a cluster (`sendRemote`, `src/s3/replication_remote.cee`, ADR-0078
    §4): CreateMultipartUpload, each part, CompleteMultipartUpload, and the upload aborted when a part or the
    completion fails. CompleteMultipartUpload here takes no `If-None-Match`.
  - **A replica's warehouse writes are authorized per key** (`tableDataAllowed`, with `x-cosmo-replica-table` signed
    by the account's key), so an upload's calls pass the same check as a PUT.
  - **Nothing aborts an upload left in a table's warehouse:** the orphan sweep and the unreferenced-files run list
    objects, not uploads, and a table bucket takes no lifecycle configuration.
  - **B3:** `tableKeyOfId` (`src/s3/tables_replication.cee`) lists every table record and reads each, under the hold
    its caller has, for each status, configuration and copy call (five callers).
  - **B4:** on `serve`, `endReplicaCopy` checks the configuration and every file under the finish's own hold. On a
    cluster both are separate requests: the files' HEADs go through the front before `_replica/finish`, and
    `replicationStillNames` is read on the source's shard before it.
  - **B2:** a configuration's `role` is checked for its ARN's shape only; this server has roles (IAM's, M21, and
    `--roles` files), found by `roleAtIam` and `fileRoleNamed`.

## Decision (proposed)

1. **Large files sent in parts** (slice 1, B1):
   - **CompleteMultipartUpload takes `If-None-Match: *`,** as AWS's does since 2024: 412 when the key exists, the
     upload left to its caller. A completion is one step, so the check is in it. (Found built, ADR-0014's
     conditions: `putConditionOf` and `completeWith`.)
   - **A file over 16 MiB goes as an upload** of 16 MiB parts (the last smaller), at most 10,000 (156 GiB); a file
     of 16 MiB or less as one PUT, as now. A source file streams off the store a piece at a time (`ReplicaFileBody`); a
     rewritten one is sent from its bytes, a part a slice.
   - **Its completion carries `If-None-Match: *`:** a 412 is a file already there (a copy taken up again), done, and
     its upload aborted. Before a large file, a HEAD of its key skips one already there of its size.
   - **A failed part or completion aborts the upload,** as S3's replicas do, and fails the copy with its reason; the
     next maintenance pass copies again.
   - **An upload left behind** (its leader gone between a part and the abort) is aborted by the store's upload
     expiry, 7 days, as on `serve` (`--upload-expiry-hours`). A cluster's shards did not apply that expiry, only
     lifecycle rules, and no table bucket takes those: each shard's leader now applies it as a write, so every
     replica applies the aborts. (Proposed first as a one-day sweep of a replica's uploads; the expiry `serve`
     already has covers it, and every other upload a cluster left, with no new rule.)
   - **The finish's check** compares each large file's size at the destination with the source's.
   - **`serve` is unchanged:** its copy writes into its own store, with no request limit.
2. **Tables found by id without a scan** (slice 2, B3):
   - **A hint per table bucket, id to record key,** kept in memory beside the store (the S3 app's on `serve`, each
     shard slot's on a cluster), filled by every scan and by every lookup;
   - **every hit verified:** the record at the hinted key read and its `id` compared, so a rename, a drop or a purge
     makes a hint miss, never a wrong answer;
   - **a miss scans off the hold,** as the orphan sweep's reads (M36 slice 0), and its answer is verified under the
     hold;
   - **no new record or format:** the hints go with the process, and the first lookup after a start scans.
   - **As built** (slice 2): the hints are the store's (`lookupHint`, `noteLookupHint`: memory only, beside its
     rename tokens), named by the hidden bucket and the id, and `tableKeyOfId` takes the store mutably to note them.
     **A miss scans under the hold, as before, not off it:** the scan notes every table's id it reads, so it runs once
     per table bucket after a start, and then only for an id no table holds (a replica dropped and its copy started
     again). Measured: at 10,000 tables the scan is 36 ms and a hinted lookup at most 11 µs (2,000 in CI: 7 ms and
     4 µs), so the hold no longer grows with the catalog after the first; moving the one scan off the hold would
     split five synchronous calls around an await, for 36 ms once.
3. **The cluster's finish and the other items** (slice 3):
   - **B4, the files:** `_replica/finish` carries the replica's keys and their sizes, and the destination's shard
     checks them in the finish's own step, as `serve` does. The HEADs through the front go.
   - **B4, the configuration: kept,** with a test that bounds it. The source's configuration and the replica's finish
     are on different shards, so no one step holds both. The window is one request; AWS's replication is
     asynchronous and makes no promise for a copy in flight when its replication is removed; the replica stays
     read-only, and `DisassociateTableReplication` makes it a table of its own.
   - **B2: a known role.** A Put's `role` names a role this server has (IAM's or a `--roles` file's), else
     ValidationException. The copy still runs as the server: AWS does not list which actions the role must allow, so
     no policy of the role is evaluated, recorded as a B item.
   - **B5: `write.*.path` dropped.** A replica's `write.data.path`, `write.metadata.path` and
     `write.object-storage.path` that name a place outside the source's own warehouse are left out of the replica's
     properties, so after its disassociation an engine writes under the replica's own location.
   - **B6: kept.** A Put's `status` and `managedByService` stay as chosen: the model gives no value to compare.
   - **As built** (slice 3): `_replica/finish` carries `files`, each `{key, size}` the copy sent (or found there), and
     `replicaFilesThere` checks them in the finish's call on the replica's shard, before its metadata is written; a
     finish without them (a node not yet upgraded) checks none. The role is checked in `serveTables`, before the call,
     by `roleAt` as AssumeRole finds one (the roles file's and IAM's, by its last name part), BadRequestException
     otherwise. `dropForeignWritePaths` runs after the paths' swap, on `serve` and a cluster.
4. **The checks** (slice 4, with B7's tests):
   - **unit:** an expired upload aborted on every replica of a shard; hints after a rename, a drop and a purge; the
     role checked; the paths dropped; mutation-checked where they guard data (the expiry, the size check, the hint's
     verification);
   - **B7:** two concurrent copies of different versions on a cluster (the older finish refused); a client outside
     the cluster sending `x-cosmo-replica-table` or `_replica/*` (stripped by the front, then AccessDenied); a real
     engine's position deletes (Iceberg Java writing a v2 table's merge-on-read delete), replicated and read;
   - **the cluster S3 smoke:** a table with a 96 MiB data file replicated across shards, read by PyIceberg, in CI
     (sent in parts; a copy taken up again finds its file there);
   - **measured once, recorded:** a 1 GiB data file through a cluster; the replication calls on a table bucket of
     10,000 tables, their longest hold against today's.
   - **As built** (slice 4): the Java check writes a v2 merge-on-read table's position deletes with Iceberg's own
     writer (positions only), its compaction turned off first so they stay delete files, and reads its replica with
     them applied (64 checks, 67 on KMS); the PyIceberg check (85, on `serve` and a cluster) has a client's
     `x-cosmo-replica-table` write and `_replica/start` refused with nothing made, and two commits one after the other
     replicated to the later. Two copies' finishes out of order are the version check's (`renamedSourceStore`, M36),
     not raced in a smoke. Measured: a table of 1 GiB of rows (PyIceberg's files up to 536 MB) replicated across a
     cluster's shards and read back whole by PyIceberg, 119 s for the write, the copy and the read.
5. **The exit review** (slice 5), by an independent reader.
6. **Answers streamed through a cluster's front** (slice 1b, added below): a whole GET past 64 MiB, through any node.
   - **A GET naming a bucket is streamed** (`routeStreamed`, `src/cluster/front.cee`): routed as a read is, its
     answer's head and then its body sent to the client as the shard's S3 server sends them, a piece at a time.
   - **From this node as the shard's leader:** its linearizable read's wait (`readReady`, split from `leadRead`), then
     the shard's S3 server's answer, piped.
   - **From the leader's node:** the peer `/s3` request carries `x-cosmo-stream` (outside the peer signature: it
     changes only the answer's framing); the leader answers 200 with that field, a 4-byte length, the answer's head
     encoded, then its body as it arrives (`leadStreamed`). An answer without the field is read whole, as before, so a
     node not yet upgraded is still read.
   - **Tried again as a read is** until its head is sent to the client; after that a failure cuts the transfer short
     (the connection closes before its Content-Length), never a short success.
   - **Everything else is as before:** requests are held whole (64 MiB), and HEADs, writes, ListBuckets, S3 Tables'
     and S3 Control's calls are answered whole.

## Found in slice 1: a cluster's answers past 64 MiB

- **A cluster's front holds an answer whole,** at most 64 MiB (ADR-0061 §5, the runbook's limits): a whole GET of a
  larger object fails, a plain bucket's as much as a replica's. Ranged GETs, the AWS CLI's and the SDKs' way for large
  objects, read any size. Measured here: 40 MiB read whole through every node; 72 and 100 MiB not.
- **ADR-0061 says such a GET is refused with EntityTooLarge;** it is not. A client gets 503 (ServiceUnavailable) and
  retries for about 70 s, or 500 (InternalError).
- **PyIceberg reads a row group's column in one request,** so on a cluster it reads no table whose row groups are over
  64 MiB, a source's or a replica's. A replica with a file of 100 MB in 16 MiB row groups reads; the PyIceberg check
  writes its large table so.
- **Added to M37, slice 1b** (the owner: "Go ahead add M37"): the front streams an answer to its client as the
  shard sends it, past 64 MiB, so a whole GET of any size reads through any node, and PyIceberg reads a table whatever
  its row groups. Requests stay held whole (64 MiB, ADR-0060 §8): large writes are uploads of parts. ADR-0061 §5's
  refusal goes with the limit.

## Done when

- A table whose data files are over 64 MiB replicates across a cluster's shards, and PyIceberg reads the replica (its
  row groups under 64 MiB, above);
- a whole GET of a 1 GiB object reads through every node of a cluster, and PyIceberg reads a table whose row groups
  are over 64 MiB;
- the replication calls' hold does not grow with the catalog, measured on 10,000 tables;
- B1 to B7 are each fixed with a test or kept with their reason.

## For the owner to decide

The defaults above are chosen; each can be changed:

- **Part size:** 16 MiB (any from 5 MiB, S3's least, to 64 MiB, the front's most).
- **B4's configuration race:** kept with its reason, rather than a second call that withdraws a replica made after
  its replication was removed.

## Consequences

- **Replication on a cluster serves real tables,** whatever their files' sizes.
- **A cluster's shards expire uploads** after `serve`'s 7 days, as `serve` does.
- **Recorded:** the role's policies not evaluated (B2's rest), and B4's configuration window.
