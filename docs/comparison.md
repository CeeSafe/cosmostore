# CosmoStore and Amazon S3: a feature comparison

This page compares CosmoStore 0.11.0 (6 Dec 2026) with Amazon S3 and its neighbouring services (STS, IAM, KMS, S3
Tables). It is drawn from the code's routing: a call CosmoStore does not take is refused with `NotImplemented` or
another error, never accepted and ignored. [features.md](features.md) has the details, and
[compatibility.md](compatibility.md) the tested clients.

**Legend:** ✅ as on AWS · ◐ partial, or works differently · ❌ not supported · — does not apply

## At a glance

| | Amazon S3 | CosmoStore |
|---|---|---|
| **Model** | Managed service, priced by GB-month, request and egress | Self-hosted single binary, GPL-2.0, on your own disks |
| **Topology** | Regions and availability zones | One node (`serve`), or a Raft cluster of nodes across racks (`node`) |
| **Durability** | Designed for 11 nines across three or more AZs | Every write synced before it is answered. On a cluster, a majority of replicas plus Reed-Solomon coding of cold data. Crash-tested by fault injection. |
| **Small objects** | Every object costs a request and the minimums of its class | Objects ≤ 128 KiB stored inline in the journal with group commit: about 11k synced 4 KiB PUT/s on two cores |
| **Accounts** | Many accounts, Organizations, cross-account access | One account with users, groups and roles |
| **Implementation** | — | Memory-safe CeeSafe; no C of its own; TLS in CeeSafe too (ceetls); ngtcp2 and nghttp3 for HTTP/3 |

## Core object API

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| PUT / GET / HEAD / DELETE, ranges, `?partNumber` | ✅ | ✅ | |
| Conditional reads and writes (`If-Match`, `If-None-Match`) | ✅ | ✅ | Including conditional CompleteMultipartUpload |
| Multipart upload, UploadPartCopy, ListParts, ListMultipartUploads | ✅ | ✅ | |
| CopyObject (up to 5 GiB), DeleteObjects | ✅ | ✅ | |
| POST object (browser forms) | ✅ | ✅ | SigV4 policies only |
| ListObjects v1/v2, ListObjectVersions | ✅ | ✅ | |
| Checksums: CRC32, CRC32C, CRC64NVME, SHA-1, SHA-256, MD5 | ✅ | ✅ | Full-object and composite multipart |
| User metadata, object tags, GetObjectAttributes | ✅ | ✅ | |
| Max object size | 5 GiB per PUT; 5 TiB by multipart (10,000 parts) | ✅ | The same limits, on a cluster too: its PUTs and parts are streamed to their shard's leader (ADR-0186). |
| Append writes (`x-amz-write-offset-bytes`) | ✅ (Express) | ❌ | |
| S3 Select, Object Lambda | ✅ | ❌ | |
| BitTorrent (`?torrent`) | Legacy | ❌ | |

## Buckets and configuration

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| Path-style and virtual-host addressing | ✅ | ✅ | Virtual-host needs a configured domain |
| Versioning, delete markers | ✅ | ✅ | |
| MFA delete | ✅ | ❌ | |
| Object Lock (retention, legal hold, default retention) | ✅ | ✅ | |
| Lifecycle: expiration, noncurrent versions, abort uploads | ✅ | ✅ | Filters by prefix, tags and size |
| Lifecycle transitions | ✅ | ◐ | The class is recorded along S3's waterfall, but the bytes do not move to cheaper media |
| Storage classes (STANDARD … DEEP_ARCHIVE, EXPRESS_ONEZONE) | ✅ | ◐ | All accepted and reported. They are labels on one tier. |
| Archive reads and RestoreObject | ✅ | ✅ | AWS's restore timings, which can be scaled |
| Intelligent-Tiering configurations, analytics, S3 metrics configurations | ✅ | ❌ | `INTELLIGENT_TIERING` is accepted as a class |
| CORS | ✅ | ✅ | |
| Static website hosting | ✅ | ✅ | Index and error documents, redirects, routing rules |
| Bucket tags | ✅ | ✅ | |
| Bucket quotas | ❌ | ✅ | CosmoStore's own: most bytes and objects |
| Requester Pays, Transfer Acceleration | ✅ | ❌ | |
| Object Ownership controls | ✅ | ❌ | |
| Inventory | ✅ (CSV, ORC, Parquet) | ◐ | Daily or weekly gzip CSV, with a subset of the optional fields |
| Server access logs | ✅ | ✅ | Simple and partitioned prefixes |
| Storage Lens, S3 Metadata tables | ✅ | ❌ | |
| Batch Operations | ✅ | ❌ | |

## Security and identity

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| SigV4 (headers, presigned, aws-chunked, trailers) | ✅ | ✅ | |
| SigV4a, SigV2 | ✅ / legacy | ❌ | SigV2 gets `InvalidRequest` |
| Bucket policies | ✅ | ◐ | IAM's grammar, with a subset of condition keys and operators. A policy using any other is refused when it is put, so nothing is silently widened. |
| ACLs | ✅ | ◐ | Canned ACLs and grants to the owner, AllUsers and AuthenticatedUsers |
| Block Public Access, policy status | ✅ | ✅ | |
| IAM users, access keys, groups, roles, managed and inline policies | ✅ | ◐ | A subset of the IAM API, enough for the CLI and Terraform's `aws_iam_*` |
| Permission boundaries, SCPs, Organizations | ✅ | ❌ | |
| STS: AssumeRole, GetSessionToken, GetCallerIdentity | ✅ | ✅ | No session policies by ARN, tags or external ids |
| Web identity and SAML federation | ✅ | ❌ | |
| Multiple accounts, cross-account grants | ✅ | ❌ | One account |
| Access Points | ✅ | ✅ | Including directory-bucket access points with scopes. No VPC configuration. |
| Multi-Region Access Points | ✅ | ❌ | |
| VPC endpoints, PrivateLink | ✅ | — | Use your own network |
| Per-address and per-key rate limits | ◐ (throttling) | ✅ | `--rate-limit-address`, `--rate-limit-key` |
| Request audit trail | CloudTrail | ✅ | A JSON audit log of every request (`serve`) |

