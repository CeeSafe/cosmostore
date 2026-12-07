# M59 exit review: TLS on a cluster's ports, and writes of up to 5 GiB (7 Dec 2026)

**M59's exit (ADR-0186):**
- **TLS on both of a cluster's ports:**
  - the S3 port (`node --tls-cert/--tls-key/--http2`, reloaded);
  - the peer port (`peer-tls ca=` in the cluster file, `--peer-cert/--peer-key`, a CA-only trust that checks the
    `peer=` address);
  - SSE-C is taken when the client's own connection and the peer links are all over TLS.
- **A PUT or a part of up to 5 GiB, as on S3:**
  - its body is streamed from the front to its shard's leader;
  - the leader writes it as it comes, in copy's three steps, and pushes its extents from their files;
  - no node holds a body whole: the nodes stayed under 190 MiB during a 1 GiB PUT.

## The review

An independent, read-only review of `c455dad..eca6f3d` (2,360 lines added) against ADR-0186, ADR-0001, ADR-0059,
ADR-0068 and ADR-0146. It found 5 defects that mattered and 6 nits. Every one that mattered was confirmed in the
code and fixed.

| | Finding | Fixed |
|---|---|---|
| M1 | Every PUT over 64 KiB, or of unknown length, was streamed: a chunked PutObjectTagging, PutBucketPolicy or replica PUT ran whole on the leader outside the gate, and its 200 reached the client before anything was proposed or synced (against ADR-0001) | Only a PutObject or an UploadPart is streamed (`streamableHead`: a PUT, no copy source, a part's query or a presigned one, no cluster field but the front's own), checked by the front and again by the leader. The shard's S3 server refuses a step's field on any other request (`stepFits`) and on a replica. A success without a token is never answered as done |
| M2 | The leader sent the streamed head to the shard's S3 server before any signature was checked: a sender who knew the cluster's digest could write up to 5 GiB of extents per stream, and set `x-cosmo-` fields such as the client's address | The front signs the prefix (the shard and the head) in `x-cosmo-head-signature`, as a peer request of the path `/s3-stream-head`. The leader checks it, and admits the nonce, before it writes anything. The trailer's signature over the whole body is checked before the commit, without admitting the nonce again |
| M3 | The commit checked the client's SigV4 again at the time of the commit: an upload of more than 15 minutes (5 GiB under 5.7 MB/s), or a presigned URL that expired during it, failed with all its bytes sent | The leader sends the time its first step began (`x-cosmo-signed-at`), and the shard's S3 server checks a commit's signature as of then, if it is no more than 12 hours old and not in the future |
| M4 | SSE-C and `aws:SecureTransport` were decided by whether the leader's node served TLS, not by the client's connection: in a mixed cluster, a key sent in the clear to a plain node was taken | The front marks a request whose client connection is TLS (`x-cosmo-tls`; never the node's plain copy of its front on loopback), and a cluster's S3 server takes SSE-C and answers SecureTransport by it. A copy read carries it, stamped |
| M5 | A pushed extent took an intake turn before its headers were checked, the turn was picked by count rather than by whichever was free, and its room was reserved from an unchecked length | The headers are checked first, then the turn is taken from a channel of two (whichever is free), then the room is reserved |
| N1 | A failed push or commit, or a bad trailer signature, left the prepared write's reservation of up to 5 GiB for 15 minutes | Let go at once by its token (`forgetPrepared`); nothing when its commit took it |
| N2 | An allocation failure between receiving a prepared body and keeping it leaked its reservation and spared extents | Let go on that path too |
| N3 | A chunked body's wait for the leader's answer did not grow with its size | It uses `x-amz-decoded-content-length` when there is no `content-length` |
| N4 | An early refusal at the shard (AccessDenied before the body is read) might reach the client as 503 rather than its 4xx | Not confirmed; it depends on whether `web_server` drains an unread body. Left as is: the client retries, and its retries fail the same way, with the code in the leader's log |
| N5 | The runbook said a node takes only its peers' messages, and ADR-0186 §9 that a client's resend is done once by its request id | The runbook says how a streamed write is signed. §9 now says that a request id makes a front's forward done once, not a client's resend, which is a new request |
| N6 | A doc comment above the wrong function; `extentBytesOf` unused | Moved; removed. An extent push still makes one `Async.blocking` read for each of its client's buffers: a cost, not a defect |

**Checked and fine:**
- **The trailer signature:**
  - it covers the prefix and the whole body;
  - the shard is checked again inside the signed body;
  - the time is checked at the start and again at the end.
- **Commit-only fields:** a client cannot forge `x-cosmo-signed-length` or `x-cosmo-copy-commit` through a front.
- **Peer TLS:** it trusts only the cluster's CA and checks the dialled IP, and every peer client uses it.
- **Ordering:** a commit goes through the gate and is answered only once its entry is applied. Extents are synced
  before a prepared write is kept.
- **No deadlock between two nodes pushing to each other:** a node never pushes to itself.
- **The access log:** a prepare that succeeds is not logged, and its commit is.

## How the fixes were checked

- **New unit tests:**
  - `onlyAnObjectsOrAPartsPutIsStreamed`: PutObject, UploadPart and presigned PUTs are streamed; tagging, a policy,
    a lifecycle, an ACL, a copy, a replica, a step's field and a POST are not;
  - `aStepIsAnObjectsOrAPartsPut`;
  - `aStreamedCommitIsCheckedAsOfItsFirstStep`.
- **Test totals:**
  - `ceesafec test`: 676;
  - the cluster S3 smoke: 269, with PyIceberg;
  - the TLS smoke: 40;
  - the write smoke: 29;
  - the stream smoke: 17;
  - the cluster smoke: 6;
  - the stop smoke: 28;
  - the EC smoke: 20;
  - the EC segments smoke: 4;
  - the moves smoke: 14;
  - the repair smoke: 13;
  - the identity smoke: 25;
  - the maintenance smoke, the S3 smoke and the `serve` TLS smoke: all checks;
  - three chaos runs of 60 s, all linearizable.
- **Not exercised by a test:**
  - an upload of more than 15 minutes;
  - a forged stream on the peer port;
  - a mixed cluster of TLS and plain fronts.

  Each is checked by a unit test of its rule, and by reading the code.

**Accepted** (7 Dec 2026): the owner accepted ADR-0186, closed M59 and chose to release it as v0.13.0.

### After acceptance: the release run's mixed-version check

The v0.13.0 tag's release run (47760850975) failed its check, and published nothing. The stream smoke with node 2 on
the pinned old binary (`OLD_BIN`, a node not yet upgraded) failed 5 of 17 checks: a 40 MiB PUT through an upgraded
node, whose shard node 2 led, was never done. An upgraded front streamed it to `POST /s3-stream`, which the old node
answers 404, and the front answered 503 SlowDown, every time it was sent again. In a rolling upgrade, every PUT over
64 KiB to a shard led by an old node failed until that node was upgraded. CI runs only on tags, so slice 3, which
began the streaming, was never checked this way; the smokes run by hand here all have every node upgraded.

- **The fix:** before the first streamed write to a node, the front asks it `POST /s3-leader` (for shard 0), a path
  of the same release (`takesStreams`). 200: it takes streams, and is kept as one. 404: a node not yet upgraded; the
  write is read whole, up to 64 MiB as before, and sent the old way; asked again a minute after. Any other answer, or
  none, is not kept, and the write is streamed (it fails as that node's failure, as before).
- **Checked:** the stream smoke with node 2 on the old binary (`c9d2f0b`, built with ceesafec 0.95.1 and CeeSafe.Web
  `ccda03a`, as CI builds it): 17 of 17; with every node upgraded: 17; the TLS smoke: 40; the write smoke: 29 (its
  1 GiB PUT timed out twice at a load average of 50 to 67, other processes' compiles; it passed when the load fell
  below 10); `ceesafec test`: 676.
- **The other directions hold:** an old front sends a write whole through `/s3`, which an upgraded leader still
  serves; extents stay at 64 MiB or less, which an old node's peer port still takes.
