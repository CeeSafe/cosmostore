# Use cases

Worked examples of what CosmoStore is used for. Each one starts from a running server: see
[deployment.md](deployment.md). The commands use the AWS CLI v2 with these settings:

```sh
export AWS_ACCESS_KEY_ID=… AWS_SECRET_ACCESS_KEY=… AWS_REGION=us-east-1
export AWS_ENDPOINT_URL=https://s3.example.com:9000      # the CLI and SDKs read this for every service
```

- [1. Application file storage (uploads, invoices, media)](#1-application-file-storage)
- [2. Many small objects: thumbnails, events, chat attachments](#2-many-small-objects)
- [3. Browser uploads with presigned URLs and POST forms](#3-browser-uploads)
- [4. Compliance archive with WORM retention](#4-compliance-archive-with-worm-retention)
- [5. Backup target for restic, rclone and databases](#5-backup-target)
- [6. Multi-tenant storage with users, roles and STS](#6-multi-tenant-storage)
- [7. Event-driven processing with webhooks](#7-event-driven-processing)
- [8. Disaster recovery: replication to a second site or to AWS](#8-disaster-recovery)
- [9. A self-hosted Iceberg lakehouse](#9-a-self-hosted-iceberg-lakehouse)
- [10. Static websites and asset hosting](#10-static-websites)
- [11. Local and CI stand-in for Amazon S3](#11-local-and-ci-stand-in-for-amazon-s3)
- [12. A highly available cluster](#12-a-highly-available-cluster)

---

## 1. Application file storage

This is the most common use: an application keeps its files (generated PDFs, user uploads, media) in buckets, and
each file is written once and read many times.

```sh
aws s3 mb s3://invoices
aws s3api put-bucket-versioning --bucket invoices --versioning-configuration Status=Enabled
aws s3api put-bucket-encryption --bucket invoices \
  --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"AES256"}}]}'
```

```python
import boto3
from botocore.config import Config

s3 = boto3.client("s3", endpoint_url="https://s3.example.com:9000",
                  config=Config(signature_version="s3v4"))
s3.put_object(Bucket="invoices", Key="2026/12/INV-000123.pdf", Body=pdf_bytes,
              ContentType="application/pdf", ChecksumAlgorithm="CRC32C",
              IfNoneMatch="*")                 # never overwrite an issued invoice
url = s3.generate_presigned_url("get_object", Params={"Bucket": "invoices", "Key": "2026/12/INV-000123.pdf"},
                                ExpiresIn=600)
```

- `IfNoneMatch="*"` makes the write create-only: a second PUT of the key gets `412 PreconditionFailed`.
- Checksums are verified on arrival, stored, and returned with `ChecksumMode="ENABLED"`.
- Add a quota so one tenant or bug cannot fill the disk:
  `cosmostore admin https://s3.example.com:9000 creds quota invoices 536870912000 50000000` (500 GB, 50M objects).

## 2. Many small objects

Objects up to 128 KiB are stored inside the journal record that commits them. There is no file per object, and many
concurrent PUTs share one disk sync. This is where CosmoStore is furthest ahead: about 11,000 synced 4 KiB PUTs and
27,000 GETs a second on two cores in the benchmark.

Workloads that fit:
- thumbnails and avatars;
- IoT readings or analytics events, one object each;
- chat attachments;
- per-request JSON documents;
- package-registry metadata;
- feature-flag snapshots.

```sh
# 100k objects of 1 KiB, 256 per sync, then recover and verify: a quick check of a disk
cosmostore bench /data/bench 100000 1024 256
```

Tips:
- Use many concurrent clients: group commit turns their PUTs into one sync.
- Lists walk an ordered index, so prefix layouts like `device/<id>/<yyyy>/<mm>/<dd>/…` list cheaply.
- Expire old data with lifecycle rather than deleting key by key:

```sh
aws s3api put-bucket-lifecycle-configuration --bucket telemetry --lifecycle-configuration \
  '{"Rules":[{"ID":"30d","Status":"Enabled","Filter":{"Prefix":"raw/"},"Expiration":{"Days":30}}]}'
```

## 3. Browser uploads

You can let browsers upload directly, without passing the bytes through your application.

**A presigned PUT** (JavaScript SDK v3):

```js
import { S3Client, PutObjectCommand } from "@aws-sdk/client-s3";
import { getSignedUrl } from "@aws-sdk/s3-request-presigner";

const s3 = new S3Client({ endpoint: "https://s3.example.com:9000", region: "us-east-1",
                          forcePathStyle: true, requestChecksumCalculation: "WHEN_REQUIRED" });
const url = await getSignedUrl(s3, new PutObjectCommand({ Bucket: "uploads", Key: `u/${userId}/${name}` }),
                               { expiresIn: 300 });
// browser: fetch(url, { method: "PUT", body: file })
```

**A POST form** with a policy limiting size and prefix uses boto3's `generate_presigned_post` (SigV4). Allow the
browser's origin with CORS:

```sh
aws s3api put-bucket-cors --bucket uploads --cors-configuration \
  '{"CORSRules":[{"AllowedOrigins":["https://app.example.com"],"AllowedMethods":["PUT","POST","GET"],"AllowedHeaders":["*"],"MaxAgeSeconds":3000}]}'
```

Abort abandoned multipart uploads sooner than the default 7 days:
`{"Rules":[{"ID":"mpu","Status":"Enabled","Filter":{"Prefix":""},"AbortIncompleteMultipartUpload":{"DaysAfterInitiation":1}}]}`.

## 4. Compliance archive with WORM retention

Object Lock keeps versions from being deleted or overwritten for a retention period. Use it for records that law or
policy says must be kept: invoices, audit trails, medical or financial documents.

```sh
aws s3api create-bucket --bucket records --object-lock-enabled-for-bucket
aws s3api put-object-lock-configuration --bucket records --object-lock-configuration \
  '{"ObjectLockEnabled":"Enabled","Rule":{"DefaultRetention":{"Mode":"COMPLIANCE","Years":7}}}'

aws s3api put-object --bucket records --key 2026/ledger.csv --body ledger.csv
aws s3api delete-object --bucket records --key 2026/ledger.csv --version-id <id>   # → AccessDenied until 2033
aws s3api put-object-legal-hold --bucket records --key 2026/ledger.csv --legal-hold Status=ON
```

Add these to round it out:
- `put-public-access-block` with all four settings;
- a bucket policy denying `s3:PutObject` without `aws:SecureTransport`;
- `serve --audit-log`, for a record of who did what.

A lifecycle rule may transition old versions to `GLACIER` or `DEEP_ARCHIVE`. Those are labels here, but reads then
need RestoreObject, just as on AWS, so tools written for AWS behave the same.

## 5. Backup target

CosmoStore is a durable S3 target for backup tools. Combined with versioning and Object Lock, ransomware with the
backup client's key cannot erase history.

```sh
# restic
export AWS_ACCESS_KEY_ID=backupkey AWS_SECRET_ACCESS_KEY=…
restic -r s3:https://s3.example.com:9000/restic-laptop init
restic -r s3:https://s3.example.com:9000/restic-laptop backup ~/Documents

# rclone (~/.config/rclone/rclone.conf: type = s3, provider = Other, endpoint = https://s3.example.com:9000)
rclone sync /srv/photos cosmo:photos --checksum

# PostgreSQL base backups and WAL with WAL-G, pgBackRest or Barman's S3 support work the same way:
# point their endpoint at CosmoStore and use path-style or the configured domain.
```

Give each backup client a user that may only write to its own bucket ([§6](#6-multi-tenant-storage)). Lock the
bucket in GOVERNANCE mode so that only an operator can shorten retention.

## 6. Multi-tenant storage

Give each tenant or service a user with a policy scoped to its buckets. Hand out short-lived credentials through
STS.

```sh
aws iam create-user --user-name tenant-a
aws iam create-access-key --user-name tenant-a          # give these to tenant A
aws iam put-user-policy --user-name tenant-a --policy-name own-bucket --policy-document '{
  "Version":"2012-10-17",
  "Statement":[{"Effect":"Allow","Action":"s3:*",
                "Resource":["arn:aws:s3:::tenant-a","arn:aws:s3:::tenant-a/*"]}]}'
```

The same works in Terraform, with `aws_iam_user`, `aws_iam_access_key`, `aws_iam_policy`,
`aws_iam_user_policy_attachment`, `aws_iam_group` and `aws_iam_role`, configured with `endpoints { iam = …, s3 = …,
sts = … }`.

**Short-lived credentials** for a job or a browser session:

```sh
aws iam create-role --role-name uploader --assume-role-policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::000000000000:user/ci"},"Action":"sts:AssumeRole"}]}'
aws iam put-role-policy --role-name uploader --policy-name put --policy-document '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3:PutObject","Resource":"arn:aws:s3:::incoming/*"}]}'
aws sts assume-role --role-arn arn:aws:iam::000000000000:role/uploader --role-session-name build-42 --duration-seconds 900
```

STS needs `--sts-key-file`. Set per-key rate limits (`--rate-limit-key`) so that one tenant cannot starve the
others. Access points give a tenant its own name and policy over a shared bucket.

## 7. Event-driven processing

Run code when objects arrive: thumbnailing, virus scanning, indexing, ETL. Events go to HTTP webhooks at least once
and in order, from an outbox in the journal, so a crash or restart loses none.

```text
# /etc/cosmostore/webhooks  (serve --notify-targets /etc/cosmostore/webhooks)
thumbs https://workers.internal/hooks/s3
```

```sh
aws s3api put-bucket-notification-configuration --bucket photos --notification-configuration '{
  "QueueConfigurations":[{"Id":"new-images","QueueArn":"arn:cosmostore:sqs::thumbs:webhook",
    "Events":["s3:ObjectCreated:*"],
    "Filter":{"Key":{"FilterRules":[{"Name":"prefix","Value":"raw/"},{"Name":"suffix","Value":".jpg"}]}}}]}'
```

The webhook receives S3's event JSON (`Records[].s3.bucket.name`, `…object.key`, `size`, `eTag`, `versionId`).
Answer 2xx to acknowledge, and make the handler idempotent: a retry may deliver an event twice.

## 8. Disaster recovery

**Replication** copies every new version to a second CosmoStore, or to AWS itself, keeping version ids and ETags.

```text
# serve --replication-targets /etc/cosmostore/replication
dr https://s3.dr.example.com AKIADR0001 drsecret us-east-1
```

```sh
aws s3api put-bucket-versioning --bucket photos --versioning-configuration Status=Enabled
aws s3api put-bucket-replication --bucket photos --replication-configuration '{
  "Role":"arn:aws:iam::000000000000:role/r",
  "Rules":[{"ID":"all","Priority":1,"Status":"Enabled","Filter":{"Prefix":""},
            "DeleteMarkerReplication":{"Status":"Enabled"},
            "Destination":{"Bucket":"arn:cosmostore:s3::dr:photos"}}]}'
aws s3api head-object --bucket photos --key a.jpg   # ReplicationStatus: PENDING → COMPLETED
```

The destination bucket needs versioning, and an AWS bucket works too. Replication covers new writes only: copy
existing objects once with `rclone copy`. Add **online backups** for point-in-time copies
([deployment.md §7](deployment.md#7-backups-restores-and-alerts)):

```sh
cosmostore admin https://s3.example.com:9000 creds backup
cosmostore restore /data/cosmostore/backups/<name> /data/cosmostore/data-restored
```

## 9. A self-hosted Iceberg lakehouse

CosmoStore implements Amazon S3 Tables: an Iceberg REST catalog plus managed storage with background compaction,
snapshot expiry and orphan cleanup. You get a lakehouse with no Glue, Hive Metastore or Nessie to run.

```sh
aws s3tables create-table-bucket --name lake
aws s3tables create-namespace --table-bucket-arn arn:aws:s3tables:us-east-1:000000000000:bucket/lake --namespace sales
```

```python
from pyiceberg.catalog import load_catalog
import pyarrow as pa

cat = load_catalog("cosmo", **{
    "type": "rest",
    "uri": "https://s3.example.com:9000/iceberg",
    "warehouse": "arn:aws:s3tables:us-east-1:000000000000:bucket/lake",
    "rest.sigv4-enabled": "true",
    "rest.signing-name": "s3tables",
    "rest.signing-region": "us-east-1",
    "s3.endpoint": "https://s3.example.com:9000",
})
orders = cat.create_table("sales.orders", schema=pa.schema([("id", pa.int64()), ("amount", pa.float64())]))
orders.append(pa.table({"id": [1, 2], "amount": [9.5, 12.0]}))
print(orders.scan().to_arrow())
```

Maintenance runs with AWS's defaults. To tune compaction for a table:

```sh
aws s3tables put-table-maintenance-configuration \
  --table-bucket-arn arn:aws:s3tables:us-east-1:000000000000:bucket/lake --namespace sales --name orders \
  --type icebergCompaction --value '{"status":"enabled","settings":{"icebergCompaction":{"targetFileSizeMB":256}}}'
```

Iceberg Java (Spark, Flink, Trino) uses the same REST catalog properties: `uri`, `warehouse`,
`rest.sigv4-enabled=true` and `rest.signing-name=s3tables`. Compaction merges small files and applies deletes, even
on tables the engine encrypts. Table replication keeps a read-only copy in another table bucket.

## 10. Static websites

```sh
# serve … --website-domain web.example.com   (DNS: *.web.example.com → the server)
aws s3 mb s3://docs
aws s3 sync ./site s3://docs
aws s3 website s3://docs --index-document index.html --error-document 404.html
aws s3api put-bucket-policy --bucket docs --policy '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::docs/*"}]}'
# → http://docs.web.example.com/
```

Redirect rules (`RoutingRules`, `RedirectAllRequestsTo`) are supported. For TLS on the website host, put a proxy with
a wildcard certificate in front.

## 11. Local and CI stand-in for Amazon S3

Use CosmoStore as a fast, faithful stand-in for S3 in development and tests. A refusal is explicit, so code that
passes here does not rely on a call being silently ignored.

```yaml
# a GitHub Actions job
steps:
  - uses: actions/checkout@v4
  - name: Start CosmoStore
    run: |
      mkdir -p /tmp/s3 && echo "test test" > /tmp/s3/creds
      docker run -d --name s3 -p 9000:9000 -v /tmp/s3:/s3 ghcr.io/ceesafe/cosmostore:0.11.0 \
        serve /s3/data 0.0.0.0:9000 /s3/creds --maintain-seconds 1
  - run: pytest
    env:
      AWS_ENDPOINT_URL: http://127.0.0.1:9000
      AWS_ACCESS_KEY_ID: test
      AWS_SECRET_ACCESS_KEY: test
      AWS_REGION: us-east-1
```

It covers more than the basic API: versioning, Object Lock, lifecycle,
notifications, STS, IAM, directory buckets and S3 Tables. These are the features most S3 emulators skip.
Scaled-clock options (`--restore-hour-seconds`, `--tables-day-seconds`, `--inventory-day-seconds`) make
day-long behaviours testable in seconds.

## 12. A highly available cluster

For storage that survives a node, a disk or a rack, run three or five nodes across failure domains. Clients may use
any node: writes are acknowledged by a majority, reads are linearizable, and cold data is erasure-coded down to 1.5×
its size.

```text
          clients (S3 SDKs, PyIceberg, rclone)
                       │ HTTPS
              TLS proxy / load balancer
         ┌─────────────┼─────────────┐
     node 1 (rack a) node 2 (rack b) node 3 (rack c)   ← S3 on :9000, Raft peers on :7000 (private network)
```

```sh
cosmostore node /data/node --cluster-file /etc/cosmostore/cluster --node 2 \
  --listen 0.0.0.0:9000 --credentials /etc/cosmostore/credentials --sse-key-file /etc/cosmostore/sse.keys --init
cosmostore cluster-status --cluster-file /etc/cosmostore/cluster --node 2
```

[deployment.md §8](deployment.md#8-a-cluster) covers the cluster file, adding and removing nodes, and replacing a
lost disk.
