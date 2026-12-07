# ADR-0186: TLS on a cluster's ports, and writes past 64 MiB (M59)

**Status:** accepted, 7 Dec 2026 (the owner accepted it, closed M59 and chose to release it as v0.13.0), as built, with the exit review's fixes (`docs/m59-exit-review.md`). Proposed 6 Dec 2026. Asked which gap to take next, after S3 Select was turned down (ADR-0185), the owner
said: "Tackle cluster TLS and its 64 MiB body limit".

## Context

- **A cluster's two ports are plain HTTP/1.1:**
  - **The S3 port, the front** (`node … --listen`) has no TLS. So SSE-C, which needs TLS, is refused there, and HTTP/2
    over TLS (ADR-0183) cannot be offered.
  - **The peer port** (`peer=` in the cluster file) carries Raft's messages, extents and forwarded S3 requests. Every
    request on it is signed (ADR-0059 §4): a node takes nothing it did not sign for. But on an untrusted network its
    bytes, which are objects, can be read. ADR-0059 left its TLS "a slice of its own". The runbook asks for a
    private network.
- **A request body is at most 64 MiB** (`FRONT_MAX_BODY`) because nothing on the way streams it:
  1. the front reads the whole body;
  2. it forwards it in one signed request to the shard leader's peer port, which reads it whole to check the
     signature, whose digest covers the body (`NODE_MAX_BODY`, 1 GiB);
  3. under the shard's write gate, the leader sends it to the shard's own S3 server on loopback (`leadGated`);
  4. that server writes the object's extents;
  5. the leader pushes them to a majority (ADR-0061) and proposes the record.

  A PUT larger than 64 MiB is refused with `EntityTooLarge`. Every SDK's multipart upload keeps under it with parts of
  8 to 16 MiB, but a part is at most 64 MiB, and a client that sends one large PUT fails where `serve` takes 5 GiB.
  GETs already stream (ADR-0140 §6), and copies already move their data outside the gate in three steps: prepare,
  push, commit (ADR-0146).
- **What CeeSafe.Web gives:**
  - a `TlsAcceptor` for the listeners, and `serve` already uses one, with reload (ADR-0019);
  - a `TlsConnector` for web_client, with a `TlsConfig.client()` that trusts given roots (`trustPem`);
  - web_client's `BodySource`, which streams a request body and sends trailer fields after it.

## Decision

### TLS

1. **The front.** `node … --tls-cert <pem> --tls-key <pem>` serves S3 over TLS as `serve` does:
   - TLS 1.2/1.3, reloaded when the files change;
   - `--http2` beside it (ADR-0183);
   - SSE-C then accepted on the cluster, as on `serve` with TLS. Today a shard's S3 server is never `secure`, so it
     refuses a request that brings a customer key (`InvalidRequest`, `src/s3/server.cee`). A customer key goes from
     the front to the leader on the peer port, so the shards' servers are made `secure` only when both the front and
     the peer port are TLS (item 2).

   Each node has its own front certificate and key, since each node answers S3.
2. **The peer port.** A cluster file line `peer-tls ca=<pem>` turns it on:
   - each node listens on its `peer=` address with TLS, its certificate from `node … --peer-cert <pem> --peer-key
     <pem>`, signed by that CA;
   - each node dials its peers with TLS, trusting that CA alone, and checks that the peer's certificate names its
     `peer=` address (an IP address in its subjectAltName);
   - the signatures stay: TLS adds secrecy, and the signature still names the sender and binds the request to the
     cluster file. No client certificates, since the signature already authenticates the sender.

   The line is in the cluster file, so in its digest, so every node agrees on it. Turning it on or off is a
   whole-cluster change: stop the nodes, change the file, start them. A rolling change (a node taking both, by
   sniffing the first byte, until every node dials TLS) is a later item.
3. **The shards' own S3 servers** stay plain on loopback (127.0.0.1): nothing leaves the host.
4. **Tools.** `tools/cluster_ca.sh` makes a CA and each node's peer certificate, for the smokes and as an operator's
   example. The deployment guide shows the CA's files and their modes.

### Writes past 64 MiB

5. **The front streams a write's body,** for a PUT or an UploadPart:
   - it opens the forward to the leader at once and sends the body as it arrives, never holding more than a buffer;
   - a body of up to 64 KiB is still read whole and sent as now, so small writes and every other request keep their
     path.
