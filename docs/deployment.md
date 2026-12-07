# Deploying CosmoStore

This guide takes CosmoStore from a laptop trial to a TLS server with backups and alerts, and then to a cluster.
[runbooks.md](runbooks.md) covers day-to-day operation. [features.md](features.md) covers what each option turns on.

- [1. Get the binary](#1-get-the-binary)
- [2. A first server in one minute](#2-a-first-server-in-one-minute)
- [3. The files a deployment uses](#3-the-files-a-deployment-uses)
- [4. A production single node](#4-a-production-single-node)
- [5. Docker and Compose](#5-docker-and-compose)
- [6. systemd without Docker](#6-systemd-without-docker)
- [7. Backups, restores and alerts](#7-backups-restores-and-alerts)
- [8. A cluster](#8-a-cluster)
- [9. Upgrades](#9-upgrades)
- [10. Checklist](#10-checklist)

---

## 1. Get the binary

### The published image

Each `v<version>` tag publishes `ghcr.io/ceesafe/cosmostore:<version>` and, for non-prerelease versions, `:latest`.
The image is public and built for linux/amd64. The release workflow builds it from a reproducible C release with a
pinned compiler, then runs the S3, stop and backup smokes inside that same image before pushing it
([ADR-0159](adr/0159-pinned-published-release.md)).

```sh
docker pull ghcr.io/ceesafe/cosmostore:0.13.0
docker run --rm ghcr.io/ceesafe/cosmostore:0.13.0          # prints: cosmostore 0.13.0
docker buildx imagetools inspect ghcr.io/ceesafe/cosmostore:0.13.0   # the digest to pin
```

Each image records its provenance in `/usr/share/cosmostore/BUILD`: the commit, the compiler version, the pinned
dependency commits and the SHA-256 of the generated C. Pin production by digest (`…@sha256:…`), not by tag.

### From source

You need:
- `ceesafec` 0.95.65 or later (`ceesafe.toml`);
- git and a C compiler;
- OpenSSL 3.5 or later (on macOS, Homebrew's `openssl@3`), which QUIC's TLS needs (ADR-0184).

CeeSafe.Web is pinned by commit in `ceesafe.toml`, and `ceesafec` fetches it.

```sh
git clone https://github.com/CeeSafe/cosmostore.git
cd cosmostore
ceesafec check
ceesafec build            # → out/cosmostore
out/cosmostore version
```

### A release tarball

`deploy/build.sh` makes what CI publishes. It requires exactly the compiler in `deploy/pins.env`, a clean tree and no
`[patch]` table. It emits the C twice from `git archive HEAD` and requires the two outputs to be byte-identical. It
then packs `out/release/cosmostore-<version>-<commit>.tar.gz` with the C, a `compile.sh`, the Dockerfiles and a
`BUILD` file. On any Linux machine with gcc and OpenSSL 3.5 or later headers (Ubuntu 26.04's, say):

```sh
tar xzf cosmostore-0.13.0-*.tar.gz && cd cosmostore-0.13.0-*/c && sh compile.sh   # CC and CFLAGS are honoured
```

---

## 2. A first server in one minute

```sh
printf 'devkey devsecret\n' > creds
mkdir -p /tmp/cosmo
out/cosmostore serve /tmp/cosmo 9000 creds &          # 127.0.0.1:9000

export AWS_ACCESS_KEY_ID=devkey AWS_SECRET_ACCESS_KEY=devsecret AWS_REGION=us-east-1
aws --endpoint-url http://127.0.0.1:9000 s3 mb s3://photos
aws --endpoint-url http://127.0.0.1:9000 s3 cp cat.jpg s3://photos/2026/cat.jpg
aws --endpoint-url http://127.0.0.1:9000 s3 ls s3://photos --recursive
aws --endpoint-url http://127.0.0.1:9000 s3 presign s3://photos/2026/cat.jpg --expires-in 600
```

The same server with Docker:

```sh
mkdir -p cosmo && printf 'devkey devsecret\n' > cosmo/credentials
docker run --rm --init -p 9000:9000 -v "$PWD/cosmo:/srv" ghcr.io/ceesafe/cosmostore:0.13.0 \
  serve /srv/data 0.0.0.0:9000 /srv/credentials
```

Settings for SDK clients:
- **boto3:** `boto3.client("s3", endpoint_url="http://127.0.0.1:9000", config=Config(signature_version="s3v4"))`.
  CosmoStore takes SigV4 only. For CRC32C and CRC64NVME checksums, `pip install "boto3[crt]"`.
- **JavaScript SDK v3:** set `forcePathStyle: true` unless you give a domain (below). For presigned PUTs, set
  `requestChecksumCalculation: "WHEN_REQUIRED"`.
- **rclone:** `type = s3`, `provider = Other`, `endpoint = http://127.0.0.1:9000`.

[compatibility.md](compatibility.md) lists every tested client and the settings each one needs.

---

## 3. The files a deployment uses

CosmoStore reads no environment variables: its configuration is the command line and the files below. `#` starts a
comment line in each of them. Files marked "live" are read again when they change, within one upkeep round
(`--maintain-seconds`, 10 s by default), with no restart.

| File | Flag | Format | Live |
|---|---|---|---|
| Credentials | positional (`serve`), `--credentials` (`node`) | `<access-key> <secret-key>` per line | yes |
| Users | `--users-file` | `account <key>[,<key>…]`, and `<name>:<id> <key>[,<key>…] <policy JSON>` | yes |
| Roles | `--roles-file` (needs `--sts-key-file`) | `<name> <max-session-seconds 900..43200> <policy JSON>` | yes |
| STS keys | `--sts-key-file` | `<key-id> <base64 of 32 bytes>` | yes |
| SSE-S3 master keys | `--sse-key-file` | `<key-id> <base64 of 32 bytes>`; the first seals new objects | yes |
| SSE-KMS keys | `--kms-key-file` | `<key-id> <base64 of 32 bytes>`; the first is the default key | yes |
| Webhooks | `--notify-targets` | `<id> <http(s)-url>` | yes |
| Replication targets | `--replication-targets` | `<id> <url> <access-key> <secret-key> [region]` | yes |
| TLS | `--tls-cert`, `--tls-key` | PEM chain (leaf first) and its key | yes |
| Cluster | `--cluster-file` | see [§8](#8-a-cluster) | no |

### Examples

```text
# credentials: the first key is the operator's (admin signs with it, and only it may take backups)
AKIAOPERATOR01  Wl9pY2tlZC1vcGVyYXRvci1zZWNyZXQ
appkey          appsecret
```

```text
# users: the account's keys, then users with identity policies (IAM's grammar, decided as IAM decides within one account)
# With a users file, a credentials key named neither as the account's nor a user's is refused.
account AKIAOPERATOR01
reader:AIDAREADER0001 appkey {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::photos","arn:aws:s3:::photos/*"]}]}
```

```text
# roles, for STS AssumeRole
uploader 3600 {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::incoming/*"}]}
```

```sh
# a key file (SSE-S3, SSE-KMS or STS): one line per key
printf 'k2026a %s\n' "$(head -c 32 /dev/urandom | base64)" > sse.keys
chmod 600 sse.keys
```

```text
# notify targets: a bucket's rule names one as arn:cosmostore:sqs::<id>:webhook
orders https://hooks.example.com/s3-events

# replication targets: another S3 endpoint (CosmoStore or AWS) a replication rule may name
dr https://s3.dr.example.com AKIADR0001 drsecret eu-west-1
```

Users and roles can also be made through the IAM API (`aws iam create-user …`), and then they live in the store
([features.md](features.md#identity-and-access)). The files and the API work together, and each name may be defined
only once.

---

## 4. A production single node

```sh
cosmostore serve /data/cosmostore/data 0.0.0.0:9000 /etc/cosmostore/credentials s3.example.com \
  --tls-cert /etc/cosmostore/tls/fullchain.pem --tls-key /etc/cosmostore/tls/privkey.pem \
  --users-file /etc/cosmostore/users \
  --sse-key-file /etc/cosmostore/sse.keys --kms-key-file /etc/cosmostore/kms.keys \
  --sts-key-file /etc/cosmostore/sts.keys --roles-file /etc/cosmostore/roles \
  --notify-targets /etc/cosmostore/webhooks --replication-targets /etc/cosmostore/replication \
  --audit-log /var/log/cosmostore/audit.jsonl \
  --rate-limit-address 2000 --rate-limit-key 5000 \
  --backup-dir /data/cosmostore/backups --backup-keep 2
```

What the options do:
- **`s3.example.com`** (the positional domain) turns on virtual-host addressing, `<bucket>.s3.example.com`, next to
  path-style. Give the domain and its wildcard a DNS record and a certificate. Add `--website-domain
  web.example.com` to serve static websites at `<bucket>.web.example.com`, and `--zone-id use1-az1` to name the zone
  of directory buckets.
- **TLS** is 1.2/1.3. The server reloads renewed files (from certbot, for example) within a round. Add `--http2` to
  offer HTTP/2 by ALPN: clients that offer `h2` (Go's SDK, rclone, curl) then multiplex their requests on one
  connection, and the others stay on HTTP/1.1. Add `--http3` to serve HTTP/3 over QUIC on the same port: open it
  for UDP as well as TCP (`-p 443:443/tcp -p 443:443/udp`). Browsers and curl move to it from the `alt-svc` header;
  the AWS SDKs and CLI do not speak it. Behind a proxy, the proxy chooses the protocol on each side.
  Without TLS, requests are still authenticated, but their bytes can be read on the network. SSE-C is refused
  without TLS.
- **The volume:** the store's directory needs a filesystem with working `fsync` (ext4, XFS, APFS). Writes stop
  with 507 `InsufficientStorage` before the volume's free space falls into a 256 MiB reserve. Deletes still work
  then, so a full store can always free itself. Watch free space ([§7](#7-backups-restores-and-alerts)).
- **The backup directory** must be on the store's volume, because a backup is made of hard links. The server checks
  this at start.
- **Open files:** the server raises its own limit at start to the most the system allows, and logs it.
- **Stopping:** SIGTERM drains requests in flight for up to 20 s, writes a checkpoint and exits 0. Give the service
  manager a stop timeout above that (30 s). A second SIGTERM ends the process at once. SIGHUP is ignored. Only one
  process may open a store.

The start logs each phase, then `opened in N s` and `serving S3 on …`. Set a health check's start period to several
times the `opened in` figure, and at least 60 s.

### Putting a reverse proxy in front

CosmoStore can terminate TLS itself, so a proxy is optional. If you use one (for example, to share port 443):
- pass the `Host` header through unchanged, because SigV4 signs it;
- do not buffer or rewrite bodies;
- allow request bodies of 5 GiB;
- set long timeouts: a long CopyObject answers 200 at once, then sends a space every 10 s.

```nginx
server {
    listen 443 ssl;
    server_name s3.example.com *.s3.example.com;
    client_max_body_size 0;
    proxy_request_buffering off;
    proxy_buffering off;
    proxy_read_timeout 1h;
    location / {
        proxy_pass http://127.0.0.1:9000;
        proxy_set_header Host $host;
        proxy_http_version 1.1;
    }
}
```

The audit log and the rate limits then see the proxy's address as the client.

---

## 5. Docker and Compose

The image's entrypoint is `/usr/local/bin/cosmostore`, and its stop signal is SIGTERM. It declares no `USER`,
`EXPOSE` or `VOLUME`: you choose the port and the mounts.

```yaml
# compose.yaml
services:
  cosmostore:
    image: ghcr.io/ceesafe/cosmostore:0.13.0     # pin by digest in production: …@sha256:<digest>
    container_name: cosmostore
    init: true                                    # reaps children and forwards SIGTERM
    stop_grace_period: 30s                        # longer than the 20 s drain
    restart: unless-stopped
    ports:
      - "9000:9000"
    volumes:
      - /data/cosmostore:/data/cosmostore         # data/ and backups/ on one volume
      - /etc/cosmostore:/etc/cosmostore:ro
    command: >
      serve /data/cosmostore/data 0.0.0.0:9000 /etc/cosmostore/credentials s3.example.com
      --tls-cert /etc/cosmostore/tls/fullchain.pem --tls-key /etc/cosmostore/tls/privkey.pem
      --sse-key-file /etc/cosmostore/sse.keys
      --backup-dir /data/cosmostore/backups --backup-keep 2
```

For a health check, use `deploy/health.py` (§7) or your monitor's TCP check on the port. `admin` verifies the
server's certificate, so call it by a name the certificate covers. To run the admin commands, use the binary inside the container:

```sh
docker exec cosmostore cosmostore admin http://127.0.0.1:9000 /etc/cosmostore/credentials buckets
docker exec cosmostore cosmostore admin http://127.0.0.1:9000 /etc/cosmostore/credentials quota photos 107374182400 1000000
```

To run `fsck` on a stopped store:

```sh
docker compose stop cosmostore
docker run --rm -v /data/cosmostore:/data/cosmostore ghcr.io/ceesafe/cosmostore:0.13.0 fsck /data/cosmostore/data
docker compose start cosmostore
```

---

## 6. systemd without Docker

```ini
# /etc/systemd/system/cosmostore.service
[Unit]
Description=CosmoStore S3 server
After=network-online.target
Wants=network-online.target

[Service]
User=cosmostore
Group=cosmostore
ExecStart=/usr/local/bin/cosmostore serve /data/cosmostore/data 0.0.0.0:9000 /etc/cosmostore/credentials \
  --tls-cert /etc/cosmostore/tls/fullchain.pem --tls-key /etc/cosmostore/tls/privkey.pem \
  --sse-key-file /etc/cosmostore/sse.keys --backup-dir /data/cosmostore/backups
KillSignal=SIGTERM
TimeoutStopSec=30
Restart=on-failure
LimitNOFILE=1048576
NoNewPrivileges=true
ProtectSystem=strict
ReadWritePaths=/data/cosmostore

[Install]
WantedBy=multi-user.target
```

```sh
useradd --system --home /data/cosmostore cosmostore
install -d -o cosmostore -g cosmostore /data/cosmostore/data /data/cosmostore/backups
systemctl enable --now cosmostore
journalctl -u cosmostore -f
```

The service needs read access to the key files and the certificate, and write access only to `/data/cosmostore`
(and to the audit log, if one is set).

---

## 7. Backups, restores and alerts

### Backups of a running server ([ADR-0161](adr/0161-backups-of-a-running-server.md))

With `--backup-dir`, the operator key (the first line of the credentials file) can take a consistent backup
without stopping the server. A backup is hard links to the latest checkpoint, the journal segments before it and the
extents it names, so it costs no copy.

```sh
cosmostore admin https://127.0.0.1:9000 /etc/cosmostore/credentials backup    # → {"name":"20261206T023000Z-…", …}
cosmostore admin https://127.0.0.1:9000 /etc/cosmostore/credentials backups   # lists them
```

A backup is complete once its `BACKUP` file is whole. `--backup-keep` (2 by default) sets how many stay on the volume.
Only one backup runs at a time; a second request gets 409. A backup holds the data only: keep the credentials, key
files, targets files and certificates elsewhere. **Without the SSE key files, encrypted objects cannot be
read.**

### Copying backups off the box

`deploy/backup.sh` takes a backup and rsyncs it to another host. It uses `--link-dest`, so each night sends only
new files, and it sends `BACKUP` last. It keeps the newest copy of each of the last `KEEP_DAILY` days (7) and
`KEEP_WEEKLY` ISO weeks (4). `deploy/backup.conf.example` documents its settings: `BOX`, `DEST`, `BACKUP_DIR`,
`ADMIN`, `ENDPOINT`, `CREDENTIALS`, `SSH_KEY`. On the receiving host, restrict the key to one directory with
rrsync:

```text
# ~cosmobackup/.ssh/authorized_keys on the receiver
from="203.0.113.10",command="/usr/bin/rrsync /data/cosmostore-copies/box-a",restrict ssh-ed25519 AAAA… cosmobackup
```

`deploy/cosmostore-backup.service` and `.timer` run it nightly at 02:30, idle-priority. Adjust the paths in the
units to where you install the script.

### Restoring

```sh
cosmostore restore /data/cosmostore/backups/20261206T023000Z-1234567 /data/cosmostore/data-restored
```

`restore` checks the backup, writes a new store from it, and checks the new store as `fsck` does. Point `serve` at
the new directory, with the same key files. Practise this: a restore drill on another box is the only proof that
the backups work.

### Alerts ([ADR-0163](adr/0163-told-when-production-is-wrong.md))

`deploy/health.py` (with `cosmostore-health.timer`, every 15 minutes) runs these checks:

| Check | Fails when |
|---|---|
| `server` | `admin stats` does not answer within 10 s |
| `journal` | the journal has failed (the store is then fail-stop and refuses writes) |
| `backup` | the newest backup is older than `BACKUP_MAX_HOURS` (26), or the backup unit failed |
| `copy` | the newest copy received from the peer is older than `COPY_MAX_HOURS` (26) |
| `disk` | the data volume has less than `MIN_FREE_PERCENT` (15) free |
| `log` | the log has lines such as `journal failed`, `maintenance failed:`, `a backup failed:` |

It sends mail on each change of state, again every `REMIND_HOURS` (24) while a check keeps failing, and a summary on
Mondays (`cosmostore-health-summary.timer`). It also appends JSON lines (`cosmostore.<box>.health.<check>`) to
`STATE_DIR/health.jsonl`. It configures mail through a Postmark-compatible HTTP API (`MAIL_API`, `MAIL_TOKEN`);
`deploy/health.conf.example` has every setting. Keep `health.conf` at mode 600.

For metrics, `GET /_cosmostore/stats` (signed; `cosmostore admin … stats`) returns JSON with the request latencies, the
syncs, the upkeep debt and the space.

---

## 8. A cluster

A cluster replicates each shard of buckets over Raft and serves S3 through every node
([ADR-0056](adr/0056-the-cluster.md) to ADR-0070; [runbooks.md § A cluster](runbooks.md#a-cluster-preview-m6)).
Plan for three nodes or more, each in its own failure domain.

### The cluster file (the same on every node)

```text
cluster 00c0ffee00c0ffee          # 16 hex digits, unique per cluster
shards 16                         # 1..256; buckets are hashed onto shards
replicas 3                        # 1..7, at most the node count
secret-file /etc/cosmostore/cluster.key
node 1 peer=10.0.0.1:7000 domain=rack-a
node 2 peer=10.0.0.2:7000 domain=rack-b
node 3 peer=10.0.0.3:7000 domain=rack-c
node 4 peer=10.0.0.4:7000 domain=rack-a standby    # may be added later with cluster-join
```

```sh
head -c 32 /dev/urandom | base64 > /etc/cosmostore/cluster.key   # copy to every node; as secret as the access keys
chmod 600 /etc/cosmostore/cluster.key
```

### Forming it

On each of nodes 1–3, on the first start into an empty directory:

```sh
cosmostore node /data/cosmo-node --cluster-file /etc/cosmostore/cluster --node 1 \
  --listen 0.0.0.0:9000 --credentials /etc/cosmostore/credentials \
  --sse-key-file /etc/cosmostore/sse.keys --kms-key-file /etc/cosmostore/kms.keys \
  --domain s3.example.com --init
```

Start later restarts without `--init`. Each node's S3 port takes any request and forwards it to its bucket's leader.
A write is answered once a majority of the shard's replicas hold it. Without `--listen` and `--credentials`, a node
replicates but serves no S3.

```sh
cosmostore cluster-status --cluster-file /etc/cosmostore/cluster --node 1
```

`cluster-status` prints one line per replica (shard, role, term, leader, last, commit, applied). It also reports
any node whose files differ from the others', and ends with a `# scrub …` line. Each shard should have exactly one
leader.

### Day two

- **Adding a node:** list it as `standby` from the start. Start it with `--join`, then run
  `cosmostore cluster-join --cluster-file … --node 4`. Shards move onto it one replica at a time.
- **Removing a node:** run `cluster-leave`, wait until `cluster-status` shows it in no shard's voters or learners,
  then stop it.
- **A lost disk:** run `cluster-leave`, then restart the node with `--join` on an empty directory, then run
  `cluster-join`. Never use `--init` here.
- **Rolling upgrades:** restart one node at a time. Move to the next only once the first's replicas have reached
  the others' applied index. A node reads older formats, so upgrade forwards only.
- **Erasure coding:** with three voters or more, a large object's extents are coded with Reed-Solomon once they are
  a day old (`--code-after-seconds`): 2+1 on three voters, 3+2 on five. Sealed journal segments are coded too. The
  first read of a cold coded object may answer 503 while it is decoded, so let clients retry
  (`AWS_MAX_ATTEMPTS=5`).
- **Scrub:** every node checks its replicas once an hour (`--scrub-seconds`) and repairs a damaged copy from a
  peer.

### Network and limits

- **The peer port** is plain HTTP unless the cluster file says `peer-tls ca=<pem>`. Every message is signed with
  HMAC-SHA256 under the cluster secret, with a time and a nonce, either way; without TLS the traffic can be read, so
  keep plain peer ports on a private network or a VPN.
- **Peer TLS** (ADR-0186 §2): make the cluster's own CA and a certificate for each node with
  `tools/cluster_ca.sh <dir> <cluster-file>` (each names its node's `peer=` IP address), add
  `peer-tls ca=<dir>/ca.pem` to the cluster file, copy `ca.pem` and each node's `node<id>.pem` and `node<id>.key` to
  that node, and start every node with `--peer-cert node<id>.pem --peer-key node<id>.key`. Keep `ca.key` off the nodes.
  A node trusts only that CA on the peer port and checks that the certificate names the address it dialled. The line
  changes the cluster file's digest, so every node moves to it together: stop them all, change the file, start them
  all. A certificate is renewed in place (`tools/cluster_ca.sh <dir> <cluster-file> <id>`) and reloaded.
- **Clocks** must be within 60 s of each other (run NTP).
- **The S3 port of a cluster takes TLS** as `serve` does: give each node `--tls-cert <pem> --tls-key <pem>` (its own
  certificate, naming the address clients use), and `--http2` to offer HTTP/2 by ALPN. The files are reloaded when
  they change (ADR-0186). SSE-C is taken when both the S3 port and the peer port are over TLS and the client connected over TLS, else refused, since
  its keys would cross a plain link.
- **Request bodies:** a PUT or a part of up to 5 GiB, as on S3, streamed to its shard's leader and written there as
  it arrives (ADR-0186): a node holds buffers, not bodies, and at most two pushed 64 MiB extents at a time. Other
  request bodies (a browser's POST upload, a batch delete) are held, up to 64 MiB. Answers of any size are streamed.
- **Not on a cluster:** rate limits, the audit log and online backups (`admin … backup` answers 501). Back a
  cluster up by replication to another bucket or server, and watch it with `cluster-status`.

---

## 9. Upgrades

1. Take a backup (`admin … backup`), and keep it until the new version has run for a while.
2. Pull the new image by digest, or install the new binary.
3. Restart. A newer build reads every older store format, but an older build cannot read a store a newer one has
   written.
4. Optionally, stop the server and run `fsck` on the store.
5. To roll back after the new version has written, restore the backup with the old version.

The release notes and the `ROADMAP.md` progress log say which versions change a format.

---

## 10. Checklist

- [ ] The binary or image is pinned by digest.
- [ ] The store is on a dedicated volume with real `fsync`, and the backup directory is on that same volume.
- [ ] The credentials file has the operator key first, and key files are mode 600 and backed up off the box.
- [ ] TLS is on, or a TLS proxy is in front, and DNS covers `*.<domain>` if virtual-host addressing is used.
- [ ] The stop timeout is at least 30 s, with an init process under Docker.
- [ ] Nightly backups are copied off the box, and a restore drill has passed.
- [ ] `health.py` (or your own monitor of `/_cosmostore/stats` and the free space) alerts someone.
- [ ] Cluster only: peer ports are on a private network, clocks run NTP, and nodes sit in distinct failure domains.
