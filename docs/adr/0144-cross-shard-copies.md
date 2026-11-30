# ADR-0144: copies between buckets of two shards on a cluster (M39)

**Status:** accepted, 30 Nov 2026 (the owner: "Yes, I accept ADR-0144 and close M39"), with the cap the owner chose
after the exit review ("Cap at 64 MiB"). Proposed the same day; the owner took its defaults ("Go ahead."). M39 is ADR-0143's item A (the owner:
"Go ahead with A").

## Context

- **A copy runs where its destination is** (`src/s3/copy.cee`, ADR-0010):
  - **The plan, under the store's lock:**
    - the source's head, its `x-amz-copy-source-if-*` conditions and its restore state;
    - a part's `x-amz-copy-source-range`;
    - the destination's admission;
    - a reader that pins the source's extents.
  - **Then `runCopy`, on worker threads:** it reads the source a piece at a time, opens it if it is sealed (SSE-S3,
    SSE-KMS, or SSE-C with the copy source's key), seals it as the destination asks, hashes the plaintext, and
    commits.
  - **`authorizeSource`** checks `s3:GetObject` (or `GetObjectVersion`) by the source's own bucket's policy, and
    `s3tables:GetTableData` for a table's file. A copy of the source's tags also needs `s3:GetObjectTagging` on the
    source and `s3:PutObjectTagging` on the destination.
- **On a cluster the destination's shard does not hold another shard's bucket.** The front refuses such a copy with
  NotImplemented (`front.cee`, ADR-0060's "later work").
- **What a cluster already has:**
  - **The front strips every `x-cosmo-*` header a client sends.** It keeps one only with the node's stamp,
    `x-cosmo-internal`: an HMAC, under the cluster's secret, of the method, the path, the query and `x-amz-date`
    (ADR-0078 §4).
  - **A shard's S3 server verifies any client's signature itself,** with the same credentials on every node.
  - **The front streams a GET's answer of any size from its shard's leader** (ADR-0140 §6), with an idle limit on
    each read (ADR-0142 §2).
  - **A shard's S3 server holds no cluster secret,** and no client to its node's front. A node's delivery task does
    (`selfTarget`, `deliver.cee`).
  - **The front waits at most 30 s for a whole answer** (`frontClient`'s `totalMs`). That holds for a copy within a
    shard too, which answers only when it is done.

## Decision (proposed)

1. **The destination's shard runs the copy, and reads the source through its node's front.** That reading is a
   *copy read*: the client's own request, sent on to the source's shard. The source's shard authorizes and reads as
   it would for that client, and streams back the source's plaintext. Nothing else changes about a copy.
   - **Why there, not in the front:**
     - the destination's checks, admission, sealing and commit stay as they are on `serve`, unchanged;
     - the front would otherwise have to stream a request body of any size into a shard, which it does not do (its
       limit is 64 MiB).
   - **Why the client's own request:** the source's shard checks its signature, so the requester is the client, with
     their key, session, role, policies and `aws:SourceIp`, never the node. It is authorized there exactly as a GET
     of the source would be.
2. **The copy read** (slice 1):
   - **The destination's shard sends it:**
     - the client's request as it came: method, target, every header, and an empty body;
     - `x-cosmo-copy-read: 1`;
     - the client's address in `x-cosmo-peer`;
     - the node's stamp.

     It goes to its node's front with a client of no total deadline, as a streamed answer's client is, so it is
     read with the idle limit on each read.
   - **The front, given a stamped copy read:**
     - routes it by `x-amz-copy-source`'s bucket (or its access point), streamed, to that shard's leader, and never
       by the request's own bucket;
     - lets the stamped `x-cosmo-copy-read` and `x-cosmo-peer` through.

     Unstamped, both are stripped, as now.
   - **The source's shard, given a copy read:**
     - authenticates the client's signature as for any request;
     - runs `authorizeSource`, and `s3:GetObjectTagging` when the source has tags and the tagging directive is not
       REPLACE;
     - plans the source: its head, conditions, restore state, and a part's range;
     - opens it (the copy source's SSE-C key, from the same request);
     - answers 200, its head carrying the source's facts in `x-cosmo-copy-info`;
     - sends as the body the plaintext of the range.

     The source's facts are its size, content type, metadata (its tags among them), version id and whether it is
     versioned, and its checksum's algorithm and parts.
   - **A failure is answered as a GET's would be:** NoSuchKey, AccessDenied, PreconditionFailed, InvalidRange,
     InvalidObjectState. The destination answers the client with it.
   - **It never writes:** a copy read that is not stamped, or that reaches a server not on a cluster, is
     AccessDenied. A stamped one runs only the read above, whatever its method.
3. **The copy at the destination** (slice 2):
   - **The front no longer refuses a copy from another shard's bucket.** It routes the copy to the destination's
     shard as now, marked `x-cosmo-copy-remote`.
   - **The destination's S3 server**, for a marked copy, plans its admission once the copy read's head is in. Its
     size is the range's, and its checksum's algorithm is chosen as `planCopy` chooses.
   - **`runCopy` takes its bytes from the copy read's body** instead of a pinned reader. It reads each piece async,
     and seals, hashes and writes each on a worker thread, as now.
   - **Everything after the plan is the same code as a copy within a shard:**
     - the metadata and tagging directives;
     - the ACL and lock the request gives;
     - the destination's encryption;
     - `If-Match` / `If-None-Match` on the destination;
     - the ETag and checksum;
     - `x-amz-copy-source-version-id`.
   - **UploadPartCopy** goes the same way, with its range applied at the source.
   - **The S3 server gets the node's front as a target** (`S3App.front`: its URL and the cluster's secret, as
     `selfTarget` has them), on a cluster only.
4. **A copy's answer is waited for longer** (slice 2; 2 minutes since the exit review, with copies capped at 64 MiB
   on a cluster): the front waits up to 15 minutes for a CopyObject's or an
   UploadPartCopy's answer (`FRONT_COPY_MS`), within a shard or across two. Its 30 s cut short any copy that took
   longer: a copy answers only when it is done, and a 5 GiB copy can take minutes.
5. **What a client sees when it fails:**
   - **The source's stream is cut** (a leader lost, a stalled peer past its idle limit): the copy fails, nothing is
     committed, and the client gets InternalError and retries. Its source stays pinned at the source's shard while
     it is read, so a copy is of one version, never of two.
   - **The destination's leader is lost:** as for any write.
6. **Checks** (slices 1 and 2, in the cluster S3 smoke, between buckets of two shards). The smoke's "not yet" check
   becomes copies that work:
   - a small CopyObject, and `aws s3 cp` and `aws s3 sync` between two shards' buckets;
   - a 100 MiB object copied by the CLI's multipart copy (UploadPartCopy), its bytes the source's;
   - a version, the source's conditions (412), the metadata and tagging directives;
   - SSE-S3, SSE-KMS and SSE-C sources and destinations;
   - an archived source (InvalidObjectState);
   - a reader without `s3:GetObject` on the source refused, and its read checked as the client's;
   - a part's range.
   - **As built** (slices 1 and 2, built as one, since neither works without the other):
     - **`src/s3/copy_remote.cee`:**
       - `serveCopyRead`, the source's side;
       - `openCopyRead` and `openRemoteCopy`, the destination's side;
       - the facts, `encodeCopyInfo` and `decodeCopyInfo`, as JSON whose texts are hex;
       - `copyReadCode`, the source's error as the copy's.
     - **`planCopy` is split** into `planSource` and `planDestination`. The copy step is split into `openStep` and
       `writePlain`, so a copy read sends what `openStep` gives, and `runCopy` writes a copy read's pieces with
       `writeIncoming`.
     - **The S3 server's branch for a copy read** comes right after its requester is known, before anything reads the
       request's own bucket.
     - **On a peer, a copy read is led as a streamed read is,** whatever its method.
     - **The front keeps its own copy of the request's bucket name,** so it can mark the request.
     - **A copy read is refused, not routed, without its stamp.**
       - **Found on the way:** stripped, it would have been taken for a cross-shard copy and sent back to the
         destination's shard, which would read again, and again.
       - The front now answers AccessDenied to any request naming `x-cosmo-copy-read` without the node's stamp.
       - A presigned copy from another shard is NotImplemented: its `x-amz-date` is in its query, which the stamp
         does not cover.
     - **SSE-C is not taken on a cluster's S3 port,** which has no TLS, so a copy's SSE-C is not checked there.
     - **Measured on one machine, three nodes** (200 MiB): one CopyObject took 37.5 s within a bucket, and 26 to 42 s
       between two shards depending on the node. The CLI's multipart copy took 8.4 s either way.
       - A copy within a bucket past the old 30 s wait now completes.
       - A copy writes far slower than a GET reads (1.3 s), within a shard or across two: that was so before M39.
   - **Changed after the exit review** (the owner: "Cap at 64 MiB", asked how M39 should handle a copy holding its
     shard's write gate):
     - **A copy holds its destination shard's one-write-at-a-time gate for as long as it runs** (`leadWrite`). So a
       single CopyObject of up to 5 GiB, waited for 15 minutes, would stall every other write to that shard for
       minutes. A write queued behind it could time out, then land twice when its client tried again.
     - **On a cluster, one CopyObject or UploadPartCopy copies at most 64 MiB** (`CLUSTER_COPY_MAX`), as a request's
       body is bounded there. Larger, it is InvalidRequest: refused at the source's shard before anything is sent,
       and checked again at the destination.
     - **A larger object is copied as an upload's parts**, as `aws s3 cp`, `aws s3 sync` and the SDKs' managed copies
       send it, of any size.
     - **The front waits 2 minutes for a copy's answer** (`FRONT_COPY_MS`), not 15.
     - **Recorded:** a copy's data written outside the gate, its commit only under it, would lift the cap.
7. **Slice 3: the exit review,** by an independent agent reading only, with its fixes; `docs/m39-exit-review.md`.

## For the owner to decide

- **The design's defaults:**
  - the copy runs at the destination's shard, reading through its node's front;
  - the front waits 15 minutes for a copy's answer.

## Consequences

- **A cluster serves copies between any two buckets,** as `serve` does: `aws s3 cp`, `aws s3 sync` between
  buckets, and an SDK's multipart copy.
- **A copy within a shard is no longer cut at 30 s.**
- **A shard's S3 server holds the cluster's secret** to stamp its copy reads, as a node's delivery task already
  does.