6. **A streamed forward** is `POST /s3-stream` on the peer port:
   - its body begins with the shard and the request's head (method, target, headers), then the client's body as it
     comes; the shard is also a header field (`x-cosmo-shard`), so a node that does not lead it answers 421 before
     reading the body;
   - the peer headers are today's but the signature, which goes in a trailer field: the same HMAC, over the whole
     body's SHA-256, so it covers the head and the body. The leader checks the headers first, and the signature at the
     body's end against the time the request began.

   (As built, slice 3: the head went into the body rather than a header field, since a head can be longer than a
   field's limit, and the one hash then covers both.) The front streams to a leader it knows of on another node; when
   it leads itself or knows of no leader, it reads the body whole and routes it as before, which slice 4 changes.

   The node writes the body as it receives it (item 7), but acts on it only once the trailer's signature holds. A body
   whose signature fails, or that never ends, leaves only uncommitted extents, which the upkeep sweeps (ADR-0061 §4).
7. **At the leader, a streamed write runs in copy's three steps (ADR-0146),** generalized from copies to writes:
   1. **prepare, outside the gate:** the body goes into the shard's S3 server with the prepare field, and the server
      checks it as a PUT (signature, `Content-MD5`, checksums, aws-chunked) and writes its extents, staging nothing;
   2. **push, outside the gate:** the extents go to a majority, one at a time;
   3. **commit, under the gate:** as a copy's commit, the record that names them is proposed.

   So a 5 GiB PUT holds no shard's other writes behind it. A request id answered before (ADR-0068 §4) is answered
   again, not written again.
8. **The limits become `serve`'s:** a PUT of up to 5 GiB, a part of up to 5 GiB, and so an object of up to 5 TiB by
   multipart upload. `NODE_MAX_BODY` stays for unstreamed peer requests (Raft batches, extents), which are bounded
   anyway.
9. **When the leader changes mid-body,** the write fails with 503 `SlowDown`, and the client sends it again (every SDK
   retries it). A forward that has started cannot be rerouted: its body has gone. (A client's resend is a new
   request, with a new id: a request id makes a forward that a front sends again done once, not a client's.)

**As built, slice 4:**
- **The commit's length.** A streamed write's commit carries no body, but its client's signature may cover its
  `content-length`. The leader sends that length in `x-cosmo-signed-length`, and the shard's S3 server puts it back in
  place of the commit's own before it checks the signature: only for a commit, and only on a cluster, whose front drops
  a client's `x-cosmo-` fields.
- **The checks of a streamed PUT** (its signature, Content-MD5, checksums, aws-chunked, its size and admission) run in
  its first step, as a PUT's do; its commit checks its conditions (If-Match, If-None-Match) under the gate. A prepared
  write reserves its size, as a prepared copy does, and spares its extents from the sweep as it makes them.
- **Access logs.** A first step that succeeds is not logged; its commit, which answers the client, is. (A prepared
  copy's first step and its plan were logged before: they no longer are.)
- **No leader known:** a front that holds the shard waits for one; one that does not asks the shard's nodes
  (`/s3-leader`), each in turn, for up to FRONT_WAIT_MS.
- **Memory (§11's check).** Outside the gate, writes side by side push their extents side by side, and each push held
  its 64 MiB extent whole, twice over: a leader reached 842 MiB during a 1 GiB PUT. A push now sends its extent from
  its file a piece at a time, hashed for its signature in a first pass, and a node takes at most two pushed extents
  at a time (each is held whole while it is checked and installed). The nodes stay under 190 MiB in the smoke.

**After the exit review** (`docs/m59-exit-review.md`):
- **The head is signed** in `x-cosmo-head-signature` (the prefix, as of `/s3-stream-head`), and checked, with its
  nonce admitted, before the leader writes anything; the trailer signs the whole body, checked before the commit.
- **Only a PutObject or an UploadPart is streamed;** a cluster's S3 server refuses a step's field on anything else.
- **A commit's signature is checked as of its first step** (`x-cosmo-signed-at`, at most 12 hours old).
- **SSE-C and `aws:SecureTransport` follow the client's own connection** (`x-cosmo-tls`, set by a TLS front), not
  the node's.

### Checks

10. **TLS:**
    - `tools/cluster_tls_smoke.sh`: a three-node cluster with front and peer TLS;
    - the AWS CLI over the front's TLS, and SSE-C;
    - a capture of the peer port showing no plain HTTP;
    - a node with a certificate from another CA refused;
    - a certificate reload on the front;
    - SIGTERM drains.
11. **Writes:**
    - the cluster S3 smoke with a 1 GiB PUT and its GET (and SHA-256 compare);
    - a multipart upload with 200 MiB parts;
    - aws-chunked and `Content-MD5` on a streamed PUT;
    - a leader killed during a 1 GiB PUT (the client's retry ends with the object whole, or absent, never torn);
    - a node's memory during a 1 GiB PUT staying under 256 MiB.

### Slices

1. front TLS (and `--http2`), reload, and its smoke;
2. peer TLS, `tools/cluster_ca.sh`, SSE-C on a cluster with both;
3. streamed forwards: `/s3-stream`, its trailer signature, and the front's streaming;
4. writes in three steps at the leader, the 5 GiB limits, and the write checks;
5. the exit review; version 0.13.0.

## Consequences

- **A cluster can face clients directly,** as `serve` does, and its peer traffic can cross an untrusted network.
- **A client's single large PUT works on a cluster** as on `serve`. Memory stays bounded by buffers, not bodies.
- **Every peer connection costs a TLS handshake** when `peer-tls` is on. Connections are kept and reused by web_client,
  so it is paid per connection, not per request.
- **Not done:**
  - a rolling switch to peer TLS;
  - HTTP/3 on a cluster's front;
  - the cluster's other gaps: rate limits, the audit log and online backups.
