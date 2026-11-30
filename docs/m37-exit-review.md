# M37 exit review: M36's recorded items, large files first (30 Nov 2026)

**M37 closed, 30 Nov 2026** (the owner: "Accept", asked whether they accept ADR-0140 and close M37), with ADR-0140
accepted and B1 to B7 recorded below.

**M37's exit (ADR-0139 item A; ADR-0140, with the owner's defaults and slice 1b added):** a cluster's replica files
of any size sent in parts; a GET's answer streamed through a cluster's front, of any size; tables found by id
without a scan per call; a cluster's finish checking its files in its own step; a replication's role one the server
has; foreign write paths dropped from a replica; M36's missing tests.

## How it was checked

- **Unit tests:**
  - slice 1: `expiredUploadsAbortedOnEveryReplica` (mutation-checked: without the leader's expiry it fails);
  - slice 2: `tablesFoundByIdThroughHints` (mutation-checked: a hint trusted unread fails it),
    `tableLookupByIdMeasured` (2,000 tables in CI: the first lookup 7 ms, each after it at most 4 µs; 10,000 by
    hand: 36 ms and 11 µs);
  - slice 3: `replicaFinishChecksItsFiles`, `replicaForeignWritePathsDropped` (each mutation-checked).
- **The PyIceberg check** (`iceberg_check.py`), on `serve` and through a cluster's node, source and replica on
  different shards:
  - a table with one 96 MiB data file in one row group replicated, its bytes read back;
  - a client's `x-cosmo-replica-table` write and `_replica/start` refused, nothing made;
  - two commits one after the other replicated to the later.
- **The cluster S3 smoke:** the 72 MiB replica read in one GET through each node.
- **The S3 smoke:** a replication's unknown role and another account's role refused.
- **Iceberg Java** (`iceberg_java_check.py`), plain and on a KMS table bucket: a v2 table's position deletes written
  by Iceberg's own writer, replicated, its replica read with them applied.
- **Measured once, by hand:**
  - 72 MiB, 100 MiB and 1 GiB objects read whole through each node of a three-node cluster (1 GiB in about 2 s);
  - 1 GiB of rows (PyIceberg's files up to 536 MB) replicated across a cluster's shards and read back by PyIceberg,
    119 s for the write, the copy and the read;
  - a cluster of new and old (`c9d2f0b`, before slice 1b) nodes: through a new node, a GET whose shard's leader was
    an old node read the same bytes (after the review's H1 fix).

## The review

An independent agent, reading only, given the diff `08dd9dd..0a0716a` (`src`, `tools`), ADR-0140 and the rules.
**One High, two Mediums, four Lows,** all in what M37 built; none loses or corrupts stored data.

### A. Found and fixed

1. **High (H1): a GET lost its body when its shard's leader was a node not yet upgraded.** An old leader answers a
   streamed `/s3` read whole, unframed; the front read it whole, then piped the drained response: the client got the
   answer's length and no bytes, or an empty 200. ADR-0140 §6 said such a node was still read; it was not. Now an
   unframed answer is relayed whole (`PeerHead.whole`). Checked by hand on a cluster of new and old nodes (above).
2. **Medium (M1): a stalled shard server or peer held a streamed GET for ever.** The stream's client has no total
   deadline, and its body reads none. Now each read of a streamed answer waits at most 30 s (`STREAM_IDLE_MS`), then
   the client's transfer is cut short.
3. **Medium (M2): `write.folder-storage.path` was not dropped.** Iceberg Java's location providers still read it
   when `write.data.path` is unset; now it is dropped as the others.
4. **Lows:**
   - L1: a write path is the replica's own only at a `/` after its warehouse, not any path with its prefix;
   - L2: the id hints are let go past 1,000,000, and a miss that finds no table forgets its id's hint;
   - L3: a peer whose shard's server cannot be reached answers unframed 500, so the front tries again as a read is;
     a failure to read the shard's leader answers an S3 InternalError, not a dropped exchange;
   - L4: a large file found at its key with another size fails the copy, not taken as done;
   - (a suspicion, fixed:) a 503 without a length but chunked is relayed with its body, not replaced.

### B. Recorded, not fixed

1. **A mixed cluster:** while some nodes are not upgraded, a whole GET past 64 MiB through an old node, or from an old
   leader, fails as before M37. It goes once every node runs M37.
2. **A lookup of an id no table holds scans** the catalog each time (36 ms at 10,000 tables, under the hold): by a
   caller authorized for that table's ARN. A negative hint would end it.
3. **The role's policies are not evaluated** (B2's rest): copies run as the server.
4. **On a cluster, a role made through IAM** may be refused by a replication's Put until the node's roles reload.
5. **B4's configuration window** (ADR-0140 §3) and **B6's values** (a Put's `status`, `managedByService`), kept.
6. **Tests not written:**
   - a mixed cluster in CI (checked by hand);
   - a client disconnecting, or a peer stalling, mid-stream;
   - a copy taken up again finding a large file there (the HEAD skip);
   - an upload aborted after a refused part;
   - two copies' finishes raced on a cluster (their order is the version check's unit test).
7. **Not traced:** that dropping a stream's `Client` early (a client gone mid-answer) closes its connection.

## After the review's fixes

- **Checks:** 575 unit tests; the S3 smoke; the cluster S3 smoke (217); the PyIceberg check (85, on `serve` and a
  cluster); the Java check (64, and 67 on KMS). CI is green for slices 1 to 5 (`c9d2f0b` to `13dc5be`).
