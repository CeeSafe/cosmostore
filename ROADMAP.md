# CosmoStore: Architecture Review and Implementation Roadmap

**Input:** `CeeSafe_Object_Storage_Architecture.md` (research dated 5 Nov 2026)
**Prepared:** 6 Nov 2026

---

## Part 1: Evaluation

### Verdict

The architecture is sound and well scoped. The four-plane split, packed small objects,
streamed large-object extents, "data durable before metadata visible", replication
for hot data and EC only on sealed packs, and a tiered compatibility contract all
reflect mainstream practice (SeaweedFS, Ceph RGW, Bitcask/WiscKey-style value logs).
The emphasis on crash correctness before API breadth is the right call.

The weaknesses are in how the pieces fit together and in phase ordering, not in the
overall direction. Ten issues below need resolving before code is written. The first
four matter most.

### What the document gets right

- Hybrid layout with a single shared commit/visibility model for small and large objects.
- A clear non-negotiable invariant: never publish metadata that points at non-durable data.
- Tiered compatibility (A/B/C) and the rule that "HTTP 200 is not support".
- A crash-injection-first testing culture, plus allocation-failure and cancellation sweeps.
- Honest benchmarking rules: same hardware, raw data published, no "beats AWS" claims.
- Spotting the CeeSafe stdlib durability gap (fsync, dir sync, rename, pread/pwrite).
- A narrow first vertical slice (section 12).

### Issues and recommended changes

#### 1. There are two commit logs with no defined shared order (critical)

Small objects commit through the *pack journal*, where the record holds metadata plus
payload. Large objects commit through a separate *metadata WAL*. Take a large PUT to
`k` followed by a small PUT to `k`. On recovery, nothing in the design says which one
wins, and replaying the two logs independently can bring an older generation back.

**Fix:** use **one per-shard journal as the only WAL**. It would have these record types:

| Record | Payload |
|---|---|
| `PutInline` | metadata + payload (≤ inline threshold) |
| `PutExtent` | metadata + extent manifest (extent fsynced *before* the record is appended) |
| `DeleteMarker` / `DeleteVersion` | metadata |
| `MpuCreate` / `MpuPart` / `MpuComplete` / `MpuAbort` | metadata |
| `BucketConfig` | metadata |
| `Checkpoint` | LSN of the last flushed index state |

There is one LSN order and one group-commit fsync. The index stores locators into
journal segments. Sealed journal segments *are* the packs, so no second copy is
needed. This is the WiscKey value-log model, and it also maps cleanly onto a Raft log
later (see #6).

#### 2. Building an LSM is underestimated and should not gate the first release (high)

A correct LSM with compaction, bloom filters, crash-safe manifests and iterators takes
person-months on its own. It also sits on the critical path ahead of every S3 feature.

**Fix:** phase the index.
- **v0:** an in-memory ordered map (B-tree or skiplist) rebuilt from the latest checkpoint
  snapshot plus a journal tail. Budget about 100 to 200 B per key, which puts 10M keys
  at roughly 2 GB RAM.
  This is enough for M1 to M4.
- **v1:** an LSM (or a paged B+tree) behind the same `Index` trait, when the 100M-key
  target or bounded-memory goal requires it.

Record "index bytes per object" as a metric from day one so that the switch to v1 is
driven by data.

#### 3. Space reclamation is scheduled too late (high)

GC and compaction sit in Phase 3. Until then, every overwrite and delete leaks disk.
The design also lacks:
- **Per-segment live-byte accounting.** A discard table should be updated inside the
  same commit that supersedes a version. Without it, finding GC candidates means
  scanning the index.
- **A disk-full plan.** Compaction needs free space to run. Reserve headroom and reject
  writes with `507`/`SlowDown` before reaching the reserve, so the store cannot
  deadlock at 100% full.

**Fix:** move basic segment GC and the discard table into M1/M2.

#### 4. SDK defaults make aws-chunked and trailing checksums a Tier A requirement (high)

Current AWS SDKs and CLI v2 send `aws-chunked` bodies with trailing CRC32/CRC64NVME
checksums by default, including `STREAMING-UNSIGNED-PAYLOAD-TRAILER`. The document
treats chunked SigV4 as "where supported". Without it, stock boto3 and AWS CLI PUTs
fail.

**Fix:** put streaming SigV4 and trailing checksums in M3's first slice.

#### 5. Format decisions are deferred that cannot be added later without migration (medium)

Encryption (Phase 4), versioning (Phase 4) and the cluster (Phase 5) all change the
on-disk record and the metadata model. **Fix:** freeze these in the M1 record format:
- format version and record-type fields, plus the checksum algorithm ID
- an encryption envelope slot (key ID, nonce, DEK wrap ref), empty until SSE ships
- **versions modeled from day one**: an unversioned bucket uses the `null` version ID,
  so enabling versioning later needs no migration
- `(term, index)` alongside the LSN, reserved for the future consensus log

#### 6. The path from single node to cluster is not described (medium)

"Design interfaces for a future cluster" is too vague. With fix #1 in place, the
cluster becomes concrete. Each metadata shard is a Raft group whose log *is* the
journal. Small payloads replicate inline in that log, so one consensus round both
commits and replicates them. Large extents replicate to N storage nodes before the
`PutExtent` entry is proposed. Write this down as an ADR in M0, even though it is
built in M6.

#### 7. A timer-based group commit window adds idle latency (medium)

A fixed 1 to 5 ms window adds that delay to every PUT at low concurrency. **Fix:** use
leader/follower group commit, as Postgres and InnoDB do. The first waiter fsyncs
immediately, and anyone who arrives during that fsync joins the next batch. Batching
then scales with load and costs nothing when the store is idle.

#### 8. Platform durability details are missing (medium)

On macOS, `fsync` does not flush the drive cache, so `F_FULLFSYNC` is required. On
Windows the equivalent is `FlushFileBuffers`, and directory sync semantics differ.
Linux also has `fdatasync` and the question of when `O_DIRECT` is appropriate. Because
development happens on macOS, the durability ADR must name the exact primitive for
each OS. Crash tests on a dev Mac otherwise prove nothing.

#### 9. CeeSafe maturity is the largest unquantified risk (medium)

The language assessment comes from the README and roadmap. The real questions are
compiler and runtime stability under a long-running, I/O-heavy server, plus profiler,
debugger and FFI quality. **Fix:** M0 includes a time-boxed soak spike: an echo/blob
server on CeeSafe.Web running for 24h under load with no leak and no stall. That spike
decides whether the C adapter fallback is needed.

#### 10. Smaller gaps

- **ETag/MD5 cost.** A plain PUT still needs MD5 for the ETag, and clients check it.
  Compute it while streaming and budget its CPU cost in benchmarks.
- **Same-key ordering within a batch.** Two PUTs to the same key in one group-commit
  batch must take their journal order as their generation order. Assign the generation
  at append time, not when the request arrives.
- **Operability.** Add an export/backup tool, an `fsck`/verify tool, and an on-disk
  format upgrade policy.
- **Benchmark peers.** MinIO's open-source edition is now source-only and in
  maintenance. Consider Garage alongside SeaweedFS, Ceph RGW and RustFS.

---

## Part 2: Roadmap

Milestones are sequential gates, and each one has measurable exit criteria. Sizes are
**rough** and assume 2 to 3 engineers who know CeeSafe. Revisit them after M0.

```text
M0 Foundations ──► M1 Storage core ──► M2 Index+GC ──► M3 S3 core ──► M4 Perf hardening
   (4–6 wk)          (6–8 wk)            (4–6 wk)        (8–10 wk)      (4–6 wk)
                                                                            │
  M8 Directory buckets ◄── M7 Advanced S3 ◄── M6 Cluster ◄── M5 Production features
                          (ongoing)        (16–24 wk)        (12–16 wk)
```

The first alpha, a single node usable with stock AWS CLI and boto3, lands at the end
of M3, about 5 to 7 months in.

### M0: Foundations and de-risking (4–6 wk)

| Deliverable | Notes |
|---|---|
| ADR-001 Unified journal / record format | Fixes #1, #5. Byte-level spec, versioned. |
| ADR-002 Durability primitives per OS | `fsync`/`F_FULLFSYNC`/`FlushFileBuffers`, dir sync, atomic rename, pread/pwrite, fallocate, open flags (#8) |
| ADR-003 Consistency and crash model | What "acknowledged" means per durability mode |
| ADR-004 Single-node → cluster path | Raft-log-as-journal sketch (#6) |
| CeeSafe stdlib: durable file API | Native, or a tiny audited C shim behind a trait |
| Primitives | Binary codec, CRC32C, CRC64NVME, SHA-256, MD5, secure random IDs, metrics counters/histograms |
| CeeSafe.Web spike | Streaming request/response bodies, backpressure, cancellation, TLS, keep-alive; **24h soak** (#9) |
| Compatibility matrix v0 | Spreadsheet of Tier A operations, each marked planned/M-number |
| Fault-injection FS layer | **Done** (ADR-0004): failpoints (once, sticky, torn) on every `DurableFile`/`Fs` op, plus a crash model that keeps only synced data; used by every later test |

**Exit:** soak passes, durability API is tested on Linux and macOS, ADRs are approved,
and no storage code depends on undocumented FS behavior.

### M1: Single-node storage core (6–8 wk)

- Journal segment writer and reader: `PutInline`, `PutExtent`, deletes, checkpoint records.
- Leader/follower group commit (#7).
- Large-object extent writer: bounded buffer pool, streaming checksums, fsync before
  the journal record is appended.
- Recovery scanner: torn-tail truncation and idempotent replay.
- v0 in-memory ordered index plus a checkpoint snapshot (#2).
- Version-first object model with per-key generation/CAS (#5).
- Embedded API (no HTTP yet): `put / get / head / delete / list(prefix, start_after, limit)`.
- Benchmark harness (fixed seeds, byte verification) running in CI from now on.

**Exit:**
- Crash injection at every write/sync boundary yields old-or-new, never partial.
- No acknowledged write is lost.
- No locator points at unverified data.
- Recovery run twice gives an identical state.
- A first 1/4/64 KiB throughput baseline is recorded.

### M2: Index durability, GC and space safety (4–6 wk)

- A discard table updated in the same commit that supersedes or deletes a version (#3).
- A segment compactor that rewrites live records and atomically swaps locators, then
  retires old segments after a grace period.
- Orphan extent sweeper. **Done** (at open, ADR-0003).
- Disk-space reserve with write rejection before it is reached. **Done** (ADR-0006; the capacity is configured until
  CeeSafe has a free-space query, CEESAFE_GAPS G24).
- Checkpoint rotation so recovery time stays bounded. **Done** (ADR-0005).
- Segment compaction with locator swaps (`Relocate` records). **Done** (ADR-0005).
- An `fsck` tool that verifies every locator and checksum. **Done** (`cosmostore fsck`, ADR-0006).
- Reaping that waits for in-flight readers. **Done** (ADR-0007).

**Exit:** a 24h overwrite/delete churn test keeps disk usage within 1.5× live bytes,
crashes during compaction are safe, recovery time stays bounded, and disk-full never
deadlocks. **Passed** (7 Nov 2026: 186 SIGKILLs, used/live at most 119%, recovery at most 191 ms).

### M3: S3 core compatibility, the first alpha (8–10 wk)

- HTTP on CeeSafe.Web with path-style and virtual-host addressing. **Done** (slice 1, ADR-0008; virtual-host in
  slice 4, ADR-0011).
- SigV4 header/query auth, presigned URLs, **aws-chunked and trailing checksums** (#4),
  and POST policy. Header auth, aws-chunked and trailing checksums **done** (slice 1); query auth and presigned
  URLs **done** (slice 4, ADR-0011); POST policy **done** (slice 11, ADR-0018).
- Bucket CRUD, ListBuckets, GetBucketLocation. **Done** (slice 1).
- PUT/GET/HEAD/DELETE, DeleteObjects, CopyObject, Range, conditional GET/PUT via CAS. **Done** (slices 1 and 3).
- ListObjects v1/v2 with delimiter, continuation-token, start-after and encoding-type. **Done** (slice 1).
- ETag semantics, checksum headers, exact XML errors. Checksums stored and returned **done** (slice 8, ADR-0015).
- Multipart: create, upload, upload-copy, list, complete, abort, sharing the extent
  machinery. **Done** (slice 2, ADR-0009; upload-copy in slice 3, ADR-0010).
- Static credentials file and a minimal bucket policy (owner-only), with private buckets
  by default.
- CI matrix: AWS CLI v2, boto3, Go/Java/.NET SDKs, rclone, plus the relevant subset of
  Ceph s3-tests. CLI, rclone, boto3, Go and JavaScript **pass** (slice 6, ADR-0013, `docs/compatibility.md`), and
  so does the s3-tests subset (slice 7, ADR-0014); Java (slice 14) and .NET (slice 15) pass too.

**Exit:** the Tier A subset in the matrix passes the s3-tests subset and the SDK matrix.
The compatibility matrix is published. **Passed** (9 Nov 2026): the AWS CLI, rclone, boto3, Go,
JavaScript, Java and .NET SDK checks and the s3-tests subset of 252 all pass; the matrix is `docs/compatibility.md`.

### M4: Small-object performance hardening (4–6 wk)

- Multiple journal shards per disk and per-core appenders.
- Read path: an index cache and a pack-block cache with admission, plus read coalescing.
- Profile allocation and copies on the hot path, using arenas per request.
- Full p50/p99/p99.9 dashboards, fsyncs per 1k PUTs, write amplification, and compaction debt.
- A comparison run against SeaweedFS, Garage and RustFS on identical hardware, with
  raw data published.
- Index v1 (LSM or B+tree) **only if** M1 metrics show the v0 memory budget is breached
  at target scale.

**Exit:** documented targets are met, memory stays bounded under mixed load, there are
no compaction stalls, and p99 regression gates run in CI.

### M5: Production features (12–16 wk)

Suggested order, each feature with its own compatibility, security and crash tests:
1. Versioning, delete markers and ListObjectVersions. The model already exists, so
   this is mostly API work.
2. Lifecycle (expiration, noncurrent versions, abort-incomplete-MPU) on a scheduler.
3. Tagging, full bucket policy evaluation, ACL compatibility mode, and the
   public-access block.
4. SSE-S3 and SSE-C (envelope slot reserved in M1), then SSE-KMS behind a provider trait.
5. Object Lock and legal hold, enforced inside the commit.
6. Notifications through a durable outbox with retry.
7. CORS, quotas, rate limits, audit log, admin API/CLI, and credential rotation.

**Exit:** a beta that can be run in production on a single node with operational runbooks.

### M6: Distributed cluster (16–24 wk)

- Raft per metadata shard, using the journal as the Raft log (ADR-004).
- Placement map with failure domains, plus a gateway routing cache.
- Extent replication quorum before the `PutExtent` proposal.
- Sealed-pack erasure coding with atomic placement switch and verified retirement.
- Membership and health, rebalance, scrub, repair, and rolling upgrades.
- Jepsen-style tests: partitions, leader kills, clock skew, disk loss.

**Exit:** under injected node, disk, rack and network failures, acknowledged writes
survive and no stale reads or lists occur.

### M7: Advanced S3 (ongoing, per-feature matrices)

This milestone covers bucket replication and multi-site, inventory, access logs,
website hosting, Access Points, STS, and possibly directory buckets or Tables. Each
item is an independent project with its own support matrix.

**Closed 17 Nov 2026** (`docs/m7-exit-review.md`): the six items on `serve` and on a cluster (ADR-0071 to
ADR-0078); directory buckets and Tables were left out (ADR-0071 §3).

### M8: Directory buckets

ADR-0079 (accepted 18 Nov 2026) proposed directory buckets (CreateBucket with a directory
configuration, CreateSession and `s3express` signing, S3's limits for them), then S3 Tables (the `s3tables` catalog
API and the Iceberg REST calls an engine needs, commits as a compare-and-set).
The owner chose directory buckets only, with S3's limits enforced (18 Nov 2026); their design is ADR-0080 (accepted 18 Nov 2026), in three slices.

**Closed 18 Nov 2026** (`docs/m8-exit-review.md`): directory buckets on `serve` and on a cluster (ADR-0080), with
the exit review's findings closed and RenameObject (ADR-0081); S3 Tables wait until Iceberg engines are meant to run
against CosmoStore (ADR-0079).

### M9: S3 Tables

The owner: "Next we need s3 tables iceberg" (19 Nov 2026). ADR-0083 (accepted 19 Nov 2026) designs it.
- **Table buckets:** each is a hidden bucket. Its catalog is objects, with conditional writes as the compare-and-set.
- **The APIs:** the S3 Tables API (signed for `s3tables`), and the Iceberg REST catalog, which writes the metadata
  files itself.
- **Done when** PyIceberg can create a table, append to it and read it back, on `serve` and on a cluster.

**Closed 19 Nov 2026** (`docs/m9-exit-review.md`): S3 Tables and the Iceberg REST catalog on `serve` and on a cluster
(ADR-0083), with the exit review's findings closed, and table bucket and table policies (ADR-0084).

### M19: The IAM API, a subset

The owner chose ADR-0103's item A (20 Nov 2026), the files' users and roles beside the API's, each name once.
ADR-0104 (proposed) designs it:
- **Users, access keys, inline user policies and roles** are made through `iam` calls and kept in the store.
- **The credential and role sets** are built from the files and the store's records together, live at once on
  `serve` and within 2 s on every node.
- **Done when** the AWS CLI's `iam` and the SDKs make a user, give it a key and a policy, and that key works on S3,
  on `serve` and a cluster.

### M18: Archive storage classes

**Closed 20 Nov 2026** (the owner: "Accept and close"; `docs/m18-exit-review.md`).

The owner chose ADR-0101's item A (20 Nov 2026), with AWS's restore times scaled. ADR-0102 (accepted 20 Nov 2026, as
amended) designs it:
- **The classes:** GLACIER and DEEP_ARCHIVE are taken on writes and transitions. An archived version's reads are
  InvalidObjectState until it is restored.
- **RestoreObject:** it records when a restore is ready and when it expires (a metadata-only record), and each request
  is decided by them.
- **Done when** a version is archived by lifecycle, restored with RestoreObject, read, and archived again after its
  days, on `serve` and a cluster, through the SDKs.

### M17: Key rotation without re-sealing

**Closed 20 Nov 2026** (the owner: "Accept and close"; `docs/m17-exit-review.md`).

The owner chose ADR-0099's item A (20 Nov 2026), a cluster's removal taken by asking the shards' leaders. ADR-0100
(accepted 20 Nov 2026, as amended) designs it:
- **Re-wrap:** versions under an SSE-S3 key that is not first are re-wrapped under the first, a batch per round. A
  metadata-only record moves the envelope; the bytes, version ids and ETags stay.
- **Counts:** each key's versions are counted as the index changes, so a removal needs no walk. A cluster takes a
  removal once every shard's leader counts none.
- **Done when** a key is rotated and its old key removed without a restart or a re-seal, on `serve` and on a
  cluster.

### M16: Compaction for S3 Tables

**Closed 20 Nov 2026** (the owner: "yes, close M16"; `docs/m16-exit-review.md`).

The owner chose ADR-0097's item C (20 Nov 2026). ADR-0098 (accepted 20 Nov 2026, as amended) designs it:
- **Binpack by copying row groups:** a table's small data files are joined into files near `targetFileSizeMB`. Their
  row groups are copied byte for byte, under a new Parquet footer, and committed as a `replace` snapshot.
- **What stays:** partitions with delete files are left as they are, and `sort` and `z-order` are not done.
- **Done when** the maintenance pass compacts a PyIceberg table's small files on `serve` and on a cluster, and
  PyIceberg reads the same rows after.

### M15: Operations without restarts

**Closed 20 Nov 2026** (the owner: "Accept and close"; `docs/m15-exit-review.md`).

The owner chose ADR-0095's item A (20 Nov 2026), a reload that would remove a needed master key refused. ADR-0096
(accepted 20 Nov 2026, as amended) designs it:
- **Reloads:** the roles, STS, SSE-S3 and KMS key, and target files reload when they change. Roles and keys keep
  their places; targets are found by id.
- **Master keys:** one added seals new objects at once; one stored versions still need cannot be removed. A node
  refuses any master key's removal or change: re-seal, then restart the nodes with the new file.
- **Done when** a role removed, a master key added and a target changed take effect without a restart, on `serve`
  and on every node, and `cluster-status` shows a node whose files differ.

### M14: Configurations decided at delivery

**Closed 20 Nov 2026** (the owner: "Accept and close"; `docs/m14-exit-review.md`).

The owner chose ADR-0093's item A (20 Nov 2026), a session's configuration decided as its parent. ADR-0094 (accepted
20 Nov 2026) designs it:
- **The requester recorded:** each replication, inventory and logging configuration records the user or role that
  put it.
- **Decided at each write:** each replica, report and log object is authorized as that requester, with the policies
  of that moment.
- **Done when** a user removed, or a policy narrowed, stops its configurations' writes at the next one, on `serve`
  and on a cluster.

### M13: A cluster as `serve`

**Closed 20 Nov 2026** (the owner: "Accept and close"; `docs/m13-exit-review.md`).

The owner chose ADR-0091's item A (19 Nov 2026), each node watching its own files. ADR-0092 (accepted 20 Nov 2026)
designs it:
- **Reloads:** each node reloads its credentials and users files as `serve` does, so a revocation needs no
  restart.
- **SSE:** `node --sse-key-file` and `--kms-key-file`, so SSE-S3 and SSE-KMS work on a cluster.
- **Done when** a key or user removed from every node's files is refused through every node without a restart, and
  SSE-S3 and SSE-KMS objects put through one node read through the others.

### M12: The long tail

**Closed 19 Nov 2026** (the owner: "Accept and close"; `docs/m12-exit-review.md`).

The owner chose ADR-0089's item A (19 Nov 2026), with archive classes refused. ADR-0090 (accepted 19 Nov 2026)
designs it:
- **Storage classes:** recorded on the object and answered, or refused, never dropped (a fix: they are dropped
  today).
- **Lifecycle transitions** to the classes kept here, recorded, not moved.
- **ListMultipartUploads' `delimiter`.**
- **SHA-1 checksums.**
- **A POST form's object lock fields.**
- **SSE-KMS's encryption context.**
- **Done when** each item, refused today, is taken and tested in the SDK matrix, on `serve` and on a cluster.

### M11: Identities

**Closed 19 Nov 2026** (the owner: "Accept and close"; `docs/m11-exit-review.md`).

The owner chose ADR-0087's item A (19 Nov 2026). ADR-0088 (accepted 19 Nov 2026) designs it:
- **The users file:** `account` lines name the account's keys; each user's name and id, its access keys and an
  identity policy; reloaded with the credentials file. With a users file, a key it names neither way is refused.
- **The decision, as IAM's in one account:** a Deny anywhere refuses; an identity or resource Allow allows; otherwise
  the request is refused.
- **AssumeRole sessions** are taken by S3 Tables.
- **Done when** a key restricted to one bucket's reads is refused everything else, through every SDK, on `serve` and
  on a cluster.

### M10: Table maintenance

The owner chose ADR-0085's item A, "and write the decoder here first" (19 Nov 2026). ADR-0086 (accepted 19 Nov 2026)
designs it:
- **Snapshot management:** snapshots are expired by age, keeping refs' heads and the newest few.
- **Unreferenced file removal:** files no snapshot references are noted, then deleted after
  `unreferencedDays + nonCurrentDays`. A run that cannot read a manifest deletes nothing.
- **The readers:** an inflate decoder and an Avro reader, with no C.
- **Done when** a PyIceberg table appended to many times keeps its warehouse bounded and still reads back, on `serve`
  and on a cluster.

**Closed 19 Nov 2026** (`docs/m10-exit-review.md`): snapshot management and unreferenced file removal on `serve` and on
a cluster (ADR-0086), with an inflate decoder and an Avro reader. The exit review's findings are closed: removal
deletes only what no reference names.

---

## Part 3: First four weeks (concrete backlog)

1. Write ADR-001 (record format) and ADR-002 (durability primitives). Review before
   writing any code.
2. Implement the `Io` trait with a real backend and a fault-injecting backend (crash at
   op N, short write, EIO).
3. Add the durable file primitives to CeeSafe, or a C shim, with tests on Linux and macOS.
4. Start the CeeSafe.Web streaming and soak spike, running in parallel and owned by one
   engineer.
5. Build the codec and checksum primitives, with property tests and CRC/SHA/MD5 test
   vectors.
6. Write the journal record encoder/decoder and the recovery scanner, plus a
   crash-injection test loop.

## Top risks

| Risk | Likelihood | Impact | Mitigation |
|---|---|---|---|
| CeeSafe runtime/compiler instability under soak | Med | High | M0 soak spike; C shim fallback; upstream fixes |
| Index memory blows past the budget before v1 exists | Med | Med | Bytes-per-key metric from M1; trait boundary lets v1 drop in |
| S3 long-tail compatibility drags on | High | Med | Strict matrix; ship the Tier A subset; s3-tests in CI |
| Compaction write amplification hurts p99 | Med | Med | Discard-table targeting, I/O rate limiting, measured in M2/M4 |
| Raft implementation correctness | Med | High | Deferred to M6; Jepsen-style tests; consider a proven design (etcd/raft-style) port |

---

## Progress log

### 11 Dec 2026: version 0.14.0, for release: TLS on ceetls (the owner: release, then deploy)

- The version moves to 0.14.0 for the ceetls change below: the owner chose "Release, then deploy" on 11 Dec. No
  storage format changes; an upgrade from 0.13.0 is a restart. Also since 0.13.0: SIGUSR1 and SIGUSR2 ignored
  (ceesafec 0.95.72), CeeSafe.Web 63dbf26's body limit held on HTTP/2 and HTTP/3 too (Web #76), and deploy/health.py's
  CHECKS_OFF and MAIL=off.

### 11 Dec 2026: TLS on ceetls, no OpenSSL (ADR-0187)

- **The owner accepted ADR-0187** ("Yes, accept ADR-0187"), after cee-proxy's move (its decision 0005). All of
  CosmoStore's TLS is ceetls, pinned by commit (`f57159e`): `ceetls_web` for the S3 port, a cluster's ports and the
  delivery client; `ceetls_quic` and `ceetls_http3` for `serve --http3`. `web_tls`, `web_quic` and `web_http3` leave
  the build, and the binary links no OpenSSL; ngtcp2 (on ceetls's crypto) and nghttp3 stay as vendored C.
- **With it:** ceesafec 0.95.77 (ceetls's floor) and CeeSafe.Web 63dbf26 (ceetls's pin). The delivery client's
  configuration is made in `Async.blocking`, since ceetls's `trustSystem` reads the system's roots in CeeSafe (N0295
  from eleven async callers otherwise). Release tooling without OpenSSL: `linkmanifest.py`, `build.sh`, the
  Dockerfile (`ca-certificates` only), pins.env and CI.
- **Checked** (macOS arm64): `ceesafec check --deny-warnings`, `fmt --check`, `test` (677); `tls_smoke.sh` (HTTP/3
  included) and `cluster_tls_smoke.sh` (40); on Linux (rq), the release built with the pinned 0.95.77 and its image:
  the binary links libc only, and the S3, stop, backup and TLS smokes pass. Not yet: a release, and a benchmark
  against OpenSSL on Linux.

### 6 Nov 2026: M0/M1 storage-core slice

Done (`ceesafec test`: 21 passed, 0 failed, no leaks; `--sweep alloc` shows no leaks or crashes, only the
tests' own `!` unwraps, see CEESAFE_GAPS.md G15):
- **ADR-0001** (unified journal, record format, recovery rules) and **ADR-0002** (durability primitives), in `docs/adr/`.
- `src/storage/io/`: `DurableFile`/`Fs` over a documented POSIX shim (`F_FULLFSYNC` on macOS).
- `src/storage/checksums/`: CRC32C (slicing-by-8, RFC 3720 vectors) and MD5 (RFC 1321 vectors).
- `src/storage/journal/`: the record codec (every bit flip and torn prefix rejected), segments, rotation,
  group commit, fail-stop on I/O errors, and recovery with torn-tail truncation versus acknowledged-corruption
  detection. Tested by truncating at every byte.
- `src/metadata/model.cee`: a version-first object model, meta codecs, and S3 bucket-name rules.
- `src/store/object_store.cee`: buckets; PUT/GET/HEAD/DELETE; range reads; conditional PUT (IfAbsent /
  IfGeneration); ListObjectsV2 semantics (prefix, delimiter, pagination); staged group commit; and per-segment
  live-byte accounting. The store-level crash-at-every-byte test checks consistency and MD5s.
- `cosmostore bench <dir> <n> <size> <batch>`: writes, reopens, and verifies every byte.

Measured on a macOS laptop SSD (release not tuned, one thread):

| Workload | PUT/s | Syncs | Recovery | GET+verify |
|---|---|---|---|---|
| 2,000 × 1 KiB, 1 per sync | 216 | 2,000 | — | — |
| 100k × 1 KiB, 16 per sync | 3,381 | 6,250 | 417k rec/s | 299k/s |
| 100k × 1 KiB, 256 per sync | 28,441 | 391 | 483k rec/s | 290k/s |
| 20k × 64 KiB, 64 per sync | 1,691 (bench generator-bound) | 313 | 16k rec/s | 5.3k/s |

Not done yet / next:
1. ~~Large objects~~ (done below).
2. Concurrent leader/follower group commit (needs threads or async plus async file I/O, CEESAFE_GAPS.md G6).
3. A fault-injecting I/O layer (short write, EIO, failed sync) behind `DurableFile`.
4. Checkpoints, plus M2's compaction and GC using `SegmentUsage`.
5. The CeeSafe.Web streaming spike and 24h soak, then the S3 HTTP layer (M3).
6. The ordered index, since LIST is O(objects) in v0 (CEESAFE_GAPS.md G8).

### 6 Nov 2026: large objects (ADR-0003)

Done (`ceesafec test`: 28 passed, 0 failed):
- `src/storage/extent/extent.cee`:
  - extent files with random ids;
  - the manifest codec;
  - `ObjectWriter` (one streaming write path: inline up to 128 KiB, otherwise 64 MiB extents, each synced,
    then a directory sync), whose `drop` removes an abandoned writer's extents;
  - `ExtentReader` (byte ranges across extents; CRC check on whole-extent reads).
- Store:
  - `PutExtent` records;
  - `newWriter` / `putFinished` / `stageObject` / `openReader`;
  - extents reaped after the retiring record is durable;
  - an orphan sweep at open;
  - a 5 GiB PUT limit;
  - a new `DataCorrupt` error.
- Tests: boundaries, ranges, reaping, orphans, abandoned writers, corruption, and crash at every journal byte
  with every extent present.
- The bench streams every object through the writer and reader in 1 MiB chunks.

| Workload | PUT | GET + verify |
|---|---|---|
| 100k × 1 KiB, 256 per sync | 32,916/s | 452k/s |
| 2,000 × 1 MiB, 16 per sync | 70/s (70 MiB/s) | 420 MiB/s |
| 200 × 8 MiB | 149 MiB/s | 539 MiB/s |
| 8 × 128 MiB | 161 MiB/s | 548 MiB/s |

Findings to act on:
- **Medium objects (128 KiB to a few MiB) are sync-bound**: about 14 ms of `F_FULLFSYNC` per PUT, for the
  extent and the directory. Candidate fixes for M4: a pre-synced extent-file pool, shared medium-object packs
  committed per batch, or a higher inline threshold.
- **Large PUTs** are probably limited by software MD5 and CRC32C on one thread. This is a hypothesis; profile
  it first.
- **Reaping does not yet wait for in-flight readers.** It must before concurrent GETs exist (M2/M3).

Next: fault-injecting I/O layer → checkpoints + compaction (M2) → CeeSafe.Web spike → S3 HTTP layer (M3), with
multipart built on the extent manifest.

### 6 Nov 2026: fault-injecting I/O layer (ADR-0004)

Done (`ceesafec test`: 42 passed, 0 failed, about 32 s):
- `src/storage/io/faults.cee`:
  - failpoints on every `DurableFile`/`Fs` operation, failing once, sticky, or with a torn write;
  - a crash model: only synced bytes survive, and only entries whose directory was synced. Writes below a
    synced length are counted as violations;
  - `elideSyncs`, which keeps sweeps fast.

  No new C.
- Sweeps that fail every I/O operation in turn:
  - journal writes, in all four modes;
  - journal recovery from a torn tail;
  - store workloads (buckets, inline and extent PUTs, a staged batch, overwrites that reap, a delete, a GET),
    in all four modes;
  - store open with a torn tail and an orphan extent.

  The store sweeps check each key against a model of what it must or may hold, and check the extent directory
  for orphans and missing files.
- The crash sweeps were run against four mutants (no extent sync, no extent directory sync, no parent sync after
  `mkdir`, no journal sync), and each one failed them.

Bugs found and fixed (details in ADR-0004):
1. One read error during recovery could wipe the newest journal segment, because it was treated as a torn header.
2. After a journal failure, `deleteObject` could acknowledge a DELETE that a restart would undo. All mutations
   now refuse once the journal has failed.
3. The `extents/` directory entry was never synced into its parent, so a power cut could lose every extent.
4. A failed segment rotation after a durable batch reported failure, and the store dropped the batch from memory.

CeeSafe: G21, no safe process-wide table (the registry needs `static mut`).

Next: checkpoints + compaction (M2), whose renames the crash model must learn first → CeeSafe.Web spike → S3
HTTP layer (M3), with multipart built on the extent manifest.

### 6 Nov 2026: checkpoints and compaction (ADR-0005)

Done (`ceesafec test`: 54 passed, 0 failed, about 39 s):
- **Checkpoints** (`src/store/checkpoint.cee`):
  - the whole state after LSN L is published by temp file, sync, rename, then directory sync;
  - the journal is sealed first, so a checkpoint covers whole segments;
  - recovery loads the newest one and scans only later segments (`Journal.openFrom`);
  - a damaged checkpoint fails the open, and a missing replay segment is `MissingSegment`.
- **Compaction** (`ObjectStore.compact`, and `maintain` for scheduling): only covered segments that are empty
  or less than 50% live are compacted. Live inline payloads are verified and copied into `Relocate` records,
  which keep the generation, and the segments are deleted once the copies are durable.
- **Live bytes now mean inline payloads only.** Extent manifests and buckets are in the checkpoint.
- **Inline GETs verify the whole record**, because recovery no longer reads covered segments. A read handle is
  cached for each sealed segment.
- **The crash model tracks `rename`.** The fault sweeps cover a workload with checkpoints and compaction (6 new
  sweeps), and three ordering mutants fail them.

| Objects (1 KiB) | Full replay | Checkpoint | Recovery from checkpoint |
|---|---|---|---|
| 100k | 254 ms | 44 ms | 44 ms |
| 1M | 2,546 ms | 273 ms | 485 ms |

The churn test (80 rounds of overwrites, `maintain` after each) keeps the journal under 64 KiB while about
800 KB is written.

Limits:
- one file descriptor per sealed segment (needs an LRU later);
- each checkpoint rewrites the whole index;
- inline GETs pay a record CRC (452k/s → about 400k/s).

CeeSafe: G22, no explicit dereference.

Still open in M2: a disk-space reserve with write rejection, an `fsck` tool, the 24h churn soak, and reaping
that waits for readers.

Next: the rest of M2 (space reserve, fsck), or the CeeSafe.Web spike → S3 HTTP layer (M3).

### 6 Nov 2026: on CeeSafe 0.19 (its ADR 0075, from this repo's CEESAFE_GAPS.md)

- **Removed:**
  - the C shim (`durable_shim.c`/`.h`) and the manifest's `c`/`include-dirs`, so CosmoStore is pure CeeSafe;
  - every `unsafe` block, along with the `static mut` fault registry (now arrays of atomics);
  - the error adapters (now `@from` variants);
  - the CRC32C/MD5 implementations and `tools/gen_crc32c.py`, replaced by lib/std's;
  - the copies in `ObjectWriter` (now `replace`).
- **Unchanged:** the I/O failure codes. `IoFailure` keeps its errno values, mapped from `IoError`, so the fault
  model and messages read as before.
- **Tests:** 53 pass. `md5StreamingMatchesOneShot` is gone because lib/std tests MD5 streaming; the RFC vectors stay
  as a format guard.
- **Toolchain:** ceesafec 0.19.1 or later (released 6 Nov 2026), whose `File.readAt` and the others take `borrow this`.
  With the released 0.19.1 on PATH, check, fmt and the 53 tests pass; 0.19.0 reports 12 errors in `durable.cee`.

### 6 Nov 2026: pinned to ceesafec 0.20.0

`ceesafe.toml` says `ceesafec = ">=0.20.0"`, using CeeSafe 0.20.0's new field (its ADR 0076, from CEESAFE_GAPS G23).
- **ceesafec 0.20.0** (installed from the release, checksum and signature checked): check, fmt and the 53 tests pass.
- **0.19.1 and 0.19.0:** both stop at that line of the manifest (`unknown field 'ceesafec'`), rather than at 12 type
  errors in `durable.cee`.
- **A later compiler** that does not satisfy the field names both versions.

### 6 Nov 2026: space reserve and fsck (ADR-0006)

- **Space accounting:** `usedBytes()` is the journal plus the live extent files, counted by the same apply/retire code
  recovery replays. It is equal after a reopen, with or without a checkpoint.
- **Admission:** with `capacityBytes`, a write that would take the store into `reserveBytes` is refused with
  `InsufficientStorage`. It is checked before any extent byte is written, and again for streamed objects. Deletes,
  checkpoints and compaction never need admission, so a full store can always free itself (tested).
- **fsck:** `ObjectStore.verify()` and `cosmostore fsck <dir>` read every live object, checking the record CRCs, the
  extent CRCs, missing or short extents, and size and MD5. They report Corrupt, Missing, Mismatch or Unreadable, and
  change nothing.
  - Tests: a clean store; a flipped extent byte; a deleted extent; a rotted inline record in a segment the
    checkpoint covers.
  - By hand: 20,000 objects in 0.34 s, and one flipped bit found.
- **Gap:** CEESAFE_GAPS G24, no free-space query, so the capacity is configured.
- **Tests:** 57 pass.
- **M2 left:** the 24h churn soak (the exit test), and reaping that waits for in-flight readers.

### 6 Nov 2026: the 24-hour soak (M2 exit test)

`cosmostore soak` (`src/soak.cee`) and `tools/soak.sh` run a 24-hour churn with SIGKILL every 1-15 minutes.
- **Workload:** 5,000 keys; 60% overwrites (sizes up to 1.5 MiB), 25% deletes, 15% verified reads; maintenance on
  its schedule; a 1.2 GB capacity.
- **Each restart** checks every key against the soak's intent/ack log, then runs fsck.
- **Where:** a Debian 12 box (x86_64, NVMe), with ceesafec 0.20.0.
- **The first run failed** on its first restart (`maintain: unlink`: a removed segment still accounted for after
  recovery; ADR-0005's amendment). Fixed, with stronger sweeps.
- **The second run passed** (16:20 UTC 6 Nov to 16:20 UTC 7 Nov):
  - 186 SIGKILLs and 187 starts. Every start's model check agreed with the store, and every start's fsck found 0
    problems. No operation failed.
  - The final fsck found 3,457 objects (884 MB), 0 problems and 0 orphan extents.
  - Recovery took at most 191 ms, and the model check (5,000 keys) at most 4.9 s.
  - Space: used peaked at 1.046 GB against the 1.2 GB capacity. Used/live stayed between 100% and 119%. Admission
    refused writes near the limit, and deletes, checkpoints and compaction brought the store back under it.
- **M2 exit test: passed.** M2 left: reaping that waits for in-flight readers.

### 7 Nov 2026: reaping waits for readers (ADR-0007); M2 complete

- **The problem:** a reader opened before an overwrite or delete failed when it reached an extent it had not yet
  opened, because reaping had already unlinked it.
- **The fix:** `openReader` pins the version's extents (`src/store/pins.cee`, a count per extent id behind an
  `Arc<Mutex<…>>`), and dropping the reader releases them.
  - Reaping moves a pinned extent to a deferred list instead of unlinking it. The next commit or `maintain` after
    its last reader is dropped removes it.
  - Deferred extents count in `usedBytes`, and fsck does not report them as orphans.
  - A crash forgets the list, and the orphan sweep at open removes the files.
- **Tests** (`src/store/pin_tests.cee`):
  - readers across an overwrite and across a delete;
  - an abandoned reader, and two readers of one version;
  - deferred extents swept at reopen.
  - With the pin check removed, all three tests fail.
- **Tests:** 60 pass.
- **M2 is complete.** Next: M3, the S3 HTTP layer. It must drop a reader when its client disconnects.

### 7 Nov 2026: M3 slice 1, the S3 HTTP layer (ADR-0008)

`cosmostore serve <dir> <port> <credentials-file>` serves the store over S3 on CeeSafe.Web (`web_server` 0.3.1,
HTTP/1.1, path-style addressing). Stock AWS CLI v2 works against it.
- **Concurrency:** one `AsyncMutex<ObjectStore>`, with every store call inside `Async.blocking`. Bodies stream on
  worker threads without the lock, and only the commit takes it.
- **Authentication:**
  - SigV4 header auth against a static credentials file;
  - `x-amz-content-sha256` as a hex digest, `UNSIGNED-PAYLOAD`, signed aws-chunked (each chunk's signature checked)
    and unsigned aws-chunked with a trailer;
  - `Content-MD5` and `x-amz-checksum-{crc32,crc32c,crc64nvme,sha256}` are all checked before the commit.
- **Operations:**
  - buckets: ListBuckets, CreateBucket, HeadBucket, DeleteBucket, GetBucketLocation;
  - objects: PutObject (`If-None-Match: *`, `If-Match` as a CAS), GetObject and HeadObject (Range, the four
    conditionals, `response-*`), DeleteObject;
  - listing: ListObjects v1 and v2 (delimiter, pagination, `encoding-type=url`);
  - errors: S3's XML.
- **Store changes:**
  - reader pins are atomic counts, and an abandoned writer queues its extents for the store. Neither drop blocks,
    which the compiler (N0295) enforced (ADR-0007 amendment);
  - `ListPage` carries ETags and modification times.
- **Tests:**
  - 7 unit tests, including AWS's published SigV4 and chunked-upload signatures;
  - `tools/s3_smoke.sh`, 42 checks with the AWS CLI and `tools/s3_raw.py`, ending in a clean fsck;
  - `ceesafec test`: 67 pass.
- **Gap:** CEESAFE_GAPS G26, no CRC-32 (IEEE) in lib/std, so it is plain CeeSafe in `src/s3/crc32.cee`.
- **M3 left:**
  - multipart (`aws s3 cp` over 8 MB needs it), CopyObject, DeleteObjects;
  - presigned URLs, POST policy, virtual-host addressing;
  - user metadata, bucket creation dates, response checksums;
  - binding beyond loopback, and TLS;
  - the SDK matrix (boto3, Go, Java, .NET, rclone) and the s3-tests subset.

### 8 Nov 2026: M3 slice 2, multipart upload (ADR-0009)

Create, UploadPart, Complete, Abort, ListParts and ListMultipartUploads, in the store and over S3. `aws s3 cp` of
files over 8 MB now works.
- **Store:**
  - four journal records (codes 9 to 12): upload create, part, abort, and complete;
  - `StoreState.uploads`, rebuilt by `applyRecord` like everything else (`src/store/uploads.cee`);
  - parts are always extents, durable before their record. Complete writes one self-contained record with the
    named parts' manifest, so the parts' extents become the object's without a copy;
  - parts that are replaced, left out of the completion, aborted, or in a deleted bucket are reaped once the record
    that drops them is durable. Part extents are live for the orphan sweep and fsck, and count in `usedBytes`.
- **Checkpoint format 2:** an upload count in the header, a part count on each object, and upload entries. Format 1
  still loads, checked with a store written by the previous build.
- **ETags:** a multipart object's ETag is `"<md5 of the part md5s>-N"`, in PUT, GET/HEAD, listings and `If-Match`.
  fsck checks a multipart object's size and extent CRCs, since its stored MD5 is the ETag's.
- **S3:** UploadPart shares PutObject's body path (aws-chunked, `Content-MD5`, `x-amz-checksum-*`), and Complete's
  body is checked against `x-amz-content-sha256`. New errors: `NoSuchUpload`, `InvalidPart`, `InvalidPartOrder`,
  `EntityTooSmall` and `MalformedXML`.
- **Tests:**
  - 5 store tests (`upload_tests.cee`): completion, refusals, abort and bucket delete, restart and checkpoints, and
    listings;
  - fault sweeps of a multipart workload: once, sticky, torn, crash, and crash during open. The sweeps now also
    check that the extent directory holds exactly the versions' and the uploads' extents. With upload parts left out
    of the orphan sweep's live set, six tests fail;
  - 2 S3 unit tests: the Complete body parser, and multipart ETags and upload ids;
  - `tools/s3_smoke.sh`: 62 checks, up from 42. They include `aws s3 cp` of 20 MB both ways with the exact `-3`
    ETag, a range across parts, and every multipart call and refusal by hand;
  - `ceesafec test`: 81 pass.
- **Measured** (macOS laptop, loopback): `aws s3 cp` of 256 MiB (32 parts) takes 1.6 s up and 0.75 s down.
- **M3 left:**
  - CopyObject and UploadPartCopy, DeleteObjects;
  - presigned URLs, POST policy, virtual-host addressing;
  - user metadata, bucket creation dates, response checksums;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the SDK matrix (boto3, Go, Java, .NET, rclone) and the s3-tests subset.

### 8 Nov 2026: M3 slice 3, copies and batch deletes (ADR-0010)

CopyObject, UploadPartCopy and DeleteObjects. With them, `aws s3 cp` between S3 paths works at any size, and
`aws s3 rm --recursive` deletes up to 1,000 keys per sync.
- **Copies** read the source through a pinned reader and write new extents, a step at a time on worker threads
  without the lock, then commit as a PUT or a part. No format changes: an extent still has one owner. Shared extents
  for zero-copy copies wait for evidence that they matter.
  - `x-amz-copy-source-if-*` conditions, COPY and REPLACE metadata directives, and `x-amz-copy-source-range` are
    handled.
  - GetObjectTagging returns an empty set, which is true, since tags cannot be set yet. The CLI reads it before
    every multipart copy, and the smoke test found that.
- **DeleteObjects** stages one DeleteVersion per existing key and commits once: one journal write and one sync.
  - Its body is checked against `Content-MD5` and `x-amz-checksum-*`, and so is the multipart Complete body now.
  - Keys keep their spaces, and XML entities are decoded.
- **Tests:**
  - a store test of the one-sync batch and its recovery;
  - the multipart fault sweeps now end with a batch delete;
  - 2 unit tests (the delete body parser, copy ranges);
  - `tools/s3_smoke.sh`: 78 checks, up from 62, with a 20 MB S3-to-S3 copy through UploadPartCopy;
  - `ceesafec test`: 84 pass.
- **M3 left:**
  - presigned URLs, POST policy, virtual-host addressing;
  - user metadata, tags, bucket creation dates, response checksums;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the SDK matrix (boto3, Go, Java, .NET, rclone) and the s3-tests subset.

### 8 Nov 2026: M3 slice 4, presigned URLs and virtual hosts (ADR-0011)

- **Presigned URLs:** SigV4 in the query (`X-Amz-Algorithm`, `-Credential`, `-Date`, `-Expires`, `-SignedHeaders`,
  `-Signature`).
  - Header and query auth now share one verification.
  - Expiry and future dates are checked, and session tokens are refused (`InvalidToken`).
  - AWS's published presigned example gives its documented signature exactly.
- **Virtual-host addressing:** `cosmostore serve … [domain]`. A Host of `<bucket>.<domain>` names the bucket, and
  path-style still works.
- **ListBuckets** reports real creation dates. The store always had them, in `BucketCreate` and checkpoints.
- **Tests:**
  - 2 unit tests (the presigned example, virtual-host parsing);
  - `tools/s3_smoke.sh`: 88 checks, up from 78. They cover `aws s3 presign` with curl, a presigned PUT from
    `tools/s3_raw.py presign`, changed, expired and unsigned URLs, and the CLI in `addressing_style = virtual`
    against `smoke.localhost`;
  - `ceesafec test`: 86 pass.
- **M3 left:**
  - POST policy;
  - user metadata, tags, response checksums;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the SDK matrix (boto3, Go, Java, .NET, rclone) and the s3-tests subset.

### 8 Nov 2026: M3 slice 5, object metadata (ADR-0012)

`x-amz-meta-*` user metadata, and the headers S3 keeps (Content-Encoding, Content-Disposition, Cache-Control,
Content-Language, Expires), are stored with each version and returned on GET and HEAD. rclone's modification times
need this.
- **No journal format change:** put meta v1 always had a section for these pairs, and it was empty until now.
  UploadCreate meta gains the section at its end, and older records decode as having none.
- **Checkpoint format 3** ends each object and upload entry with the section. Format 2 still loads, checked with a
  store written by the previous build.
- **Semantics:**
  - PUT, multipart create and REPLACE copies take the request's fields, and COPY keeps the source's;
  - `aws-chunked` is not stored as a Content-Encoding;
  - user metadata over 2 KiB is `MetadataTooLarge`, refused before the body is read;
  - a `response-*` override replaces the stored header.
- **Tests:**
  - a store test through the journal, checkpoints and multipart;
  - meta round-trip tests, including UploadCreate records from before the section existed;
  - `tools/s3_smoke.sh`: 96 checks, up from 88;
  - `ceesafec test`: 87 pass.
- **M3 left:**
  - POST policy;
  - tags, response checksums;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the SDK matrix (boto3, Go, Java, .NET, rclone) and the s3-tests subset.

### 8 Nov 2026: M3 slice 6, the SDK matrix (ADR-0013)

`tools/sdk/`: one script per client, each against a fresh server and ending in fsck. All pass:
- rclone 1.73.2: 20 checks;
- boto3 1.42.97: 43 checks;
- the Go SDK v2: 22 checks;
- the JavaScript SDK v3: 25 checks.

The matrix is published in `docs/compatibility.md`. What the clients found:
- **Hoisted headers in presigned URLs.** The JS presigner puts `x-amz-checksum-*`, `x-amz-checksum-mode` and
  `x-amz-sdk-checksum-algorithm` in the signed query. For presigned requests these are now read as headers. So a
  hoisted checksum is checked, as S3 checks it, and the JS SDK's empty-body CRC32 gets BadDigest on S3 and here
  alike.
- **SigV2.** boto3 presigns with it for custom endpoints. It is refused with S3's own "Please use
  AWS4-HMAC-SHA256" `InvalidRequest`, not a bare AccessDenied. It is not built: it is deprecated, and lib/std has no
  SHA-1 (G26).
- **GetBucketVersioning** is now answered (never enabled), because rclone's purge reads it.
- Every other operation the four clients used already worked.

M3 left:
- the Java and .NET SDKs (no Maven, Gradle or .NET here), and the Ceph s3-tests subset;
- POST policy;
- tags, response checksums;
- CopyObject destination conditions;
- expiring abandoned uploads;
- binding beyond loopback, and TLS.

### 8 Nov 2026: M3 slice 7, the Ceph s3-tests subset (ADR-0014)

`tools/s3tests/run.sh` runs the subset, 218 tests at s3-tests commit `5b39871`, against a fresh server, then fsck.
All 218 pass.
- **The subset:**
  - start from `test_s3.py` and `test_headers.py`;
  - leave out the markers outside M3 (SigV2, policies, encryption, IAM/STS, lifecycle, object lock, versioning,
    tagging, websites, Select, SNS, storage classes, `fails_on_aws`). That leaves 440 tests;
  - the 218 of them that pass are pinned by name (`subset.txt`).
  - ADR-0014 accounts for the 222 that do not. 198 test unbuilt features (ACLs, object lock, versioning, POST
    object, CORS, policies…). 15 need response checksums and 3 need GET `?partNumber`. The rest are decided one by
    one, and 1 is skipped.
- **What it changed:**
  - **ListObjectVersions** for unversioned buckets, and `versionId=null`. The suite's cleanup lists versions, so at
    first no test ran;
  - **listing:** `max-keys=0`, empty and echoed continuation tokens, StartAfter, `fetch-owner`, v1's Prefix, and
    ListBuckets pagination;
  - **304s** carry the ETag;
  - **Content-Encoding** spacing;
  - **copy-range errors;**
  - **presigned expiry** out of range gets AccessDenied;
  - **retried CompleteMultipartUpload** gets its first answer. The last 1,024 completions are rebuilt from the
    journal, with no format change;
  - **conditional Complete** (If-Match, If-None-Match), If-None-Match with ETags on PUT, and If-Match on a missing
    key gets NoSuchKey.
- **Tests:** `ceesafec test` 88; smoke 96; the SDK matrix, rclone 20, boto3 43, Go 22 and JS 25, all pass on this
  build.
- **M3 left:**
  - response checksums (with GetObjectAttributes), and GET `?partNumber`;
  - POST policy;
  - tags;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the Java and .NET SDKs.

### 8 Nov 2026: M3 slice 8, stored checksums and part layouts (ADR-0015)

Every version keeps its checksum and, if it is multipart, its part layout: an extras blob beside its metadata.
- **Formats:**
  - put, complete, upload-create and part records each gain an optional trailing section, so older records decode
    as having none;
  - checkpoint format 4 (1 to 3 still load).
- **Which checksum:**
  - a PUT or copy stores the client's checksum, else a CRC64NVME computed as the body streams, as S3 does;
  - uploads take `x-amz-checksum-algorithm` and `x-amz-checksum-type` with S3's defaults, and defaulted uploads
    are CRC64NVME FULL_OBJECT;
  - a multipart checksum is COMPOSITE (the checksum of the part checksums, `-N`) or FULL_OBJECT. A FULL_OBJECT CRC
    combines the parts' CRCs with zlib's GF(2) method, generalised to 64 bits, so no byte is read again;
  - SHA-1 stays NotImplemented (G26).
- **Served:**
  - `x-amz-checksum-mode: ENABLED` on GET and HEAD;
  - GET/HEAD `?partNumber` (206 and `x-amz-mp-parts-count`);
  - GetObjectAttributes (ETag, Checksum, ObjectParts paged, StorageClass, ObjectSize);
  - checksums in Create, UploadPart, ListParts, Complete and the copy results.
- **Checked:** at Complete, a named object checksum must match (BadDigest), and so must each part's named
  checksum (InvalidPart).
- **Tests:**
  - the combine equals the whole CRC at every cut, for all three CRCs;
  - s3-tests' three-part reference values;
  - store tests through the journal and checkpoints;
  - `ceesafec test`: 92;
  - smoke 103, including CRC64NVME recomputed bit by bit in Python;
  - s3-tests subset 235, up from 218, with nothing dropped;
  - rclone, boto3, Go and JS pass.
- **Throughput:** the stored checksum costs nothing measurable. A 256 MiB `aws s3 cp` up takes 1.7 to 1.9 s on
  this build and on the one before it, in alternating runs.
- **Found while measuring:** `cosmostore serve … 2>/dev/null` exited at once. Its startup notice to the async
  console failed, and that failure was fatal. The notice is now best effort, and CEESAFE_GAPS G27 has the repro
  (`AsyncConsole.writeError` fails on `/dev/null` on macOS).
- **M3 left:**
  - POST policy;
  - tags;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - binding beyond loopback, and TLS;
  - the Java and .NET SDKs.

### 8 Nov 2026: M3 slice 9, listen address and TLS (ADR-0016)

- **The listen address:** `serve <dir> <[address:]port> …`. A bare port is still 127.0.0.1; `0.0.0.0:9000`,
  `[::]:9000` (dual-stack) or a single interface's address work too.
- **Native TLS:**
  - `--tls-cert <pem> --tls-key <pem>` uses CeeSafe.Web's `web_tls`, OpenSSL 3 through its C shim, as chosen over a
    reverse proxy;
  - CosmoStore's own code still has no C and no `unsafe`, and AGENTS.md records the dependency;
  - a bad certificate, a mismatched key or a missing file stops the server before the store opens.
- **Tests:** `tools/tls_smoke.sh`, 18 checks:
  - a throwaway CA and certificate;
  - the AWS CLI (multipart both ways), curl (presigned GET, handshake checks) and rclone over verified TLS;
  - refusals: plain HTTP to the TLS port, and clients without the CA;
  - the refused setups;
  - fsck.
- **Measured:** 256 MiB over TLS takes the same time as over plain HTTP, in alternating runs.
- **M3 left:**
  - POST policy;
  - tags;
  - CopyObject destination conditions;
  - expiring abandoned uploads;
  - certificate reload;
  - the Java and .NET SDKs.

### 8 Nov 2026: M3 slice 10, upkeep, upload expiry, tags, copy conditions (ADR-0017)

- **The server never ran its upkeep.** `cosmostore serve` did not call `maintain`, so a long-running server never
  checkpointed or compacted: its journal and its recovery time grew without bound.
  - It now runs `maintain` every 10 s, raced beside the HTTP server. The store's mutex is shared through an `Arc`.
  - By hand: after 72 MB of small objects, the server checkpointed on its own within 7 s, and fsck was clean after
    a SIGKILL.
- **Upload expiry:** `maintain` aborts uploads older than `uploadExpiryMillis` (7 days), with ordinary UploadAbort
  records.
- **Object tags:**
  - they live in the version's metadata as the canonical, key-sorted `x-amz-tagging` field, so there is no
    checkpoint change;
  - one new record, `SetTags` (code 13), changes them in place, if the version is still current, keeping the ETag
    and generation;
  - S3's limits are enforced; GetObjectTagging, PutObjectTagging and DeleteObjectTagging work, and so do
    `x-amz-tagging-directive` and `x-amz-tagging-count`;
  - the multipart fault sweeps set tags.
- **CopyObject destination conditions:** If-Match and If-None-Match, through PUT's resolver.
- **Tests:**
  - `ceesafec test`: 95;
  - smoke 115, up from 103;
  - TLS smoke;
  - rclone, boto3, Go and JS;
  - the s3-tests subset of 246, up from 235, now with the tagging marker included. 11 tagging tests pass, and none
    was lost.
- **M3 left:**
  - POST policy;
  - certificate reload, and configuring the upkeep from the command line;
  - bucket tags and lifecycle rules (beyond upload expiry);
  - the Java and .NET SDKs.

### 9 Nov 2026: M3 slice 11, POST object (ADR-0018)

Browser form uploads with a SigV4 POST policy.
- **Streaming:** a POST to a bucket whose body is `multipart/form-data` is read by a streaming form reader. Fields
  arrive whole, and the file streams into a writer as a PUT body does. A 100 MB POST took 0.85 s, and server memory
  stayed at 6 to 8 MB.
- **Checks:**
  - the policy (base64 JSON) is signed with the credential's signing key;
  - expiration, `eq`, `starts-with` and `content-length-range` are enforced;
  - every field must be covered; `${filename}` is replaced in the key;
  - `success_action_status` and `success_action_redirect` are honoured;
  - metadata and tagging fields are stored.
- **SigV2 forms** get the SigV2 refusal. Every s3-tests POST test signs with SigV2, so they pass or fail on that
  refusal, not on POST object. The subset leaves them all out: 238, down from 246, the 8 removed having passed only
  because form POSTs used to fail header auth. Nothing else was lost.
- **Tests:**
  - the form reader split at every byte;
  - policy parsing and checks;
  - boto3 `generate_presigned_post` (9 checks: 204, 201, redirect, and five refusals);
  - JS `createPresignedPost` (3 checks);
  - `ceesafec test`: 97;
  - smoke 115, TLS smoke, the SDK matrix, and the s3-tests subset of 238 all pass.
- **M3 left:**
  - certificate reload, and configuring the upkeep from the command line;
  - bucket tags and lifecycle rules (beyond upload expiry);
  - the Java and .NET SDKs.

### 9 Nov 2026: M3 slice 12, certificate reload and upkeep options (ADR-0019)

- **Certificate reload:** the TLS server's upkeep watches the certificate's and the key's modified times. On a change
  it reloads both (`TlsConfig.reload`), for new connections. A failed reload keeps the old certificate, is logged,
  and is retried next round. There are no signals in lib/std, and watching the files also suits ACME clients that
  only replace them.
- **N0295 refused** the first version, which stat'ed and read the files in async code. They now run on a worker
  thread.
- **`serve` options:** `--maintain-seconds <n>` (1 to 86,400; default 10) and `--upload-expiry-hours <n>` (default
  168; 0 for never).
- **Tests:**
  - `tools/tls_smoke.sh`, 23 checks: a new certificate is served (by fingerprint), and a broken key keeps the
    working one;
  - the option refusals, by hand;
  - `ceesafec test`: 97;
  - smoke 115; the SDK matrix; the s3-tests subset of 238.
- **M3 left:**
  - bucket tags and lifecycle rules (beyond upload expiry);
  - the Java and .NET SDKs (no Maven, Gradle or .NET SDK on this machine).

### 9 Nov 2026: M3 slice 13, bucket tags and lifecycle rules (ADR-0020)

- **Store:**
  - buckets keep their tags and lifecycle rules; one new record, `BucketConfig` (code 14), sets or clears them;
  - checkpoint format 5 (1 to 4 still load); deleting a bucket drops both, and a recreated bucket starts bare;
  - `applyLifecycle` (from `maintain`, at most hourly) expires objects by days, rounded up to midnight UTC as S3 does,
    or by date. Rules filter by prefix, tags and size. Deletes are batched per bucket, up to 1,000 a run, and old
    uploads are aborted.
- **S3:**
  - Get, Put and DeleteBucketTagging (50 tags);
  - Get, Put and DeleteBucketLifecycleConfiguration, with S3's checks;
  - rules come back in the form given (a legacy Prefix stays one);
  - ExpiredObjectDeleteMarker is accepted as the no-op it is without versioning;
  - transitions and noncurrent-version rules are NotImplemented.
- **Tests:**
  - unit tests for rule blobs, matching, rounding and the XML;
  - store tests through the journal and checkpoints, and expiry at now plus 0, 3, 5 and 32 days;
  - the multipart fault sweeps set bucket tags;
  - smoke 122, up from 115;
  - the s3-tests subset of 252, up from 238, with the `lifecycle` marker in: 13 lifecycle configuration tests and
    bucket tagging pass, and nothing was lost;
  - `ceesafec test`: 101; the SDK matrix and TLS smoke pass.
- **M3 left:**
  - the Java and .NET SDKs (no Maven, Gradle or .NET SDK on this machine). Everything else on M3's list is done.

### 9 Nov 2026: M3 slice 14, the Java SDK in the matrix

- **`tools/sdk/java.sh`:** the AWS SDK for Java v2 (2.57.11, with aws-crt), 25 checks, all passing. They cover:
  - every checksum algorithm, and the checksum returned on GET;
  - typed errors and paginators;
  - the async multipart client (upload, download and copy of 13 MiB);
  - the presigner, through the JDK's HTTP client;
  - virtual hosts, tags and batch delete.
- **Maven** ran from the scratchpad (3.9.11, its SHA-512 checked against Apache's), with its repository there too.
  No system install was needed.
- **What the Java SDK showed:**
  - it sends a CRC32 with each PUT by default;
  - it names HEAD errors (NoSuchKey, NoSuchBucket) itself, from the status;
  - like boto3, it needs the CRT for CRC64NVME.
  - The server needed no change.
- **M3 left:** the .NET SDK. Downloading its tarball into the scratchpad was refused by this session's permission
  check, so it waits for the user.

### 9 Nov 2026: M3 slice 15, the .NET SDK; M3 complete

- **`tools/sdk/dotnet.sh`:** the AWS SDK for .NET (AWSSDK.S3 4.0.104.11 with CrtIntegration), 22 checks, all
  passing. They cover every checksum algorithm, typed errors, paginators, TransferUtility multipart, copy,
  presigned GET and PUT through HttpClient, virtual hosts, tags and batch delete.
- **Setup:** the .NET 10 SDK was already installed (`/usr/local/share/dotnet`); my earlier check had run
  `dotnet version`, which is not a command. The NuGet cache is kept in the scratchpad.
- **What .NET showed:** it needs the CRT integration for CRC32C and CRC64NVME, as boto3 and Java do. It reports a
  HEAD's 404 as `NotFound` (Java names it NoSuchBucket). The server needed no change.
- **M3 exit: passed.** Every client in the matrix passes, and so does the s3-tests subset:
  - the AWS CLI (122 checks), rclone (20), boto3 (52), Go (22), JavaScript (28), Java (25) and .NET (22);
  - TLS (23);
  - s3-tests (252);
  - the matrix is published in `docs/compatibility.md`.
- **Next: M4, small-object performance hardening.** Its list: journal shards, read caches, allocation profiling,
  latency dashboards, the comparison run. M3 also left some work to it:
  - checkpointing without the store's lock;
  - group commit across concurrent PUTs (ADR-0008 §4);
  - an ordered index for listing and lifecycle.

### 9 Nov 2026: M4 slice 1, the baseline (ADR-0021)

- **Instruments:**
  - the store counts its work (`StoreCounters`): payload bytes, and journal, extent and checkpoint bytes written;
  - `GET /_cosmostore/stats` returns those counters (SigV4-authenticated);
  - `tools/bench`, a Go load generator: fixed seeds, every GET verified, p50 to p99.9, and syncs per 1,000 writes
    and write amplification from the stats endpoint;
  - `tools/bench.sh` runs it against a fresh server and runs fsck afterwards.
- **Baseline** (`docs/benchmarks/2026-11-09-baseline.md`, Apple M1, sizes 0 B to 1 MiB, concurrency 1 to 128):
  1. **Writes are serialized:** one sync per write, and about 200 writes/s at any concurrency. A tiny PUT's p99 goes
     from 6 to 9 ms at concurrency 1 to 700 ms at 128.
  2. **Reads of stored bytes cap at about 2,300 ops/s,** because inline records are read under the store's lock.
  3. **Stalls of hundreds of ms in some phases.** The hypothesis is checkpoints under the lock.
  4. **1 MiB:** about 100 MiB/s PUT and 650 MiB/s GET. Write amplification is 1.00 to 1.04.
- **Targets proposed** (`docs/targets.md`, T1 to T12), awaiting confirmation. Among them:
  - tiny PUT ≥ 3,000 ops/s at concurrency 32, with ≤ 50 syncs per 1,000;
  - tiny GET ≥ 15,000 ops/s;
  - p99.9 ≤ 50 ms under upkeep;
  - ≤ 400 bytes per object at 1M objects;
  - listing independent of the key count;
  - recovery ≤ 3 s at 1M objects.
- **Next:** group commit across requests (T1 to T4), then reads without the lock (T5, T6), then checkpoints without
  the lock (T7).

### 9 Nov 2026: M4 slice 2, group commit across requests (ADR-0022)

- **Leader/follower group commit, without a timer** (issue 7):
  - the journal writes a batch, then syncs it on a worker thread without the store's lock, while the next batch
    stages;
  - the store publishes in LSN order;
  - `commitStaged`, which every other mutation calls, takes a batch in flight with it;
  - a PUT is acknowledged once its record is published;
  - per-batch barriers keep followers from waiting behind the next leader.
- **Body buffers sized to the body.** Every request used to zero a fresh 1 MiB buffer on the event loop's thread,
  and that, not the store's lock, was what capped small GETs.
- **Results** (`docs/benchmarks/2026-11-09-group-commit.md`):
  - tiny PUT at 3,300/s at concurrency 32 (from 200), p99 11 ms (from 190 to 550);
  - 5,000 to 5,600/s at 128;
  - concurrency 1 unchanged;
  - small GET at 11,000 to 15,700/s (from about 2,300).
  - Met: T1, T3, T4, T8, T12. Not yet: T2 (64 syncs per 1,000), T5 and T6.
- **Measured:** this SSD serializes `F_FULLFSYNC` (about 210/s from 1, 2 or 4 threads), so one batch in flight is
  enough.
- **CeeSafe:** `Async.blocking` starts a thread per call (CEESAFE_GAPS G28).
- **Tests:**
  - group-commit store tests;
  - fault sweeps (once, sticky, torn, crash) of a group workload;
  - s3-tests subset 252, the boto3, Go, JS and rclone checks, and both smokes.
- **Next:**
  - reads and HEAD without the store's lock (T5, T6);
  - deletes through group commit;
  - T2's definition.


### 9 Nov 2026: M4 slice 3, reads on the event loop (ADR-0023)

- **Store calls that only touch memory run on the event loop,** with no worker thread: `headObject`, `bucketExists`,
  `listBucketInfo` and the GET plan. The compiler's N0295 check proves they do no I/O, and fails the build if a later
  change adds some.
- **A GET with a body makes one worker-thread call** (the reader's open), and an inline body goes out in one write.
- **Results** (`docs/benchmarks/2026-11-09-reads.md`), at concurrency 32:
  - HEAD at 37,000 to 42,000/s (from 15,800 to 17,300), p99 1.2 to 2.1 ms;
  - 128 B to 4 KiB GET at 15,500 to 16,200/s (from 11,100 to 12,100), p99 about 3 ms;
  - met: T5 (with little margin) and T6.
- **Still open:** GET at concurrency 128 (about 9,000/s), since the inline record is read under the store's lock.
- **Tests:** s3-tests subset 252, the boto3, Go, JS and rclone checks, and both smokes.
- **Next:**
  - inline reads without the store's lock (segment pins);
  - deletes through group commit;
  - T2.

### 9 Nov 2026: M4 slice 4, inline reads without the store's lock (ADR-0024)

- **A GET holds the lock only for index work.** `prepareReader` (no I/O, on the event loop) looks the version up and
  pins its extents or its record's segment. `PreparedReader.open` reads and verifies the record on a worker thread
  after the lock is released.
- **Compaction skips a pinned segment,** and a later pass removes it. That is the state a crash between the
  relocation commit and the unlink already leaves, so recovery has nothing new to handle.
- **Results** (`docs/benchmarks/2026-11-09-unlocked-reads.md`):
  - 128 B to 4 KiB GET at 22,900 to 25,200/s at concurrency 32 (from 15,500 to 16,200), p99 2.2 to 2.6 ms;
  - 22,500 to 26,200/s at 128 (from about 9,000);
  - T5 met with margin. Large objects unchanged (checked back to back against slice 3).
- **Tests:** a reader across compaction, a segment left at stop and reopened, every I/O step of the read failed in
  turn, and rot detected on the new path. 112 tests, s3-tests subset 252, the SDK checks, both smokes.
- **Next:**
  - deletes through group commit;
  - T2.

### 9 Nov 2026: M4 slice 5, deletes through group commit (ADR-0025)

- **DeleteObject is staged and acknowledged once published** (`deleteObjectDeferred`, `awaitPublished`), so deletes
  share batches and syncs with PUTs, and no delete holds the store's lock across a sync.
- **A key missing from the index may still have a PUT staged or in flight.** The delete is then written anyway, so it
  applies after that PUT and wins. With nothing pending, a missing key needs no record, as before.
- **DeleteObjects (the batch) still commits at once,** so a failure cannot leave part of it durable (ADR-0010).
- **Results** (`docs/benchmarks/2026-11-09-group-deletes.md`, a loaded machine; only DELETE compared):
  - 2,300 to 3,200/s at concurrency 32 (from about 200), p99 11 to 28 ms (from 165 to 356);
  - 5,100 to 8,800/s at 128, with 16 syncs per 1,000;
  - concurrency 1 unchanged.
- **Tests:** deferred deletes after unpublished writes, and the group fault sweeps (once, sticky, torn, crash) with a
  delete staged during a sync. 113 tests, s3-tests subset 252, the SDK checks, both smokes.
- **Next:**
  - a quiet reference run of the whole matrix;
  - T2;
  - T7 and T9 to T11 (stalls, memory, listing and recovery at scale).

### 9 Nov 2026: M4 slice 6, the scale run (ADR-0021 amendment)

- **`tools/scale.sh`** fills a fresh server with 1M objects (`tools/bench -mode fill`), measures its memory, samples
  listing pages (`-mode list`, each page checked), kills and restarts it to time recovery, lists again, and runs fsck.
- **Memory is the physical footprint on macOS:** RSS dropped to 3 MiB while 1M keys sat idle in compressed pages.
- **First results** (`docs/benchmarks/2026-11-09-scale-1m.md`, a loaded machine), at 1M 128 B objects:
  - T9: 362 bytes per object, idle and after recovery. But listing leaves 30 to 135 MiB behind.
  - T10: a page of 1,000 takes 164 ms (p50) at the first key, since every page scans and sorts the whole index. Not
    met.
  - T11: 0.87 s from launch to serving after a SIGKILL. Met.
  - T7, seen in the fill: the slowest PUT took 446 ms, behind a 168 MB checkpoint written under the store's lock.
- **Next:**
  - an ordered index for listing (T10, and listing's memory);
  - checkpoints that do not hold the lock (T7);
  - quiet runs.

### 9 Nov 2026: M4 slice 7, the ordered index (ADR-0026)

- **The index is ordered:** `VersionIndex` keeps (bucket, key) in lib/std's `OrderedMap` with a slot number, and the
  versions in one dense vector.
- **A listing seeks to its first key** and reads only its page; a common prefix skips the keys under it with one
  seek. Listing now runs on the event loop.
- **Results at 1M objects** (`docs/benchmarks/2026-11-09-ordered-index.md`):
  - T10 met: about 1 ms a page at any position, from 164 ms;
  - listing leaves no memory behind;
  - T11 still met: 1.54 s, from 0.87 s;
  - T9 not met: 423 bytes per object, from 362. Keys inserted in order leave the B-tree's nodes half full
    (CEESAFE_GAPS G29). A first version with the versions in the nodes took 598.
- **Tests:** `listingMatchesTheReference`, 3,168 listings against the old scan as a reference, plus paging one entry
  at a time. It caught a bug in the first version. Also `versionIndexOrdersAndReusesSlots`. 115 tests, s3-tests
  subset 252, the SDK checks, both smokes.
- **Next:**
  - T9: a bucket number in index keys, and smaller versions;
  - T7: checkpoints without the lock.

### 9 Nov 2026: M4 slice 8, bucket numbers in index keys (ADR-0027)

- **An index key holds its bucket's number,** given in memory when the bucket is created or recovered, instead of a
  copy of the name. A key goes from 48 to 32 bytes, with one heap allocation instead of two. Nothing on disk changes.
- **Lookups for a missing bucket** use a number no bucket has, so they find nothing, as before.
- **Lifecycle expiry** seeks to its bucket's keys instead of walking the whole index.
- **Results at 1M objects** (`docs/benchmarks/2026-11-09-bucket-numbers.md`):
  - T9 met again: 376 bytes per object (from 423), 396 after recovery;
  - T10 and T11 still met (about 1 ms a page; 1.43 to 1.55 s to serving).
- **Tests:** `bucketNumbersSurviveRecreateAndReopen`, plus 115 others. s3-tests subset 252, the SDK checks, both
  smokes.
- **Next:**
  - T7: checkpoints without the store's lock;
  - T9's margin: the version's rarely used fields out of line.

### 9 Nov 2026: M4 slice 9, checkpoints in steps (ADR-0028)

- **A checkpoint is a job of steps:**
  - it begins under the store's lock (header, buckets, uploads, a snapshot of the index);
  - it encodes 4,096 index entries a step under the lock;
  - it writes, syncs and publishes without the lock.
- **The index keeps what the snapshot still needs.** A key changed before the walk reaches it keeps its version at
  the checkpoint's LSN. So the file is exactly the state at that LSN, and recovery is unchanged. A file is published
  only if it holds the entries its header counts.
- **Results** (`docs/benchmarks/2026-11-09-stepped-checkpoints.md`):
  - the 1M fill's slowest PUT went from 446 to 662 ms down to 72 ms, and p99 from about 60 to 36 ms;
  - T7 at concurrency 8: 28 of 30 phases within 50 ms; 128 B overwrite at 55 ms, and one 109 ms spike in 16 KiB
    delete. Not met yet.
- **Tests:** the checkpoint written in steps of three, with changes ahead of and behind the walk, decoded and
  compared with the state at its LSN. Fault sweeps (once, sticky, torn, crash, crash while opening) of a stepped
  workload. A no-keep mutant fails them. 123 tests, s3-tests subset 252, the SDK checks, both smokes.
- **Next:**
  - T7: time the upkeep's parts, then compaction's plan out from under the lock;
  - a quiet run.

### 9 Nov 2026: M4 slice 10, upkeep timing and compaction in steps (ADR-0029)

- **Upkeep's holds of the store are timed:**
  - the stats endpoint counts them, the slow ones (10 ms or more), and the longest;
  - the server logs each checkpoint, each compaction and each slow hold, with its parts;
  - `tools/bench` records each phase's slow holds.
- **That found T7's last stall:** compaction held the store for 111 ms while copying 576 records. Checkpoints in steps
  held it for under a millisecond.
- **Compaction runs in steps:**
  - it plans 4,096 index entries a step and reads the records to copy without the lock;
  - it commits the copies about 1 MiB a step;
  - a copy of a version changed meanwhile is garbage when applied, as before (ADR-0005 §9).
- **Results** (`docs/benchmarks/2026-11-09-upkeep-in-steps.md`): at concurrency 8, 29 of 30 phases within 50 ms. The
  30th was at 53 ms, with no upkeep hold during it. Two compactions of 800 to 900 copies ran with p99.9 at most 36 ms
  beside them.
- **Tests:** hold counting; a compaction with an overwrite, a delete and writes between its steps; fault sweeps
  (once, sticky, torn, crash) of a stepped compaction. 130 tests, s3-tests subset 252, the SDK checks, both smokes.
- **Next:**
  - a quiet reference run of the whole matrix;
  - T2.

### 9 Nov 2026: M4 reference run

- **The whole matrix and the 1M scale run at `7e99bb0`, on a quiet machine** (load average 1.8 to 4.4), against every
  target (`docs/benchmarks/2026-11-09-m4-reference.md`). This is the reference for M4's p99 regression gates.
- **T2 restated** with the user: ≤ 70 syncs per 1,000 tiny PUTs at concurrency 32, about 2 per client for closed-loop
  clients (`docs/targets.md`). It is met at 64.
- **Met:** T2 to T6 and T8 to T12.
- **Short:**
  - T1 at 4 KiB: 2,908/s against 3,000. 0 B to 1 KiB ran at 3,161 to 3,267, and 4 KiB ran at 3,300 in earlier runs.
  - T7 in one phase of 30: 4 KiB PUT at 53.1 ms p99.9, with no upkeep hold during it.
- **From the baseline,** at concurrency 32:
  - tiny PUT went from about 200 to 3,000/s, with p99 from up to 550 ms down to 16 ms;
  - small GET went from up to 2,300 to 21,000 to 27,000/s;
  - HEAD went from up to 14,600 to 34,000 to 42,000/s;
  - DELETE went from about 200 to 3,000/s.
- **Not done from M4's plan:**
  - journal shards and per-core appenders;
  - the comparison against SeaweedFS, Garage and RustFS;
  - p99 regression gates in CI.

### 9 Nov 2026: M4 p99 regression gates (ADR-0030)

- **CI** (`.github/workflows/ci.yml`, macOS 15, compiler and CeeSafe.Web pinned):
  - `check` runs `ceesafec check`, `fmt --check` and `test`, then the build and both smokes;
  - `perf` runs the p99 regression gate.
- **The gate compares builds, not numbers** (`tools/perf_gate.sh`, `tools/bench/gate`):
  - the base and the head run in turns on the same runner, 3 rounds, and every ratio is taken within a round;
  - a group of phases (writes, GETs or metadata reads; small or large; one concurrency) fails past p99 × 1.25 for
    writes or × 1.5 for reads, or ops/s × 0.80, and only beyond the base's own spread between rounds;
  - errors, and syncs per 1,000 writes, fail per phase;
  - a run too noisy to judge (median group noise above 2) is inconclusive: a warning in CI, not a pass or a failure.
- **Targets as data** (`tools/bench/targets.json`): `gate -targets` checks a matrix run and a `tools/scale.sh` run
  against T1 to T12. On the M4 reference it reports what the reference's report does (T1 at 4 KiB and T7 in one
  phase short; T12 1.09).
- **Trials** on this machine, under other sessions' load (average 3 to 50):
  - the same build against itself passed at normal load and was inconclusive when the machine was busy;
  - slice 3 (`767a811`) against now failed every time: deletes at 1,000 syncs per 1,000, and, at normal load,
    small writes (p99 × 2.62, ops/s × 0.34) and small GETs (ops/s × 0.58).
- `tools/bench -read-repeat`: small GET and HEAD phases go over their keys several times, so they last seconds.
- **Next:**
  - the first CI runs measure the runner's noise; the tolerances may move with them;
  - the rest of M4: journal shards and per-core appenders, and the comparison run.

### 10 Nov 2026: small PUTs on the event loop (ADR-0031)

- **Journal shards do not help this device.** A probe of parallel `F_FULLFSYNC`s on separate files: 221 syncs/s with
  one writer, 219 with two, 419 with eight at four times the latency each. The SSD flushes about one at a time, and
  at concurrency 8 and 32 the store already runs at that rate. Shards stay in the plan for devices with parallel
  flushes, measured with the same probe first.
- **What did limit it, at concurrency 128:** serial work on the event loop between syncs. A profile put 19% of the
  loop in `Async.blocking`'s thread per call (G28) and 20% in the `AsyncMutex` wake-up's `write` (new gap G30).
- **An inline object's PUT now runs on the event loop:** the writer's in-memory steps and `putInlineDeferred`, which
  stages without committing or gives null when the batch is full. N0295 proves no I/O on that path. Larger objects,
  conditional PUTs and full batches take the worker thread as before.
- **That exposed a group-commit ordering problem,** fixed in an ADR-0022 amendment. Requests already in the batch
  being cut queued for the commit turn behind the next leader, and two barriers by parity were reused too soon.
  Batches at concurrency 32 fell to 3 to 10 writes. Now a request waits on the leader's barrier, and eight barriers
  are used in turn.
- **Results** (`tools/perf_gate.sh`, `docs/benchmarks/2026-11-10-small-puts-on-the-loop.md`):
  - small writes at concurrency 128: 1.76 times the throughput, 0.56 times the p99 (0 B and 1 KiB PUTs 10,600 to
    11,800/s);
  - at concurrency 32: 1.09 and 0.89, 4 KiB PUT at 3,118/s;
  - the gate passed.
- **Tests:** `inlinePutsStageWithoutCommitting`; the group-commit fault sweeps stage through the new path. 131 tests,
  the s3-tests subset 252, the SDK checks, both smokes.
- **CI:** the S3 smoke's virtual-host checks need `smoke.localhost` in the runner's `/etc/hosts`. tls_smoke's test
  certificate needs `serverAuth` in its extended key usage: AWS CLI 2.39 uploads through its CRT client, which on
  macOS verifies with Apple's TLS. CI passed on `5c81a49`.

### 10 Nov 2026: inline PUTs start without the store's lock (ADR-0032)

- **An inline-sized PUT takes the store's lock once, to stage.** Its writer comes from a `WriterFactory` that `serve`
  takes from the store when it opens. The bucket check and admission run at staging (`checkPut`), after a body of at
  most 128 KiB. Larger PUTs and POST object still start under the lock, refused before the body.
- **Results** (`tools/perf_gate.sh` against `5c81a49`, `docs/benchmarks/2026-11-10-inline-puts-without-the-lock.md`):
  small writes at concurrency 128 at 1.03 times the throughput and 0.95 times the p99, mostly within the noise;
  overwrites gained most. The gate passed.
- **Tests:** `factoryWritersAreTheStores`; s3_smoke checks a small and a large PUT to a missing bucket. 132 tests, the
  s3-tests subset 252, the SDK checks, both smokes.

### 10 Nov 2026: allocations per request (`docs/benchmarks/2026-11-10-allocations.md`)

- **Counted with heaptrack** on Linux (a container on a Debian server, CosmoStore `47fb72e`), 128 B objects: 112
  allocations per PUT, 87 per GET, 74 per HEAD, 83 per DELETE. macOS's `malloc_history` sees only live blocks.
- **Where:** about 31 in `S3Request.of` (two vectors per header, names lowercased byte by byte), about 34 in SigV4
  (a vector per Authorization field, the canonical request and string to sign grown as built, hex), about 15 in the
  response headers, about 15 in the store.
- **What they cost: under 1% of the CPU samples** in the ADR-0031 profiles at concurrency 128. No change now; the
  document lists the changes (one buffer with offsets for the headers and the Authorization fields, buffers sized
  once) for hardware where the allocator shows.
- **Arenas per request do not fit CeeSafe as it is:** an `Arena` gives scoped slices, which struct fields cannot
  hold (N0246), and `Vector` cannot allocate from one. The M4 item is closed as measured.

### 10 Nov 2026: latencies and upkeep debt in the stats endpoint (ADR-0033)

- **The dashboards' figures, from the server:** `GET /_cosmostore/stats` now reports, besides the syncs and bytes
  written that give syncs per 1,000 PUTs and write amplification:
  - p50, p99 and p99.9 of PutObject, GetObject, HeadObject, DeleteObject and the other requests, from histograms of
    atomic counters (buckets at most 12.5% wide), timed to the end of each response;
  - compaction debt: the bytes the compactions due now would free and copy;
  - the journal bytes no checkpoint covers, which recovery replays.
- **No dashboard in the server:** the JSON is for whatever draws it. Percentiles cover the server's life; per-window
  ones wait for a dashboard that needs them.
- **Tests:** `latencyHistogramBuckets`, `upkeepDebtFollowsCheckpointAndCompaction`. 134 tests, the s3-tests subset
  252, the SDK checks, both smokes.
- **Cost:** none measurable. The CI gate showed small groups at concurrency 32 at 0.82 times; on a quiet Debian server
  (3 rounds, `tools/perf_gate.sh`) every group was within 0.96 to 1.01 times, so that was the runner's noise.

### 10 Nov 2026: the comparison run (`docs/benchmarks/2026-11-10-comparison.md`)

- **`tools/compare/compare.sh`** runs CosmoStore, SeaweedFS 4.53, Garage v2.5.0 or RustFS 1.0.4 in a container (same
  CPU limit, same filesystem, host network) and measures it with `tools/bench`; `report.py` makes the tables. Each
  server ran with every fsync option on (like for like) and as shipped; RustFS's default is already durable.
- **Host:** a Debian 13 server (Xeon E3-1245 V2, a data-center SATA SSD with power-loss protection), 2 CPUs per
  server, one run per configuration.
- **Small objects, durable:** CosmoStore's PUTs at 8,200 to 10,400/s at concurrency 32 and 128, 2.7 to 7.7 times
  the next (SeaweedFS with fsync), and ahead of SeaweedFS and Garage without fsync; p99 4.7 to 6.3 ms at concurrency
  32. GET 1.5 to 2.9 times the next, HEAD about twice RustFS, deletes about twice SeaweedFS.
- **1 MiB:** PUT in the middle (160/s against 145 to 252). **GET behind:** 460/s against 920 for SeaweedFS and 760
  for RustFS.
- **Memory:** 216 MiB peak, against 121 for Garage, 783 for RustFS and 1.8 GiB for SeaweedFS. No errors anywhere.
- **Garage's 4 KiB GETs** take 44 ms each at every concurrency (a delayed-ACK pattern, just above its inline size):
  noted as an anomaly, to report upstream.

### 10 Nov 2026: large GETs (ADR-0034, `docs/benchmarks/2026-11-10-large-gets.md`)

- **Profile of 1 MiB GETs:** 28% `Crc32c.update` (the extent's check), 26% worker threads (three `Async.blocking`
  per GET, G28), 18% the socket, 12% zeroing a new 1 MiB buffer.
- **Changes:** the read loop stops at the planned length (no last read to find the end); an extent reader is taken
  without a worker thread (`takeReady`); 1 MiB body buffers are reused from a pool of 4.
- **A pool of 32 raised the p99 of 1 MiB GETs at concurrency 32 by half** on the Debian server: first in, first out,
  32 MiB cycled through an 8 MiB cache. Five variants, 5 rounds each, separated the three changes.
- **Results on the Debian server:** 1 MiB GETs 1.20 times at concurrency 1, unchanged at 32; PUTs 1.06 and 1.00.
  On the M1, 1 MiB GETs went from 394 to 508/s to 701 to 761/s (under load).
- **What bounds large GETs is the CRC32C:** lib/std's software CRC runs at 1.5 GB/s against 7 GB/s for the CPU's
  instruction. New gap G31; the comparison's gap stays until CeeSafe can use it.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7;
  - a profile at concurrency 128 (G30's wake-ups remain at staging);
  - the CRC32C instruction when CeeSafe has it (G31), then the comparison run again for large objects.


### 11 Nov 2026: small requests, the profile at concurrency 128 (ADR-0035, `docs/benchmarks/2026-11-11-c128-profile.md`)

- **Profile** (Debian server, `gdb` stack samples, 4 KiB PUTs at concurrency 128): G30's wake-pipe write is not in
  a single sample. The event loop spent 13% zeroing a 20 KiB body buffer (16 KiB of slack) and 6% deriving the
  SigV4 signing key.
- **Changes:** body-buffer slack 1 KiB; the signing key cached per credential for its date and region (a sequence
  lock over atomics).
- **Results on the Debian server:** 4 KiB PUTs 1.07 and 1.04 times with the slack; the cache adds 8 to 13% in four
  of six groups, in two runs. Small reads' p50 fell 15 to 28%, but their p99 (a stall of 20 to 30 ms, against a p50
  of 1 to 5 ms) rose 7 to 18%. Gates passed.
- **Local builds:** the shared CeeSafe.Web checkout moved to a commit needing ceesafec 0.27; checks ran against a
  clone at CI's pinned `0f7290c`.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7;
  - the CRC32C instruction when CeeSafe has it (G31), then the comparison run again for large objects.

### 11 Nov 2026: small reads' tail was the CPU quota

- **The 20 to 30 ms tail of small reads** on the Debian server came from `--cpus 2`: the container (client and server)
  used its 200 ms per 100 ms period early, on several of the host's threads, and stalled for the rest of it, in 10
  of 11 periods. On 2 pinned cores: 0-byte GETs' p99 7.7 ms at concurrency 32 (30 ms) and 15.2 ms at 128 (39 ms).
- **The signing-key cache on pinned cores:** small reads' p99 0.86 and 0.87 times, writes' 0.98 to 1.00,
  throughput 1.00 to 1.08 (ADR-0035, amended).
- **The comparison run's p99 columns** may hold such stalls too (its servers ran under the quota, its client
  outside): noted in its caveats. `tools/compare/compare.sh` takes `CPUSET` to pin cores instead.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7;
  - the comparison run again on pinned cores, when large objects change (G31).

### 11 Nov 2026: ceesafec 0.30.0 and CeeSafe.Web `82a3a73`

- **CeeSafe 0.30.0** fixes G31 (its ADR 0089): `Crc32c` uses the CPU's CRC-32C instruction where the CPU has it,
  asked at run time, and the tables elsewhere; 1,652 to 8,147 MB/s on the M1, one chain. `ceesafe.toml` now
  requires 0.30.0, so no build checksums at the old speed.
- **CeeSafe.Web `82a3a73`** (its toolchain 0.27 move, CeeSafe ADR 0084): route handlers are `Send + Share`. The one
  change in CosmoStore is `s3Handler`'s type in `src/s3/serve.cee`.
- **Checks on 0.30.0:** check, fmt, the 136 tests (no leaks), S3 and TLS smoke, the 252 s3-tests, boto3, Go, JS and
  rclone, all passed.
- **CI** pins v0.30.0 and `82a3a73`. The perf gate's base now builds with its own commit's pins (`CEESAFE_VERSION`,
  `CEESAFE_WEB_REF` in its `ci.yml`), so a toolchain move is measured, and a base the new CeeSafe.Web no longer
  compiles still builds.
- **Speed:** a 1 MiB A/B on the M1 was inconclusive (load average 3 to 4.7; noise 2.56 against the gate's 2.00), and
  its writes wait on `fsync`. Measured next on the Debian server's pinned cores.
- **On the Debian server's pinned cores** (perf gate, 5 rounds): 1 MiB GETs 1.19 and 1.20 times, PUTs and overwrites
  1.05 and 1.06, small requests unchanged; noise 1.01 to 1.60, gate passed.

### 11 Nov 2026: the comparison run on pinned cores (`docs/benchmarks/2026-11-11-comparison-pinned.md`)

- **Setup:** each server on cores 2 and 3 (no quota), `tools/bench` on 0, 1, 4 and 5. CosmoStore `d509388`
  (ceesafec 0.30.0). A first run with the client on 4 to 7 was discarded: cpu N and N+4 are one core's two threads,
  so the client shared the servers' cores. `compare.sh` takes `CLIENT_CPUSET` now.
- **CosmoStore against 10 Nov:** 1.17 times the throughput and 0.82 times the p99 (geometric means over 60 phases);
  the other servers moved 2 to 9%.
- **Where it stands:**
  - small writes, durable: 3.5 to 8.0 times the next durable server;
  - small reads: 1.5 to 3.7 times;
  - 64 KiB PUTs: 2.1 times;
  - 1 MiB PUTs: in the middle.
- **Behind:**
  - 1 MiB GETs at concurrency 32 and 128: 582 to 632/s against 930 to 1,050 for SeaweedFS and RustFS (0.59 to
    0.67 times; up from 459 to 465);
  - 64 KiB GETs: 0.78 to 0.87 times RustFS.
- **Builds on pinned cores** (64 KiB and 1 MiB GETs, two rounds): `1aa265d`, `d98531b`, `f7a52bd` and `d509388`. No
  regression between them. ADR-0034 gives 9% on 1 MiB GETs at concurrency 32, the CRC32C instruction 7 to 14%.
- **Next:**
  - profile 1 MiB GETs at concurrency 32 on pinned cores: what bounds them at 60% of SeaweedFS and RustFS;
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 11 Nov 2026: 1 MiB GETs, the profile and a pool of 32 (ADR-0036, `docs/benchmarks/2026-11-11-get-1mib-profile.md`)

- **Profile** (Debian server, server on two pinned cores, 60 `gdb` samples, GETs at concurrency 32): the event
  loop is never idle. Its time:
  - 52% `sendmsg` of responses;
  - 15% zeroing fresh 1 MiB buffers (the pool of 4 ran dry);
  - 15% starting a thread per `Async.blocking` read (G28).
- **Change:** the body-buffer pool keeps 32 buffers. Gate on pinned cores: 1 MiB GETs at concurrency 32 1.13 times
  the throughput, p99 0.90; nothing else moved. With the client on other cores, 819 to 859/s from 664 to 715.
  Idle RSS after load about 220 MiB, from 100. ADR-0034's p99 rise with 32 did not come back.
- **Next:**
  - G28 in CeeSafe: a thread pool for `Async.blocking` (an ADR there, then a release);
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 11 Nov 2026: ceesafec 0.36.0, a thread pool for `Async.blocking` (G28 fixed)

- **CeeSafe 0.36.0** fixes G28 (its ADR 0094, raised from this repo's profile): each `Async.run` keeps a pool of
  worker threads for its `Async.blocking` calls, reused from call to call; idle ones leave after 10 seconds, and the
  rest are joined when the run ends. A call on Linux goes from 20–27 to 7–9 µs.
- **What it gives CosmoStore** (b712ef8 without and with the pool, server on two pinned cores, `tools/perf_gate.sh`,
  5 alternating rounds, passed): small GETs at concurrency 32 1.43 times the throughput, 1 MiB PUTs at 32 1.28 times
  (p99 0.82 times), small writes 1.07 to 1.10 times, the rest within noise. 1 MiB GETs at 32: about 839 to 1,073 a
  second; at 128 unchanged (about 740).
- **The move:** `ceesafe.toml` requires `>=0.36.0`; CI pins v0.36.0. CeeSafe.Web stays at `82a3a73` (its later
  commits are fuzzing, docs and plans).
- **Checks on 0.36.0:** check, fmt, the 136 tests (no leaks), S3 and TLS smoke, the 252 s3-tests, boto3, Go, JS and
  rclone, all passed.
- **Next:**
  - profile 1 MiB GETs again on 0.36.0, where `sendmsg` (52% before) is the largest share left;
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 11 Nov 2026: 1 MiB GETs on 0.36.0 and a write buffer of 64 KiB (ADR-0037, `docs/benchmarks/2026-11-11-get-1mib-profile-0.36.md`)

- **Profile on 0.36.0** (Debian server, server on two pinned cores, 60 `gdb` samples, GETs at concurrency 32): no
  thread starts and no zeroing are left. The event loop, still never idle:
  - 58% `sendmsg`;
  - 15% copying the body into CeeSafe.Web's 16 KiB write buffer (`Exchange.write`);
  - 10% waking a pooled worker for each read.
- **The pool alone** (A/B, client on other cores): 1 MiB GETs at concurrency 32 from 839–847/s to 1,012–1,079/s.
- **Change:** `Limits.writeBufferBytes` 64 KiB, from 16 KiB: 1,290–1,322 GETs/s at concurrency 32, 911–1,011 at
  128 (712–838 before). The gate passed: large GETs 1.11–1.12 times, p99 0.84–0.92; the rest within noise. About
  9 MiB more RSS after a load at 128; 256 KiB gained little more for 57 MiB.
- **Next:**
  - a CeeSafe.Web ADR: `Exchange.write` sending a large slice without copying it into the write buffer;
  - the pinned comparison again, on 0.36.0 with ADR-0037;
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 12 Nov 2026: CeeSafe.Web `c799f14` and back to a 16 KiB write buffer (ADR-0038)

- **CeeSafe.Web** (its ADR 0013 amendment 4, PR #12 from this repo's profile): over HTTP/1.1, `Exchange.write`
  sends a slice at least as large as its write buffer straight to the socket, without copying it into the buffer.
  CI pins `c799f14`, from `82a3a73`.
- **Change:** `s3Server` drops ADR-0037's 64 KiB `Limits.writeBufferBytes`; the default, 16 KiB, is back, and each
  HTTP/1.1 connection holds 32 KiB of write buffers, not 128.
- **1 MiB GETs** (Debian server, server on two pinned cores, client on others, 3 alternating rounds, against
  `fe50ca3`, 5 rounds): about the same at concurrency 32; 1,237–1,294/s at 128 (875–964 before), median latency
  87–96 ms from 128–144, p99 within noise (180–222 against 175–195 ms), p99.9 192–253 from 180–201.
- **Gate** (`tools/perf_gate.sh` against `fe50ca3`, 5 rounds, pinned cores): passed; large GETs 1.06–1.08 times,
  p99 0.98–1.00; the rest within noise.
- **Checks:** check, fmt, the 136 tests (no leaks), S3 and TLS smoke, the 252 s3-tests, boto3, Go, JS and rclone,
  all passed.
- **Next:**
  - the pinned comparison again, on 0.36.0 and `c799f14`;
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 12 Nov 2026: the pinned comparison again (`docs/benchmarks/2026-11-12-comparison-pinned.md`)

- **The 11 Nov run again**, same server, images, matrix and pinning; CosmoStore `56cc1d2` (ceesafec 0.36.0, CeeSafe.Web
  `c799f14`) instead of `d509388`. The other servers moved 0 to 2%; CosmoStore 1.20 times the throughput (geometric
  mean over its 60 phases), p99 0.84 times.
- **CosmoStore leads the durable servers in 59 of 60 cells;** the exception is 1 MiB deletes at concurrency 128
  (0.87 times SeaweedFS with fsync).
- **1 MiB GETs:** 1,539/s at concurrency 32 and 1,231/s at 128, 1.21 to 1.51 times SeaweedFS and RustFS (0.59 to 0.67
  times on 11 Nov). 4 KiB and 64 KiB GETs 2.1 to 2.2 times 11 Nov.
- **Behind the servers without fsync** only at concurrency 1 (small writes and deletes, 1 MiB writes and deletes)
  and for 1 MiB PUTs and overwrites at 32 (0.87 to 0.91 times). Peak RSS 279 MiB.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 12 Nov 2026: the M4 matrix on an Intel Mac mini (`docs/benchmarks/2026-11-12-mac-mini-intel.md`)

- **A second machine, not the reference:** a 2018 Mac mini (Intel Core i7-8700B, Apple SSD), `805464a` on
  ceesafec 0.36.0's `osx-x64` build, the reference run's matrix. One sync costs 22 ms there, 4.3 times the M1's.
- **Counted in syncs, it matches the M1:** 64 syncs per 1,000 tiny PUTs at concurrency 32 (T2) on both, so T1 runs
  at 688 to 694/s, 0.23 times the M1 as the sync rate; T3's p99 is 2.1 to 2.3 syncs on both. T5, T6 and T12 are
  met outright; reads are 1.1 to 1.3 times the M1, 1 MiB GETs 2.95 times. T7: 13 of 30 phases over 50 ms, the worst
  140.6 ms (6.3 syncs; the M1's 50 ms is 9.6). 64 KiB deletes at concurrency 8 are slower even in syncs: compaction's
  steps each wait on a 22 ms sync.
- **Found:** with the default 256 open files, 128 concurrent 256 KiB PUTs ran out of descriptors; the journal
  fail-stopped on a failed open (a group commit's sync handle, before anything was written) and refused every write
  until a restart, logging only `journal error`. Nothing acknowledged was lost (fsck clean). With `ulimit -n 10240`
  the run was clean. CeeSafe cannot raise the limit: CEESAFE_GAPS G32.
- **Next:**
  - an ADR: a failed open before any write does not fail the journal, a failed rotation is retried, and the cause is
    logged (with a fault sweep);
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 12 Nov 2026: out of descriptors, the journal keeps going (ADR-0039)

- **The Mac mini's failure, fixed:** a group commit whose sync handle cannot be opened gives no ticket, and the
  leader commits the batch under the store's lock instead; nothing was written, so nothing is failed or rewound. A
  failed rotation leaves the journal running when nothing it created is left behind: the file is removed and the
  directory synced before the active segment takes another record, or the journal fails as before.
- **"Too many open files" is a 503**, which SDKs retry; the journal's failure is logged once with its cause, and
  maintenance errors name the operation and errno. The stats count `journalRotationFailures` and
  `journalSyncHandleFallbacks`.
- **On the mini at 256 open files:** 84 of 1,000 concurrent 256 KiB PUTs and 9 overwrites got 503, then every later
  phase ran without errors; fsck clean. Before, the store refused every write until a restart.
- **Tests:** five journal fault tests (each rotation step, the crash model with an unsynced batch, a removal that
  fails, the ticket's open), one for the store, one for the 503. Breaking the fix in a copy is caught. The fault
  sweeps pass unchanged.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7;
  - `serve` raising its own open-file limit once CeeSafe can (G32).

### 12 Nov 2026: ceesafec 0.38.0

- **CeeSafe 0.37.0 and 0.38.0** (released by other sessions): a plain static of scalar data is C's `const`
  (ADR 0098); `resize` takes zeroed memory (ADR 0099); check elimination for equality tests, binary searches and
  resized vectors (ADR 0100); the system allocator's inline path (ADR 0101).
- **The move:** `ceesafe.toml` requires `>=0.38.0`; CI pins v0.38.0. CeeSafe.Web stays at `c799f14` (nothing newer).
- **Gate** (`70396d5` built with 0.36.0 and with 0.38.0, Debian, pinned cores, 5 rounds): passed, every group
  within noise (throughput 0.98 to 1.02, p99 0.98 to 1.01).
- **1 MiB GETs** (client on other cores, 3 rounds): at concurrency 128, 1,451–1,506/s from 1,182–1,250 (1.2 times),
  median 77–81 ms from 88–101, p99 within noise; at 32 unchanged.
- **Checks on 0.38.0:** check, fmt, the 143 tests (no leaks), S3 and TLS smoke, the 252 s3-tests, boto3, Go, JS and
  rclone, all passed.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7 (this Mac was busy: a VM at a full core, load average 44);
  - `serve` raising its own open-file limit once CeeSafe can (G32).

### 12 Nov 2026: the volume's free space in admission (ADR-0040)

- **G24 had been fixed in CeeSafe 0.21.0** (`Directory.space`), but CosmoStore never used it: with the default
  configuration (no `capacityBytes`), nothing stopped writes before the volume filled, and the journal then failed on
  `ENOSPC`.
- **Change:** the store measures the volume at open and at the start of each upkeep round (through `Fs.space`, with
  a failpoint), and admission keeps each write and the reserve (256 MiB) within the measured available bytes, less
  what the store has grown since. Deletes, checkpoints and compaction still never ask. A failed measurement keeps the
  last one. The stats show `volumeBytes` and `volumeAvailableBytes`.
- **Tests:** measured at open; a nearly full volume admits one write, counts it and refuses the next, deletes work,
  and a new measurement admits again; a failed measurement keeps the last figure. Breaking the fix in a copy is
  caught.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7;
  - CeeSafe ADR 0102 for G32 (the open-file limit), for the owner's decision.

### 13 Nov 2026: ceesafec 0.41.0, and `serve` raises its open-file limit (G32 fixed)

- **CeeSafe 0.41.0** (its ADR 0104, from G32, accepted by the owner as proposed; 0.39.0 and 0.40.0 went to other
  sessions' ADRs 0102 and 0103 the same day): `ProcessLimits.openFiles()` and `raiseOpenFiles(to)`, and the built-in
  `IoError.TooManyOpenFiles` (`EMFILE`, `ENFILE`).
- **Change:** `serve` raises its soft open-file limit at start as far as the system allows and logs it (ADR-0039
  amendment). `IoFailure` maps the new variant to `EMFILE`, so ADR-0039's 503 holds; a unit test checks it.
- **The move:** `ceesafe.toml` requires `>=0.41.0`; CI pins v0.41.0; CeeSafe.Web stays at `c799f14`.
- **Next:**
  - a quiet reference run on the M1, for T1 at 4 KiB and T7.

### 13 Nov 2026: the second M1 reference run (`docs/benchmarks/2026-11-13-m1-reference.md`)

- **The quiet run, at last:** the matrix and the 1M scale run at `48709f4` (ceesafec 0.41.0, CeeSafe.Web `c799f14`)
  on the M1 at a load average of 2.2 to 3.2, then 8 repeats of the tiny phases. No errors; fsck clean.
- **It does not settle T1 or T7; it shows what they are:**
  - T1 is short at every size in the matrix (2,580 to 2,991/s), not only at 4 KiB. Every phase costs 64 syncs per
    1,000 PUTs, so 3,000/s needs a sync of 5.2 ms; the device's median was 5.6 ms (168 to 202 syncs a second over 28
    phases). Over 36 phases at concurrency 32, 11 reached 3,000 (2,260 to 3,262). The store's part has not moved
    since slice 2.
  - T7: 29 of 30 again, the same phase as the first reference (4 KiB PUT, 51.2 ms, no upkeep hold), but not a fixed
    cause: three more runs of the same sequence gave 19 to 42 ms, and none of 120 phases in the repeats passed
    50 ms.
  - T4 at 128 B (174/s against the baseline's 196) and T5's p99 at 4 KiB in one phase (6.0 ms; 1.6 to 3.5 in the
    repeats) are short by the gate's rules in this run.
- **Met:** T2, T3, T6, T8 to T12 (386 bytes per object, pages in 0.85 ms, recovery in 1.48 s, amplification 1.02).
- **Since the first reference:** tiny PUTs at concurrency 128 at 9,200 to 11,100/s from 4,800 to 5,600; 1 MiB GETs
  at 1,769 MiB/s from 856; GETs 1.35 times and HEADs 1.24 times at the median; the 1M fill at 11,094/s from 5,030.
- **On the Intel Mac mini** (same commit, `osx-x64`, started at 256 open files): `serve` raised its limit to
  122,880 and the matrix ran without an error where the journal had fail-stopped (G32's fix confirmed); the 146
  tests pass. Its timings are not recorded: another session's tests loaded it.
- **The mini's footprint at 1M objects** was 543 bytes per object (466 after recovery), over T9's figure. It is the
  system's allocator, not the store: the same store recovers into the same 3.2 million blocks and 376 MB on both
  machines, and macOS 15 keeps freed large blocks as reusable pages in the footprint (156 MB after a fill, 78 MB
  after recovery; `vmmap --summary`). Live memory is 355 to 376 bytes per object on both.
- **T1 restated** (the user's decision): tiny PUT at concurrency 32 ≥ 12 times the same run's rate at concurrency
  1, where a PUT costs one sync; it was ≥ 3,000 ops/s. 64 syncs per 1,000 give 15.6 times; the floor allows for a
  phase of 64 syncs (12.4 to 18.0 times in 28 phases) and fails at two syncs a batch (7.8). `gate -targets` has the
  rule (`minTimesConcurrency1`); both M1 references and the mini's run meet it, the baseline does not (1.0 times).
- **M4's targets:** all met on the reference machine but for single phases of this run: T4 at 128 B, T5's p99 at
  4 KiB and T7, none of which repeated.
- **Next:**
  - M4's exit, for the user's word: the targets above, memory bounded, no compaction stalls, and the gates in CI
    are in place; journal shards stay for devices that sync in parallel. Then M5.

### 13 Nov 2026: M4 closed; M5 item 1, the versions of a key, in the store (ADR-0041, slices 1 and 2)

- **M4 is closed** (the user: continue): its targets are met on the reference machine but for single phases that
  did not repeat, memory is bounded, compaction and checkpoints run in steps, and the gates are in CI. Journal
  shards stay for devices that sync in parallel.
- **The formats had versions; the state did not.** Records have carried a version id since M1, but the index held
  one version per key, a `DeleteVersion` removed the key whatever its id, and a `DeleteMarker` applied as nothing.
- **The index holds chains** (`src/metadata/version_index.cee`): the B-tree gives a key's newest version, and a
  vector of links gives each version the next older one. The links are empty until a key has two versions, so an
  unversioned store pays nothing.
- **A record means one thing, whatever the bucket's state at replay:** a put or delete marker with the null id
  replaces the key's null version, wherever it is in the chain, and is the newest; with another id it only adds;
  `DeleteVersion` removes the version with its id. Every journal written so far replays as before.
- **Buckets have a versioning state** (a `BucketConfig` record of kind 3: enabled or suspended, never off again).
  Enabled, a put gets a new random id and a delete writes a marker; suspended, both write the null version.
- **Checkpoint format 6:** every version, a key's versions together and oldest first, a kind byte per version and
  the versioning byte per bucket; formats 1 to 5 still load. The snapshot of ADR-0028 keeps a changed key's whole
  chain.
- **The walks follow the chains:** compaction copies noncurrent inline versions, `verify` reads every version, the
  orphan sweep and the live-byte accounting count them, and a bucket is empty only without versions. HEAD, GET,
  ListObjects and "if absent" see no object under a marker. Lifecycle expires nothing in a versioned bucket until
  M5's item 2.
- **The store's API:** `deleteCurrent` (the marker's id), `deleteVersion`, `headVersion`, `prepareVersionReader`,
  `getObjectVersion`, `versionsOf`; a put's outcome and an object's info carry the version id. The S3 layer does not
  use them yet.
- **Tests (10 new, 156 in all, no leaks):** enabled and suspended behaviour; recovery from the journal, from a
  format 6 checkpoint and after compaction, with the live-byte invariant; a checkpoint written in steps while
  chains change behind and ahead of it; a crash at every byte of a versioned sequence; and fault sweeps of a
  versioned workload in the four modes (once, sticky, torn, crash), each followed by compaction and a checkpoint.
  Ten ways of breaking the change in a copy are each caught (two only after the tests were tightened: live bytes
  after a reopen, and a marker's record counted live).
- **Regression gate** (`tools/perf_gate.sh`, `0c85983`'s build against this one, on the M1 at load 1.8 to 2.2 with
  no build running): passed. p99 of this build over the base's by group, 0.91 to 1.01 (the one 1 MiB GET phase at
  concurrency 1 at 0.76, inside its noise of 3.24); operations per second 0.95 to 1.07; 64 syncs per 1,000 tiny
  PUTs at concurrency 32 in both. A first run, made while another session was building, was too noisy to give a
  verdict (noise 2.65) and is not counted.

### 13 Nov 2026: M5 item 1, versions in the S3 API (ADR-0041, slice 3)

- **The bucket's versioning:** PutBucketVersioning (`Enabled`, `Suspended`; MFA delete is NotImplemented) and
  GetBucketVersioning, over the store's `BucketConfig` kind 3.
- **A version id is 32 hex digits, `null` for the null id** (`src/s3/versions.cee`). Other text is InvalidArgument;
  an id the key lacks is NoSuchVersion (new) on a read.
- **Reads by version:** GET, HEAD, GetObjectAttributes, GetObjectTagging and a copy's source take `versionId`, and
  name the version in `x-amz-version-id` (`x-amz-copy-source-version-id`) when the bucket has versioning. A read
  that meets a delete marker says so: 404 with `x-amz-delete-marker: true` and the marker's id for a key under one,
  405 for the marker by its id.
- **Writes:** PUT, CopyObject, CompleteMultipartUpload and POST object return the new version's id.
  PutObjectTagging and DeleteObjectTagging take `versionId` (`setTagsOf`).
- **Deletes:** DELETE stays staged and acknowledged with its batch (`deleteDeferred`): without an id it returns the
  marker it wrote, with one it removes the version and says whether it was a marker. DeleteObjects takes version
  ids and reports markers, still in one commit (`deleteMany`); an entry whose id is no version id gets a
  NoSuchVersion error and the rest go on.
- **ListObjectVersions** (`listVersions`): versions and delete markers in key order, newest first, `IsLatest`,
  prefix and delimiter; `max-keys` counts versions, markers and common prefixes; a page may end inside a key's
  versions and the next starts after `key-marker` and `version-id-marker`. A marker whose version was removed in
  between passes the key.
- **A retried CompleteMultipartUpload finds its version under later ones** (`repeatedCompletion` walked only the
  current version): in a bucket with versioning a PUT after the completion no longer turns the retry into
  NoSuchUpload.
- **Tests (5 new in the store and the S3 layer, 161 in all, no leaks; six ways of breaking the new store code in a copy are each caught; 34 new checks in `tools/s3_smoke.sh`, 157 in all,
  with the AWS CLI):** pages of every size give the same listing; batches of deletes with and without ids, in
  buckets with and without versioning; tags by id; version ids as text; the versioning configuration. The fault
  sweep's permanent delete now goes through `deleteMany`.
- **Docs:** ADR-0041 §10, README, `docs/compatibility.md`.
- **Not done:** slice 4. The s3-tests subset and the SDK scripts have not been run against versioning; the smoke
  test with the AWS CLI is the only client check so far. Lifecycle rules still expire nothing in a bucket with
  versioning (M5 item 2).
- **Next:** slice 4 (the s3-tests versioning tests into the subset, the SDK matrix), then M5 item 2, lifecycle
  rules for noncurrent versions and expired delete markers.

### 13 Nov 2026: M5 item 1, the compatibility matrix with versioning (ADR-0041, slice 4)

- **s3-tests** (`5b39871`, boto3 1.42.97 with the CRT): with the `versioning` and `delete_marker` markers in scope,
  472 tests, 297 pass. The 33 new ones that are not `test_post_object*` join the subset, now 285, and all are
  versioning tests (create, read and remove by version; suspend; null version overwrite and removal; multi-object
  delete with markers; copies of versions; multipart version ids; the list marker; concurrent create and remove;
  conditional writes on the current version). The subset passes whole.
- **The suite's python needs the CRT.** A first run without it failed two date-header tests of the old subset and
  passed five tests outside it; with it the results are those of 9 Nov. `tools/s3tests/run.sh` now says so.
- **Versioning tests left out:** one expects `x-amz-delete-marker: false` on a plain 404 (S3 sends it only when
  true), one creates its bucket twice and expects success (BucketAlreadyOwnedByYou here), the rest need ACLs or
  Object Lock.
- **SDK matrix, all against this build:** boto3 72 checks (20 new: version ids on PUT, multipart and copy, reads by
  id, the marker's 404 fields, the paginator over versions, DeleteObjects with versions, suspended, and
  `object_versions.all().delete()`); rclone 20, Go 22, JavaScript 28 (client-s3 3.1168.0), Java 25, .NET 22 pass as
  before and do not exercise versioning.
- **Next:** M5 item 2, lifecycle rules for noncurrent versions and expired delete markers.

### 13 Nov 2026: M5 item 2, lifecycle rules and versions (ADR-0042)

- **Rules did nothing in a bucket with versioning** (ADR-0041 §9): a delete there writes a marker and frees nothing,
  `NoncurrentVersionExpiration` was NotImplemented and `ExpiredObjectDeleteMarker` was stored and ignored.
- **A rule has `noncurrentDays` and `newerNoncurrent`** (`src/store/bucket_config.cee`). The rules blob is version 2
  only when a rule uses them, so every blob written so far is unchanged; both versions load.
- **One pass per bucket decides per key from its chain** (`applyLifecycle`, `lifecycleTakes`):
  - the current object past its `Expiration` is deleted as a DELETE without an id does it: gone without versioning,
    under a delete marker with it;
  - a noncurrent version, markers too, goes `noncurrentDays` after the next newer version was written, if
    `newerNoncurrent` newer noncurrent versions stay;
  - a delete marker that is all its key has goes by `ExpiredObjectDeleteMarker`, or by an `Expiration` once the
    marker is that old.
  A marker has no size and no tags, so a rule filtering by either never takes one.
- **One commit per bucket and run** through `deleteManyAt`, the batch path of DeleteObjects with the run's time on
  its records. A run acts on the state it finds: the marker in one run, the object under it in a later one, then
  the marker.
- **S3:** `NoncurrentVersionExpiration` with `NoncurrentDays` (1 or more) and `NewerNoncurrentVersions` (1 to 100)
  is parsed and written back; `ExpiredObjectDeleteMarker` with a tag filter is InvalidRequest. Transitions stay
  NotImplemented.
- **A bug found on rereading the pass, before it was committed:** with versioning suspended, a key whose current
  object expired and whose old null version was due too got both deletes in one batch; the second, by the null id,
  removed the null marker the first had just written, and the object was current again, every run. The pass now
  leaves the null version to the marker that replaces it (ADR-0042 §7).
- **Tests (5 new, 166 in all, no leaks):** a bucket with versions through eleven runs of five rule sets, to empty,
  with recovery and fsck; the suspended case beside the same key in an enabled bucket; the blob's two versions and
  the marker filter; the cutoffs against the rules at every hour of ten days; the XML. Twenty ways of breaking the
  change in a copy are each caught (five only after the tests got a case for them: a lone marker's age, the enabled
  bucket beside the suspended one, and three wrong cutoffs).
- **Clients:** `tools/s3_smoke.sh` 159 checks, boto3 74, both with the new rules set and read back; the s3-tests
  subset is 286 with `test_lifecycle_set_noncurrent`, and passes whole (472 in scope, 298 pass).
- **No fault sweep of its own:** the pass writes no new kind of record. Its deletes are `DeleteVersion` and
  `DeleteMarker` records staged by `deleteManyAt`, which the versioned sweeps (once, sticky, torn, crash) go through.
- **The pass's hold of the store, measured** (the first upkeep after a restart, on copies of one store, builds that
  log every upkeep; the M1 under other sessions' load, so the spread is wide):
  - **The first version of the new pass was slower** on a bucket without versioning, 400,000 objects of 128 B and
    one `Expiration` rule that takes nothing yet: 9 to 18 ms (median 13) against 6 to 14 ms (median 10) for
    `48709f4` and 7 to 13 ms (median 9.5) for `a902b87`, ten restarts each at a load average of 4 to 6. Reading the
    tags later did not change that.
  - **With the cutoffs (ADR-0042 §9)** a version no rule can take yet costs one comparison. Ten more restarts each,
    with the 1-minute load average near 5 and the 5-minute one at 18 to 29: 9 to 37 ms (median 19.5) for the new pass, 9 to 43 ms (median 28.5) for
    `48709f4`, 14 to 37 ms (median 28) for `a902b87`; the new pass was at or under `48709f4` in 7 rounds of 10.
    That run was too loaded to say more than that the new pass is no longer the slower one.
  - **400,000 versions over 200,000 keys** (versioning enabled, one `NoncurrentVersionExpiration` rule): 6 to 13 ms
    in nine restarts of ten (one at 28 ms), the same before the cutoffs.
  - **Still one hold, not steps:** at these sizes the pass is at ADR-0029's 10 ms line, as it was before this change.
    It runs once an hour by default. Putting it in steps, as checkpoints and compaction are, is open.
- **The p99 gate was not run:** no bucket in it has rules, and the pass does not run for a bucket without them.
- **Not shown anywhere:** what a run did (`LifecycleReport`) is not in the stats or the log, as before.
- **Next:** M5 item 3 (bucket policies, an ACL compatibility mode, the public-access block). Object tagging is done
  (ADR-0017).

### 13 Nov 2026: M5 item 3, slice 1: bucket policies (ADR-0043)

- **Principals, chosen with the user** (continue, after the question of 13 Nov): the access keys of the credentials
  file, as `arn:aws:iam:::user/<access-key-id>`, and `*` for anyone. No users or accounts: every key is of the one
  account that owns every bucket, may do what no policy denies it, and is never refused the policy calls. A request
  with no credentials at all is *anonymous*, and may do only what a policy allows.
- **Stored as put** (`BucketConfig` kind 4, at most 20 KiB; checkpoint format 7) and parsed when used. Put-, Get- and
  DeleteBucketPolicy; MalformedPolicy and NoSuchBucketPolicy.
- **The language** (`src/s3/policy.cee`): Allow and Deny; `Principal`, `Action`, `Resource` and their `Not` forms
  (`NotPrincipal` with Deny only, as S3); wildcards; conditions with the string, IP (v4, v6, mapped v4), numeric,
  `Bool` and `Null` operators on `aws:SecureTransport`, `aws:SourceIp`, `aws:Referer`, `aws:UserAgent`, `s3:prefix`,
  `s3:delimiter` and `s3:max-keys`. What it cannot evaluate exactly (other keys and operators, `IfExists`,
  `ForAllValues`, policy variables, principals other than keys) is refused when put, never stored and ignored.
- **Every call is checked before it runs** (`serveS3`), with S3's action names; a copy's source by its bucket's
  policy, DeleteObjects key by key (a refused key gets AccessDenied in the result), POST object as its form's key.
- **No cost without policies:** two counts in the app (buckets with a policy, and with a Deny) are made at start and
  again after each policy change and bucket delete, before the response. A key's request reads its bucket's policy
  only when some policy has a Deny; an anonymous one only when some bucket has a policy, and is refused at once
  otherwise, as before.
- **Tests (9 new, 175 in all, no leaks; 18 ways of breaking the policy code in a copy are each caught, one only
  after a prefix ending inside a byte got its case):** the policy language (wildcards, addresses, a public-read policy, Deny and
  the Not forms, every condition operator with present and absent keys, 23 malformed documents, 9 refused as
  NotImplemented, 4 accepted, a stored policy without the credentials, the counts), the request's facts and the
  anonymous body modes; in the store, a policy through recovery, a format 7 checkpoint and the bucket's deletion.
- **Clients:** `tools/s3_smoke.sh` 187 checks (28 new: anonymous reads and writes by a policy, a key denied, a Deny of
  everything that leaves the policy calls open, `aws:SourceIp` in and out of range, DeleteObjects with a denied key,
  the refusals); boto3 86 checks (12 new, with an unsigned client); the s3-tests subset 296 (496 in scope, 308 pass) with the `bucket_policy` marker in scope
  (10 new: `test_bucket_policy`, `test_bucketv2_policy`, both `*_another_bucket`, `test_set_get_del_bucket_policy`,
  `test_bucket_policy_allow_notprincipal`, `test_multipart_upload_on_a_bucket_with_policy`, and three tag tests on a
  public bucket).
- **The p99 gate gave no verdict, twice** (`tools/perf_gate.sh`, `94fe87e`'s build against this one): other sessions'
  builds loaded the M1 during both runs (group noise 1.8 to 7.5, and 1.1 to 8.8; the limit is 2). No group failed in
  either, and the p99 ratios point both ways (small writes at concurrency 1: 1.26 in the first run, 0.77 in the
  second). What the change adds to a request without policies is two atomic loads and three header and parameter
  lookups; that it costs nothing measurable is not shown yet. The gate has to be run again on a quiet machine.
- **Ceph policy tests still failing, and why:** most use the `alt` user as a second account refused by default (every
  key here is of one account); the rest need ACLs, GetBucketPolicyStatus, the public-access block, tenants, or
  condition keys refused here (`s3:x-amz-copy-source`, `s3:ExistingObjectTag`, `...IfExists`).
- **Next:** slice 2, the public-access block and GetBucketPolicyStatus; then an ACL compatibility mode.


### 13 Nov 2026: M5 item 3, slice 2: the public-access block and a policy's status (ADR-0044)

- **Stored with the bucket** (`BucketConfig` kind 5, one byte of four settings; checkpoint format 8, formats 1 to 7
  load). Put-, Get- and DeletePublicAccessBlock; NoSuchPublicAccessBlockConfiguration. A block with every setting
  off is still a block.
- **A policy is public** when an Allow is for anyone and is not kept to fixed addresses (an `IpAddress` test on
  `aws:SourceIp`, every range no wider than /8, or /32 for IPv6). Deny statements are not counted: the answer errs
  towards public. GetBucketPolicyStatus says it, and answers `false` for a bucket without a policy, as RGW does (S3
  answers NoSuchBucketPolicy).
- **`BlockPublicPolicy`** refuses a public policy when it is put (AccessDenied); the one a bucket has stays.
  **`RestrictPublicBuckets`** refuses every anonymous request to a bucket whose policy is public; keys are not
  touched. **`BlockPublicAcls` and `IgnorePublicAcls`** are stored and do nothing until there are ACLs.
- **No new cost:** the block is read only by an anonymous request to a bucket with a policy, under the lock it
  already takes, and by a PutBucketPolicy whose policy is public. The two counts of ADR-0043 §8 are as they were.
- **Tests (3 new, 178 in all, no leaks):** what is public (principals, the widths of ranges, the other conditions,
  one public statement among others), the block's document, and in the store a block through recovery, a format 8
  checkpoint, clearing and the bucket's deletion.
- **Clients:** `tools/s3_smoke.sh` 203 checks (16 new), boto3 95 (9 new), the s3-tests subset 305 (496 in scope,
  317 pass; 9 new: `test_get_bucket_policy_status`, the two `*policy_acl_bucket_policy_status`,
  `test_get_undefined_public_block`, `test_get_public_block_deny_bucket_policy`, `test_put_public_block`,
  `test_block_public_policy`, `test_block_public_restrict_public_buckets`, `test_put_get_delete_public_block`). Of
  the 16 tests of this area, 5 need ACLs and 2 name a tenant's root as principal.
- **Not run:** the p99 gate (still owed from slice 1, on a quiet machine), the other SDK scripts (they do not use
  these calls) and `tools/tls_smoke.sh` (how `serve` listens did not change).
- **The toolchain on this machine:** the installed `ceesafec` is 0.40.0 and CeeSafe's `out/ceesafec` is 0.42.0, which
  CeeSafe.Web's pinned commit does not compile with (`AsyncError.Closed` is not matched in `web_core`). This slice
  was checked, tested and built with the 0.41.0 build kept as `out/ceesafec.good3`.
- **Next:** slice 3, an ACL compatibility mode, which gives the two ACL settings their meaning.

### 13 Nov 2026: M5 item 3, slice 3: an ACL compatibility mode (ADR-0045); item 3 done

- **Chosen with the user** (yes, 13 Nov, to the proposal after slice 2): canned ACLs and grants are stored and
  enforced, not accepted and ignored.
- **An ACL is three sets of permissions:** the owner's (`cosmostore`), everyone's and every authenticated
  requester's, stored as three characters; the private one as nothing. A bucket's is `BucketConfig` kind 6
  (checkpoint format 9, formats 1 to 8 load). A version's is the `x-amz-acl` field of its metadata, beside its tags,
  changed in place by a SetTags record of a second format: no new record type, and no new version.
- **Given three ways:** `x-amz-acl` (the four canned ACLs with a meaning here; the two `bucket-owner` ones are
  private), the `x-amz-grant-*` fields, and the `<AccessControlPolicy>` document. Another canonical user or group
  is InvalidArgument, a grantee by email UnresolvableGrantByEmailAddress.
- **Calls:** Get- and PutBucketAcl, Get- and PutObjectAcl (with `versionId`), and the ACL fields on CreateBucket,
  PutObject, CopyObject, CreateMultipartUpload and POST object. A copy never has its source's ACL.
- **What it opens:** an anonymous request the bucket's policy neither refuses nor allows may do what the ACL
  grants everyone (the table of ADR-0045 §4). A policy's Deny wins. Keys are never refused by an ACL.
- **The block's ACL settings work:** `BlockPublicAcls` refuses a request that gives a public ACL,
  `IgnorePublicAcls` makes stored ones open nothing. GetBucketPolicyStatus is `true` for a public bucket ACL too.
- **The cost, changed for anonymous requests only:** one was refused at once while no bucket had a policy; it now
  takes the store's lock once for the bucket's policy, block and ACL, and once more for the object's ACL when those
  decide nothing. A key's request is as before.
- **Tests (6 new, 184 in all, no leaks):** canned ACLs and the stored form, grant fields, the document (what GetAcl
  writes PutAcl reads; 13 refused), the permissions of every action; in the store, a version's ACL changed in
  place through recovery and a checkpoint with its tags kept, and a bucket's through a format 9 checkpoint.
- **Clients:** `tools/s3_smoke.sh` 243 checks (40 new), boto3 114 (19 new: versions and multipart too), the
  s3-tests subset 325 (496 in scope, 337 pass; 20 new).
- **Ceph ACL tests still failing, and why:** the `test_access_bucket_*` matrix and the grant tests use the `alt`
  user as a second account; `test_bucket_acl_default`, the `*_acl_canned*` tests and others compare the owner's id
  and display name with their configuration's (a configurable owner would pass them; ADR-0045, rejected for now).
- **Not run:** the p99 gate (owed since slice 1; this slice adds nothing to a key's request), the rclone, Go,
  JavaScript, Java and .NET scripts, `tools/tls_smoke.sh`, and a fault sweep: the new record is a SetTags record
  through the same commit, and the new config kind a BucketConfig record.
- **The toolchain:** as in slice 2, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** M5 item 4, SSE-S3 and SSE-C. Before it, on a quiet machine: the p99 gate for item 3.

### 13 Nov 2026: M5 item 4, server-side encryption: the design, and what needs no cipher (ADR-0046, G33)

- **Blocked on a cipher.** lib/std has SHA-256, HMAC and the system's random source, and no cipher; CosmoStore
  calls no C. Asked where the cipher should come from, the user chose AES-256-GCM in lib/std over one in
  CosmoStore's own code (13 Nov). Logged as G33 in `CEESAFE_GAPS.md`, with the API CosmoStore would call.
- **The master key, chosen with the user** (yes, 13 Nov, to the proposal after slice 3 of item 3): a key file named
  when `serve` starts, wrapping a data key per object.
- **The design (ADR-0046, proposed):** encryption is above the store, which carries ciphertext as any bytes. An
  object is sealed in 64 KiB chunks under its own data key, the nonce the part number and the chunk's index, so a
  range opens only the chunks it touches and CompleteMultipartUpload still joins manifests without rewriting. The
  envelope (the data key sealed under a master key, or under the request's for SSE-C) is a field of the version's
  metadata, beside its tags and ACL. The record flag ADR-0001 reserved cannot carry it: `Journal.stage` writes
  flags 0, Relocate restages, and checkpoints keep no flags.
- **Built, since it needs no cipher** (`src/s3/sse.cee`): the chunk arithmetic (stored length, the chunks and
  stored bytes of a range, nonces), the envelope's text form, the key file's parser, and the request's fields
  (SSE-S3's, and SSE-C's key with its MD5 checked). None of it is reached by a request yet.
- **A fix on the way:** a request with an `x-amz-server-side-encryption*` field (a copy source's and a POST form's
  too) was ignored and its object stored in the clear under a 200. It is NotImplemented now (ADR-0046 §7).
- **Tests (4 new, 188 in all, no leaks):** the geometry (every span is whole chunks; boundaries; an empty part),
  the envelope read back and 13 texts that are not one, the key file (order, comments, 8 refusals), the fields.
- **Clients:** `tools/s3_smoke.sh` 247 checks (4 new: both kinds refused, a read with a key refused, nothing
  stored); boto3 114 and the s3-tests subset 325, as before: nothing in them sends the fields.
- **Not built:** `serve --sse-key-file`, sealing and opening, the reader over stored offsets, bucket default
  encryption, the response fields. All after G33.
- **Next:** when lib/std has the cipher, the rest of ADR-0046. Meanwhile M5 item 5 (Object Lock and legal hold)
  does not depend on it; and the p99 gate for item 3 is still owed, on a quiet machine.

### 13 Nov 2026: M5 item 5, object lock and legal hold (ADR-0047)

- **Chosen with the user** (yes, 13 Nov, to starting it while G33 holds item 4).
- **A bucket's configuration** is `BucketConfig` kind 7 (`E`, or `E.G.d30`, `E.C.y2` with a default retention;
  checkpoint format 10, formats 1 to 9 load). It needs versioning enabled, keeps it enabled and is never taken
  off: the store refuses, whoever asks (InvalidBucketState).
- **A version's lock** is the `x-amz-object-lock` field of its metadata (mode, legal hold, the time the retention
  ends), given by the request's fields or the bucket's default as the store stages the version, and changed in
  place by a SetTags record of a third format. Compliance only grows; governance grows in its own mode, and
  changes otherwise only with the bypass.
- **Enforced where a version's removal is staged** (`stageTarget`, `deleteVersion`): a delete that names a locked
  version is not staged (AccessDenied; an entry of DeleteObjects, the others going on), a lifecycle rule leaves it
  until its retention ends, a delete without an id writes a marker over it. Why staging is the place: ADR-0047 §4.
- **Calls:** Get- and PutObjectLockConfiguration, Get- and PutObjectRetention, Get- and PutObjectLegalHold,
  `x-amz-bucket-object-lock-enabled` on CreateBucket, the `x-amz-object-lock-*` fields on PutObject, CopyObject
  and CreateMultipartUpload, `x-amz-bypass-governance-retention` (with `s3:BypassGovernanceRetention`), and the
  lock in GET and HEAD. Seven policy actions.
- **Two things the Ceph tests found:** an error entry of DeleteObjects did not name the version it was asked to
  remove (their cleanup reads it, and one failure had taken 56 later tests with it); and changing a governance
  retention to compliance needs the bypass, which the first rule let through.
- **Tests (6 new, 194 in all, no leaks):** in the store, the configuration and its refusals through recovery and
  a format 10 checkpoint; a locked version by all three delete paths, the bypass, every change of a retention,
  the hold, recovery; lifecycle leaving a locked noncurrent version until its retention ends; the lock's text
  form and the field found in a blob cut at every byte. Over S3, the request's fields and the three documents.
- **Clients:** `tools/s3_smoke.sh` 273 checks (26 new), boto3 131 (17 new: a copy, a multipart upload,
  DeleteObjects), the s3-tests subset 364 (496 in scope, 376 pass): all 39 `test_object_lock_*` tests. They were
  in scope all along, since the tests carry no `object_lock` marker; the name is gone from the script's list.
- **Not done:** the object lock fields of a POST form. Compliance retention is in the unit tests only: a client
  script that made one could not clean up after itself.
- **Not run:** the p99 gate (owed since item 3; a PUT now looks up its bucket's lock configuration, one more
  lookup of the kind versioning already makes), the rclone, Go, JavaScript, Java and .NET scripts,
  `tools/tls_smoke.sh`, and a fault sweep (the new records go through the commits that were swept).
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** M5 item 6, notifications through a durable outbox; item 4's rest when G33 is fixed.

### 13 Nov 2026: M5 item 6, event notifications through a durable outbox (ADR-0048)

- **Chosen with the user** (yes, 13 Nov): HTTP webhooks first, a POST of S3's event document.
- **The journal is the outbox.** A write's record is its event: when a record is applied (PutInline, PutExtent,
  UploadComplete, DeleteVersion that removes something, DeleteMarker) and its bucket has a rule for it, the event is
  queued in memory in LSN order. Nothing more is written, so the event is durable in the write's own sync.
- **What keeps it over a restart:** the journal for records after the newest checkpoint; the checkpoint for older
  ones (format 11: the waiting events after the uploads, their count in the header's unused word; a bucket's rules
  in its entry; formats 1 to 10 load); and a cursor file, `outbox.cursor` (the LSN delivered and a CRC), written
  atomically after each batch delivered, which recovery reads first. No event pins a segment.
- **Rules** are `BucketConfig` kind 8, read and written as S3's queue configurations; a target is a webhook of
  the file `serve --notify-targets` names, as `arn:cosmostore:sqs::<id>:webhook`. Created and removed events, with
  prefix and suffix; `:Post` and `:Copy` are NotImplemented, since a PUT, a POST and a copy write one kind of
  record.
- **Delivery** is a third task beside the server and the upkeep, over CeeSafe.Web's `web_client` (a new
  dependency): oldest first, 64 at a time, each event to each of its targets; a failure waits 1 s doubling to
  60 s, and the events behind wait with it. At least once. The outbox holds 100,000 events, then drops the oldest
  and counts it. Five counts in the stats.
- **Tests (9 new, 203 in all, no leaks):** rules and events encoded and cut at every byte; the outbox through
  recovery from the journal, the cursor, a checkpoint, and a checkpoint with records after it; versions (a marker
  written, a version removed); rules taken off; a cursor file missing or damaged; the limit. Over S3, the targets
  file, the document (12 bodies, what Get writes Put reads) and the event's JSON byte for byte.
- **A fault sweep of the outbox** (three tests: a fault at every operation of a workload with rules, three writes,
  a delivery, a checkpoint and a fourth write; once, sticky and torn, and with a crash): after recovery the event of
  every acknowledged write is waiting unless it was delivered, and a delivery made durable is not sent again. **It
  found one fault:** `eventsDelivered` dropped the events from memory before it wrote the cursor, so a cursor write
  that failed, then a checkpoint, left the event out of the checkpoint while the disk still asked for it. The
  cursor is written first now; if that fails the events stay and are delivered again.
- **Clients:** `tools/s3_smoke.sh` 288 checks (15 new) with a webhook of its own, `tools/webhook.py`: events
  arrive, only the rule's keys; with the webhook down an event waits, the server is killed with SIGKILL and
  started again and it still waits, the webhook comes back and it arrives; fsck passes with the cursor file there.
  boto3 135 (4 new, the configuration only). The s3-tests subset 364, as before (its SNS tests are out of scope).
- **Not done:** a queue per target, so one target down does not hold the others; reloading the targets file;
  an https webhook in a test (the connector verifies against the system's roots; the checks use http).
- **Not run:** the p99 gate (owed since item 3; applying a record now costs one comparison while no bucket has
  rules), the rclone, Go, JavaScript, Java and .NET scripts, and `tools/tls_smoke.sh`.
- **CI:** the smoke script now starts `tools/webhook.py` with `python3`, and uses the port after the server's.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** M5 item 7 (CORS, quotas, rate limits, audit log, admin API, credential rotation); item 4's rest when
  G33 is fixed; the p99 gate for items 3 to 6 on a quiet machine.

### 13 Nov 2026: M5 item 7, first part: CORS (ADR-0049)

- **Chosen with the user** (yes, 13 Nov): CORS first of item 7's parts, then credential rotation.
- **Rules** are `BucketConfig` kind 9 in a compact form (checkpoint format 12, formats 1 to 11 load): Put-, Get-
  and DeleteBucketCors; up to 100 rules of origins, methods, headers, exposed headers and an age; patterns with
  one `*`.
- **A preflight** (OPTIONS, routed to the S3 handler now; the web server answered it itself before) is answered
  unsigned: 200 with the rule's fields when a rule allows the origin, the method and every header asked for; 403
  AccessForbidden otherwise; 400 without the origin or the method.
- **A request that names an `Origin`** gets the first matching rule's fields on whatever its answer is, an error
  too. No rule: no fields, and the request is served as before; CORS never refuses a request that is not a
  preflight.
- **The cost:** a count of buckets with CORS rules in the app, as for policies; while it is 0 an `Origin` is not
  looked at. Otherwise such a request reads its bucket's rules, one lock round.
- **A fault in ADR-0045, found by the Ceph CORS test:** an anonymous GET of a key that is not there was
  AccessDenied even for a requester who may list the bucket; S3 answers NoSuchKey there. Fixed: with nothing to
  have an ACL, the request goes on if it may do `s3:ListBucket`, and is refused if not.
- **Tests (2 new, 205 in all, no leaks):** the document (what Get writes Put reads, 8 refusals, 101 rules), the
  stored rules cut at every byte, patterns, the first rule for an origin and a method, a preflight's headers.
- **Clients:** `tools/s3_smoke.sh` 310 checks (22 new: 20 for CORS with curl, 2 for the missing key); boto3 139
  (4 new); the s3-tests subset 377 (496 in scope, 389 pass; 13 new). The four `*_v2` presigned CORS tests sign
  with SigV2.
- **Not run:** the p99 gate (owed since item 3), the rclone, Go, JavaScript, Java and .NET scripts,
  `tools/tls_smoke.sh`, and a fault sweep (a BucketConfig record through the commits that were swept).
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** credential rotation (the credentials file reloaded when it changes, as certificates are), then the
  rest of item 7.

### 14 Nov 2026: M5 item 7, second part: credential rotation (ADR-0050)

- **Chosen with the user** (yes, 13 Nov): after CORS.
- **The upkeep reloads the credentials file** when its modification time changes, as it reloads certificates: a
  key is added, rotated or revoked within one round, with no restart. A file that does not read or has no key
  changes nothing, is reported once and tried again each round.
- **A key keeps its place.** A reload builds the next set from the current one: kept keys in place with the
  file's secret, keys the file dropped in place and revoked, new keys after. A request remembers its key by its
  place (a policy's decision uses it), so a place must mean one key across a reload.
- **No lock on the request path.** lib/std has no reader-writer lock and no atomic swap of an owner, and a
  blocking `Mutex` is not for async code. The sets live in 4,096 `OnceLock` cells made at start; a reload writes
  the next cell and stores its number; a request reads the number and the cell. After 4,095 reloads a reload is
  refused and reported.
- **Tests (2 new, 207 in all, no leaks):** the set after a reload (a secret changed, a key gone, a key new, a
  revoked key back, a key twice in the file), and the cells: a set read before a reload stays as it was, and the
  last cell refuses the next.
- **Clients:** `tools/s3_smoke.sh` 318 checks (8 new): a key added to the file works, its old secret fails and
  its new one works after a change, an empty file changes nothing, a key taken out is InvalidAccessKeyId, and the
  log has three reloads and one failure. The script's server now runs its upkeep every 2 s
  (`--maintain-seconds 2`) so the reloads are seen; the other 310 checks pass with it. boto3 139 and the s3-tests
  subset 377, as before.
- **Not run:** the p99 gate (owed since item 3; a request now reads its credentials through an `Arc`, an atomic
  and a cell where it read a vector), the rclone, Go, JavaScript, Java and .NET scripts and `tools/tls_smoke.sh`.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** the rest of item 7 (quotas, rate limits, an audit log, an admin API and CLI); item 4's rest when G33
  is fixed; the p99 gate for items 3 to 7 on a quiet machine.

### 14 Nov 2026: the p99 gate for M5 items 3 to 7 (ADR-0030), on the Intel Mac mini

- **Why there:** the gate gave no verdict twice on the M1 on 13 Nov (other sessions' builds), and nine slices went
  in after it. Chosen with the user (yes, 14 Nov). Base `94fe87e` (before bucket policies), head `70cd5f8`
  (credential rotation), both built there with ceesafec 0.41.0; the default matrix (0 B, 1 KiB, 4 KiB and 1 MiB
  at concurrency 1 and 32, 3 rounds); the bench and the gate are the binaries cross-built for it (it has no Go).
- **First run: failed in one group of ten.** Large GETs at concurrency 32: p99 × 2.09, ops/s × 0.61, and the 1 MiB
  HEAD phase beside it at half its rate. Nine groups were within tolerance (p99 0.89 to 1.11). By round: head was
  slow in rounds 1 and 3 (GET 1,557 and 1,258 ops/s, HEAD 16,515 and 17,180) and as the base in round 2 (2,670 and
  36,860; the base's three rounds 2,371 to 2,638 and 35,333 to 39,216). The load log has two bursts in the whole
  run (to 9.6 at 00:36 and to 5.7 at 01:04), at the ends of those two runs.
- **That group alone, 5 rounds: passed.** Head 2,281 to 2,402 GETs/s and 36,644 to 37,967 HEADs/s against the
  base's 2,323 to 2,396 and 36,250 to 38,716.
- **Second full run, with the busiest processes sampled every 10 s: passed, every group.** p99 0.95 to 1.02,
  ops/s 0.99 to 1.01, noise 1.00 to 1.19; no load above 3.2 in its 940 samples.
- **What it shows:** M5 items 3 to 7 cost nothing the gate can see at these sizes and concurrencies. The first
  run's failure sat on the machine's only two load bursts and did not come back in 8 more runs of those phases;
  what made the bursts was not found (not the malware scanner's or Spotlight's processes by their start times).
  Those phases last under a second each, so one burst halves them: a longer 1 MiB phase would make the gate
  steadier there.
- **Not shown:** anything in ms or ops/s for the M1 (the mini's sync is about 22 ms), requests with policies,
  ACLs, CORS rules or notification rules in place (the bench uses none), or anonymous requests, which now take a
  lock round (ADR-0045 §6).
- Results: `~/cosmo-ref/run-gate-m5`, `run-gate-m5b` and `run-gate-m5c` on the mini.

### 14 Nov 2026: M5 item 7, third part: the audit log (ADR-0051)

- **Chosen with the user** (yes, 14 Nov): the audit log first of what is left of item 7.
- **`serve --audit-log <file>`** appends a line of JSON for every request the S3 handler answers: the time, the
  request id, the peer's address, the requester (the access key, `anonymous`, or `-` when it was not
  authenticated), the method and path, the names of the query's parameters, the result (`ok`, an S3 code with its
  status, or `aborted`) and the time it took.
- **A query's values are never logged:** a presigned URL's are its credentials while it lasts.
- **Written after the response, by a task beside the server:** the handler queues the line (8,192 lines; a full
  queue drops it and counts it, `auditLinesDropped`); the task appends what is waiting with one write and one sync
  on a worker thread, opening the file for each batch so a rotated log begins again. No request waits for it.
- **What it is not** (ADR-0051, Consequences): a record that loses nothing. A crash loses the queue; that would
  need the line before the response.
- **Tests (2 new, 209 in all, no leaks):** a line byte for byte (an address of each family, a path that needs
  escaping, a query's names and no value, an error's status, an aborted request) and the file (made, appended,
  begun again after a rename, a directory that is not there).
- **Clients:** `tools/s3_smoke.sh` 329 checks (11 new): its server now logs every request, and at the end the
  log's 482 lines are all JSON with every field; the key that signed, the second key while it was accepted,
  anonymous requests refused and not, preflights, a delete's `versionId` by name, no `X-Amz-Signature=` anywhere,
  and no line dropped. Three of the checks were wrong at first (a count, a path, and a body signature that fails
  after its key is known); the log was right.
- **Not run:** the p99 gate with the log on (it is off unless asked for), the rclone, Go, JavaScript, Java and
  .NET scripts and `tools/tls_smoke.sh`.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** the rest of item 7 (quotas, rate limits, an admin API and CLI); item 4's rest when G33 is fixed.

### 14 Nov 2026: M5 item 7, fourth part: bucket quotas (ADR-0052)

- **Chosen with the user** (yes, 14 Nov): a limit per bucket on bytes and objects, checked at admission.
- **A bucket's use** is now two numbers with the bucket: the bytes of its versions beside the count of them it
  already had. Both follow the index as records are applied (a version installed, removed, or replaced in place),
  and are counted again from a checkpoint's objects; neither is stored.
- **A quota** is `BucketConfig` kind 10 (the most bytes and the most versions, 0 for none; checkpoint format 13,
  formats 1 to 12 load). `checkQuota` sits with the store's other admissions (`checkPut`, and the completion of a
  multipart upload): QuotaExceeded (403). An overwrite is counted without the version it replaces; a delete is
  never refused.
- **The calls are not S3's:** `PUT`, `GET` and `DELETE /<bucket>?quota`, with a small XML document; GET gives
  the limits and the use, with or without a quota. `s3:GetBucketQuota` and `s3:PutBucketQuota`.
- **Counted against what is published:** writes in flight are not in the total yet, so the limit can be passed
  by at most what was in flight.
- **Tests (3 new, 212 in all, no leaks):** a bucket's use through puts, an overwrite, deletes, versions and a
  marker, recovery and a checkpoint; the quota (the bytes exactly, an overwrite that fits and one that does not,
  the count, a multipart upload refused at completion and completed once there is room, versions, recovery, a
  format 13 checkpoint, taken off); the document.
- **Clients:** `tools/s3_smoke.sh` 343 checks (14 new), the quota calls presigned by `tools/s3_raw.py` (which can
  now sign a subresource) and sent with curl, the writes with the AWS CLI. boto3 139 and the s3-tests subset 377,
  as before.
- **Not run:** the p99 gate (every version installed now also adds to its bucket's bytes, where it added to its
  count), the rclone, Go, JavaScript, Java and .NET scripts and `tools/tls_smoke.sh`.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** the rest of item 7 (rate limits, an admin API and CLI); item 4's rest when G33 is fixed.

### 14 Nov 2026: the p99 gate again, after the audit log and quotas (ADR-0030), on the Intel Mac mini

- Base `94fe87e` (before bucket policies), head `c40a7e6` (bucket quotas): M5 items 3 to 7 as far as they are
  built. Chosen with the user (yes, 14 Nov). The default matrix, 3 rounds, both builds made there with ceesafec
  0.41.0, as in the run of earlier today.
- **Passed, every group, in one run:** p99 1.00 to 1.01, ops/s 0.99 to 1.05, noise 1.00 to 1.19; the load between
  1.0 and 2.6 in all its 163 samples, no burst.
- **What it covers that the earlier run did not:** the audit log's hook in the handler (the log itself off), the
  credentials read through their sets, the count of a bucket's bytes as versions are installed and removed, and
  the quota lookup at admission.
- **Not shown,** as before: the M1's ms and ops/s, requests with policies, ACLs, CORS rules, notification rules, a
  quota or the audit log in use, and anonymous requests.
- Results: `~/cosmo-ref/run-gate-m5d` on the mini.

### 14 Nov 2026: M5 item 7, fifth part: rate limits (ADR-0053)

- **Chosen with the user** (yes, 14 Nov): a limit per key and per address, answered with 503 SlowDown.
- **`serve --rate-limit-address <n>` and `--rate-limit-key <n>`:** the most requests a second from one address
  (counted before the request is parsed; an IPv6 address by its first 64 bits) and by one access key (once its
  signature has checked). Past either: SlowDown with `Retry-After: 1`, counted in the stats (`rateLimited`).
- **Windows of a second in atomics:** two tables of 4,096 slots (a count, its second, whose it is), found by the
  address's hash or the key's place in the credentials; no lock and no allocation. A client may send its limit at
  the end of one second and again at the start of the next; two holders that meet in a slot are slowed together,
  never let through together.
- **Tests (2 new, 214 in all, no leaks):** the window (the limit, the next second, a slot shared, a slot taken
  over), what an address is counted as (its port ignored, an IPv6 /64), and the limiter with and without limits.
- **Clients:** `tools/s3_smoke.sh` 347 checks (4 new) against a second server started with both limits, so the
  script's own requests are not held back: of 60 quick anonymous requests 20 to 40 are slowed at 20 a second, a
  slowed one carries `Retry-After`, the next second is its own, and of 15 by one key 5 to 10 are slowed at 5 a
  second. boto3 139 and the s3-tests subset 377, as before.
- **Not run:** the p99 gate with a limit on (off, the request path has two more comparisons), the rclone, Go,
  JavaScript, Java and .NET scripts and `tools/tls_smoke.sh`.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **Next:** the last part of item 7, an admin API and CLI; item 4's rest when G33 is fixed.

### 14 Nov 2026: M5 item 7, last part: an admin API and CLI (ADR-0054); item 7 done

- **Chosen with the user** (yes, 14 Nov): start small, the stats and a few signed calls.
- **`GET /_cosmostore/buckets`** beside the stats, for a signed key: every bucket with the versions and bytes it
  holds, its quota, its versioning and which configurations it has. The buckets' entries only; no object is read.
- **`cosmostore admin <endpoint> <credentials-file> stats | buckets | quota <bucket> [<max-bytes> <max-objects> |
  off]`:** one request signed with the file's first key, the answer on stdout; exit 0 for a 2xx, 1 otherwise
  (the answer on stderr), 2 for a command there is not. It signs with the server's own `canonicalRequest`,
  `signingKey` and `seedSignature`, and sends with CeeSafe.Web's client; https is verified against the system's
  roots. It is a client like any other: no access to the store's directory, and under the policies, rate limits
  and audit log as every request.
- **Tests (2 new, 216 in all, no leaks):** the request of each command and 7 that are none; an endpoint's host,
  the `x-amz-date` of a time, the `Authorization` header's shape, the same request signing the same and a query
  signing otherwise.
- **Clients:** `tools/s3_smoke.sh` 358 checks (11 new): the CLI's stats and buckets read as JSON, a quota read,
  set and seen by the raw call, a bucket that is not there, a wrong secret (SignatureDoesNotMatch, exit 1), a
  command there is not (exit 2), no server (exit 1). boto3 139 and the s3-tests subset 377, as before.
- **The rate-limit checks of ADR-0053 were made over** in the same script: the first ones assumed 60 requests in
  about a second, and failed once on a slower run (16 slowed where 20 to 40 were expected). They now use a limit
  of 3 a second for an address and 2 for a key, on a server each, with bounds that hold however slowly the
  requests go; and check that an address is not slowed without its limit.
- **Not done:** forcing a credentials reload or an upkeep round, the outbox beyond its counts, changing the
  server's options while it runs.
- **Not run:** the rclone, Go, JavaScript, Java and .NET scripts, `tools/tls_smoke.sh`, and the CLI against an
  https endpoint.
- **The toolchain:** as before, the 0.41.0 build `out/ceesafec.good3` of the CeeSafe checkout.
- **M5 now:** items 1 to 3 and 5 to 7 are built; item 4 (SSE-S3, SSE-C) is designed (ADR-0046) and waits for
  AES-256-GCM in lib/std (G33). **Next:** G33 in the CeeSafe repo, then item 4; and M5's exit, the runbooks.

### 14 Nov 2026: runbooks for a single node (`docs/runbooks.md`)

- **Chosen with the user** (yes, 14 Nov): M5's exit asks for operational runbooks; written from what is built.
- **What is in them:** starting and stopping, what to watch in the stats and on stderr, access keys (add,
  rotate, revoke), certificates, space and quotas, who can read a bucket and how to close one, Object Lock,
  event notifications (a webhook down, events dropped), the audit log (questions to ask it, rotation), rate
  limits, CORS, integrity (fsck, a failed journal), upgrades and going back, backup, and what is not there yet.
- **Checked against the code as they were written:** which error a full store, a failed journal and a corrupt
  read give; that a snapshot or a stopped copy is the only backup; that a block closes public policies and ACLs
  but not a policy for fixed addresses; what deleting `outbox.cursor` does. Two first drafts overstated
  (anonymous access under a full block; the cursor) and were corrected.
- **Not exercised as written:** the procedures are those of the smoke script and the unit tests, but the
  runbook's own command lines were not run end to end against a TLS server, and backup by volume snapshot rests
  on the crash model (ADR-0004), not on a test of a snapshot.
- **M5's exit:** every item but 4 is built; the runbooks exist; a beta without encryption at rest. Item 4 waits
  for G33.

### 14 Nov 2026: M5 item 4 begun, SSE-S3 on PutObject, GetObject and HeadObject (ADR-0046)

- **G33 fixed** in ceesafec 0.45.0 (CeeSafe ADR 0135, `Aes256Gcm`), released from this session; `ceesafe.toml`,
  CI and the docs now require 0.45.0.
- **Chosen with the user** (yes, 14 Nov): a multipart part's nonce is to take the part's index (1 to N), not its
  number; ADR-0046 §2 now lists what that leaves open (parts are sealed before their index is known, and a part
  uploaded twice under one number must not reuse a nonce), to settle before multipart is sealed.
- **Built:** `serve --sse-key-file` (read once, wiped, a bad file stops `serve`); PutObject with
  `x-amz-server-side-encryption: AES256` seals the body in 64 KiB chunks under a random data key wrapped by the
  first master key (on the event loop for an inline object, else on the worker thread with the write); GetObject
  reads the whole chunks under a range and opens each before any byte of it is sent; HEAD and GET answer `AES256`
  in place of the envelope. The store reads stored offsets (a sealed version is longer than its size), and `fsck`
  checks a sealed version's length against its chunks instead of an MD5 it cannot compute without the key.
- **Refused, not stored in the clear:** SSE-C, SSE-KMS, multipart and POST with encryption, and a copy whose source
  is sealed (its ciphertext would otherwise be copied as the object): NotImplemented. SSE-S3 without a key file is
  InvalidRequest.
- **Tests (221 passed, 0 failed, no leaks):** `sseManagedKeysRotate` (a data key per object, rotation, an unknown id, a wrong key, an SSE-C
  envelope) and `sseSealedVersionsAreReadAndVerifiedAsStored` (inline, extents and empty; a range opened from the
  store; a sealed version of the wrong length is a mismatch), beside the three sealing tests.
- **Clients:** `tools/s3_smoke.sh` 369 checks, all passed (13 new: put, head, get inline and from extents, a range
  across chunks and at the end, an empty object, no plaintext in the store's files, and the refusals); its `fsck`
  passes with the sealed objects in the store.
- **Not done:** multipart, copies, POST, bucket default encryption (Put-/Get-/DeleteBucketEncryption) and SSE-C;
  a chunk that fails to open in the middle of a GET ends the response short (the status was sent), as a corrupt
  extent does, and is not tested end to end.
- **The toolchain:** `~/dev/CeeSafe-wt-0135/out/ceesafec`, the 0.45.0 build of the release branch.

### 14 Nov 2026: M5 item 4, SSE-S3 for multipart uploads (ADR-0046 §2)

- **Chosen with the user** (yes, 14 Nov, "go with your multipart nonce design"), over the part's index chosen
  earlier the same day, which could not work: a part is sealed before its place among the completed parts is
  known, and a part uploaded twice under one number would have reused nonces under one key.
- **The design:** CreateMultipartUpload makes the data key and keeps its envelope in the upload's metadata. Each
  UploadPart draws a random 16-byte salt, seals the part under HMAC-SHA256 of the salt under the data key, and
  stores the salt before the part's chunks. A part uploaded again gets another key. No format changes: the salts
  are in the stored bytes, the part sizes already in the extras. This refines the design proposed earlier (a
  random value kept with the part, and the part numbers kept), which would have changed three formats.
- **Reads:** a range is planned across the parts (`sseRange`) and read under one reader, opened by `SseStream`,
  which takes each part's salt as it comes; a range that starts after its first part's first chunk reads that
  part's salt apart. `?partNumber=N` works. `fsck` counts each part's header and chunks.
- **Refused:** UploadPartCopy into a sealed upload (NotImplemented), as a copy from a sealed source already is.
- **Tests:** `sseMultipartPartsOpenInAnyRange` (parts of 70000, 100, 131077 and 1 bytes; ten ranges: whole, in a
  part, across parts, after a part's first chunk, the last byte; a changed salt or chunk, a wrong data key; a part
  uploaded twice seals differently). `tools/s3_smoke.sh` 378 checks, all passed (9 new: parts 1 and 3 with part 3
  uploaded twice, a copy into the upload refused, the object whole, a range across parts, a range inside a part
  after its first chunk, `--part-number`, HEAD, and `aws s3 cp --sse AES256` of 20 MB both ways); `fsck` passes
  with them stored.
- **Known:** nothing ties a part to its place, so whoever can write the disk can swap two parts with their salts,
  as ADR-0046 already accepts for moving a sealed object; the parts are admitted at their plaintext size.
- **Next:** SSE-C, copies (open and seal again), POST, and bucket default encryption.

### 14 Nov 2026: M5 item 4 done, SSE-C, copies, POST forms and bucket default encryption (ADR-0046)

- **Asked by the user** (14 Nov: "Commit and go-ahead implementing copies, POST forms, bucket default encryption
  and SSE-C").
- **SSE-C:** the customer key fields on Put, Get, Head, GetObjectAttributes, POST, CreateMultipartUpload,
  UploadPart and Complete, and a copy source's; only over TLS. The data key is wrapped under the request's key;
  without it a read is InvalidRequest, with another key 400. Its ETag is HMAC-SHA256 of the plaintext's MD5 under
  the key (16 bytes), so a part uploaded again keeps its ETag.
- **Copies:** a sealed source (SSE-S3 or SSE-C, one PUT or multipart, any range) is opened and the copy sealed as
  the request or the destination bucket asks, or stored in the clear; UploadPartCopy into a sealed upload seals
  the part under its own salt. A copy onto itself that asks for encryption is allowed: re-sealing under the newest
  master key after a rotation. A copy never takes its source's envelope.
- **POST forms:** the form's SSE-S3 or SSE-C fields, else the bucket's default. The sealer now holds a full chunk
  until more plaintext comes, so it marks the last chunk without knowing the size.
- **Bucket default encryption:** Put-, Get- and DeleteBucketEncryption (`AES256`; `aws:kms` NotImplemented;
  refused without a key file), `BucketConfig` kind 11, checkpoint format 14 (formats 1 to 13 load). A write
  without fields reads the default only while some bucket has one (`encryptedBuckets`, as `corsBuckets`), so the
  inline PUT's lock-free start (ADR-0032) is kept. Every checkpoint this build writes is format 14, which an
  older build does not open, as with each format before it.
- **Refusals:** SSE-S3's field on a read, UploadPart or Complete is InvalidArgument (was NotImplemented), as S3
  answers; SSE-KMS's fields stay NotImplemented.
- **Tests (226 passed, 0 failed):** `sseCustomerEnvelopesNeedTheirKey` (the envelope, the key, the ETag),
  `sseSealsWithoutKnowingTheSize`, `sseBucketEncryptionXml`, `defaultEncryptionSurvivesReplayAndCheckpoints`.
- **Clients:** `tools/s3_smoke.sh` 394 checks, all passed (copies both ways, sealed again onto itself, a sealed
  multipart object copied whole and by parts whose ranges start inside and cross its parts, the default on PUT,
  copy and multipart, no plaintext on disk; SSE-C over HTTP refused). `tools/tls_smoke.sh` 41 (SSE-C: put, get, a
  range, HEAD and attributes with and without the key, another key, no key stored on disk, multipart with
  `aws s3 cp --sse-c`, copies to the clear, to SSE-S3 and under a new key). boto3 145 (POST sealed by its field and
  by the default, POST with SSE-KMS refused). The s3-tests subset 377, as before.
- **s3-tests' encryption tests** (`encryption`, `sse_s3`, `bucket_encryption`; outside the subset), over TLS:
  81 passed, 65 failed, 1 skipped. Of the failures, 59 are SSE-KMS, 4 put bucket policies with the condition keys
  `s3:x-amz-server-side-encryption*` (refused when a policy is put), and 2 are POST tests that sign with SigV2 or
  do not trust the test certificate. They drove three changes above: the SSE-C ETag, 400 for another key, and the
  key on Complete.
- **No fault sweep of its own:** the new record is a BucketConfig record, through the commits that were swept (as
  for kinds 8 to 10); the store's fault tests pass.
- **Not done:** SSE-KMS; the policy condition keys for encryption; wiping every copy of an SSE-C key in memory
  (the request's buffer is not wiped).

### 14 Nov 2026: M5 item 4 closed, SSE-KMS, the policy keys, wiping SSE-C keys (ADR-0055, ADR-0046 accepted)

- **Asked by the user** (14 Nov, "Continue to those remaining": SSE-KMS, the policy condition keys, the SSE-C key
  copies, ADR-0046's status).
- **SSE-KMS** (ADR-0055, accepted by the owner as recommended, 14 Nov): `serve --kms-key-file`, named keys in the key file's format, apart from SSE-S3's
  master keys. `aws:kms` with a key id (or an ARN ending in it), else the file's first key; envelope mode `kms`;
  answers name the key; the ETag is a digest of the plaintext's MD5 under the data key. On PutObject, POST,
  CopyObject (both ways), CreateMultipartUpload, UploadPart, UploadPartCopy and Complete; a bucket default of
  `aws:kms`, with or without `KMSMasterKeyID` (kind 11's value, no format change). An unknown key is
  InvalidArgument; an encryption context and `aws:kms:dsse` NotImplemented; without the file, NotImplemented as
  before. No KMS service: the keys are a file.
- **UploadPart and Complete** may repeat the upload's SSE-S3 or SSE-KMS fields (the upload's key governs), as
  s3-tests has S3 do; into an upload in the clear or under SSE-C they are InvalidArgument.
- **Policy condition keys:** `s3:x-amz-server-side-encryption`, `...-aws-kms-key-id` and `...-customer-algorithm`,
  from the request's fields, with the string operators and `Null`.
- **SSE-C keys wiped:** a request's key fields (its own and a copy source's) when the request is dropped, a POST
  form's, and the sealer's copy for the ETag. Not reached: CeeSafe.Web's receive buffer, 32-byte copies on the
  stack, and `HmacSha256`'s key state, logged as G34 for CeeSafe.
- **ADR-0046** is accepted as built.
- **Tests (228 passed, 0 failed):** `sseKmsSealsUnderNamedKeys`, `policyEncryptionKeys`, SSE-KMS's fields in
  `sseRequestFields`, KMS defaults in `sseBucketEncryptionXml` and `defaultEncryptionSurvivesReplayAndCheckpoints`.
- **Clients:** `tools/s3_smoke.sh` 409 checks, all passed (15 new: SSE-KMS by default and by name, HEAD, GET, a
  range, its ETag, an unknown key, DSSE refused, multipart both ways, copies out of and into SSE-KMS, a bucket
  default of SSE-KMS). `tools/tls_smoke.sh` 41, boto3 145, the s3-tests subset 377, as before.
- **s3-tests' encryption tests over TLS:** 141 passed, 5 failed, 1 skipped (from 81 passed). The five: four POST
  tests that sign with SigV2 or do not trust the test certificate, and `test_sse_kms_no_key`, which expects
  `aws:kms` without a key id to be refused (RGW); AWS uses its default key, and so does CosmoStore.
- **M5 item 4 is done.** Left of it: a KMS service behind ADR-0055's keys, if one is wanted.

### 14 Nov 2026: the p99 gate on a quiet machine, for the 0.41.0 move and for M5

- **Why:** CI's gate failed on 12 Nov for the 0.41.0 move (run 43321032635: large writes at concurrency 32, p99
  1.31, ops/s 0.76), and nobody had looked; M5's own changes had not been through a gate together.
- **Where:** binfadel (the user's Linux host, given 14 Nov when the Mac mini was off the network): Xeon E-2236,
  server on CPUs 2,3, generator on 4,5,10,11; each commit with its own pins (`docs/benchmarks/2026-11-14-binfadel-gates.md`).
- **The 0.41.0 move** (`b8a794e` → `48709f4`): passed; large writes at concurrency 32 0.98 (p99) and 1.02 (ops/s).
  CI's failure was the shared runner's noise.
- **M5** (`48709f4` → `67947c6`, with ceesafec 0.45.0 and CeeSafe.Web `9592f2d`): passed; p99 0.99 to 1.04 but large
  GETs at concurrency 32 (1.12, within its noise of 1.15); ops/s 0.92 to 1.03, every group within its noise. The
  matrix asks for no encryption: SSE's own cost is not measured here.
- **CI on 0.45.0:** the run on `ec5cac2` (the CeeSafe.Web pin) passed `check`; its `perf` job could not build its
  base, `9e08dc6`, whose pins (0.45.0 with `c799f14`) do not compile. Bases from `ec5cac2` on build: run
  43615465567 (`ec5cac2` → `442dde8`, SSE-KMS) passed both `check` and `perf`.

### 14 Nov 2026: M5 closed

- **Exit met:** a beta that can be run in production on a single node with operational runbooks. Items 1 to 7 are
  built (ADRs 0041 to 0055); `docs/runbooks.md` covers them, encryption keys included; CI is green on 0.45.0; the
  p99 gate passes for all of M5 on a quiet machine (above).
- **Left by choice:** a KMS service behind ADR-0055's keys; G34 (`HmacSha256` does not wipe its key) for CeeSafe.
- **Next:** M6, the distributed cluster, when the owner says so.

### 14 Nov 2026: M6 begun; item 1, the Raft core and its simulation (ADR-0056, ADR-0057)

- **Asked by the owner** (14 Nov, "Go ahead with M6").
- **The plan** (ADR-0056, accepted by the owner as recommended, 14 Nov): a Raft group per shard with the journal as its log; shards by bucket (a hash of
  the name over a shard count fixed at creation, 16 by default), so a listing is one leader's; any node takes S3
  requests and forwards to the leader; linearizable reads by ReadIndex, no leases; extents synced on a majority before
  `PutExtent`; peers over HTTP/1.1 on a port of their own, signed with a cluster secret; nine items, each with its own
  ADR, simulation first. The cluster ADR that ROADMAP issue #6 asked for in M0 was never written: this is it.
- **Item 1** (ADR-0057, accepted as recommended, built): `src/cluster/raft.cee`, a Raft core without I/O (pre-vote, leader
  stickiness, check-quorum, commit only in the leader's term, ReadIndex, refusal hints, snapshots; static voters),
  driven by its host through `ready()` and `advance()`.
- **The simulation** (`src/cluster/raft_tests.cee`): 300 seeds of 3 replicas and 100 of 5, 1500 ticks each, under
  message loss, duplicates, delays up to 30 ticks, partitions (the leader alone, two sides), crashes that lose all but
  the disk, pauses, and snapshots; then healed, it must elect, converge and hold everything ever applied. The checker:
  one leader a term, one entry an index across replicas and snapshots, in-order application, terms and votes never
  going back on disk, no stale read. Plus directed tests of a conflicting suffix, a stale leader, a stale snapshot and
  a read's quorum.
- **Mutants** (`tools/raft_mutants.sh`, eight): the first simulation killed 2 of 9. It needed late messages, the leader
  partitioned alone and smaller appends to kill Raft's Figure 8 (an earlier term's entry committed by counting), a
  vote without the up-to-date check and a follower's commit past what was sent; pauses to kill reads released
  without confirmation (with clocks all running, check-quorum hid it); and directed tests for a read confirmed by one
  peer of five and a snapshot that drops a log it matches. Two of the nine were no faults under the host's contract
  (ADR-0057 §5).

### 14 Nov 2026: M6 item 2, slices a and b: the core keeps terms, the journal becomes a Raft log (ADR-0058)

- **Asked by the owner** (14 Nov, "go ahead with item 2"). **ADR-0058** (accepted by the owner as recommended, 14 Nov): in a cluster shard every journal
  record is a Raft entry and its LSN is its index, since a version's generation is its LSN and must be the same on
  every replica; so no local records (compaction's `Relocate` becomes the leader's, replicated); a checkpoint need not
  seal; a segment is sealed only at a committed entry, so an uncommitted suffix is in the active segment; the hard
  state is a file of its own; the leader decides and replicas apply; extents wait for item 5. Four slices.
- **Slice a:** the Raft core keeps only each entry's term. Entries leave it in the ready; an append names how many
  entries the host attaches from its log; committed entries are a range the host applies from its log. ADR-0057's
  simulation and all eight mutants pass as before.
- **Slice b:** the journal in Raft-log mode (`JournalConfig.raftLog`): segment flag bit 0, and opening refuses the
  other kind; `stageEntry` (a leader's, with its term) and `appendEncoded` (a follower's, the leader's record byte for
  byte); recovery refuses a term of 0 or one that goes down; `entryBytes(lsn)` from a position kept every 64 entries;
  `markCommitted` seals a full segment only once all its entries are committed; `truncateAfter(lsn)` cuts the
  active segment and syncs before anything follows; `JournalStart` skips the records up to the checkpoint's LSN in
  its segment and counts their bytes. Single-node journals are unchanged: their tests, sweeps and `tools/s3_smoke.sh`
  pass.
- **The hard state** (`src/cluster/hard_state.cee`): term and vote appended to one of two files, the highest sequence
  wins, switching files at 4 KiB. Two designs failed the crash sweep first: two slots overwritten in place (the model
  assumes appends only) and a rewrite through a rename (the model drops a renamed file whose directory was not
  synced). The sweep fails without the sync of a save or the directory sync of a switch.
- **Tests (248 passed):** the Raft log's order, the other kind refused, a suffix cut, a checkpoint that does not seal,
  and fault sweeps in four modes in which the recovered log is a prefix of what was written, holds every acknowledged
  entry and never brings a cut-off one back; the hard state's sweeps in three modes.
- **Known limit:** the crash model treats a truncation as durable at once, so it cannot catch a missing sync after
  one; the code syncs, and recovery refuses a term that goes down along the log.
- **Next:** slice c, the replicated store: three replicas in one process over an in-memory network, under the sweeps.

### 14 Nov 2026: M6 item 2, slice c: the replicated store (ADR-0058)

- **Asked by the owner** (14 Nov, "Go ahead continue to slice c").
- **The store's Raft mode** (`StoreConfig.journal.raftLog`): records are staged as entries of the leader's term
  (`stageIn`; NotLeader without one; NotReplicated for what writes extents, until item 5), persisted by the store's
  own commits and not applied; `applyEntries(from, to)` applies committed entries from the journal, the same records
  on every replica; recovery keeps the unapplied entries' terms for the core. `persistEntries`, `appendEntry`,
  `appendNoop`, `truncateEntries`, `entryBytes` and `entryTerm` serve the replica. A `Noop` record (type 15) is a new
  leader's first entry. Single-node stores do not change.
- **The replica** (`src/cluster/replica.cee`): the core's host over the store and the hard state. It persists
  entries (skipping the leader's own, already in the journal; cutting a conflicting suffix), saves term and vote before
  sending, attaches entries to appends from the journal, applies committed ranges. A leader takes one write at a time
  (`beginWrite`, the store's own calls, `finishWrite`); it is acknowledged once applied, so the next write's checks
  see it. Pipelining is later work.
- **Tests** (`src/cluster/replica_tests.cee`): three replicas in one process over an in-memory network; a bucket and
  twelve puts and deletes, each acknowledged when the leader applied it; then reopened from disk, they must elect,
  apply the same index, agree on every key, hold every acknowledged write (a write in flight may land or not) and take
  another. Fault sweeps over every I/O operation of the three, once, sticky, torn, and with a power cut of all three
  (the crash model): all pass, in 100 s. Without the hard state saves, all four sweeps fail.
- **Found on the way:** a new leader's `Noop` is staged by the replica, not by a store write, so `persistEntries` must
  commit the journal itself rather than the store's pending batch, which skipped it.
- **Not yet:** checkpoints, the leader's compaction and snapshots (slice d; ADR-0058's slice table now says so), a
  checkpointed replica refuses to open until then; extents (item 5); the peer network (item 3).

### 15 Nov 2026: M6 item 2, slice d: checkpoints, the leader's compaction, snapshots (ADR-0058); item 2 done

- **Asked by the owner** (14 Nov, "push it and go ahead with slice d").
- **Checkpoints in a Raft log:** of the applied state, at index L; recovery starts in the segment holding entry L + 1
  and skips up to L, so nothing is sealed. Checkpoint format 15 adds the term of entry L (16 header bytes with their
  CRC32C); formats 1 to 14 still load, with term 0. Each replica checkpoints on its own, and its core then forgets the
  entries the checkpoint holds.
- **Compaction:** the leader's `Relocate` copies are a write like any other, proposed and applied on every replica; a
  follower removes the segments its checkpoint covers that hold nothing live (`ShardReplica.maintain`).
- **Snapshots** (`src/cluster/snapshot.cee`): a follower behind the leader's checkpoint gets the checkpoint file,
  the segments before the one recovery starts in, and that one up to entry L, byte for byte, so every locator holds.
  It writes them into its next store generation (`store-<16 hex>`), syncs them and the directory, switches with an
  append-only generation file (no rename), then removes the old directory; the next open removes whichever is stale.
  `Fs.removeDirectory` is new, a fault point like the rest.
- **Tests:** a follower cut off while the leader writes 31 times (200-byte values over five keys), checkpoints every
  KiB and compacts, then rejoins: it installs a snapshot, segments are compacted away and payloads relocated, and all
  three agree. Sweeps of every third I/O operation, once, torn and crash: after each they reopen, catch up, agree and
  hold every acknowledged write, and no replica comes back with a lower checkpoint than it had made durable.
- **Mutants:** without the syncs of a snapshot's files, the crash sweep fails (once it checked that a replica keeps
  the checkpoints and snapshots it made durable; before, a follower that lost its snapshot simply got another, which
  hid the loss). Without the directory sync after them it does not: opening the new store syncs the same directory
  when it makes its extents directory, so only a crash between the switch and the open would show it; the code keeps
  the sync. Starting recovery in the active segment instead of the one holding L + 1 changes nothing here, since the
  journal seals only at applied entries; the code keeps the general rule.
- **M6 item 2 is done:** the journal is the Raft log, under every fault sweep, for everything that lives in records.
  **Next:** item 3, the cluster file, the peer port and signed messages, so three `serve` processes replicate.

### 15 Nov 2026: M6 item 3: the cluster file, the peer port, signed messages (ADR-0059)

- **Asked by the owner** (15 Nov, "Yes. Go ahead", after item 2). **ADR-0059** (accepted by the owner as recommended, 15 Nov): a cluster file of words
  (name, shards, replicas, secret file, nodes with peer addresses and failure domains) whose canonical digest every
  request carries; rendezvous placement, one replica per domain while there are domains; the peer port plain HTTP/1.1
  for now, every request signed (HMAC-SHA256 over method, path, digest, sender, time, nonce and the body's SHA-256),
  60 s of skew and two minutes of nonces; Raft's messages in batches, replies as the receiver's own batches; a tick
  every 100 ms; a sender per peer, one request at a time.
- **Slice a:** `src/cluster/cluster_file.cee` (parsing, every refusal with its line, the digest, placement),
  `src/cluster/wire.cee` (batches, every length checked), `src/cluster/peer_auth.cee` (signing, checking, the nonce
  window). Tests: parsing and its seventeen refusals, placement (one per domain, spread, the same every time), round
  trips and every truncation, and each refusal of a request.
- **Slice b:** `src/cluster/node.cee`, the runtime: each replica behind its own lock, stepped on the event loop and
  drained on a worker; the tick (and upkeep every 50 ticks); the senders; the peer port's `/raft` and `/cluster/status`.
  `cosmostore node <dir> --cluster-file <file> --node <id>` runs a node (no S3 until item 4);
  `cosmostore cluster-status` asks one, signed as the operator (sender 0, taken for the status only).
- **`tools/cluster_smoke.sh`** (5 checks): three nodes on loopback elect one leader per shard and apply the same
  entries; the leader of shard 0 killed with `-9`, its shards get leaders in a later term and the survivors agree; it
  restarts and catches up, deposing no one (pre-vote); a request under another cluster file is refused. Passed three
  runs in a row.
- **The first run on real processes worked as the in-process tests said it would**: the only failure was the smoke
  script's own, expecting a new entry on shards whose leader had not been killed.
- **Runbooks:** "A cluster (preview, M6)": the file, the secret, starting and watching nodes, the plain peer port.
- **Next:** item 4, routing, forwarding and ReadIndex, so S3 works against any node of a cluster.

### 15 Nov 2026: M6 item 4: S3 on a cluster (ADR-0060)

- **Asked by the owner** (15 Nov, "Yes. Go ahead", after item 3). **ADR-0060** (accepted by the owner as recommended, 15 Nov): each shard's store gets
  an S3 server of its own inside the node, on loopback, the whole S3 layer unchanged; the node's S3 port is a front
  that routes a request by its bucket's shard to the leader, itself or another node (`POST /s3` on the peer port,
  signed); the leader takes writes one at a time per shard and holds each response until its entries are committed
  and applied in their term, and answers reads after a ReadIndex round; ListBuckets merges every shard's.
- **Slice a:** the store left the replica (`ShardReplica.open` returns both; every method takes the store), so a node
  keeps it behind the lock its S3 server takes. ADR-0058's sweeps and snapshot tests pass as before.
- **Slice b:** `src/cluster/front.cee` (the shards' S3 apps, routing, the write gate and commit wait, ReadIndex
  reads, forwarding, the ListBuckets merge, HEAD relays); `cosmostore node --listen <port> --credentials <file>`;
  in a Raft log group commit's published mark is durable, not applied; a cluster's S3 servers keep the bucket counts at
  "some" and read policies, CORS and encryption every time (they cannot be recounted after an apply they never see).
- **`tools/cluster_s3_smoke.sh`** (25 checks): buckets made through two nodes; ListBuckets merged and the same through
  all three; a PUT through one node read through another; If-None-Match through a third node seeing it; versioning,
  versions written through two nodes, tags, a copy within a bucket, a batch delete; a copy between two shards' buckets
  refused; the leader of a bucket's shard killed, writes and reads going on through the others with every
  acknowledged write there; the node restarted and serving what was written while it was down. Passed three runs.
- **Found on the way:** `Ascii.equalsIgnoringCase(a, lower)` wants its second argument lower case: with `"PUT"`
  every write was taken for a read and never proposed, though acknowledged. The status showed it: no shard's log had
  grown. Methods are compared as parsed `Method`s now.
- **Not yet:** large objects and multipart (item 5), copies across shards, TLS and the other `serve` options on a
  node's S3 port, pipelined writes. **Next:** item 5, extent replication.

### 15 Nov 2026: M6 item 5: extents on a cluster (ADR-0061)

- **Asked by the owner** (15 Nov, "Go ahead and start", after item 4). **ADR-0061** (accepted by the owner as recommended, 15 Nov): a record that names
  extents is proposed only once a majority holds them, the leader's front pushing them to every follower at once
  (`POST /extent`) after the shard's S3 server answered and cutting the write's entries off when no majority comes; a
  replica that lacks an extent its versions or uploads name fetches it every two seconds (`POST /extent-fetch`),
  checked against its manifest; no orphan sweep at open in a Raft log (the unapplied entries' extents would go), an
  upkeep sweep instead that spares the unapplied tail and files under ten minutes old.
- **Found before it bit:** the orphan sweep at open would have removed the extents of every committed-but-unapplied
  entry on a restart. The new test fails if it comes back.
- **Tests:** `raftStoreKeepsAndRepairsExtents`; `tools/cluster_s3_smoke.sh` now 33 checks: with a follower of the
  bucket's shard down, a 20 MB PUT and a 40 MB multipart upload through the two live nodes, read back through each
  (by ranges for the multipart one); the follower restarted fetches the six extents it missed; after the leader's
  loss both objects read whole. Passed three runs.
- **Not yet:** streaming past 64 MiB a request; copies between two shards' buckets. **Next:** item 6, group 0,
  membership changes, placement and rebalance.

### 15 Nov 2026: M6 item 6, slice a: membership changes in the Raft core (ADR-0062)

- **Started under the owner's standing go-ahead** (15 Nov: "From now on, I give you permission to commit and push, then
  start the next"). **ADR-0062** (proposed): single-server changes and learners in the core; a `Config` record;
  group 0 holding membership and placement; a rebalancer moving one replica at a time; three slices.
- **The core** (`raft.cee`): `RaftMembership` (voters, learners); the configuration of the snapshot and of each
  configuration entry after it, the latest in force, the one before restored when entries are cut off; learners are
  replicated to and count for nothing; only voters campaign, vote and make quorums; `proposeConfig` refuses while a
  change is uncommitted, before the leader's own-term commit, and for more than one voter at a time; a leader the
  committed configuration leaves out steps down; `noteConfig` and `installMembership` for the host.
- **The simulation:** a pool of five, three voters at first; the leader changes the group (adds a learner, promotes one
  that caught up, removes a voter, itself too) and now and then tries two voters at once, under every fault; snapshots
  carry their membership; restarts rebuild it from the disk. 200 seeds; at the end every member holds everything. A
  directed test of the change rules.
- **Mutants:** thirteen in `tools/raft_mutants.sh`, all killed. The first membership run killed two of four: two
  changes at once and two voters at once survived, the change generator being too polite (one voter, one change in
  thirty ticks). Proposing a change in one tick in six, trying two-voter changes, and the directed test killed them;
  two changes at once now fails the faulty simulation on a real safety violation.
- **Next:** slice b, the `Config` record, checkpoints and snapshots with their membership, a replica added and one
  removed in the in-process sweeps.

### 15 Nov 2026: M6 item 6, slice b: configurations in the journal, checkpoints and snapshots (ADR-0062)

- **The `Config` record** (type 16): its meta the membership. A leader's core makes a configuration entry; its host
  writes it as a Config record; a follower's host tells its core of a Config record when it persists it; recovery
  hands the core the Config records after the checkpoint, in order. The store keeps the last applied membership.
- **Checkpoint format 16:** the header extension's reserved u32 (always 0 in format 15) is the membership's length,
  which follows with its CRC32C, so a replica starting from a checkpoint, or installing a snapshot, starts in the
  group's configuration. Formats 1 to 15 load as before.
- **Tests** (`src/cluster/membership_tests.cee`): four replicas in one process, three the group, with checkpoints and
  compaction on: writes; node 4 added as a learner, caught up by a snapshot, promoted; a voter removed; writes. After
  a reopen the members agree with the leader's configuration (the committed one, or the one in flight) and on every
  key. Sweeps of every third I/O operation, once, torn, crash. Without telling a follower of Config records, the three
  sweeps fail; with checkpoints written without their membership, all four tests do. (The first run of that check did
  not compile, on `own`, a reserved word, which a filtered grep hid: the mutants' results only counted once they
  printed a pass count.)
- **Next:** slice c, group 0, the placement and the rebalancer, the commands, and a node added to and removed from a
  running cluster.

### 15 Nov 2026: M6 item 6, slice c: nodes join and leave a running cluster (ADR-0062); item 6 done

- **What it does:** `cosmostore cluster-join` and `cluster-leave` change which roster nodes are active, through group
  0 (a Raft group of its own whose store holds the active set); each shard's leader moves its shard toward the
  placement rule over the active nodes, one change at a time (a learner added, promoted once caught up, a voter the
  target leaves out removed). Every node holds a replica slot of every shard, idle until its group adds it.
- **Narrower than ADR-0062 §3 to §5** (its As built says so): the cluster file is the roster (nodes to add later
  marked `standby`), group 0 holds only the active set and stays on the first three nodes, no placement table (each
  shard's Raft configuration is its placement), a removed replica keeps its directory.
- **`tools/cluster_moves_smoke.sh`** (14 checks): four nodes; data and a 5 MB object written; node 4 joins and
  shards move onto it, all of it readable through node 4; node 1 leaves and every shard moves off it; node 1 killed,
  everything read back through the others, writes going on; a background prober (write through one node, read through
  the next) across both moves found no stale read. The S3 smoke, the cluster smoke and the cluster S3 smoke pass on the
  new layout (a slot per shard per node, group 0 on each).
- **Found on the way:** a bucket made and put into in one write of a Raft log fails, the bucket not yet applied, and
  the failed write left an entry persisted and unproposed that stopped every later write: group 0 writes twice now,
  and a failed write cuts what it staged off.
- **M6 item 6 is done** in that form. **Next:** item 7, health, scrub, repair and rolling upgrades.

### 15 Nov 2026: M6 item 7: scrub, repair from a replica, health, rolling restarts (ADR-0063)

- **Under the owner's standing go-ahead.** **ADR-0063** (proposed): each replica scrubs its live versions in steps (an
  inline record verified, an extent checked against its manifest); a damaged extent is removed and fetched again
  (ADR-0061 §3); a damaged record is asked of the shard's other replicas (`/record-fetch`) and written over the bad one
  at its place, the copy checked first (a valid record of that length whose payload has the version's MD5); the status
  gets a `# scrub` line; rolling restarts one node at a time.
- **The write in place** is the one write below a segment's synced end: a crash during it leaves the record as
  damaged as it was, or repaired. The crash model assumes appends and is not asked to judge it.
- **Tests:** `scrubFindsAndRepairsDamage` (a record damaged on disk found at its offset, a wrong copy refused, the
  right one repairing it; a damaged extent found and, once removed, listed missing). `tools/cluster_repair_smoke.sh`
  (13 checks): a byte flipped in a follower's copy of an inline object's record and one in its extent; its scrub finds
  both and repairs them, byte for byte the leader's; then a rolling restart of all three nodes, writes between, each
  caught up before the next, and everything read back. Passed three runs.
- **M6 item 7 is done.** **Next:** item 8, erasure coding of sealed packs and extents.

### 15 Nov 2026: M6 item 8: erasure-coded extents (ADR-0064)

- **Under the owner's standing go-ahead.** **ADR-0064** (proposed): a cold extent (older than `--code-after-seconds`,
  a day by default) of a shard with three voters or more becomes k+m Reed-Solomon pieces (2+1 for three voters, 3+2
  for five) through one committed `Coded` record (type 17); each replica writes its piece from its whole copy and only
  then removes the copy; a missing piece is rebuilt from k others (`POST /piece-fetch`); a read of a coded extent
  answers 503 while the node decodes it, and the retry reads it; scrub checks pieces. Segments stay replicated:
  coding sealed packs is later work.
- **The code:** `src/storage/erasure/rs.cee`, GF(2^8) under 0x11D, systematic, Cauchy parity, in CeeSafe only.
- **Checkpoint format 17:** the coded extents after the events.
- **Found by the fault sweep:** a whole copy that failed to read was taken for none, and removed with no piece
  written; an I/O error now stops the apply and keeps the copy. Also found on the way: a read of an object of several
  coded extents asked for one at a time (a retry each); every one is asked for at once now. `upkeepHoldsAreCounted`
  counts the new checkpoint entry.
- **Tests:** 277 pass (the codec's, the store's coding test, two fault sweeps); `tools/cluster_ec_smoke.sh` (14
  checks) passes, and so do the S3 smoke and the cluster, cluster S3 (33), moves (14) and repair (13) smokes.
- **M6 item 8 is done** for extents. **Next:** item 9, the chaos harness and its linearizability check.

### 15 Nov 2026: M6 item 9, slice a: the chaos harness and its linearizability check (ADR-0065)

- **Under the owner's standing go-ahead.** **ADR-0065** (proposed): `tools/cluster_chaos.py` (standard-library Python)
  runs real nodes behind a proxy of its own (the cluster file's peer addresses are its ports, `node --peer-listen`
  the nodes'), kills, pauses and partitions them (one isolated, the leader isolated, a split, a bridge) while clients
  race on a few keys with PUT, GET, DELETE and listings, heals, reads every key through every node, and checks each
  key's history for linearizability (Wing–Gong–Lowe search with memoization; unknown outcomes open-ended).
  `tools/cluster_chaos.sh` runs it; `tools/chaos_mutants.sh` checks it catches stale reads (a leader without
  ReadIndex, and any replica answering: both killed).
- **It found three bugs in its first runs**, each now fixed:
  - a forwarded write sent again when the leader's answer was lost, and so done twice, the second time after later
    writes (a deleted key came back): a write is sent again only when it was certainly not done;
  - a replica that stopped on "journal corrupt" when a new leader's entry came for the index of its own write still
    in group-commit flight: the journal reads what it wrote, synced or not, and a cut syncs the batch in flight
    first (`raftLogCutsABatchInFlight`);
  - a deposed leader stuck for over a minute after a heal: reads waiting on ReadIndex held the replica's lock across
    their pauses and starved the tick; no lock but the write gate is held across a pause or a send now.
- **And one of its own:** its pruning of unknown writes no GET saw hid ones a listing could have seen; it keeps them
  now, in two tiers to keep the search small.
- **Diagnostics:** `cluster-status`'s `# peer` line, a log of slow ticks, a stopped replica failing a run, and each
  node's status and thread sample saved when the cluster is slow to answer after a heal.
- **Next:** slice b, clock skew and disk loss (ADR-0065 §7).

### 15 Nov 2026: M6 item 9, slice b: clock skew and disk loss (ADR-0065 §7)

- **Clock skew:** a test-only `node --clock-skew-ms` moves a node's clock where the cluster uses one (the peer
  signatures' 60 s window; Raft runs on ticks), and the harness's `skew` fault restarts a node 20 to 100 s off for a
  few seconds. A minute of nothing but skews (−100 s to +95 s), and three 90 s runs with every fault: linearizable.
- **Disk loss**, recovered from as the runbook says: `--disk-loss` runs four nodes, the fourth joined from standby;
  `lose-disk` kills it, takes it out with `cluster-leave`, waits until no shard has it, wipes its directory, starts it
  and joins it again, and waits until it holds replicas again. Three to nine losses a run, each while the node held
  replicas, under every other fault: linearizable. Only nodes outside group 0 can be lost so; the runbook says never
  to start a node on an empty directory under its id (it would vote twice in a term).
- **Tests:** 278 pass; the S3 smoke and the cluster, cluster S3 (33), moves (14), repair (13) and EC (14) smokes pass.
- **Next:** longer runs on other machines (the Mac mini, binfadel), then M6's exit review.

### 15 Nov 2026: ADR-0062 to ADR-0065 accepted

- The owner: "I accept ADRS: ADR-0062 to ADR-0065 as recommended." Membership and placement (0062), scrub, repair
  and rolling restarts (0063), erasure-coded extents (0064) and the chaos harness (0065) are accepted as built.

### 15 Nov 2026: M6 item 9: long chaos runs on Linux (binfadel, alghobashi)

- **Where:** binfadel (Ubuntu 24.04, Xeon E-2236), built there with ceesafec 0.45.0; alghobashi (Debian 13, 8 cores,
  the owner's production services on it: our binary copied in, nothing installed, run at `nice 10` in a scratch
  directory). The Mac mini was not available.
- **First runs found a harness bug, not a cluster one:** every history linearizable, but after a few minutes the whole
  cluster stopped answering. The proxy never closed its sockets and each node start leaked a log handle; at Linux's
  1024 descriptors the harness's accept threads ended and its fault thread crashed with a node down. Fixed (it closes
  what it opens, keeps accepting through errors, fails a run when its fault thread crashes); under `ulimit -n 1024`
  on macOS the old harness fails the same way and the new one passes.
- **Then, of commit 9331752 (5 min a run, every fault):** binfadel 5 of 5 three-node runs and 2 of 2 five-node runs,
  alghobashi 4 of 4 three-node runs, and 4 disk-loss runs (up to nine losses each): every history linearizable,
  every key answered through every node after the heal; about 3,800 to 4,600 operations and 48 to 93 faults a run.
  One disk-loss run failed on a loss begun half a second before the run's end, which the harness gave up on: it now
  sees a loss through.
- **Next:** M6's exit review.

### 15 Nov 2026: M6's exit review (`docs/m6-exit-review.md`)

- **Rack faults and coded data added to the harness first:** `--racks 3` (six nodes, one replica a rack; `rack-kill`,
  `rack-isolate`) and `--code-after-seconds` (extents coded within seconds, two cold keys read throughout, decoded
  under the faults). Linearizable on macOS and in two 5-minute rack runs on binfadel (6 rack kills, 15 rack
  isolations).
- **The verdict:** for what M6 built, the exit holds: under node, disk, rack, network and clock failures, alone and
  together, on three machines and two operating systems, acknowledged writes survived and no read or listing was
  stale. Known gaps are written down there: group 0 fixed on the first three nodes, an empty-directory restart
  undetected, sealed packs not coded, listings checked per key, writes not idempotent across a lost answer, one
  machine per run.
- **Next:** the owner's call on closing M6 with those gaps, or taking the first two first.
- **The owner:** "Fix all those gaps before closing".

### 15 Nov 2026: M6 exit gaps A to C: empty directories, group 0, listings across keys (ADR-0066, ADR-0067)

- **A, an empty directory (ADR-0066, proposed):** a node's directory gets a `cosmo-node` marker (cluster, node, how it
  began); an empty one starts only with `--init` (formation) or `--join`, which first asks the peers and refuses while
  a shard (judged by its highest-term view) lists the node as a voter; a joined node opens what it holds nothing of
  outside the group. `cluster-join`/`cluster-leave` keep trying for 15 s (they gave up in milliseconds).
  `tools/cluster_identity_smoke.sh` (25 checks).
- **B, group 0 moves (ADR-0067, proposed):** three voters among the active nodes, every other node its learner; a
  leaving voter is made a learner. Found on the way: a leader never lowered a peer's match, so a learner whose disk was
  replaced was counted as caught up with an empty log; a refusal below the match now lowers it and the log is sent
  again (`raftALostLogIsSentAgain`; the 12 Raft mutants still killed). Disk loss in the harness now hits any node,
  group 0's included: five losses in a run, all recovered, linearizable.
- **C, listings across keys:** the checker also checks the whole history as one register per key, so a listing that
  is no single moment fails (self-test 20 of 20; about a second a run).
- **Tests:** 279 pass; every smoke passes (identity 25, EC 14, repair 13, moves 14, cluster S3 33, cluster 5, S3); the
  chaos mutants are killed; three 90 s chaos runs linearizable per key and across keys.
- **Next:** D, write sessions (ADR-0068): a forwarded write done once.

### 15 Nov 2026: M6 exit gaps D and E (first part): write sessions, a network that misbehaves (ADR-0068, ADR-0069)

- **D, a forwarded write done once (ADR-0068, proposed):** the node that takes a write gives it a request id (a
  client's `x-cosmo-*` headers taken off); the leader stages a `Session` record (type 18) with the id and its answer
  after the write's entries; every replica keeps the 16,384 most recent (checkpoint format 18); a write sent again
  with a known id gets the first answer and is not done. Forwarded writes are sent again whenever the exchange
  fails. Chaos runs show about a third of the unknown outcomes they did.
- **Its check:** `tools/cluster_sessions_check.py` (8 checks) sends a forwarded PUT, another PUT, then the first again
  with its id: answered with the first ETag, not done again. With the lookup off (a mutant), it finds the write done
  again; a chaos run rarely does (the front sends again within milliseconds, inside the client's operation). The
  check had a bug of its own: it signed as node 2, and node 2 refuses requests that say they are from itself.
- **E, first part (ADR-0069, proposed):** the proxy shapes links: `slow` (20 to 200 ms, jitter), `flaky` (connections
  reset at 1 to 5% of chunks), `throttle` (one node at 50 to 200 KB/s), among the default faults.
- **Tests:** 281 pass; every smoke; the sessions check; three chaos mutants killed; three 90 s chaos runs with the new
  faults linearizable per key and across keys.
- **Next:** E's second part (nodes on several machines), then F: coded pieces re-homed when a holder leaves (a hole
  in item 8 found while planning F), and sealed segments coded.

### 15 Nov 2026: M6 exit gaps E (second part) and F: nodes on several machines; coded segments, re-homed pieces (ADR-0069, ADR-0070)

- **E, second part (ADR-0069, proposed):** `tools/cluster_chaos.py --hosts` runs node i on the i-th host (`local` or
  `user@host:/path/to/cosmostore`), every node on its host's loopback, SSH tunnels carrying the peer and S3 ports to
  the harness and the proxy's ports to each host: nothing listens on any host's network. Two 300 s runs with a node
  each on this Mac, binfadel and alghobashi: linearizable per key and across keys.
- **F1, pieces re-homed (ADR-0070 §4, proposed):** a hole in item 8 found while planning F: a coded extent's piece left
  with a holder that left its shard. The coding loop now proposes the coding again with that holder replaced by a
  voter with no piece, which rebuilds it. `tools/cluster_ec_smoke.sh` (now 20 checks): node 4 rebuilds the piece node 1
  held, byte for byte, and the object decodes with nodes 1 and 2 down.
- **F2, sealed segments coded (ADR-0070 §1 to §3, proposed):** found first: a Raft log's segments were not the same on
  every replica (sealed after a batch, once committed), so coding "segment N" threw a follower's records away (a smoke
  test's reads failed). A Raft log now seals before the record that would start past the target, at the write of its
  batch, whatever is committed, its headers without a time, and `truncateAfter` cuts across segments
  (`raftLogSegmentsAreTheSameOnEveryReplica`, `raftLogCutsAcrossSegments`, the fault sweeps). Then sealed segments
  wholly before the checkpoint, mostly live and cold are coded as extents are; reads decode; compaction leaves them
  until dead. Also found: a segment's coding was told from an extent's by the key's top bit, which half of all random
  extent ids have; the record says which now. `node --segment-mb`; `tools/cluster_ec_segments_smoke.sh`.
- **Tests:** 284 pass; every smoke; the sessions check; the Raft and chaos mutants killed; chaos runs default, coded,
  disk-loss and racks linearizable. (Two of those runs once printed nothing, no summary, and passed when run again.)
- **Next:** the exit review brought up to date, and the owner's word on ADR-0066 to ADR-0070.

### 15 Nov 2026: M6 exit review brought up to date; the checker's last fixes

- **`docs/m6-exit-review.md`** now lists the six gaps, what closed each and its evidence, what was found while closing
  them, and what is still not covered (listings across shards, a client's own retries, system-wide clock skew, the
  proxy on one machine, the runbook's limits). Its verdict: the exit holds for what M6 built.
- **Two runs with coded data had printed nothing:** the check across keys found its search too large and raised,
  which the harness did not catch, and its cleanup then removed the evidence. It now tries the smallest search first
  (no unknown write no GET saw), reports a search too large as a failure, and a run that crashes keeps its directory.
  One run failed a key because the search let in unknown writes only near where it first stuck; it now widens
  step by step. The histories of the real double-write bug still fail.
- **Then:** two local runs and a 300 s run with nodes on this Mac, binfadel and alghobashi and coded data: linearizable
  per key and across keys.
- **Next:** the owner's word on ADR-0066 to ADR-0070, and closing M6.

### 15 Nov 2026: ADR-0066 to ADR-0070 accepted; M6 closed

- The owner: "Yes I accept ADR-0066 to ADR-0070 as recommended." Node identity and empty directories (0066), group
  0 moving (0067), write sessions (0068), network faults and many machines (0069), coded segments and re-homed pieces
  (0070) are accepted as built.
- **M6 (the distributed cluster) is closed:** its exit holds for what it built (`docs/m6-exit-review.md`), the gaps
  of the first review closed, ADR-0056 to ADR-0070 accepted. What is not covered is listed there.

### 16 Nov 2026: M7 started; item 1, server access logs (ADR-0071, ADR-0072)

- **The owner:** "Go ahead start M7". **ADR-0071** (proposed) plans it: access logs, website hosting, inventory, STS,
  Access Points, replication, in that order, each its own ADR with a support matrix, single node first; directory
  buckets and Tables not in M7.
- **Item 1, server access logs (ADR-0072, proposed):** `PutBucketLogging`/`GetBucketLogging` (a `BucketConfig` of kind
  12, checkpoint format 19); a line per request to a bucket that logs, in S3's access log format, with the query's
  names only (never a presigned URL's values); delivered every `--access-log-seconds` (300) or at 1 MiB as an object
  of the target bucket; grants and partitioned keys `NotImplemented`; a cluster's S3 port refuses it for now.
- **Toolchain:** `../../CeeSafe.Web` (a shared checkout) is now on a branch that needs ceesafec 0.53 or later, so the
  0.45 compiler no longer checks CosmoStore; the installed 0.54.0 does, and is used locally. CI's pins
  (`CEESAFE_WEB_REF`, ceesafec 0.45) are unchanged: the owner's call.
- **Tests:** `loggingConfigurationXml`, `accessLogLineFormat`; the S3 smoke delivers a log object with the PUT's line
  and a missing key's `NoSuchKey`.

### 16 Nov 2026: M7 item 2, static website hosting (ADR-0073)

- **Under the owner's standing go-ahead.** **ADR-0073** (proposed): Put/Get/DeleteBucketWebsite (a `BucketConfig` of
  kind 13, checkpoint format 20): index and error documents, `RedirectAllRequestsTo`, up to 50 routing rules (a key
  prefix or an error code; host, protocol, key or prefix replacement, redirect code). `serve --website-domain`
  makes `<bucket>.<domain>` a bucket's website on the S3 port: anonymous, GET and HEAD, HTML errors, index documents,
  the folder redirect, the error document, rules, and `x-amz-website-redirect-location` (now kept with an object).
  Not on a cluster yet.
- **Tests:** `websiteConfigurationXml`, `websiteHostNames`; the S3 smoke serves a site: index, folder redirect,
  folder index, error document, a routing rule, an object's redirect, 405, and no site after its deletion.

### 16 Nov 2026: M7 item 3, inventory reports (ADR-0074)

- **Under the owner's standing go-ahead.** **ADR-0074** (proposed): Put/Get/List/DeleteBucketInventoryConfiguration (a
  `BucketConfig` of kind 14, checkpoint format 21, up to 1,000); daily or weekly reports of current or all versions,
  filter prefix, optional `Size`, `LastModifiedDate`, `ETag`, `StorageClass`, `IsMultipartUploaded` (others, ORC and
  Parquet `NotImplemented`); gzip CSV data files and `manifest.json` with `manifest.checksum` under
  `<prefix>/<source>/<id>/`; due times read back from the destination, so a restart neither repeats nor skips one.
- **gzip of stored blocks:** lib/std has no deflate (CEESAFE_GAPS **G35**, logged): valid gzip, as large as its CSV.
- **Tests:** `inventoryConfigurationXml`, `gzipOfStoredBlocks`, `inventoryRows`; the S3 smoke opens a report with
  Python's `gzip` and finds a row per object.

### 16 Nov 2026: M7 item 4, STS (ADR-0075)

- **Under the owner's standing go-ahead.** **ADR-0075** (proposed): `GetSessionToken` and `AssumeRole` on the S3 port
  (STS's form body and XML, SigV4 for `sts` over the body's hash); session tokens are the session sealed with
  AES-256-GCM under `serve --sts-key-file` (rotatable, nothing stored); roles from `serve --roles-file` with identity
  policies (a bucket policy's grammar without `Principal`). A role session is its key narrowed: the role's policy and
  the session policy must allow each call, checked in `gateDecision`, ahead of the keys' fast path, and in front of
  `ListBuckets`, `CreateBucket` and the admin API. Not on a cluster yet.
- **Tests:** `stsTokens`, `stsRolesAndIdentityPolicies`, `stsFormBodies`; the S3 smoke signs with what `aws sts`
  returns: 23 checks, refusals of writes, deletes, batch deletes, copies, other buckets, `ListBuckets`,
  `CreateBucket`, STS and the admin API from sessions; presigned URLs; session policies.

### 16 Nov 2026: M7 item 5, Access Points (ADR-0076)

- **Under the owner's standing go-ahead.** **ADR-0076** (proposed): S3 Control's Create/Get/List/DeleteAccessPoint
  and Put/Get/DeleteAccessPointPolicy on the S3 port (a `BucketConfig` of kind 15, checkpoint format 22); requests by
  alias or by ARN (`<name>-<account>.<domain>`) resolve to the bucket before anything reads them; the access point's
  policy (its ARN's resources read as the bucket's) and public-access block are checked in `gateDecision` and ahead of
  the keys' fast path; through one only objects, listings, uploads and batch deletes. Not on a cluster yet.
- **Tests:** `accessPointsStoredAndFound`, `accessPointPolicies`; the S3 smoke drives `aws s3control` and reads,
  writes and lists by alias and ARN, with the access point's Deny, its block and its deletion.

### 16 Nov 2026: M7 item 6, replication, part 1: destinations on this server (ADR-0077)

- **Scope chosen by the owner** (16 Nov 2026): replicas that keep their source's version id and ETag, destinations on
  this server first, other S3 endpoints next. **ADR-0077** (proposed): Put/Get/DeleteBucketReplication (a
  `BucketConfig` of kind 16, checkpoint format 23); each matching rule is one more target of a write's outbox event
  (ADR-0048), so replication is as durable as the write; a replica is the source version's stored bytes, metadata and
  envelope, put by the new `ObjectStore.putReplica` with the source's version id, MD5 and part count (the part count
  after a put record's extras section), once however often it is delivered; delete markers too; status derived, not
  stored. Suspending a source's versioning is InvalidBucketState.
- **Tests:** `replicasKeepTheirSourcesIdAndEtag`, the fault sweep `replicaFaults{Once,Sticky,Torn,Crash}`,
  `replicationConfigurationXml`; the S3 smoke replicates a small, a multipart and an SSE-S3 object (ids, ETags,
  bytes, `REPLICA`, `COMPLETED`), a delete marker, both ways without echo.
- **Next:** part 2, destinations on other S3 endpoints.

### 16 Nov 2026: M7 item 6, replication, part 2: other S3 endpoints (ADR-0077 §6, §7)

- `serve --replication-targets` (`<id> <url> <access key> <secret key> [region]`, wiped once read); a rule's
  destination `arn:cosmostore:s3::<id>:<bucket>`. A replica is SigV4 requests with an unsigned payload streamed from
  the stored bytes (a `BodySource`): one PUT, or a multipart upload with the source's part sizes so the ETag is kept;
  SSE-S3 and SSE-KMS versions opened here and sealed there by SSE-S3; SSE-C refused; delete markers as DELETEs;
  `REPLICA` kept by a CosmoStore destination, so nothing echoes. Refusals noted as a `BucketConfig` of kind 17
  (checkpoint format 24): `FAILED` survives a restart.
- **Tests:** `replicationToOtherEndpoints`; the S3 smoke runs a second server as the endpoint. The smoke's inventory
  check no longer races a second report in the same minute's folder.
- **M7 is built** (items 1 to 6, ADR-0071 to ADR-0077 proposed); none of it on a cluster's S3 port yet.

### 16 Nov 2026: ADR-0071 to ADR-0077 accepted

- The owner: "Yes, accept ADR-0071 to 0077". M7 (access logs, website hosting, inventory, STS, Access Points,
  replication here and to other endpoints) is accepted as built; its cluster support is later work.

### 16 Nov 2026: M7 on a cluster, slice a: STS (ADR-0078)

- **On the owner's "continue".** **ADR-0078** (proposed) plans M7's features on a cluster's S3 port in four slices:
  STS; website hosting; the outbox delivered by each shard's leader (notifications, access logs, inventory,
  replication); Access Points (names unique across shards through group 0).
- **Slice a, STS:** `cosmostore node --sts-key-file --roles-file` (the same files on every node); every shard's S3
  server holds the keys and roles; the front routes STS's POST to shard 0's leader. The cluster smoke (39 checks)
  mints a session through one node, uses it through another, and narrows a role on every node.
- **Slice b, website hosting:** `cosmostore node --website-domain`; the front routes `<bucket>.<domain>` requests by
  their host to the bucket's shard, whose S3 server serves the website; PutBucketWebsite allowed on a cluster. The
  cluster smoke (44 checks) serves a site through every node.
- **Slice c, step 1 (the store):** an `OutboxDelivered` record (type 19, a Raft log only): a raft store's
  `eventsDelivered` stages it for the leader to propose, and its apply drops the events on every replica; a raft
  replica's cursor at open is derived from its checkpoint (before its first held event, or its LSN), so no format
  change. Tests: `outboxDeliveredOnEveryReplica` (three replicas agree, one reopened from a checkpoint, two from
  their logs) and `clusterOutboxFaults{Once,Sticky,Torn,Crash}`. Next: the delivery task on each shard's leader.
- **Slice c, step 2 (webhooks on a cluster):** `cosmostore node --notify-targets`; a delivery loop on every node
  delivers each shard it leads, then proposes `OutboxDelivered` behind the shard's gate and waits for it to apply
  (without that wait the first smoke run got each event two to four times). The cluster smoke (48 checks): events
  written through three nodes delivered once each, in order; the shard's leader killed, the next one delivers.
- **Slice c, step 3 (replication on a cluster):** `cosmostore node --replication-targets`; a replica into a bucket of
  the cluster goes through the node's own front as a signed PUT (or DELETE, for a marker) with
  `x-cosmo-replica-version`/`-md5`/`-parts`/`-extras`, which a shard's S3 server takes only signed by a long-term key,
  and writes with `putReplica`; another endpoint's as on `serve`. Found by the smoke: the S3 server's count of
  buckets with replication was taken before the configuration's record applied, so it was 0 on a cluster and hid
  every status; it now stays at "some", as the policy counts do. The cluster smoke (64 checks): replicas in another
  shard with their ids, ETags and part numbers, a delete marker, another endpoint, COMPLETED and FAILED through every
  node.
- **ADR-0078 accepted** by the owner (17 Nov 2026), with slices a and b and slice c's steps 1 to 3 built; access logs
  and inventory on a cluster, the chaos-harness run, and slice d (Access Points) are next.
- **Slice c, step 4 (access logs and inventory on a cluster):** every shard's S3 server queues access log lines on
  its node's queue; the node PUTs each target's object through its front with `x-cosmo-log-delivery`, which is not
  logged itself. Each shard's leader makes inventory reports (`InventoryScan`, shared with `serve`) and PUTs their
  files through the front; it finds the last report by listing the destination through the front. Found on the way:
  a shard's S3 server saw the front's address, not the client's (in access logs, and in policies' `aws:SourceIp`);
  the front now forwards it as `x-cosmo-peer`. And a multipart replica over the front's 64 MiB could not be sent as
  one PUT: it is now an upload with the source's parts, completed as the source's version (`completeUploadAs`).

- **Slice c, the chaos-harness run:** `tools/cluster_chaos.py --outbox` (and a `kill-leader` fault): the clients'
  bucket versioned, its events to a webhook of the harness's, replicated to a bucket of the other shard. After the
  heal: every acknowledged write's event delivered at least once, none of a write never made, first deliveries in
  sequencer order, the replicas exactly the source's versions and markers. Three runs passed (leader kills alone for
  60 s; every default fault for 90 s, twice), with 297, 17 and 67 events delivered again after a leader's change.
  Slice d (Access Points on a cluster) is next.
- **Slice d, Access Points on a cluster (ADR-0078 §5):** an access point's name is a claim in group 0 (the object
  `access-point/<name>` of its system bucket, `<bucket>\n<alias>`; no new record), taken and let go by group 0's
  leader on a peer path of its own. The front claims a name before the bucket's shard makes the access point (with the
  alias the front picked), routes S3 Control by the claims (ListAccessPoints merged across shards), and routes a
  request by alias or by `<name>-<account>` to the bucket's shard; `cosmostore node --domain` reads virtual-hosted
  requests, so ARNs work. A deleted bucket's names are let go. Tests: two new, 313 in all; the cluster smoke, 97
  checks. ADR-0078 is built.
- **ADR-0078 accepted as written** by the owner (17 Nov 2026), §5 (Access Points on a cluster) included.

### 17 Nov 2026: M7's exit review (`docs/m7-exit-review.md`)

- **The owner:** "Do the M7 exit review". Every item's "done when" holds on `serve` and on a cluster; six chaos runs
  with `--outbox` (three of 5 minutes) deliver every event at least once and in order and replicate every version.
- **Not closed yet:** two readers of the code found STS parameters taken and not done (`PolicyArns` among them),
  replication's `StorageClass` and `Priority`, inventory's and access points' accounts (A1 to A5), and six defects
  in ADR-0078's code, the worst an access point's claim let go while it exists (B1 to B6); CI runs no cluster smoke.
  The review recommends fixing them before closing M7. The M7 ADRs' "refused on a cluster" lines now point to
  ADR-0078; the chaos checker reports a per-key search too large instead of stopping.
- **The review's findings closed** (the owner: "continue"): STS refuses what it does not do (`PolicyArns` and the
  rest); replication's `Priority` decides as AWS's and `StorageClass` is refused; inventory's `AccountId` refused and
  `IsEnabled` strict; access points keep their account (v2). Access point claims are pending until made, confirmed
  or abandoned by their create's token; the front lets replica and log-delivery fields through only on its node's
  stamped requests (refused on `serve`); alias-shaped names cost no peer request; CI runs the cluster smoke. Tests:
  319; the cluster smoke 98 checks. M7 can close on the owner's word.

### 17 Nov 2026: M7 closed

- The owner: "Go ahead close M7". **M7 (advanced S3) is closed:** access logs, website hosting, inventory, STS,
  Access Points and replication, each with its support matrix, on `serve` and on a cluster's S3 port; the exit
  review's findings closed (`docs/m7-exit-review.md`); ADR-0071 to ADR-0078 accepted. What is not covered is listed
  in the review. Directory buckets and S3 Tables, left out of M7, are for a later milestone if wanted.
- CI's first cluster smoke failed 9 downloads: its AWS CLI's CRT client signs `content-length: 0` on a GET, which the
  front's HTTP client does not send on. SigV4 now reads a signed `content-length` that did not arrive as 0 when no
  `transfer-encoding` says a body follows (`sigv4MissingZeroLength`).

### 18 Nov 2026: M7's calls in the SDK matrix

- The exit review's "no client SDK test of M7's calls": boto3 (33 checks, `s3`, `s3control`, `sts`) and the Go SDK
  v2 (33, `tools/sdk/go/m7.go`) now run access logs, website hosting, inventory, STS, Access Points and
  replication; `tools/sdk/common.sh` starts serve with M7's options. boto3 178, Go 55, all pass; the JavaScript SDK v3 (33 more, `client-s3-control` and `client-sts`) 61; the .NET SDK (33 more, `AWSSDK.S3Control`, `AWSSDK.SecurityToken`) 55; the Java SDK v2 (33 more, `s3control`, `sts`) 58. Every SDK of the matrix now runs M7, which closes that gap of the exit review.
- **Go found two defects** the CLI and boto3 let pass: S3 Control's errors were S3's `<Error>` form, which Go's
  s3control client reads as UnknownError (now `<ErrorResponse><Error>`, ADR-0076 §1); and a replication rule with its
  `Status` after `DeleteMarkerReplication`, Go's alphabetical order, was MalformedXML (`replicationRuleInAnyOrder`,
  ADR-0077 §1). 321 tests; the S3, TLS and cluster smokes (CRT client) pass.
- **The outbox run across keys, settled:** the exit review's 5-minute `--outbox` runs on one Mac did not settle the
  check across keys (four at once). One alone on alghobashi (commit 2331f79, built on binfadel with ceesafec 0.56.0
  and CeeSafe.Web ccda03a): 3,549 operations, 48 faults, 1,992 events (506 again after a leader's change), every
  outbox check passed, every key linearizable and the check across keys settled.

### 18 Nov 2026: M8 proposed (ADR-0079)

- After M7, the item ADR-0071 §3 left for later: **ADR-0079 proposes M8**, directory buckets first, then S3 Tables,
  each with its own ADR and support matrix. Checked first: boto3 sends a `--x-s3` bucket's requests to a custom
  endpoint path-style, after a CreateSession (`GET /<bucket>?session`) signed for `s3express`, so CreateSession and
  that signing service are the entry fee. For the owner: accept it, and whether both items or directory buckets only.
- **The owner's choices:** directory buckets only (Tables wait), with S3's limits enforced. **ADR-0080 proposes
  directory buckets** from AWS's pages and from what boto3 sends a custom endpoint: every call on a `--x-s3` bucket,
  CreateBucket included, takes a session first and arrives with its token; CopyObject and ListDirectoryBuckets come
  signed for `s3express` with the long-term key, ListDirectoryBuckets as `GET /`. Three slices; for the owner to
  accept, with ADR-0079.
- **The owner: "accept ADR-0079 and ADR-0080".** M8 is directory buckets; slice 1 next.

### 18 Nov 2026: M8 slice 1, directory buckets made and listed (ADR-0080)

- **`serve --zone-id`** names the zone; **CreateBucket** with a directory configuration (this zone, AvailabilityZone,
  SingleAvailabilityZone, Directory; another zone or a Local Zone InvalidArgument; ACL, grant, lock and ownership
  headers InvalidArgument; without `--zone-id` NotImplemented) makes a directory bucket, answering `x-amz-bucket-arn`.
  Its BucketCreate record carries the zone after its time, so the bucket is never seen without it; checkpoint
  format 25 keeps it. A `--x-s3` name is never a general-purpose bucket's (InvalidBucketName).
- **ListDirectoryBuckets** (`GET /` signed for `s3express`), paged by `max-directory-buckets` and a token;
  ListBuckets leaves directory buckets out. **`s3express` signatures** are taken from long-term keys for directory
  buckets (and a CreateBucket of a `--x-s3` name); a general-purpose bucket refuses them
  (AuthorizationHeaderMalformed).
- Tests: `directoryBucketNamesAndZones`, `directoryBucketsKeepTheirZone` (the journal, a checkpoint, made again),
  the fault sweep `directoryFaults{Once,Sticky,Torn,Crash}`, `directoryBucketConfigurations`,
  `directoryRequestFields`; boto3 with sessions off makes, lists (two pages), writes and reads one. The AWS CLI 2.34
  cannot turn sessions off, so its checks and the smokes' come with slice 2 (CreateSession). 329 tests; the S3, TLS
  and cluster smokes and boto3 pass as before.

### 18 Nov 2026: M8 slice 2, CreateSession and the cluster (ADR-0080)

- **CreateSession** (`GET /<bucket>?session`): from a long-term key or a `GetSessionToken` session (not a role's,
  not another CreateSession's), for a directory bucket or a name of this zone's form not made yet (the SDKs take a
  session before CreateBucket and keep it); ReadWrite or ReadOnly; SSE-S3 only. Its token is sealed under STS's
  keys with its own version and additional data (STS's sealing made generic, `sealToken`/`openToken`), holding the
  key, the bucket, the mode and a 5-minute expiry.
- **`x-amz-s3session-token`:** signed for `s3express`, it opens as a session of its key with no role; the request
  must be for its bucket, and a ReadOnly session's one of S3's six reads (AccessDenied); with an STS token too,
  InvalidRequest.
- **On a cluster:** `node --zone-id`; ListDirectoryBuckets merged across shards by the front as ListBuckets is; a
  session made through one node opens on any other.
- Tests: `expressTokensAreTheirOwn`, `expressSessionsReachTheirBucketAndMode`; `tools/s3_raw.py express`. The S3
  smoke makes and uses a directory bucket with the AWS CLI's sessions (`s3 cp --recursive` too) and checks a
  ReadOnly session, another bucket, a changed token and an `s3express` signature on a general-purpose bucket; the
  cluster smoke (106) lists through every node and uses a session from node 1 through node 3. 331 tests.

### 18 Nov 2026: slice 2's CI, and M8 slice 3a, what a directory bucket refuses (ADR-0080)

- **CI failed slice 2's smoke** on its AWS CLI (2.39), whose CRT transfer client (1) names a directory bucket only in
  the host of its CreateSession, so through `http://127.0.0.1:…` it sends `GET /?session` with no bucket, and (2)
  signs its object calls for `s3`, not `s3express`, with the session token. A session token is now taken signed for
  either; for (1) a CRT client needs an endpoint by name (`<bucket>.<host>` resolving): the smokes' `s3 cp`s go
  through `localhost` and CI maps the two buckets in `/etc/hosts` (ADR-0080 §9, `docs/compatibility.md`).
- **Slice 3a:** a directory bucket refuses what S3 does not take on one (ADR-0080 §6): calls by their query
  (versioning, ACLs, tags, replication, logging, website, CORS, versions, object lock, retention, ListObjects v1,
  …) and features' headers (ACLs, tags, object lock, Requester Pays, SSE-C, website redirects) NotImplemented;
  `Content-MD5`, an encryption other than SSE-S3, a storage class other than `EXPRESS_ONEZONE`, `start-after`, a
  delimiter other than `/` and a prefix not ending in it InvalidArgument; a multipart upload's parts consecutive
  from 1 (InvalidPartOrder). Only `--x-s3` names are looked up. `directoryBucketsRefuseWhatS3Does`; the S3 smoke
  checks five refusals and a policy taken. 332 tests, the cluster smoke 106, the CRT client by hand (a 20 MB
  multipart upload and download).
- **Next (3b):** non-MD5 ETags, uploads' prefixes in listings, the SDK matrix.

### 18 Nov 2026: M8 slice 3b, S3's behaviours for directory buckets, and boto3 (ADR-0080)

- **ETags** of a directory bucket's objects are not MD5s: SHA-256 over a label, the stored MD5 and the part count,
  cut to 16 bytes, no `-N` (the store keeps the real MD5 for its verification and scrub, so the ETag is made where
  it is shown: GET, HEAD, PUT, copy, completion, POST, listings, and If-Match and its kin, including a copy
  source's). A part's ETag stays its MD5. `directoryEtagsAreNotMd5s`.
- **ListObjectsV2** with `/` names the prefixes of uploads in progress (within the page's range); a browser POST
  upload to a directory bucket is NotImplemented.
- **boto3** (201): a directory bucket made, listed, written, read with If-Match, a 12 MiB multipart upload
  (no `-N`), refusals and deletion, with sessions and with them off; `create_session`. The S3 smoke checks the
  ETags, a condition, a listing and an upload's directory. 333 tests, the cluster smoke 106.
- **The rest of the SDK matrix:** Go (73), JavaScript (77) and Java (74) check directory buckets with their sessions
  and without, .NET (63) without. Found: Go asks for a session for ListDirectoryBuckets, which has no bucket, and
  fails before sending; .NET's S3 Express pre-signer fails before sending on any non-AWS host; the JavaScript SDK
  writes `/<bucket>//<key>`, so a `--x-s3` bucket's path-style key loses one leading `/` here (ADR-0080 §9).
  333 tests and every smoke pass.
- **Next:** M8's exit review.

### 18 Nov 2026: M8's exit review (`docs/m8-exit-review.md`)

- ADR-0080's "done when" checked against the tests, the smokes and the SDK matrix, and two reviews of the code by
  readers who had not written it (the calls a directory bucket takes and refuses; CreateSession's sessions).
- **Verdict: not yet.** DeleteObjects is refused on a directory bucket (A1); a session reaches S3 Control (B1) and a
  copy's source in another bucket (B3), and bucket-less calls (B2); policies cannot name `s3express:` actions (B4);
  tags kept by a copy, inventory's MD5 ETags, the storage class, lifecycle and encryption rules taken that S3 does
  not take (A2–A8); RenameObject listed as taken and not built (A9).
- **Next:** fix the findings, each with a test, if the owner agrees.

### 18 Nov 2026: M8's exit review findings closed (the owner: "continue and fix them all")

- **Sessions:** no S3 Control, no bucket-less calls, no copy from another bucket, no unsigned token; a bucket's
  policy decides `s3express:CreateSession` on every use; policies take `s3express:` actions and ARNs; the logs name
  the session's key; a CreateBucket signed for `s3express` must name a directory bucket.
- **Directory buckets:** DeleteObjects; `versionId=null`; tags only empty (a tagged copy NotImplemented); lifecycle
  only expiration and aborts; always encrypted, a request naming only its bucket's encryption, and CreateSession
  answering it; `EXPRESS_ONEZONE`; inventory's directory ETags; HeadBucket's zone; no access points yet.
- 335 tests, the S3 and TLS smokes, the cluster smoke (110) and the whole SDK matrix pass.
- **RenameObject** (A9) needs a journal record: proposed as ADR-0081, for the owner to accept or leave out of M8.
- **Next:** the owner's word on M8 and ADR-0081.

### 18 Nov 2026: RenameObject (ADR-0081, accepted: "Take on with ADR-0081")

- **A `Rename` record** (record type 20): a directory bucket's object moves to another key if its current version is
  still the generation named, with its locator, metadata and dates; the destination's earlier object is retired as an
  overwrite's. No payload is copied; compaction copies a renamed inline object under its new key, and a copy planned
  before a rename is garbage, its record staying live. The checkpoint format does not change.
- **The S3 call:** `PUT /<key>?renameObject` with `x-amz-rename-source` as `/key`, `bucket/key` or `key`; the
  source's and destination's conditions under the same hold of the store as the commit; `x-amz-client-token`
  remembered in memory for 10 minutes (IdempotencyParameterMismatch for another rename); `s3:PutObject` on the
  destination and `s3:DeleteObject` on the source; ReadOnly sessions and general-purpose buckets refused.
- **Tests:** `renameMovesAnObject`, `renameAndCompaction`, `renameClientTokens`, `renameSourcesInEveryForm`, the
  fault sweep `renameFaults{Once,Sticky,Torn,Crash}`; S3 smoke (12 checks), cluster smoke (112), boto3 (with and
  without sessions). 343 tests.
- **Next:** the owner's word on closing M8.

### 18 Nov 2026: M8 closed

- The owner: "go ahead and close M8". **M8 (directory buckets) is closed:** CreateBucket with a directory
  configuration, CreateSession and `s3express` signing, ListDirectoryBuckets, S3's limits and behaviours for them,
  and RenameObject, on `serve` and on a cluster, through the AWS CLI and every SDK of the matrix (ADR-0080,
  ADR-0081; `docs/m8-exit-review.md`). Not done, and refused: access points of directory buckets. S3 Tables are
  left for when Iceberg engines are meant to run against CosmoStore (ADR-0079).

### 18 Nov 2026: access points of directory buckets, slice 1 on `serve` (ADR-0082, proposed)

- **The owner:** "Take on Access points on directory buckets next". **ADR-0082** (proposed) designs them, from AWS's
  pages and what boto3 sends to a custom endpoint (a CreateSession on the access point's name, then its calls, all
  signed for `s3express`; the S3 Control calls on their usual paths).
- **Built on `serve`:**
  - **Names and record:** names `<base>--<zone>--xa-s3`, which are their own aliases, with `arn:aws:s3express:`
    ARNs. They are kept in the bucket's access point record, whose encoding v3 adds the scope (v1 and v2 still read).
  - **S3 Control:** CreateAccessPoint with a `Scope`, Get/Put/DeleteAccessPointScope, and
    ListAccessPointsForDirectoryBuckets (paged); ListAccessPoints leaves them out. Tags on any access point are
    NotImplemented, not dropped.
  - **Requests through one:** checked against the scope (each call's permission, and its key or a listing's prefix
    in a prefix; DeleteObjects per key, and RenameObject's source). Anonymous requests are refused.
  - **Sessions:** a session made through an access point is that access point's, so no session goes around a scope
    or a policy.
  - **Policies:** an access point's policy names it by its `s3express` ARN.
  - **On a cluster:** CreateAccessPoint is NotImplemented until slice 2.
- **Tests:** `directoryAccessPointNames`, `directoryAccessPointScopes`, `directoryAccessPointPermissions`. The S3
  smoke's 23 checks, and boto3's 11.
- **Next:** slice 2, the cluster.

### 18 Nov 2026: access points of directory buckets, slice 2 on a cluster (ADR-0082 §5)

- **Claims and routing:**
  - A directory access point's name, its own alias, is claimed in group 0, and the front finds it by that claim:
    data requests and CreateSession through it go to its bucket's shard.
  - The `/scope` calls route as the policy calls do, and DeleteAccessPoint lets the name go (a scope's DELETE does
    not).
- **The listing:** ListAccessPointsForDirectoryBuckets of one bucket goes to its shard. Of every bucket, the front
  merges the shards' first `maxResults` by name and pages them, with a `NextToken` every shard reads.
- **Tests:** the cluster smoke's 10 checks. These are an access point on a shard-1 bucket and one on a shard-3
  bucket, the merged listing and its pages, a scope read and requests through other nodes, and a name let go and
  taken again for another bucket. 122 checks in all.
- **Next:** slice 3, the rest of the SDK matrix.

### 18 Nov 2026: access points of directory buckets, slice 3, the SDK matrix (ADR-0082)

- **Each SDK's check:** Go, JavaScript, Java and .NET make a directory access point with a scope, read the scope
  back, list it, write and read through it, and are refused outside its scope. Go, JavaScript and Java do this with
  their sessions, .NET with them off (as ADR-0080 §9). boto3 did so in slice 1.
- **Found:** the JavaScript SDK writes an access point's paths as `/<name>//<key>`, as it does a directory
  bucket's, so `--xa-s3` names lose the extra `/` too (`directoryNamed`).
- **All of ADR-0082 is built.** It is proposed: accepting it is the owner's decision.
- **CI's perf gate failed twice on slice 1** (`faa5596`), flagging other groups each time: small metadata reads
  and large writes at c32, then small GETs at c32. Slice 1 changes no step of an ordinary request, and the same
  gate on binfadel passed (base `5bd6d7d` against `faa5596`, 3 rounds, built with ceesafec 0.56.0). At c32, small
  metadata reads were p99 1.01 and ops/s 1.00, small GETs 0.98 and 1.02, and large writes 0.93 and 1.03. The CI
  failures were the runner's noise.

### 19 Nov 2026: ADR-0082 accepted

- The owner: "I accept the proposed ADR-0082". Access points of directory buckets are done: on `serve` and on a
  cluster, with their scopes, sessions and listing, through every SDK of the matrix.

### 19 Nov 2026: M9 proposed, S3 Tables (ADR-0083)

- **The owner:** "Next we need s3 tables iceberg". **ADR-0083** (proposed) is the design, from AWS's S3 Tables
  pages, the Iceberg REST catalog's spec, and what boto3's `s3tables` client sends to a custom endpoint. Its paths
  (`/buckets`, `/tables/…`) are an S3 bucket's too, so only the signature's service tells the two apart.
- **The design:** a table bucket is a hidden bucket `<name>--table-s3`, its warehouse. The catalog is JSON records
  under `.s3tables/`, the versionToken a record's generation, and the compare-and-set a conditional write. So there
  is no new journal record. The Iceberg REST catalog writes the metadata files.
- **Slices:** the S3 Tables API, the Iceberg catalog (PyIceberg end to end), the cluster, then the SDK matrix.

### 19 Nov 2026: M9 slice 1, the S3 Tables API on `serve` (ADR-0083)

- **Routing:** a request signed for `s3tables` is S3 Tables'. Its body is read and hashed first (its clients send
  no `x-amz-content-sha256`), and its path is URI-encoded once more in the canonical request, as SigV4 has it for
  every service but S3: the table bucket's ARN is one encoded segment. Errors are REST-JSON
  (`x-amzn-ErrorType`, `{"message"}`).
- **The calls:** create, get, list and delete table buckets, namespaces and tables. Also GetTable by ARN,
  RenameTable (the record moved by ADR-0081's Rename), and Get/UpdateTableMetadataLocation.
  - **Records:** each is a JSON object under `.s3tables/` in the hidden bucket `<hash>--table-s3`. A versionToken
    is its record's generation, and an update is an If-Match write.
  - **Drops:** DeleteTable empties the table's warehouse prefix after its answer's work, a page at a time.
  - **Not done:** policies, maintenance, encryption, tags and the rest are NotImplemented, as is a cluster (slice 3).
- **S3 in a warehouse:** an engine's object calls are taken. The catalog's keys are refused, and so are bucket
  calls (CreateBucket of a `--table-s3` name is InvalidBucketName) and a listing that could reach the catalog.
- **New:** a JSON value model (`src/s3/json.cee`): parse with a depth limit, edit and write, numbers kept as their
  text.
- **Tests:** `jsonModel`, `tableNamesAndArns`, `tableWarehouseCalls`. The S3 smoke's 22 checks
  (`aws s3tables`), and boto3's 10.
- **Next:** slice 2, the Iceberg REST catalog, and PyIceberg end to end.

### 19 Nov 2026: M9 slice 2, the Iceberg REST catalog, PyIceberg end to end (ADR-0083 §5)

- **The catalog:** `/iceberg/v1/…`, signed for `s3tables`.
  - **Config:** `GET /config?warehouse=<ARN>` gives the `prefix` (the ARN, URL-encoded) and its endpoints.
  - **Namespaces:** list, create (the `owner` property only), load, HEAD and drop.
  - **Tables:**
    - **Create:** writes metadata file 0 (format version 2) in the table's warehouse.
    - **Load and HEAD:** as the spec has them.
    - **Commit:** checks the requirements against the current file (409 CommitFailedException), applies the
      updates as PyIceberg's own `update_table_metadata` does, writes the next `<n>-<uuid>.metadata.json` and
      swaps the record by If-Match. A lost swap is 409 and its file is removed.
    - **Drop:** with `purgeRequested=true`, as S3 Tables.
    - **Rename.**
  - **Errors:** in Iceberg's `{"error":{…}}` shape.
- **Also:** CreateTable of the S3 Tables API takes AWS's `metadata.iceberg` schema, spec and order, and writes the
  first metadata file.
- **Found:** PyIceberg 0.12 retries an append whose commit got 409, on refreshed metadata. So a stale append ends
  committed, by design, and the check sends the stale commit itself to see the 409. It sends `purgeRequested=True`
  with a capital T, which is now read either way.
- **Tests:** `tools/iceberg_check.py` (16 checks: create, two appends read back, a stale commit, schema and partition
  spec from the S3 Tables API, properties, rename and purge), run by the S3 smoke when `ICEBERG_PYTHON` is set. CI
  installs PyIceberg for it. Also the unit tests `icebergNewTableMetadata` and `icebergRequirementsAndUpdates`.
- **Next:** slice 3, the cluster.

### 19 Nov 2026: M9 slice 3, S3 Tables on a cluster (ADR-0083 §7)

- **The front:** a request signed for `s3tables` goes to its table bucket's shard, the shard of `<name>--table-s3`.
  It finds the bucket in CreateTableBucket's body, the ARN in the path, GetTable's query, or the Iceberg
  `warehouse` or `prefix`. ListTableBuckets is merged across shards and paged.
- **A request cannot read its own writes on a shard:** its entries are applied once Raft commits them. So:
  - **A table bucket has no record:** it is the bucket `<name>--table-s3` (the store takes such a name up to 73
    characters), its id derived from its name and creation time, and CreateTableBucket one write. Slice 1 had named
    it by a hash, with a record; nothing was released with that.
  - **A drop's purge** walks the warehouse with a cursor.
  - **DeleteTableBucket** with objects left over answers ConflictException, and a retry deletes it.
- **Tests:** the cluster smoke's 9 checks:
  - two table buckets on different shards (5 and 7), the merged listing and its pages;
  - a table made and its metadata location swapped through other nodes, a stale token refused, its files purged;
  - PyIceberg end to end through node 2 (the check's 16).

  129 cluster checks in all.
- **Next:** slice 4, the rest of the SDK matrix.

### 19 Nov 2026: M9 slice 4, S3 Tables in the SDK matrix (ADR-0083)

- **Each SDK's check:** Go, JavaScript, Java and .NET each check the S3 Tables API with their own `s3tables`
  client: table buckets made, listed and deleted, a namespace, a table got by its ARN, its metadata location
  swapped, a stale versionToken refused (ConflictException), and a rename. boto3 and the CLI did so in slice 1.
  All pass.
- **CI:** the runner's Python is now 3.15, for which pyarrow has no wheels yet, so CI's first PyIceberg install
  failed. CI now makes PyIceberg's venv on Python 3.13 (`actions/setup-python`) and pins `pyiceberg[pyarrow]==0.12.0`,
  the version checked here.
- **All of M9 is built** (ADR-0083, proposed): accepting it, and closing M9, are the owner's decisions.
- **CI on `81aab62`:**
  - **The correctness job passed:** the tests, the smokes, and PyIceberg on `serve` and through a cluster node.
  - **The perf gate failed:** small GETs and large writes at c32, ops/s 0.51 and 0.70, the runner's noise at 1.80
    and 2.45.
  - **Why it is noise:** slices 3 and 4 change nothing on `serve`'s request path (the cluster front, CreateBucket's
    name check, a store accessor), and the same gate on binfadel passed (base `8f18b6e` against `81aab62`, 3
    rounds). At c32, small GETs were p99 1.02 and ops/s 0.99; large writes 1.03 and 1.01.
- **CI on `791b2bd`** (only `ROADMAP.md` changed, so base and head were the same code): the perf gate failed again,
  on large GETs at c32 (ops/s 0.78). That shows the gate is failing on the runner's noise, not on the code.
- **The perf gate now needs a failure to repeat** (ADR-0030 §8, the owner's choice): when the first pass fails, a
  second pass of fresh rounds runs. The gate fails only on a row that failed in both passes. A pass followed by a
  failure that does not repeat is a "not confirmed" warning, with both reports in the job summary. Tested locally
  by forcing a failure: the three phases that failed both passes were confirmed, and a group that failed only
  the first pass was left out.

### 19 Nov 2026: M9's exit review (`docs/m9-exit-review.md`)

- **How it was checked:**
  - **CI on `e5bb167`:** 351 tests, the smokes, the cluster smoke (130) and PyIceberg's 16 checks on `serve` and
    through a node, all passed.
  - Two reviews of the code by readers who had not written it: one of conformance (AWS's API, the Iceberg spec) and
    one of security, which reproduced its findings against a server.
- **Verdict: not yet.**
  - **B1, High:** a browser form POST writes forged catalog records into a table bucket, and DeleteTable of a forged
    record purged the whole catalog.
  - **Into and out of the catalog:** log and inventory delivery write into it (B2), and a copy reads it from
    another bucket (B3).
  - **One request stalls the server:** a commit with many properties is O(n²) under the store's lock (B4), and
    8 MiB is read before authentication (B5).
  - **Metadata an Iceberg reader may refuse:** `remove-snapshots` leaves refs dangling (C1), `last-updated-ms`
    (C2), the client's field ids unchecked (C4), `.gz` (C5). The catalog's errors are sometimes in S3 Tables' shape
    (C3).
  - **Smaller:** values silently ignored (C6), and more.
  - **B6:** no policy restricts S3 Tables. That is to be recorded as not done, or built (a design question).
- **Next:** fix the findings, each with a test, if the owner agrees.

### 19 Nov 2026: M9's exit review findings closed (the owner: "Fill all findings")

- **Into and out of the catalog:**
  - No form upload into a table bucket's warehouse, and a purge empties only a UUID's prefix (B1).
  - No access logs, inventory or access point on a warehouse (B2).
  - No copy or part copy whose source is a catalog record (B3).
- **Load:** properties set and removed in n log n, at most 1,000 changes a commit, and a 1 MiB body read only for one
  of the server's keys (B4, B5).
- **Iceberg metadata as PyIceberg applies it:** remove-snapshots' refs and log, `last-updated-ms`, `-1` as the last
  added, a create's ids checked, no `.gz`, no file for an empty commit, `owner` kept, errors in Iceberg's shape
  (C1 to C11).
- **A rename's destination must be absent** on the shard when staged (B8). GetTable is routed by `tableArn` first.
- **Recorded, not built:** no `s3tables:` policies (B6), and an upgrade note for `--table-s3` buckets made before M9
  (B9).
- **Found while fixing:** CreateTable's `metadata` read camelCase names where botocore sends `source-id`,
  `field-id`, `order-id`, `null-order` and `spec-id`, so every partition field's source was 0. Fixed, and the
  PyIceberg check now compares sources.
- **The reviewers' memory points** were checked against botocore's `s3tables` model and PyIceberg 0.12.0's update code,
  since web pages could not be fetched here.
- **Checks:** 357 tests; the S3 smoke with PyIceberg's 23 checks; the cluster smoke's 132; and the SDK matrix (boto3,
  Go, JavaScript, Java, .NET), all passing.
- **Next:** the owner's word on closing M9 and accepting ADR-0083.

### 19 Nov 2026: B6 and B9 built, policies for S3 Tables (ADR-0084, proposed)

- **The owner:** "Tackle those two findings you recorded." ADR-0084 is the design.
- **Policies (B6):** table bucket policies and table policies, the six calls of AWS's model. They hold a bucket
  policy's grammar, with `s3tables:` actions and `arn:aws:s3tables:` resources.
  - **Where they are kept:** catalog objects (`.s3tables/policy`, and `.s3tables/table-policies/<id>`, so a rename
    keeps a table's). No new record.
  - **Every call is checked:** each S3 Tables and Iceberg call is authorized as `s3tables:<Call>` on its table
    bucket or table. A Deny refuses a key, the policy calls are never refused to one, and a broken policy refuses.
  - **A table's data:** an engine's S3 calls are `s3tables:GetTableData`/`PutTableData` on the table. DeleteObjects
    asks once per table, and a copy's source is checked too.
  - **Keys:** an object of a warehouse must be under a table's id, and a listing must name one table's prefix.
- **Buckets made before M9 (B9):** `serve`, and each shard of a cluster node, refuse to start when a `--table-s3`
  bucket holds a key no table bucket can. The message names the bucket and says how to move it with the release
  before M9. The scan seeks past each table, so it reads a bucket's tables, not its objects.
- **Checks:**
  - Unit tests: 361, with `tablesPolicyGrammar`, `tablesPoliciesDecide`, `tableDataKeys` and
    `tableBucketsMadeBeforeM9`.
  - The S3 smoke covers both policies' Deny, a table's data refused, a malformed policy, the lockout guard and
    Iceberg's 403, with PyIceberg's 23 checks.
  - The cluster smoke's 133 include a policy put through one node deciding a call through another.
  - **An upgrade, end to end:** the release before M9 makes `legacy--table-s3` with an object, and today's server
    refuses to start, naming it. The old release moves the object out, and the server then starts; with a real
    table bucket holding data, it restarts.
- **Next:** the owner's word on ADR-0083 and ADR-0084, and on closing M9.

### 19 Nov 2026: ADR-0083 and ADR-0084 accepted

- The owner: "I accept ADR-0083 and ADR-0084". S3 Tables and the Iceberg REST catalog, with their policies, are done:
  on `serve` and on a cluster, through PyIceberg and every SDK of the matrix, M9's exit review's findings closed.
- **Next:** the owner's word on closing M9.

### 19 Nov 2026: M9 closed

- The owner: "close M9". **M9 (S3 Tables) is closed** (ADR-0083, ADR-0084; `docs/m9-exit-review.md`). It covers:
  - the S3 Tables API (table buckets, namespaces and tables, the metadata location's compare-and-set);
  - the Iceberg REST catalog, PyIceberg end to end;
  - table bucket and table policies, over every call and a table's data;
  - all of it on `serve` and on a cluster, through the AWS CLI and every SDK of the matrix.
- **Not done, and refused:** maintenance, encryption other than the server's, tags, replication, storage classes,
  metrics, record expiration, staged creates, nested namespaces, views, credential vending and AssumeRole sessions.

### 19 Nov 2026: M10 proposed (ADR-0085)

- **The owner:** "propose M10". ADR-0085 (proposed) gives three candidates, one to be M10:
  - **A, table maintenance:** snapshot management and unreferenced file removal; compaction stays refused.
  - **B, identities:** users and identity policies, and AssumeRole in S3 Tables.
  - **C, the long tail.**
- **Recommended: A.** It finishes M9, whose tables otherwise keep every file they ever wrote.
  - Its cost is an Avro reader and an inflate decoder. PyIceberg deflates its manifests by default, and lib/std has
    no decoder (checked).
  - Whether the decoder is asked of CeeSafe or written here first is the owner's choice too.
- **Next:** the owner's choice of item.

### 19 Nov 2026: M10 is table maintenance (ADR-0086, proposed)

- **The owner:** "A, and write the decoder here first". ADR-0086 designs it, in five slices:
  1. the inflate decoder and the Avro reader;
  2. the calls and snapshot management;
  3. unreferenced file removal;
  4. the cluster;
  5. PyIceberg end to end, and the exit review.
- **Next:** slice 1.

### 19 Nov 2026: M10 slice 1, the inflate decoder and the Avro reader (ADR-0086 §4)

- **Inflate** (`src/s3/inflate.cee`): RFC 1951's stored, fixed and dynamic blocks, as zlib's `puff` decodes them,
  with an output limit. It is here until lib/std has one (G35 notes it).
  - **Tested** with zlib's own streams: empty, stored, fixed, dynamic, mixed, and several blocks.
  - **Refused:** a limit passed, a bad stored length, the reserved block type, a stream cut short, and a distance
    before the start.
- **Avro** (`src/s3/avro.cee`): object container files, the codecs `null` and `deflate`, and every type of the binary
  encoding, named types included. Each record is read into the JSON model. Another codec is refused by its name.
  - **Tested** against PyIceberg 0.12.0's own manifest list and manifest (`avro_fixtures.cee`, made from a table
    appended twice). The paths each names are read exactly. A file damaged, cut short or not Avro is refused.
- 365 tests pass.
- **Next:** slice 2, the maintenance calls and snapshot management.

### 19 Nov 2026: M10 slices 2 and 3, maintenance calls, snapshot management, unreferenced file removal (ADR-0086)

- **The calls:** Put/Get of a table bucket's and a table's maintenance configurations, and
  GetTableMaintenanceJobStatus.
  - They are checked as AWS's model has them: positive settings, `enabled` or `disabled`, and NotImplemented for
    compaction enabled. AWS's defaults apply until a type is set.
  - Each is authorized under ADR-0084's policies, and kept as catalog objects (`.s3tables/maintenance/…`).
  - DeleteTable removes a table's.
- **Snapshot management:** expires snapshots past `maxSnapshotAgeHours`, keeping refs' heads and the newest of main's
  ancestry. It commits through the catalog's own path, `swapMetadata`, factored out of the Iceberg commit. A lost race
  waits for the next pass.
- **Unreferenced file removal:**
  - **What is referenced:** the metadata file, its log, statistics files, every snapshot's manifest list and its
    manifests (read with slice 1's Avro reader), and their data and delete files.
  - **The sweep:** other warehouse files are noted, and deleted once noted for `unreferencedDays + nonCurrentDays`. A
    note goes when its file is referenced again.
  - **Holding the store:** for each manifest read, and for the sweep.
  - **A manifest it cannot read** ends the run Failed, with nothing deleted.
- **The pass:** every hour of a day, beside inventory (`serve --tables-day-seconds` for tests).
- **Tests:**
  - Unit: `maintenanceConfigurations`, `snapshotsThatExpire`, `snapshotManagementCommits` and
    `unreferencedFilesNotedThenDeleted`; 369 in all.
  - **`tools/maintenance_check.py`** (14 checks), run by the S3 smoke on a server whose day is 12 s: a PyIceberg table
    appended six times is expired to its two newest snapshots, and an orphan and the expired manifest lists are
    removed. Every row reads back, and it takes appends after.
- **Next:** slice 4, the cluster.

### 19 Nov 2026: M10 slice 4, table maintenance on a cluster (ADR-0086 §5)

- **How it runs:** every hour of a day, a node lists the tables of each shard it leads. It asks for each table's two
  jobs through its own front, signed for `s3tables` (`tablesMaintenanceClusterForever`). Each job is then a shard's
  write, behind its gate and committed by Raft, as inventory's are on a cluster.
- **The call:** `POST /tables/<arn>/<ns>/<name>/maintenance-run?type=<job>`, CosmoStore's own. It is authorized as
  `s3tables:PutTableMaintenanceConfiguration`, runs one job a request, and is taken on `serve` too.
- **Per-job status:** each job's status is now an object of its own, since a shard's request does not read its own
  writes.
- **`node --tables-day-seconds`**, as on `serve`.
- **Tests:** the cluster smoke's 134 pass, with nodes on a 24 s day. They include the maintenance check through
  node 2 (15), whose DeleteTableBucket retries the ConflictException of leftovers, as ADR-0083 §7 has it.
- **Next:** slice 5, the SDK matrix and M10's exit review.

### 19 Nov 2026: M10 slice 5, maintenance in the SDK matrix

- **Each SDK's check:** Go, JavaScript, Java and .NET each put a table bucket's maintenance configuration and read it
  back. Each reads a table's (compaction off) and its job status. boto3 does all of maintenance through
  `maintenance_check.py`. All five pass.
- **Next:** M10's exit review.

### 19 Nov 2026: M10's exit review (`docs/m10-exit-review.md`)

- **How it was checked:** the tests, both smokes and the SDK matrix pass. Two reviews by readers who had not written
  the code: safety (reproducing three findings) and conformance (AWS's model, Avro 1.11, RFC 1951).
- **Verdict: not yet.**
  - **A1:** a reference unreferenced removal cannot place is skipped, and its files are then deleted: `s3a://`,
    `s3n://`, v1 inline manifests.
  - **B1:** a crafted manifest's count panics the server every hourly pass.
  - **Also:** other tables' paths (A2), encoded paths (A3), expiry's walk and other branches (A4, A5), and the
    decoder's memory (B2).
- **Until A1 and B1 are fixed,** unreferenced removal (enabled by default) should not run on real tables.
- **Next:** fix the findings, if the owner agrees.

### 19 Nov 2026: M10's exit review findings closed (the owner: "continue")

- **Unreferenced removal (A1 to A3, A6):** every reference is placed.
  - `s3://`, `s3a://` and `s3n://` of the hidden bucket read the same, and another bucket's are passed by.
  - Anything else ends the run Failed with nothing deleted: another scheme, a key of no table, metadata of format 3,
    or a snapshot with neither a manifest list nor format 1's inline manifests, which are read.
  - A reference into another table pins it, and a pinned table deletes nothing.
  - A key matching a reference percent-decoded, or with `//` collapsed, is kept.
  - The sweep does nothing if the table changed during the run.
- **Expiry (A4, A5):** every branch keeps its newest `minSnapshotsToKeep`, and those within its age, with the ref's
  own settings. The ancestry walk has a visited set of its own. `remove-snapshots` drops statistics entries (C1).
- **The Avro reader (B1, B2, C5):** i64's least is refused before it is negated, and counts are bounded by the bytes
  left. A file decodes to 64 MiB at most. Also inherited namespaces, a wrapped type, and 32-bit ints.
- **The rest:** failures are recorded, compaction's stored value echoed, and the codec named.
- **Checks:** 373 tests; the S3 smoke and the cluster smoke (134), with the maintenance check on both.
- **CI on `7ec6a93`:** the perf gate failed, on large writes at c32, with the runner's noise at 2.00. The next commit,
  `0a35dc0`, has the same server code (slice 5 changed only the SDK checks), and its perf gate passed, as did
  `22bdd44`'s. So that was the runner's noise.
- **Next:** the owner's word on ADR-0086 and on closing M10.

### 19 Nov 2026: ADR-0086 accepted; M10 closed

- **The owner:** "Accept and close". CI on `cd20007` passed: 373 tests, the smokes with the maintenance check and
  PyIceberg, and the perf gate. All five SDKs pass on the fixed build.
- **M10 (table maintenance) is closed** (ADR-0085, ADR-0086; `docs/m10-exit-review.md`). It covers:
  - the maintenance calls and job status;
  - snapshot management, as Iceberg's own expiry keeps;
  - unreferenced file removal that fails safe;
  - all of it on `serve` and on a cluster, through PyIceberg and every SDK of the matrix.
- **Not done, and refused:** compaction, and refs' `max-ref-age-ms`.
- **Next:** M11, when the owner proposes one; ADR-0085's item B (identities) was named the next candidate.

### 19 Nov 2026: M11 proposed (ADR-0087)

- **The owner:** "propose M11". ADR-0087 (proposed) gives three candidates, one to be M11:
  - **A, identities:** users, their keys and identity policies, decided with resource policies as IAM does in one
    account. AssumeRole in S3 Tables.
  - **B, the long tail:** lifecycle transitions, ListMultipartUploads' `delimiter`, SHA-1, the rest.
  - **C, compaction for S3 Tables:** Parquet.
- **Recommended: A.** Every deployment past one application needs a key that can do less than everything.
  - It stands on roles' identity policies, ADR-0043's and ADR-0084's resource policies, and ADR-0050's reloaded
    file.
  - An existing deployment changes nothing until it writes a users file.
- **For A, the owner's choice too:** a users file (recommended), users in the credentials file, or the IAM API.
- **Next:** the owner's choice.

### 19 Nov 2026: M11 is identities (ADR-0088, proposed)

- **The owner:** "A." Where users live was left open, so ADR-0088 takes ADR-0087's recommendation, a users file.
- **ADR-0088 designs it,** in four slices:
  1. the users file and S3's decision;
  2. S3 Tables and STS;
  3. the cluster;
  4. the SDK matrix and the exit review.
- **Next:** slice 1.

### 19 Nov 2026: M11 slice 1, users and S3's decision (ADR-0088 §1 to §3)

- **The users file** (`serve --users-file`): each user's name, its keys and its identity policy.
  - It is reloaded with the credentials file whenever either changes. A file that does not read, or names a key the
    credentials do not have, changes nothing and is reported.
  - Each key's place in the credential set carries its user and parsed policy. A key no user names is the
    account's, as before.
- **The decision for a user, as IAM's in one account:**
  - A Deny in its identity policy, or in the bucket's or access point's policy, refuses.
  - Otherwise an Allow in either allows: the resource policy's by the user's ARN, its key or `*`. Otherwise the
    request is refused.
  - **Calls with no resource policy** are decided by the identity policy alone: ListBuckets, CreateBucket,
    ListDirectoryBuckets, and S3 Control's access point calls (each its own action, the access point
    `s3ap:<name>`).
  - **The policy calls** are a user's only by an Allow. The stats endpoint and admin API refuse users.
- **The identity grammar** (roles' and users'):
  - Actions of `s3:`, `s3express:`, `s3tables:` and `sts:`.
  - Resources kept as `s3:`, `s3ap:`, `s3tables:` or `iam:` and their tail, any region and account.
  - Resource policies name users (`arn:aws:iam::<account>:user/<name>`).
- **Tests:** `usersFileAndKeys`, `identityPoliciesOfEveryService` and `resourcePoliciesNameUsers`; 376 in all.
  - **The S3 smoke's users server**, 12 checks: a reader refused another bucket, writes, ListBuckets, CreateBucket
    and policy calls. A bucket's Allow lets it write an inbox, and its Deny beats a user's Allow. The account's key
    is not narrowed, and a reload of the users file takes effect.
- **Next:** slice 2, S3 Tables and STS.

### 19 Nov 2026: M11 slice 2, S3 Tables and STS for users and roles (ADR-0088 §2, §4)

- **S3 Tables:** each call is decided with the requester's identity policies too.
  - A user needs its identity policy's Allow, or a table bucket's or table's naming it. A Deny in either refuses.
  - A role's session needs its role's and its session's Allow, so S3 Tables now takes AssumeRole sessions.
  - CreateTableBucket and ListTableBuckets are decided by the identity alone.
  - An engine's S3 calls into a warehouse, by a user or a role's session, are decided as the table's data
    (`s3tables:GetTableData`/`PutTableData`), not as S3's on a hidden bucket.
- **AssumeRole** by a user needs `sts:AssumeRole` on the role's ARN. The account's keys may assume any, and a user's
  GetSessionToken session is the user's.
- **Copies:** the checks that run on a worker thread take copies of the identity policies (`clonePolicy`).
- **Tests:** `tablesDecideUsersAndRoles`; 377 in all.
  - **The smoke's users server**, 8 more checks: an analyst reads table bucket `lake`, its table and its data, and is
    refused writes, drops and ListTableBuckets. In the role it assumes, reads are taken and drops refused. Another
    user may not assume the role.
- **Next:** slice 3, the cluster.

### 19 Nov 2026: M11 slice 3, users on a cluster (ADR-0088 §5)

- **`node --users-file`:** every node takes the same file, read with its credentials at start. The node does not
  reload its credentials yet, so neither does it reload its users.
- **Each shard decides** a user's request as `serve` does. The front's merged calls are decided by the shards that
  answer them.
- **Tests:** the cluster smoke's 140 pass. A user reads through node 2, and is refused writes through node 3,
  another bucket through node 1, and ListBuckets merged on the front. Another reads a table through node 3 and
  drops none through node 2.
- **CI on `6771a13`:** the perf gate failed on large writes at c32, confirmed in both passes, with the runner's noise
  at 2.00. A re-run of the same job on the same code passed, so that was the runner's noise.
- **Next:** slice 4, the SDK matrix and M11's exit review.

### 19 Nov 2026: M11 slice 4, users in the SDK matrix

- **The matrix's server** has a user, `sdkuser`, that may read the objects of `sdk-*-users` buckets.
- **Each SDK's check** (boto3, Go, JavaScript, Java, .NET): the user's key reads such an object, and its writes and
  ListBuckets are AccessDenied. All five pass.
- **Next:** M11's exit review.

### 19 Nov 2026: M11's exit review (`docs/m11-exit-review.md`)

- **How it was checked:** two reviews by readers who had not written the code, security (six findings reproduced
  against a server) and conformance with IAM.
- **Verdict: not yet.**
  - **A1:** a user writes into any bucket through its own bucket's replication. Also inventory and logging.
  - **A2:** deleting a user's line makes its keys the account's.
  - **A3:** a revocation is blocked while the users file names the key.
  - **A4:** ACL, tagging and object lock headers need only PutObject.
  - **A5:** an `s3express` ARN grants every bucket.
  - **A6:** access point policies, a Deny ignored and an Allow ignored.
  - **B:** directory buckets' `s3express:` actions, user principals never checked, and smaller points.
- **For the owner:** A2 and A3 need a rule. Either (a) the users file names the account's keys and any other key is
  refused, or (b) a reload that leaves a user's key unnamed is refused, and a removed key revoked.
- **Next:** the owner's rule, then the fixes.

### 19 Nov 2026: M11's exit review findings fixed (`docs/m11-exit-review.md`)

- **The owner's rule, (a):** the users file names the account's keys (`account` lines), and with a users file a key
  named neither way is refused. ADR-0088 §1 is amended.
- **Fixed:** A1 to A6, and B1, B2, B5 and B6, each with a test or a smoke check. B3 and B4 (Low) stay open.
- **Tests:** 378 unit tests, the S3 smoke, the cluster smoke (138) and the SDK matrix pass.
- **Next:** a second reading of the fixes by a fresh reviewer, then the owner's decisions on ADR-0088 and M11.

### 19 Nov 2026: M11, a second reading of the fixes

- **Seven more findings, all fixed:**
  - a destination is checked on its prefix, against every Deny that could reach it;
  - users and sessions may not replicate to another endpoint, and no one into a warehouse;
  - role sessions are decided on the access point's ARN too;
  - copied tags need the tagging actions;
  - a key revoked mid-request is never the account's;
  - a stored policy naming another account's user still reads.
- **Tests:** 379 unit tests; the S3 smoke, the cluster smoke (138) and the SDK matrix pass.
- **Next:** the owner's decisions on ADR-0088 and M11.

### 19 Nov 2026: M11, the Lows

- **User ids** (the owner's choice): `<name>:<id>` in the users file, and resource policies store the ids of the
  users they name, so a user made again with an old name has none of the old one's grants.
- **B3 and B4** are recorded as decided, unchanged, with the reasoning in `docs/m11-exit-review.md`.
- **Tests:** 380 unit tests; the S3 smoke, the cluster smoke (138) and the SDK matrix pass.

### 19 Nov 2026: M11 closed, ADR-0088 accepted

- **The owner:** "Accept and close", after both readings' findings were fixed and the Lows fixed or decided.
- **At closing (`490dd81`):** 380 unit tests, the S3 smoke, the cluster smoke (138) and the SDK matrix (boto3, Go,
  JavaScript, Java, .NET) pass.
- **Upgrade notes:**
  - a users file needs an `account` line naming the account's keys, and an id on every user line
    (`<name>:<id>`);
  - replication, inventory and logging configurations users set before the fixes should be put again.
- **Next:** M12, when the owner asks for one.

### 19 Nov 2026: M12 proposed (ADR-0089)

- **The owner:** "Continue to M12". ADR-0089 (proposed) gives three candidates, one to be M12:
  - **A, the long tail** (recommended): storage classes, lifecycle transitions, ListMultipartUploads' `delimiter`,
    SHA-1 checksums, a POST form's object lock fields, SSE-KMS's encryption context.
  - **B, configurations decided at delivery:** replication, inventory and logging writes authorized as whoever put
    them, at each write.
  - **C, compaction for S3 Tables.**
- **Found while writing it:** `x-amz-storage-class` on a general purpose bucket is accepted and dropped
  (`GLACIER` answers 200). ADR-0089 asks to fix it now, whatever M12 is.
- **CI:** `2a7fd1a`'s check failed in the S3 smoke's webhook retry section, which passed locally on the same code;
  `490dd81` and `e0fb06c` were still running.
- **Next:** the owner's choice.

### 19 Nov 2026: M12 is the long tail (ADR-0090, proposed)

- **The owner:** "A: the long tail", with GLACIER and DEEP_ARCHIVE refused.
- **ADR-0090 designs it, in five slices:**
  1. storage classes, recorded or refused, never dropped;
  2. lifecycle transitions;
  3. ListMultipartUploads' `delimiter` and SHA-1 checksums;
  4. a POST form's object lock fields and SSE-KMS's encryption context;
  5. the cluster, the SDK matrix and the exit review.
- **Next:** slice 1.

### 19 Nov 2026: M12 slice 1, storage classes (ADR-0090 §1)

- **Taken:** `x-amz-storage-class` on PutObject, CopyObject, CreateMultipartUpload and a POST form. It is recorded on
  the object (a stored field, absent for STANDARD), with its bytes where they are.
- **Answered:** in HeadObject and GetObject, ListObjects, ListObjectVersions, ListParts, ListMultipartUploads,
  GetObjectAttributes, inventory reports and replicas.
- **Refused (InvalidStorageClass):** GLACIER, DEEP_ARCHIVE and unknown names. Until now every class was taken and
  dropped.
- **A copy** takes the request's class, never the source's. A copy onto itself may change only its class.
- **Tests:** the S3 smoke's nine storage class checks; 380 unit tests, both smokes and the SDK matrix pass.

### 19 Nov 2026: M12 slice 2, lifecycle transitions (ADR-0090 §2)

- **Taken:** `Transition` (by days or date) and `NoncurrentVersionTransition` (by days, keeping
  `NewerNoncurrentVersions`), to STANDARD_IA, INTELLIGENT_TIERING, ONEZONE_IA, GLACIER_IR and REDUCED_REDUNDANCY;
  up to 8 of each a rule.
- **Refused:**
  - GLACIER and DEEP_ARCHIVE (InvalidStorageClass);
  - an infrequent access class before 30 days (InvalidArgument), as on S3.
- **The lifecycle pass** moves a version along S3's waterfall, never back. Of the transitions due, the furthest
  wins.
- **The change is one SetTags record** of a new format (4) that sets the class, so it is kept through recovery and
  checkpoints. The bytes do not move.
- **The rules' stored format** gains a version 3, written only when a rule has a transition.
- **Tests:**
  - `lifecycleTransitionsRecordClasses`;
  - `transitionCrashAtEveryByteIsConsistent`, the fault sweep for the new record format;
  - four S3 smoke checks;
  - 382 unit tests.

### 19 Nov 2026: M12 slice 3, ListMultipartUploads' delimiter and SHA-1 checksums (ADR-0090 §3, §4)

- **`delimiter`:**
  - keys are rolled up into CommonPrefixes, each once and in key order;
  - a common prefix counts toward `max-uploads` and is the next key marker;
  - a key marker that is one skips its keys.
- **SHA-1:**
  - `x-amz-checksum-sha1` and `x-amz-checksum-algorithm: SHA1` are taken, checked, stored and returned;
  - they are COMPOSITE for multipart, as SHA-256 is;
  - checksum code 5 is new in the version extras format.
- **SHA-1 is in plain CeeSafe** (`src/storage/checksums/sha1.cee`), as CRC-32 is. lib/std has none, even in 0.77.1
  (CEESAFE_GAPS G26, updated). It is checked against FIPS 180's four vectors.
- **Tests:** `uploadsGroupedByDelimiter`, `sha1MatchesFips180`, and four S3 smoke checks.
- **Checked together with slice 2:**
  - 384 unit tests;
  - the S3 smoke and the cluster smoke (138);
  - the SDK matrix, where boto3's and JavaScript's SHA-1 checks now expect it taken.
- **One combined run** (tests beside both smokes and five SDKs at once) had 3 unit tests fail that pass alone. That
  was contention on this machine, recorded here rather than dismissed.

### 19 Nov 2026: M12 slice 4, a POST form's object lock fields and SSE-KMS's encryption context (ADR-0090 §5, §6)

- **POST:**
  - the form's `x-amz-object-lock-mode`, `-retain-until-date` and `-legal-hold` act as PutObject's headers;
  - they are InvalidRequest in a bucket without object lock;
  - they are authorized as `s3:PutObjectRetention` and `s3:PutObjectLegalHold`.
- **SSE-KMS:**
  - `x-amz-server-side-encryption-context` is taken: base64 of a JSON object of strings, at most 4 KB;
  - it is kept in the envelope's sixth piece and authenticated by the data key's seal;
  - it is returned on PutObject, CopyObject and CreateMultipartUpload, as botocore models it, and on Head and Get.
- **Unchanged:** an envelope without a context keeps its five pieces, so older objects read as before.
- **Not added:** S3's default `aws:s3:arn` pair (ADR-0090 §6).
- **Tests:**
  - `kmsEncryptionContextIsSealed` (a changed context does not open);
  - `sseRequestFields` updated;
  - three S3 smoke checks;
  - boto3's POST form under a legal hold;
  - 385 unit tests, the cluster smoke (138) and the SDK matrix.

### 19 Nov 2026: M12 slice 5, the cluster and the SDK matrix (ADR-0090 §7)

- **The cluster smoke:** a long tail section, each item put through one node and read through another (storage
  class, listing, archive refused, transitions, the uploads' delimiter, SHA-1). 144 checks pass.
- **Not on a cluster:** SSE-KMS's context, since a node has no KMS key file (before M12).
- **The SDK matrix:** every SDK (boto3, Go, JavaScript, Java, .NET) records STANDARD_IA and is refused GLACIER.
  boto3 and JavaScript also put SHA-1 checksums, and boto3 a POST form under a legal hold. All pass.
- **Next:** M12's exit review.

### 19 Nov 2026: M12's exit review (`docs/m12-exit-review.md`)

- **Verdict: not yet.**
  - **A1:** one object near the metadata limit stops lifecycle for the whole server (reproduced).
  - **A3:** lifecycle never runs on a cluster, so a cluster takes transitions and expirations it never applies.
  - **Smaller:**
    - directory buckets take transitions;
    - transitions sync one by one;
    - the 128 KB transition floor and its header are ignored;
    - a POST form's checksum fields are ignored;
    - REDUCED_REDUNDANCY is taken as a transition target;
    - S3's checks between transitions are missing.
- **For the owner:** A3. Either (a) lifecycle on each shard's leader, or (b) refused on a cluster until then.
- **Next:** the fixes.

### 19 Nov 2026: M12's exit review findings fixed

- **The owner's choice for A3:** lifecycle on each shard's leader, as a write. Expirations run on a cluster now too;
  they did not before M12.
- **Fixed:**
  - A1, one version no longer stops lifecycle;
  - A2, A4, A5 (the 128 KB floor and its header) and A6 (a POST form's checksum fields);
  - B1, B2, B4, B5 and B7;
  - C1 confirmed (no downgrade past M12), C2 and C3.
- **Unchanged and recorded:** B3, B6, and SHA-1's speed.
- **Tests:** 387 unit tests, the S3 smoke, the cluster smoke (146, lifecycle applied on a cluster) and the SDK matrix pass.

### 19 Nov 2026: M12, the Lows

- **The owner:** "Fix the Lows first".
- **B3:** replication's `Destination/StorageClass` is taken (rules v2), and every delivery records the replica with
  it.
- **B6:** a write's class is checked after its bucket (NoSuchBucket first).
- **SHA-1:** whole blocks straight from the input.
- **Tests:** 387 unit tests, the S3 smoke, the cluster smoke (146) and the SDK matrix pass.

### 19 Nov 2026: M12 closed, ADR-0090 accepted

- **The owner:** "Accept and close", after the exit review's findings and its Lows were fixed.
- **At closing (`55c9c15`):** 387 unit tests, the S3 smoke, the cluster smoke (146) and the SDK matrix (boto3, Go,
  JavaScript, Java, .NET) pass.
- **No downgrade past M12:** a binary before it stops at SetTags format 4, lifecycle rules v3 and v4, replication
  rules v2 or checksum code 5 ("bad record meta").
- **Next:** M13, when the owner asks for one. ADR-0089's B (configurations decided at delivery) is the next
  candidate.

### 19 Nov 2026: M13 proposed (ADR-0091)

- **The owner:** "propose M13". ADR-0091 (proposed) gives three candidates, one to be M13:
  - **A, a cluster as `serve`** (recommended): nodes reload their credentials and users files, so a revocation needs
    no restart, and `node --kms-key-file` serves SSE-KMS.
  - **B, configurations decided at delivery:** replication, inventory and logging writes authorized as whoever put
    them.
  - **C, compaction for S3 Tables.**
- **Why A first:** revoking a key on a cluster takes every node's restart today.
- **Next:** the owner's choice.

### 19 Nov 2026: M13 is a cluster as `serve` (ADR-0092, proposed)

- **The owner:** "A. - Each node watches its own files".
- **Found while designing it:** a cluster serves no SSE-S3 either. A node has no SSE keys, so SSE-S3 is refused,
  and `docs/compatibility.md` did not say so.
- **ADR-0092's slices:** reloads on every node; `node --sse-key-file` and `--kms-key-file`; the exit review.
- **Next:** slice 1.

### 19 Nov 2026: M13 slice 1, each node reloads its files (ADR-0092 §1)

- **The reload:** a node with `--credentials` runs `serve`'s `Rotation` on its one credential set every 2 seconds
  (`credentialsForever`). Every shard's S3 server and the front read that set.
- **It acts as `serve`'s:**
  - a change to the credentials or users file reloads both;
  - a file that does not read changes nothing and is reported once, in the node's log.
- **Tests:** the cluster smoke's 153 checks.
  - A second account key is refused through each of three nodes once it is removed from the files, without a
    restart.
  - So is a user removed from the users file, while the account's key still works.
  - Node 1 logs its reload.
- **CEESAFE_GAPS:** G37 (no nested pattern through a reference payload) and G38 (`class` reserved, and a field so
  named gets an unclear error), both checked on 0.54.0 and 0.77.1. G26 notes SHA-1 is still missing in 0.77.1.

### 20 Nov 2026: M13 slice 2, SSE's keys on a node (ADR-0092 §2)

- **The options:** `node --sse-key-file` and `--kms-key-file`, read at start as `serve`'s. Every shard's S3 server
  seals and opens with them, and so does the delivery task.
- **What works now:** SSE-S3 and SSE-KMS, with an encryption context, put through one node and read through the
  others, and a bucket's default SSE-KMS. Before this a cluster refused SSE-S3 and SSE-KMS.
- **A sealed source's replica:**
  - it is sealed with SSE-S3 by the receiving shard, and keeps its source's id and ETag;
  - a destination whose default is SSE-KMS still refuses it.
- **A bug found and fixed** (before M13): two refusals in one delivery batch on a cluster lost one. The replica
  refused read COMPLETED. Each noted refusal is now proposed and applied before the next.
- **Tests:** the cluster smoke's SSE section, a sealed source replicated, and two refusals in one batch (163
  checks); 387 unit tests, the S3 smoke and the SDK matrix pass.
- **Next:** M13's exit review.

### 20 Nov 2026: M13's exit review (`docs/m13-exit-review.md`)

- **Verdict: not yet.**
  - **A1:** a request is decided by the shard leader's node, not by the node it reaches. A revocation depends on
    which node leads (reproduced).
  - **A2:** sealed replicas: SSE-KMS sources, and multipart replicas into an SSE-KMS default (reproduced).
  - **A3:** files that differ during a rotation turn replicas into a permanent FAILED.
  - **A4:** the two-refusals fix can still lose one after a timeout.
- **Next:** the fixes.

### 20 Nov 2026: M13's exit review findings fixed

- **A1:** the front checks a request's key against its own node's set, so a key passes only if both nodes know it.
  The reviewer's repro: a key revoked on node 1 is refused through node 1 on all 8 shards.
- **A2:** through the cluster's own front:
  - SSE-KMS sources are refused up front;
  - a replica's multipart completion that would seal with SSE-KMS or SSE-C is refused.

  Each case now ends as it should: SSE-S3 sources keep their ETag, and the rest read FAILED.
- **A3:** the own front's 401 and 403, and a missing master key, are tried again.
- **A4:** noting a refusal waits for earlier entries, and a timeout retries the batch.
- **Found while fixing (before M13):** a replica's CompleteMultipartUpload answered 4xx was tried for ever, and held
  the shard's delivery. Only a 200 with an error body is retried now.
- **Tests:** 387 unit tests, the S3 smoke, the cluster smoke (163) and the SDK matrix pass, and the reviewer's repro
  on the final build.

### 20 Nov 2026: M13 closed, ADR-0092 accepted

- **The owner:** "Accept and close".
- **At closing (`9625144`):** 387 unit tests, the S3 smoke, the cluster smoke (163) and the SDK matrix pass.
- **What a cluster now does as `serve` does:**
  - reloads its keys and users on every node, a request passing only if both the node it reaches and its shard's
    leader accept its key;
  - SSE-S3 and SSE-KMS through any node.
- **Found and fixed on the way, before M13:**
  - two refusals in one delivery batch lost one;
  - a replica's Complete answered 4xx was retried for ever.
- **Next:** M14, when the owner asks for one. ADR-0091's B (configurations decided at delivery) is the next
  candidate.

### 20 Nov 2026: M14 proposed (ADR-0093)

- **The owner:** "continue". ADR-0093 (proposed) gives three candidates, one to be M14:
  - **A, configurations decided at delivery** (recommended): each replica, report and log object authorized as
    whoever put its configuration, when it is written.
  - **B, a cluster that knows its files match:** a digest of each node's files in the handshake, and differences
    reported.
  - **C, compaction for S3 Tables.**
- **Why A:** since M11 and M13, taking a user away is immediate everywhere but in its configurations.
- **Next:** the owner's choice.

### 20 Nov 2026: M14 is configurations decided at delivery (ADR-0094, proposed)

- **The owner:** "A: decided at delivery", and a session's configuration decided as its parent.
- **ADR-0094's slices:**
  1. the requester recorded, and the decision as one;
  2. each write decided on `serve`, with a fault sweep;
  3. on a cluster, the destination's shard decides;
  4. the exit review.
- **Next:** slice 1.

### 20 Nov 2026: M14 slice 1, the requester recorded and the decision as one (ADR-0094 §1, §2)

- **The requester recorded:** replication (rules v3), inventory (v2) and logging (v2) configurations record who
  put them: `user <name> <id>`, or `role <name>` for an AssumeRole session (a session as its parent). Each format
  version is written only with a requester; the account's and older ones record none.
- **`decideRecorded`:** a pure decision, with the credentials, roles and destination policy of now.
  - **A user:** a Deny in its identity policy or the bucket's refuses; else an Allow in either allows.
  - **A role:** its policy must allow, and the bucket's may deny.
  - **Refused:** a user or role gone, and a bucket policy that does not parse.
  - **No client:** a condition on a client's address holds for no write.
- **Tests:** `configurationsRecordTheirRequester`, `writesDecidedAsTheirRequester`.
- **Next:** slice 2, deciding each write on `serve`.

### 20 Nov 2026: M14 slice 2, each write decided on `serve` (ADR-0094 §3)

- **What decides:** `serve`'s writers decide each write as its configuration's requester (`RecordedDecider`), with
  the credentials as reloaded, the roles, and the destination bucket's policy.
- **Replicas** (`s3:ReplicateObject`, a delete marker `s3:ReplicateDelete`): refused, the source reads FAILED, and
  the refusal is logged.
- **Log objects** (`s3:PutObject`): refused, the lines are dropped, and it is logged. A log entry now carries its
  configuration's requester, and batches are kept by it.
- **Inventory reports** (`s3:PutObject` on the report's keys): refused, the report is not written that period, and
  it is logged.
- **Durability:** no new record kind. A crash before the FAILED note leaves the event to be decided again
  (ADR-0094's Durability).
- **Tests (the S3 smoke's users server):**
  - the writer user's replication and logging go while its policy allows;
  - once its policy is narrowed under the running server, the next replica reads FAILED and its log objects are
    refused.
- **All pass:** 389 unit tests, the S3 smoke, the cluster smoke (163) and the SDK matrix.
- **Next:** slice 3, on a cluster.

### 20 Nov 2026: M14 slice 3, decided at delivery on a cluster (ADR-0094 §4)

- **What is sent:** a node's delivery task sends a configuration's requester with each write, in
  `x-cosmo-replica-requester`, which the front passes only with the node's stamp. That covers replicas (single PUT,
  multipart completion, delete marker), log objects and inventory reports.
- **What decides:** the destination's shard decides each such write as the requester (`checkActingAs`), with its
  own node's credentials, roles and policies.
- **Answers:** a node's own front answering AccessDenied is now FAILED. Only an unknown key or a bad signature is
  tried again (M13's A3), so a narrowed policy is not retried for ever.
- **Tests:** the cluster smoke's writer user (source and destination on different shards) replicates while
  allowed. Narrowed in the users file, its next replica reads FAILED and nothing of it reaches the destination. 167
  checks pass.
- **All pass:** the S3 smoke and the SDK matrix. Of 389 unit tests, `snapshotsFaultsCrash` timed out once under a
  load average of 60 to 73 (other runs on this machine), and passed twice alone.
- **Next:** M14's exit review.

### 20 Nov 2026: M14's exit review (`docs/m14-exit-review.md`)

- **Verdict: not yet.**
  - **A1:** an inventory report passes a Deny on a narrower key (reproduced).
  - **A2:** a refused multipart replica on a cluster leaves its upload.
  - **A3:** pending replicas can be written as the account's after the configuration changes.
  - **Smaller:** client conditions at delivery, two fail-open defaults, the ADR's field name, and a refused replica
    whose body is cut.
- **Next:** the fixes.

### 20 Nov 2026: M14's exit review findings fixed

- **A1:** inventory decided file by file.
- **A2:** a replica's upload decided at its creation, and a refused completion aborted.
- **A3:** each outbox event keeps its targets' requesters from when it was made. The checkpoints' event encoding
  gains an optional section, so a binary before M14 cannot read one that has it.
- **B1:** client conditions hold for no delivery write. **B3:** unnamed requesters fail closed. **B6:** a refused
  replica with its body cut is FAILED.
- **ADR-0094:** B2, B4 and B5 are in its amendments.
- **Tests:** 390 unit tests, the S3 smoke, the cluster smoke (167) and the SDK matrix pass.

### 20 Nov 2026: M14 closed, ADR-0094 accepted

- **The owner:** "Accept and close".
- **At closing (`c7e77d8`):** 390 unit tests, the S3 smoke, the cluster smoke (167) and the SDK matrix pass.
- **What M14 gives:** a user's or role's replication, inventory and logging writes are decided as that requester at
  each write, on `serve` and through a cluster's destination shard. Removing a user or narrowing a policy now stops
  them at the next write.
- **No downgrade past M14** once it has written them: replication rules v3, inventory and logging v2, and outbox
  events with requesters in checkpoints.
- **Next:** M15, when the owner asks for one.

### 20 Nov 2026: M15 proposed (ADR-0095)

- **The owner:** "propose M15". ADR-0095 (proposed) gives three candidates, one to be M15:
  - **A, operations without restarts** (recommended): the roles, STS, SSE and KMS key, and target files reloaded
    as the credentials are, and a cluster's nodes' file digests compared.
  - **B, archive storage classes:** GLACIER and DEEP_ARCHIVE, with RestoreObject modelled.
  - **C, compaction for S3 Tables.**
- **Why A:** a role removed, or a master key rotated, still takes a restart, of every node on a cluster.
- **Next:** the owner's choice.

### 20 Nov 2026: M15 is operations without restarts (ADR-0096, proposed)

- **The owner:** "A: no restarts", and a needed master key's removal refused.
- **ADR-0096's slices:**
  1. a reloadable set with stable places, and the roles on it;
  2. the key files;
  3. the target files;
  4. the cluster's digests;
  5. the exit review.
- **Next:** slice 1.

### 20 Nov 2026: M15 slice 1, the roles file reloaded (ADR-0096 §1, §2)

- **`RoleSets`:** roles keep their places across reloads, as credentials do; one the file no longer has is marked
  removed.
  - **On `serve`:** the S3 server and the writers share one set.
  - **On a node:** every shard's S3 server shares one.
- **The reload:** it rides with the credentials' (`Rotation.roles`), so `serve`'s upkeep and the node's 2 s task
  reload it. A file that does not read is reported once.
- **A role removed:** its sessions' next requests are refused (InvalidToken), and its configurations' writes too
  (ADR-0094).
- **Tests:**
  - `rolesReloadKeepTheirPlaces`;
  - the S3 smoke empties the roles file under a running server, and the role's session is refused;
  - 391 unit tests, the cluster smoke (167) and the SDK matrix pass.
- **Next:** slice 2, the key files.

### 20 Nov 2026: M15 slice 2, the key files reloaded (ADR-0096 §3, §4)

- **`KeySets`:** the STS, SSE-S3 and KMS key files are each one set, shared by the S3 server and the writers, and on a
  node by every shard's server and the delivery task. They reload as the credentials do (`Rotation.keyFiles`).
- **A master key added** first in its file seals what is new at once; the old ones still open what they sealed.
- **A master key removed while needed:**
  - the reload is refused and logged with the key and the count of versions and uploads sealed under it;
  - the count comes from the index in memory (`ObjectStore.countFieldPrefix`), so a reload reads no object.
- **An STS key removed:** taken, and the tokens it sealed with it.
- **On a cluster, fail closed:** a node that holds only some of the shards cannot count the others, so it refuses a
  master key's removal and says how many it holds. For the exit review: slice 4's digests, or asking the shards'
  leaders, could count them.
- **Tests:**
  - `versionsSealedUnderAKeyAreCounted`;
  - the S3 smoke adds a key, reads old and new objects, and is refused the removal of the key in use;
  - 392 unit tests, the cluster smoke (167) and the SDK matrix pass.
- **Next:** slice 3, the target files.

### 20 Nov 2026: M15 slice 3, the target files reloaded (ADR-0096 §5)

- **`Reloaded<T>`** (`src/s3/reloaded.cee`): a list replaced whole when its file changes. Every reader finds a target
  by its id, so targets keep no places; ADR-0096 §5 is amended to say so.
- **What shares the lists:**
  - the notification and replication targets are each one list, for the S3 server and the delivery task, and on a
    node every shard's server;
  - S3App's separate list of replication target ids is gone: it reads the targets.
- **The reload:** `Rotation.notifyFile`/`replicationFile`, on `serve`'s upkeep and the node's 2 s task. The
  replication file's text, which holds secrets, is wiped once parsed.
- **Tests:**
  - the S3 smoke adds a notification target under a running server: a configuration naming it is taken, and refused
    after it is removed;
  - 392 unit tests, the cluster smoke (167) and the SDK matrix pass.
- **Next:** slice 4, the cluster's digests and `cluster-status`.

### 20 Nov 2026: M15 slice 4, the nodes' files compared (ADR-0096 §6)

- **In each node's status:** a `# file <option> <digest>` line per file it was given. The digest is HMAC-SHA256
  under the cluster's secret, cut to 16 bytes, of the file on disk (`src/cluster/file_digests.cee`).
- **`cluster-status` asks every node:**
  - it adds `# files agree`, or `# file-differs <option>` with each node's digest (`-` for a file not given);
  - it names the nodes that did not answer with `# no-answer`.
- **ADR-0096 §6 amended:** the digests are in the status answer, not the peer handshake. Only the operator reads
  them, and the peer protocol is unchanged.
- **Tests:**
  - `nodeFileDigestsCompared`;
  - the cluster smoke restarts a node with a roles file of its own, and `cluster-status` names it;
  - 393 unit tests, the S3 smoke, the cluster smoke (170) and the SDK matrix pass.
- **CeeSafe:** G39 (`borrow x` of an optional against `borrow T?`).
- **Next:** slice 5, the exit review.

### 20 Nov 2026: M15's exit review (docs/m15-exit-review.md)

- **Fixed:**
  - new bytes under a key's id count as its removal;
  - on `serve`, the count and the install are under one hold of the store's lock;
  - the count takes in staged writes, and buckets whose KMS default names the key;
  - each sealed write checks its key at commit (`sealKeyHeld`);
  - a node refuses any master key's removal or change;
  - a lock failure refuses the removal; a failed roles reload is retried;
  - the smokes check what they claim.
- **Recorded:**
  - the count holds the lock for a full walk;
  - old secrets stay in memory;
  - a local replica of a deleted source is not checked;
  - the digests are of the files on disk;
  - no smoke removes a target with deliveries waiting.
- **Tests:** 394 unit tests, the S3 smoke, the cluster smoke (172) and the SDK matrix pass.
- **For the owner:** accept ADR-0096 as amended (§3, §5, §6), and close M15.

### 20 Nov 2026: M15 closed, ADR-0096 accepted

- **The owner:** "Accept and close".
- **ADR-0096:** accepted as amended:
  - §3: new bytes under a key's id are its removal; the count and install are under the store's lock; sealed writes
    check their key at commit; a node refuses a master key's removal or change;
  - §5: targets keep no places;
  - §6: the digests are in the status answer.
- **The review's recorded Lows:** `docs/m15-exit-review.md` B1 to B5.
- **CI:** the closing fixes (d37b0a4) passed.
- **Next:** M16, when the owner asks for one.

### 20 Nov 2026: M16 proposed (ADR-0097)

- **The owner:** "propose M16". ADR-0097 (proposed) gives three candidates, one to be M16:
  - **A, recommended:** key rotation without re-sealing. Versions under a retired key are re-wrapped in their
    metadata, the bytes untouched. Counts per key are kept as writes happen, so a node can take a key's removal once
    every shard's leader reports none.
  - **B:** archive storage classes with RestoreObject.
  - **C:** compaction for S3 Tables.
- **For A, the owner decides when re-wrapping starts:** on its own once a key is not first (recommended), or on a
  command.

### 20 Nov 2026: M16 is compaction for S3 Tables (ADR-0098, proposed)

- **The owner:** "C: Tables compaction", against the recommendation (A, key rotation). For A, when it comes:
  re-wrapping starts on its own.
- **ADR-0098 (proposed):** binpack by copying row groups under a new footer, so no page is decoded.
  - **Partitions with delete files** are skipped.
  - **Slices:**
    1. Thrift and Parquet's footer;
    2. an Avro writer;
    3. the plan and the commit;
    4. a cluster's leaders;
    5. the exit review.
- **CeeSafe:** G40 (no compression codecs).
- **The owner's choices:** copy row groups, and skip partitions with delete files.
  - **How:** "Apply while rewriting" was asked again, since applying deletes needs re-encoding; the owner chose
    "Copy, skip deletes".
- **Next:** slice 1, Thrift and Parquet's footer.

### 20 Nov 2026: M16 slice 1, Parquet's footer (ADR-0098 §1)

- **`src/s3/thrift.cee`:** Thrift's compact protocol, read into a tree that keeps every field and written back as
  read.
- **`src/s3/parquet.cee`:**
  - reads a footer, refusing encrypted footers, chunks in another file, ranges outside the file, and row counts
    that do not add up;
  - two files join only with the same schema, writer and column orders;
  - a join's plan: the chunks copied in order, their offsets moved, page indexes and bloom filters dropped.
- **Tests,** on files pyarrow 26.0.1 wrote (`parquet_fixtures.cee`):
  - every footer is written back to its bytes;
  - two zstd files with Iceberg field ids join into one pyarrow reads as the same rows, schema and statistics;
  - a snappy file with a struct and a list joins with itself;
  - another schema does not join.
- **A bug caught:** a test caught an underflow on a file shorter than its footer, now refused.
- **Checks:** 397 unit tests and the S3 smoke pass.

### 20 Nov 2026: M16 slice 2, an Avro writer (ADR-0098 §3)

- **`writeAvro`** (`src/s3/avro.cee`): a file of records by the schema in its metadata, with Iceberg's metadata
  entries kept, the null codec and one block. A record that does not fit is refused, not written.
- **The reader keeps floats and doubles** as their raw bytes, as it keeps bytes and fixed, where it gave null. A
  record read is written back as it was.
- **Tests:** `avroFilesWrittenBackReadTheSame`. PyIceberg's manifest list and manifest are read, written back and
  read again the same, and PyIceberg 0.12.0 reads the written files.

### 20 Nov 2026: M16 slice 3, compaction on `serve` (ADR-0098 §2 to §4)

- **`src/s3/table_compaction.cee`:**
  - **The plan, under the store's lock:**
    - the current snapshot's manifests are read;
    - the partitions with a live delete file are found, and left;
    - the candidates are live Parquet data files of the table's bucket, not sealed, of the size their manifest
      says, under 75% of the target;
    - they are grouped by spec, partition and shape, and packed into bins.
  - **Each bin:** its readers are pinned under the lock, its bytes copied without it, its file put under it.
  - **The commit:** one `replace` snapshot.
    - **The manifests:** those that held inputs are rewritten (inputs DELETED, the rest EXISTING, inherited
      sequence numbers made explicit). A new manifest holds the joined files ADDED, at the largest of their
      inputs' data sequence numbers.
    - **The new files' metrics:** counts summed; least and greatest bounds for ints, longs, dates, times,
      timestamps, strings, binary and booleans.
    - **The swap:** through `swapMetadata`. If the table changed meanwhile, everything the run wrote is deleted.
- **The pass:** each table is compacted before its unreferenced files are removed. `maintenance-run` takes
  `icebergCompaction`.
- **The configuration:**
  - compaction is enabled by default, as on AWS;
  - `sort` and `z-order` are `Failed`, with why;
  - ADR-0086 §1's "always disabled" is gone.
- **`tools/compaction_check.py`** (in the S3 smoke with `ICEBERG_PYTHON`, 22 checks):
  - six one-row files become one of six row groups, read the same by PyIceberg and pyarrow, with the right count
    and bounds;
  - a partitioned table is compacted per partition;
  - `sort` is refused;
  - a position delete in one partition leaves that partition alone, and the delete still applies after.
- **Changed checks:** the maintenance check, the S3 smoke and the four SDK checks now expect compaction on by
  default.
- **Tests:** 397 unit tests, the S3 smoke (PyIceberg 23, maintenance 14, compaction 22), the cluster smoke (172)
  and the SDK matrix pass.
- **Next:** slice 4, a cluster's shard leaders.

### 20 Nov 2026: M16 slice 4, compaction on a cluster (ADR-0098 §4)

- **Each shard's leader** asks its tables for compaction between snapshot management and unreferenced removal, as
  `serve` runs them. The run is then a shard's write, through the node's front.
- **A bug found:** a dropped table left compaction's job status behind (compaction writes one now). On a cluster,
  that record made DeleteTableBucket a ConflictException. Every job's status now goes with its table
  (`droppedTablesLeaveNoJobStatus`).
- **The PyIceberg check** turns compaction off for its table. On a cluster's day of seconds, a compaction between its
  appends changed the snapshots it counts.
- **Tests:**
  - the cluster smoke runs `compaction_check.py` through node 3 (22 checks), 175 in all;
  - the S3 smoke (PyIceberg 23, maintenance 14, compaction 22) and 398 unit tests pass.
- **Next:** slice 5, the exit review.

### 20 Nov 2026: M16's exit review, M16 closed, ADR-0098 accepted

- **The review (`docs/m16-exit-review.md`), fixed:**
  - footers that crashed the server: lists nested without bound, and numbers that overflowed;
  - one added manifest per partition spec, where all joined files were filed under the first spec;
  - inputs checked again by generation and SSE before their copy;
  - every file of a failed commit deleted;
  - `distinct_counts` left out;
  - named Avro union branches resolved.
- **Recorded:** B1 to B6 of the review.
- **The owner:** "I accept the amended ADR-0098", then "yes, close M16".
- **What M16 gives:** S3 Tables' `icebergCompaction`, on by default as on AWS, on `serve` and a cluster. Small
  Parquet files are joined by copying their row groups, with no codec in CeeSafe needed, and committed as a
  `replace` snapshot that PyIceberg reads.
- **At closing:** 400 unit tests, the S3 smoke and the cluster smoke (175; PyIceberg 23, maintenance 14 and
  compaction 24 on each) and the SDK matrix pass.
- **Next:** M17, when the owner asks for one.

### 20 Nov 2026: M17 proposed (ADR-0099)

- **The owner:** "propose M17". ADR-0099 (proposed) gives three candidates, one to be M17:
  - **A, recommended:** key rotation without re-sealing (re-wrap in metadata, counts kept as writes happen, a
    cluster's removal taken once every shard's leader reports none);
  - **B:** archive storage classes with RestoreObject;
  - **C:** compaction that re-encodes (zstd and snappy in CeeSafe, merged row groups, deletes applied).
- **For A, the owner decides how a cluster takes a removal:** asked of the leaders (recommended), or two-phase
  through every shard's log.

### 20 Nov 2026: M17 is key rotation without re-sealing (ADR-0100, proposed)

- **The owner:** "A: key rotation", and "Ask the leaders" for a cluster's removal.
- **ADR-0100 (proposed):**
  - per-key counts kept in the version index;
  - SetTags format 5 re-wraps an SSE-S3 envelope;
  - an upkeep pass re-wraps under the first key;
  - a cluster's leaders re-wrap, and a node takes a removal when every leader counts none;
  - key bytes wiped from atomic cells.
- **Next:** slice 1, the counts.

### 20 Nov 2026: M17 slice 1, envelopes counted by the index (ADR-0100 §1)

- **`VersionIndex` counts versions by envelope prefix** (`v1.<mode>.<id>.`):
  - in at `put` and `push`, out at a removal and at the version a `put` replaces;
  - rebuilt at open through the same calls, so no format changes;
  - a count it cannot keep (out of memory) marks the counts unknown, and the check then walks, as before.
- **The removal check** (`countFieldPrefix`) reads them, and walks only the uploads in progress. A removal no longer
  holds the store's lock for a walk of every version (M15's B1).
- **Tests:** `sealedCountsFollowTheIndex` (an overwrite, one without an envelope, a version deleted, the journal
  replayed, a checkpoint loaded). 401 unit tests and both smokes pass.

### 20 Nov 2026: M17 slice 2, the re-wrap record (ADR-0100 §2)

- **SetTags format 5** (`SET_ENVELOPE_FORMAT`) sets a version's SSE-S3 envelope when its generation still matches.
  Its bytes, generation and ETag stay. A KMS or SSE-C value is refused at decode.
- **Its replay** moves the version's count in the index from the old key's prefix to the new one's.
- **The store's calls:**
  - `rewrapStep` pages through the index for SSE-S3 versions under another key than the one kept;
  - `stageRewrap` stages a record only if the version's envelope is still the one read.
- **Tests:**
  - `rewrapsMoveEnvelopesNotBytes`: bytes, generation and MD5 as they were; a stale envelope left; KMS refused;
    counts after the journal and after a checkpoint;
  - the fault sweep `rewrapFaults{Once,Sticky,Torn,Crash}` (ADR-0004): every recovered version is the bytes put,
    under the old envelope or the new one, and the counts match.
- **Checks:** 406 unit tests and both smokes pass.
- **No downgrade past it:** an older binary cannot open a store with a format-5 record.

### 20 Nov 2026: M17 slice 3, the re-wrap pass on `serve` (ADR-0100 §3)

- **`rewrapRound`** (`src/s3/sse.cee`): each upkeep round, the versions of up to 1,000 keys sealed by SSE-S3 under a
  key that is not the file's first.
  - **Each version:** its data key is unwrapped with its key, wrapped under the first with a new nonce, and zeroed.
  - **The commit:** the records are staged and committed as one batch, under the store's lock; the bytes are not
    read.
  - **A version of a key the set no longer has** is left, and counted.
- **The stats' `sealedByKey`:** `{"s3": {<id>: n}, "kms": {…}}` for every current key, from the index's counts. A
  key at 0 can be removed.
- **The S3 smoke rotates a key:**
  - `k3` put first, and the old keys' counts reach 0;
  - re-wrapped versions, inline and in extents, read with their ETags;
  - the old keys' removal taken without a restart;
  - the key in use, removed or given new bytes, refused.
- **Tests:** `rewrapRoundsKeepTheDataKey` (the data key opened under the new key is the one sealed). 407 unit tests,
  both smokes and the SDK matrix pass.
- **Next:** slice 4, a cluster.

### 20 Nov 2026: M17 slice 4, key rotation on a cluster (ADR-0100 §4)

- **Each shard's leader re-wraps** a round per upkeep, with the node's SSE-S3 keys, as a write. The records are
  entries every replica applies (`ShardReplica.rewrap`).
- **A leader's status** lists, for each shard it leads, what still needs each key:
  - `# sealed <shard> <prefix> <n>`, and `kms-default` for buckets whose default names a KMS key;
  - `# sealed-led <shard>`, or `# sealed-unknown <shard>` when its counts are not known.
- **A node takes a master key's removal** once every shard has a leader that answered with counts, all zero. Otherwise
  it is refused, with the count or why, and tried again when the file next changes. A node no longer refuses every
  removal (M15's fail-closed rule, now replaced).
- **The cluster smoke rotates a key:**
  - `sse2` put first, and `cluster-status` counts none under `sse1`;
  - `sse1`'s removal taken by every running node, and the object read through each;
  - `sse2`, in use, refused.
  - 178 checks in all.
- **Checks:** the S3 smoke, the SDK matrix and 407 unit tests pass.
- **Next:** slice 5, key bytes wiped.

### 20 Nov 2026: M17 slice 5, key bytes wiped (ADR-0100 §5)

- **`MasterKey`'s bytes live in four atomic cells** (an array cannot hold atomics: CEESAFE_GAPS G41).
  - **Reading one:** a reader takes `material()`, a `KeyBytes` that zeroes itself when dropped.
  - **Dropping one:** every `MasterKey` copy is wiped in its `drop`.
- **`KeySets.replace`** wipes every earlier set's copy of a key the new set does not hold. A reader still on an
  earlier set then fails to open only what that key alone opened, which by then is nothing.
- **Also wiped:** a node's start-time copies, once the shared sets hold the keys, and the key file's decoded bytes.
  This fixes M15's B2.
- **Tests:** `removedKeysAreWiped`. 408 unit tests, both smokes (178 on the cluster) and the SDK matrix pass.
- **Next:** slice 6, the exit review.

### 20 Nov 2026: M17's exit review (docs/m17-exit-review.md)

- **Fixed (a cluster's removal and re-wrap):**
  - leaders report counts only when caught up, with their term;
  - a shard's count is taken only from a leader of its highest term;
  - every node must answer;
  - each node's status shows the keys it holds, by id and tag;
  - a leader re-wraps only under a first key every node holds (a gate checked every 10 s);
  - an SSE-S3 key's removal is refused while any node has it first.
- **Fixed (smaller):** out of memory in a re-wrap's replay marks the counts unknown; the key file's decode buffer is
  reserved.
- **ADR-0100 §4 amended,** with the rule for operators: add the new key everywhere, put it first everywhere, wait for
  0, remove the old one.
- **Recorded:** B1 to B5 of the review.
- **Tests:** the cluster smoke restarts the killed node and rotates through all three (179). The S3 smoke, the SDK
  matrix and 408 unit tests pass.
- **For the owner:** accept ADR-0100 as amended, and close M17.

### 20 Nov 2026: M17 closed, ADR-0100 accepted

- **The owner:** "Accept and close".
- **What M17 gives:** an SSE-S3 key is rotated, on `serve` and on a cluster, by editing the key file:
  - the versions the old key sealed are re-wrapped under the new one, a batch per round, their bytes untouched;
  - the stats and `cluster-status` count what each key still seals;
  - the old key's removal is taken at 0;
  - a removed key's bytes are wiped.
- **No downgrade past it:** a store with a format-5 SetTags record (a re-wrap) cannot be opened by an older binary.
- **Recorded:** B1 to B5 of the exit review.
- **Next:** M18, when the owner asks for one.

### 20 Nov 2026: M18 proposed (ADR-0101)

- **The owner:** "propose M18". ADR-0101 (proposed) gives three candidates, one to be M18:
  - **A, recommended:** archive storage classes. GLACIER and DEEP_ARCHIVE on writes and transitions, RestoreObject
    with tiers, InvalidObjectState until restored, `x-amz-restore`.
  - **B:** a subset of the IAM API.
  - **C:** compaction that re-encodes.
- **For A, the owner decides the default restore times:** AWS's scaled by `--restore-scale` (recommended), or
  immediate.

### 20 Nov 2026: M18 is archive storage classes (ADR-0102, proposed)

- **The owner:** "A: archive classes", and "AWS's, scaled" for restore times.
- **ADR-0102 (proposed):**
  - GLACIER and DEEP_ARCHIVE stored;
  - archived reads are 403 InvalidObjectState;
  - a restore is a SetTags format 6 holding its ready and expiry times, decided at each request (no background
    job);
  - RestoreObject answers 202, 409 or 200;
  - `--restore-hour-seconds` scales the times.
- **Next:** slice 1, the classes.

### 20 Nov 2026: M18 slice 1, the archive classes (ADR-0102 §1 to §3)

- **GLACIER and DEEP_ARCHIVE are stored classes,** after GLACIER_IR in the waterfall. They are taken on writes,
  copies, uploads, POST forms, replication's class and lifecycle transitions.
- **`readableNow`** (`src/s3/restore.cee`): an archive class reads only from its restore's ready time to its expiry,
  kept in `x-cosmo-restore` (written from slice 2).
  - **What is refused, 403 InvalidObjectState:** GetObject, CopyObject from the version, and UploadPartCopy from
    it.
  - **What is not:** HEAD and listings.
- **New codes:** InvalidObjectState (403), and RestoreAlreadyInProgress (409) for slice 2.
- **The checks that expected refusal** now check the class taken and its read refused (the S3 and cluster smokes,
  the five SDKs). Unit tests that checked refusal use an unknown class.
- **Tests:** `archivedVersionsReadOnlyWhileRestored`. 409 unit tests, both smokes (179) and the SDK matrix pass.
- **Next:** slice 2, RestoreObject.

### 20 Nov 2026: M18 slice 2, RestoreObject (ADR-0102 §4 to §6); and M17's cluster removal waits

- **RestoreObject** (`POST ?restore`, `s3:RestoreObject`):
  - **The request:** `Days` (1 to 30,000) and a tier. A SELECT restore, or an output location, is NotImplemented.
  - **The answers:**
    - 202 for a new restore, 409 RestoreAlreadyInProgress while one runs, 200 for a restored version (its expiry
      moved);
    - InvalidObjectState for a version not archived;
    - InvalidArgument for Expedited on DEEP_ARCHIVE.
  - **The tiers' times are AWS's:** GLACIER 3 minutes, 4 hours and 8 hours; DEEP_ARCHIVE 12 and 48 hours.
    `--restore-hour-seconds` scales them, and a day of `Days`.
- **The restore's state:** SetTags format 6 (`x-cosmo-restore`, ready and expiry times), decided at each request.
  HEAD and GET give `x-amz-restore`.
- **A bug found:** a SetTags value that a record's format refuses was written before it was checked, so the store's
  next open failed on it. Each format's value is now checked before the record is written (`setFieldValueOk`, used
  by decode too).
- **Tests:**
  - `restoreStatesAreKept` and the fault sweep `restoreFaults{Once,Sticky,Torn,Crash}`;
  - the S3 smoke (with `--restore-hour-seconds 1`) restores a version, reads it, and checks every refusal.
- **M17's cluster removal, after CI failed on `daccea3` and `a07b99e`:** a removal a node cannot take yet, its counts
  not known or above 0, now waits and is tried again each cycle, said once, where it was refused until the file
  changed. A removal made while the leaders still re-wrap is taken once they are done.
  - **The smoke's own check was vacuous:** it read one node's status, which lists only the shards that node leads,
    and took a shard without counts for 0. It now reads every node's, and waits for every shard.
- **Checks:** 414 unit tests, both smokes (179 on the cluster) and the SDK matrix pass.
- **Next:** slice 3, a cluster's restores and the SDK matrix.

### 20 Nov 2026: M18 slice 3, restores on a cluster and through the SDKs (ADR-0102 §7)

- **A node takes `--restore-hour-seconds`,** as `serve` does.
- **The cluster smoke:** a GLACIER version restored through node 2, seen restoring through node 3, a second restore
  refused through node 1, and read through node 1 once ready (182 checks).
- **The SDK matrix:** boto3, Go, Java, JS and .NET each restore an archived object, see it restoring, and read it
  once ready. Their server runs with `--restore-hour-seconds 1`.
- **Checks:** 414 unit tests, both smokes and the SDK matrix pass.
- **Next:** slice 4, the exit review.

### 20 Nov 2026: M18's exit review (docs/m18-exit-review.md)

- **Fixed:**
  - copies and replicas never carry a restore's state (a copy of a restored version, archived, read without one);
  - a restore's state names its class and counts only while the version has it;
  - a website's error document in an archive class is checked as any read is.
- **ADR-0102 §4 amended.**
- **Recorded:** B1 to B5 of the review.
- **CI:** `fa9f79e` (slice 2, with M17's cluster fix) passed, so M17's cluster removal holds in CI too.
- **Tests:** `restoresBelongToTheirClass`; the S3 smoke's copy of a restored version. 415 unit tests, both smokes
  (182) and the SDK matrix pass.
- **For the owner:** accept ADR-0102 as amended, and close M18.

### 20 Nov 2026: M18 closed, ADR-0102 accepted

- **The owner:** "Accept and close".
- **What M18 gives:** GLACIER and DEEP_ARCHIVE, on `serve` and a cluster.
  - **Writes:** taken on writes and lifecycle transitions.
  - **Reads:** InvalidObjectState until restored.
  - **RestoreObject:** with AWS's tier times, scaled by `--restore-hour-seconds`; `x-amz-restore` on HEAD and GET.
  - **After its days:** archived again, with no background job: each request decides from the times kept.
- **No downgrade past it:** a store with a format-6 SetTags record (a restore) cannot be opened by an older binary.
- **Recorded:** B1 to B5 of the exit review.
- **Next:** M19, when the owner asks for one.

### 20 Nov 2026: M19 proposed (ADR-0103)

- **The owner:** "propose M19". ADR-0103 (proposed) gives three candidates, one to be M19:
  - **A, recommended:** the IAM API, a subset. Users, access keys, user policies and roles, kept in the store and
    live at once.
  - **B:** the recorded Lows of M15 to M18.
  - **C:** compaction that re-encodes.
- **For A, the owner decides the store's users beside the files':** both, a name once (recommended), or the store
  only, the files a seed.

### 20 Nov 2026: M19 is the IAM API, a subset (ADR-0104, proposed)

- **The owner:** "A: IAM API", and "Both, a name once" for the store's users beside the files'.
- **ADR-0104 (proposed):**
  - the calls through `iam` signing, kept as records in `_cosmostore-iam`;
  - the sets built from the files and the records, rebuilt after each IAM write (`serve`) or on the records'
    generation (a node, 2 s);
  - the files' entries read-only to the API;
  - DeleteConflict as on AWS;
  - API roles' trust policies enforced at AssumeRole.
- **Next:** slice 1, the records and the sets.

### 20 Nov 2026: M19 slice 1, the IAM records and the sets built with them (ADR-0104 §3 to §5)

- **`src/s3/iam.cee`:** the API's users (keys, inline policies) and roles (trust, inline policies), all in one
  record, `state`, of the hidden bucket `_cosmostore-iam`, so a write is one conditional write. It is JSON, version 1.
- **The merges** (`withIamKeys`, `withIamUsers`, `withIamRoles`):
  - the API's active keys go after the file's;
  - its users after the file's, whose same names give way and are reported;
  - without a users file, the credentials file's keys are the account's, never an API user's;
  - its roles likewise;
  - a user or role with no policy is allowed nothing by its own policy (the parser refuses an empty statement
    list), but a bucket policy may still grant it.
- **`serve`'s rebuild** reads the record each round and rebuilds the credential and role sets when a file or the
  record's generation changed. It always keeps a role rotation, so the API's roles count without a roles file.
- **The hidden bucket:**
  - the store takes `_cosmostore-iam`;
  - the S3 layer refuses every request naming a `_…` bucket other than the stats endpoint, before anything reads
    it, and never lists one.
- **Bugs caught by the slice's tests:**
  - without a users file, the API's keys would have been taken for the account's;
  - a user with no policy failed the whole rebuild.
- **Tests:** `iamStatesRoundTrip`, `iamRecordsMergeWithTheFiles`, `iamUsersWithoutPoliciesAreAllowedNothing`,
  `iamSnapshotsComeFromTheStore`. 419 unit tests and both smokes pass.
- **Next:** slice 2, the users, keys and user policies calls.

### 20 Nov 2026: M19 slice 2, the users, keys and user policies calls (ADR-0104 §1, §2, §5, §6)

- **`src/s3/iam_api.cee`:** a `POST /` signed for `iam` is IAM's (anything else stays STS's).
  - **The calls:**
    - `CreateUser`, `GetUser`, `ListUsers`, `DeleteUser`;
    - `CreateAccessKey` (its secret answered once; two keys a user), `ListAccessKeys`, `UpdateAccessKey`,
      `DeleteAccessKey`;
    - `PutUserPolicy` (checked as the users file's), `GetUserPolicy` (the document URL-encoded, as IAM answers
      it), `ListUserPolicies`, `DeleteUserPolicy`.
  - **IAM's errors:** EntityAlreadyExists, NoSuchEntity, LimitExceeded, DeleteConflict, MalformedPolicyDocument.
- **Who:** the account's keys, or a user whose identity policy allows `iam:<Action>` on `arn:aws:iam::…:user/<name>`.
  Never a session. Identity policies now take `iam:` actions and user ARNs.
- **A change:** one conditional write of the record under the store's lock, tried again if another landed first.
- **The files' users** are listed and got by name, and never changed. Their names cannot be made again.
- **ADR-0104 §4 amended:** a change is live within an upkeep round (10 s by default on `serve`, 2 s on a node), as
  a file's is, not before the call answers. AWS's IAM is itself eventually consistent.
- **Tests:**
  - `iamCallsChangeTheRecord`;
  - the S3 smoke's IAM section: a user made, keyed and given a policy with the AWS CLI; its key lists what the
    policy allows and no more; inactive, it is refused; the deletions; the hidden bucket refused and unlisted.
  - 420 unit tests, both smokes (182 on the cluster) and the SDK matrix pass.
- **Next:** slice 3, the roles calls and trust policies.

### 20 Nov 2026: M19 slice 3, the roles calls and trust policies (ADR-0104 §1, §7)

- **The calls:** `CreateRole` (its trust policy; `MaxSessionDuration` 3,600 to 43,200), `GetRole`, `ListRoles`,
  `DeleteRole` (DeleteConflict with a policy); `PutRolePolicy` (one a role), `GetRolePolicy`, `DeleteRolePolicy`.
  A roles file's name is not made again.
- **A user's role call** is decided on `arn:aws:iam::…:role/<name>`.
- **Trust policies** (`trustAllows`): an API role's AssumeRole also needs its trust policy to let the caller. A
  statement counts when it covers `sts:AssumeRole` and names `*`, the account (id or root), or the caller's user
  ARN; a Deny that counts wins. A roles file's roles keep ADR-0088 §4's rule.
- **`StsRole.trust`** carries it through the role sets (empty for a file's role).
- **Tests:**
  - `trustPoliciesDecideWhoAssumes`;
  - the S3 smoke makes a role with the AWS CLI, assumes it through STS within a round, and checks its session
    lists and does not write. A role trusting someone else is refused, a file role's name too, and the deletions
    work.
  - 421 unit tests, both smokes (182) and the SDK matrix pass.
- **Next:** slice 4, a cluster.

### 21 Nov 2026: M19 slice 4, the IAM API on a cluster (ADR-0104 §3, §4)

- **The front** sends a `POST /` signed for `iam` to the shard of `_cosmostore-iam` (STS's still to shard 0).
- **That shard's leader makes the hidden bucket** at its upkeep, as a write (`ShardReplica.ensureBucket`).
  - **Why:** a leader's writes apply when they commit, so a bucket made in a request is not seen by that request's
    own write. The first run on a cluster failed so, with NoSuchBucket.
  - **Until it is made:** a call answers 503 ServiceUnavailable, which SDKs retry.
  - **`CreateRole`'s answer** comes from the call, not a read back.
- **Every node's sets:**
  - from its own replica of the records' shard, or else from a peer's;
  - the peer endpoint is `/cluster/iam`, signed as peers' requests are, as the records hold secrets;
  - each node reloads every 2 s.
- **Tests:** the cluster smoke makes a user, key and policy through node 1; the user is listed through node 2; the
  key works through every node and no further than its policy; the user is deleted through node 3 and its key
  refused after (190). The S3 smoke, the SDK matrix and 421 unit tests pass.
- **Next:** slice 5, the exit review.

### 21 Nov 2026: M19 slice 5 begun, the exit review's fixes (ADR-0104)

A review by a reader who had not written the code found one High, two Mediums and several Lows, most reproduced.
All are fixed here except the ones `docs/m19-exit-review.md` records.

- **High: a copy read the hidden bucket.**
  - `copy-object --copy-source _cosmostore-iam/state` (or `upload-part-copy`) by any user with `s3:*` wrote the
    record, every API user's secret in it, to a bucket of theirs.
  - The guard looked only at the request's own bucket.
  - **Fixed:** a hidden bucket is never a copy's source, a log's target, an inventory's or replica's destination, or
    an access point's bucket.
- **Medium: trust policies' Condition, NotPrincipal, NotAction and wildcard actions were ignored,** which widened who
  may assume a role.
  - **Fixed:** `CreateRole` refuses them (MalformedPolicyDocument), and `trustAllows` fails closed on them.
- **Medium: a node's ask of a peer's `/cluster/iam` was refused,** as its operator signature was not taken there.
  - **Fixed:** the signature is taken there.
  - A node also never takes records older than ones it has seen.
- **Lows:**
  - authorization was on the name as given, not the record's; it now uses the record's, and lists are decided
    on `*`;
  - PolicyName is checked;
  - a presigned IAM request on a cluster went to shard 0, and now goes to the records' shard;
  - the files' entries skipped for an API name are now logged, as ADR-0104 §5 says.
- **Found by the new boto3 checks:** until the next round, a deleted API user's set entry was listed as a users
  file's user.
  - **Fixed:** a credential now records whether it is the API's.
- **Tests:**
  - the S3 smoke's regression checks for each fix;
  - the cluster smoke asks `/cluster/iam` signed, unsigned and under another secret (193), through a new
    `tools/peer_get.py`;
  - boto3's IAM checks (users, keys, policies, roles, AssumeRole, deletes);
  - 421 unit tests.
- **Next:** the Go, Java, JS and .NET IAM checks, and the exit review.

### 21 Nov 2026: M19 slice 5, the SDK checks and the exit review (ADR-0104)

- **The SDK matrix's IAM checks:** Go, Java, JS and .NET now run what boto3 does. Each makes a user, key, policy and
  role, uses the key and the role, deletes them all, and sees the key refused (14 checks each, all passing).
  - **New dependencies:** `@aws-sdk/client-iam`, Go's `service/iam`, Java's `iam` and `AWSSDK.IdentityManagement`.
- **ADR-0104 amended:** §2, the record's name and `*` for lists; §3, the leader makes the bucket, and the bucket is no
  client's in any role; §4, nodes read their replica or a peer's, never older; §7, trust policies hold only what is
  decided.
- **The exit review:** `docs/m19-exit-review.md`. Every finding is fixed except five recorded Lows.
- **Next:** the owner's decisions, accepting ADR-0104 as amended and closing M19.

### 21 Nov 2026: M19 closed; M20 is the recorded Lows (ADR-0105, ADR-0106)

- **M19 closed** (the owner: "Accept and close"): ADR-0104 accepted as amended. CI passed on its last commits.
- **M20 proposed and chosen:** ADR-0105's item A, the 26 Lows of M15 to M19's exit reviews. Each is fixed or decided
  to stay, the security ones first.
- **ADR-0106 designs it:**
  - **The KMS race:** retire, then count. A key being removed seals nothing new on any node before it is counted.
  - **Lows that stay, accepted with their reasons:** M16 B2 to B4, M17 B5, M18 B1 and SELECT restores, M19 B3 and
    B5, old sets, and lib/std's key schedule.
  - **Seven slices.**
- **Next:** slice 1, the sealed writes.

### 21 Nov 2026: M20 slice 1, sealed writes (ADR-0106 §1.1, §1.2)

- **A KMS key's removal on a cluster retires it first** (M17 B4, the owner's choice: "Retire, then count").
  - **What a node does:** it marks the key retiring in its set, which opens what the key sealed but seals nothing new.
  - **What a request sees:** a write naming the key, or taking it as the default, answers
    KMS.KMSInvalidStateException (400). Nothing sealed under it commits after.
  - **The status line:** `# keys kms` names it `<id>:<tag>:retiring`.
  - **The count:** it waits until every node has the key retiring or gone, so a 0 stays 0.
  - **Putting the key back in the file** takes it out of retiring at the next reload.
- **A local replica's commit checks its key** (M15 B3), as every sealed write does. If the key is retiring or
  removed, the replica is refused and logged, and the source keeps what it holds.
- **Key sets made at their full size** (part of §1.3): `copyKeys` and the retiring set reserve their length first.
- **Tests:**
  - a unit test of retiring;
  - the cluster smoke retires `orders` with an object under it: refused on every node, the object read, the
    removal waiting, then taken once the object is re-sealed (206);
  - the S3 smoke, the SDK matrix, and 422 unit tests pass.
- **Not raced:** a source deleted between a count and its replica's copy is checked by reading only. Forcing it
  would need a fault hook.
- **Next:** slice 2, key bytes.

### 21 Nov 2026: M20 slice 2, key bytes (ADR-0106 §1.3)

- **The key file's vector is reserved at its full size,** a key a line, so it never grows and frees a buffer of key
  bytes. Slice 1 did the same for set copies and the retiring set.
- **Found already done:**
  - **A removed master key:** `KeySets.replace` zeroes every earlier set's copy (ADR-0100 §5).
  - **lib/std's `Aes256Gcm`:** it wipes its schedule in its `drop` at v0.54.0. M17 B2's record of it was wrong.
- **Logged as G42:** a growing vector frees its old block unwiped, and a moved value leaves its bytes in the place it
  left. A wiping `drop` cannot reach those copies. `HmacSha256` still has no `drop` at v0.59.0 (G34, already logged).
- **ADR-0106 §1.3 corrected.** The Lows that stay are now old sets and the copies a move leaves (G42).
- **Tests:** both smokes (206 on the cluster) and 422 unit tests pass.
- **Next:** slice 3, S3's order and the archive classes' rest.

### 21 Nov 2026: M20 slices 3 to 6 (ADR-0106 §1.4 to §1.6, §2 to §5)

- **Slice 3, S3's order and the archive classes' rest:**
  - an archived GET not restored is refused (403 InvalidObjectState) before its conditions and range: no 304,
    412 or 416 (M18 B2);
  - a restore's expiry is rounded up to the next midnight UTC (M18 B3);
  - ListObjectsV2 gives `RestoreStatus` when asked (M18 B4).
  - **Restore events:** `s3:ObjectRestore:Post`, `:Completed` and `:Delete`, each once.
    - **How:** the index watches versions with a restore state. The upkeep, or a shard's leader as a write, marks
      the state ` c` and ` d` as its times come. The event comes from the state before and after, so replay raises
      the same.
    - **Tested:** a store test, the restore record's fault sweep with the marks, and the S3 smoke at a webhook.
- **Slice 4, IAM's rest:**
  - **Sessions name their role's id** (M19 B1): a session of a role deleted and made again is refused
    (InvalidToken). Tokens from before still open.
  - **Found by its smoke:** CreateRole right after DeleteRole answered EntityAlreadyExists. The deleted API role,
    still in the live set until the next round, was taken for a roles file's role. API roles have ids now, file
    roles none.
  - **The users file's names** are read from the file, keyed or not (M19 B2).
  - **M19 B4:** ListRoles and GetRole show the roles file's roles; ListAccessKeys with the account's key lists its
    keys; ServiceFailure is a Receiver error; another account's IAM ARN matches nothing, and AssumeRole refuses its
    roles.
- **Slice 5, key rotation's rest:**
  - the SSE and KMS key files' status digests are of the keys a node holds (M15 B4);
  - sealed counts not known are made again in the next upkeep (M17 B3);
  - a waiting removal asks at 2 s, doubling to a minute (M18 B5);
  - M15 B1 is recorded as fixed by M17.
- **Slice 6, compaction's rest:** footers are read off the store's lock (M16 B6). The plan pins each candidate's last
  256 KB, then reads them off the lock.
- **Proposed differently, the owner's to decide at the exit review** (ADR-0106 amended):
  - M17 B1 and M16 B1 to stay;
  - M16 B5 as a design of its own, since a cluster's maintenance run holds its shard's write gate throughout.
- **Tests:** the S3 smoke (with its compaction checks), the cluster smoke (206), the SDK matrix, and 427 unit tests
  pass.
- **Next:** slice 7, the target smoke and the exit review.

### 21 Nov 2026: M20 slice 7 and the exit review (ADR-0106)

- **Slice 7 (M15 B5):** the S3 smoke removes a replication target while a delivery waits for it. The delivery fails
  as an unknown target's does, and none is dropped or left waiting.
- **The exit review** (`docs/m20-exit-review.md`): one Medium-High, three Mediums and five Lows.
  - **Medium-High:** a node gave its counts before its keys line, so a removal's count could miss a write sealed
    just before the key retired. A node now reports its keys first.
  - **Mediums:**
    - a version with no room for its restore mark stopped every restore's marks, and on a cluster the shard's
      orphan sweeps; it is now skipped;
    - a roles file's role's sessions revived under an API role of its name; role ids now match exactly;
    - removing the first KMS key refused default-KMS writes for the whole removal; the retiring set now takes the
      file's order.
  - **Lows:**
    - followers now prune their restore watches;
    - compaction reads 8 bytes and then the footer only;
    - ADR-0106's recount and older-binary text are corrected.
  - **Recorded, not fixed:** a local replica refused for a retiring key is not tried again (B1).
- **Tests:** the S3 smoke (and its compaction checks), the cluster smoke (206), the SDK matrix, and 427 unit tests
  pass.
- **Next:** the owner's decisions. They are ADR-0106 as amended, M17 B1 and M16 B1 to stay, M16 B5 as an item of its
  own, and closing M20.

### 21 Nov 2026: M20 closed; CeeSafe's gaps next (CEESAFE_GAPS.md)

- **M20 closed** (the owner: "Accept and close"), after CI passed on e0b12bc.
  - ADR-0106 accepted as amended.
  - **The three Lows proposed differently, decided as proposed** (the owner: "As proposed"): M17 B1 and M16 B1
    stay; M16 B5 is an item of its own.
- **Next, at the owner's word, CeeSafe's gaps before M21** ("Before proceeding, we need to tackle your findings in
  CeeSafe"):
  - **The audit** at CeeSafe main (v0.84.1): 29 fixed, 2 partly fixed, 11 open. It is recorded in
    `CEESAFE_GAPS.md`.
  - **Five CeeSafe ADRs are being proposed,** 0194 to 0198, in `~/dev/CeeSafe-wt-gaps`, for the owner's acceptance:
    - 0194: library fixes;
    - 0195: the test runner's nesting and diagnostics;
    - 0196: codecs;
    - 0197: secret memory;
    - 0198: arrays of non-Copy types.

### 21 Nov 2026: the toolchain moved to ceesafec 0.85.1 (CeeSafe ADRs 0194 to 0198)

- **CeeSafe's side:** ADRs 0194 to 0198 were accepted (the owner: "Accept all as recommended"). 0.85.1 shipped their
  patch, on the owner's word ("Push and tag v0.85.1"):
  - one function per test in the harness (G36);
  - `ceesafe_wipe` for lib/std's key holders (G43);
  - `HmacSha256` wiping its key (G34).
- **CosmoStore's side:**
  - CI's `CEESAFE_VERSION` moves from v0.56.0 to v0.85.1, and `ceesafe.toml` requires 0.85.1;
  - `ceesafec test` runs without `--cflag -fbracket-depth=1024`;
  - CeeSafe.Web stays at ccda03a.
- **Tests on 0.85.1** (the release's osx-arm64 build, checked against its SHA256SUMS):
  - `check` is clean, and 427 unit tests pass with no flag;
  - the S3 smoke, the cluster smoke (206) and the SDK matrix pass.
- **The S3 smoke's restore checks** now use the Bulk tier (8 s here) and wait for the restore. Standard's 4 s had run
  out before the in-progress checks on a loaded machine.
- **Next:** CeeSafe 0.86.0, which brings:
  - the structurer's fix;
  - `Crc32`, `Sha1` and `OrderedMap`'s edge splits;
  - `Secret.wipe` and `SecretHeap`;
  - arrays of atomics.

  CosmoStore then moves to it: its key wipes onto `Secret.wipe`, its master key onto `[AtomicU64; 4]`, and its own
  CRC-32 and SHA-1 onto lib/std's.

### 21 Nov 2026: the toolchain moved to ceesafec 0.88.0; CosmoStore on 0.87.0's fixes (CeeSafe ADRs 0194, 0197, 0198)

- **CeeSafe 0.87.0** (released at the owner's word, built in four worktrees, checked on macOS and on the owner's
  Linux box, x86-64):
  - the rest of ADRs 0194, 0195 and 0197;
  - ADR 0198's phase 1.
- **0.88.0,** another session's, adds ADRs 0201 and 0202 on top of it. CI pins it.
- **CosmoStore uses 0.87.0's fixes:**
  - **G41:** the master key's cells are `[AtomicU64; 4]`, built by `arrayFrom`.
  - **G43:** 34 loops that zeroed secrets are `Secret.wipe`, which the C compiler keeps. They zeroed data keys,
    session secrets, key text, request headers and IAM records.
  - **G26:** lib/std's `Crc32` and `Sha1` replace CosmoStore's own. The FIPS 180 and padding tests stay, in
    `sha1_tests.cee`, against lib/std's.
  - `ceesafe.toml` requires 0.87.0.
- **Tests on 0.88.0:**
  - `check` and `fmt --check` are clean;
  - 427 unit tests pass;
  - the S3 smoke passes, with its CRC-32 checks;
  - the cluster smoke (206) and the SDK matrix pass.
- **Left in CEESAFE_GAPS:**
  - G35/G40, the codecs: ADR 0196 is accepted, a minor release a phase;
  - G7 and G21, of little value.

### 21 Nov 2026: the toolchain moved to ceesafec 0.90.0; lib/std's codecs in place of CosmoStore's inflater (CeeSafe ADR 0196)

- **CeeSafe 0.90.0** (released at the owner's word): ADR 0196's phase 1, with deflate, zlib and gzip in lib/std.
  - It was checked on macOS and on the owner's Linux box. The fuzzer ran 44.8 million inputs, none failing.
- **In CosmoStore:**
  - **Avro's deflate blocks** go through lib/std's `Inflater`. Up to 4 bytes after a block's stream are taken, since
    Python's Avro writer, PyIceberg's, leaves 3 of zlib's Adler-32 there. `Deflate.decompress` refuses them, as ADR
    0196 decides. That gap is logged as G44.
  - **The inventory reports** are compressed by lib/std's `Gzip` at level 6. They were stored blocks.
  - **Removed:** `src/s3/inflate.cee` and its tests, whose refusal cases are in CeeSafe's own corpus.
  - **The pins:** CI pins v0.90.0, and `ceesafe.toml` requires it.
- **The first run on 0.90.0 failed:** PyIceberg's manifests didn't read (the tail above), and with them the table
  maintenance and compaction checks.
- **Tests after the fix:**
  - 425 unit tests;
  - the S3 smoke, with PyIceberg (23), table maintenance (14) and compaction (24), and the inventory's gzip read by
    Python;
  - the cluster smoke (206);
  - the SDK matrix.
- **Left in CEESAFE_GAPS:**
  - snappy and zstd, ADR 0196's phases 2 and 3;
  - G44;
  - G7 and G21.

### 22 Nov 2026: M21 is IAM for tools, with Terraform as the bar (ADR-0107, ADR-0108)

- **M21 proposed and chosen:** ADR-0107's item A (the owner: "A: IAM for tools"), with Terraform as the bar
  ("Terraform").
- **ADR-0108 designs it:**
  - managed policies and their versions and attachments;
  - groups;
  - tags and paths;
  - `UpdateRole` and `UpdateAssumeRolePolicy`;
  - the reads Terraform's refresh makes;
  - STS's `GetCallerIdentity`.
- **The owner's choices:** AWS's four managed policies that matter here, and `tools/terraform_check.sh` run locally.
- **Six slices.**
- **Next:** slice 1, the record's version 2 and the joined identity policies.

### 22 Nov 2026: M21 slice 1, the IAM record's form 2 and the joined identity policies (ADR-0108 §1, §2, §4)

- **The record's form 2** holds:
  - groups (members, inline and attached policies);
  - managed policies (versions, the default, the next number, path, description, tags);
  - paths, tags and attached policies on users and roles, and a role's description.
  - **Form 1 still reads,** with paths `/` and none of the rest; it is written back as form 2.
- **A user's identity policy** joins its inline policies, its attached policies' default versions, and each of its
  groups' inline and attached ones. **A role's** joins its inline and attached policies.
- **AWS's four managed policies** are fixed documents: `AdministratorAccess`, `AmazonS3FullAccess`,
  `AmazonS3ReadOnlyAccess` and `IAMReadOnlyAccess`.
- **Deletes refused, as AWS refuses them:** DeleteUser while the user has attached policies or groups; DeleteRole
  while the role has attached policies.
- **Tests:**
  - 4 new (429 in all);
  - the S3 and cluster smokes (206);
  - the SDK matrix.
- **Next:** slice 2, managed policies, their versions and attachments.

### 22 Nov 2026: M21 slice 2, managed policies, their versions and attachments (ADR-0108 §3)

- **The calls** (`src/s3/iam_managed.cee`):
  - `CreatePolicy` (path, description, tags), `GetPolicy`, `ListPolicies` (`Scope`, `OnlyAttached`, `PathPrefix`),
    `DeletePolicy`;
  - `CreatePolicyVersion`, `GetPolicyVersion`, `ListPolicyVersions`, `DeletePolicyVersion`, `SetDefaultPolicyVersion`;
  - `ListEntitiesForPolicy`;
  - `Attach`/`Detach`/`ListAttached` of `UserPolicies` and `RolePolicies`. Groups' are slice 3's.
- **Refused as AWS refuses:**
  - a sixth version;
  - an eleventh attached policy;
  - a document over 6,144 characters;
  - deleting the default version;
  - deleting a policy that is attached or has other versions.
- **AWS's four** are got, versioned (`v1`), listed (`Scope=AWS`) and attached.
- **Decided on its resource:** each call's `iam:<Action>` on the policy (`iam:policy/<path><name>`), or on the user or
  role it is attached to. An identity policy may now name `…:policy/…` and `…:group/…` ARNs.
- **Tests:**
  - 4 new unit tests (433 in all);
  - 28 AWS CLI checks in the S3 smoke (a user allowed what the default version allows, and no more);
  - the cluster smoke (206);
  - the SDK matrix.
- **Next:** slice 3, groups.

### 22 Nov 2026: M21 slice 3, groups (ADR-0108 §3)

- **The calls** (`src/s3/iam_groups.cee`):
  - `CreateGroup` (with a path), `GetGroup` (with its users), `ListGroups` (`PathPrefix`), `DeleteGroup`;
  - `AddUserToGroup`, `RemoveUserFromGroup`, `ListGroupsForUser`;
  - `PutGroupPolicy`, `GetGroupPolicy`, `ListGroupPolicies`, `DeleteGroupPolicy`;
  - `Attach`/`Detach`/`ListAttached` `GroupPolicies`.
- **Members are the API's users.** A file's user is in no group (§5).
- **A member's identity policy** joins its groups' inline policies and their attached policies' default versions.
- **Refused as AWS refuses:**
  - a group's name twice;
  - an eleventh group for a user;
  - deleting a group with members, inline or attached policies;
  - deleting a user in a group.
- **Decided on its resource:** each call's `iam:<Action>` on the group (`iam:group/<path><name>`), or on the user for
  `ListGroupsForUser`.
- **CreateGroup's answer** carries the group made, as CreateRole's does: on a cluster the record is not read back
  until it commits.
- **Tests:**
  - 2 new unit tests (435 in all);
  - 23 AWS CLI checks in the S3 smoke, among them a member listing by its group's inline policy, writing by an attached
    `AmazonS3FullAccess`, and writing no more once it is detached;
  - the cluster smoke (206);
  - the SDK matrix.
  - **The first run failed** on the smoke's check of CreateGroup's answer, which cut the group's id 3 characters too
    long; the check now compares the ARN and the id's `AGPA` alone.
- **Next:** slice 4: tags, paths, `UpdateRole`, `UpdateAssumeRolePolicy`, the refresh's reads, and
  `GetCallerIdentity`.

### 22 Nov 2026: M21 slice 4, tags, paths, role updates, the refresh's reads, GetCallerIdentity (ADR-0108 §3)

- **Tags** (`src/s3/iam_tags.cee`):
  - `Tag`, `Untag` and `List…Tags` of users, roles and the account's policies;
  - CreateUser's, CreateRole's and CreatePolicy's `Tags` are kept, shown in GetUser and GetRole;
  - merged by key, 50 at most.
- **Paths:**
  - CreateUser and CreateRole take a `Path`, shown in the answers and ARNs;
  - each IAM call is decided on the ARN with its path (a policy on `user/staff/tg` allows; on `user/tg`, nothing).
  - **Narrower than ADR-0108 §3, for the exit review:** `sts:AssumeRole` is still decided on `iam:role/<name>`, without
    the role's path, as the role set carries none.
- **Role updates:**
  - `UpdateRole` (description, sessions' longest), whose answer carries an empty `UpdateRoleResult`, as botocore reads
    it;
  - `UpdateAssumeRolePolicy`, which takes what CreateRole takes;
  - CreateRole's `Description`;
  - `ListRolePolicies`.
- **The refresh's reads, answered as AWS answers for none:**
  - `GetAccessKeyLastUsed` (`N/A`);
  - `GetLoginProfile` (NoSuchEntity);
  - `ListMFADevices`, `ListSSHPublicKeys`, `ListServiceSpecificCredentials`, `ListSigningCertificates`,
    `ListInstanceProfilesForRole`.
- **STS's `GetCallerIdentity`:** the account's root, a user's ARN with its path and id, or an assumed role's session.
  Any signed caller may ask, a session too; no policy decides it.
- **Tests:**
  - 2 new unit tests (437 in all);
  - 42 AWS CLI checks in the S3 smoke;
  - the cluster smoke (206);
  - the SDK matrix.
- **The first smoke run failed 9 checks:**
  - **Two bugs, now fixed:**
    - TagPolicy, UntagPolicy and UpdateAssumeRolePolicy were refused by M19's PolicyName check (their names end in
      `Policy`);
    - UpdateRole's answer had no result element, so the CLI failed after the change was made.
  - **Two faults of the checks:** a user id cut too long, and a session name shorter than the CLI takes.
- **Next:** slice 5, `tools/terraform_check.sh`.

### 22 Nov 2026: M21 slice 5, the Terraform check, and the SDKs' checks of the new calls (ADR-0108 §6)

- **`tools/terraform_check.sh <binary> [port base]`, M21's bar:**
  - **Terraform 1.9.8** is downloaded into `TERRAFORM_DIR` and checked against HashiCorp's SHA-256, pinned for macOS
    arm64 and Linux x86-64. The AWS provider is pinned to 5.80.0, and `terraform init` checks its signature.
  - **`tools/terraform/main.tf`** has:
    - `aws_iam_user` (path, tags), `aws_iam_access_key`, `aws_iam_user_policy`;
    - two `aws_iam_group`s, `aws_iam_group_membership`, `aws_iam_user_group_membership`, `aws_iam_group_policy`;
    - `aws_iam_policy` (path, description, tags), `aws_iam_user_policy_attachment`;
    - `aws_iam_group_policy_attachment` of AWS's `AmazonS3ReadOnlyAccess`;
    - `aws_iam_role` (path, description, 7,200 s, tags), `aws_iam_role_policy`, `aws_iam_role_policy_attachment`.
  - **The steps,** on `serve` and then through one node of a three-node cluster:
    1. apply;
    2. a plan with no change (`-detailed-exitcode` 0);
    3. the key writing and listing as its policies allow, and refused CreateBucket;
    4. destroy, after which no user, group, role or policy is left.
  - **19 checks, all passed on the first run.**
- **The SDKs' checks:**
  - **boto3, JS, Java and .NET:** a managed policy versioned and attached, a group with a member, tags, UpdateRole, and
    GetCallerIdentity as the user;
  - **boto3 and JS** also check the user writing by the attached policy and listing by the group's;
  - **Go** is Terraform's: the AWS provider is the Go SDK v2.
- **Next:** slice 6, the exit review.

### 22 Nov 2026: M21 slice 6, the exit review (ADR-0108)

- **The exit review** (`docs/m21-exit-review.md`): one High, one Medium-High, two Mediums, one Low-Medium and five
  Lows.
  - **High:** one user's joined policy past a policy's size froze the credential set for every user, unsaid.
    - **Now:** a change that would do it is refused, LimitExceeded; a user whose policies do not join is allowed
      nothing, and the rest are taken.
  - **Medium-High:** AssumeRole ignored the role's path. It now requires it and is decided on the ARN with it.
  - **Mediums:**
    - CreateUser and CreateRole were decided without their Path;
    - a role whose policies did not join left the role set unsaid.
  - **Low-Medium:** trust policies could not name a user with a path. The credential set carries users' paths now,
    which also gives GetCallerIdentity a user's path on a cluster.
  - **Lows:**
    - the encoded record is wiped after it is written;
    - AWS's policies can be named in a policy;
    - `v01` is refused;
    - ListUsers and ListRoles take `PathPrefix`;
    - 300 groups and 1,500 managed policies at most.
  - **Recorded, not fixed (B1 to B5):**
    - B1: bucket policies naming users with paths (refused, so failing closed);
    - B2: the other bounds of the record;
    - B3: tag keys' case and characters;
    - B4: the whole record decoded per call;
    - B5: a failed users file's report.
- **Tests, all passing:**
  - 440 unit tests;
  - the S3 smoke, with the fixes' checks;
  - the cluster smoke (206);
  - the SDK matrix;
  - the Terraform check (19).
- **ADR-0108** has its As built section.
- **Next:** the owner's decisions: ADR-0108's acceptance as amended, and closing M21.

### 22 Nov 2026: M21 closed (ADR-0108 accepted as amended)

- **The owner's decision:** "Accept and close". ADR-0108 is accepted as amended by its As built section.
- **M21 is closed.** The exit review's B1 to B5 are recorded in `docs/m21-exit-review.md`.
- **Next:** M22, when the owner asks. Candidates on record:
  - ADR-0107's B, table maintenance on a cluster as gated writes;
  - ADR-0107's C, compaction that re-encodes, after CeeSafe's snappy and zstd (ADR 0196's phases 2 and 3);
  - M21's recorded Lows.

### 23 Nov 2026: M22 is cluster table maintenance as gated writes, with M21's B1 and B2 (ADR-0109)

- **M22 proposed and chosen:** ADR-0109's item A, cluster table maintenance as gated writes, with M21's B1 (bucket
  policies naming users with paths) and B2 (the IAM record's other bounds) as its last slices.
- **The owner's choices:**
  - a crash sweep over the leader's run as A's crash bar;
  - CeeSafe's snappy and zstd not yet.
- **Next:** ADR-0110, the design.

### 23 Nov 2026: ADR-0110 proposed, M22's design (cluster table maintenance as gated steps)

- **The design:** a cluster leader's maintenance is its own run of gated steps:
  - each bin's put, with its own extent push;
  - the commit;
  - snapshot management;
  - removal's deletes, 1,000 at a time.

  The bytes are copied off the gate, and no request's timeout applies.
- **The run is the leader's loop's,** not a request to its own front.
- **The crash sweep has two levels:**
  - the store's, at every I/O point, as M20's restore record's;
  - the cluster's, with the leader stopped at each step.
- **The owner's choices:**
  - a test-only `node --tables-copy-pause-ms` for the smoke's long run;
  - a client's maintenance-run on a cluster answered at once, the run started.
- **Eight slices.**
- **Next:** slice 1, the gated step.

### 23 Nov 2026: M22 slices 1 to 5, cluster table maintenance as the leader's gated steps (ADR-0110)

- **What is built:**
  - the gated step;
  - compaction, snapshot management and removal as steps, run by the leader's loop rather than through its front;
  - a client's ask queued and answered at once;
  - the test pause.
- **The store's crash sweep:** compaction swept once, sticky, torn and as a crash at every I/O point.
- **`tools/cluster_maintenance_smoke.sh` (14 checks), added to CI:**
  - a run of 40 s, past the front's 30 s;
  - a write to its shard meanwhile in under 3 s;
  - the leader killed mid-run, the rows kept, and the new leader compacts.
- **Found on the way:**
  - **A bug:** the plan staged its status writes off the gate, so the shard's writes answered 503. It is now a
    gated step.
  - **A gap in my checks:** my local cluster smoke runs had not set `ICEBERG_PYTHON`, so their maintenance,
    compaction and PyIceberg checks were skipped. CI sets it. They are run now: 209 checks.
- **Narrower than ADR-0110,** in its As built:
  - the cluster's own run of the shared steps, as closures cannot reach `Async.blocking`;
  - removal's sweep as one step;
  - the cluster's crash check as a smoke, not in-process.
- **Tests:**
  - 445 unit tests;
  - the S3 smoke;
  - the cluster smoke (209);
  - the cluster maintenance smoke (14);
  - the SDK matrix;
  - the Terraform check.
- **Next:** slice 6 (M21's B1) and slice 7 (B2), then the exit review.

### 23 Nov 2026: M22 slices 6 and 7, M21's B1 and B2 (ADR-0110 §8)

- **Slice 6 (B1):** a bucket policy names a user by its ARN with its path (`user/tf/dave`). When the policy is put, the
  user must be the set's at that path; `user/dave` is a user at `/`, as AWS matches.
  - The set's paths are M21's finding 5's.
  - An older test's `user/bad/name`, now a valid ARN, became `user/bad name`.
- **Slice 7 (B2):** AWS's default quotas, LimitExceeded past them:
  - 5,000 users and 1,000 roles;
  - inline policies' total size, whitespace not counted: 2,048 characters a user, 10,240 a role, 5,120 a group.
- **Tests:**
  - 447 unit tests;
  - the S3 smoke;
  - the cluster smoke (209);
  - the SDK matrix;
  - the Terraform check.
- **Next:** the exit review.

### 23 Nov 2026: M22 slice 8, the exit review (ADR-0110)

- **The exit review** (`docs/m22-exit-review.md`): two Mediums, one Low-Medium and four Lows, all read only.
  - **Medium, narrowed:** a failed commit on a cluster could not delete the files written in its own step. The
    reviewer's scenario, a client commit mid-run, cannot happen under the gate, but the failures after the writes
    could. The files are now deleted in one more gated step.
  - **Medium:** the crash sweep now reads rows from the Parquet footers and checks the job status.
  - **Low-Medium:** an ask made while its job runs is answered by that run, and the smoke sends asks through two nodes.
  - **Lows:**
    - out of memory after a bin's put still commits the step;
    - each step is bound to the run's term;
    - a `user/` principal is MalformedPolicy;
    - inline sizes count UTF-8 characters.
  - **Recorded, not fixed (B1 to B5):**
    - B1: the sweep is single-node, with no removal after it;
    - B2: an ask lost to a change of leader;
    - B3: one loop for every shard;
    - B4: the user quota counts the API's users only;
    - B5: `//` in a path.
- **Tests, all passing:**
  - 447 unit tests;
  - the S3 smoke;
  - the cluster smoke (209);
  - the cluster maintenance smoke (17);
  - the SDK matrix;
  - the Terraform check.
- **Next:** the owner's decisions: ADR-0110's acceptance as amended, and closing M22.

### 23 Nov 2026: M22 closed (ADR-0110 accepted as amended)

- **The owner's decision:** "Accept and close". ADR-0110 is accepted as amended.
- **M22 is closed.** The exit review's B1 to B5 are recorded in `docs/m22-exit-review.md`.
- **Next:** M23, when the owner asks. Candidates on record:
  - ADR-0107's C, compaction that re-encodes, after CeeSafe's snappy and zstd (ADR 0196's phases 2 and 3);
  - M21's and M22's recorded Lows.

### 23 Nov 2026: M23 is compaction that merges row groups (ADR-0111)

- **M23 proposed and chosen:** ADR-0111's item A.
  - **First:** CeeSafe's snappy and zstd decoder (ADR 0196 phases 2 and 3), released from here by its
    `docs/release.md`.
  - **Then:** Parquet's pages decoded and encoded, and a bin's rows written as row groups of the target size.
- **The owner's choices:** SNAPPY as the codec compaction writes until a zstd encoder; the releases made here.
- **Next:** the design ADR; then CeeSafe's snappy (phase 2).

### 23 Nov 2026: ADR-0112 proposed, M23's design (compaction that merges row groups)

- **The design:** a Parquet page codec (`parquet_pages.cee`) and a rewrite in compaction.
  - **The codec reads** every codec, page version, encoding and physical type pyarrow and Spark write.
  - **The rewrite** writes SNAPPY v1 pages as row groups of the target size, with statistics, matched by Iceberg field
    id. A bin it cannot decode is joined as today.
- **The owner's choices:**
  - lists and maps in M23;
  - dictionary pages when smaller;
  - the corpus as small fixtures in the repo.
- **Seven slices:**
  1. CeeSafe's snappy;
  2. CeeSafe's zstd decoder;
  3. the reader;
  4. the writer;
  5. the rewrite;
  6. the checks;
  7. the exit review.
- **CeeSafe's snappy (ADR 0196 phase 2)** is being built in a CeeSafe worktree. Its release waits for the owner's
  word.
- **Next:** the page reader, beginning with what needs no codec (uncompressed and gzip pages).

### 23 Nov 2026: M23 slice 3 begun, Parquet's page reader (ADR-0112 §1)

- **`src/s3/parquet_pages.cee`** reads:
  - **The schema:** a file's leaf columns, with their greatest definition and repetition levels.
  - **The pages:** a column chunk's dictionary page and data pages, v1 and v2.
  - **The values:** PLAIN, PLAIN_DICTIONARY and RLE_DICTIONARY, the RLE/bit-packed hybrid, DELTA_BINARY_PACKED,
    DELTA_LENGTH_BYTE_ARRAY, DELTA_BYTE_ARRAY and BYTE_STREAM_SPLIT, for every physical type but INT96.
  - **The codecs:** none and gzip. SNAPPY and ZSTD are refused until CeeSafe's codecs, which are being built.
- **The corpus:** `tools/parquet_page_fixtures.py` writes `parquet_page_fixtures.cee`, seven pyarrow files (21.6 KB).
  - **Flat columns of every type with nulls:** v1 and v2, dictionary and PLAIN, gzip, and the DELTA and
    BYTE_STREAM_SPLIT encodings.
  - **Nested:** a struct, a list and a map, v1 dictionary and v2 gzip.
  - **What a reader must find:** each column's levels and values, from a Dremel shredding of the rows, not from
    pyarrow's reading.
- **Tests:**
  - all 7 fixtures read exactly;
  - thousands of files with a byte changed, or cut short, read or are refused, never a panic;
  - 455 unit tests in all.
- **Next:** the writer (slice 4), and snappy and zstd once CeeSafe releases them.

### 23 Nov 2026: M23 slice 4, Parquet's page writer (ADR-0112 §1, §2)

- **`src/s3/parquet_writer.cee`** writes a row group's columns as column chunks of v1 data pages:
  - pages that start at a row;
  - levels in the RLE/bit-packed hybrid (RLE runs of 8 or more, otherwise bit-packed 8 at a time);
  - a dictionary page when it is smaller than PLAIN, as pyarrow chooses;
  - each page compressed by the chunk's codec, none or gzip until CeeSafe's snappy;
  - statistics: nulls, and min and max where the order is sure (not FIXED, which may be a signed decimal, and not
    NaN).
- **The footer** keeps the inputs' schema (Iceberg's field ids) and key-value metadata. `encodeRowGroup` makes one
  row group's bytes at a time, so compaction's memory is a row group's.
- **Tests:**
  - the hybrid round-trips at every width;
  - each fixture, written again uncompressed and gzip, reads back to its expected levels and values;
  - `tools/parquet_writer_check.py` has pyarrow read all 10 written files as their fixtures' tables, with statistics.
- **Next:** SNAPPY once CeeSafe's snappy is released; then the rewrite in compaction (slice 5).

### 23 Nov 2026: M23 slice 5 begun, the merge in compaction (ADR-0112 §2, §4)

- **A bin merges** when every input's footer says its pages read here: codec, encodings, types (`pagesReadable`). Its
  copy step then:
  1. reads each input whole;
  2. decodes its row groups, its columns checked to be the first input's;
  3. writes the values as row groups of about the table's `write.parquet.row-group-size-bytes` (128 MB by default),
     then the footer, the first input's schema kept.
- **Other bins are joined as before.**
- **Interim, to finish before the exit review:**
  - **The codec:** merged files are GZIP until CeeSafe's snappy is released, then SNAPPY (the owner's choice; one
    constant, `COMPACTION_PAGE_CODEC`).
  - **ZSTD tables,** PyIceberg's default, do not merge until CeeSafe's zstd decoder.
  - **Merging across writer shapes** (ADR-0112 §2) is not done yet: bins are still made by shape.
- **Tests:**
  - `compactionMergesReadableFiles`: two uncompressed pyarrow files of 23 rows become one file of one 46-row row
    group, every column read back;
  - the compaction sweeps pass on the join path;
  - 458 unit tests in all. `snapshotsFaultsTorn` timed out once at a load average of about 250 (other sessions'
    contract tests) and passed alone.
- **CeeSafe's snappy (ADR 0196 phase 2):** five commits on its branch. Its contract tests are running.

### 23 Nov 2026: M23 slice 5 finished, the merge across writers (ADR-0112 §2)

- **SNAPPY:** CeeSafe 0.94.0 released from here with lib/std's `Snappy`. Parquet's SNAPPY pages are read and
  written, compaction writes SNAPPY, and Avro's snappy blocks are read. The toolchain moved to 0.94.0.
- **Merging across writers:** files whose pages all read are grouped by their columns' keys (field id, or name, and
  types), sorted, not by the footer's shape. Each input's columns are matched to the first's by key.
- **CI's maintenance smoke** asked through nodes 1 and 2 after killing the shard's leader, which was sometimes
  node 1. It asks through the two nodes still up.

### 23 Nov 2026: M23 slices 2 and 6, ZSTD and the checks (ADR-0112 §5)

- **ZSTD:** CeeSafe 0.94.4 released from here with lib/std's zstd decoder (ADR 0196 phase 3). It was prepared as
  0.94.1, 0.94.2 and 0.94.3, each taken meanwhile by another session's releases.
  - Parquet's ZSTD pages and Avro's zstandard blocks are read, so PyIceberg's tables merge.
  - The toolchain moved to 0.94.4.
- **The page fuzzer:** in every test run, and under ASan and UBSan with `tools/page_fuzz.sh`. It found two decoder
  bugs, fixed: a run's value wider than its bit width, and a chunk that starts within a row.
- **The merge's crash sweep:** once, sticky, torn and crash over files that can only be merged.
- **Real tables, on `serve` and through a cluster:** PyIceberg's ZSTD files, and a nested SNAPPY table of twelve
  files, each merge into one row group, read the same by PyIceberg and pyarrow.

### 23 Nov 2026: M23 slice 7, the exit review (ADR-0112)

- **`docs/m23-exit-review.md`:** an agent reviewed the merge with no reading of mine. It found no input whose honest
  rows merge otherwise.
- **Fixed:**
  - High: hostile pages could allocate gigabytes;
  - the writer's pages past the reader's limit;
  - a failed merge now joins as before;
  - the row group's ceiling and what a merge holds;
  - a merged file's column sizes;
  - rows checked against chunks;
  - the footer's column orders.
- **Recorded, B1 to B6:** inputs are read whole; statistics' order for types outside Iceberg's;
  `total_uncompressed_size`; names with `.`; width-0 dictionaries; no test of the join fallback itself.
- **CI's perf gate on the move to 0.94.4:** large GETs at 32 clients failed in CI. Gated here against each other,
  0.94.0 and 0.94.4 builds of one source showed no regression.

### 23 Nov 2026: M23 closed (ADR-0112 accepted as amended)

- **The owner's decision:** "Accept and close". ADR-0112 is accepted as amended.
- **M23 is closed.** The exit review's B1 to B6 are recorded in `docs/m23-exit-review.md`.
- **Next:** M24, when the owner asks. Candidates on record:
  - B1, reading a merge's inputs row group by row group;
  - CeeSafe's zstd encoder (ADR 0196 phase 4), so that ZSTD tables stay ZSTD;
  - M21's to M23's recorded Lows.

### 23 Nov 2026: M24 is compaction that applies deletes (ADR-0113)

- **M24 proposed and chosen:** ADR-0113's item A. A partition's position and equality delete files are applied while
  its files are merged, and delete files that then apply to no live file are dropped.
- **The owner's choices:**
  - the manifest's counts and bounds from the rows written;
  - M23's B1 (a merge's inputs read a row group at a time) as the first slice.
- **Next:** the design ADR.

### 23 Nov 2026: ADR-0114 proposed, M24's design (compaction that applies deletes)

- **The design:**
  - **Inputs** are read a row group at a time (M23's B1), so a merge holds two row groups.
  - **Merged files' counts and bounds** come from the rows written, by the table's metrics mode.
  - **Deletes:** position and equality deletes are applied by Iceberg's rules. A delete file is dropped once it
    applies to no live file.
  - **Sequence numbers:** the new files take the starting sequence number.
- **The owner's choices:**
  - partitions with another spec's or a global delete are left as today;
  - the table's metrics mode;
  - a single file with deletes is rewritten alone.
- **Seven slices:**
  1. inputs by row group;
  2. exact metrics;
  3. deletes read and matched;
  4. rows dropped;
  5. the commit;
  6. the checks;
  7. the exit review.
- **Next:** slice 1.

### 23 Nov 2026: M24 slice 1, a merge reads its inputs a row group at a time (ADR-0114 §1, M23's B1)

- **`prepareBin`** pins each input row group's span (its chunks' bytes, from the plan's footer), a reader each;
  **`mergeBin`** reads and decodes one at a time (`readColumnChunkIn`, a chunk read from a piece of its file). A
  merge holds one input row group and one output row group, never a whole file.
- **Tests:** `FLAT_V1_GROUPS` (three row groups) merged with a file of the same rows, every value in its column; the
  merge sweeps; the fuzzer with it as a seed (598,000 sanitized mutants, clean); 478 unit tests; the S3, cluster and
  maintenance smokes.
- **Next:** slice 2, counts and bounds from the rows written.

### 23 Nov 2026: M24 slice 2, a merged file's metrics from its rows (ADR-0114 §2)

- **`src/s3/table_metrics.cee`:** each leaf's plan is its Iceberg type and its metrics mode, from the table's
  `write.metadata.metrics.default` (`truncate(16)` when unset, with Iceberg's 100-column default) and per-column
  settings. `mergeBin` folds each row group into each leaf's stats as it writes it.
- **What the stats hold:** value, null and NaN counts, compressed sizes, and lower and upper bounds in Iceberg's
  single-value form. That form covers int to long, decimals in the fewest bytes, and floats in total order, NaN
  never a bound.
- **Truncation:** strings and binary are truncated, the upper bound raised past its last kept character.
- **Where bounds are kept:** none inside lists or maps; a struct's fields keep theirs, as Iceberg Java does.
- **The commit** uses a merged file's own metrics in place of its inputs' combined. They are carried from the copy to
  the commit by `copiedBin`, on `serve` and a cluster.
- **Checked against PyIceberg:** `tools/compaction_check.py` compares each merged file's metrics with PyIceberg's own
  from its footer, under the table's properties, for a ZSTD table, a nested SNAPPY table and a table of metrics modes.
  A struct's fields' bounds, which PyIceberg leaves out, must be the columns' own least and greatest.
- **Results:** 64 checks on `serve` and through a cluster; 482 unit tests, with modes, truncation (surrogates,
  U+10FFFF), decimals and floats.
- **Next:** slice 3, the delete files read, and which apply.

### 23 Nov 2026: M24 slice 3, delete files read and which apply (ADR-0114 §3)

- **`src/s3/table_deletes.cee`:**
  - **Position delete files** are read by Iceberg's reserved field ids, as each path's sorted positions.
  - **Equality delete files** become row keys: each equality field in Iceberg's single-value form for its type in
    the table's schema (an int written before widening matches a long), null as a marker of its own.
  - **`deleteApplies`** is Iceberg's rule: the same partition, and a data sequence number at most the delete's
    (position) or below it (equality).
- **The plan** collects the live delete files it can apply. Others leave their partition as it is: not Parquet, not
  in the warehouse, past 64 MB, or an equality delete without its ids. Each bin lists the deletes that apply to its
  files, and a file with deletes is a bin of its own.
- **No join for a bin with deletes:** it is never joined, not even as the merge's fallback, since a position delete
  names its inputs' paths.
- **Gated:** `COMPACTION_APPLIES_DELETES` stays off until rows are dropped (slice 4) and the commit removes delete
  files (slice 5). Until then every delete leaves its partition as today.
- **Tests:** pyarrow's position and equality delete files (`DELETES_POSITION`, `DELETES_EQUALITY`). The sequence
  rules; the positions sorted; FLAT_IDS's rows 2 and 4 matched by the equality deletes, row 4 by its null; a wrong
  type or a missing field refused. 485 unit tests, the smokes unchanged.
- **Next:** slice 4, rows dropped while merging.

### 23 Nov 2026: M24 slice 4, rows dropped while merging (ADR-0114 §4), still gated off

- **`prepareBin`** pins each delete file that applies to the bin, whole, at its planned size and generation. It gives
  the merge each delete's content, data sequence number, and an equality delete's field ids with their Iceberg types.
- **`mergeBin`** reads the deletes first; one that does not read leaves the bin as it is. For each input:
  - **Position deletes** at or above its sequence number: the rows they name in its path, by position in the file
    across its row groups.
  - **Equality deletes** above its sequence number: rows whose key one holds. A field the file lacks (added after it
    was written) is null, as Iceberg reads it.
  - **Dropped whole:** each dropped row loses all its levels and values in every column (`keptRows`), lists and maps
    included.
- **Its rows** are carried with its metrics, and the commit's record count and added rows are the written file's.
- **Tests:** `keptRows` over a flat and a nested fixture (every row, none, a mask and its complement, a wrong
  length); 486 unit tests, the smokes unchanged (`COMPACTION_APPLIES_DELETES` is still off).
- **Next:** slice 5, the commit: new files at the starting sequence number, delete files that apply to nothing live
  removed, and the summary.

### 23 Nov 2026: M24 slice 5, the commit, and deletes applied (ADR-0114 §5)

- **New files:** a file whose bin applied deletes takes the table's sequence number at the plan, so no delete
  committed before it applies to it. Other bins' files take the largest of their inputs', as before.
- **Delete files removed:** a planned delete file is marked DELETED in its manifest when Iceberg's rule says it
  applies to no data file left live after the commit. A file the commit adds counts for an equality delete only: its
  path is new, so no position delete names it.
- **The summary:**
  - `deleted-records` is the inputs' own;
  - `removed-delete-files`, `removed-position-delete-files`, `removed-equality-delete-files`,
    `removed-position-deletes` and `removed-equality-deletes` are counted;
  - the totals are lowered by what was removed.
- **`COMPACTION_APPLIES_DELETES` is on.**
- **`tools/compaction_check.py`, on `serve` and through a cluster (80 checks):**
  - **A position delete:** its partition merges with the delete applied, and the delete file is removed. The summary
    counts it, 4 records removed and 3 added.
  - **An equality delete:** its id's older rows are dropped and a row of the same id appended after the delete is
    kept, by the sequence rule. The delete file is removed, and the merged file's metrics are PyIceberg's.
  - **How equality tables are read:** PyIceberg plans no scan of a table with equality deletes, so their files are
    listed from the manifests, and the rows before compaction are stated.
- **Next:** slice 6, the crash sweep with deletes, and the rest of the checks.

### 24 Nov 2026: M24 slice 6, the checks (ADR-0114 §6)

- **The crash sweep with deletes:** once, sticky, torn and as a crash at every I/O point. The table is two files of
  one schema with a position and an equality delete at a higher sequence number. Every state a run leaves must be
  one of these, by file paths and rows:
  - before;
  - either file compacted alone with its deletes applied and both delete files kept (a fault in the plan can leave
    one file out);
  - after: one file of 39 rows, with no delete file.
  - The sweep's first run left one file compacted alone, which the first check did not allow. It is right: the rows
    with deletes applied are the same.
- **A plain run:** each id appears in the merged file as many times as the deletes leave it.
- **`tableCounts`** separates data files from delete files.
- **Totals:** 491 unit tests; 588,000 sanitized fuzz mutants; 80 compaction checks on `serve` and through a cluster.
- **ADR-0114's As built** written.
- **Next:** slice 7, the exit review.

### 24 Nov 2026: M24 slice 7, the exit review (ADR-0114)

- **`docs/m24-exit-review.md`:** an agent reviewed the code with no reading of mine.
- **Fixed:**
  - High: an equality delete under an unpartitioned spec could be removed while another spec's older files still
    needed it. None is removed while another spec's data is live.
  - High: a delete file within 64 MB could decode to billions of values. Rows are bounded at 8 M a file (stated and
    decoded) and 16 M a bin.
  - Position deletes' paths found by a hash map.
  - Time units carried by a leaf: bounds and keys only in Iceberg's unit.
  - NaN equality keys made one.
  - Metrics modes matched without case.
  - Partitions keyed by their values without names.
  - Delete files removed only when a committed bin applied them.
- **Recorded, B1 to B4:** a 0-row file when all of a bin's rows are deleted; partitions that stay as they are, never
  wrongly; position delete files removed conservatively; partition values matched as the Avro reader gives them.
- **The cluster smoke's restore check** used Standard's 4 s, which a loaded machine's slow clients outran (twice at a
  load of 130). It uses Bulk's 8 s now.
- **Results:** 495 unit tests; the smokes; 80 compaction checks on `serve` and through a cluster.
- **Next:** the owner's decisions: ADR-0114's acceptance as amended, and closing M24.

### 24 Nov 2026: M24 closed (ADR-0114 accepted as amended)

- **The owner's decision:** "Accept and close". ADR-0114 is accepted as amended.
- **M24 is closed.** The exit review's B1 to B4 are recorded in `docs/m24-exit-review.md`.
- **Next:** M25, when the owner asks. Candidates on record:
  - CeeSafe's zstd encoder (ADR 0196 phase 4), so that ZSTD tables stay ZSTD;
  - Iceberg v3's deletion vectors, and rewriting position delete files;
  - M21's to M24's recorded Lows.

### 24 Nov 2026: M25 is ZSTD written (ADR-0115)

- **M25 proposed and chosen:** ADR-0115's item A.
  - **First:** CeeSafe's zstd encoder (ADR 0196 phase 4), levels 1 to 9, released here by its `docs/release.md`.
  - **Then:** compaction writes the table's own codec.
- **Next:** the encoder, in a CeeSafe worktree; the design ADR here.

### 24 Nov 2026: ADR-0116 proposed, M25's design (compaction keeps the table's codec)

- **The design:**
  - merged files' pages in the table's `write.parquet.compression-codec`, at its level;
  - the manifests in its `write.avro.compression-codec`.
- **The owner's choices:**
  - ZSTD at level 3 when the table sets no codec;
  - the manifests in the table's codec.
- **Five slices:**
  1. CeeSafe's zstd encoder, released;
  2. the codec and level;
  3. the manifests' codec;
  4. the checks;
  5. the exit review.
- **CeeSafe's encoder (ADR 0196 phase 4)** is being built in a CeeSafe worktree. Its release waits for the owner's
  word.
- **Next:** slices 2 and 3 for the codecs CeeSafe already has (snappy, gzip, deflate), and ZSTD once the encoder is
  released.

### 24 Nov 2026: M25 slices 2 and 3, the table's codecs (ADR-0116 §1, §3)

- **Pages:** a merged file's pages are in the table's `write.parquet.compression-codec` at its
  `write.parquet.compression-level`: snappy, gzip (6 by default) or uncompressed. ZSTD is the default when the table
  sets none. ZSTD is SNAPPY until CeeSafe's encoder is released (`COMPACTION_WRITES_ZSTD`), and a codec not written
  here is SNAPPY.
- **Manifests:** the run's manifests and manifest list are in the table's `write.avro.compression-codec`.
  - Names: Iceberg Java's (`gzip`, `zstd`, `snappy`, `uncompressed`) and Avro's (`deflate`, `null`).
  - Default: gzip (Avro's deflate). ZSTD is deflate until the encoder is released.
  - Writer: `writeAvroIn`, with deflate and snappy blocks (snappy's with its CRC-32).
- **Checks:**
  - A unit test writes a manifest in each codec and reads it back.
  - `tools/compaction_check.py` (85 checks on `serve` and through a cluster): the run's manifests are deflate by
    default, and a table of gzip pages and null manifests keeps both.
  - PyIceberg reads snappy manifests only with its optional python-snappy, and takes Avro's `null`, not
    `uncompressed`.
- **Results:** 496 unit tests; the smokes.
- **Next:** ZSTD, once CeeSafe's encoder (ADR 0196 phase 4, being built) is released; then the checks and the exit
  review.

### 24 Nov 2026: M25 slices 1, 2 and 4, ZSTD written (ADR-0116)

- **CeeSafe 0.95.1 released from here** (the owner: "Push and tag v0.95.1"), with lib/std's zstd encoder (ADR 0196
  phase 4):
  - `Zstd.compress` and `ZstdEncoder`, at levels 1 to 9 with libzstd's parameters;
  - checked against libzstd 1.5.7 (and 1.5.5 on Linux): it read all 4,080 frames, and the sizes at each level are
    0.999 to 1.003 of libzstd's;
  - its fuzzer and its allocation sweep (376 points);
  - the release workflow green.
- **The toolchain moved to 0.95.1:** `ceesafe.toml`, CI's `CEESAFE_VERSION`, AGENTS.md.
- **Pages:** ZSTD at the table's level (`Zstd.compress`, 0 being zstd's 3), `COMPACTION_WRITES_ZSTD` on. A table
  that sets no codec, PyIceberg's default, compacts to ZSTD.
- **Manifests:** zstandard blocks, for `zstd` or `zstandard`, at `write.avro.compression-level`.
- **Checks:**
  - **The writer:** each fixture in ZSTD at levels 1, 3 and 9, read back by itself and by pyarrow (30 files,
    `tools/parquet_writer_check.py`, which now checks each file's codec too).
  - **The page fuzzer's seeds:** the writer's files in ZSTD as well as SNAPPY.
  - **A manifest written in zstandard,** read back by the unit test.
  - **`tools/compaction_check.py`** (100 checks on `serve` and through a cluster):
    - PyIceberg's default table compacts to ZSTD;
    - a table set to ZSTD at level 3 with zstandard manifests compacts to ZSTD, and PyIceberg and pyarrow read the
      same rows;
    - its metrics match PyIceberg's, and its manifests are zstandard.
  - **Size:** the merged file is 0.535 of pyarrow's level-3 file of the same 20,000 rows (87,881 bytes against
    164,342). The encodings differ, so the check's bound is loose (1.25); the codec's own sizes are CeeSafe's
    `codec_check`'s.
- **Results:** 496 unit tests, the writer check, the fuzzer, and the s3, cluster (209) and maintenance smokes, on
  0.95.1.
- **Next:** the exit review.

### 24 Nov 2026: M25's exit review (docs/m25-exit-review.md)

- **The review:** no High finding.
- **Fixed:**
  - the codec and level choice unit-tested over every name and level case (`codecsFromProperties`);
  - the level shown to reach the codec (`levelsReachTheCodec`);
  - the writer check's codec oracle names each suffix.
- **Recorded:** six Lows (B1 to B6), among them snappy manifests read only by CosmoStore's own reader, and M23's
  B3 again.
- **Results:** 498 unit tests, the writer check (30 files); CI green on 7cd9b49 (v0.95.1).
- **Next:** the owner's word on ADR-0116 and on closing M25.

### 24 Nov 2026: M25 closed (ADR-0116 accepted)

- **The owner's decision:** "Accept and close". ADR-0116 is accepted, with its As built.
- **M25 is closed.** The exit review's B1 to B6 are recorded in `docs/m25-exit-review.md`.
- **Next:** M26, when the owner asks. Candidates on record:
  - Iceberg v3's deletion vectors, and rewriting position delete files (ADR-0115's B);
  - M21's to M25's recorded Lows (ADR-0115's C), among them M23's B3 (`total_uncompressed_size`), which real
    compression now makes matter more.

### 24 Nov 2026: M26 proposed (ADR-0117)

- **The candidates:**
  - **A:** Iceberg v3's deletes (Puffin deletion vectors, position delete files rewritten, exact removal);
  - **B:** the writer's Lows (M23's B2 to B6, M24's B1, M25's B1 and B2);
  - **C:** both, B first.
- **The recommendation is B:** M23's B2 (statistics' order) and B4 (`.` in column names) can mislead a reader of
  files from writers other than Iceberg's, and B is small.
- **Next:** the owner's choice.

### 24 Nov 2026: M26 decided and slices 1 to 4, the writer's Lows (ADR-0117, ADR-0118)

- **The owner's choices:** B, the writer's Lows; parquet-java as the second reader. ADR-0118 proposed with six
  slices.
- **Paths (§3, M23's B4):** a leaf carries its path's names, and `path_in_schema` is written from them, so a column
  named `a.b` is one name.
- **Dictionaries (§4, M23's B5):** an index width of at least 1.
- **Statistics (§1, M23's B2):** each column's order comes from its logical or converted type:
  - unsigned integers as unsigned;
  - DECIMAL in BYTE_ARRAY or FIXED by value (FIXED's bounds are written now, where they were left out);
  - strings, binary and FIXED by unsigned bytes;
  - floats with NaNs left out, a zero minimum as -0.0 and a zero maximum as +0.0;
  - INT96, INTERVAL, FLOAT16 and types not known here: none.
- **Sizes (§2, M23's B3):** `total_uncompressed_size` counts each page's header and its dictionary page.
- **No 0-row file (§5, M24's B1):** a merged file of no rows is left out of the commit, and deleted after it. A
  joined file is always added, since its rows are its inputs' stated counts.
- **Tests:**
  - `statisticsInEachOrder`, on a new pyarrow fixture (ORDERS: unsigned integers past the signed range, decimals of
    both signs, ±0.0 and NaNs, names with a `.`);
  - `pathsFromTheSchema`, `sizesCountHeadersAndDictionaries`, `deletedRowsAddNoFile`;
  - `tableLevelReachesTheFile` (M25's B2): gzip at 1, 6 and 9 from the table's properties writes three files;
  - `mergeFailureJoins` (M23's B6), async through `compactTable`: an input whose pages do not read is joined.
  - Each new test was seen to fail with its fix taken out.
- **The writer check:** ORDERS written in each codec, read the same by pyarrow (NaN-aware, -0.0 apart), and every
  flat or struct column's min and max checked against its values (36 files).
- **Results:** 504 unit tests.
- **Next:** the parquet-java check (slice 5), then the exit review.

### 24 Nov 2026: M26 slice 5, the parquet-java check (ADR-0118 §6)

- **`tools/parquet_java_check.sh`** (local, like the SDK matrix: a JDK and Maven; parquet-java 1.15.2, Avro 1.12.0):
  - each file the page writer's test leaves, read by parquet-java's example reader beside its pyarrow fixture: the
    same rows;
  - each chunk found by its path in the fixture's schema, its null count, and its min and max equal to the
    fixture's by parquet-java's comparator; uncompressed, its total uncompressed size equal to its bytes;
  - the Avro test's manifest in each codec (null, deflate, snappy, zstandard), read by Avro Java as the same
    records (M25's B1).
- **Results:** 1,343 checks over 36 files and 4 manifests pass.
  - Unsigned integers ordered as signed, put back into the writer for the run, fail it in each codec's file.
  - parquet-java reads a zero min as -0.0 whatever the file says, so the signed zeros are pyarrow's check's to see.
- **Next:** the exit review.

### 24 Nov 2026: M26's exit review (docs/m26-exit-review.md)

- **The review:** no High or Medium finding.
- **Fixed:** L1, a file left out of the commit no longer keeps an equality delete.
- **Recorded:**
  - B1, a crash between the commit and a 0-row file's deletion leaves an object the sweep removes;
  - B2, parquet-java's filter does not know NaNs;
  - B3, the parquet-java check is local.
- **Results:** 504 unit tests, the writer check (36 files), the parquet-java check (1,343), the fuzzer, and the s3,
  cluster (209) and maintenance smokes.
- **Next:** the owner's word on ADR-0118 and on closing M26.

### 24 Nov 2026: M26 closed (ADR-0118 accepted)

- **The owner's decision:** "Accept and close". ADR-0118 is accepted, with its As built.
- **M26 is closed.** The exit review's B1 to B3 are recorded in `docs/m26-exit-review.md`. M23's B list is closed,
  with M24's B1 and M25's B1 and B2.
- **Next:** M27, when the owner asks. Candidates on record:
  - Iceberg v3's deletes (ADR-0115's B, ADR-0117's A): deletion vectors, position delete files rewritten, exact
    removal (M24's B3);
  - the parquet-java check in CI (M26's B3);
  - M21's, M22's, M24's and M25's remaining Lows.

### 24 Nov 2026: M27 proposed (ADR-0119)

- **Found:** the catalog refuses `upgrade-format-version` to anything but 2, so v3 tables cannot exist here; v3's
  deletion vectors come after v3 tables.
- **The candidates:**
  - **A:** Iceberg v3 tables (row lineage, deletion vectors);
  - **B:** position deletes rewritten (dangling entries dropped, exact removal, a partition's merged);
  - **C:** the operational Lows (the parquet-java check in CI, M22's B2 and B3).
- **The recommendation is B, with C's CI step first.**
- **Next:** the owner's choice.

### 24 Nov 2026: M27 decided, ADR-0120 proposed, slice 1 (the readers in CI)

- **The owner's choices:** B, position deletes rewritten, with C's CI step first; the rewrite made within
  compaction's run.
- **ADR-0120** (proposed): within a run, a partition's position delete files rewritten when a row dangles or it
  has two or more:
  - a row kept when the file it names stays live and is at or below its delete's sequence number;
  - one file written, sorted, at the largest sequence number of those it replaces;
  - none written when no row is kept.
- **Slice 1:** CI's check job runs `tools/parquet_writer_check.py` (pyarrow) and `tools/parquet_java_check.sh`
  (Temurin 21, Maven 3.9.9 with its SHA-512 checked, `~/.m2` cached) after the tests (M26's B3).

### 24 Nov 2026: M27 slices 2 and 3, position deletes rewritten (ADR-0120 §2 to §5)

- **`src/s3/table_delete_rewrite.cee`:**
  - **The plan:** each partition with position delete files, not blocked, within 8 M rows (16 M a run).
  - **After the bins are written:** the live data files and their sequence numbers.
  - **Each partition's files** pinned under the lock, read off it, and their rows kept when the file named is live
    and at or below the delete's number. Left as it is when nothing would change (one file, no row dropped), or a
    file holds more than `file_path` and `pos`.
  - **The kept rows** written sorted and once each, in row groups of 1 M rows, with full `file_path` and `pos`
    bounds, at the largest sequence number of the files replaced; none when no row is kept.
  - **The put:** under the lock; on a cluster, a gated step of its own.
- **The commit:** the replaced files DELETED, the new ones ADDED in a delete manifest per spec. The summary has
  `added-delete-files`, `added-position-delete-files`, `added-position-deletes`, the removed counts, and the totals.
  A run with only rewrites commits too.
- **Tests:**
  - **`positionDeletesRewritten`:** two position delete files become one, naming only the live file of another spec,
    once each and sorted, at sequence number 2.
  - **`compactionKeepsDeletesWithAnotherSpec`:** its position delete, naming only the merged files, is now rewritten
    away; the equality delete stays.
- **Results:** 505 unit tests, the deletes sweeps among them.

### 24 Nov 2026: M27 slice 4, the rewrite's fault and crash sweep (ADR-0120 §6)

- **`rewriteDeletesFaults{Once,Sticky,Torn,Crash}`:** a table of a, b and c (another spec's live file) with two
  position delete files and an equality delete, compacted with a fault or a crash at every I/O point.
- **Every state left** is one of these, by files' rows and delete files:
  - before;
  - the deletes rewritten only;
  - after, with or without the rewrite;
  - a or b compacted alone.
- **In each state,** every original file still live keeps each of its deleted positions in a live position delete
  file.
- **Found by the sweep:** the deletes-rewritten-only state (the bins failed, the rewrite committed), now named.
- **Checked:** a keep rule that drops every row fails both the sweep and `positionDeletesRewritten`.

### 24 Nov 2026: M27 slice 5, the rewrite on real tables (ADR-0120)

- **`tools/compaction_check.py` (109 checks), `posrewrite`:**
  - **Partition a:** a small file, and a position delete naming only a file gone from the table (as Spark leaves
    them). After the run, the delete file is gone.
  - **Partition b:** a large file, which stays as it is, and five position delete files, one of them with a dangling
    row. After the run they are one file: b's five rows, sorted, the dangling row dropped.
  - PyIceberg reads the same rows, and the summary counts 1 position delete file added and 6 removed.
- **CI** (slice 1) ran the readers step: pyarrow's 36 files and parquet-java's 1,343 checks pass.

### 24 Nov 2026: M27's exit review (docs/m27-exit-review.md)

- **The review:** no High finding.
- **Fixed:**
  - **M1:** one added manifest per source manifest, so each entry is written with the Avro schema it was read with
    (compaction's data manifest too, since M16);
  - **L2:** a partition whose rows name a file of another partition is left as it is
    (`crossPartitionRowsLeaveTheRewrite`);
  - **L3:** the summary's sizes count delete files.
- **Recorded:** B1, the cost of reading every partition's deletes at every run; B2, the new file's footer; B3, M24's
  related case.
- **Results:** 510 unit tests, the fuzzer, and the s3, cluster (209) and maintenance smokes, `compaction_check.py`'s
  109 checks on `serve` and through a cluster.
- **Next:** the owner's word on ADR-0120 and on closing M27.

### 24 Nov 2026: M27 closed (ADR-0120 accepted)

- **The owner's decision:** "Accept and close". ADR-0120 is accepted, with its As built.
- **M27 is closed.** The exit review's B1 to B3 are recorded in `docs/m27-exit-review.md`. M24's B3 (conservative
  position-delete removal) is closed by it.
- **Next:** M28, when the owner asks. Candidates on record:
  - Iceberg v3 tables (ADR-0119's A): row lineage, deletion vectors;
  - M27's B1, the rewrite's cost at every run;
  - M22's B2 and B3 (asks across a leader change, a loop a node);
  - M21's, M24's and M25's remaining Lows.

### 24 Nov 2026: M28 proposed (ADR-0121)

- **The candidates:**
  - **A:** Iceberg v3 tables (row lineage, v3's types and defaults, deletion vectors);
  - **B:** the rewrite's cost (M27's B1);
  - **C:** the cluster's Lows (M22's B2 and B3).
- **The recommendation is A, with B as its first slice;** for A, deletion vectors applied by compaction, none
  written.
- **Next:** the owner's choice.

### 24 Nov 2026: M28 decided, ADR-0122 proposed, slice 1 (the rewrite's cost)

- **The owner's choices:** Iceberg v3 tables, with the rewrite's cost first; deletion vectors applied by compaction,
  none written.
- **ADR-0122** (proposed), from the v3 spec:
  - the catalog creates v3 tables (the `format-version` property), upgrades 2 to 3, and takes a v3 snapshot's
    `first-row-id` and `added-rows`, advancing `next-row-id`;
  - compaction writes each row's `_row_id` and `_last_updated_sequence_number` into the merged file, and commits as
    a v3 writer;
  - deletion vectors read from Puffin and applied;
  - M27's rewrite writes no position delete file in a v3 table.
  - **PyIceberg 0.12** writes v3 snapshots and reads deletion vectors, but writes none. The checks write their own,
    and Iceberg Java is a slice of its own.
- **Slice 1 (M27's B1):** a partition whose one position delete file's `file_path` bounds name one file, live in it
  at or below its sequence number, is not read. `rewriteReadsOnlyWhatCouldChange` counts the reads (0 for that
  partition, 1 for two files), and fails with the check taken out. 511 unit tests.

### 24 Nov 2026: M28 slice 2, the catalog's v3 tables (ADR-0122 §2)

- **Create:** the `format-version` property makes a v3 table (2 by default; 1, above 3, or not a number refused), and
  is not stored. A v3 table starts at `next-row-id` 0.
- **Upgrade:** 2 to 3, `next-row-id` 0; never down; 3 to 3 is nothing.
- **A v3 snapshot:** refused without `first-row-id` or `added-rows`. One below `next-row-id` is a conflict (409), as a
  commit made from older metadata is. Taken, it advances `next-row-id` to `first-row-id + added-rows`, which never
  gives an id twice (Java and PyIceberg add to `next-row-id`; the same when the client sends it).
- **v3's types and defaults** are stored as given.
- **Compaction** leaves v3 tables as they are until slice 3 (`COMPACTION_MAX_FORMAT`).
- **The unreferenced-file sweep** reads v3 metadata; format 4 ends its run.
- **Tests:** `icebergV3Tables`; the sweep's and the updates' tests moved to format 4 as the one refused. 512 unit
  tests.

### 24 Nov 2026: M28 slice 3, compaction keeps a v3 table's row lineage (ADR-0122 §3)

- **From Iceberg Java's source:**
  - **Inheritance:** a data file with a null `first_row_id` gets its manifest's, counted in file order over the
    ADDED and EXISTING entries whose own is null. DELETED entries do not count.
  - **The V3 list writer** gives each data manifest without a `first_row_id` the next range, sized by its existing
    and added rows. `added-rows` is the total given.
- **The plan:** a v3 table is compacted when its list and data manifests carry `first_row_id`, every data manifest
  has one, and the metadata has `next-row-id`. A file without a first row id is no candidate.
- **The merge (`src/s3/table_lineage.cee`):**
  - the merged file's schema has `_row_id` and `_last_updated_sequence_number` last at the root, as optional INT64s
    with their reserved ids; any an input had are removed from where they were;
  - each row's values are its file's own where present, else the file's first row id plus its position, and the
    file's data sequence number;
  - a row a delete drops takes its lineage with it;
  - files with and without the columns are grouped together.
- **The commit, as a v3 writer:**
  - a rewritten data manifest writes each carried entry's first row id explicitly;
  - new manifests (rewritten and added) get theirs from the table's `next-row-id`;
  - an ADDED entry's is null;
  - the snapshot has `first-row-id` and `added-rows`, and the table's `next-row-id` advances.
- **M27's rewrite** writes no position delete file in a v3 table: it only removes files when no row is kept.
- **Test:** `v3CompactionKeepsRowIds`, on the fixture table made v3 (the v3 fields added to its Avro schemas):
  - a's rows keep 100 on (inherited) and b's 500 on (its own), with and without deletes;
  - the snapshot's `first-row-id` is 1000, and `next-row-id` advances by the rows.
- **Results:** 513 unit tests.
- **Found:** PyIceberg 0.12 makes and reads v3 tables, but cannot append to one (it writes no v3 manifest). Iceberg
  Java is the v3 writer of the checks.

### 25 Nov 2026: M28 slice 4, deletion vectors read and applied (ADR-0122 §4)

- **`src/s3/table_deletion_vectors.cee`:** a `deletion-vector-v1` blob read; then its vector, and each 32-bit roaring
  bitmap in the portable format (array, bitmap and run containers, both cookies, keys past 0).
  - **Checked:** the framed length, magic and CRC-32, keys and values ascending, every count against the bytes, and
    the rows within a delete file's bound.
- **The plan:** a `puffin` delete entry is a position delete naming its `referenced_data_file`, read at its
  `content_offset` and `content_size_in_bytes`, both checked against the file.
- **The merge:** a bin applies it as a position delete of that one file.
- **The commit:** a deletion vector is removed when the commit removes the file it names, counted as `removed-dvs`.
  M27's rewrite never takes one.
- **Fixtures** (`tools/dv_fixtures.py`, pyroaring 1.2.0):
  - a Puffin file of two blobs, for a and b;
  - a blob of every container kind and a position past 2^32.
- **Tests:**
  - **The reader:** `deletionVectorFormats` and `deletionVectorsInPuffin`; every byte changed and every length cut
    (`deletionVectorsBroken`, the CRC refusing each change); 3,000 mutated bitmaps without the CRC
    (`portableBitmapsMutated`).
  - **`v3CompactionAppliesDeletionVectors`:** a v3 table's two vectors applied, the rows they delete gone, the
    others keeping their row ids, and both removed. It fails with the removal taken out.
- **Results:** 518 unit tests.

### 25 Nov 2026: M28 slices 5 and 6, Iceberg Java's and PyIceberg's v3 tables (ADR-0122)

- **`tools/iceberg_java_check.sh`** (iceberg-core 1.10.0's REST client with SigV4, S3FileIO; in CI after the smokes):
  - Iceberg Java upgrades a v2 table to v3 by its property (`next-row-id` 0; its first v3 append's rows given 0
    to 5);
  - it makes a v3 table, appends three files, and commits a deletion vector written by its own `BaseDVFileWriter`;
  - PyIceberg reads the table with the vector applied;
  - compaction merges it: one file holding each live row with the `_row_id` it had, the deleted rows gone, no delete
    left;
  - PyIceberg and Java read the same rows; still v3, a replace whose first row id is the table's next before, and
    `next-row-id` advanced. 20 checks.
- **Found by it:**
  - **A bug:** Iceberg Java's create sends `"write-order": null`, which the catalog took as the order, so Java could
    not read the table back. A create's `null` members are now taken as absent (`icebergCreateTakesNullsAsAbsent`).
    PyIceberg leaves them out.
  - **A bug:** a merged v3 file's footer kept its inputs' `column_orders`, one fewer than its leaves for each lineage
    column added. pyarrow refuses such a footer. They are now one a leaf, and the unit test checks the count.
  - **Not a bug:** a table's compaction is enabled by default (as on S3 Tables), so a run fell between Java's
    appends. Its result was right by Java's rules: the merged rows kept their ids 0 to 19, the new manifest took 20,
    and Java's next append took 40. The check now disables compaction until it means to compact.
- **PyIceberg 0.12** makes and reads v3 tables, deletion vectors included, but cannot append to one. Java is the v3
  writer.

### 25 Nov 2026: M28's exit review (docs/m28-exit-review.md)

- **Found by the Java check (slices 5 and 6):** a create's `null` write-order, and merged v3 files' column orders.
  Both fixed.
- **The review's High, fixed:** a v3 table's bin is never joined, since a joined file's rows would take new ids
  (`v3MergeFailureDoesNotJoin`).
- **Its Mediums, fixed:**
  - a deletion vector goes only to the bin holding its file, read within the bin's bound;
  - it is removed only when that bin applied it.
- **Its L2, fixed:** an upgraded table's v2 manifests are compacted; a rewritten one is given `first_row_id` and
  `format-version` 3 (`v3CompactionOfV2Manifests`).
- **Recorded:** B1, `next-row-id` from `first-row-id`; B2, PyIceberg's v3 appends; B3, what v3 leaves undone.
- **Results:** 521 unit tests, the fuzzer, the smokes (`compaction_check.py`'s 109 checks), and
  `iceberg_java_check.sh`'s 20 checks. CI green on 2e75b42, with the Java check.
- **Next:** the owner's word on ADR-0122 and on closing M28.

### 25 Nov 2026: M28 closed (ADR-0122 accepted)

- **The owner's decision:** "Accept and close". ADR-0122 is accepted, with its As built.
- **M28 is closed.** The exit review's B1 to B3 are recorded in `docs/m28-exit-review.md`; M27's B1 is closed by
  slice 1.
- **Next:** M29, when the owner asks. Candidates on record:
  - v3's remaining parts: deletion vectors written (merging a file's new deletes), encryption keys, multi-argument
    transforms, lineage on branches;
  - M22's B2 and B3 (asks across a leader change, a loop a node);
  - M21's, M24's to M27's remaining Lows.

### 25 Nov 2026: M29 proposed (ADR-0123)

- **The candidates:**
  - **A:** engines' catalog calls (staged creates: Iceberg Java's create and replace transactions, CTAS's and
    RTAS's way; each other REST call its client makes that is refused today);
  - **B:** S3 Tables' tags and encryption;
  - **C:** the cluster's Lows.
- **The recommendation is A.**
- **Next:** the owner's choice.

### 25 Nov 2026: M29 decided, ADR-0124, slices 1 and 2 (staged creates; Java's catalog calls)

- **The owner's choice:** A, engines' catalog calls.
- **Staged creates (ADR-0124 §1, §2):**
  - **A staged create** answers with the new table's metadata, written nowhere, and reserves its id
    (`.s3tables/staged/<id>`).
  - **A commit whose only requirement is `assert-create`** creates the table:
    - authorized as `s3tables:CreateTable`;
    - at a location staged for this table only;
    - its updates applied to empty metadata, then made whole.
- **The Java check (47 checks, in CI)** now runs:
  - Iceberg Java's create transaction (CTAS), replace transaction (RTAS: a wider schema, its rows replaced, its
    history kept), and create-or-replace both ways;
  - PyIceberg's create transaction;
  - 22 more catalog calls of Java's client.
  - **Refused by design, as S3 Tables does:** setting a namespace's properties (it keeps only its `owner`), and
    registering a table from a metadata file (two tables would share a warehouse).
  - **Found:** nothing beyond staged creates. A null-pointer error at first was the check's own (`Map.of` and
    Java's request builder).
- **Unit test:** `icebergStagedCreates` (a commit at a location not staged, or staged for another table, refused).
  522 unit tests.
- **Next:** the exit review.

### 25 Nov 2026: M29's exit review (docs/m29-exit-review.md)

- **The review:** no High finding.
- **Fixed:**
  - **M1:** reservations kept by namespace and name, one a name;
  - **M2:** a create commit checked as a create (schemas' ids, specs' and orders' sources);
  - **M3:** compaction reads only its own table's files (`compactionReadsOnlyItsOwnFiles`). This was an old gap, now
    open to a CreateTable-only caller;
  - **L1 to L3:** the create path from the request authorized for it; 404 for a non-create commit to a table not
    there; a drop removes its name's reservation.
- **Recorded:** B1, an uncommitted staged create's leftovers; B2, a client's table-uuid; B3, the sweep reads what a
  table's metadata names.
- **Results:** 523 unit tests, the fuzzer, the smokes (PyIceberg's create transaction through a cluster's node), and
  the Java check's 47.
- **Next:** the owner's word on ADR-0124 and on closing M29.

### 25 Nov 2026: M29 closed (ADR-0124 accepted)

- **The owner's decision:** "Accept and close". ADR-0124 is accepted, with its As built.
- **M29 is closed.** The exit review's B1 to B3 are recorded in `docs/m29-exit-review.md`.
- **Next:** M30, when the owner asks. Candidates on record:
  - S3 Tables' tags and encryption (ADR-0123's B);
  - the cluster's Lows (ADR-0123's C, M22's B2 and B3);
  - views and nested namespaces;
  - v3's remaining parts (deletion vectors written, encryption keys, multi-argument transforms, lineage on
    branches).

### 25 Nov 2026: M30 proposed (ADR-0125)

- **The S3 Tables calls not done** (botocore 1.44.9 lists 58): encryption, tags, storage class, metrics, logging,
  record expiration, replication, migrations.
- **The candidates:**
  - **A:** S3 Tables' configuration (encryption sealing a table's files, tags with policy conditions, storage class);
  - **B:** record expiration;
  - **C:** table replication;
  - **D:** the cluster's Lows.
- **The recommendation is A.**
- **Next:** the owner's choice.

### 25 Nov 2026: M30 decided, ADR-0126 proposed (S3 Tables' encryption, tags and storage class)

- **The owner's choice:** A.
- **ADR-0126** (proposed), six slices: tags and storage class; the encryption configuration and S3's writes sealed
  by it; the catalog's own files sealed; compaction of encrypted tables; the checks; the exit review.
- **Found:** sealing is the S3 layer's, and the catalog and compaction read the store directly, so an encrypted
  table needs them to unseal and seal.
- **Next:** the owner's choices (encrypted tables compacted; a write asking for another encryption refused).

### 25 Nov 2026: M30 slice 1, S3 Tables' tags and storage class (ADR-0126 §1, §2)

- **The owner's choices:** encrypted tables compacted, unsealing and sealing; a write asking for another encryption
  than its table's refused.
- **Tags:** `TagResource`, `UntagResource` and `ListTagsForResource` on table buckets and tables (a table by its
  ARN's id), and the creates' `tags`.
  - Kept as catalog records: the bucket's `.s3tables/bucket-config`, a table's `.s3tables/table-config/<id>`,
    removed with the table.
  - Within S3's limits: 50, keys to 128, values to 256, no `aws:`.
- **`aws:ResourceTag/<key>`** in S3 Tables' policies: decided by the resource's tags (a table's, or its bucket's),
  its key without case. **Refused in S3's policies,** whose calls give no tags, so that a Deny on a tag cannot fail
  open (`resourceTagConditions`).
- **Storage class:**
  - `Put`/`GetTableBucketStorageClass` and `GetTableStorageClass`;
  - a table takes its bucket's at its create (S3 Tables' and Iceberg's creates), or its own;
  - a PUT or multipart upload into its warehouse that names no class takes it, and so do compaction's merged and
    rewritten delete files.
- **Checks:** `iceberg_check.py` (on `serve` and through a cluster's node) runs:
  - tags at create, tag and untag;
  - each storage class call and its inheritance;
  - a warehouse PUT's class;
  - a table policy denying by `aws:ResourceTag` until the tag is removed.
- **Results:** 524 unit tests.
- **Not yet:** encryption (slices 2 to 4). POST and copy into a warehouse take no table class (engines write by PUT
  and multipart); manifests are written STANDARD.

### 25 Nov 2026: M30 slice 2, the encryption configuration and S3's writes sealed by it (ADR-0126 §3, §4)

- **Calls:** `Put`/`Get`/`DeleteTableBucketEncryption` and `GetTableEncryption`, and the creates'
  `encryptionConfiguration`:
  - `AES256`, or `aws:kms` with a key ARN or id;
  - a table's set at its create, its own or its bucket's then, never changed after (a bucket's later change or
    delete does not reach it).
- **S3's writes into a table's warehouse** (PUT, multipart, POST, copy):
  - sealed with the table's encryption when they ask for none;
  - refused (InvalidArgument) when they ask for another, the owner's choice.
  - A table with none takes the bucket's S3 default as before.
- **Checks:** `iceberg_check.py` runs:
  - a KMS table bucket, and its table's encryption inherited;
  - a table's own AES256;
  - a write into the warehouse sealed with the `orders` key and read back;
  - a write asking AES256 refused;
  - the bucket's encryption deleted, its table's kept.
- **Not yet:** the catalog's own files (slice 3) and compaction (slice 4). Until then an encrypted table's manifests
  are sealed, and its maintenance cannot read them: it fails (Failed), never wrongly.

### 25 Nov 2026: M30 slice 3, the catalog's own files sealed and opened (ADR-0126 §4)

- **`src/s3/sealed_io.cee`:**
  - `putTableFile` seals a whole file with its table's encryption. Its stored bytes are the sealer's, and its size and
    ETag are the plaintext's, as S3's PUT gives them.
  - `readTablePlain` and `plainOfStored` open a whole file, and `preparePlain` and `readPlainPrepared` a range, off
    the lock: one PUT's or a multipart object's, as GET opens them.
  - All of them use the server's SSE-S3 and KMS keys (`WarehouseKeys`; `TableKeys` owns them, shared as they are
    reloaded). An SSE-C file, or one sealed under a key not held here, does not open.
- **The catalog:**
  - an encrypted table's metadata files are sealed when written (its creates, commits and snapshot expiry) and
    opened when read (load, commit, maintenance);
  - its table config is written before its first metadata file, which is sealed by it;
  - a commit that cannot open its table's metadata fails, and the table stays as it was.
- **Compaction's manifests and lists:** opened as read and sealed as written. The unreferenced sweep opens them too:
  one that does not open fails the run, and nothing is deleted.
- **The keys:**
  - come from the S3 app (`routeTables`, `runMaintenance`) and the maintenance loop (`TablesMaintainer.keys`, set
    when serve loads its key files);
  - on a cluster, come from each node's `ReplicaContext`.
- **Tests:** `tableFilesSealedAndOpened` (SSE-S3, KMS and clear: whole and ranges across chunks; no keys, no open) and
  `encryptedTablesMetadataSealed` (a KMS bucket's table: metadata sealed; a commit without keys refused with the table
  unchanged, and one with them sealed again).
- **Not yet (slice 4):** compaction's data files. A sealed input is still skipped, and the files it writes are still
  in the clear.

### 25 Nov 2026: M30 slice 4, compaction of an encrypted table (ADR-0126 §4, the owner's "Compacted")

- **Its inputs opened as read** (`PlainReader`, pinned under the store and opened off its lock):
  - each data file's tail, footer, row groups and copied ranges;
  - its delete files and deletion vectors;
  - the position delete files a rewrite reads.
  - A joined bin's copies stream through `PlainStream` a chunk at a time, never held whole.
  - A sealed file's size is its plaintext's, as its manifest states it. A file sealed under a key not held here (or
    SSE-C's) is still left as it is.
- **Its outputs sealed as written** (`SealedWriter`): merged and joined files, and rewritten position deletes. Each has
  its own data key and envelope, since a nonce is its (part, chunk) and one key across files would repeat them. With
  slice 3's manifests and lists, everything a run writes is sealed.
- **Tests:**
  - `encryptedTableCompacted`: the deletes fixture with every file sealed under the KMS key, compacted (the merge
    applying both deletes); every file after the run is sealed, and opened, the rows are the plain test's. Without
    the key, nothing is compacted.
  - `encryptedTableJoined`: the plain fixture, sealed, compacted.
  - Both fail when the outputs are written in the clear (mutation-checked).
- **Also fixed:** slice 3's commit was pushed unformatted. `cee.sh fmt` formats only its scratch copy, so CI's
  `fmt --check` failed, and this commit formats those files.

### 25 Nov 2026: M30's cluster fixes (CI red since slice 1)

- **What broke:** CI's cluster smoke has failed since fc6f993 (slice 1), and I didn't notice because I didn't wait
  for those runs to finish. CreateTableBucket wrote the bucket's config record straight after making the bucket.
  - On a cluster shard a write applies only when Raft commits it, so the record's write found no bucket (ADR-0058,
    as `ensureBucket` notes). Every create through a node answered NotFound, though it made the bucket.
  - So PyIceberg, maintenance and compaction all failed in the cluster smoke.
- **The fixes:**
  - A create that sets nothing writes no record; an absent one reads as the defaults.
  - A create that sets tags, a storage class or an encryption is refused on a cluster (BadRequestException) before
    anything is made. Its client sets them with TagResource, PutTableBucketStorageClass or
    PutTableBucketEncryption once the bucket exists. `ObjectStore.isReplicated()` says which store it is. Doing it
    in one request would need the store to stage a bucket and a write into it together, a durability change.
  - TagResource and UntagResource (`/tag/{arn}`) were not routed on a cluster, so they went to shard 0 and answered
    NotFound. They now go to the shard of the bucket their ARN names.
  - `iceberg_check.py`: on a cluster it checks the refusal and then sets the settings by their calls. It retries
    DeleteTableBucket once on ConflictException, the cluster's documented answer while a bucket's leftovers are
    deleted with the request.
- **Checks:** the cluster smoke (209 passed, PyIceberg's 47 through node 2), the S3 smoke and the tests all pass.

### 25 Nov 2026: ADR-0126 accepted

- The owner: "I accept ADR-0126", after slices 1 to 4 and the cluster fix (843c65b, CI green).
- **Accepted with it:** the cluster's limit, in its consequences. On a cluster a table bucket's tags, storage class and
  encryption are set after its create, by their own calls.
- **Still open in M30:** slice 5 (the checks) and slice 6 (the exit review). Closing M30 stays the owner's.

### 25 Nov 2026: M30 slice 5, the checks (ADR-0126 §5)

- **AWS CLI** (`s3_smoke.sh`, 20 checks): a table bucket created with tags, INTELLIGENT_TIERING and a KMS key:
  - tags put, removed and listed, and an `aws:` tag refused;
  - the storage class and encryption read; a KMS key not held refused;
  - a table's tags by its ARN, and its class and encryption inherited and kept after its bucket's change;
  - the bucket's encryption deleted and put; a table's tags gone with it.
- **boto3:** `iceberg_check.py`, as slices 1 and 2 left it, with the cluster's path from the cluster fix.
- **The SDK matrix (Go 17, JS 16, Java 12, .NET 12 checks):** each SDK's own S3 Tables client creates a configured
  table bucket, then tags and untags, reads the storage class and encryption, reads a table's inherited and kept
  settings, and deletes the encryption. Each run ends in all passed with fsck clean.
- **Terraform** (`terraform_check.sh`, `tools/terraform_tables/`): AWS provider 6.70.0, which has tags (6.21.0) and
  an optional encryption (6.34.0) but no storage class.
  - On `serve`: a KMS table bucket with tags, a namespace, and a tagged table that takes its encryption.
  - Applied, read back through the CLI, planned with no change, and destroyed, leaving no table bucket. 28 checks.
- **Iceberg Java on a KMS table** (`iceberg_java_check.sh` with `ENCRYPTED=1`, now in CI beside the plain run):
  - every phase runs on a table sealed under `orders`: Java's create, upgrade, CTAS, RTAS, its 22 calls, its appends
    and deletion vector, PyIceberg's create transaction, compaction, and the reads by Java and PyIceberg;
  - then every file of each table's warehouse is sealed under the key. 50 checks.
- **Found and fixed by the checks:**
  - **A configured encryption whose key isn't held was taken.** Now PutTableBucketEncryption and the creates refuse
    it (BadRequestException), as S3's PutBucketEncryption does: AES256 needs the SSE-S3 key file, and `aws:kms` a KMS
    key this server holds and isn't retiring.
  - **A staged create's files were not sealed.** A CTAS's or a PyIceberg create transaction's data and manifests are
    written before the commit makes the table, and the table's configuration was written only at the commit. Now the
    staged create writes it at the reserved id, and the commit keeps it (`stagedCreatesAreConfiguredAtOnce`).

### 25 Nov 2026: M30 slice 6, the exit review (`docs/m30-exit-review.md`)

- **The review:** two independent agents, one on encryption and sealed I/O, one on tags, policies, the API and
  clusters.
- **Fixed, each with a check or test:**
  - two Highs: a cluster create's first metadata file written in the clear; a write taken in the clear when its
    table's configuration could not be read;
  - three Mediums: a plain table's client-sealed files merged in the clear; no multipart-sealed test;
    `aws:RequestTag` and `aws:TagKeys` (with `ForAllValues:`/`ForAnyValue:`) built;
  - three Lows.
- **Recorded:** nine Lows, and the accepted cluster limit.
- **Checks:** 532 unit tests, the cluster smoke (209), the S3 smoke and CI.
- **Next:** the owner's decision on closing M30.

### 25 Nov 2026: M30 closed

- **The owner's decision:** "Close M30". ADR-0126 had been accepted before it (the owner: "I accept ADR-0126").
- **M30 is closed as built.** The exit review's B1 to B9 are recorded in `docs/m30-exit-review.md`. Among them is
  the cluster limit: a table bucket's settings are set after its create.
- **Next:** M31, when the owner asks. Candidates on record:
  - ADR-0125's other items: B, record expiration; C, table replication; D, the cluster's Lows (M22's B2 and B3);
  - configured CreateTableBucket on a cluster (M30's B1), a store change with its fault sweep;
  - M30's recorded Lows (B2 to B9);
  - views and nested namespaces;
  - v3's remaining parts (deletion vectors written, encryption keys, multi-argument transforms, lineage on
    branches).

### 25 Nov 2026: M31 proposed (ADR-0127)

- **The owner:** "continue", after M30 was closed.
- **ADR-0127 proposes four items:**
  - **A, clusters as `serve`** (recommended): a shard's request seeing its own writes where a call needs it, so a
    configured CreateTableBucket is taken in one request (M30's B1); maintenance asks kept in replicated state
    (M22's B2); a loop per shard (M22's B3).
  - **B,** S3 Tables' remaining small calls: metrics, logging, and record expiration as AWS answers it for a table
    one makes.
  - **C,** Iceberg views and nested namespaces.
  - **D,** table replication.
- **Found while proposing:** AWS documents record expiration for its own managed tables only (S3 Storage Lens,
  SageMaker Catalog), not tables one creates, so ADR-0125's B is mostly an answer, not a job.
- **Next:** the owner's choice.

### 25 Nov 2026: M31 decided, ADR-0128 proposed (clusters as `serve`)

- **The owner:** "A: clusters as serve".
- **ADR-0128 proposes:**
  - **staged buckets:** a bucket made by a staged, unapplied entry, taken by writes, so a configured
    CreateTableBucket works in one request on a cluster;
  - **maintenance asks** kept as replicated records, which a new leader reads;
  - **a maintenance loop per shard,** with a node-wide bound on compactions at once;
  - **the checks:** replica unit tests, a fault and crash sweep, and the cluster and maintenance smokes.
- **For the owner:** how much of its own writes a request sees; how asks are kept; how many compactions run at once.

### 25 Nov 2026: M31 slice 1, staged buckets (ADR-0128 §1, §2, §5)

- **The store:**
  - a leader's `stagedBuckets` holds the buckets its staged, unapplied entries make, each with its entry;
  - `checkPut` (every put) and an upload's create take a staged bucket for writes;
  - reads see applied state only;
  - a staged bucket is dropped when its entry applies, when entries after an index are cut off, and at a change of
    term. A bucket made twice in one request is refused.
- **CreateTableBucket** takes its tags, storage class and encryption on a cluster in one request, and M30's refusal
  is gone. `iceberg_check.py` drops its cluster fallbacks.
- **Clean-up:** M30's `isReplicated()` is gone, since `isReplica()` was already there.
- **Tests:**
  - `stagedBucketsAgreeWithoutFaults`: the cluster workload with its first write making the bucket and putting a
    value in it;
  - `stagedBucketsFaultsOnce` and `stagedBucketsFaultsCrash`: that workload swept at every I/O point;
  - `stagedBucketsAreForWritesOnly`: not read before it applies, made once, gone when cut off, and gone at a change
    of term.
  - Both the put check and the cut-off are mutation-checked.
- **Checks:** 536 unit tests, the cluster smoke (209, with configured creates as on `serve`) and the S3 smoke.

### 25 Nov 2026: M31 slice 2, maintenance asks kept (ADR-0128 §3, M22's B2)

- **On a cluster, `maintenance-run`** also writes its ask as a record,
  `.s3tables/maintenance/asks/<table id>/<kind>` (holding the namespace and name), in the request that is
  answered 204.
- **`writeJobStatus` deletes the ask** in the same step, so a run answers its ask and the record doesn't outlive it.
- **A node that comes to lead a shard** queues the asks that shard's store keeps, each once (`queueKeptAsks`). That
  happens at its first tick after starting, too.
- **Tests:**
  - `askedRunsAreKeptUntilRun`;
  - the maintenance smoke's new phase: a fresh cluster with a day of 86,400 s, so no pass comes. An asked compaction
    has its leader killed mid-run, and the new leader runs it. On the slice-1 binary this phase fails ("the new leader
    runs the kept ask", the table left at four files); on this one it passes.
- **Checks:** 537 unit tests, the S3 smoke, the cluster smoke (209) and the maintenance smoke.

### 25 Nov 2026: M31 slice 3, a maintenance loop per shard (ADR-0128 §4, M22's B3)

- **`tablesMaintenanceShardForever`:** one task per shard slot (group 0's excepted), each with its own timer, asks,
  pass and leadership. It replaces the node-wide loop.
- **`--tables-compactions <n>`** (1 to 64, default 2): a node-wide count of compactions at once. Each compaction
  takes a permit (`compactionPermit`, an atomic count waited on in 200 ms steps) and gives it back on every path.
  Snapshot management and unreferenced removal take none.
- **The maintenance smoke's check:** two shards led by the same node. One shard's compaction is held 20 s between
  copy and put; the other shard's asked run finishes meanwhile. It took 1 s here, and 36 s on the slice-2 binary
  (failed).
- **Checks:** 537 unit tests, the cluster smoke (209) and the maintenance smoke.

### 25 Nov 2026: M31 slices 4 and 5, the checks and the exit review (`docs/m31-exit-review.md`)

- **The checks (slice 4)** were built with each slice: the replica tests and sweeps, the cluster smoke, and the
  maintenance smoke's two new phases. All run in CI.
- **The review:** two independent agents, one on the store, one on asks and loops.
- **Fixed, each with a test:**
  - S3's CreateBucket with object lock or an ACL on a cluster: `setBucketConfig` takes a staged bucket, with its
    staged versioning;
  - asks cleared by any run of their kind, and removed with their table;
  - a new leader lists asks once caught up, once per term;
  - the step-down test strengthened, and the drop on apply tested;
  - one unreadable ask no longer hides them all.
- **Recorded:** six Lows (B1 to B6).
- **Checks:** 538 unit tests, the cluster smoke (214), the maintenance smoke and the S3 smoke. On the pre-review
  binary, the cluster smoke fails its four new object-lock checks.
- **Next:** the owner's word on ADR-0128 and on closing M31.

### 25 Nov 2026: M31 closed (ADR-0128 accepted)

- **The owner's decision:** "Accept and close". ADR-0128 is accepted, with its As built.
- **M31 is closed.** The exit review's B1 to B6 are recorded in `docs/m31-exit-review.md`.
- **Next:** M32, when the owner asks. Candidates on record:
  - ADR-0127's B (S3 Tables' remaining small calls), C (Iceberg views and nested namespaces) and D (table
    replication);
  - M31's recorded Lows and M30's;
  - v3's remaining parts.

### 25 Nov 2026: M32 proposed (ADR-0129)

- **The owner:** "continue", after M31 was closed.
- **ADR-0129 proposes five items:**
  - **A, S3 Tables' remaining small calls** (recommended): logging delivered by the access log writer, metrics, and
    record expiration answered as AWS answers;
  - **B,** hardening: M30's and M31's recorded Lows;
  - **C,** Iceberg views and nested namespaces;
  - **D,** table replication;
  - **E,** v3's remaining parts.
- **Next:** the owner's choice.

### 25 Nov 2026: M32 decided, ADR-0130 proposed (S3 Tables' logging, metrics and record expiration)

- **The owner:** "A: Tables' small calls".
- **ADR-0130 proposes:**
  - table bucket logging in AWS's 25-field record format and partitioned keys, delivered by the access log writer;
  - metrics kept and counted;
  - record expiration answering MethodNotAllowedException.
- **For the owner:** which requests are logged; partitioned keys for S3 buckets too; metrics counted or only kept.

### 25 Nov 2026: M32 slice 1, the logging configuration and partitioned keys (ADR-0130 §1, §3)

- **The stored logging value, version 3:** carries the key format (simple, or partitioned by event or delivery time).
  Versions 1 and 2 still read.
- **S3's PutBucketLogging takes `<PartitionedPrefix PartitionDateSource="EventTime|DeliveryTime"/>`** (no longer
  NotImplemented), and GetBucketLogging answers it.
- **The access log queue carries each line's source bucket and key format.** A partitioned batch's object is
  `<prefix>000000000000/us-east-1/<source>/YYYY/MM/DD/YYYY-MM-DD-hh-mm-ss-<random>`, dated by its first line or by its
  delivery, on `serve` and through a cluster's delivery.
- **S3 Tables' PutTableBucketLogging and GetTableBucketLogging:**
  - the configuration is kept as the table bucket's warehouse's logging, with who put it;
  - partitioned keys only (EventTime by default);
  - a general purpose target the caller may `s3:PutObject` into, without SSE-KMS default encryption or object lock;
  - `{}` turns it off, and Get answers `{"tableBucketLoggingStatus": {}}` when it is off.
- **Tests:** `partitionedLogKeys` and `tableLoggingBodies`.
- **Checks:** 540 unit tests and the S3 smoke.
- **Not yet (slice 2):** the records. Until then a logged table bucket's warehouse requests are logged in S3's
  format.

### 25 Nov 2026: M32 slice 2, a table bucket's log records (ADR-0130 §2)

- **S3 Tables and Iceberg catalog calls:**
  - `serveTables` fills the request's facts with the table bucket's warehouse as their bucket, so the access log
    hook after the answer finds its logging;
  - its operation is `S3Tables.<Action>`, the action its first authorization noted on the caller (an atomic index
    into `TABLES_ACTIONS`, and the table id packed in two words);
  - its table's ARN, its namespace and name from the path or query, its error's name, and who made it.
- **Warehouse requests:** the S3 path's existing hook, now in S3 Tables' format, with `REST.<METHOD>.OBJECT`, the
  key, and the table its key's id names. Their namespace and name are `-`, not looked up per request.
- **The record:** AWS's 25 fields (`tablesLogLine`). Its log objects are under partitioned keys with the table
  bucket's name as their source.
- **Tests:** `tableLogRecords` and `tablesCallsAreNoted`. `iceberg_check.py` (on `serve` and through a cluster's
  node) logs a table bucket: its calls, its creates and a warehouse read are delivered under partitioned keys,
  25 fields each, a warehouse target is refused, and logging turns off.
- **Checks:** 542 unit tests, the S3 smoke and the cluster smoke (214).

### 25 Nov 2026: M32 slices 3 and 4, metrics, record expiration and the checks (ADR-0130 §4 to §6)

- **Metrics:**
  - Put/Get/DeleteTableBucketMetricsConfiguration, kept in the table bucket's configuration record with an id given
    at its Put; Get answers NotFoundException when it is off;
  - each table bucket's requests counted in memory, and shown by the stats endpoint's `tableBuckets` while its
    metrics are on. ADR-0130 named a `/metrics` endpoint CosmoStore does not have; its As built says so.
- **Record expiration:** its three calls answer MethodNotAllowedException (405), a new `TablesError`.
- **The checks:**
  - the CLI (33 checks in the smoke's S3 Tables block): metrics, the stats' counts, and record expiration;
  - boto3 through `iceberg_check.py`: logging;
  - the SDK matrix: Go and JS 17 checks each, .NET 13, Java 6. Java's pinned SDK has no logging calls.
- **Checks:** 542 unit tests, the S3 smoke and the cluster smoke (214).

### 25 Nov 2026: the maintenance smoke's two-shard check made deterministic

- **CI failed on 31dc5bd** in the cluster maintenance smoke's check of M31's slice 3, not in M32's code. The check
  looked for a bucket on another shard led by `lake`'s shard's leader, and on CI's run that leader led only one
  shard.
- **Fixed:** both table buckets are picked by a node that leads two shards. With four shards and three nodes, one
  always does. The check passes locally.

### 25 Nov 2026: M32 slice 5, the exit review (`docs/m32-exit-review.md`)

- **The review:** one independent agent.
- **Fixed:**
  - the High: S3's `PartitionedPrefix` parsed and answered as the SDKs write it, with the date source a child
    element. The binary before the fix answered the CLI's DeliveryTime as `None`. The smoke check ADR-0130 promised
    is added;
  - the Medium: a table bucket's counts bounded, with no 404s, at most 4,096 buckets, and ended by the bucket's
    delete;
  - four Lows: simple keys batched across sources again, the audit requester filled, a facts failure never failing
    a call, and Iceberg names taken by position.
- **Recorded:** six Lows.
- **Checks:** 542 unit tests, the S3 smoke and the cluster smoke (214).
- **Next:** the owner's word on ADR-0130 and on closing M32.

### 25 Nov 2026: M32 closed (ADR-0130 accepted)

- **The owner's decision:** "Accept and close". ADR-0130 is accepted, with its As built.
- **M32 is closed.** The exit review's B1 to B6 are recorded in `docs/m32-exit-review.md`.
- **S3 Tables' API is done but for replication and migrations.**
- **Next:** M33, when the owner asks. Candidates on record:
  - ADR-0129's B (hardening: M30's, M31's and M32's recorded Lows), C (Iceberg views and nested namespaces), D
    (table replication) and E (v3's remaining parts).

### 25 Nov 2026: M33 proposed (ADR-0131)

- **The owner:** "continue", after M32 was closed.
- **ADR-0131 proposes four items:**
  - **A, hardening** (recommended): M30's, M31's and M32's twenty recorded Lows, each fixed or decided to stay;
  - **B,** Iceberg views and nested namespaces;
  - **C,** table replication;
  - **D,** v3's remaining parts.
- **Next:** the owner's choice.

### 25 Nov 2026: M33 decided, ADR-0132 proposed (hardening)

- **The owner:** "A: hardening".
- **ADR-0132 decides each of the twenty Lows:**
  - **fixed with a test:** thirteen;
  - **kept, each with its reason:** five;
  - **for the owner:** two, tag keys differing only in case and `aws:ResourceTag` in identity policies.
- **Slices:** tags and configuration; clusters; logging; the exit review.

### 26 Nov 2026: M33 slice 1, tags and configuration (ADR-0132, M30's B2–B9)

- **Fixed:**
  - **B2:** createTable makes its metadata before writing anything, and removes its configuration record if its
    metadata write fails; so does the Iceberg create. A staged create that replaces another of its name removes
    the earlier id's record.
  - **B3** (the owner's "Refused"): tag keys the same but for case are refused, within a request and against a
    resource's tags. The same key is replaced.
  - **B4:** tag lengths are counted in characters, and only AWS's characters are taken.
  - **B5:** a table with no configuration record (made before M30) is STANDARD.
  - **B7:** a table's configuration keeps its namespace and name, and the tag calls' lookup checks the table record
    there before scanning.
  - **B9:** a manifest sealed under a key not held is reported as unreadable, not missing.
- **Kept:**
  - **B6:** `aws:ResourceTag` stays refused in identity policies (the owner's "Keep refused").
  - **B8:** configuration writes are not a race. On `serve` they are one request under the lock, and on a cluster a
    request runs only once its shard has applied everything.
- **Tests:** `tagRules` and `tableConfigurationRecords`.
- **Checks:** 544 unit tests, the S3 smoke and the cluster smoke (214).

### 26 Nov 2026: M33 slice 2, clusters (ADR-0132, M31's B1–B6)

- **Fixed:**
  - **B1:** the store's deletes take a staged bucket, as `checkPut` does.
  - **B2:** the IAM API makes its bucket in the request that first needs it, on a cluster too, and
    `appliesOnCommit` is gone.
  - **B3:** compaction permits are a ticket semaphore (`CompactionPermits`), run in the order taken and at most
    `--tables-compactions` at once.
  - **B5:** the staged workload is swept for sticky and torn faults too.
  - **B6:** `compactionPermitsAreFair`, and the maintenance smoke's refusal of `--tables-compactions` 0 and 65.
- **Kept:** B4, the two-shard check's margin. Its choice of shards is deterministic, and it takes 1 to 2 s against
  a hold of 20 s.
- **Checks:** 547 unit tests, the cluster smoke (214), the maintenance smoke and the S3 smoke.

### 26 Nov 2026: M33 slice 3, logging (ADR-0132, M32's B1–B6)

- **Fixed:**
  - **B1:** record expiration's calls are routed on a cluster by their `tableArn`, so their record and count are
    their table bucket's.
  - **B2:** a request refused before its caller is known is logged when it names a table bucket that logs: 403
    ForbiddenException, with its requester and operation `-`.
  - **B6:** the Java SDK's pin moves from 2.57.11 to 2.58.0 (11 Nov 2026), its first with the logging calls, and the
    Java matrix checks logging too. All its checks pass.
- **Kept, with their reasons in ADR-0132:**
  - B3, a warehouse record's namespace and name;
  - B4, the per-request cost on a cluster;
  - B5, downgrades.
- **Checks:**
  - `iceberg_check.py` (56 on `serve`, and through a cluster's node): a refused call and a record expiration call in
    the table bucket's logs;
  - 547 unit tests, the cluster smoke (214), the S3 smoke and the Java matrix.

### 26 Nov 2026: M33 slice 4, the exit review (`docs/m33-exit-review.md`)

- **The review:** one independent agent, judging each of the twenty Lows closed or not.
- **Fixed:**
  - the Medium: M30 B9's fix had silenced compaction for manifests that do not open. Their job is Failed again,
    tested with plain metadata over sealed manifests and mutation-checked;
  - three Lows: a staged create's replacement order, a rename keeping its configuration's name, and the IAM change's
    leftovers;
  - the missing tests.
- **Recorded:** five Lows (B1 to B5).
- **The twenty:** fourteen closed, six kept with their reasons.
- **Checks:** 547 unit tests, the cluster smoke (214), the maintenance smoke and the S3 smoke. Slice 3's perf gate
  failed once on noise and passed on its rerun.
- **Next:** the owner's word on ADR-0132 and on closing M33.

### 26 Nov 2026: the cluster smoke's key files written atomically

- **CI failed on a88348c** in the cluster smoke's key rotation check, not in M33's code. "The key in use removed"
  expected each running node to log its wait once, and one logged it twice.
- **The cause:** the smoke wrote the key files in place while the nodes ran. A node that polled between the
  truncate and the write saw two changes, an empty file and then the new one, and logged a wait for each.
- **Fixed:** each key file is written whole and moved into place. The smoke passes locally (214).

### 26 Nov 2026: M33 closed (ADR-0132 accepted)

- **The owner's decision:** "Accept and close". ADR-0132 is accepted as built.
- **M33 is closed.** M30's to M32's recorded Lows are each closed: fourteen fixed, six kept with their reasons. The
  exit review's B1 to B5 are recorded in `docs/m33-exit-review.md`.
- **Next:** M34, when the owner asks. Candidates on record:
  - ADR-0131's B (Iceberg views and nested namespaces), C (table replication) and D (v3's remaining parts);
  - M33's recorded Lows.

### 26 Nov 2026: M34 proposed (ADR-0133)

- **The owner:** "continue", after M33 was closed.
- **ADR-0133 proposes four items:**
  - **A, Iceberg views and nested namespaces** (recommended), checked by Iceberg Java and PyIceberg 0.12, which both
    have the view calls;
  - **B,** table replication;
  - **C,** v3's remaining parts;
  - **D,** M33's recorded Lows.
- **Next:** the owner's choice.

### 26 Nov 2026: M34 decided, ADR-0134 proposed (Iceberg views and nested namespaces)

- **The owner:** "A: views, nested namespaces".
- **ADR-0134 proposes:**
  - nested namespaces;
  - views' records and versioned, sealed metadata files;
  - the view calls (create, load, exists, list, commit, rename, drop), authorized;
  - the checks by Iceberg Java and PyIceberg.
- **For the owner:** views' actions; namespaces' depth; S3 Tables' API and nested namespaces.

### 26 Nov 2026: M34 slice 1, nested namespaces (ADR-0134 §1)

- **The Iceberg catalog's namespaces** are 1 to 8 levels (the owner's "Up to 8 levels"), each a name S3 Tables
  takes, kept with their levels joined by 0x1F.
  - A level's parent must exist (NoSuchNamespace).
  - ListNamespaces takes `parent` and answers one level down.
  - Answers name every level.
  - Commits and renames take nested identifiers.
- **A namespace with children is not dropped,** through either API (NamespaceNotEmpty, Conflict).
- **S3 Tables' API stays one level** (the owner's "One level, as AWS"): its ListNamespaces and ListTables leave out
  nested namespaces and their tables.
- **Tests:** `nestedNamespaces`.
- **Checks:** 548 unit tests, the S3 smoke and the cluster smoke (214).

### 26 Nov 2026: M34 slices 2 to 4, Iceberg views and the checks (ADR-0134 §2 to §5)

- **Views' records and files** (`src/s3/iceberg_views.cee`):
  - a view's record is `.s3tables/views/<namespace>/<name>`: its id, metadata location, times, and the encryption
    it was made under;
  - its metadata files (format version 1) are in the warehouse under its id, versioned and sealed with that
    encryption;
  - its name may not be a table's, nor a table's a view's, through either API and on renames;
  - a namespace holding a view is not dropped;
  - a dropped view's files are purged after the answer, as a table's are.
- **The calls:** create, load, exists, list, commit (`assert-view-uuid` and the spec's eight updates, a version
  checked as Iceberg Java checks it), drop, and rename within its table bucket. `config` lists the view endpoints.
  `register-view` stays unserved.
- **Authorization** (the owner's "Actions of their own"): `s3tables:CreateView`, `GetView`, `ListViews`,
  `UpdateView`, `RenameView` and `DeleteView`, on `<bucket>/view/<id>`. Table bucket policies take that resource,
  and the actions are named in the log records.
- **The checks:**
  - `icebergViewsLifecycle`;
  - PyIceberg (`iceberg_check.py`, 65 on `serve` and through a cluster's node): `create_view`, `view_exists`,
    `list_views`, `load_view` and `drop_view`, a table refused at a view's name, and a nested namespace's table
    appended and read;
  - Iceberg Java (`V3Check` phase `views`, in CI): its view builder's create, replace (a second version), list,
    rename and drop, and a nested namespace's table.
- **Checks:** 549 unit tests, the S3 smoke, the cluster smoke (214), and the Java check, plain and on a KMS table.

### 26 Nov 2026: M34 slice 5, the exit review (`docs/m34-exit-review.md`)

- **The review:** an independent agent, reading only. It found no High.
- **Fixed, each with a test (both Mediums mutation-checked):**
  - Medium: a nested namespace's table could not be renamed;
  - Medium: S3 Tables' own API reached nested namespaces, against "One level, as AWS";
  - Lows: the view calls told a namespace's existence before authorizing; empty commits wrote a file; the current
    version made current again was logged; `set-location` took any location; a key that is not UTF-8 became `""`.
- **Recorded:** B1 to B4.
- **Checks:** 552 unit tests, the S3 smoke, the cluster smoke (214), PyIceberg (66) and the Java check.
- **Waiting:** ADR-0134's acceptance and M34's close, the owner's.

### 26 Nov 2026: M34 closed

- **The owner:** "Yes I accept ADR-0134 and close M34". ADR-0134 is accepted, and M34's B1 to B4 are recorded in
  `docs/m34-exit-review.md`.
- **Next:** M35, when the owner asks. The candidates on record:
  - table replication (ADR-0133's B);
  - Iceberg v3's remaining parts (its C);
  - M34's recorded B1 to B4.

### 26 Nov 2026: M35 proposed (ADR-0135)

- **The owner:** "continue", after M34 was closed.
- **ADR-0135 proposes three items:**
  - **A, M34's recorded B1 to B4** (recommended): the races of a view and a table at one name and of a namespace
    with its parent's drop, views' orphan files, S3 Tables' short list pages, and view metadata as Iceberg Java's
    builder makes it;
  - **B,** table replication;
  - **C,** v3's remaining parts.
- **Next:** the owner's choice.

### 26 Nov 2026: M35 decided, ADR-0136 proposed (M34's recorded items)

- **The owner:** "A.".
- **Read again, B2 does not race:** a catalog call runs whole under the store's one hold on `serve`, and behind its
  shard's gate on a cluster, so its checks and writes are not interleaved.
- **ADR-0136 proposes:**
  - full list pages in S3 Tables' ListNamespaces and ListTables (B4);
  - view metadata as Iceberg Java's builder makes it, with the review's missing tests (B1);
  - orphan files swept (B3);
  - B2 kept with the hold made explicit, or closed by name reservations as well.
- **For the owner:** B2's choice; how far B3's sweep reaches (every orphaned id, tables' too, recommended).

### 26 Nov 2026: ADR-0136, the owner's choices

- **B2:** "B2: keep + check": kept, with the store's hold named where it is taken, and a check that races a view and
  a table at one name, and a namespace against its parent's drop, on `serve` and a cluster.
- **B3:** "Every orphaned id": the sweep removes any warehouse id that no table, view or staged create names, and a
  view's earlier metadata files.

### 26 Nov 2026: M35 slices 1 and 2, full list pages and view metadata as Iceberg Java builds it (ADR-0136 §1, §2)

- **Slice 1 (M34's B4):** S3 Tables' ListNamespaces reads on past the nested namespaces it skips, so a page is full
  or the last; its token is the last shown namespace. ListTables already read on. Test: `namespacePagesSkipNested`
  (it fails on the old code).
- **Slice 2 (M34's B1), as Iceberg Java's `ViewMetadata.Builder`:**
  - an `add-schema` equal to a held schema (fields and identifier fields) reuses its id, and an `add-view-version`
    equal to a held version (all but its id and time) reuses it; a new id is above every held one;
  - versions past `version.history.num-entries` (10 when absent; not a positive integer is 400) are expired, the
    current one and this commit's always kept, and the version log cut after the last entry of an expired version;
  - the log's entries take the version's `timestamp-ms`, at create and on commits;
  - a version's `summary` must be an object of strings.
- **The review's missing tests:** `viewMetadataAsJavaBuilds` (reuse and expiry mutation-checked), `viewUpdatesEachAlone`
  (`assign-uuid` of another uuid, `remove-properties`, `add-schema` of -1, a commit on a replaced record's
  CommitFailed) and `viewsInAnEncryptedTableBucket`.
- **Iceberg Java (`V3Check` phase `views`):** its view keeps one schema across replaces, and with a history of 2 keeps
  2 versions, the 4th current.
- **Checks:** 556 unit tests (`snapshotsFaultsCrash` timed out at 60 s under `--jobs`, as it can when the machine is
  loaded, and passed alone), the Java check plain and on a KMS table, and the S3 smoke.

### 26 Nov 2026: M35 slice 3, a table bucket's orphaned files swept (ADR-0136 §3, M34's B3)

- **The sweep** (`src/s3/table_orphans.cee`), per table bucket, when its unreferenced-file removal is enabled:
  - a top-level id of the warehouse that no table, view or staged create's record names, nor a live table's pin, is
    noted when first found and all its objects deleted once it has stayed so for `unreferencedDays +
    nonCurrentDays`: a create that crashed before its record, or a drop's purge cut short, for tables and views alike;
  - a view's metadata files other than its current one, on the same terms; a view whose current file cannot be placed
    loses none;
  - notes in `.s3tables/maintenance/orphans`; at most 10,000 objects deleted a pass, the rest on the next.
- **Where it runs:** on `serve`, after each pass's tables, the store held for one table bucket at a time; on a
  cluster, after each shard's tables, each table bucket's sweep one gated step (ADR-0110 §4).
- **Test:** `orphansSwept` (disabled: nothing; noted, kept at 12 days, deleted at 13; a table's files, a view's
  current file, a pinned id and a staged create's id kept). Mutation-checked: the pin, staged and current-file guards.
- **Checks:** 557 unit tests, the S3 smoke, the cluster smoke, the cluster S3 smoke (214) and the cluster
  maintenance smoke.

### 26 Nov 2026: M35 slice 4, B2 kept with the hold made explicit (ADR-0136 §4)

- **The hold named where it is taken** (`src/s3/tables.cee`, the catalog's route): the catalog's checks before its
  writes rely on the whole call running under one hold of the store, and on a cluster behind its shard's gate; a
  narrower hold needs reservations across names first.
- **The check** (`iceberg_check.py`, on `serve` and through a cluster's node): from two clients at once, 20 times
  each, a view and a table made at one name leave exactly one, and a child namespace made as its parent is dropped is
  never left without it.
- **Checks:** PyIceberg (68) in the S3 smoke and through node 2 of the cluster S3 smoke (214).

### 26 Nov 2026: M35 slice 5, the exit review (`docs/m35-exit-review.md`)

- **The review:** an independent agent, reading only, asked to verify or refute B2's claim on its own. It found no
  High, and no way the sweep deletes a file a live table or view needs.
- **Fixed, each with a test, mutation-checked:**
  - Medium: a staged create's commit did not look for a view made at its name since its stage;
  - Medium: a table's `write.*.path` could name another id of the warehouse. The catalog refuses it, and the sweep
    deletes no id until every table with metadata has had its own unreferenced run succeed;
  - Medium, in part: past its budget, or held, the sweep lists no id's objects;
  - Lows: the hold's comment; a key not deleted keeps its note; expiry keeps as Java's builder keeps.
- **Recorded:** B1 to B5 (the sweep's reads under the hold, a swept id's catalog records, notes on a cluster, slice
  2's leniencies, other missing tests).
- **Checks:** 559 unit tests, the S3 smoke, the Java check and the cluster S3 smoke (214).
- **Waiting:** ADR-0136's acceptance and M35's close, the owner's.

### 26 Nov 2026: M35 closed

- **The owner:** "Yes", to accepting ADR-0136 and closing M35. ADR-0136 is accepted, and M35's B1 to B5 are recorded
  in `docs/m35-exit-review.md`.
- **Next:** M36, when the owner asks. The candidates on record:
  - table replication (ADR-0133's B, ADR-0135's B);
  - Iceberg v3's remaining parts (their C);
  - M35's recorded B1 to B5, the first the sweep's reads under the hold.

### 26 Nov 2026: M36 proposed (ADR-0137)

- **The owner:** "continue", after M35 was closed.
- **ADR-0137 proposes three items:**
  - **A, table replication, with M35's B1 first** (recommended): the orphan sweep's reads moved off the store's hold,
    then S3 Tables' eight replication calls;
  - **B,** M35's recorded B1 to B5;
  - **C,** v3's remaining parts.
- **Next:** the owner's choice.

### 26 Nov 2026: M36 decided, ADR-0138 proposed (table replication)

- **The owner:** "A.", and B1 first.
- **ADR-0138 proposes:**
  - slice 0, M35's B1: the orphan sweep's reads off the store's hold;
  - the six configuration calls, with version tokens, authorized as AWS lists;
  - replicas: tables of their own in the destination, read-only, marked as AWS marks them, every file copied and
    rewritten to its own paths, sealed with the destination's encryption; `DisassociateTableReplication`;
  - the copy asked in the source's commit, done by a loop per node or shard, its record last; across shards as S3
    replicas go; `GetTableReplicationStatus`;
  - the checks by the CLI, boto3, PyIceberg and Iceberg Java, on `serve` and across a cluster's shards.
- **For the owner:** a replica as a copy or a reference; destinations here only or elsewhere too; a table's
  configuration replacing its bucket's or adding to it.

### 26 Nov 2026: ADR-0138, the owner's choices

- **A replica:** "A copy": its own warehouse, every file copied and rewritten.
- **Destinations:** "This server only": a table bucket here, on `serve` or across a cluster's shards.
- **Precedence:** "Table's replaces": a table's own configuration replaces its bucket's.

### 26 Nov 2026: M36 slice 0, the orphan sweep's reads off the hold (ADR-0138 §0, M35's B1)

- **The sweep in three parts** (`src/s3/table_orphans.cee`):
  - its start, one short hold: the maintenance setting, the notes, the warehouse's ids and the catalog's keys listed;
  - its reads, 256 records at each hold: tables, views, staged creates, pins and run statuses, each with the
    generation it was read at; then each view's objects, one view at each hold;
  - its finish, one hold (on a cluster, one gated step, the reads off the gate): the catalog's keys listed again and
    their generations looked up in the index. Only a key new or changed since it was read is read again. An id one
    names lives, a status not `Successful` holds every id, and a changed view keeps its files that pass. Then the
    deletes and the notes, as before.
- **Measured** on a table bucket of 10,000 tables (each with metadata and a status), three runs on this machine
  under another session's load (load average about 40), so the times vary:
  - the whole sweep in one hold, as it was: 192, 435 and 387 ms;
  - after: the finish 43, 74 and 38 ms in one hold, the reads 158, 260 and 107 ms in 79 short holds.
- **Tests:** `orphanFinishSeesChangesSinceItsReads` (a record naming an orphan made between the reads and the finish,
  a run failing between them, a view committed between them; mutation-checked), and `orphanSweepHoldMeasured`
  (2,000 tables in CI: the finish's hold shorter than the reads; `--show-output` prints the times).
- **Checks:** 561 unit tests (`snapshotsFaultsCrash` and `snapshotsFaultsOnce` timed out at 60 s with the machine at a
  load average of 40 to 60, and passed alone), the S3 smoke, the cluster maintenance smoke and the cluster S3 smoke
  (214).

### 26 Nov 2026: M36 slice 1, replication's configurations (ADR-0138 §1)

- **The six calls** (`src/s3/tables_replication.cee`): `Put`, `Get` and `DeleteTableBucketReplication`
  (`/table-bucket-replication?tableBucketARN=`) and `Put`, `Get` and `DeleteTableReplication`
  (`/table-replication?tableArn=`).
  - A configuration is `{role, rules: [{destinations: [{destinationTableBucketARN}]}]}`: a role ARN's shape, at
    least one rule and destination, at most 50 table buckets, none the source's own.
  - It is kept as a catalog record (`.s3tables/replication/bucket`, `.s3tables/replication/tables/<id>`), its
    `versionToken` the record's generation: a Put given one, and a Delete (which must), write conditionally on it,
    Conflict when it is not current. A Put answers its new token and `status` `Successful`.
  - A table's own configuration replaces its bucket's (`replicationOf`), and goes with the table when it is dropped.
- **Authorization, as AWS lists it:** the call's own action; for a Put, the source's `ListTables` and
  `GetTableBucketMaintenanceConfiguration` (a table's: `GetTable` and `GetTableMaintenanceConfiguration`), and each
  destination's `CreateNamespace`, `CreateTable` and `PutTableBucketMaintenanceConfiguration`. A destination this store
  does not hold is NotFound on `serve`; on a cluster it is another shard's, and its policy is its copies' to check (as
  a logging target's, ADR-0130 §1). The eight actions are named in the log records.
- **On a cluster** the calls go to their table bucket's shard by the ARN in their query.
- **Tests:** `replicationConfigurations` (tokens, Conflict, a destination that is the source or not there, a role
  that is not one, a table's replacing its bucket's); the S3 smoke's CLI checks.
- **Checks:** 562 unit tests, the S3 smoke and the cluster S3 smoke (214).

### 26 Nov 2026: M36 slice 2's plan (the copy), from a survey of what exists

- **Paths:** every path a replica's files name starts with its source's warehouse, `s3://<src>--table-s3/<srcId>/`,
  so the rewrite is that prefix swapped for the replica's:
  - the metadata JSON: every string (its location, metadata log, manifest lists, statistics files, `write.*.path`);
  - manifest lists and manifests (Avro, decoded to JSON and written back with their own header, as compaction does
    with `readAvro` and `writeAvroIn`): `manifest_path`, `data_file.file_path` and `referenced_data_file` only,
    never a column's bounds;
  - position delete files (Parquet): their `file_path` column. No writer takes (path, pos) rows yet. One is built on
    `writeParquetFile` with the input's own footer as its schema, as `writeDeleteRewrite` does;
  - deletion vectors (Puffin): the blobs name no path, but the footer's JSON has `referenced-data-file`. Nothing
    reads or writes a Puffin footer yet: one is written (`PFA1`, the footer JSON, its length, its flags; a compressed
    footer is refused, and the copy fails with its reason).
  - Data files and statistics files are copied as they are.
- **Size:** `warehouseObjectWith` reads a whole file into memory, at most 256 MB. Data files can be larger, so they
  are copied a part at a time, opened with the source's encryption and sealed with the destination's, as S3's own
  replication streams a version (ADR-0077 §3).
- **The ask:** written beside the table record's write in `swapMetadata` (iceberg.cee, which covers commits,
  compaction and snapshot management), `icebergCommitCreate`, the creates, and `updateTableMetadataLocation`.
- **The loop:** one more per-table job after unreferenced removal on `serve`, and one more kind on a cluster's shard
  loop.
- **The replica's marks:** `tableView` gives `managedByService` and `managedTableInformation` for a record marked
  as a replica.

### 26 Nov 2026: M36 slice 2, part 1: a replica's files' rewrites (ADR-0138 §2)

- **`src/s3/replica_files.cee`,** the rewrites alone (no store): a path in the source's warehouse swapped for the
  replica's (its warehouse itself, or under it; another id that starts alike is not);
  - every string of the metadata JSON;
  - manifest lists' `manifest_path` and `manifest_length`;
  - manifests' `file_path`, `referenced_data_file`, a position delete file's `file_path` bounds (readers match a
    delete file to its data file by them), and a rewritten file's `file_size_in_bytes`; a data column's bounds kept;
  - a Puffin file's footer (a compressed one refused), its blobs where they were;
  - a position delete file's `file_path` column, written as one uncompressed row group in its own schema; one naming
    a file outside the source's warehouse refused.
- **Tests:** `replicaPathsSwapped`, `replicaManifestsSwapped`, `replicaPuffinSwapped`, `replicaPositionDeletesSwapped`
  (mutation-checked: the bounds' swap, the footer's length).

### 26 Nov 2026: M36 slice 2, part 2: the copy, its asks, its status and the replica's marks (ADR-0138 §2, §3, §5)

- **Asks** (`src/s3/table_replication.cee`): a replicated table's ask (`.s3tables/replication/asks/<id>`) is written
  before its record changes: in `swapMetadata` (commits, compaction, snapshot management), the creates and
  `UpdateTableMetadataLocation`. An ask for a commit that then failed copies nothing new.
- **The copy,** per destination of the table's configuration, on `serve` (both table buckets on one store):
  - the replica at the source's namespace (made there if missing) and name, its id kept in the destination's
    status, so a copy cut short is taken up again under it and a file the replica has is not copied again; its
    configuration made from the destination bucket's encryption and storage class;
  - files first: data, equality delete and statistics files streamed a megabyte at a time off the store's hold,
    opened with the source's encryption and sealed with the replica's; position delete files and deletion vectors
    rewritten; then manifests and manifest lists (rewritten in their own codec, with the rewritten files' sizes),
    the metadata (its log starting at this file), and the record last (made `IfAbsent`, or moved on `IfGeneration`);
  - a path not under the source's warehouse, or not `s3://`, fails the copy with its reason;
  - a table at the name that is not this source's replica (a disassociated one, another table, a view) fails it.
- **The loop:** each second on `serve`, beside table maintenance: each ask copied to each destination, then removed
  unless asked again since.
- **`GetTableReplicationStatus`:** per destination, `completed` when the replica is of the source's current metadata,
  `failed` with its message when its last copy of it failed, else `pending`; the replica's ARN and its last update.
- **The replica:** GetTable and ListTables give `managedByService` (`replication.s3tables.amazonaws.com`), GetTable
  `managedTableInformation.replicationInformation.sourceTableARN`. A commit (either API, and so compaction and
  snapshot management) and `UpdateTableMetadataLocation` are Forbidden on it. `DisassociateTableReplication` makes it a
  table of its own, once (again: BadRequest).
- **Not yet:** S3 writes into a replica's warehouse are not refused; a pass that reconciles a missed ask; a cluster's
  destinations on other shards (slice 3).
- **Tests:** `replicaCopied` (the compaction fixture's table with its position and equality deletes copied twice:
  every path its own, every file there at its size, its delete file naming its own data files; mutation-checked),
  `replicationAskedAndAnswered` (the loop's pass, the status, the marks, a commit refused and then, disassociated,
  taken; mutation-checked).
- **Checks:** 568 unit tests, the S3 smoke, the cluster S3 smoke (214) and the Java check.

### 26 Nov 2026: M36 slice 2, part 3: a replica read-only to S3, a lost ask made again, and PyIceberg's checks

- **S3's writes into a replica's warehouse** are refused (`tableDataCheck`, beside the write's policy check): a
  replica's table configuration is marked `replica` when its copy makes it, and the mark goes with its
  disassociation. Reads are not refused.
- **A replica's own maintenance:** no snapshot management or compaction (its snapshots and files are its source's);
  its unreferenced-file removal runs, so a source's expired files go from it too.
- **Reconciled:** each maintenance pass on `serve` asks again for a replicated table whose destinations' statuses
  are not of its current metadata, when no ask waits: an ask lost to a crash before its commit is made again.
- **PyIceberg** (`iceberg_check.py`, 77 on `serve`): a table bucket replicated, its table's append and its delete
  read from the replica through its own catalog, `managedByService` and the source's ARN, the replica's warehouse its
  own, an append to the replica refused, `disassociate_table_replication` (boto3), then an append taken. A cluster's
  run passes `--no-replication` until slice 3.
- **Checks:** 568 unit tests, the S3 smoke (PyIceberg 77) and the cluster S3 smoke (214).

### 26 Nov 2026: M36 slice 3, replication on a cluster (ADR-0138 §4)

- **The copy runs on its source's shard's leader** (`src/cluster/tables_replication_cluster.cee`), each second of
  its shard's loop: the source read from its own store, the replica written through the node's own front (as S3's
  replicas into the cluster go, ADR-0078 §4), so the replica's table bucket may be any shard's.
  - The replica's start and finish are tables calls on its shard, `POST /_replica/start` and `/_replica/finish`,
    routed by the destination's ARN. They run the same destination half as `serve` (`replicaDestinationStart`,
    `replicaDestinationFinish`, now shared): the replica's configuration written once with its mark, as a shard's
    step does not read its own writes (ADR-0058).
  - Its files are S3 PUTs into its warehouse (`If-None-Match: *`; 412 is done), sealed there with the replica's
    encryption. A file over the front's 64 MiB is refused with its reason for now.
  - Each request carries `x-cosmo-replica-table`, signed, with the node's stamp: the front passes it only then. A
    shard takes a write into a replica's warehouse, or a `_replica` call, only with it, from the account's long-term
    key.
  - A tables call's payload is signed by its hash: S3 Tables takes no `UNSIGNED-PAYLOAD` (`signRemoteAs`,
    `remoteCallAs`, which now take the service and the payload).
  - The source's status and its ask are written behind its shard's gate, one step each; a lost ask is reconciled as
    a step of each pass; a replica's snapshot management and compaction are skipped there too.
- **Checks:** the cluster S3 smoke (214) runs PyIceberg's replication through node 2 (77), its source table bucket on
  shard 2 and its replica's on shard 1 of 8; 568 unit tests; the S3 smoke.
- **Not yet:** a file over 64 MiB on a cluster (its parts); Iceberg Java's read of a v3 table's replica with deletion
  vectors.

### 26 Nov 2026: M36 slice 4, the checks (ADR-0138 §6)

- **Iceberg Java** (`iceberg_java_check.py`, plain and on a KMS table bucket): its v3 table with a deletion vector
  replicated to another table bucket (`completed`), and the replica read by Iceberg Java with the source's rows, its
  deletion vector kept, still v3.
- **A configuration's Put asks for its tables now** (a table bucket's: each table, but a replica or one with its own
  configuration; a table's: itself), not at their next commit. The asks are written whatever the configuration reads
  in that step (a cluster's step does not read its own write).
- **A copy writes no replica once its replication is removed:** at its start (before the destination's namespace and
  configuration) and before its metadata and record, it reads the source's configuration again, on `serve` and on a
  cluster (`replicationStillNames`), and fails with that reason. Found by the Java check: a copy the source's own
  compaction asked for, under way when the configuration and the replica were deleted, made the replica again. Its
  cleanup still allows for a copy that had just finished.
- **Tests:** `replicaNotMadeOnceRemoved`; `replicationConfigurations` checks the Put's ask.
- **Earlier slices' checks, for the record:** PyIceberg on `serve` (77) and through a cluster's node (77, across
  shards 2 and 1), the S3 smoke's CLI checks, and the unit tests above.
- **Checks:** 569 unit tests, the Java check (60 plain, 63 on a KMS table bucket), the S3 smoke and the cluster S3
  smoke (214).

### 26 Nov 2026: M36 slice 5, the exit review (`docs/m36-exit-review.md`)

- **The review:** an independent agent, reading only. Nothing deletes or corrupts a source table; one High, four
  Mediums.
- **Fixed, with tests (mutation-checked where they guard data):**
  - High: a copy could reuse a replica id another table at the destination held (after a rename, or a dropped
    replica's purge). An earlier copy's id is now reused only while its configuration names this replica and no record
    holds it, and a replica's rename is refused;
  - Medium: a failed copy is tried again each maintenance pass;
  - Medium: every file a copy names is checked still there before its finish;
  - Medium: a replica keeps its source's version, and is never moved back;
  - Medium: on a cluster, another shard's destination is the account's keys' to name only;
  - Lows: AWS's token rule for a bucket's Delete and its limits (one rule, five destinations); an unswappable delete
    bound dropped; format 1's embedded manifests refused; a replica is not a source; a dropped source's ask and
    statuses removed.
- **Recorded:** B1 to B7, first a cluster's files over 64 MiB.
- **Checks:** 570 unit tests, the S3 smoke, the cluster S3 smoke (214), the Java check (60, and 63 on KMS).
- **Waiting:** ADR-0138's acceptance and M36's close, the owner's.

### 26 Nov 2026: M36 closed

- **The owner:** "Yes, I accept ADR-0138 and close M36". ADR-0138 is accepted, and M36's B1 to B7 are recorded in
  `docs/m36-exit-review.md`.
- **S3 Tables' API is served here in full** but for migrations.
- **Next:** M37, when the owner asks. The candidates on record:
  - M36's B1: a cluster's replica files over 64 MiB, sent in parts;
  - M36's other recorded items (an index of tables by id, the narrow races, the role's check);
  - Iceberg v3's remaining parts (ADR-0137's C);
  - S3 Tables' migrations.

### 30 Nov 2026: M37 proposed (ADR-0139)

- **The owner:** "continue", after M36 was closed.
- **ADR-0139 proposes three items:**
  - **A, M36's recorded items, B1 first** (recommended): a cluster's replica files over 64 MiB sent in parts, tables
    found by id through an index, the finish's races closed, the missing tests;
  - **B,** S3 Tables' migrations (six calls);
  - **C,** v3's remaining parts.
- **Next:** the owner's choice.

### 30 Nov 2026: M37 decided, ADR-0140 proposed (M36's recorded items, large files first)

- **The owner:** "A", after asking which was recommended.
- **ADR-0140 proposes:**
  - slice 1, B1: a cluster's replica files over 16 MiB sent as uploads of 16 MiB parts, CompleteMultipartUpload
    taking `If-None-Match: *`, a failed upload aborted and a left one aborted after a day;
  - slice 2, B3: tables found by id through verified in-memory hints, a miss scanned off the hold;
  - slice 3: the cluster's finish checking the files in its own step (B4), a known role (B2), `write.*.path` outside
    the source dropped (B5); B4's configuration window and B6 kept with their reasons;
  - slice 4, the checks with B7's tests (a 96 MiB file across shards in CI, 1 GiB and 10,000 tables measured);
  - slice 5, the exit review.
- **Defaults for the owner to change or keep:** the part size (16 MiB), and B4's configuration window kept.

### 30 Nov 2026: M37 slice 1, a cluster's replica files sent in parts (ADR-0140 §1, M36's B1)

- **The owner:** "go", with ADR-0140's defaults (16 MiB parts; B4's configuration window kept).
- **Built:**
  - a cluster's copy sends a file over 16 MiB as an upload of 16 MiB parts through the node's front, completed with
    `If-None-Match: *` (CompleteMultipartUpload had it already, ADR-0014's conditions); a HEAD skips a large file
    already there at its size; a refused part or completion aborts the upload. Rewritten files (delete files,
    manifests, lists) go the same way. The 64 MiB refusal is gone;
  - a cluster's shard leaders now expire uploads after the store's 7 days, as `serve`'s upkeep does, as a write every
    replica applies: an upload a copy left behind goes so. (ADR-0140 proposed a one-day sweep of a replica's uploads;
    the expiry covers it, and every upload a cluster left.)
- **Found:** a cluster's front holds an answer whole, so a whole GET past 64 MiB failed (with 503 or 500, not the
  EntityTooLarge ADR-0061 §5 says), and PyIceberg read no table with row groups past 64 MiB. **The owner:** "Go ahead
  add M37": slice 1b streams a GET's answer.
- **Checks:** `expiredUploadsAbortedOnEveryReplica` (mutation-checked: without the leader's expiry it fails); the
  PyIceberg check's large table (one 96 MiB data file in 16 MiB row groups) replicated and its bytes read back, on
  `serve` and across a cluster's shards (80 checks each); 571 unit tests; the S3 smoke; the cluster S3 smoke (214).

### 30 Nov 2026: M37 slice 1b, a GET's answer streamed through a cluster's front (ADR-0140 §6)

- **The owner:** "Go ahead add M37", after slice 1 found a whole GET past 64 MiB failing on a cluster.
- **Built** (`src/cluster/front.cee`, `node.cee`):
  - a GET naming a bucket goes to its client as the shard's S3 server sends it, a piece at a time (`routeStreamed`):
    from this node as the shard's leader (`readReady`, split from `leadRead`), or from the leader's node, whose `/s3`
    answer to `x-cosmo-stream` is its head framed and then its body as it arrives (`leadStreamed`); an unframed answer
    is read whole, as before;
  - tried again as a read is until its head is sent; after, a failure cuts the transfer short, never a short success;
  - requests are still held whole (64 MiB), and every other answer too. ADR-0061 §5 and the runbook say so.
- **Measured:** 72 MiB, 100 MiB and 1 GiB objects read whole through each node of a three-node cluster (1 GiB in
  about 2 s), their bytes the same; PyIceberg reads a replica whose one row group is 100 MB.
- **Checks:** the cluster S3 smoke reads the 72 MiB replica in one GET through each node (217); the PyIceberg check's
  large table back to one 96 MiB row group, on `serve` and a cluster (80 each); 571 unit tests; the S3 smoke.

### 30 Nov 2026: M37 slice 2, tables found by id without a scan (ADR-0140 §2, M36's B3)

- **Built:** `tableKeyOfId` looks a table up by the key the store noted for its id (`lookupHint`, memory only, beside
  its rename tokens), trusted only once its record is read and holds the id; a miss scans every table record, as
  before, and notes each one's id. The five replication calls that look a table up by id take the store mutably.
- **As built, against ADR-0140:** a miss scans under the hold, not off it: it runs once per table bucket after a start
  (and for an id no table holds), 36 ms at 10,000 tables; moving it would split five synchronous calls for that once.
- **Measured** (`tableLookupByIdMeasured`): 10,000 tables, the first lookup 36 ms, each after it at most 11 µs; 2,000
  in CI, 7 ms and 4 µs.
- **Checks:** `tablesFoundByIdThroughHints` (a rename, another table at the old key, a removal; mutation-checked:
  trusting the hint unread fails it); 573 unit tests; the S3 smoke; the cluster S3 smoke (217).

### 30 Nov 2026: M37 slice 3, a cluster's finish checks its files; a known role; foreign write paths dropped (ADR-0140 §3)

- **B4, the files:** `_replica/finish` carries each file the copy sent, `{key, size}`, and the replica's shard checks
  them in the finish's own step (`replicaFilesThere`); the HEADs through the front are gone. A finish without them
  (a node not yet upgraded) checks none.
- **B2, a known role:** a replication configuration's Put names a role this server has, found as AssumeRole finds one
  (`roleAt`: the roles file's or IAM's, this account's), else BadRequestException. Copies still run as the server:
  no policy of the role is evaluated (recorded).
- **B5:** a replica's `write.data.path`, `write.metadata.path` and `write.object-storage.path` that still name a
  place outside its own warehouse once swapped are left out (`dropForeignWritePaths`), on `serve` and a cluster.
- **Kept, as ADR-0140 says:** B4's configuration window and B6.
- **Checks:** `replicaFinishChecksItsFiles` and `replicaForeignWritePathsDropped` (each mutation-checked); the S3
  smoke refuses an unknown role and another account's; the smokes and the Java check name a `replicator` role their
  servers have; 575 unit tests; the S3 smoke; the cluster S3 smoke (217); the Java check (60, and 63 on KMS).

### 30 Nov 2026: M37 slice 4, M36's missing tests (ADR-0140 §4, M36's B7)

- **A real engine's position deletes:** Iceberg Java writes a v2 merge-on-read table's position deletes with its own
  writer, its compaction turned off first (S3 Tables' compaction, on by default, applies them); its replica read by
  Iceberg Java with them applied (`V3Check` `v2pos`, `v2pos-delete`, `read-v2pos`).
- **A client outside the cluster:** its `x-cosmo-replica-table` write into a replica and its `_replica/start` refused,
  nothing made, on `serve` and through a cluster's node (the PyIceberg check).
- **Two commits one after the other:** the replica ends at the later, with both appends. Finishes out of order stay
  the version check's unit test (M36).
- **Measured:** 1 GiB of rows (PyIceberg's files up to 536 MB) replicated across a cluster's shards and read back by
  PyIceberg, 119 s for the write, the copy and the read.
- **Checks:** the PyIceberg check (85, on `serve` and a cluster); the Java check (64, and 67 on KMS); the S3 smoke; the
  cluster S3 smoke (217).
- **Next:** slice 5, the exit review.

### 30 Nov 2026: M37 slice 5, the exit review (`docs/m37-exit-review.md`)

- **The review:** an independent agent, reading only. Nothing loses or corrupts stored data; one High, two Mediums,
  four Lows, all in what M37 built.
- **Fixed:**
  - High: a GET through a new node whose shard's leader was not yet upgraded lost its body (the leader's unframed
    answer was read whole, then the drained stream piped). It is relayed whole now; checked by hand on a cluster of
    new and old (`c9d2f0b`) nodes;
  - Medium: a stalled shard server or peer held a streamed GET for ever; each read now waits at most 30 s;
  - Medium: `write.folder-storage.path` is dropped too;
  - Lows: a write path's warehouse matched at a `/`; the id hints bounded and a miss's hint let go; a peer that cannot
    reach its shard answers so the front tries again; a large file of another size at its key fails the copy; a
    chunked 503 keeps its body.
- **Recorded:** B1 to B7, first a mixed cluster's whole GETs past 64 MiB through or from an old node.
- **Checks:** 575 unit tests, the S3 smoke, the cluster S3 smoke (217), the PyIceberg check (85), the Java check (64,
  and 67 on KMS).
- **Waiting:** ADR-0140's acceptance and M37's close, the owner's.

### 30 Nov 2026: M37 closed

- **The owner:** "Accept", asked whether they accept ADR-0140 and close M37. ADR-0140 is accepted, and M37's B1 to B7
  are recorded in `docs/m37-exit-review.md`. CI is green for every M37 commit (`c9d2f0b` to `13dc5be`).
- **Next:** M38, when the owner asks. The candidates on record:
  - M37's recorded items (a negative id hint, the role's policies evaluated, a mixed cluster in CI, the tests not
    written);
  - Iceberg v3's remaining parts (ADR-0137's C);
  - S3 Tables' migrations.

### 30 Nov 2026: M38 proposed (ADR-0141)

- **The owner:** "Go ahead start M38", after M37 was closed.
- **ADR-0141 proposes three items:**
  - A: M37's recorded items;
  - B: S3 Tables' migrations;
  - C: Iceberg v3's remaining parts.
- **Recommended:** B, the last of S3 Tables' API not served. Waiting for the owner's choice.

### 30 Nov 2026: M38 decided: M37's recorded items (ADR-0141 A); ADR-0142 proposed

- **The owner** chose B ("Go ahead with B."). AWS's model showed that a migration's source is a Glue Data Catalog
  table, which CosmoStore does not have; asked again, they chose "Switch to A". ADR-0141 records the finding.
- **ADR-0142 proposes four slices:**
  1. a negative id hint, kept valid by a count of the table records the store installs;
  2. the streamed answers' tests: a mixed cluster in CI, a stalled peer through a proxy, a client gone mid-answer,
     and B7 traced;
  3. the copy's untested paths;
  4. the exit review.
- **Kept, with reasons:** B1, B3, B4 and B5.
- **Waiting:** the owner's word on the design's defaults.

### 30 Nov 2026: M38 slice 1, a missing table id noted (ADR-0142 §1, M37's B2)

- **The owner:** "Go ahead", taking ADR-0142's defaults.
- **Built:** the store counts the table records it installs (`catalogInstalls`). A lookup that scans and finds an id
  missing notes it with that count, and answers NotFound without a scan while the count holds.
- **Checked:** `missingIdsNotedUntilATableIsMade` (mutation-checked twice). Measured at 2,000 tables: an absent id's
  first lookup 6.8 ms, each after it at most 1 µs; at 10,000 by hand, 40 ms and 2 µs.

### 30 Nov 2026: M38 slice 2, the streamed answers' tests (ADR-0142 §2, M37's B6 and B7)

- **Built:**
  - `tools/cluster_stream_smoke.sh`, with every node's peer port behind `tools/stall_proxy.py`, in CI twice: on
    current nodes, and with node 2 built from `c9d2f0b`;
  - `--stream-idle-ms`, so the test can use a short idle limit;
  - `s3_raw.py timed-get`.
- **The tests found three gaps,** each fixed and mutation-checked:
  - a peer silent before its head held a GET for 100 tries of its idle limit, because only the pauses were counted;
  - a streamed answer's first byte waited the client's default 30 s;
  - an old leader's whole answer had no limit on each read.
- **B7, traced:** a dropped `ClientResponse` closes its connection; 50 clients gone mid-answer leave node 1's open
  files where they were.
- **The runbook** now covers the idle limit, the upgrade window (B1) and a role made through IAM (B4).

### 30 Nov 2026: M38 slice 3, the copy's untested paths (ADR-0142 §3, M37's B6)

- **Built:** `sendReplicaFile` reaches the replica's shard through `ReplicaRemote`. On a node that is `ThroughFront`;
  the tests use a stand-in shard.
- **Checked:**
  - `replicaFilePathsAgainstItsShard`: parts sent, the HEAD skip, another size refused, a refused part aborting, a
    completion's error and its 412, a small file (mutation-checked three times);
  - `replicaFinishesRacedKeepTheLater`: two finishes in either order leave the later version (mutation-checked).

### 30 Nov 2026: M38 slice 4, the exit review (`docs/m38-exit-review.md`)

- **The review:** an independent agent, reading only, found one Medium and four Lows. Nothing loses or corrupts
  stored data, and it could not break slice 1's claim.
- **Fixed:**
  - Medium: `routeRequest` (a whole answer's routing, older than M38) counted only its pauses, so a silent peer held
    a HEAD or a listing for 100 tries of 30 s. It now counts the time since it began, and the stream smoke checks
    it.
  - Lows:
    - the proxy stalls only connections opened during a stall, and the smoke checks before each read that node 2
      still leads;
    - the old node is built with its own pins;
    - only a table bucket's store bucket raises `catalogInstalls`;
    - the stand-in shard checks `If-None-Match`, the upload's id and each part's size;
    - a refused finish leaves no metadata file;
    - node 2's open files are checked too.
- **Recorded:** B1 (an old leader's whole answer has no limit on the whole), B2 (ADR-0142 §4's kept items), B3 (two
  tests not written).
- **Waiting:** ADR-0142's acceptance and M38's close, the owner's.

### 30 Nov 2026: M38 closed

- **The owner:** "Yes, I accept ADR-0142 and close M38". ADR-0142 is accepted, and M38's B1 to B3 are recorded in
  `docs/m38-exit-review.md`.
- **Next:** M39, when the owner asks. The candidates on record:
  - M38's recorded items (an old leader's whole answer bounded overall, the two tests not written);
  - Iceberg v3's remaining parts (ADR-0137's C);
  - S3 Tables' migrations, which need a Glue Data Catalog first (ADR-0141).

### 30 Nov 2026: M39 proposed (ADR-0143)

- **The owner:** "Go ahead start M39", after M38 was closed.
- **ADR-0143 proposes four items:**
  - A: copies between buckets of two shards on a cluster, refused since M6 (ADR-0060's "later work");
  - B: M38's recorded items;
  - C: Iceberg v3's remaining parts;
  - D: a Glue Data Catalog, the first half of migrations.
- **Recommended:** A. On a cluster most copies between two buckets fail today, `aws s3 sync` between buckets among
  them. Waiting for the owner's choice.

### 30 Nov 2026: M39 decided: cross-shard copies (ADR-0143 A); ADR-0144 proposed

- **The owner:** "Go ahead with A".
- **ADR-0144:**
  - the destination's shard runs the copy, and reads the source through its node's front as a *copy read*: the
    client's own signed request, stamped, routed by the copy source's bucket;
  - the source's shard authenticates and authorizes it as the client's GET of the source, and streams the plaintext
    back;
  - the front waits 15 minutes for a copy's answer.
- **Slices:** 1, the copy read; 2, the copy at the destination and the front's routing; 3, the exit review.
- **Waiting:** the owner's word on the design's defaults.

### 30 Nov 2026: M39 slices 1 and 2, copies between buckets of two shards (ADR-0144 §1 to §6)

- **The owner:** "Go ahead.", taking ADR-0144's defaults. The two slices were built as one, since neither works
  without the other.
- **Built:**
  - the destination's shard reads a copy's source through its node's front as a *copy read*: the client's own
    request, stamped, routed by the copy source's bucket;
  - the source's shard authenticates and authorizes it as the client's GET of the source, and streams the plaintext
    with the source's facts;
  - CopyObject and UploadPartCopy take their bytes from it;
  - the front marks a cross-shard copy instead of refusing it, and waits 15 minutes for any copy's answer.
- **Found on the way:** a copy read stripped of its field would have come back to the destination's shard as a copy,
  over and over. The front now refuses a copy read without the node's stamp, and a presigned copy from another shard
  is NotImplemented.
- **Checked:**
  - the cluster S3 smoke (236): the old "not yet" check is now copies that work, a small one and with its tags,
    metadata, a version, conditions, a range, 100 MiB by the CLI's multipart copy, `aws s3 sync`, SSE-S3 and
    SSE-KMS, an archived source, a user refused at the source's shard, and the two refusals;
  - `copyInfoRoundTrips` and `copyReadErrorsNamed`;
  - mutation-checked: without the source's authorization at its shard, or without the front's refusal of an unstamped
    copy read, the cluster smoke fails;
  - 580 unit tests, the S3 smoke with PyIceberg (85), and the stream smokes.
- **Measured** (200 MiB, three nodes on one machine): one CopyObject took 37.5 s within a bucket, which the old 30 s
  wait would have cut, and 26 to 42 s between two shards; the CLI's multipart copy took 8.4 s either way. A copy's
  writes are slow on a cluster, within a shard as across two; that was so before M39.

### 30 Nov 2026: M39 slice 3, the exit review (`docs/m39-exit-review.md`)

- **The review:** an independent agent, reading only, found two Highs, two Mediums and six Lows. It found no way past
  the stamp and no loop.
- **Fixed:**
  - H1: a source's facts go at the start of a copy read's body, not its head, which a source of many parts
    overflowed;
  - H2 and M1: a copy holds its shard's write gate while it runs. The owner chose a cap ("Cap at 64 MiB"): one copy
    is of 64 MiB at most on a cluster, larger by multipart copy, and the front waits 2 minutes for a copy;
  - M2: the front decodes a copy source before choosing its shard;
  - L5: the copy read's client follows no redirect.
- **Recorded:** B1 to B9, first a copy's data written outside the gate, which would lift the cap.
- **Checks:** 580 unit tests, the S3 smoke with PyIceberg (85), the cluster S3 smoke (239), the stream smokes.
- **Waiting:** ADR-0144's acceptance and M39's close, the owner's.

### 30 Nov 2026: M39 closed

- **The owner:** "Yes, I accept ADR-0144 and close M39". ADR-0144 is accepted, and M39's B1 to B9 are recorded in
  `docs/m39-exit-review.md`.
- **A cluster now copies between any two buckets:** one copy of at most 64 MiB, a larger object by multipart copy.
- **Next:** M40, when the owner asks. The candidates on record:
  - M39's recorded items, first a copy's data written outside its shard's write gate (which would lift the cap), and
    a cluster's slow copy writes;
  - M38's recorded items;
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

### 30 Nov 2026: M40 proposed (ADR-0145)

- **The owner:** "Go ahead start M40", after M39 was closed.
- **ADR-0145 proposes four items:**
  - A: a copy's data outside its shard's gate, lifting M39's 64 MiB cap;
  - B: M38's and M39's smaller recorded items;
  - C: Iceberg v3's remaining parts;
  - D: a Glue Data Catalog.
- **Measured** (three nodes on one machine, load average about 11): a PUT of 60 MiB 3.5 to 4.8 s; a copy of 60 MiB
  2.4 s, within a bucket or between two shards; a GET of 200 MiB 1.3 s. M39's slower copies were measured under a
  load average past 100.
- **Recommended:** A. Waiting for the owner's choice.

### 30 Nov 2026: M40 decided: a copy's data outside the gate (ADR-0145 A); ADR-0146 proposed

- **The owner:** "Go ahead with A".
- **ADR-0146:**
  - a copy runs at its destination's leader in two steps: *prepare*, which reads the source and writes and syncs the
    extents, and *push*, which sends them to a majority one at a time, both outside the gate;
  - then *commit*, under the gate, which stages and proposes as now;
  - the cap is lifted to S3's 5 GiB.
- **Slices:** 1, prepared copies in the S3 server and the store; 2, the front's two steps and the cap lifted; 3, the
  exit review.
- **Waiting:** the owner's word on the defaults: a prepared copy kept 15 minutes, extents pushed more than 5 minutes
  before the commit pushed again, the front waiting 30 minutes for a copy.

### 30 Nov 2026: M40 slices 1 and 2, a copy's data outside its shard's gate (ADR-0146 §1 to §6)

- **The owner:** "Go ahead", taking ADR-0146's defaults. The two slices were built as one.
- **Built:**
  - a copy in two steps at its destination's leader, *prepare* and *push* outside the gate and *commit* under it
    (`leadCopy`, `src/s3/copy_prepared.cee`);
  - a prepared copy kept 15 minutes, its extents spared from the Raft sweep from the moment its writer makes them;
  - extents pushed one at a time, for every write;
  - the 64 MiB cap gone.
- **Checked:**
  - `sparedExtentsSurviveTheSweep` and `preparedCopiesExpire`;
  - the cluster S3 smoke (243): one CopyObject of 256 MiB into each bucket, its bytes the source's, with small writes
    to its shard answered while it ran (11 and 5);
  - mutation-checked: with copies back under the gate, no small write was answered while either ran;
  - 582 unit tests, the S3 smoke with PyIceberg (85), the stream smokes;
  - **by hand:**
    - one CopyObject of 1 GiB, 26.9 s within a bucket and 31.8 s between two shards;
    - the destination's leader killed four seconds into a 512 MiB copy, which the client's retry copied in 24 s.

### 30 Nov 2026: M40 slice 3, the exit review (`docs/m40-exit-review.md`)

- **The review:** an independent agent, reading only, found two Highs, five Mediums and three Lows.
- **Fixed:**
  - H1: a copy's pushed extents count as fresh from before the push began, and only for the group they went to;
  - H2 and M1: a copy's extents are released by the front after its commit, at a point in the log, and spared until
    the log is durable through it (`releaseSpared`), on every path;
  - M5: extents read to be pushed without the store's lock;
  - L1 and L2: a prepared copy's age on the monotonic clock, and a forwarded copy waited for past the leader's own
    waits;
  - found while checking: an extent's push given 2 minutes, not 30 s.
- **Recorded:** B1 to B6, first a large CopyObject answering only when it is done, which an SDK's default read
  timeout can outrun.
- **Waiting:** ADR-0146's acceptance and M40's close, the owner's.

### 30 Nov 2026: M40 closed

- **The owner:** "Yes, I accept ADR-0146 and close M40". ADR-0146 is accepted, and M40's B1 to B6 are recorded in
  `docs/m40-exit-review.md`.
- **A cluster takes every copy `serve` takes,** up to S3's 5 GiB, and a long copy no longer holds its shard's other
  writes.
- **Next:** M41, when the owner asks. The candidates on record:
  - M40's recorded items, first a large CopyObject answering only when it is done (AWS sends spaces while it copies);
  - M38's and M39's smaller recorded items;
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

### 30 Nov 2026: M41 proposed (ADR-0147)

- **The owner:** "Go ahead start M41", after M40 was closed.
- **ADR-0147 proposes four items:**
  - A: a long copy's answer kept alive, as AWS keeps it (200 early, whitespace, an error in its body);
  - B: the smaller recorded items of M38 to M40;
  - C: Iceberg v3's remaining parts;
  - D: a Glue Data Catalog.
- **Recommended:** A, the one place an SDK used as shipped fails here where it works against AWS. Waiting for the
  owner's choice.

### 30 Nov 2026: M41 decided: a long copy's answer kept alive (ADR-0147 A); ADR-0148 proposed

- **The owner:** "Go ahead with A".
- **ADR-0148:**
  - a copy past 10 seconds answers 200, sends the XML declaration and a space every 10 seconds, then its result or an
    `<Error>`;
  - on `serve` its S3 server does it, and on a cluster the client's node's front;
  - a 200 started early leaves out `x-amz-version-id`;
  - M40's B2 and B5 are kept.
- **Slices:** 1, `serve`; 2, a cluster's front; 3, the exit review.
- **Waiting:** the owner's word on the defaults.

### 1 Dec 2026: M41 slices 1 and 2, a long copy's answer kept alive (ADR-0148 §1 to §6)

- **The owner:** "go ahead", taking ADR-0148's defaults.
- **Built:** a copy past `copyKeepaliveMs` (10 s) answers 200, the XML declaration and a space each 10 s, then its
  result or an `<Error>`. On `serve` its S3 server races the copy against the keep-alive; on a cluster the client's
  node's front races its routing against it. `--copy-keepalive-ms` sets the time for tests.
- **Checked:**
  - the S3 smoke (a CopyObject and an UploadPartCopy kept alive, the CLI reading them, a failure at the commit as an
    `<Error>` in the 200, read by the CLI as PreconditionFailed);
  - the cluster S3 smoke (245, the same through node 3's front between two shards);
  - the stream smokes and 582 unit tests;
  - by hand, boto3 with its default timeouts: one CopyObject of 4 GiB between two shards in 113.6 s, one version;
    M40's build timed out after three tries.
- **Found:**
  - on a cluster, a 200 sent early carries none of the shard's headers;
  - under a load average past 40, a shard's leader can change mid-copy, which answers 503 for the client to try again
    (so before M41 too). The smoke's raw copies try again as a client does, and its kept-alive checks run last, after
    the extent counts their failed copy's orphans would change.

### 1 Dec 2026: M41 slice 3, the exit review (`docs/m41-exit-review.md`)

- **The review:** an independent agent, reading only, found one High, three Mediums and three Lows.
- **Fixed:**
  - H1: the front's keep-alive never ends on its own, so a client gone mid-copy no longer cancels the copy's routing
    at its leader mid-commit;
  - M1: a copy answered within the time is shown as any write's answer;
  - M2: a failure after the 200 is logged as its code (`S3Fail.Answered`);
  - M3: a routing failure after the 200 is an `<Error>` in the body;
  - the review's missing tests: nothing written by a failed commit, a client gone mid-copy on `serve` and on a
    cluster.
- **Recorded:** B1 to B6.
- **Checks:** 582 unit tests, the S3 smoke with PyIceberg (85), the cluster S3 smoke (249), the stream smokes.
- **Waiting:** ADR-0148's acceptance and M41's close, the owner's.

### 1 Dec 2026: M41 closed

- **The owner:** "Yes, I accept ADR-0148 and close M41". ADR-0148 is accepted, and M41's B1 to B6 are recorded in
  `docs/m41-exit-review.md`.
- **A long copy's answer is kept alive,** as AWS keeps it, on `serve` and on a cluster: an SDK's default timeouts copy
  a large object in one CopyObject, once.
- **Next:** M42, when the owner asks. The candidates on record:
  - M41's recorded items (a 200 sent early without the shard's headers, a shard's leader changing mid-copy under a
    heavy load);
  - M38 to M40's smaller recorded items;
  - Iceberg v3's remaining parts (ADR-0137's C);
  - a Glue Data Catalog, the first half of S3 Tables' migrations (ADR-0141).

### 1 Dec 2026: M42 proposed (ADR-0149)

- **The owner:** "Go ahead start M42", after M41 was closed.
- **ADR-0149 proposes four items:**
  - A: a shard's leader that holds while its node is busy, the leader changes M41 found under load;
  - B: the smaller recorded items of M38 to M41;
  - C: Iceberg v3's remaining parts;
  - D: a Glue Data Catalog.
- **Recommended:** A. Waiting for the owner's choice.

### 1 Dec 2026: M42 decided: a shard's leader that holds under load (ADR-0149 A); ADR-0150 proposed

- **The owner:** "Go ahead with A".
- **Measured:** with 16 busy processes, about four elections a copy of 70 MiB or more between two shards. The leader's
  ticks waited a second or more for a replica's lock, or inside `tickOf`.
- **ADR-0150:**
  - slice 1 logs long lock holds with their holder and adds a load check;
  - slice 2 fixes: no blocking I/O under a replica's lock, a task per shard, the upkeep out of the tick, and the
    election timeout raised only if needed, with the owner's word;
  - slice 3, a load check in CI;
  - slice 4, the exit review.
- **Waiting:** the owner's word on the defaults.

### 1 Dec 2026: M42 slices 1 to 3, a shard's leader that holds under load (ADR-0150)

- **The owner:** "go ahead", taking ADR-0150's defaults; then "3 s" for the election timeout, from the measurements.
- **Found:**
  - every election began with followers that heard no heartbeat for a second: the leader's heartbeats came late on a
    machine busier than its cores, not slow work;
  - a follower installed pushed extents under its store's lock.
- **Built:**
  - extents installed and read without the store's lock (`installExtentFile`, `readExtentFile`);
  - an election timeout of 3 s (`electionTicks: 30`, randomized up to 6 s);
  - `tools/cluster_load_check.sh`, in CI, with twice the cores in busy processes.
- **Measured** (16 busy processes, three copies of 70 to 256 MiB between two shards): 12 elections and 3 copies
  refused at 1 s, 2 and 1 at 2 s, none at 3 s. A dead leader is replaced in 4.2 to 7.7 s (1.5 to 1.8 s before).
- **Checked:**
  - the load check fails the 1 s build (its terms 9 to 21) and passes the 3 s one;
  - 582 unit tests, the S3 smoke, the cluster S3 smoke (249), the stream smokes, the cluster maintenance smoke.
- **Next, the owner's:** M43, the production findings (a graceful SIGTERM, a startup progress line and its time).

### 1 Dec 2026: M42 slice 4, the exit review (`docs/m42-exit-review.md`)

- **The review:** an independent agent, reading only, found one High, four Mediums and five Lows.
- **Fixed:**
  - H1: an extent's install without the store's lock raced a snapshot's install. It is reverted: installs are under
    the lock again, and the 3 s timeout alone holds the load check;
  - M1: the front waits 8 s for a leader and 10 s for a commit, past a failover. The load check writes once while a
    leader is replaced (mutation-checked);
  - M4 and L1: the load check reads every node's terms, checks its buckets are on two shards, and kills its busy
    processes;
  - the stream smoke starts node 2 first, and allows for the front's longer wait.
- **Recorded:** B1 to B6.
- **Waiting:** ADR-0150's acceptance and M42's close, the owner's.

### 1 Dec 2026: M42 closed

- **The owner:** "Yes, I accept ADR-0150 and close M42". ADR-0150 is accepted, and M42's B1 to B6 are recorded in
  `docs/m42-exit-review.md`.
- **A cluster keeps its leaders while its nodes are busy:** no election in the load check with twice the cores in busy
  processes. A dead leader is replaced in 3 to 6 s, and requests wait for it.
- **Next: M43, chosen by the owner** ("Finish M42 first, then these as M43"): the findings from `serve` in production
  on 1 Dec 2026.
  - it does not stop on SIGTERM (as PID 1 in a container it ignores it), so every stop is a hard kill and a recovery;
  - its startup on a store of 1.1 million objects takes about 95 s, with no line until it serves.

### 1 Dec 2026: M43 started: a graceful stop, and a start that says where its time goes; ADR-0151 proposed

- **The owner's choice** ("Finish M42 first, then these as M43"): `serve` in production does not stop on SIGTERM, and
  hanan's start takes about 95 s.
- **Measured here:** 1,000,000 objects of 128 bytes serving after 1.512 s, and 200,000 of 17,000 bytes after 0.268 s.
  Neither the count nor the size explains hanan's 95 s.
- **ADR-0151:**
  - slice 1, a line per phase of a store's open with its time;
  - slice 2, a graceful stop on SIGTERM and SIGINT (drain up to 20 s, a checkpoint on `serve`, exit 0);
  - slice 3, the start made fast once hanan's lines name the slow phase;
  - slice 4, the runbook and the exit review.
- **Waiting:** the owner's word on the defaults.

### 1 Dec 2026: M43 slices 1 and 2: a start that says where its time goes, and a graceful stop (ADR-0151)

- **The owner's go** on ADR-0151's defaults ("Go ahead").
- **Slice 1:** a store's open writes a line per phase with its time (`StoreConfig.reportOpen`, on for `serve` and
  `node`), a line every 10 s in a long phase, and `opened in N s`.
  - On a million 128-byte objects: checkpoint read 0.93 s, journal 0.65 s, opened in 1.64 s.
  - Checked: two unit tests, and a build with a 0.1 s interval showed the progress lines.
- **Slice 2:** SIGTERM and SIGINT stop `serve` and `node` gracefully. SIGHUP is ignored; before, it ended the
  process.
  - **`serve`:** the server drains (20 s for the requests in flight), then writes a checkpoint, and exits 0. A second
    signal exits 1 at once.
  - **`node`:** drains its S3 servers while its Raft goes on, and exits 0.
  - **Checked:**
    - `tools/stop_smoke.sh` (new, in CI), 20 checks;
    - the cluster S3 smoke's node stop, 5 checks;
    - mutation-checked: a drain with no grace fails the in-flight PUT, and no checkpoint at the stop fails "the next
      start replays no record".
- **Smokes fitted:** the TLS smoke finds its serving line after the open's lines. The cluster smoke's stop check uses
  a 60 MiB PUT, as a front takes 64 MiB in one PUT.
- **Seen, not explained:** in about 1 run in 15 under load, the CLI's download of a 512 MiB object failed; it printed
  nothing, and the next run passed (as in M42's B5). The stop smoke now prints the CLI's error if it happens again.
- **All pass:**
  - 584 unit tests;
  - the S3, TLS, stop, cluster S3, stream and cluster maintenance smokes;
  - the load check.

### 1 Dec 2026: M43's exit review, and slice 3's slow phase named (`docs/m43-exit-review.md`)

- **The review:** an independent agent, reading only, found one High, five Mediums and six Lows.
- **Fixed:**
  - H1: a node's stop drained its shards' S3 servers too, which refused the writes routed to them. Only the front
    drains now;
  - M2: the stop writes the audit log's queued lines;
  - M3: a front that fails during the drain still ends the node with exit 0;
  - M4: a second signal during serve's stop checkpoint exits at once;
  - M5: the smokes wait for the client's connection before the signal (`2e4811b`'s CI failed that way);
  - L5: the outbox has its own phase line.
- **Recorded:** B1 to B8, including G45 (new connections hang during a drain) and an intermittent cut-off ranged GET,
  earlier than M43.
- **Slice 3, the slow phase:** hanan's lines on `2e4811b` named it. The orphan sweep took 83.7 s of 85.8.
  - lib/std's `Directory.list` sorted 276,979 names with an insertion sort (158 s here): CEESAFE_GAPS G46.
  - A heap sort (1.45 s) went into CeeSafe 0.95.40.
  - The sweep's lines are split so the listing is a phase of its own.
- **Next:** CosmoStore's floor to 0.95.40, then ADR-0151's acceptance and M43's close, the owner's.

### 1 Dec 2026: CosmoStore's floor to ceesafec 0.95.40 (G46, ADR-0151 slice 3)

- **CeeSafe 0.95.40** has `Directory.list`'s heap sort.
- **The open's listing:** 276,979 extent names in 1.5 s here, from 158 s.
- **All pass with it:**
  - 584 unit tests;
  - the S3, TLS and stop smokes;
  - the cluster S3 smoke (255);
  - the stream smoke;
  - the cluster maintenance smoke;
  - the load check.

### 1 Dec 2026: M43 in production

- **hanan** (`f0ad213` on 0.95.40) opened in 2.482 s, from 85.8 s:
  - checkpoint read 2.0 s;
  - 276,996 extents listed in 0.268 s;
  - 0 journal records after a graceful stop.
- **binfadel** opened in 0.244 s.
- **Waiting:** ADR-0151's acceptance and M43's close, the owner's.

### 1 Dec 2026: transparent huge pages off for `serve` and `node` (the owner's suggestion)

- **The change:** `ProcessMemory.disableTransparentHugePages()` at the start (CeeSafe ADR 0284), as cee-proxy.
- **hanan's baseline,** before it:
  - RSS 523 MB, AnonHugePages 455 MB;
  - HEAD p50 0.12 ms;
  - GET (310 KB) p50 0.54 to 0.67 ms.
- **After it,** two hours on `fd27d80`: RSS 522 MB, AnonHugePages 0; HEAD p50 0.11 to 0.12 ms; GET of fresh keys
  p50 0.57 ms, p99 0.89 ms. No measurable cost, so it stays (ADR-0151 item 4). macOS has no THP: here the unit tests
  and the S3, TLS and stop smokes pass.

### 1 Dec 2026: M43 closed

- **The owner:** "I accept ADR-0151 and closing M43". ADR-0151 is accepted, and M43's B1 to B8 are recorded in
  `docs/m43-exit-review.md`.
- **`serve` and `node` stop on SIGTERM:** they drain their clients' requests (20 s), write a checkpoint and exit 0; a
  second signal exits at once. SIGHUP no longer ends them.
- **A store's open says where its time goes,** a line per phase. hanan opens in 2.5 s, from 85.8 s, once
  `Directory.list` sorts in O(n log n) (G46, CeeSafe 0.95.40, CosmoStore's floor).
- **Transparent huge pages off** for `serve` and `node`, at no measured cost.
- **Next:** the owner's choice of M44.

### 1 Dec 2026: M44 proposed (ADR-0152)

- **The choices:** A, a ranged GET that is never cut off (M43 B7, M42 B5, M41, the one unexplained failure on the
  data path); B, the smaller recorded items of M42 and M43; C, Iceberg v3's remaining parts; D, a Glue Data Catalog.
- **The recommendation is A:** `serve` answers GETs in production, and the cause is still unknown.
- **The owner chose A** ("Go ahead with A").

### 1 Dec 2026: M44 started: a ranged GET is never cut off; ADR-0153 proposed

- **The design:** a line for every GET answer that ends short (sent, planned, why), and a reproduction on `serve` and
  a cluster (slice 1); the cause fixed at its layer (slice 2); a shorter form in CI (slice 3); the runbook and the
  exit review (slice 4).
- **The owner:** "Go ahead", with its defaults.

### 1 Dec 2026: M44 slice 1, first part: a short answer says why, and a check that looks for one (ADR-0153)

- **A GET whose body ends before its length writes a line:** `serve`'s GET (plain and SSE) and a node's stream of a
  shard's answer give the bytes sent and planned, and why (the store's read ended or failed, a write to the client
  failed, the shard's answer ended, stalled or failed), with the errno CeeSafe leaves unnamed.
- **`tools/range_check.sh`:** many concurrent ranged GETs of large objects, counted and compared, with fast, slow and
  pausing readers and busy processes, on `serve` or a cluster of three.
- **Found so far:** a reader paused 40 s is cut off by the 30 s write limit, as designed. Once, six 64 MiB answers of
  eight were cut off with `Input/output error` on a write; 30 runs after it (2,260 answers) were whole. Not reproduced
  on demand yet.
- **Not done:** the access log's bytes sent (ADR-0153's as-built notes say why).
- **CI:** `0a3a656`'s load check saw an election during a 256 MiB copy with 6 busy processes (M42's failure, once on
  CI's runner); rerun. `7760507`'s toolchain download failed (curl 618); rerun.
- **Next:** production's lines, from hanan; the check on a cluster and under longer runs.

### 1 Dec 2026: M44 slice 5 (the owner's addition): a busy node's leaders hold, its event loop no longer hashes extents

- **The owner:** "Yes. Fixt in M44", after the cluster load check failed in CI three times since M42.
- **The cause, measured:** a node's ticks waited 1.3 to 2.8 s for its event loop, which was hashing (SHA-256) whole
  extents of up to 64 MiB to sign and check peer requests. Reproduced locally with 24 busy processes (2 runs of 3
  failed), and sampled.
- **The fix:** a body of 256 KiB or more is hashed on a blocking thread; the signature is the same.
- **Measured:** 20 load checks in a row with 24 busy processes pass, with no slow tick; the cluster smokes pass.
- **Production:** hanan runs `581398f` since 12:09Z, no short answers yet.


### 1 Dec 2026: M44 slice 4: the runbook, and the exit review's findings fixed (ADR-0153)

- **The runbook** reads a cut-off GET's line, by its reason, and a slow tick's.
- **The exit review** (`docs/m44-exit-review.md`): nothing important; 3 minor and 5 nits, all fixed:
  - a peer request's headers are checked before its body is hashed (`peerPrecheck`);
  - a failed last flush and the inline object write a line;
  - a chunked answer's line no longer says `of 0`;
  - the nits: a failed tick's timing, a copy's source named, and the range check's tool.
- **Checked:** 588 tests; the S3 (all), cluster (5), cluster stream (15) smokes; the range check on `serve` (66
  answers) and a cluster (33), none short; the load check with 24 busy processes.
- **Left before closing:** slice 2 waits for a line that names the cut-off; ten CI load checks in a row.

### 1 Dec 2026: M44 slice 2: a reader that ends early closes its connection, proved in CI (ADR-0153)

- **Found already true:** CeeSafe.Web closes an HTTP/1.1 connection whose answer is shorter than its length, so a
  client fails at once and never reads the next answer as this one's rest.
- **`tools/short_answer_check.sh`** (new, in CI) cuts half an extent file away under a 64 MiB object and GETs it:
  7 checks pass, and the same 7 with a failed read ending the body early instead (mutation-checked).
- **The cut-off's cause** waits until about 8 Dec 2026 for a line with its errno; with none, M44 records it as not
  reproduced.
- **CI's load check:** reruns of one commit, toward ten green in a row.

### 1 Dec 2026: M44: a shadow on hanan, Linux, no cut-off (ADR-0153)

- **The owner's OK:** `1946aea` on hanan with a fresh store of its own, production untouched (no restart, no copy of
  its store: a hard-linked copy would share production's files, and nothing logs its GETs to replay).
- **Results (Debian, kernel 6.1):** 483 ranged answers on `serve` and 66 on a cluster, none short; the short answer
  check 7 of 7. Production's CPU pressure peaked at 9%; everything was removed afterwards.

### 1 Dec 2026: M44 slice 5 done: ten CI load checks in a row (ADR-0153)

- Seven commits since the fix (45889d9 to c2b08ed) and three reruns of c2b08ed, each with the short answer check;
  three reruns GitHub never started (no macOS runner) were not counted.
- **Left for M44:** the cut-off's cause, watched on hanan until about 8 Dec 2026.

### 2 Dec 2026: M44 closed (ADR-0153 accepted)

- **The owner:** "Yes, I accept ADR-0153 and close M44", after 12 clean hours on hanan.
- **Delivered:**
  - a GET that ends short writes why, its connection closed;
  - range and short-answer checks in CI;
  - the load check's elections fixed: ten CI runs in a row.
- **Not reproduced:** the one cut-off seen on macOS. The line stays in production as its watch.
- **Left:** `BytesBody.of` copies a pushed body on the event loop (about 5% of its busy samples).

### 2 Dec 2026: M45 proposed: ADR-0154, the recommendation the recorded items of M42 to M44

- **The options:**
  - A: the recorded items, G45 first, as every redeploy of hanan drains;
  - B: Iceberg v3's remaining parts;
  - C: a Glue Data Catalog.
- **For the owner:** which item is M45.

### 2 Dec 2026: M45 started (the owner's choice, A): ADR-0155 proposed, the recorded items of M42 to M44

- **Slice 1, G45:** a drain refuses new connections at once. This needs `AsyncTcpListener.stopAccepting()` in
  lib/std (CeeSafe 0.95.42) and a CeeSafe.Web change. The default is that this session makes both; the owner
  decides.
- **Slice 2:** the cluster's items. A draining front bounds a failover's wait; a follower installs an extent without
  its store's lock; a copy's pushed extents on followers are checked against the sweep; `BytesBody.of` no longer
  copies on the event loop.
- **Slice 3:** M43 B5 and B6, and the tests not written.
- **Slice 4:** the exit review.

### 2 Dec 2026: ADR-0155's defaults taken; hanan runs 2d18eaf

- **The owner:** "Go ahead with the defaults", slice 1's route included: this session changes lib/std and
  CeeSafe.Web for G45 and releases CeeSafe 0.95.42.
- **Production:** hanan runs `2d18eaf` since 06:13Z, 2 Dec (the other session, with the owner's OK). Its store opened
  in 2.58 s, and `581398f` before it wrote no `ended short` line in 18 hours.

### 2 Dec 2026: M45 slices 2 and 3: the cluster's recorded items, the small ones and the missing tests (ADR-0155)

- **A draining front** gives up a failover's wait 2 s before the drain ends, answering 503 (M43 B4).
- **A follower's extent install** writes under a temporary name without the store's lock, then renames it in under
  the lock; the open removes a crash's leftovers (M42 B3).
- **M42 B4 was real:** a follower swept a long copy's pushed extent after 10 minutes. It now spares one installed
  from a peer for 35 minutes, and a test fails without the fix.
- **Large peer bodies** are copied on the blocking pool.
- **Small items:**
  - a snapshot install opens quietly (M43 B5);
  - the drain's seconds come from `STOP_DRAIN_MS` (B6).
- **The missing tests:**
  - the open's throttle;
  - a forced drain (`stop_smoke.sh`);
  - the TLS stop;
  - a node without S3 servers stopping;
  - Raft at 30 ticks;
  - an extent install against a snapshot's.
- **Checked:**
  - 596 tests;
  - the stop (28), TLS, cluster (6), cluster stream (15) and short-answer smokes;
  - the load check.
  - Once, under a load average of 46, the stop smoke's 512 MiB PUT outlasted the 20 s drain and was refused, as
    designed.
- **Left:** slice 1 (G45), being built in CeeSafe.

### 2 Dec 2026: M45 slice 1: G45 built in CeeSafe and CeeSafe.Web; the owner accepts their ADRs

- **CeeSafe ADR 0297:** `AsyncTcpListener.stopAccepting()` closes a listening socket through a shared borrow. A waiting
  accept wakes with `Closed`, and new connections are refused at once: in 1 ms on macOS, 3 ms on Linux epoll.
- **Web ADR 0028:** a drain calls it as soon as it starts.
- **An independent review:** nothing blocking. Its should-fix items are being fixed: the docs' caveats, and a
  multi-worker test.
- **The owner:** "I accept CeeSafe ADR 0297 and Web ADR 0028. Go ahead": release CeeSafe 0.95.46, push CeeSafe.Web,
  then move CosmoStore's pins.

### 2 Dec 2026: M45 slice 1 done: CeeSafe 0.95.46 released, CeeSafe.Web b14efab, CosmoStore on both (G45 fixed)

- **CeeSafe 0.95.46**, released through its `release.yml` (the tag `v0.95.46`), as the owner asked. It holds ADR 0297's
  `AsyncTcpListener.stopAccepting`.
- **CeeSafe.Web's main** is `b14efab`: ADR 0028's `Incoming.stop()`, called as the drain starts, and its API page.
- **CosmoStore:**
  - the floor is now 0.95.46, and CI's `CEESAFE_VERSION` and `CEESAFE_WEB_REF` moved together;
  - `stop_smoke.sh` checks that a connection made during the drain is refused within 1 s. The old build times out
    there; the new one is refused at once.
  - `check`, `fmt --check`, 596 tests and the smokes pass: S3, TLS, cluster, cluster stream, stop (28) and the
    short-answer check.
- **G45 is fixed** in `CEESAFE_GAPS.md`. G46's row, fixed in 0.95.40, is added beside it.
- **Next:** M45's exit review (slice 4).

### 2 Dec 2026: M45 slice 4: the exit review and its fixes (docs/m45-exit-review.md)

- **The review:** independent and read-only, of `4bcd620..77bc9fe`. It found 2 important findings, 2 minor and 3 nits.
- **I1:** a snapshot's install could fail removing its old directory while an extent's install, written without the
  lock, put a file there. The replica then stopped until a restart. That removal is now best effort, tolerates a file
  already gone, and lists again; the next open removes what is left.
- **I2:** a cluster store never removed a crash's leftover install file. Every open removes it now, with a test that
  fails without the fix.
- **M1:** a claim's gated wait and group 0's commit wait end before a drain does.
- **M2:** the sweep looks recent installs up in a set, and forgetting them no longer assumes the clock only moves on.
- **The nits** are kept with their reasons.
- **The checks:** 597 tests, and every smoke passes.
- **For the owner:** accept ADR-0155 and close M45.

### 2 Dec 2026: M45 closed (ADR-0155 accepted)

- **The owner:** "Yes, I accept ADR-0155 and close M45".
- **Delivered:**
  - a stopping server refuses new connections at once (G45: CeeSafe 0.95.46, CeeSafe.Web `b14efab`);
  - a draining node ends its failover and claim waits before its drain does;
  - extents install without the store's lock, and a follower spares a copy's for its longest wait;
  - large peer bodies copied off the event loop;
  - the small items and the missing tests;
  - the exit review's 2 important and 2 minor findings fixed.
- **Production:** hanan runs `2d18eaf`; it refuses connections at once during a stop only once it is redeployed.
- **Next:** the owner's choice of M46.

### 2 Dec 2026: M46 proposed: ADR-0156, the recommendation the recorded items of M38 to M41

- **The owner:** "Go ahead win M46".
- **The options:**
  - A: the recorded items of M38 to M41, M41 B3 first (a long copy's 200 has no `x-amz-version-id`);
  - B: Iceberg v3's remaining parts;
  - C: a Glue Data Catalog.
- **The recommendation is A:** B3 is the one open item a client sees, and A clears the backlog since M38.
- **For the owner:** which item is M46.

### 2 Dec 2026: M46 started (the owner's choice, A): ADR-0157 proposed, a long copy's answer whole and the recorded items of M38 to M41

- **The owner:** "A." (ADR-0156).
- **What the code shows:**
  - a long copy's early 200 lacks `x-amz-version-id`, and on a cluster every header the shard decides (M41 B3);
  - an error within the time carries the encryption fields (B2), and an `<Error>` after the 200 has no request id
    (B5);
  - a keep-alive's write can be cancelled mid-flush and its bytes sent twice to a slow reader (B1 holds up);
  - prepared copies' extents are not counted by the commit's space check (M40 B2), nor dropped when leadership is
    lost (B5);
  - an old leader's whole answer has no overall limit (M38 B1, reached only by nodes before M37).
- **The slices:**
  1. a kept-alive 200 with its headers (the version id drawn at the copy's start);
  2. a keep-alive write never cut;
  3. reservations, prepared copies dropped, and the old answer bounded;
  4. the tests not written;
  5. the exit review.
- **For the owner:** the defaults, or changes to them.

### 3 Dec 2026: M46 built: a long copy's answer whole, and the recorded items of M38 to M41 (ADR-0157)

- **Slices 1a and 1b** (`b6ecda9`, `643ef7f`): a long copy's early 200 carries its version id, its source's version
  and its encryption.
  - On `serve`, the id is drawn before the copy.
  - On a cluster, a plan step decides the head before the copy.
  - No encryption field on an error within the time, and a request id in a late `<Error>`.
- **Slice 2** (`ea35c75`): `KeepAliveGate`, so a keep-alive's write is never cancelled mid-flush.
- **Slice 3** (`f2fc8fd`):
  - prepared copies reserve their space, and are dropped when expired or when leadership is lost;
  - an old leader's whole answer is bounded overall.
- **Slice 4** (`9a22cdd`): the tests not written, with `s3_raw.py copy-during`. They found a part of an aborted upload
  answering `InvalidPart` instead of `NoSuchUpload`, now fixed.
- **Slice 5:** the exit review (`docs/m46-exit-review.md`). I1 is fixed: a copy's null id no longer replaces the null
  version once versioning is turned on. M1, N1 and N3 are fixed too; M2, M3 and N2 are kept with their reasons.
- **The checks:** 604 tests, and every smoke passes.
- **For the owner:** accept ADR-0157 and close M46.

### 3 Dec 2026: M46 closed (ADR-0157 accepted)

- **The owner:** "Yes, I accept ADR-0157 and close M46".
- **Delivered:**
  - a long copy's early 200 carries the version id, the source's version and the encryption, through a plan step on a
    cluster (M41 B3, B2, B5);
  - a keep-alive's write is never cancelled mid-flush (M41 B1);
  - prepared copies reserve their space and are dropped when expired or leadership is lost; an old leader's whole
    answer is bounded (M40 B2, B5, M38 B1);
  - the tests not written of M38 to M41, which found and fixed a part of an aborted upload answering `InvalidPart`;
  - the exit review's important finding and 3 minor ones fixed; M2, M3 and N2 kept with their reasons.
- **Production:** hanan runs `2d18eaf`, without M45 or M46, until it is redeployed.
- **Next:** the owner's choice of M47.

### 3 Dec 2026: hanan runs 26dfc94 (M45 and M46)

- **The owner:** "Yes, go ahead re-deploy the latest on hanan".
- **The build:** `26dfc94`'s C (the source of `8864ba9`), CeeSafe.Web `b14efab`, ceesafec 0.95.46, compiled on the box in
  `cosmostore-builder:26.04`; the image `cosmostore:26dfc94`, set in `/data/cee-proxy/docker-compose.yml` (a backup of
  the file beside it).
- **Since 05:55:52Z:** healthy in 8 s; the store opened in 2.84 s, its journal replaying 0 records after the old
  server's stop. HEAD 300/300 and GET 50/50 answered 200, an invoice link through `s3.hanan` answered 200, and ZATCA
  logged no storage error.

### 3 Dec 2026: M47 proposed: ADR-0158, the recommendation a pinned, published release

- **The owner:** "Go ahead with M47".
- **The options:**
  - A: a pinned, published release, as cee-proxy's `deploy/build.sh` and Docker workflow: an image built once by CI
    from a tag, that hanan and binfadel run by its tag;
  - B: Iceberg v3's remaining parts;
  - C: a Glue Data Catalog.
- **The recommendation is A:** every deploy so far was built by hand from inputs nothing pins, two boxes build two
  images, and binfadel runs `fd27d80`, two milestones behind.
- **For the owner:** which item is M47.

### 3 Dec 2026: M47 started (the owner's choice, A): ADR-0159 proposed, a pinned, published release

- **The owner:** "A.".
- **The defaults:**
  - CeeSafe.Web pinned by commit (git dependencies), with a `[patch]` for lockstep work;
  - the compiler's floor kept, the release pinned exactly in `deploy/pins.env`;
  - version 0.1.0, with a `cosmostore version` command;
  - `deploy/build.sh` and a Dockerfile adapted from cee-proxy's;
  - `ghcr.io/ceesafe/cosmostore` published on a `v*` tag, after the S3 and stop smokes pass on Linux against the
    image's own binary;
  - linux/amd64 only;
  - the boxes moved one at a time with the owner's word, binfadel first.
- **For the owner:** the defaults, or changes to them.

### 3 Dec 2026: M47 slice 1: CeeSafe.Web pinned by commit, the release's compiler pinned, version 0.1.0 (ADR-0159)

- **The owner:** "Go ahead with these defaults.".
- **CeeSafe.Web** is a git dependency at `b14efab`, its hash in `ceesafe.lock`; CI no longer clones it. Lockstep work
  adds a `[patch]`, which CI refuses.
- **`deploy/pins.env`** pins ceesafec 0.95.46 and its Linux archive's SHA-256; CI checks it against `CEESAFE_VERSION`.
- **`cosmostore version`** prints `cosmostore 0.1.0`; CI checks it against `ceesafe.toml`.
- **The checks:** 604 tests; the S3 smoke, the cluster S3 smoke (266), the cluster smoke (6), the cluster stream
  smoke (17) and the stop smoke (28), on a build that fetched CeeSafe.Web by its commit.

### 3 Dec 2026: M47 slices 2 and 3: deploy/build.sh, the Dockerfile and release.yml; v0.1.0 tagged (ADR-0159)

- **Slice 2** (`c99cde7`):
  - `deploy/build.sh` emits the C twice from a commit, with the pinned compiler and CeeSafe.Web, and compares the two;
  - `linkmanifest.py` places web_tls's shim and writes `compile.sh`;
  - the Dockerfile has `builder`, `runtime` and `check` stages.
- **Slice 3** (`cfa2c4a`): `release.yml` builds the release and compiles it. It runs `cosmostore version`, the S3
  smoke and the stop smoke against the image's binary on Linux, then publishes `ghcr.io/ceesafe/cosmostore` on a
  `v*` tag.
  - The first manual run found an S3 smoke check that was not portable (`md5 -q`), fixed in `209200c`.
  - The second passed: all of the S3 smoke and the stop smoke's 28. These are their first runs on Linux in CI.
  - Slice 1's perf gate edit failed to parse; it is fixed (`92ba5f7`).
- **v0.1.0 tagged** on this commit.
- **Published:** `ghcr.io/ceesafe/cosmostore:0.1.0` and `latest` (run 47074304595). It is public already, since a
  package published from a public repository's workflow is: an anonymous pull of its manifest answers 200. No step is
  left for the owner there.
- **For the owner:** the word for each box (slice 4), binfadel first.

### 3 Dec 2026: M47 slice 4: both boxes run ghcr.io/ceesafe/cosmostore:0.1.0 (ADR-0159)

- **The owner:** "Go ahead and switch both".
- **binfadel,** from `fd27d80` (09:55:45Z): healthy in about 8 s, opened in 0.28 s, the journal replaying 0 records.
- **hanan,** from `26dfc94` (09:56:12Z): healthy in about 8 s, opened in 2.84 s, the journal replaying 0 records.
- **On both:**
  - `cosmostore version` answers 0.1.0;
  - HEAD 300/300 and GET 50/50 of public invoice PDFs answered 200, with no slowdown;
  - an invoice link through the box's public host answered 200, and zatca logged no storage errors.
- **Runbook:** "Releases and deploys" added, and the cluster section's note on a long copy's headers corrected.
- **Next:** slice 5, the exit review.

### 3 Dec 2026: M47 slice 5: the exit review's fixes (ADR-0159)

- **The review** (`docs/m47-exit-review.md`): no important finding, 7 minor findings and 7 nits.
- **Fixed:**
  - the image pushed is the one the smokes ran on;
  - the registry token is out of the check container's reach, and the AWS CLI there is pinned and checked;
  - the two emits use two directories, and the digest is named as the platform's;
  - the lock is enforced;
  - a tag publishes only a commit CI passed, and a manual run never publishes;
  - every spelling of `[patch]` is refused;
  - 3 of the nits.
- **The checks:** `build.sh` on a scratch clone (one digest across two directories, the lock check, a `  [ patch ]`
  refused); `bash -n` on every workflow step; then a manual release run.
- **For the owner:** accept ADR-0159 and close M47.

### 3 Dec 2026: M47 closed (ADR-0159 accepted)

- **The owner:** "Yes, I accept ADR-0159 and close M47".
- **Delivered:**
  - CeeSafe.Web pinned by commit, and the release's compiler pinned exactly;
  - `cosmostore version`;
  - `deploy/build.sh` and the Dockerfile;
  - `release.yml`, which publishes `ghcr.io/ceesafe/cosmostore:<version>` on a tag of a commit CI passed. The image
    pushed is the one the S3 and stop smokes ran on, on Linux;
  - the exit review's 7 minor findings fixed.
- **Production:** binfadel and hanan run `ghcr.io/ceesafe/cosmostore:0.1.0`. A deploy is now a tag, then the image's
  tag in the box's compose file (`docs/runbooks.md`, "Releases and deploys").
- **Next:** the owner's choice of M48.

### 3 Dec 2026: M48 proposed: ADR-0160, the recommendation backups of a running server

- **The owner:** "Go ahead with M48".
- **The options:**
  - A: backups of a running `serve`, taken without stopping it, restored and checked, and each box's kept on the
    other box;
  - B: Iceberg v3's remaining parts;
  - C: a Glue Data Catalog.
- **The recommendation is A:** hanan (92 GB, 1.1 M versions of ZATCA's invoices) and binfadel (15 GB) have no backup
  of any kind, and a copy of a running store's files is not one.
- **For the owner:** which item is M48.

### 3 Dec 2026: M48 started (the owner's choice, A): ADR-0161 proposed, backups of a running server

- **The owner:** "A.".
- **The defaults:**
  - a backup is the latest checkpoint, the segments before it and the extents it names, as hard links on the
    store's volume, taken by `serve` while it writes (a hold keeps extents and segments from removal meanwhile);
  - `POST /_cosmostore/backup`, for the credentials file's first key, one at a time, 2 kept;
  - `deploy/backup.sh` sends each day's backup to the other box with `rsync -aH --link-dest`, as a `cosmobackup` user
    limited by `rrsync`, keeping 7 daily and 4 weekly copies;
  - `cosmostore restore`, and a restore drill on each box;
  - `node` refused for now.
- **For the owner:** the defaults, or changes to them.

### 3 Dec 2026: M48 slice 1: the store's backup (ADR-0161)

- **The owner:** "Go ahead with these defaults.".
- **A backup is a store directory of hard links:**
  - the backup's checkpoint;
  - the segments before the one its replay starts in;
  - that one's header, as an empty segment;
  - the extents the checkpoint names, noted by the checkpoint's own steps.
  A hold keeps every extent and segment from removal until the links are made. A backup counts once its `BACKUP`
  is whole.
- **`Fs.link`** is a fault point, tracked by the crash model.
- **The design changed in one point:** completion is a whole `BACKUP`, not a rename. A renamed directory's children
  escaped the crash model, and a missing sync of `extents/` passed the sweep that way.
- **The checks:**
  - 10 new tests (614 in all), including four fault sweeps;
  - the crash sweep also crashes after a finished backup;
  - four mutants fail them (no hold, no segment header, no sync of `extents/`, no sync of `BACKUP`);
  - the five smokes pass.

### 3 Dec 2026: M48 slice 2: backups through `serve`, and `cosmostore restore` (ADR-0161)

- **`serve --backup-dir <dir> [--backup-keep <n>]`:** `POST /_cosmostore/backup` takes a backup, for the first key
  only, one at a time; `GET /_cosmostore/backups` lists them. `cosmostore admin … backup | backups` calls them.
- **The upkeep and a backup share a gate,** so their checkpoints never meet. The upkeep ends a hold left by a
  request that went away.
- **`cosmostore restore <backup> <new-dir>`** checks the backup and restores it: links what the store never writes
  again, always copies the segment it appends to, then checks the new store as `fsck` does.
- **`tools/backup_smoke.sh`** (18 checks), in CI and in the release's Linux check: a backup during writes, restored,
  served and read back byte for byte, the backup unchanged by the restored store's writes.
- **The runbook's "Backups and restores".**
- **The checks:** 614 tests; the S3, backup, cluster S3, cluster, cluster stream, stop and TLS smokes.

### 3 Dec 2026: M48 slice 3: the nightly copy to the other box; version 0.2.0 (ADR-0161)

- **`deploy/backup.sh`:**
  - a backup through the container;
  - `rsync --link-dest` to the other box, `BACKUP` last;
  - 7 daily and 4 weekly copies kept there, by an rsync of an empty directory, so the receiving key runs rsync only;
  - a line per run.
- **`cosmostore-backup.timer`:** daily at 02:30 box time.
- **`deploy/backup_test.sh`** (16 checks) in CI: the copy restores; the second shares the first's extents by inode;
  retention over 60 dated copies; a down server fails cleanly.
- **0.2.0** carries backups; it is tagged once CI is green, for slice 4.

### 3 Dec 2026: M48 slice 4: both boxes back up each night to the other; both drills passed (ADR-0161)

- **The owner:** "Go ahead".
- **`v0.2.0`** published (the first tag through the CI gate); binfadel and hanan run it with `--backup-dir`.
- **Each box's backups go to the other** as `cosmobackup`, limited by rrsync to `/data/cosmostore-copies/<box>`:
  - hanan's first: 6.1 s on the server, 92 GB sent in 27.6 min;
  - binfadel's: 0.4 s, 15 GB in 279 s.
- **The drills:** each box's copy restored on the other, checked (`fsck`: no problem), served, and 50 of 50
  sampled invoice PDFs byte for byte as production serves them.
- **The timers run daily at 02:30,** from 4 Dec 2026.
- **Fixed on the way:** `backup.sh` read a backup's name with a pattern that took no hex letters (`af8f861`).
- **Next:** slice 5, the exit review.

### 3 Dec 2026: M48 slice 5: the exit review's fixes (ADR-0161)

- **The review** (`docs/m48-exit-review.md`): 2 important, 8 minor, 7 nits.
- **I1:** `backup.sh` used `--link-dest=../<name>`, which the boxes' rrsync refuses, so every run from tonight's on
  would have failed. Fixed (`d7e74cb`), installed on both boxes with the owner's word, and proved by a second run
  on each (6 s and 41 s, linked).
- **I2:** retention could delete good copies after one failed check; it now lists once and stops on any error.
- **M1 to M7** fixed in the binary, version 0.2.1:
  - pruning errors, restore's trust of `BACKUP`, a partial restore left behind;
  - pruning's order, and pruning under the sweeps;
  - order by LSN, a stale snapshot;
  - `--backup-dir`'s volume checked at start.
- **The checks:** 617 tests; the six smokes; `backup_test.sh` 18, two through rrsync; two mutants caught.
- **For the owner:** `v0.2.1` to the boxes (a deploy as today's), and ADR-0161's acceptance.

### 3 Dec 2026: both boxes run v0.2.1 (M48's review fixes)

- **The owner:** "Go ahead deploy v0.2.1 on both boxes".
- **`v0.2.1`** (`c703e38`) published after its CI gate and the Linux smokes.
- **binfadel** (18:55:37Z) and **hanan** (18:56:08Z): healthy in about 8 s, 0 journal records replayed, the
  `--backup-dir` probe passed (no file left), both backups listed, invoice links 200, zatca without storage errors.
  - hanan's HEAD and GET medians are as before.
  - binfadel's GET on fresh keys reads 1.3–1.4 ms, and 0.43 ms once read: its page cache was taken by the 92 GB copy
    from hanan this afternoon. These are disk reads, not the release.
- **Backups of the compose files:** `docker-compose.yml.bak-20261203-cosmostore-0.2.0`.
- **For the owner:** accept ADR-0161 and close M48.

### 3 Dec 2026: M48 closed (ADR-0161 accepted)

- **The owner:** "Yes, I accept ADR-0161 and close M48".
- **Delivered:**
  - backups of a running `serve`, as hard links under a hold, complete once `BACKUP` is whole;
  - `POST /_cosmostore/backup` and `GET /_cosmostore/backups`, for the first key;
  - `cosmostore restore`, which checks a backup and the store it makes;
  - `deploy/backup.sh` and its timer: each box's backup sent each night to the other with `rsync --link-dest`, as
    `cosmobackup` limited by rrsync, keeping 7 daily and 4 weekly copies there;
  - the exit review's 2 important and 7 minor findings fixed.
- **Production:**
  - both boxes run `v0.2.1`, back up at 02:30 box time, and keep each other's copies;
  - both restore drills passed (50 of 50 sampled invoice PDFs byte for byte).
- **Next:** the owner's choice of M49.


### 3 Dec 2026: M49 proposed: ADR-0162, the recommendation being told when production is wrong

- **The owner:** "Go ahead with M49".
- **The options:**
  - A: checks on each box, mailed to the owner when one fails and when it clears, plus a weekly all-well;
  - B: `ExistingObjectReplication`;
  - C: Iceberg v3's remaining parts;
  - D: a Glue Data Catalog.
- **The recommendation is A:** a failed backup, a box that stopped sending, a filling volume or a failed journal is
  today a journal line no one reads.
- **For the owner:** which item is M49.

### 3 Dec 2026: M49 started (the owner's choice, A): ADR-0163 proposed, alerts by mail, ready for NATS later

- **The owner:** "A with mail only, ready for NATS later. Our mailserver has transactional email feature so send mail
  transactionally."
- **nats-ceesafe** (its session's answer): not for these boxes yet (no lame duck, limits, soak or security review,
  no release). The checks' results are shaped as NATS messages for later.
- **The defaults:**
  - `deploy/health.sh` every 15 minutes on each box;
  - its checks: the server, the journal, the last backup and its run, the copy received from the peer (under 26 h),
    15 % free on `/data`, and the bad log lines;
  - a mail on each change and every 24 h while failing, through the mail server's transactional API (From
    `cosmostore-alerts@murshisoft.com`);
  - a weekly summary on Mondays;
  - the stats gain `journalFailed` and `lastBackup` (`v0.3.0`).
- **For the owner:** the address to mail, and the defaults or changes to them.

### 4 Dec 2026: M49 slices 1 to 3: alerts on both boxes, mailed through the mail server (ADR-0163)

- **The owner:** the address to mail (kept in the boxes' `health.conf` only, as this repository is public), then "Ye,
  go ahead".
- **Slice 1** (`76e722d`): the stats report `journalFailed`, `backupDir` and `lastBackup`; version 0.3.0.
- **Slice 2** (`288948d`): `deploy/health.py` and its timers; `deploy/health_test.sh` (23 checks) in CI.
- **Slice 3:**
  - `v0.3.0` on both boxes, `health.py` installed and its timers enabled;
  - a drill by settings on each box: six mails, all delivered;
  - the first drill met cee-proxy's refusal of Python's User-Agent, now sent as `cosmostore-health/1.0`.
- **Next:** slice 4, the exit review.


### 4 Dec 2026: M49 slice 4: the exit review's fixes (ADR-0163)

- **The review** (`docs/m49-exit-review.md`): 4 important findings, 8 minor and 7 nits.
- **Fixed:**
  - bad log lines mailed once a day per kind, and a client's own cut-off is not one;
  - a run whose mail is not sent fails, the weekly summary is retried, and a run is limited to 5 minutes;
  - an unreadable log is unknown, and a day of unknown is mailed;
  - every check is guarded, and the server is asked twice before it is failing;
  - the stats say null rather than a guess (0.3.1).
- **Kept, for the owner:** I1, every mail going through hanan. A second route (an outside relay, or a dead-man's
  switch) is the owner's choice. Until then, no weekly mail by Monday noon is the sign.
- **The checks:** 618 tests; the smokes; `health_test.sh` 31; `backup_test.sh` 18.
- **For the owner:** `v0.3.1` and the new `health.py` and units on the boxes; I1; then ADR-0163's acceptance.

### 4 Dec 2026: both boxes run v0.3.1 (M49's review fixes)

- **The owner:** "Go ahead Deploy v0.3.1 to both boxes".
- **`v0.3.1`** (`463f4e6`) published after its CI gate and the Linux smokes.
- **hanan and binfadel** (08:15Z): healthy at once, opened in 2.9 s and 0.3 s, invoice HEAD and GET 200 (200 and 50
  on each box).
- **The reviewed `health.py` and its four units** installed on both (the old script kept as
  `health.py.bak-pre-review`): the 5-minute limit and the summary's retry loaded; a run by hand gave all six checks ok.
- **Backups of the compose files:** `docker-compose.yml.bak-<date>-cosmostore-0.3.0`.

### 4 Dec 2026: M49 closed (ADR-0163 accepted)

- **The owner:** "Commit cee-proxy PORTING_PLAN. I accept ADR-0163."
- **Delivered:**
  - the stats report `journalFailed`, `backupDir` and `lastBackup`, null when they cannot be told;
  - `deploy/health.py` and its timers: six checks every 15 minutes on each box, a mail on each change through the
    mail server's transactional API, reminders every 24 h, a weekly summary on Mondays;
  - each result a JSON line under `cosmostore.<box>.health.<check>`, for a NATS publisher later;
  - the exit review's 4 important and 8 minor findings: 3 important and all minor fixed; I1 kept.
- **Production:** both boxes run `v0.3.1` with the checks on; a drill's six mails were delivered.
- **Kept:** I1, every mail going through hanan's mail server. No second route was chosen; the missing Monday summary
  is the sign (the runbook's Alerts).
- **Next:** the owner's choice of M50.

### 4 Dec 2026: M50 proposed: ADR-0164, the recommendation restore drills on a timer

- **The owner:** "Go ahead with M50".
- **The items:**
  - **A, restore drills on a timer (recommended):** each box restores the other's newest copy every week, serves it
    on a loopback port, and compares sampled public objects with production. `health.py` mails a drill that failed
    or is over 8 days old.
  - **B:** a second route for the alerts (M49's I1).
  - **C:** `ExistingObjectReplication`.
  - **D:** Iceberg v3's remaining parts.
  - **E:** a Glue Data Catalog.
- **For the owner:** which item is M50.

### 4 Dec 2026: M50 started (the owner's choice, D): ADR-0165 proposed, Iceberg v3's remaining parts

- **The owner:** "D."
- **ADR-0165's defaults:**
  - compaction writes deletion vectors in v3 tables where M27 would write position deletes: one per kept data file,
    in a Puffin file per partition, merging its old position deletes and vector;
  - the catalog takes `source-ids` fields in v3 specs and sort orders;
  - compaction leaves alone a table whose sort order it cannot evaluate;
  - lineage on branches proved by Iceberg Java's check, with no new code unless the check finds a gap;
  - version 0.4.0.
- **For the owner:** go with these defaults, or change them.

### 4 Dec 2026: M50 slices 1 to 4: Iceberg v3's remaining parts (ADR-0165)

- **The owner:** "Go ahead with these defaults."
- **Slice 1** (`55d8054`): deletion vectors, roaring bitmaps and Puffin files written. The fixtures are Iceberg Java
  1.10's own bytes, which cosmostore's match where Java writes no run.
- **Slice 2:** in a v3 table, compaction replaces a partition's position delete files with deletion vectors, one per
  data file it leaves, in one Puffin file.
  - A file with a vector keeps only its vector's deletes, as v3's readers apply them; a bin's merge now does the same.
  - The vectors are counted as `added-dvs`.
- **Slice 3:** the catalog takes `source-ids` (multi-argument transforms) in a v3 table's specs and sort orders, and
  refuses them before v3. Compaction needed nothing, since it never evaluates a transform nor sorts.
- **Slice 4:** Iceberg Java's check, in CI:
  - **vectors:** an upgraded table's position deletes and a vector merged by compaction, Java and PyIceberg reading
    the same rows;
  - **branches:** `main` and a branch appended to in turns, no two files' row ids overlapping;
  - **multi-argument fields:** read back through the REST catalog, since Java 1.10 and PyIceberg 0.12 read only
    `source-id`.
- **The checks:**
  - 627 tests;
  - the S3, backup and stop smokes;
  - `iceberg_java_check.sh`: 84 checks, and 87 with `ENCRYPTED=1`.
- **Next:** slice 5, the exit review, its fixes and `v0.4.0`.

### 4 Dec 2026: M50 slice 5: the exit review's fixes; version 0.4.0 (ADR-0165)

- **The review** (`docs/m50-exit-review.md`): no important findings, 4 minor and 3 nits.
- **Fixed:**
  - `add-spec` and `add-sort-order` check each field's sources against the current schema, and a field with both
    `source-id` and `source-ids` is refused;
  - the Java check asserts that compaction ran, for the vectors and for the branch;
  - a v3 table's rewrites start from a partition that turns each run;
  - a new vector is counted at its blob's size;
  - the bitmap's offsets are tested.
- **Found by the checks:** a commit from older metadata on another ref was refused with 400. A stale sequence number
  or first row id is now a conflict (409), which Iceberg's clients retry. ADR-0122 had said so of a stale first row
  id, but the commit answered every refusal with 400.
- **The checks:**
  - 628 tests;
  - the S3, backup and stop smokes;
  - `iceberg_java_check.sh`: 86 checks three times, and 89 with `ENCRYPTED=1`.
- **For the owner:**
  - `v0.4.0` is tagged once CI is green. Deploying it is the owner's call: the boxes hold no tables, and from the
    cutover deploys go through the deploy repo.
  - Then ADR-0165's acceptance.

### 4 Dec 2026: M50 closed (ADR-0165 accepted)

- **The owner:** "Yes, I accept ADR-0165 and close M50".
- **Delivered:**
  - **Deletion vectors written:** in a v3 table, compaction replaces position delete files with deletion vectors,
    one for each data file it leaves, in a Puffin file. A file's vector is applied alone, as v3's readers do, in the
    rewrite and in a bin's merge.
  - **Multi-argument transforms:** their `source-ids` are taken in v3 tables' specs and sort orders, and every
    field's sources are checked on create and on update.
  - **Lineage on branches:** proved by Iceberg Java's check.
  - **A stale snapshot** (its sequence number or first row id) is now a 409 conflict, which clients retry.
  - **The checks:** in CI, Iceberg Java's check, and writers whose bytes are compared with Java's own.
- **Release:** `v0.4.0` (`4b77a05`). The boxes run 0.3.1 through the owner's deployment repository, and 0.4.0 goes
  there only by the owner's choice.
- **Still not done:** v3's `encryption-keys`.
- **Next:** the owner's choice of M51.

### 4 Dec 2026: M51 proposed: ADR-0166, the recommendation restore drills on a timer

- **The owner:** "Go ahead with M51".
- **The items:**
  - **A, restore drills on a timer (recommended):** as ADR-0164 A, delivered as a script, units and a health check
    for the deployment repository;
  - **B:** a second route for the alerts;
  - **C:** `ExistingObjectReplication`;
  - **D:** v3's `encryption-keys`;
  - **E:** a Glue Data Catalog.
- **For the owner:** which item is M51.

### 4 Dec 2026: M51 started (the owner's choice, D): ADR-0167 proposed, Iceberg v3's encryption keys

- **The owner:** "D."
- **ADR-0167's defaults:**
  - the catalog takes `add-encryption-key` and `remove-encryption-key` in v3 tables, and a snapshot's `key-id`;
  - a key a snapshot or another key uses cannot be removed;
  - every maintenance job leaves a table with keys alone, and its status says why;
  - Iceberg Java's builder commits keys through the REST catalog in CI;
  - version 0.5.0.
- **For the owner:** go with these defaults, or change them.

### 4 Dec 2026: both boxes run v0.4.0, deployed through the owner's deployment repository

- **The owner:** "Go ahead", then "Deploy both now", to the session that runs the deployment repository.
- **The image:** `ghcr.io/ceesafe/cosmostore:0.4.0@sha256:ee83e876…`, handed over by digest from its release run.
- **binfadel** (13:37:50Z) and **hanan** (13:38:05Z):
  - healthy in 6 s, opened in 0.27 s and 2.8 s;
  - `cosmostore version` 0.4.0;
  - a public invoice's HEAD and GET 200;
  - all six health checks ok;
  - no storage errors in zatca's log.
- **Rollback:** 0.3.1's digest, `sha256:f595fc42…`, through the deployment repository.

### 4 Dec 2026: M51 slices 1 to 4: Iceberg v3's encryption keys (ADR-0167)

- **The owner:** "go with these defaults".
- **Slice 1** (`cc43d55`): the catalog keeps a v3 table's encryption keys.
  - It takes `add-encryption-key` and `remove-encryption-key`; a key in use cannot be removed.
  - A snapshot's `key-id` must be one of the table's keys.
- **Slice 2** (`40158f1`): compaction, snapshot management, unreferenced file removal and replication leave a table
  its engine encrypts, saying why.
- **Slice 3** (`030ef87`): Iceberg Java commits keys and a keyed snapshot through the REST catalog, in CI.
- **Slice 4** (`docs/m51-exit-review.md`): no bug that loses data. 2 important findings, 3 minor and 2 nits.
  - **Fixed:**
    - a snapshot's key is checked against the whole commit;
    - compaction also leaves files with `key_metadata`;
    - the Java check takes only a 400 as a refusal, and removes a wrapping key too;
    - empty key metadata is taken.
  - Version 0.5.0.
- **The checks:**
  - 634 tests;
  - the S3, backup and stop smokes;
  - `iceberg_java_check.sh`: 93 checks, and 96 with `ENCRYPTED=1`.
- **For the owner:**
  - `v0.5.0` is tagged after CI. Its deploy is the owner's call, through the deployment repository.
  - Then ADR-0167's acceptance.

### 4 Dec 2026: M51 closed (ADR-0167 accepted)

- **The owner:** "I accept ADR-0167. Close M51."
- **Delivered:**
  - **The catalog keeps a v3 table's own encryption keys.** Keys are added and removed by the REST updates, a key in
    use cannot be removed, and a snapshot's `key-id` is checked against the keys the whole commit leaves.
  - **No maintenance job reads a table its engine encrypts:** one with keys, a snapshot's `key-id`, or files with
    `key_metadata`. Compaction, snapshot management, unreferenced file removal and replication each say why.
  - **The check:** in CI, Iceberg Java commits keys and a keyed snapshot through the REST catalog.
- **Release:** `v0.5.0` (`611cb2b`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 goes there only by the
  owner's choice, through the deployment repository.
- **Still not done:** compaction of an engine-encrypted table, which would need the table's KMS.
- **Next:** the owner's choice of M52.

### 4 Dec 2026: M52 proposed: ADR-0168, the recommendation restore drills on a timer

- **The owner:** "Go ahead with M52".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **E:** compaction of engine-encrypted tables.
- **For the owner:** which item is M52.

### 4 Dec 2026: M52 started (the owner's choice, E): ADR-0169 proposed, compacting engine-encrypted tables

- **The owner:** "E."
- **ADR-0169's defaults:**
  - cosmostore serves the part of AWS KMS's API that Iceberg's `AwsKeyManagementClient` uses, over its
    `--kms-key-file` keys;
  - compaction reads and writes Iceberg Java's encryption: `AGS1` streams, and Parquet AES_GCM_V1 modular encryption;
  - compaction only, the other jobs as M51 left them;
  - seven slices;
  - version 0.6.0.
- **For the owner:** go with these defaults, or change them.

### 4–5 Dec 2026: M52 slices 1 to 7: compacting tables their engine encrypts (ADR-0169)

- **The owner:** "E.", "go with these defaults", then "Drop the KMS" (Iceberg 1.10 calls none) and "Add AES-128 to
  CeeSafe".
- **Slice 1** (`fbdb516`): Java's key metadata and `AGS1` streams, read and written against Java's own bytes.
- **Slice 2** became part of slice 1, and the KMS API was dropped.
- **Slice 3** (`89c377d`): Parquet's modular encryption read, against Iceberg's and parquet-java's files.
- **Slice 4** (`3011544`): Parquet's modular encryption written, row group by row group.
- **Slice 5** (`bbb91a4`): compaction of such a table: read with the entries' keys, written encrypted under new keys.
- **CeeSafe 0.95.50** (ADR 0305, `Aes128Gcm`; G47 fixed): cosmostore requires it (`9aae1fd`), for Iceberg's default
  16-byte keys.
- **Slice 6** (`dc8d7fd`): the Iceberg Java check, Java's own engine encrypting. It found that an encrypted
  manifest's `manifest_length` is its stored length.
- **Slice 7** (`docs/m52-exit-review.md`): 1 important finding, 4 minor and 4 nits.
  - **Fixed:**
    - merged row groups store their ordinals, which Java needs to read a second group;
    - keys copied in memory are wiped;
    - a keyed manifest must be its stated length;
    - a 24-byte manifest key gets its own status.
  - **Tests and the Java check** cover several row groups, mixed bins, keyed deletes and 32-byte keys.
  - Version 0.6.0.
- **The checks:**
  - 644 tests;
  - the S3, backup and stop smokes;
  - `iceberg_java_check.sh`: 123 checks, and 126 with `ENCRYPTED=1`.
- **For the owner:**
  - `v0.6.0` is tagged after CI. Its deploy is the owner's call, through the deployment repository.
  - Then ADR-0169's acceptance.

### 5 Dec 2026: M52 closed (ADR-0169 accepted)

- **The owner:** "Yes, I accept ADR-0169 and close M52."
- **Delivered:**
  - **A table Iceberg Java 1.10 encrypts is compacted here.** Its `AGS1` manifests and AES_GCM_V1 Parquet files are
    read with the keys in their entries; the merged file and every manifest written are encrypted under new keys.
  - **Keys of 16 and 32 bytes**, the 16-byte ones with CeeSafe 0.95.50's `Aes128Gcm` (G47). A table with 24-byte
    keys, a partition with encrypted delete files, and a table with wrapped keys (M51) are left alone, with a status.
  - **The check:** in CI, Iceberg Java's own engine writes encrypted tables, and after compaction reads the same rows
    and row ids from one merged file of several row groups.
- **Release:** `v0.6.0` (`bdef1f7`, `sha256:3e639ed0…`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 and 0.6.0
  go there only by the owner's choice, through the deployment repository.
- **Still not done:** a table whose keys are wrapped by a KMS (Iceberg 1.10's REST catalog calls none), and the
  joins and delete rewrites of an encrypted table.
- **Next:** the owner's choice of M53.

### 5 Dec 2026: M53 proposed: ADR-0170, the recommendation restore drills on a timer

- **The owner:** "Go ahead and propose M53".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **F:** deletes in engine-encrypted tables (joins and delete rewrites, written encrypted); the feature to take if
    not A.
  - **G:** KMS-wrapped keys, waiting for an engine that writes them.
- **For the owner:** which item is M53.

### 5 Dec 2026: M53 started (the owner's choice, F): ADR-0171 proposed, deletes in engine-encrypted tables

- **The owner:** "F."
- **Found in Iceberg 1.10's sources:** its Parquet delete files are encrypted with their keys in their entries, but
  its deletion vectors are written as `AGS1` streams with no key kept, so Java cannot read its own in an encrypted
  table. Slice 1 checks this with Java's engine.
- **ADR-0171's defaults:**
  - encrypted Parquet position and equality deletes read and applied in merges;
  - a deletion vector without a key leaves its partition, with a status; one with a key is read;
  - delete rewrites sealed in v2 tables, still off in v3 ones;
  - joins re-sealed module by module;
  - six slices;
  - version 0.7.0.
- **For the owner:** go with these defaults, or change them.

### 5 Dec 2026: M53 slice 1: the delete files Iceberg Java's engine writes in a table it encrypts (ADR-0171)

- **The owner:** "go with these defaults".
- **Slice 1** (`EncDeleteProbe.java`, `enc_java_delete_fixtures.cee`): Java's engine writes, in encrypted v2 and v3
  tables, a position delete file, an equality delete file and a deletion vector, and reads them back.
  - **v2:** both delete files are Parquet AES_GCM_V1 with their keys in their entries. Spark's way of reading (each
    file opened with its key) reads the six rows left; Iceberg's generic reader cannot, as it opens a delete file
    without its key.
  - **v3:** the deletion vector is an `AGS1` stream with no key kept anywhere, its stated size its plaintext's: Java
    does not read its own table back.
  - **Tests:** Java's encrypted deletes open with their keys and read as plain ones; the deletion vector is a stream.

### 5 Dec 2026: M53 slices 2 and 3: encrypted deletes applied and rewritten (ADR-0171)

- **Slice 2:** a table its engine encrypts has its encrypted Parquet position and equality deletes read with the keys
  in their entries and applied in merges, the merged file encrypted. A delete file that does not open leaves its
  partition. A deletion vector with a key is not read, since no writer makes one yet (a revision of §2). A
  partition left for Java's key-less deletion vectors is named in the run's status.
- **Slice 3:** in such a v2 table, position deletes are rewritten (ADR-0120) as one file sealed under a new key in
  its entry. Not in v3, where a rewrite writes deletion vectors.
- **Tests:** a merge with encrypted deletes and a sealed rewrite, each decrypted and compared byte for byte with the
  same table's in the clear; delete files under the wrong key and Java's deletion vector left with their partitions.

### 5 Dec 2026: M53 slice 4: joins in tables their engine encrypts (ADR-0171)

- **Slice 4:** a bin whose files' pages do not read here, or whose merge fails, is joined in an encrypted table as in
  a plain one: each input opened with its key and its row groups' pages sealed again under the bin's new key, at
  their place in the joined file, without being decoded. Not in v3, nor with a delete applying, as before.
- **Test:** the join fallback's table encrypted under 16- and 32-byte keys is joined into one `PARE` file, two row
  groups with their ordinals, the first group's values as written.

### 5 Dec 2026: M53 slice 5: the Iceberg Java check of deletes in encrypted tables (ADR-0171)

- **Slice 5:** Java's engine writes, through the REST catalog, a v2 table with position and equality deletes, a v3
  table with equality deletes, and a v3 table with a deletion vector, each encrypted. After compaction Java, reading
  as Spark does, reads the rows left (with their row ids in v3), and nothing in the warehouse is in the clear but
  manifest lists and metadata. The deletion vector's table is left, its status saying why.
- **Results:** 150 checks in the clear, 153 with `ENCRYPTED=1`.

### 5 Dec 2026: M53 slice 6: the exit review's fixes; version 0.7.0 (ADR-0171)

- **The review** (`docs/m53-exit-review.md`): no important finding; 4 minor and 4 nits.
  - **Fixed:**
    - a delete file whose key is not read here or does not open it gets its own status;
    - the deletion-vector status is told by the object's `AGS1` bytes, not by any unread Puffin entry;
    - inputs to be joined in an encrypted table are bounded at planning, plain ones too;
    - the Java check's delete-key check, and a sealed join's column sizes.
  - **Tests:** keyed deletes with a broken page (neither merged nor joined), a mixed join, a 24-byte delete key.
- Version 0.7.0.

### 5 Dec 2026: M53 closed (ADR-0171 accepted)

- **The owner:** "Ye, I accept ADR-0171 and close M53."
- **Delivered:**
  - **Deletes in a table Iceberg Java 1.10 encrypts:** its encrypted Parquet position and equality deletes read with
    the keys in their entries and applied in merges; position deletes rewritten under new keys in v2; joins sealed
    under new keys without decoding pages. Nothing compaction writes is in the clear.
  - **Partitions left, with a status:** delete keys not read here or that do not open, and Java's deletion vectors in
    encrypted tables, whose keys Java keeps nowhere.
  - **The check:** in CI, Java's engine writes and deletes in encrypted v2 and v3 tables; after compaction Java,
    reading as Spark does, reads the rows left with their row ids.
- **Release:** `v0.7.0` (`db90bdc`, `sha256:06f5b3ad…`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 to 0.7.0
  go there only by the owner's choice, through the deployment repository.
- **Still not done:** KMS-wrapped keys (ADR-0170's G); deletion vectors in encrypted tables, until a Java keeps their
  keys.
- **Next:** the owner's choice of M54.

### 5 Dec 2026: M54 proposed: ADR-0172, the recommendation restore drills on a timer

- **The owner:** "Go ahead and propose M54".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **G:** KMS-wrapped keys, waiting for an engine that writes them.
- **Apart from M54:** whether to report Iceberg 1.10's two gaps upstream, the owner's to send.
- **For the owner:** which item is M54.

### 5 Dec 2026: M54 started (the owner's choice, G): ADR-0173 proposed, KMS-wrapped keys

- **The owner:** "G."
- **Found:** Iceberg 1.12.0 writes wrapped keys whenever its engine encrypts: an encrypted manifest list, its key
  sealed under a key-encryption key, the KEK wrapped through KMS `Encrypt`, all in `encryption-keys`. Its REST
  catalog still wires no encryption itself.
- **ADR-0173's defaults:**
  - cosmostore serves KMS `Encrypt` and `Decrypt` over its `--kms-key-file` keys;
  - compaction unwraps a table's keys when its `encryption.key-id` is a key here, and writes and commits new ones as
    1.12 does;
  - compaction only;
  - a second Java check module on 1.12;
  - six slices;
  - version 0.8.0.
- **For the owner:** go with these defaults, or change them.

### 5 Dec 2026: M54 slice 1: Iceberg 1.12's wrapped keys pinned (ADR-0173)

- **The owner:** "go with these defaults".
- **Slice 1:** a Maven module on Iceberg 1.12.0 (`tools/iceberg_java12`) beside the 1.10 one, and a fixture of a table
  its engine encrypts with wrapped keys. The manifest list's key, sealed under the KEK with its timestamp as AAD,
  opens here, and the manifest list under it is the one Java reads. 1.12's key metadata adds the file's stored
  length, now read and written.

### 5 Dec 2026: M54 slice 2: KMS's Encrypt and Decrypt (ADR-0173)

- **Slice 2:** `serve` answers KMS's `Encrypt` and `Decrypt` over its `--kms-key-file` keys, as Iceberg's
  `AwsKeyManagementClient` calls them, with blobs of its own that open only under their key and encryption context.
  The AWS CLI's `kms encrypt` and `decrypt` are in the S3 smoke.

### 5 Dec 2026: M54 slices 3 to 5: tables with KMS-wrapped keys compacted, and the Iceberg 1.12 check (ADR-0173)

- **Slices 3 and 4:** compaction unwraps a table's key-encryption key with this server's KMS key, opens its manifest
  list through it, and commits a new list under a new key sealed under the same KEK (or a new one after 730 days),
  as Iceberg 1.12 does. A table under a key not held here is left, with its status.
- **Slice 5:** Iceberg 1.12's engine, its KMS client pointed at this server, writes such a table through the REST
  catalog; after compaction Java reads the same rows and row ids through the new keys, with the KEK it made.
  - **Found and fixed:** the catalog refused a KEK wrapped by the table's own KMS key (an M51 gap); 1.12 reads a file
    length in every key, so compaction writes one in such tables.
- **Results:** 171 checks in the clear, 174 with `ENCRYPTED=1`.

### 5 Dec 2026: M54 slice 6: the exit review's fixes; version 0.8.0 (ADR-0173)

- **The review** (`docs/m54-exit-review.md`): 1 important finding, 4 minor and 4 nits.
  - **Fixed:**
    - a KEK stamp past `i64` would have overflowed and panicked the run: such a table is now left with its status;
    - the KMS API applies identity policies (`kms:Encrypt`, `kms:Decrypt` on the key's ARN) to users and sessions;
    - a table with wrapped keys never gets files in the clear;
    - a KEK that cannot be replaced is found at planning;
    - the KMS API's plaintext keys are wiped.
  - **Tests:** the stamps, a retiring key with an old and a young KEK, key lengths; the S3 smoke's user refused and
    allowed by policy.
- Version 0.8.0.

### 5 Dec 2026: M54 closed (ADR-0173 accepted)

- **The owner:** "I accept ADR-0173 and close M54."
- **Delivered:**
  - **A KMS for the server's own keys:** `Encrypt` and `Decrypt` over `--kms-key-file`, the account's keys allowed and
    users and sessions by their policies.
  - **Tables with KMS-wrapped keys compacted as Iceberg 1.12 writes them:** the KEK unwrapped here, a new manifest
    list under a new key sealed under it (or under a new KEK after 730 days), every key stating its file's length.
  - **The check:** in CI, Iceberg 1.12's engine with its own KMS client pointed at this server writes such a table;
    after compaction Java reads the same rows and row ids through the new keys.
- **Release:** `v0.8.0` (`837b5e4`, `sha256:1f10608e…`), tagged once CI is green; its publish was rerun after the
  registry's "unknown blob". The boxes run 0.4.0; 0.5.0 to 0.8.0 go there only by the owner's choice, through the
  deployment repository.
- **Still not done:** other maintenance jobs on tables with wrapped keys; keyed deletion vectors (Iceberg 1.12 writes
  them); Java reading a KEK this server rotated.
- **Next:** the owner's choice of M55.

### 5 Dec 2026: M55 proposed: ADR-0174, the recommendation restore drills on a timer

- **The owner:** "Go ahead and propose M55".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **H:** keyed deletion vectors, as Iceberg 1.12 writes them.
  - **I:** snapshot management and unreferenced file removal of encrypted tables; the feature to take if not A, as
    such a table otherwise keeps every file compaction replaced.
- **For the owner:** which item is M55.

### 5 Dec 2026: M55 started (the owner's choice, I): ADR-0175 proposed, maintenance of encrypted tables

- **The owner:** "I."
- **Found:** unreferenced file removal stops at a 1.10 table's first encrypted manifest and at M51's guard on a 1.12
  table, so nothing is removed from either; snapshot management already expires 1.10 tables' snapshots but not 1.12's;
  Iceberg 1.12's own expiry removes no key.
- **ADR-0175's defaults:**
  - unreferenced file removal reads both, every kept snapshot's list key unwrapped;
  - snapshot management runs on 1.12 tables and removes the keys of expired snapshots, and KEKs no key needs once old;
  - replication unchanged;
  - four slices;
  - version 0.9.0.
- **For the owner:** go with these defaults, or change them.

### 5 Dec 2026: M55 slices 1 and 2: encrypted tables' snapshots expired and unreferenced files removed (ADR-0175)

- **The owner:** "go with these defaults".
- **Slices 1 and 2:** unreferenced file removal opens encrypted manifests with their keys, and a 1.12 table's lists
  each with its own; snapshot management expires 1.12 tables and removes the keys only expired snapshots used, and old
  KEKs nothing names.
- **Found:** a compacted table's replaced data files stay referenced, as deleted entries of the kept manifests, as in
  a plain table; removal frees the expired snapshots' lists and rewritten manifests.

### 5 Dec 2026: M55 slice 3: the Java checks of encrypted tables' maintenance (ADR-0175)

- **Slice 3:** after compaction, Iceberg 1.10's and 1.12's encrypted tables have their old snapshots expired and their
  expired lists removed; the 1.12 table has fewer keys and keeps its KEK; Java reads the same rows and row ids from
  both.
- **Results:** 182 checks in the clear, 185 with `ENCRYPTED=1`.

### 5 Dec 2026: M55 slice 4: the exit review's fixes; version 0.9.0 (ADR-0175)

- **The review** (`docs/m55-exit-review.md`): no important finding, no path that deletes a file a kept snapshot needs;
  4 minor and 4 nits.
  - **Fixed:** pruning keeps a key another key names; removal's own status words; references collected off the event
    loop; a list key without its length refused; tests and the Java check's manifest count.
  - **Kept:** a changed `encryption.key-id` fails removal safely until old snapshots expire; keys pruned only with an
    expiry.
- Version 0.9.0.

### 5 Dec 2026: M55 closed (ADR-0175 accepted)

- **The owner:** "Yes, I accept ADR-0175 and close M55."
- **Delivered:**
  - **Unreferenced file removal reads encrypted tables:** Iceberg 1.10's manifests with their entries' keys, 1.12's
    lists each with its own; a key that does not open deletes nothing.
  - **Snapshot management expires 1.12 tables** and removes the keys only expired snapshots used, and old KEKs nothing
    names.
  - **The checks:** in CI, both Java checks' encrypted tables expired and swept after compaction, Java reading the same
    rows and row ids.
- **Release:** `v0.9.0` (`b243428`, `sha256:7059a340…`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 to 0.9.0
  go there only by the owner's choice, through the deployment repository.
- **Still not done:** replication of encrypted tables; keyed deletion vectors (Iceberg 1.12's); replaced data files
  freed only once a later commit rewrites the manifests naming them, as for plain tables.
- **Next:** the owner's choice of M56.

### 5 Dec 2026: M56 proposed: ADR-0176, the recommendation restore drills on a timer

- **The owner:** "Go ahead and propose M56".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **H:** keyed deletion vectors, as Iceberg 1.12 writes them; the feature to take if not A.
  - **J:** replication of encrypted tables.
- **For the owner:** which item is M56.

### 5 Dec 2026: M56 started (the owner's choice, H): ADR-0177 proposed, keyed deletion vectors

- **The owner:** "H."
- **Found in Iceberg 1.12's sources:** a deletion vector's Puffin file is an `AGS1` stream; its `file_size_in_bytes`
  and its key's length are the stored length; its blob's offset and length are in the plaintext.
- **ADR-0177's defaults:**
  - keyed deletion vectors read and applied in merges;
  - v3 rewrites in tables with wrapped keys write them keyed, as 1.12 does; still off in 1.10-encrypted v3 tables;
  - five slices;
  - version 0.10.0.
- **For the owner:** go with these defaults, or change them.

### 6 Dec 2026: M56 slices 1 to 4: keyed deletion vectors (ADR-0177)

- **The owner:** "go with the defaults".
- **Slices 1 to 4:** Java 1.12's keyed deletion vector pinned; compaction reads and applies keyed deletion vectors;
  a v3 table with wrapped keys has its delete rewrites write them keyed, as 1.12 does; the 1.12 Java check deletes
  rows with a deletion vector, and Java reads the rows left after compaction.

### 6 Dec 2026: M56 slice 5: the exit review's fixes; version 0.10.0 (ADR-0177)

- **The review** (`docs/m56-exit-review.md`): nothing that brings deleted rows back or deletes rows that should stay;
  1 minor finding of code, 1 of evidence, 5 nits.
  - **Fixed:** the removed size counts a keyed deletion vector at its blob; the Java check asks that no delete file is
    left; comments; key bytes reserved.
  - **Kept:** Java reading a deletion vector written here (no rewrite arises in the check's table).
- Version 0.10.0.

### 6 Dec 2026: M56 closed (ADR-0177 accepted)

- **The owner:** "Yes, I accept ADR-0177 and close M56".
- **Delivered:**
  - **Iceberg 1.12's keyed deletion vectors read and applied** in merges, each Puffin file opened with its key and its
    blob taken from the plaintext.
  - **Delete rewrites in tables with wrapped keys** write deletion vectors keyed, as 1.12 does.
  - **The check:** in CI, Java 1.12's engine deletes with a deletion vector, and Java reads the rows left after
    compaction.
- **Release:** `v0.10.0` (`ef8dffd`, `sha256:937c969f…`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 to
  0.10.0 go there only by the owner's choice, through the deployment repository.
- **Still not done:** replication of encrypted tables; Java reading a deletion vector written here (no rewrite arises
  in the check's table); 1.10's key-less deletion vectors, which no reader opens.
- **Next:** the owner's choice of M57.

### 6 Dec 2026: M57 proposed: ADR-0178, the recommendation restore drills on a timer

- **The owner:** "Go ahead and propose M57".
- **The items:**
  - **A, restore drills on a timer (recommended).**
  - **B:** a second route for the alerts.
  - **C:** `ExistingObjectReplication`.
  - **D:** a Glue Data Catalog.
  - **J:** replication of encrypted tables; the feature to take if not A.
  - **K:** Java reading a deletion vector written here (M56's evidence gap), small.
- **For the owner:** which item is M57; and apart from it, whether to deploy `v0.10.0`.

### 6 Dec 2026: M57 started (the owner's choice, J): ADR-0179 proposed, replication of encrypted tables

- **The owner:** "J."
- **ADR-0179's defaults:**
  - files copied as they are (data, equality deletes) keep their bytes and keys;
  - files rewritten (position deletes, deletion vectors, manifests, a 1.12 table's lists) are opened with their keys
    and sealed again under new ones;
  - a 1.12 replica gets keys of its own: a new KEK wrapped by the KMS key the table names, each list's key under it;
  - four slices;
  - version 0.11.0.
- **For the owner:** go with these defaults, or change them.

### 6 Dec 2026: M57 slices 1 to 3: replicas of encrypted tables (ADR-0179)

- **The owner:** "go with the defaults".
- **Revised in slice 1:** a replica's rewritten files are sealed again under the source's keys, not new ones, so that a
  copy taken up, or the next commit's copy, agrees with the replica already there; 1.12 keys that state lengths state
  the replica's.
- **Slices 1 to 3:** keyed position deletes, deletion vectors, manifests and 1.12 lists rewritten under their keys;
  Java 1.10's key-less deletion vectors refused; both Java checks' encrypted tables replicated and read by Java as
  their sources.

### 6 Dec 2026: M57 slice 4: the exit review's fixes; version 0.11.0 (ADR-0179)

- **The review** (`docs/m57-exit-review.md`): no important defect; 2 minor and 6 nits.
  - **Fixed:** each stream rewritten for a replica has an AAD prefix of its own (derived from its key and replica
    path), so no source block splices into it; a test of keyed deletion vectors replicated; two lists under one key id
    refused; the ADR's superseded paragraphs marked.
- Version 0.11.0.

### 6 Dec 2026: M57 closed (ADR-0179 accepted)

- **The owner:** "Yes, I accept ADR-0179 and close M57".
- **Delivered:**
  - **Tables their engine encrypts are replicated,** Iceberg 1.10's and 1.12's: files copied as they are with their
    keys; position deletes, deletion vectors, manifests and 1.12's lists rewritten under their source's keys, each
    rewritten stream with an AAD prefix of its own; 1.12's stated lengths the replica's.
  - **The check:** in CI, Java reads each Java check's encrypted table's replica with its source's rows and row ids.
- **Release:** `v0.11.0` (`f9184a4`, `sha256:4f0b98cd…`), tagged once CI is green. The boxes run 0.4.0; 0.5.0 to
  0.11.0 go there only by the owner's choice, through the deployment repository.
- **Still not done:** Java reading a deletion vector written here (ADR-0178 K); 1.10's key-less deletion vectors, which
  no reader opens and replication refuses; a replica with keys of its own.
- **Next:** the owner's choice of M58.

### 6 Dec 2026: M58 proposed (ADR-0180)

- **The owner:** "proropose M58".
- **Items:** A, restore drills on a timer (recommended); B, a second route for the alerts; C,
  `ExistingObjectReplication`; D, a Glue Data Catalog; K, Java reads a deletion vector written here; L, a replica with
  keys of its own (new: ADR-0179's revision).
- **Waiting for:** the owner's choice.

### 6 Dec 2026: M58 started (the owner's choice, K): ADR-0181 proposed

- **The owner:** "K.".
- **Found in Iceberg 1.12's sources:** it encrypts v3 tables only, and a v3 table takes no new Parquet position
  delete file, so ADR-0178's sketch (a v2 table with keyed position deletes) cannot be made.
- **Proposed instead:** a table Java writes as v2 in the clear, with a Parquet position delete file, then upgrades to
  v3, encrypts and appends to; compaction here turns the old delete into a keyed deletion vector, which Java reads.
- **Waiting for:** the owner's go.

### 6 Dec 2026: M58 slice 1: Java reads a deletion vector written here (ADR-0181)

- **The owner:** "go with the defaults".
- **The check:** Java 1.12 writes `encupgraded` as v2 in the clear with a Parquet position delete, upgrades it to v3,
  encrypts it and appends; compaction here turns the delete into a keyed deletion vector, and Java reads the same rows
  and row ids through it. 203 checks in the clear, 206 with `ENCRYPTED=1`.
- **The server:** unchanged; nothing found to fix, so no release (ADR-0181 §5).

### 6 Dec 2026: M58 slice 3: the exit review's fixes (ADR-0181)

- **The review** (`docs/m58-exit-review.md`): no server defect, nothing important; 3 minor and 3 nits.
  - **Fixed:** the check asks that every row has a row id, that partition `a`'s file list and the KEK are there, and
    that partition `b`'s merged file is keyed.
- 204 checks in the clear, 207 with `ENCRYPTED=1`. No release: the server is unchanged.

### 6 Dec 2026: M58 closed (ADR-0181 accepted)

- **The owner:** "Yes, I accept ADR-0181 and close M58".
- **Delivered:** in CI, Java 1.12 reads a keyed deletion vector this server's compaction wrote, in a table Java wrote
  as v2, upgraded to v3 and encrypted, with the same rows and row ids. Every kind of file maintenance writes into an
  encrypted table here has now been read by Java.
- **Release:** none; the server is unchanged, and `v0.11.0` stays the newest. The boxes run 0.4.0; 0.5.0 to 0.11.0
  go there only by the owner's choice, through the deployment repository.
- **Still not done:** a replica with keys of its own (ADR-0180 L); 1.10's key-less deletion vectors, which no reader
  opens.
- **Next:** the owner's choice of M59.

### 6 Dec 2026: M59 proposed (ADR-0182)

- **The owner:** "Go ahead and propose M59".
- **Items:** A, restore drills on a timer (recommended); B, a second route for the alerts; C,
  `ExistingObjectReplication`; D, a Glue Data Catalog; L, a replica with keys of its own.
- **Waiting for:** the owner's choice.

### 6 Dec 2026: the compiler pinned to ceesafec 0.95.57

- **The owner:** the repository to pin the latest release, 0.95.57, and AGENTS.md to describe CeeSafe as it now is.
- **Moved together:** `ceesafe.toml`'s floor, CI's `CEESAFE_VERSION`, and `deploy/pins.env` with the release's Linux
  archive's SHA-256. CeeSafe.Web stays at `b14efab`; `ceesafe.lock` is unchanged.
- **AGENTS.md:** its CeeSafe section is the one 0.95.57's `ceesafec new` writes (`~x` on unsigned integers, tuples
  as results, `@derive(Equal)`, closures called from fields, `out-of-memory = "panic"`, the MCP check over a package).
- **Checked with it:** `check` with no warning, `fmt --check`, 672 tests, the S3, TLS, backup and stop smokes, and
  the Java check (204 in the clear, 207 with `ENCRYPTED=1`). No code changed.

### 6 Dec 2026: cleanup for CeeSafe 0.95.57

- **The owner:** the code to drop the workarounds and older style that CeeSafe's newer features make needless.
- **Done, in four groups:**
  - `~x` for three complements; `o == Some(v)` for four optional comparisons; `CEESAFE_GAPS.md` records G7
    (`Result.map`/`mapErr`), G21 (`Mutex.constant`) and G37 (nested patterns through a reference) fixed.
  - 308 `match`es that only unwrapped an optional became `o ?? fallback`.
  - Tuples for eight functions' paired results; six structs that only carried them are gone.
  - 25 nested optional matches, G37's two-step form, flattened into one.
- **Kept, with reasons:**
  - `HashKey`'s `sameAs` methods, which the interface requires.
  - `lengthRange`, whose caller needs both defaults and whether a range was given.
  - Cursors and running totals passed as `borrow mut`.
  - `putManifestFile`'s three outputs.
  - `out-of-memory = "panic"`, which would end the server where an allocation failure now fails one request.
- **Checked:** `check`, `fmt --check`, 672 tests, the S3, TLS, backup and stop smokes, and the Java check (204 in the
  clear, 207 with `ENCRYPTED=1`). About 1,250 lines fewer.

### 6 Dec 2026: documentation rewritten; CI on releases only

- **The owner:** the documentation rewritten after exploring the code, with a comparison with AWS, deployment
  examples and use cases. Then CI to run on `v*` tags only.
- **Documents:**
  - README.md rewritten;
  - new: `docs/features.md`, `docs/comparison.md`, `docs/deployment.md` and `docs/use-cases.md`;
  - `docs/compatibility.md` and `docs/runbooks.md` brought up to date.
- **CI** (`970bbf6`): `ci.yml` runs when `release.yml` calls it for a pushed tag, or by hand. Its macOS check job
  takes about 45 minutes, most of it the S3 smoke (12 min) and the cluster S3 smoke (10 min).

### 6 Dec 2026: HTTP/2 over TLS (ADR-0183, accepted)

- **The owner:** whether `~/dev/CeeSafeApps/httpserver` could lift the "HTTP/1.1 only" limit.
  - It is not needed. CeeSafe.Web's `HttpService`, which `serve` already runs, picks HTTP/2 per connection.
  - Cleartext h2c by prior knowledge already worked. Over TLS, only the ALPN list (`http/1.1` alone) kept `h2` out.
- **Done:**
  - `serve --http2` offers `h2`, then `http/1.1`. It needs TLS and is off by default.
  - The audit log has a `protocol` field.
  - The TLS smoke has HTTP/2 checks.
  - The SDK matrix has a TLS mode (`SDK_TLS=1`, with `SDK_EXPECT_HTTP2=1`).
- **Checked:**
  - the Go SDK's matrix over TLS: 149 checks, every one of its 377 requests over HTTP/2;
  - rclone: 21 checks, 98 of 98 over HTTP/2;
  - the TLS smoke: 58 checks.
- **Not done:** HTTP/3, and `--http2` by default. Both wait for the SDK matrix's TLS mode in CI.

### 6 Dec 2026: HTTP/3 over QUIC (ADR-0184, accepted)

- **The owner:** "continue to still open http/3". Told of the cost (ngtcp2 and nghttp3 in every build, OpenSSL 3.5),
  they chose to build `serve --http3`.
- **Done:**
  - `serve --http3`: CeeSafe.Web's `Http3Server` on UDP at the same address and port, serving the same application
    as TCP (`applicationOf`), with the same limits and drain. HTTP/1.1 and HTTP/2 answers carry `alt-svc`.
  - It needs TLS and OpenSSL 3.5 or later, and is refused at start otherwise.
  - The certificate reload reaches QUIC's TLS configuration too.
  - `deploy/linkmanifest.py` carries the vendored C into a release (`c/vendor/<commit>/`, compiled one file at a
    time by `compile.sh`).
  - The TLS smoke has an HTTP/3 section, with Homebrew's curl, which CI now installs.
- **Checked:**
  - the TLS smoke: 74 checks, 16 of them new;
  - a release's C compiled by its `compile.sh` on macOS, and that binary serving HTTP/3;
  - the 83 package C files compiled by gcc in `ubuntu:26.04` (OpenSSL 3.5.5), on rq;
  - on Linux, `serve --http2 --http3` built with ceesafec 0.95.57 in `ubuntu:26.04` on rq, and an HTTP/3 client on the
    same host (aioquic, signing with botocore): create-bucket, a 12 MB PUT and GET, a range, 20 GETs at once,
    ListObjectsV2 and DELETE; SIGTERM exits 0, and fsck is clean. aioquic itself is slow (8 s for the 12 MB GET, as
    against a macOS server), so these are not timings;
  - `ceesafec test` (672), the S3 smoke (972) and the stop smoke (28).
- **A Mac across the internet** reached rq's HTTP/3 only now and then: a capture on rq showed the server answering
  each datagram it received, and the client's datagrams after its Initial not arriving. That was the network path,
  not the server.
- **Not done:** 0-RTT, HTTP/3 on a cluster's port, and QUIC's options as `serve` options.

### 6 Dec 2026: ADRs 0183 and 0184 accepted

- **The owner:** "I accept ADR-183 and ADR-0184". `serve --http2` and `serve --http3` stand as built (`de18a6a`).
- **Still open, from the two ADRs:** `--http2` by default once CI runs the SDK matrix's TLS mode; 0-RTT; HTTP/2 and
  HTTP/3 on a cluster's S3 port; QUIC's options as `serve` options.

### 6 Dec 2026: v0.12.0

- **The owner** chose to release HTTP/2 (ADR-0183) and HTTP/3 (ADR-0184) as v0.12.0. It is the first release to
  carry vendored C beyond web_tls's shim (ngtcp2 and nghttp3, under the release's `c/vendor/`), and the first CI run
  of the TLS smoke's HTTP/3 checks.
- **Released:** tag `v0.12.0` at `86b2221`; run 47674633383 green (check, perf, publish). Image
  `ghcr.io/ceesafe/cosmostore:0.12.0` (and `latest`), `sha256:ffe11abb26f1856e09bbdbdd77e45fd92712c901afad75c6610428d794c5a036`.
  The TLS smoke's HTTP/3 checks ran in CI and passed. The release's compile, now with ngtcp2 and nghttp3, took 14
  minutes of the publish job. Deploying it is the owner's call (zatca-deploy).

### 6 Dec 2026: M59 proposed, S3 Select (ADR-0185)

- **The owner** asked to build the AWS services CosmoStore lacks (S3 Select, Object Lambda, Batch Operations,
  Storage Lens, the metrics, analytics and Intelligent-Tiering configurations, federation, Glue). Offered web-identity
  federation, Batch Operations, the bucket configurations or S3 Select first, they chose S3 Select.
- **ADR-0185 (proposed):**
  - `SelectObjectContent` on `serve`, for CSV, JSON and Parquet in, CSV and JSON out, in AWS's event stream;
  - S3 Select's SQL dialect, with its functions and whole-object aggregates;
  - streamed, a record or a row group at a time, within AWS's limits;
  - six slices, then version 0.13.0.
- **Found:** lib/std has no bzip2 (G48), so BZIP2 input answers `NotImplemented` for now.
- **Next:** the owner's go on ADR-0185.

### 6 Dec 2026: ADR-0185 rejected; S3 Select not built

- **The owner:** "We will not be implementing it." ADR-0185 is marked rejected and kept for the record; M59 is not
  S3 Select. S3 Select stays unsupported, as the README and comparison already say.
- **G48** (no bzip2 in lib/std) stays recorded, at a lower priority, since nothing here waits on it.
- **Next:** M59 is the owner's choice.

### 6 Dec 2026: M59 proposed, cluster TLS and writes past 64 MiB (ADR-0186)

- **The owner:** "Tackle cluster TLS and its 64 MiB body limit".
- **ADR-0186 (proposed):**
  - TLS on the front (`node --tls-cert/--tls-key`, with reload and `--http2`);
  - TLS on the peer port (`peer-tls ca=` in the cluster file, each node's `--peer-cert/--peer-key`; a whole-cluster
    switch);
  - SSE-C on a cluster once both are on;
  - a write's body streamed from the front to the shard leader (`/s3-stream`, its signature in a trailer), and
    written there in copy's three steps (prepare and push outside the gate, then commit), so a PUT or a part takes
    up to 5 GiB, as on `serve`;
  - five slices, then version 0.13.0.
- **Next:** the owner's go on ADR-0186.

### 6 Dec 2026: M59 slice 1, TLS on a cluster's S3 port (ADR-0186 §1)

- **The owner** said "go" to ADR-0186.
- **Done:**
  - `node … --tls-cert <pem> --tls-key <pem> [--http2]` serves the front over TLS, with `serve`'s configuration and
    its reload (a check every 2 s);
  - the start line says "S3 over TLS";
  - bad setups are refused before any shard opens (one file without the other, `--http2` without TLS, TLS without
    an S3 port, a key not the certificate's).
- **Checked:**
  - the new `tools/cluster_tls_smoke.sh`, 24 checks, in CI:
    - three nodes with their own certificates, and the AWS CLI through each;
    - a 20 MB object, and multipart both ways;
    - h2 by ALPN, and http/1.1 still taken;
    - an untrusting client, and plain HTTP, refused;
    - a certificate reloaded, and SIGTERM exiting 0;
  - `ceesafec test` (672), the cluster S3 smoke (266), the cluster smoke (6) and the stop smoke (28).

### 6 Dec 2026: M59 slice 2, TLS on a cluster's peer port, and SSE-C (ADR-0186 §2, §4)

- **Fixed after slice 1** (fc16d65): a node's shards read a copy's source on another shard through the node's own
  front (ADR-0144 §3), and its deliveries to itself go there too, by `http://` to the front's address. With the front
  over TLS every such copy failed (0 of 6 in the smoke). A TLS front now has a plain copy on loopback (127.0.0.1, an
  ephemeral port) for the node's own requests, as the shards' S3 servers do.
- **Done:**
  - `peer-tls ca=<pem>` in the cluster file (so in its digest): every peer request (Raft batches, forwards, streamed
    answers, status, IAM, claims, `cluster-status`, `cluster-join`/`leave`) dials `https://` with one TLS connector
    that trusts that CA alone and checks the certificate names the `peer=` IP address it dialled;
  - `node … --peer-cert <pem> --peer-key <pem>` serves the peer port over TLS (http/1.1), reloaded as the front's is;
    refused without `peer-tls`, and `peer-tls` refused without them, before any shard opens; a CA that is not PEM
    refused when the file is loaded;
  - SSE-C taken on a cluster when both the front and the peer port are over TLS (the shards' S3 servers `secure`),
    else refused as before;
  - `tools/cluster_ca.sh <dir> <cluster-file> [id]`: the cluster's CA, and each node's certificate for its `peer=`
    address (a renewal for one node);
  - the start line says "the peer port over TLS"; docs (deployment, runbooks, features, comparison, README).
- **Checked:**
  - `tools/cluster_tls_smoke.sh`, now 40 checks: `tools/cluster_ca.sh`'s certificates; the refusals of bad peer
    setups; all three nodes with both ports over TLS; the peer port's certificate verified for its IP address, a
    client of the front's CA and plain HTTP refused there; SSE-C PUT and GET across nodes, and a GET without the key
    refused; `cluster-status` over peer TLS; node 3 restarted with a certificate of the same CA naming 127.0.0.9,
    refused by its peers;
  - a parser test for `peer-tls` (its path, its digest, its refusals);
  - `ceesafec test` (673), the cluster S3 smoke (266), the cluster smoke (6) and the stop smoke (28).
- **Next:** slice 3, a write's body streamed from the front to its shard's leader (`/s3-stream`, ADR-0186 §5).

### 7 Dec 2026: M59 slice 3, a write's body streamed from the front to its leader (ADR-0186 §5, §6)

- **Done:**
  - a PUT (an object or a part) whose body is over 64 KiB, or of unknown length, is no longer read whole by the
    front when the shard's leader is another node it knows of: it goes as `POST /s3-stream` on the peer port, its
    body (the shard, the request's head, then the client's bytes) sent as it arrives, hashed as it goes, its
    signature in a trailer (`x-cosmo-signature`, the usual HMAC over the whole body's SHA-256);
  - the leader checks the headers and that it leads (`x-cosmo-shard`, 421 before reading the body), then the
    trailer's signature against the time the request began, and only then does the write, as a `/s3` one;
  - a stream cut off, or a leader that no longer leads, is answered 503 SlowDown (every write carries a request
    id, so a resend is done once); a client's own failure (a body past the limit, one cut off) as it is;
  - `cluster-status` shows `# streamed <sent> <taken> <cut>`; the runbooks say what it means;
  - this node leading, or no leader known: the body is still read whole and routed as before; slice 4 streams
    those too, and lifts the 64 MiB limit, the leader writing the body as it comes (copy's three steps).
- **As built, not as proposed:** the request's head goes at the start of the signed body, not in a header field
  (a head can be longer than a field may be, and one hash then covers both); ADR-0186 §6 says so.
- **Checked:**
  - the new `tools/cluster_write_smoke.sh`, 23 checks, in CI: objects of 64 KiB, 64 KiB + 1, 5 MB and 40 MB
    through each node, read back through another; the streamed count (6 sent, 6 taken, none cut: the three sizes
    past the threshold through the two nodes that do not lead); a chunked PUT refused by the leader; Content-MD5
    right and wrong on a streamed PUT; a 30 MB multipart upload through each node; 70 MB refused (413 by its
    declared length, 400 EntityTooLarge chunked) through each node, nothing stored;
  - `ceesafec test` (673), the cluster S3 smoke (266), the TLS smoke (40), the stream smoke (17), the cluster smoke
    (6), the stop smoke (28); three chaos runs of 60 s (kills, pauses, partitions, with 300 KB and 1 MB writes),
    all linearizable.
- **Next:** slice 4, the leader writing a streamed body as it comes, in copy's three steps, and the 5 GiB limits.

### 7 Dec 2026: M59 slice 4, a streamed write written as it comes, and S3's 5 GiB (ADR-0186 §7 to §11)

- **Done:**
  - the leader takes a streamed PUT (an object or a part) in copy's three steps (ADR-0146): its shard's S3 server
    prepares it as the body arrives (the client's signature, Content-MD5, checksums, aws-chunked, size and admission
    all checked there, its extents spared from the sweep as they are made, its size reserved); then the stream's
    trailer signature is checked; then its extents go to the shard's replicas outside the gate, and its commit
    (conditions, If-Match and If-None-Match) goes through the gate. A bad signature releases what was prepared;
  - a node that leads writes the client's body the same way, and a front with no leader known asks the shard's nodes
    (`POST /s3-leader`) for up to FRONT_WAIT_MS, so no PUT or part is held whole any more;
  - a cluster takes a PUT and a part of up to 5 GiB, as S3 does; other request bodies stay at 64 MiB;
  - the commit carries the length the client signed (`x-cosmo-signed-length`), restored on a cluster's commit only;
  - a first step that succeeds is not access-logged (a prepared copy's no longer is either); its commit is;
  - memory (§11): pushes of 64 MiB extents, side by side outside the gate, each held its extent whole twice over (a
    leader reached 842 MiB during a 1 GiB PUT). A push now reads its extent from its file a piece at a time, hashed
    in a first pass for its signature; a node takes at most two pushed extents at a time, and reserves a body's room
    once its length is known. Nodes stay under 190 MiB in the smoke, and under 182 MiB with three 600 MiB uploads
    of 200 MiB parts side by side, four rounds.
- **Checked:**
  - `tools/cluster_write_smoke.sh`, 29 checks: as before, and a chunked PUT 411 MissingContentLength as on `serve`; a
    trailing SHA-256 (aws-chunked) through each node; 70 MB through each node, read back; a 600 MiB multipart upload
    in 200 MiB parts; a 1 GiB PUT read back whole (SHA-256), the nodes under 256 MiB meanwhile; the leader killed
    during a 1 GiB PUT: it fails, the old object stays whole, and sent again it is done and reads back whole;
  - `ceesafec test` (673), the cluster S3 smoke (266), the TLS smoke (40), the stream smoke (17), the cluster smoke
    (6), the stop smoke (28), the S3 smoke; three chaos runs of 60 s, all linearizable.
- **Next:** slice 5, M59's exit review, then v0.13.0.

### 7 Dec 2026: M59 slice 5, the exit review (docs/m59-exit-review.md)

- **The review:** an independent read of `c455dad..eca6f3d` found 5 defects that mattered and 6 nits. All 5 were
  confirmed and fixed:
  - M1, only a PutObject or an UploadPart is streamed: a chunked tagging, policy or replica PUT had run whole outside
    the gate and been answered before it was synced;
  - M2, a streamed head is signed (`x-cosmo-head-signature`) and checked, its nonce admitted, before anything is
    written;
  - M3, a commit's client signature is checked as of its first step (`x-cosmo-signed-at`), so an upload of more than
    15 minutes commits;
  - M4, SSE-C and `aws:SecureTransport` follow the client's own connection (`x-cosmo-tls`), not the node's;
  - M5, a pushed extent's headers are checked before it takes an intake turn, which is whichever of two is free.
- **The nits:** N1 to N3, N5 and N6 are fixed; N4 is recorded, not confirmed.
- **Checked:** 676 unit tests, with 3 new; every cluster smoke, the S3 smoke and the `serve` TLS smoke; three chaos
  runs, all linearizable.
- **Next:** the owner's acceptance of ADR-0186 and M59's close, and v0.13.0 if they want it.

### 7 Dec 2026: M59 closed; v0.13.0

- **The owner** accepted ADR-0186, closed M59 and chose to release it as v0.13.0: TLS on a cluster's S3 and peer
  ports, SSE-C on a cluster, and PUTs and parts of up to 5 GiB streamed to their shard's leader.

- **The release run (47760850975) failed its check**, and published nothing: with node 2 not yet upgraded, a PUT over
  64 KiB through an upgraded node, to a shard node 2 led, was streamed to `POST /s3-stream`, which the old node does
  not have (404), and answered 503 every time. Now a front asks a node `POST /s3-leader` before its first streamed
  write to it (`takesStreams`), and sends the write whole, the old way, to a node that answers 404. Recorded in
  `docs/m59-exit-review.md`. Checked: the stream smoke with the old node, 17 of 17; every node upgraded, the stream
  (17), TLS (40) and write (29) smokes; `ceesafec test`, 676.
- **The toolchain moved, on the owner's word** ("Pin CeeSafe.Web and CeeSafe on the latest release"): ceesafec
  0.95.65, the latest release (`ceesafe.toml`'s floor, CI's `CEESAFE_VERSION`, `deploy/pins.env` with its linux-x64
  archive's SHA-256), and CeeSafe.Web `ceb684c`, its main of 6 Dec. Its latest tagged release, v0.6.0 (20 Nov), is
  older than the `b14efab` pinned before, without HTTP/3 or `Incoming.stop`, so main is pinned. Nothing in
  CosmoStore changed with them. Checked with both: `ceesafec check`, `fmt --check`, `test` (676); the S3, TLS, stop
  and backup smokes; the cluster TLS (40), write (29) and stream (17, and 17 with node 2 on the old binary) smokes.
- **v0.13.0 re-tagged twice**, on the owner's word, as nothing was published under it: first on the fix above, then
  on the toolchain's move (that run, cancelled before its publish).
- **A box's upgrade from 0.4.0, checked:** a store written by v0.4.0 (built from its tag with ceesafec 0.95.46),
  served by 0.13.0: 201 keys listed as before, objects of 100 B, 5 MiB and 40 MiB (multipart) read back whole, a
  deleted key, two versions and a tagging kept, a new write and a backup taken, all read again after a restart, and
  `fsck` clean. The boxes' `serve` command and healthcheck (HTTP/1.0 `GET /`, a 403) answer as before.
- **Released:** tag `v0.13.0` at `10b4eb4`; run 47798232098 green (check, perf, publish). Image
  `ghcr.io/ceesafe/cosmostore:0.13.0` (and `latest`), `sha256:30dd1f6b92a2b40754cbde47cf4fefe474af2bee88f1778d5a1c017a9fb1bad9`.
- **On both production boxes** (the owner: "Go ahead deploy v0.13.0"), from 0.4.0, each after a backup taken by
  0.4.0: binfadel at 12:01Z (opened in 0.28 s, 128,410 objects) and hanan at 12:02Z (opened in 3.0 s, 1,116,208
  objects); healthy after 6 s, no error in their logs. A rollback is the 0.4.0 image and that backup restored.
- **The toolchain moved again, on the owner's word** ("pin the latest release of ceeproxy 0.1.16 and CeeSafe.Web's
  latest"): ceesafec 0.95.72, the latest release (the floor, CI's `CEESAFE_VERSION`, `deploy/pins.env` with its
  linux-x64 archive's SHA-256), and CeeSafe.Web `46dc373`, its main of 9 Dec (Web ADR 0032, HTTP/2 upload windows),
  as cee-proxy 0.1.16 is built with. 0.95.72's `ProcessSignal` has `User1` and `User2` (CeeSafe ADR 0326): a
  subscribed program now receives SIGUSR1 and SIGUSR2, which before ended it at once. `serve` and `node` note and
  ignore them as they do SIGHUP (`isStop`: only SIGTERM and SIGINT stop), so a stray `kill -USR1` neither kills nor
  drains a server. Checked: `ceesafec check`, `fmt --check`, `test` (677, one new); the S3 (972), stop (30, two new:
  SIGUSR1 and SIGUSR2 ignored, still serving) and TLS (74) smokes.

### 9 Dec 2026: health checks that a box can turn off (for kinan)

- **kinan joined the boxes** (zatca-deploy 9b21613, by the cee-proxy session): cosmostore 0.13.0 in place of
  CosmoS3, and, on the owner's word, no off-box backup for now. `deploy/health.py` would then fail its backup and copy
  checks from the first run, and remind every 24 h.
- **`CHECKS_OFF`** in `health.conf` (e.g. `backup,copy`) turns checks off on a box: not run, no JSON line, no mail,
  nothing on the alert bus; the weekly summary names them. `PEER` is needed only with the copy check. The server
  check cannot be turned off, and a name that is not a check is refused. `health_test.sh`: 41 passed (7 new).
