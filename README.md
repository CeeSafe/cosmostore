# CosmoStore

An Amazon S3-compatible object store, written in [CeeSafe](https://ceesafe.github.io/CeeSafe/), a memory-safe
systems language that compiles to C. It is built to be especially fast for small objects without giving up
large-object throughput or crash correctness. It runs as a single server or as a Raft-replicated, erasure-coded
cluster.

**Status:** version 0.13.0, December 2026. Milestones M0 to M59 of the [roadmap](ROADMAP.md) are closed. The single
node runs in production. The cluster passes its chaos and linearizability tests, but its S3 and peer ports have no
TLS yet.

| Area | What you get |
|---|---|
| **S3 API** | Objects, multipart, copies, conditional writes, checksums, versioning, Object Lock, lifecycle and storage classes with RestoreObject, tags, CORS, websites, access logs, inventory, notifications, replication, access points, directory buckets (S3 Express) |
| **Identity** | SigV4, users and policies, a subset of the IAM API (enough for Terraform), STS, bucket policies, ACLs, Block Public Access, rate limits, an audit log |
| **Encryption** | SSE-S3, SSE-KMS (file-held keys), SSE-C, bucket defaults, live key rotation, TLS 1.2/1.3 |
| **S3 Tables** | The S3 Tables API and an Iceberg REST catalog (v2 and v3, views, nested namespaces), with compaction, snapshot expiry, orphan removal and table replication, even for engine-encrypted tables |
| **Cluster** | Raft per shard, the journal as the Raft log, linearizable reads, Reed-Solomon coding of cold data, scrub and repair, nodes added and drained live |
| **Operations** | Live config reloads, stats, online backups and `restore`, `fsck`, mail alerts, graceful stop, published container images |

Testing:
- The AWS CLI, rclone, and the boto3, Go, JavaScript, Java and .NET SDKs pass against it.
- So do 377 Ceph s3-tests, PyIceberg, Iceberg Java and Terraform.
- Every write path is swept by a fault injector and a crash model.

CosmoStore's own code is pure CeeSafe, with no C and no `unsafe`. The C beneath it is OpenSSL 3.5 for TLS, and
ngtcp2 and nghttp3 for HTTP/3.

## Documentation

| Document | Read it for |
|---|---|
| [docs/features.md](docs/features.md) | Every feature, by area, with the ADR that designs it |
| [docs/comparison.md](docs/comparison.md) | A feature-by-feature comparison with Amazon S3, STS, IAM, KMS and S3 Tables |
| [docs/deployment.md](docs/deployment.md) | Installing and running it: binary, Docker, Compose, systemd, TLS, backups, alerts, a cluster |
| [docs/use-cases.md](docs/use-cases.md) | Worked examples: app storage, small objects, WORM archives, backups, multi-tenancy, events, DR, an Iceberg lakehouse, CI |
| [docs/compatibility.md](docs/compatibility.md) | The clients tested, their versions and the settings they need |
| [docs/runbooks.md](docs/runbooks.md) | Day-to-day operation: keys, space, encryption, replication, upgrades, the cluster |
| [docs/adr/](docs/adr/) | The design decisions, ADR-0001 to ADR-0182 |
| [ROADMAP.md](ROADMAP.md) | The plan, the milestones and a dated progress log |
| [docs/benchmarks/](docs/benchmarks/) | Dated benchmark reports with raw data |
| [CEESAFE_GAPS.md](CEESAFE_GAPS.md) | What CeeSafe lacked for a storage engine, and which gaps are closed |

---

## Quick start

With Docker:

```sh
mkdir -p cosmo && echo "devkey devsecret" > cosmo/credentials
docker run -d --init --name cosmostore -p 9000:9000 -v "$PWD/cosmo:/srv" \
  ghcr.io/ceesafe/cosmostore:0.13.0 serve /srv/data 0.0.0.0:9000 /srv/credentials
```

From source (`ceesafec` 0.95.72 or later, a C compiler, OpenSSL 3.5 or later):

```sh
git clone https://github.com/CeeSafe/cosmostore.git && cd cosmostore
ceesafec build
echo "devkey devsecret" > creds
out/cosmostore serve /tmp/cosmo 9000 creds &
```

Then use any S3 client:

```sh
export AWS_ACCESS_KEY_ID=devkey AWS_SECRET_ACCESS_KEY=devsecret AWS_REGION=us-east-1
export AWS_ENDPOINT_URL=http://127.0.0.1:9000
aws s3 mb s3://photos
aws s3 cp cat.jpg s3://photos/2026/cat.jpg
aws s3 ls s3://photos --recursive
```

For a production setup with TLS, encryption, backups and alerts, see [docs/deployment.md](docs/deployment.md).

---

## How it works

```text
            S3 / STS / IAM / S3 Tables / Iceberg REST  (CeeSafe.Web: async HTTP/1.1, HTTP/2 and HTTP/3, TLS)
                                   │
         auth (SigV4, policies) · routing · encryption · notifications outbox
                                   │
   ObjectStore ── one journal per shard ──────────────────────────────────────────┐
     │   inline records ≤128 KiB (the journal is the pack)                        │ cluster: the journal
     │   extents ≤64 MiB, synced before the record that names them                │ is the Raft log;
     │   ordered index · checkpoints · compaction · space reserve · fsck          │ extents on a majority,
     └── DurableFile / Fs  (fdatasync, F_FULLFSYNC, directory syncs, failpoints)  │ cold data erasure-coded
```

- **One journal, one order** ([ADR-0001](docs/adr/0001-unified-journal-record-format.md)). Every change, from inline
  PUTs and extent PUTs to deletes, bucket changes and relocations, is a record in one write-ahead journal per shard,
  committed by group commit. No write is acknowledged, and no metadata is published, before its batch is synced.
- **Small objects inline.** An object up to 128 KiB lives in its journal record. There is no per-object file and no
  second copy. This is why 4 KiB PUTs run about nine times faster than on the next durable server.
- **Large objects in extents** ([ADR-0003](docs/adr/0003-extents-for-large-objects.md)), synced before the record
  that points at them.
- **Checkpoints and compaction** ([ADR-0005](docs/adr/0005-checkpoints-and-compaction.md)) run in steps, in the
  background. Recovery replays only what follows the last checkpoint.
- **A crash model** ([ADR-0004](docs/adr/0004-fault-injection-and-crash-model.md)). Every file operation has a
  failpoint, and the sweeps fail each one in turn, then check every key against a model.
- **The cluster** ([ADR-0056](docs/adr/0056-the-cluster.md)) makes each shard's journal its Raft log, so one
  consensus round commits and replicates a small object.

| Path | What it is |
|---|---|
| `src/main.cee` | The command line |
| `src/s3/` | The S3, STS, IAM, KMS, S3 Tables and Iceberg REST layers: routing, SigV4, policies, encryption, notifications, replication, maintenance |
| `src/cluster/` | Raft, the node, membership and rebalancing, extent replication, erasure coding, scrub |
| `src/store/` | `ObjectStore`: buckets, objects, versions, uploads, listing, checkpoints, compaction, backups, and their tests |
| `src/storage/` | The journal, extents, checksums, Reed-Solomon, and `DurableFile`/`Fs` with the fault injector |
| `src/metadata/` | The object model, its codecs, bucket-name rules and the ordered index |
| `deploy/` | The release build, the Dockerfile, the backup and health scripts, and their systemd units |
| `tools/` | The S3 smoke, the SDK and s3-tests matrices, Iceberg checks, chaos and soak tests, and benchmarks |

---

## Command line

```text
cosmostore version
cosmostore serve <dir> <[address:]port> <credentials-file> [domain] [options]
cosmostore node <dir> --cluster-file <file> --node <id> [options]
cosmostore cluster-status --cluster-file <file> --node <id>
cosmostore cluster-join | cluster-leave --cluster-file <file> --node <id>
cosmostore admin <endpoint> <credentials-file> stats | buckets | backup | backups | quota <bucket> [<max-bytes> <max-objects> | off]
cosmostore fsck <dir>
cosmostore restore <backup-dir>/<name> <new-store-dir>
cosmostore bench <dir> <objects> <size-bytes> <batch>
cosmostore soak <dir> <seconds> <keys> <capacity-bytes>
```

### `serve`: a single server

`serve` binds 127.0.0.1 when given only a port. Give `0.0.0.0:9000` or `[::]:9000` to listen on all interfaces. With
the optional `[domain]`, buckets are also addressed as `<bucket>.<domain>`.

| Option | Default | Meaning |
|---|---|---|
| `--tls-cert <pem>` `--tls-key <pem>` | | TLS 1.2/1.3; both files reloaded when they change |
| `--http2` | off | Offer HTTP/2 to TLS clients by ALPN (`h2`, then `http/1.1`); needs TLS. Cleartext HTTP/2 by prior knowledge (h2c) is always taken. |
| `--http3` | off | Also serve HTTP/3 over QUIC on the same port (UDP), and name it in `alt-svc` on HTTP/1.1 and HTTP/2 answers; needs TLS and OpenSSL 3.5 or later |
| `--users-file <file>` | | Users, their keys and identity policies; keys it does not name are refused |
| `--sts-key-file <file>` | | Keys sealing STS session tokens (STS is off without it) |
| `--roles-file <file>` | | Roles for AssumeRole (needs `--sts-key-file`) |
| `--sse-key-file <file>` | | SSE-S3 master keys; the first seals new objects |
| `--kms-key-file <file>` | | SSE-KMS keys; the first is the default |
| `--notify-targets <file>` | | Webhooks that bucket notifications may name |
| `--replication-targets <file>` | | Remote S3 endpoints that replication rules may name |
| `--audit-log <file>` | | A JSON line per request |
| `--rate-limit-address <n>` | off | Requests a second per client address (`503 SlowDown` past it) |
| `--rate-limit-key <n>` | off | Requests a second per access key |
| `--backup-dir <dir>` | | Allows online backups, into this directory on the store's volume |
| `--backup-keep <n>` | 2 | Backups kept |
| `--website-domain <domain>` | | Static websites at `<bucket>.<domain>` |
| `--zone-id <id>` | | The zone of directory buckets (`<base>--<zone>--x-s3`) |
| `--maintain-seconds <n>` | 10 | The upkeep round: checkpoints, compaction, lifecycle, file reloads |
| `--upload-expiry-hours <n>` | 168 | Abort unfinished multipart uploads after this long (0: never) |
| `--access-log-seconds <n>` | | How often server access logs are delivered |
| `--inventory-day-seconds <n>` `--tables-day-seconds <n>` `--restore-hour-seconds <n>` | a day / a day / an hour | Shorter clocks for inventory, table maintenance and restores, for tests |

All the files are read again when they change, so keys, users, roles, targets and certificates change without a
restart. [docs/deployment.md](docs/deployment.md#3-the-files-a-deployment-uses) gives each file's format.

### `node`: a cluster node

`node` needs `--cluster-file` and `--node`. It serves S3 with `--listen <[address:]port> --credentials <file>`; give
both or neither. On the first start into an empty directory, give `--init` (forming the cluster) or `--join`
(joining it, or rejoining after a lost disk).

Its other options:
- **Storage:** `--code-after-seconds` (when extents are erasure-coded; default a day), `--scrub-seconds` (default an
  hour), `--peer-listen`, `--segment-mb`.
- **Addressing:** `--domain` (the virtual-host domain, the positional argument of `serve`), `--website-domain`,
  `--zone-id`.
- **The same as on `serve`:** `--users-file`, `--sts-key-file`, `--roles-file`, `--sse-key-file`, `--kms-key-file`,
  `--notify-targets`, `--replication-targets`, `--access-log-seconds`, `--inventory-day-seconds`,
  `--tables-day-seconds`, `--restore-hour-seconds`.
- **Background work:** `--lifecycle-seconds`, `--tables-compactions`.

`cluster-status` shows each replica's role, term and indexes, with any node whose files differ. `cluster-join` and
`cluster-leave` add a `standby` node and drain one. See [docs/deployment.md §8](docs/deployment.md#8-a-cluster).

### The others

- **`admin`** signs with the first key of a credentials file and needs no access to the store's directory:
  - `stats` returns latencies, syncs, upkeep debt and space as JSON;
  - `buckets` lists every bucket with its contents, quota and settings;
  - `backup` takes an online backup, and `backups` lists them;
  - `quota` reads, sets or removes a bucket's quota.
- **`fsck`** verifies every live object of a stopped store (record and extent CRCs, sizes, MD5s). It exits 1 if
  anything is wrong.
- **`restore`** checks a backup, writes it out as a new store, and checks that store as `fsck` does.
- **`bench`** writes N objects of a size, committing a batch per sync. It then reopens the store, which runs
  recovery, reads every byte back, and prints the rates. Example: `cosmostore bench /tmp/b 100000 1024 256`.
- **`soak`** is the churn test, with kills and restarts: `tools/soak.sh out/cosmostore /data/soak 24 5000 1200000000`.

---

## Building and testing

You need:
- `ceesafec` 0.95.72 or later (`ceesafe.toml`; releases are built with exactly the compiler in
  `deploy/pins.env`);
- git and a C compiler;
- OpenSSL 3.5 or later (on macOS, Homebrew's `openssl@3`), which QUIC's TLS needs (ADR-0184).

CeeSafe.Web is pinned by commit in `ceesafe.toml`, and `ceesafec` fetches it.

```sh
ceesafec check                       # parse, type- and borrow-check
ceesafec build                       # → out/cosmostore
ceesafec test                        # unit, crash and fault-injection tests (no leaks)
ceesafec test --sweep alloc          # every allocation failed in turn
ceesafec fmt --check
tools/s3_smoke.sh                    # the server through the AWS CLI v2
tools/tls_smoke.sh                   # TLS and certificate reload
tools/sdk/boto3.sh                   # also go.sh, js.sh, java.sh, dotnet.sh, rclone.sh
tools/s3tests/run.sh                 # the Ceph s3-tests subset
tools/cluster_s3_smoke.sh            # a three-node cluster through every node
tools/cluster_chaos.sh               # faults and a linearizability check
tools/perf_gate.sh BASE HEAD         # the p99 regression gate
```

CI (`ci.yml`: the checks, tests, smokes and the p99 gate against the previous release) runs when a `v<version>` tag
is pushed, or by hand; run the commands above before pushing. The tag's release waits for CI, builds a reproducible
release (`deploy/build.sh`), runs the smokes inside the image, and publishes `ghcr.io/ceesafe/cosmostore:<version>`
([ADR-0159](docs/adr/0159-pinned-published-release.md)).

### Using the engine in-process

`ObjectStore` (`src/store/object_store.cee`) can be used without the server:

```cee
var store = ObjectStore.open("/var/lib/cosmostore", StoreConfig.defaults())?;
store.createBucket("photos")?;
store.putObject("photos", "2026/cat.jpg", "image/jpeg", bytes, PutCondition.None)?;   // synced on return
store.putObject("photos", "2026/dog.jpg", "image/jpeg", other, PutCondition.IfAbsent)?;
let data = store.getObject("photos", "2026/cat.jpg")?;
let page = store.listObjects("photos", "2026/", "/", start, false, 1000)?;
store.deleteObject("photos", "2026/cat.jpg")?;
store.maintain()?;                    // checkpoint and compact when due
```

Other entry points:
- `stagePut`/`commitStaged`, for one sync per batch;
- `newWriter`/`putFinished` and `openReader`/`getObjectRange`, for streaming;
- `verify`, `usedBytes`, `objectCount`.

`StoreConfig.defaults()` sets:

| Setting | Default |
|---|---|
| Inline objects | ≤ 128 KiB |
| Extents | ≤ 64 MiB |
| Largest PUT | 5 GiB |
| Largest multipart upload | 5 TiB |
| Checkpoint | every 64 MiB of journal |
| Compaction | below 50% live |
| Space reserve | 256 MiB |
| Segments | 128 MiB |
| Group-commit batch | ≤ 32 MiB |
| Smallest part | 5 MiB |
| Upload expiry | 7 days |

---

## Performance

These numbers are from a Debian 13 server (Xeon E3-1245 V2, a SATA SSD with power-loss protection), each server
pinned to two cores, on 12 Nov 2026 ([report and raw data](docs/benchmarks/2026-11-12-comparison-pinned.md)). The
table gives operations a second, with every CosmoStore write synced.

| Workload | CosmoStore | Next durable server |
|---|---:|---:|
| 4 KiB PUT, concurrency 32 | 11,363 | 1,215 (SeaweedFS, fsync) |
| 4 KiB GET, concurrency 32 | 26,737 | 7,727 (RustFS) |
| HEAD, concurrency 32 | 32,681 | 13,248 (RustFS) |
| 1 MiB PUT, concurrency 128 | 265 | 243 (RustFS) |
| 1 MiB GET, concurrency 32 | 1,539 | 1,020 (SeaweedFS, fsync) |

CosmoStore leads the durable servers among SeaweedFS 4.53, Garage v2.5.0 and RustFS 1.0.4 in 59 of 60 cells. Servers
that do not sync are ahead on some single-client writes.

---

## Known limits

Compared with AWS ([full comparison](docs/comparison.md)):

**Not supported:**
- **Accounts and federation:** one account; no Organizations, SAML or web-identity federation.
- **Signing:** no SigV2 or SigV4a.
- **Analytics and bulk services:** no S3 Select, Object Lambda, Batch Operations, Storage Lens, or the
  Intelligent-Tiering, analytics and metrics configurations.
- **Encryption:** no DSSE-KMS and no bucket keys.

**Supported, but not as on AWS:**
- **KMS:** SSE-KMS keys are held in a local file, not by a KMS service.
- **Storage classes:** classes and transitions are recorded and reported, but every class is stored on the same disks.
- **Notifications:** sent to HTTP(S) webhooks only.
- **Replication:** new objects only, with prefix filters only.

**On a cluster:**
- a PUT of up to 5 GiB, and a part of up to 5 GiB, as on S3; other request bodies of at most 64 MiB;
- SSE-C only with both the S3 port and the peer port over TLS, from a client connected over TLS (ADR-0186);
- no rate limits, audit log or online backups.

**Platforms:** Linux and macOS. Windows is not supported.

**Next:** the open roadmap items are:
- **A:** restore drills on a timer;
- **B:** a second route for the alerts;
- **C:** `ExistingObjectReplication`;
- **D:** a Glue Data Catalog;
- **L:** replicas with their own keys.

See [ROADMAP.md](ROADMAP.md).

## License

CosmoStore is licensed under the GNU General Public License, version 2 only ([COPYING](COPYING)).
