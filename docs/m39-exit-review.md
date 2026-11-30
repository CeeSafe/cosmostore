# M39 exit review: copies between buckets of two shards (30 Nov 2026)

**M39 closed, 30 Nov 2026** (the owner: "Yes, I accept ADR-0144 and close M39"), with ADR-0144 accepted and B1 to
B9 recorded below.

**M39's exit (ADR-0143 item A; ADR-0144, with the owner's defaults, and the cap they chose after this review):**
- a cluster serves CopyObject and UploadPartCopy whose source is another shard's bucket;
- the source is read at its own shard, as the client;
- one copy is of 64 MiB at most, and a larger object goes by multipart copy, of any size.

## How it was checked

- **The cluster S3 smoke,** between `alpha` and `beta`, two shards' buckets. Its "not yet" check is now copies that
  work:
  - a small copy, with its tags (COPY, REPLACE) and its metadata (REPLACE);
  - the source's condition (412), a source not there, and nothing made for either;
  - a version of a versioned source, and UploadPartCopy of a range;
  - 100 MiB by the CLI's multipart copy, and `aws s3 sync`;
  - an SSE-S3 source sealed again under SSE-KMS, and an SSE-KMS source copied in the clear;
  - an archived source (InvalidObjectState);
  - a user who may write `beta` but not read `alpha`, refused, then copied once `alpha`'s policy lets them read;
  - a client's copy read field refused, and a presigned copy from another shard (NotImplemented);
  - one copy of 100 MiB refused, between two shards and within a bucket;
  - a copy source wholly URL-encoded.
- **Unit tests:** `copyInfoRoundTrips` and `copyReadErrorsNamed`.
- **Mutation-checked:** without the source's authorization at its shard, or without the front's refusal of an
  unstamped copy read, the cluster smoke fails. The refusal's check at first could not tell: its field was signed, so
  stripping it failed the signature either way. It now sends the field unsigned and expects AccessDenied.
- **The S3 smoke** with PyIceberg (85), the stream smokes, and every unit test.
- **Measured** (200 MiB, three nodes on one machine): one CopyObject took 37.5 s within a bucket and 26 to 42 s
  between two shards; the CLI's multipart copy took 8.4 s either way.

## The review

An independent agent, reading only, reviewed the diff `99bda5a..0236a5b` (`src`, `tools`) against ADR-0144 and
the rules. **Two Highs, two Mediums, six Lows.** It found no way past the stamp, no way to read as the node rather
than the client, and no loop.

### A. Found and fixed

1. **High (H1): a source of many parts could not be copied from another shard.** Its facts (every part's size and
   checksum, in hex) went in the copy read's head, past the client's 16 KiB for a head. They now go at the start of
   the body, after a 4-byte length.
2. **High (H2): a copy held its destination shard's write gate for as long as it ran,** and the front waited 15
   minutes for it.
   - A shard takes one write at a time, so a large single copy stalled every other write there. A write queued
     behind it could time out, and land twice when its client tried again.
   - The owner chose a cap: on a cluster one copy is of 64 MiB at most (InvalidRequest past it), as a request's body
     is. A larger object goes by multipart copy.
   - The front waits 2 minutes for a copy.
3. **Medium (M1), with H2:** a copy of 5 GiB would have run past the 15 minutes, its client told it failed and the
   copy landing later. A copy of at most 64 MiB is well within 2 minutes.
4. **Medium (M2): the front chose a copy's shards by its source as sent, not decoded.** A source wholly URL-encoded
   (`alpha%2Fk%2Ftwo`) went to the wrong shard. It is now decoded first, as the shard reads it.
5. **Low (L5):** the copy read's client follows no redirect, since it carries the node's stamp.

### B. Recorded, not fixed

1. **A copy's data is written under its shard's write gate.** Writing it outside, with only its commit under the
   gate, would lift the 64 MiB cap.
2. **A copy is slow to write on a cluster** (a 200 MiB copy in 26 to 42 s, a GET of it in 1.3 s), within a shard as
   across two. This was so before M39.
3. **A cross-shard copy made with a directory bucket's session token** (CreateSession) is AccessDenied.
4. **Through a destination's access point,** a copy within a shard checks its source as the requester the access
   point narrows; a copy from another shard checks it as the plain requester. Whether the two should agree is open.
5. **Error paths drop a copy read's connection rather than shut it down.** A dropped response closes its connection
   (traced in M38), and the source's pins go with it.
6. **The copy read waits 30 s for its head,** so a leader election longer than that fails the copy, where a GET waits.
   A copy's whole answer is waited for 2 minutes whatever its size.
7. **SSE-C is not taken on a cluster's S3 port,** which has no TLS, so a copy's SSE-C is not tested on a cluster.
8. **Once, under a load average past 100, PyIceberg's large table failed to replicate on a cluster** ("A file could
   not be copied to the replica"). The same build passed the whole cluster smoke on its next run (239). The
   replica's parts are PUTs through the front, each waited for 30 s, a path M39 does not change. Under such load a
   part may take longer.
9. **Tests not written:**
   - a source of hundreds of parts, which needs gigabytes; the framing is used by every copy read;
   - a source policy on `aws:SourceIp`;
   - a tagged source copied by a user without `s3:GetObjectTagging` on it;
   - a destination through an access point, and a virtual-hosted copy;
   - the source's leader killed mid-stream;
   - a directory bucket or a table warehouse as a source or a destination;
   - UploadPartCopy's source version from another shard.

## After the review's fixes

- **Unit tests:** 580.
- **The S3 smoke** with PyIceberg (85).
- **The cluster S3 smoke:** 239, with the cap's checks and the encoded source's.
- **The stream smokes:** 15 and 15.
- **CI:** green for slices 1 and 2 (`0236a5b`).
