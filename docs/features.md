# CosmoStore features

Everything CosmoStore 0.13.0 does, by area. Each section names the ADRs in [`adr/`](adr/) that design it. To compare
with AWS, see [comparison.md](comparison.md). To run it, see [deployment.md](deployment.md). For which clients are
tested and how to set them, see [compatibility.md](compatibility.md).

**What "refused" means here.** A request for something CosmoStore does not do is never silently ignored. An
unknown query parameter, subresource or configuration element gets S3's `NotImplemented` (501) error, or another
explicit error.

- [Storage engine](#storage-engine)
- [S3 API: objects](#s3-api-objects)
- [S3 API: buckets and their configurations](#s3-api-buckets-and-their-configurations)
- [Identity and access](#identity-and-access)
- [Encryption](#encryption)
- [Data protection and lifecycle](#data-protection-and-lifecycle)
- [Events, logs and replication](#events-logs-and-replication)
- [Directory buckets (S3 Express One Zone)](#directory-buckets-s3-express-one-zone)
- [S3 Tables and the Iceberg REST catalog](#s3-tables-and-the-iceberg-rest-catalog)
- [The cluster](#the-cluster)
- [Operations](#operations)
- [Performance](#performance)
- [Testing and verification](#testing-and-verification)

---

## Storage engine

| Feature | What it does | ADR |
|---|---|---|
| **One journal, one order** | A single write-ahead journal per shard holds every change: inline PUTs, extent PUTs, deletes, bucket changes, relocations and checkpoints. With one LSN order and one group-commit sync, a small and a large PUT to the same key can never be replayed out of order. | 0001 |
| **Small objects inline** | Objects up to 128 KiB live inside their journal record. Sealed segments are the packs, so there is no second copy and no per-object file. | 0001 |
| **Large objects in extents** | Larger objects stream into extent files of up to 64 MiB, each synced with its directory *before* the journal record that points at it. Metadata never points at data that is not durable. Objects are up to 5 GiB per PUT, and up to 5 TiB by multipart (10,000 parts), as on S3. | 0003 |
| **Group commit** | Concurrent requests share one `fdatasync` (`F_FULLFSYNC` on macOS). No write is acknowledged before its batch is synced. | 0022 |
| **Recovery** | Truncates a torn tail, but tells a torn tail from corruption in an acknowledged record and refuses to open on the latter. Replaying twice gives the same state. | 0001 |
| **Fail-stop** | After a journal I/O error every mutation is refused, rather than acknowledged and lost on restart. | 0001 |
| **Checkpoints** | Publish the whole index (temp file, sync, rename, directory sync) in steps outside the store lock. Recovery replays only later segments: 1M objects open in about 0.5 s. | 0005, 0028 |
| **Compaction** | Rewrites the live records of sparse segments (under 50% live), in steps, keeping each version's generation. Readers pin the extents they use. | 0005, 0029, 0007 |
| **Space reserve** | A 256 MiB reserve below the capacity and on the volume. A write that would cut into it gets `InsufficientStorage` (507) before any byte is written. Deletes, checkpoints and compaction are always admitted, so a full store can free itself. | 0006, 0040 |
| **`fsck`** | Reads every live object and checks record CRCs, extent CRCs, sizes and MD5s. Changes nothing, and exits 1 on any problem. | 0006 |
| **Durable on every platform** | Positional I/O, `fdatasync` on Linux, `F_FULLFSYNC` on macOS, directory syncs after creates and renames, atomic renames. | 0002 |
| **Versions from day one** | Every object is a version. An unversioned bucket uses the `null` version, so turning versioning on needs no migration. | 0041 |
| **Ordered index** | Listings walk an ordered in-memory index rather than scanning. | 0026 |

---

## S3 API: objects

| Area | Supported |
|---|---|
| **Basic** | PutObject, GetObject, HeadObject, DeleteObject; `Range`; `?partNumber`; `response-*` overrides |
| **Conditional** | `If-Match`, `If-None-Match`, `If-(Un)Modified-Since` on reads; conditional PUT and CompleteMultipartUpload (`If-None-Match: *`, `If-Match`); conditions on copies and renames |
| **Copy** | CopyObject (COPY/REPLACE of metadata and tags, `x-amz-copy-source-if-*`, a source `versionId`, any size up to 5 GiB). A long copy answers 200 at once and keeps the connection alive, as AWS does. |
| **Batch delete** | DeleteObjects, with one sync per batch, version ids and delete markers reported |
| **Multipart** | Create, UploadPart, UploadPartCopy (with ranges), Complete (a retry gets the first answer), Abort, ListParts, ListMultipartUploads (with `delimiter`). Unfinished uploads are aborted after 7 days, or sooner by lifecycle. |
| **Browser uploads** | POST object with a SigV4 policy, including encryption, ACL, tags, storage class and object-lock fields |
| **Integrity** | `Content-MD5`; `x-amz-checksum-{crc32, crc32c, crc64nvme, sha1, sha256}` checked, stored and returned with `x-amz-checksum-mode`; CRC64NVME by default; COMPOSITE and FULL_OBJECT multipart checksums; trailing checksums on aws-chunked bodies |
| **Metadata** | `x-amz-meta-*` (2 KiB), Content-Type/-Encoding/-Disposition/-Language, Cache-Control, Expires |
| **Tags** | Get/Put/DeleteObjectTagging, `x-amz-tagging`, `x-amz-tagging-directive`, `x-amz-tagging-count` |
| **Attributes** | GetObjectAttributes (ETag, Checksum, ObjectParts, StorageClass, ObjectSize) |
| **ACLs** | Get/PutObjectAcl; `x-amz-acl` and `x-amz-grant-*` on Put, Copy, CreateMultipartUpload and POST |
| **Object Lock** | Get/PutObjectRetention (GOVERNANCE, COMPLIANCE), Get/PutObjectLegalHold, `x-amz-object-lock-*` on writes, `x-amz-bypass-governance-retention` |
| **Versions** | `versionId` on Get, Head, Delete, Copy, the tagging, ACL and retention calls, and GetObjectAttributes; `x-amz-version-id` and `x-amz-delete-marker` in answers |
| **Storage classes** | `STANDARD`, `REDUCED_REDUNDANCY`, `STANDARD_IA`, `ONEZONE_IA`, `INTELLIGENT_TIERING`, `GLACIER_IR`, `GLACIER`, `DEEP_ARCHIVE`, and `EXPRESS_ONEZONE` for directory buckets. The class is recorded and reported, but the bytes stay where they are. |
| **Archive and restore** | A `GLACIER` or `DEEP_ARCHIVE` version reads as `InvalidObjectState` until restored. RestoreObject has the Expedited, Standard and Bulk tiers, with AWS's timings (scalable with `--restore-hour-seconds`), and sends restore events. |
| **Rename** | RenameObject, atomically, on directory buckets |

## S3 API: buckets and their configurations

| Area | Supported |
|---|---|
| **Buckets** | CreateBucket (with ACL, grants and object lock), HeadBucket, DeleteBucket, GetBucketLocation, ListBuckets (with `prefix`, `max-buckets`, pagination) |
| **Listing** | ListObjects v1 and v2 (`prefix`, `delimiter`, `max-keys`, `marker`, `start-after`, `continuation-token`, `encoding-type=url`, `fetch-owner`), ListObjectVersions |
| **Addressing** | Path-style always; virtual-host (`<bucket>.<domain>`) with a configured domain; access point aliases and ARNs |
| **Subresources** | `?policy`, `?policyStatus`, `?publicAccessBlock`, `?acl`, `?encryption`, `?object-lock`, `?versioning`, `?lifecycle`, `?tagging`, `?cors` (with preflights), `?notification`, `?replication`, `?logging`, `?inventory`, `?website`, and CosmoStore's own `?quota` |
| **Quotas** | Most bytes and most objects per bucket, set with `cosmostore admin … quota` or `?quota` (not an AWS call) |

---

## Identity and access

| Feature | What it does | ADR |
|---|---|---|
| **SigV4** | Header signing, presigned URLs (with hoisted `x-amz-*` query headers), `UNSIGNED-PAYLOAD`, signed and unsigned aws-chunked bodies with trailers. SigV2 is refused (`InvalidRequest`). | 0008, 0011 |
| **Access keys** | A credentials file, reloaded live: add, rotate or revoke a key without a restart | 0050 |
| **Users and identity policies** | A users file of users, their keys and IAM-grammar policies. Requests are decided as IAM decides within one account: explicit Deny, then Allow from identity, bucket and access point policies. | 0088 |
| **The IAM API** | Users, access keys (with last use), inline user, group and role policies, roles with trust policies, managed policies with versions and attachments, groups, tags and paths. Enough for Terraform's `aws_iam_*` resources and the AWS CLI's `iam`. | 0104, 0108 |
| **STS** | AssumeRole (roles from a file or the IAM API, with trust policies), GetSessionToken and GetCallerIdentity. Session tokens sign S3 requests, scoped by the role, and expire. | 0075 |
| **Bucket policies** | Principals (`*`, keys, users, roles), Allow, Deny and the `Not` forms. Conditions on `aws:SecureTransport`, `aws:SourceIp`, `aws:Referer`, `aws:UserAgent`, `s3:prefix`, `s3:delimiter`, `s3:max-keys` and the encryption keys. A policy with an unsupported key or operator is refused when it is put. | 0043 |
| **Public access** | Public Access Block (all four settings), GetBucketPolicyStatus, anonymous requests where a policy or ACL allows them | 0044 |
| **ACLs** | Canned ACLs and grants to the owner, `AllUsers` and `AuthenticatedUsers` | 0045 |
| **Access points** | General-purpose and directory-bucket access points, with their own policies, aliases, ARNs and scopes. Managed through S3 Control. | 0076, 0082 |
| **Rate limits** | Most requests a second per client address and per access key (`503 SlowDown` past them) | 0053 |
| **Audit log** | A JSON line per request: who, from where, what and the result | 0051 |

There is one account. Grants to other accounts, by email or by canonical id of another owner are refused.

---

## Encryption

| Feature | What it does | ADR |
|---|---|---|
| **SSE-S3** | `AES256`: objects sealed in 64 KiB chunks of AES-256-GCM under a master key from `--sse-key-file` | 0046 |
| **SSE-KMS** | `aws:kms`, with a key id or the default key from `--kms-key-file`, and the encryption context sealed in | 0055, 0090 |
| **SSE-C** | Customer-supplied keys on every read and write call, over TLS only | 0046 |
| **Bucket default** | Get/Put/DeleteBucketEncryption with `AES256` or `aws:kms` | 0046 |
| **Policy conditions** | `s3:x-amz-server-side-encryption`, `…-aws-kms-key-id`, `…-customer-algorithm` | 0046 |
| **Key rotation** | Put a new SSE-S3 key first: upkeep re-wraps up to 1,000 versions a round under it (only the envelope changes, not the bytes, version id or ETag). An old key is refused removal while anything still needs it. | 0100 |
| **KMS API** | `Encrypt` and `Decrypt` over the KMS keys, for Iceberg 1.12's KMS-wrapped table keys | 0173 |
| **TLS** | TLS 1.2/1.3 on `serve`, certificates reloaded live | 0016 |
| **HTTP/2** | Over TLS by ALPN with `serve --http2`, and in the clear by prior knowledge (h2c): many requests as streams of one connection, each request's protocol in the audit log | 0183 |
| **HTTP/3** | Over QUIC on the same port (UDP) with `serve --http3`, named by `alt-svc` on HTTP/1.1 and HTTP/2 answers; the same handler and limits, the same drain on SIGTERM, the certificate reload reaching it | 0184 |

Not encrypted: keys, metadata, sizes, and an SSE-S3 object's ETag. Encrypt the volume if those matter.

---

## Data protection and lifecycle

| Feature | What it does | ADR |
|---|---|---|
| **Versioning** | Enabled and Suspended; delete markers; ListObjectVersions | 0041 |
| **Object Lock** | WORM retention (GOVERNANCE, COMPLIANCE), legal hold, a bucket's default retention | 0047 |
| **Lifecycle rules** | Expiration by days or date, filtered by prefix, tags and size; NoncurrentVersionExpiration with NewerNoncurrentVersions; ExpiredObjectDeleteMarker; AbortIncompleteMultipartUpload; Transition and NoncurrentVersionTransition (up to 8 per rule) along S3's waterfall | 0020, 0042, 0090, 0102 |
| **Archive classes** | Lifecycle archives to GLACIER/DEEP_ARCHIVE; RestoreObject; a restored copy expires after its days | 0102 |
| **CORS** | Bucket CORS rules, preflights answered, CORS fields on matching answers | 0049 |

---

## Events, logs and replication

| Feature | What it does | ADR |
|---|---|---|
| **Event notifications** | Queue configurations to HTTP(S) webhooks (`--notify-targets`). Events: ObjectCreated (`Put`, `CompleteMultipartUpload`), ObjectRemoved (`Delete`, `DeleteMarkerCreated`), ObjectRestore (`Post`, `Completed`, `Delete`), with prefix and suffix filters. Delivered at least once, in order, from an outbox that is the journal itself, so a crash loses no event. | 0048 |
| **Replication** | New versions copied to a bucket on the same server or on a remote S3 endpoint (`--replication-targets`, CosmoStore or AWS), keeping version ids and ETags, with replication status and delete-marker replication | 0077, 0078 |
| **Server access logs** | Log objects in S3's format delivered to a target bucket, with simple or partitioned prefixes | 0072 |
| **Inventory** | Daily or weekly CSV (gzip) reports with a manifest | 0074 |
| **Static websites** | Index and error documents, RedirectAllRequestsTo and RoutingRules, at `<bucket>.<website-domain>`, under the bucket's policy | 0073 |

---

## Directory buckets (S3 Express One Zone)

Directory buckets have names like `<base>--<zone>--x-s3`, with `--zone-id` setting the zone ([ADR-0080](adr/0080-directory-buckets.md)):
- CreateSession sessions, with `ReadOnly` and `ReadWrite` modes, and `s3express:` policies;
- ListDirectoryBuckets and RenameObject;
- S3's limits enforced: always encrypted, `versionId` only `null`, `/` as the only delimiter, no ACLs, no object
  lock, a checksum on DeleteObjects;
- policy, encryption, lifecycle, inventory and quota configurations;
- access points (`<base>--<zone>--xa-s3`) with scopes.

The tests check this with boto3, Go, JavaScript and Java with their sessions, and with .NET with sessions off.

---

## S3 Tables and the Iceberg REST catalog

CosmoStore implements Amazon S3 Tables: managed Apache Iceberg tables with a catalog and background maintenance
([ADR-0083](adr/0083-s3-tables.md) and later).

| Feature | What it does |
|---|---|
| **S3 Tables API** | Table buckets, namespaces and tables; GetTable by ARN; rename; Get/UpdateTableMetadataLocation as a compare-and-set on the version token; tags; storage class; logging; metrics configuration |
| **Policies** | Table bucket and table policies with `s3tables:` actions, `GetTableData`/`PutTableData` for an engine's S3 calls, and `aws:ResourceTag` |
| **Encryption** | `AES256` or `aws:kms` per table bucket or table, fixed at creation; every write into the warehouse is sealed with it |
| **Iceberg REST catalog** | At `<endpoint>/iceberg`, SigV4 for `s3tables`, the warehouse a table bucket's ARN. It serves config, namespaces nested up to 8 levels, tables (create, staged create, CTAS/RTAS, load, commit, rename, drop with purge) and Iceberg views. |
| **Iceberg v2 and v3** | v3 row lineage (including on branches), deletion vectors, multi-argument transforms, table encryption keys |
| **Maintenance** | Snapshot expiry (`maxSnapshotAgeHours`, `minSnapshotsToKeep`), unreferenced file removal, an orphan sweep, and compaction |
| **Compaction** | `auto` and `binpack`. It merges small files and row groups, applies position and equality deletes (removing delete files), rewrites position deletes, and turns them into deletion vectors on v3. It writes Parquet in the table's codec and level (zstd, snappy, gzip, uncompressed) and manifests in its Avro codec. |
| **Engine-encrypted tables** | Tables Iceberg 1.10 and 1.12 encrypt (AGS1 manifests, AES-GCM Parquet, 16- or 32-byte keys, KMS-wrapped keys, keyed deletion vectors) are compacted, have their deletes applied, are expired, swept and replicated without being decrypted outside the engine's keys |
| **Table replication** | Replicas in other table buckets on the same server or cluster: read-only full copies after each commit, with status |

**Engines checked:** PyIceberg, Iceberg Java 1.10 and 1.12, pyarrow and parquet-java readers, Terraform, and the S3
Tables API through the AWS CLI, boto3, Go, JavaScript, Java and .NET.

**Not yet:**
- `sort` and `z-order` compaction;
- record expiration (405);
- `register-table` and `register-view`;
- multi-table transactions;
- credential vending;
- a Glue Data Catalog, and so S3 Tables migrations.

---

## The cluster

`cosmostore node` runs one node of a cluster that replicates and serves S3 through every node
([ADR-0056](adr/0056-the-cluster.md) to ADR-0070; [deployment.md § A cluster](deployment.md#8-a-cluster)).

| Feature | What it does |
|---|---|
| **Raft per shard** | Buckets hash onto 1–256 shards, each its own Raft group (pre-vote, ReadIndex). The journal *is* the Raft log, and a checkpoint is its snapshot. |
| **Placement** | Rendezvous hashing, one replica per failure domain where possible, 1–7 replicas per shard (3 by default) |
| **Linearizable** | Reads go through ReadIndex, and a write is answered once a majority holds it. A forwarded write is done exactly once (request ids). The tests check histories for linearizability under faults. |
| **Large objects** | Extents are synced on a majority of replicas before their record is proposed. A behind replica fetches what it missed. GETs stream at any size. |
| **Erasure coding** | Cold extents (one day by default) and sealed journal segments are coded with systematic Reed-Solomon (GF(2^8), Cauchy): 2+1 on three voters, 3+2 on five, so cold data costs 1.5× rather than 3×. Pieces are re-homed when a holder leaves. |
| **Scrub and repair** | Hourly checks of every replica's data. A damaged copy is repaired from a peer. |
| **Membership** | `standby` nodes joined with `cluster-join` and drained with `cluster-leave`, moving one replica at a time. A node that lost its disk can rejoin. |
| **Everything above, on a cluster** | The S3 API, multipart, versioning, lifecycle, policies, ACLs, object lock, users, IAM, STS, SSE-S3/KMS with live key reloads and rotation, notifications, replication, access logs, inventory, websites, access points, directory buckets, S3 Tables with maintenance and replication, and cross-shard copies |
| **Graceful** | SIGTERM drains requests for 20 s while Raft goes on. A new leader is elected in 3–6 s. |

**Limits:**
- The S3 port takes TLS (`node --tls-cert --tls-key`, and `--http2`; ADR-0186), and the peer port too, with a CA of
  the cluster's own (`peer-tls ca=` in the cluster file, `--peer-cert --peer-key`, `tools/cluster_ca.sh`). Either way
  the peer messages are signed with HMAC under the cluster secret.
- SSE-C needs both ports over TLS, and the client connected over TLS (as is `aws:SecureTransport`). There are no rate limits, audit log or online backups.
- A PUT or a part takes up to 5 GiB, as on S3, streamed to its shard's leader (ADR-0186); other request bodies
  up to 64 MiB.
- Each shard takes one write at a time.
- Buckets are not split across shards.

---

## Operations

| Feature | What it does | ADR |
|---|---|---|
| **Live reloads** | Credentials, users, roles, STS, SSE and KMS keys, webhook and replication targets, and TLS files are read again when they change, within an upkeep round | 0050, 0096 |
| **Stats** | `GET /_cosmostore/stats` (and `cosmostore admin … stats`): latencies, syncs, upkeep debt, space, per-key counts | 0021, 0033, 0054 |
| **Bucket overview** | `cosmostore admin … buckets`: every bucket with what it holds, its quota and its settings | 0054 |
| **Online backups** | `serve --backup-dir`: hard-link backups of a running server, taken with `admin … backup`; `cosmostore restore` checks a backup, restores it and checks the result | 0161 |
| **Alerts** | `deploy/health.py`: server, journal, backup, off-box copy, disk and log checks, sent as mail on change and as JSON lines | 0163 |
| **Graceful stop and start** | SIGTERM drains for 20 s and checkpoints. The start logs each phase and `opened in N s`. | 0151 |
| **Open files** | The server raises its own descriptor limit. When descriptors run out it answers 503 and keeps the store going. | 0039 |
| **Releases** | Reproducible C releases from a pinned compiler, and images at `ghcr.io/ceesafe/cosmostore` checked by the smokes before they are pushed | 0159 |

---

## Performance

On a Debian 13 server with a SATA SSD, each server pinned to two cores (12 Nov 2026,
[report](benchmarks/2026-11-12-comparison-pinned.md)). Operations a second, with every CosmoStore write synced,
against the fastest *durable* other server among SeaweedFS 4.53, Garage v2.5.0 and RustFS 1.0.4:

| Workload | CosmoStore | Next durable server |
|---|---:|---:|
| 4 KiB PUT, concurrency 32 | 11,363 | 1,215 (SeaweedFS, fsync) |
| 4 KiB GET, concurrency 32 | 26,737 | 7,727 (RustFS) |
| HEAD, concurrency 32 | 32,681 | 13,248 (RustFS) |
| 1 MiB PUT, concurrency 128 | 265 | 243 (RustFS) |
| 1 MiB GET, concurrency 32 | 1,539 | 1,020 (SeaweedFS, fsync) |

CosmoStore leads the durable servers in 59 of 60 cells (0 B to 1 MiB, concurrency 1 to 128). The small-object lead
comes from inline records and group commit. CI gates p99 latency against each change's base (`tools/perf_gate.sh`).

---

## Testing and verification

- **Fault injection and a crash model** ([ADR-0004](adr/0004-fault-injection-and-crash-model.md)): every
  `DurableFile` and `Fs` operation can fail once, stay failed, or tear its write. A crash keeps only synced bytes and
  synced directory entries. The sweeps fail every I/O in turn across every workload. Builds deliberately broken
  (a missing sync, a wrong rename order) fail them.
- **Allocation sweeps:** `ceesafec test --sweep alloc` fails each allocation in turn.
- **Codec and recovery:** every bit flip and torn prefix of a record, and truncation of the journal at every byte.
- **Raft:** a seeded simulation of thousands of runs with crashes, partitions and late messages, plus mutation
  testing of the core's rules.
- **Chaos:** `tools/cluster_chaos.py` kills, pauses and partitions real nodes while clients race, then checks
  linearizability and every acknowledged event and replica.
- **Clients:** the AWS CLI (358 checks), rclone, boto3, the Go, JavaScript, Java and .NET SDKs, a 377-test Ceph
  s3-tests subset, PyIceberg, Iceberg Java and Terraform.
- **Soak:** 24 hours of churn with kills and restarts against a model of every key.
- **No unsafe code:** CosmoStore is pure CeeSafe (memory-safe, ownership checked at compile time), with no C and
  no `unsafe`. Its TLS is ceetls, also CeeSafe (ADR-0187); the C beneath it is ngtcp2 and nghttp3 (vendored) for
  HTTP/3. No OpenSSL.