## Encryption

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| SSE-S3 | ✅ | ✅ | AES-256-GCM in 64 KiB chunks |
| SSE-KMS | ✅ | ◐ | Keys come from a local key file, not a KMS service. Encryption context supported. |
| DSSE-KMS | ✅ | ❌ | |
| S3 Bucket Keys | ✅ | ❌ | |
| SSE-C | ✅ | ✅ | Over TLS only: on a cluster, with both its S3 and peer ports over TLS |
| Default bucket encryption | ✅ | ✅ | |
| Master key rotation | ✅ (KMS) | ✅ | SSE-S3 keys are re-wrapped in the background, with no data rewritten |
| KMS Encrypt/Decrypt API | ✅ | ◐ | Only those two calls, for Iceberg's KMS-wrapped table keys |
| TLS | ✅ | ✅ | TLS 1.2/1.3 on `serve`, and on a cluster's S3 and peer ports (the peer port with a CA of the cluster's own). |

## Events and replication

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| Event notifications | ✅ SNS, SQS, Lambda, EventBridge | ◐ | HTTP(S) webhooks only, at least once and in order, with a crash-safe outbox |
| Event types | All | ◐ | Created (`Put`, `CompleteMultipartUpload`), Removed, Restore. No `:Copy` or `:Post`. |
| Replication of new objects (same or cross-region) | ✅ | ✅ | To a bucket on the same server or any S3 endpoint, AWS included |
| Replication filters by tag, RTC, metrics, replica owner translation | ✅ | ❌ | Prefix filters only |
| Existing-object replication, Batch Replication | ✅ | ❌ | On the roadmap (item C) |

## S3 Express One Zone (directory buckets)

| Feature | AWS S3 | CosmoStore | Notes |
|---|:-:|:-:|---|
| Directory buckets, CreateSession, ListDirectoryBuckets | ✅ | ✅ | S3's limits enforced |
| RenameObject | ✅ | ✅ | Atomic, conditional, idempotent with a client token |
| Directory-bucket access points | ✅ | ✅ | |
| Single-digit-millisecond latency | ✅ | ◐ | Depends on your hardware. Small objects are served from the journal. |

## S3 Tables and Apache Iceberg

| Feature | AWS S3 Tables | CosmoStore | Notes |
|---|:-:|:-:|---|
| Table buckets, namespaces, tables, metadata compare-and-set | ✅ | ✅ | |
| Table bucket and table policies | ✅ | ✅ | |
| Iceberg REST catalog endpoint | ✅ | ✅ | Nested namespaces (8 levels), views, staged creates, CTAS/RTAS |
| Iceberg v3 (row lineage, deletion vectors) | ✅ | ✅ | |
| Compaction | ✅ (binpack, sort, z-order) | ◐ | Binpack and auto, applying deletes. No sort or z-order. |
| Snapshot management, unreferenced file removal | ✅ | ✅ | |
| Encryption (SSE-S3, SSE-KMS) | ✅ | ✅ | |
| Maintenance of engine-encrypted tables (Iceberg 1.10/1.12) | ◐ | ✅ | CosmoStore compacts and replicates tables the engine itself encrypts |
| Table replication | ✅ | ◐ | To table buckets on the same server or cluster |
| Record expiration | ✅ | ❌ | |
| Glue Data Catalog, Lake Formation, Athena integration | ✅ | ❌ | Glue is on the roadmap (item D) |
| Credential vending | ✅ | ❌ | |

## Operations

| Feature | AWS S3 | CosmoStore |
|---|:-:|:-:|
| Monitoring | CloudWatch | `/_cosmostore/stats` JSON, `cluster-status`, `deploy/health.py` mail alerts |
| Backups | AWS Backup, versioning, replication | Online hard-link backups with `cosmostore restore`, off-box rsync, versioning and replication |
| Integrity checks | Internal | `fsck`, and hourly scrub with repair on a cluster |
| Upgrades | — | Rolling, forward-only, by pinned image digest |
| Protocols | HTTP/1.1 (S3's own endpoints) | HTTP/1.1 and HTTP/2: h2 over TLS with `serve --http2`, h2c by prior knowledge; HTTP/3 over QUIC with `serve --http3` |

## Choosing

**CosmoStore fits:**
- data that must stay on your own hardware or in your jurisdiction;
- heavy small-object workloads, where its inline journal and group commit lead durable servers;
- S3-API development and CI without cloud calls;
- self-hosted Iceberg lakehouses with S3 Tables' API;
- predictable costs with no per-request or egress charges.

**AWS fits:**
- multi-region durability without operating it;
- federation, Organizations and multiple accounts;
- tiering that really moves data to cheaper media;
- the wider AWS integrations (Lambda, EventBridge, Athena, Glue).

[use-cases.md](use-cases.md) has worked examples.
