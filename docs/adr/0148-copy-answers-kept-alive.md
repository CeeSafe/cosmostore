# ADR-0148: a long copy's answer kept alive (M41)

**Status:** accepted, 1 Dec 2026 (the owner: "Yes, I accept ADR-0148 and close M41"). Proposed 30 Nov 2026; the
owner took its defaults ("go ahead"). M41 is ADR-0147's item A (the owner:
"Go ahead with A").

## Context

- **A copy answers only when it is done** (`copyObject`, `uploadPartCopy`, `src/s3/copy.cee`). The errors found
  before its bytes move are sent as standard S3 errors:
  - the source's conditions, a key not there, a range;
  - the destination's admission;
  - the authorization.

  Then `runCopy` reads and writes the whole object, the copy commits, and its answer is sent: status, headers
  (`x-amz-version-id`, `x-amz-copy-source-version-id`, the encryption fields) and the `<CopyObjectResult>` or
  `<CopyPartResult>` body.
- **An SDK waits with nothing on the wire** while that runs. botocore's default read timeout is 60 s. Past it, it
  tries again, and each try copies the object again.
- **AWS answers 200 early and keeps the connection alive with whitespace** while it copies. An error during the copy
  goes in that 200's body as `<Error>`. SDKs check a 200 from CopyObject, UploadPartCopy and
  CompleteMultipartUpload for an `<Error>` body; botocore's `check_for_200_error` does.
- **The web server's `Exchange` sends a response without a declared length as chunked** (`flush` sends its head,
  `write` sends each piece as a chunk), so a body can start before its end is known.
- **On a cluster the client talks to its node's front** (`front.cee`), which holds a write's answer whole until the
  destination's leader is done: prepare, push, commit (ADR-0146). The shard's S3 server answers the front, which waits
  up to 30 minutes for a copy; the front is the only part that talks to the client.

## Decision (proposed)

1. **A copy that runs past 10 seconds answers 200 then, and keeps its connection alive** (`COPY_KEEPALIVE_MS`).
   A copy done within 10 seconds answers as now: its standard error, or its 200 with every header.
   - **Its head:**
     - 200, `content-type: application/xml`, no declared length (chunked);
     - the headers known before the copy runs: `x-amz-copy-source-version-id`, and the destination's encryption
       fields, which are decided before the copy.
   - **Its body:**
     - the XML declaration first, so a parser takes what follows as XML;
     - then a space every 10 seconds while the copy runs;
     - then the result element (`<CopyObjectResult>` or `<CopyPartResult>`), or an `<Error>` with the code,
       message and request id a standard error would have had.
   - **What a 200 sent early leaves out:** `x-amz-version-id`, the destination's new version, which is known only at
     the commit. A client that needs it reads it from a HEAD of the key, or lists the versions. Its result element
     carries the ETag, the time and the checksum, as now.
   - **An error during the copy leaves nothing behind,** as now: the copy's writer is dropped (its extents removed),
     or, on a cluster, the prepared copy is released (ADR-0146).
2. **On `serve`, the S3 server keeps the answer alive** (slice 1). The copy runs as a task, and its handler waits on
   it, sending the head at 10 seconds and a space every 10 seconds after. A shard's S3 server on a cluster never
   does: it answers its front, which waits.
3. **On a cluster, the front keeps the client's answer alive** (slice 2).
   - The front runs a copy's routing (`routeRequest`, through `leadWrite` and `leadCopy`, on this node or a peer) as
     a task, and keeps the client's connection alive as above.
   - When the answer comes:
     - a 200 is relayed as its body, the result element, after the spaces;
     - an error is relayed as an `<Error>` body with its code and message;
     - the shard's headers that were not sent in the head are dropped.
   - A peer's hop is unchanged: only the client's own node writes to the client.
4. **A test option sets the 10 seconds** (`--copy-keepalive-ms` on `serve` and `node`, 50 to 600000), so the smokes
   can see the kept-alive answer with copies of a few megabytes.
5. **M40's B2 and B5: kept, with reasons.**
   - **B2:** copies prepared side by side each pass the store's check for space, as two PUTs do on `serve`, whose
     writers also run side by side. A full disk fails the write that hits it, which leaves nothing behind.
   - **B5:** a node that stops leading keeps its prepared copies' records, a few hundred bytes each, until it copies
     again or restarts. Their extents are released by the front (M40's M1).
6. **Checks:**
   - **The S3 smoke and the cluster S3 smoke,** with `--copy-keepalive-ms 50`:
     - a CopyObject and an UploadPartCopy of a few MiB answered 200 with the declaration, spaces, then the result;
     - the AWS CLI reads the result;
     - a destination's `If-None-Match: *` failing at the commit, after the 200 started, reaches the CLI as
       PreconditionFailed, with nothing written.
   - **By hand:** boto3 with its default timeouts copies a 2 GiB object in one CopyObject, on `serve` and on a
     cluster, with one copy done, not several.
   - **As built** (slices 1 and 2):
     - **`src/s3/copy_keepalive.cee`:**
       - `keepCopyAlive`, the head, the declaration, and a space each `copyKeepaliveMs`;
       - `copyFailed`, an `<Error>` after the 200;
       - `writeLateResult`.
     - **`copyObject` and `uploadPartCopy` race a whole copy's run and commit** (`commitWholeObject`,
       `commitWholePart`) against `keepCopyAlive`, on `serve` only.
     - **`sendCopyResult` writes the element into the body** once the head is sent.
     - **The front's `relayCopyKeptAlive`** races `routeRequest` against `keepFrontCopyAlive` for a PUT with a copy
       source.
     - **`--copy-keepalive-ms`** on `serve` and `node`.
     - **On a cluster, a 200 sent early carries none of the shard's headers:** the front does not know the source's
       version id or the encryption fields before the shard answers. So `x-amz-copy-source-version-id` and the
       encryption fields are left out with `x-amz-version-id`. `serve` sends them, since its S3 server knows them
       before the copy runs.
     - **An error after the 200 has no request id** in its `<Error>`.
     - **botocore tries a 200 with an `<Error>` again,** as it does against AWS. A copy that fails at its commit is
       copied again before the client sees PreconditionFailed.
     - **Measured by hand** (boto3 with its default timeouts, one CopyObject between two shards of a cluster on one
       machine, into a versioned bucket):
       - 2 GiB: 50.1 s, one version;
       - 4 GiB: 113.6 s, past botocore's 60 s, one version, its ETag the source's MD5;
       - 4 GiB with M40's build, which does not keep the answer alive: "Read timeout" after 180 s, three tries of
         60 s.
     - **Found while checking:** under a heavy load on one machine (a load average past 40, or 16 busy processes), a
       shard's leader can change during a large copy. Its commit then finds itself no longer leading (421), and the
       copy answers 503: a client tries again. The smoke's raw copy checks try again on 503 as a client does. This
       was so before M41, and M40's smoke went through the CLI, which retries.
7. **Slice 3: the exit review,** by an independent agent reading only, with its fixes; `docs/m41-exit-review.md`.

## For the owner to decide

- **The design's defaults:**
  - the 200 starts after 10 seconds, with a space every 10 seconds;
  - a 200 started early leaves out `x-amz-version-id`;
  - M40's B2 and B5 are kept.

## Consequences

- **A single large CopyObject works with an SDK's defaults,** on `serve` and on a cluster, and is done once.
- **A long copy's answer has no `x-amz-version-id`.**
- **A copy's errors past 10 seconds come in a 200's body,** as AWS sends them.
