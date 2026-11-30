# M41 exit review: a long copy's answer kept alive (1 Dec 2026)

**M41 closed, 1 Dec 2026** (the owner: "Yes, I accept ADR-0148 and close M41"), with ADR-0148 accepted and B1 to
B6 recorded below.

**M41's exit (ADR-0147 item A; ADR-0148, with the owner's defaults):** a CopyObject or an UploadPartCopy still
running after 10 seconds answers 200, sends the XML declaration and a space every 10 seconds, then its result or an
`<Error>`, as AWS does, on `serve` and through a cluster's front.

## How it was checked

- **The S3 smoke**, a server with `--copy-keepalive-ms 50`:
  - a CopyObject answered 200, chunked, with spaces, then its result;
  - the CLI reading it, and the copy's bytes;
  - a failure at the commit as an `<Error>` in the 200, with nothing written, read by the CLI as
    PreconditionFailed;
  - a long UploadPartCopy completed;
  - a client gone during a long copy, and the server taking the next write.
- **The cluster S3 smoke**, node 3 with `--copy-keepalive-ms 50`:
  - a copy between two shards kept alive by node 3's front;
  - a failure at its commit as an `<Error>`;
  - a client gone during a long copy, and its shard taking the next write through every node.
- **By hand,** boto3 with its default timeouts, one CopyObject between two shards of a cluster:
  - 4 GiB in 113.6 s, past botocore's 60 s, with one version;
  - M40's build timed out after three tries.
- **The stream smokes and every unit test.**

## The review

An independent agent, reading only, reviewed the diff `752eb40..2da5a97` (`src`, `tools`) against ADR-0148 and the
rules. **One High, three Mediums, three Lows.** On `serve` it found a cancelled copy is never acknowledged.

### A. Found and fixed

1. **High (H1): a client gone mid-copy cancelled the copy's routing at its leader.** That leader can be the client's
   own node, in the same task.
   - Cancelled between its commit's exchange and its proposal, the shard's staged entries were left to no one, and
     its next writes waited for them and answered 503 until its leader changed.
   - Cancelled after its commit, the copy's extents stayed spared until a restart.
   - The front's keep-alive now never ends on its own: once its client is gone it stops writing, and the routing
     runs to its end.
   - The cluster smoke checks it: a client gone during a long copy, then the shard's next write through every node.
2. **Medium (M1): a copy answered within the time skipped `shownOf`,** so a 503 of the front's own went out with no
   body, and a 421 as itself. It is shown as every write's answer is.
3. **Medium (M2): a copy that failed after its 200 was logged as a success** on `serve`, its audit and access-log
   lines with no error. The failure written in the body is now `S3Fail.Answered`, which the handler logs as its code
   and sends nothing more for.
4. **Medium (M3): a routing failure after the 200 cut the answer short.** It is now an InternalError `<Error>` in the
   body; a bodyless 421 there is a ServiceUnavailable.
5. **Tests the review found missing, now written:**
   - the S3 smoke's source is 200 MiB, so its copy runs past the first space on a fast machine too;
   - nothing is written by a copy that fails at its commit;
   - a client gone mid-copy, on `serve` and on a cluster.

### B. Recorded, not fixed

1. **A copy that ends as its keep-alive is waiting on a full socket** (L1, a suspicion): the response's buffered
   bytes might be sent twice. Only with a client that does not read.
2. **On `serve`, a copy's encryption fields are set before it runs** (L2), so an error answered within the time may
   carry them.
3. **On a cluster, a 200 sent early carries none of the shard's headers**; on `serve`, no `x-amz-version-id` (ADR-0148
   §1).
4. **Under a load average past 40, a shard's leader can change mid-copy,** which answers 503 for the client to try
   again (so before M41 too).
5. **An `<Error>` after a 200 has no request id.**
6. **Tests not written:**
   - an UploadPartCopy's kept-alive framing through a cluster's front;
   - an SSE copy kept alive;
   - a copy within the time keeping `x-amz-version-id`;
   - an `<Error>` after the 200 for a leader change.

## After the review's fixes

- **Unit tests:** 582.
- **The S3 smoke** with PyIceberg (85).
- **The cluster S3 smoke:** 249.
- **The stream smokes:** 15 and 15.
