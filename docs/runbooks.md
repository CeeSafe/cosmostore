# Runbooks

How to run a single CosmoStore node: what to do, what to look at, and what each thing costs. Every procedure here
is one the tests exercise (`tools/s3_smoke.sh`, `ceesafec test`); the ADR named beside it says why it works.

In the examples the server listens on `https://s3.example:9000`, its store is `/var/lib/cosmostore`, and

```sh
export AWS_ENDPOINT_URL=https://s3.example:9000 AWS_REGION=us-east-1
ADMIN="cosmostore admin https://s3.example:9000 /etc/cosmostore/credentials"
```

## Starting and stopping

- **Start:** `cosmostore serve /var/lib/cosmostore 0.0.0.0:9000 /etc/cosmostore/credentials [options]`. It reads
  the credentials, the targets file and the certificate, opens the audit log, then recovers the store (the newest
  checkpoint, then the journal after it) and listens. A file it cannot read stops it before recovery, with the
  reason on stderr.
- **The start's lines** (ADR-0151): `cosmostore: store <dir>: …`, one per phase of the recovery with its time, then
  `opened in N s` and `serving S3 on …`. A phase past 10 s says how far it has got every 10 s. A slow start names
  its slow phase there.
- **How long a start takes:** reading the checkpoint is about 1 s per million objects, and replaying the journal
  about 3 s per million records written since the checkpoint (measured on an M1 with 128-byte objects: 1.6 s in all
  for a million objects). After a graceful stop the journal holds nothing to replay. Give a health check's start
  period several times the `opened in` of the last start, and at least 60 s; a health check that restarts the
  server during its recovery restarts the recovery.
- **Stop:** SIGTERM (or SIGINT). The server stops accepting connections, lets the requests in flight finish for up
  to 20 s, writes a checkpoint (so the next start replays nothing), says `cosmostore: stopped, …` and exits 0. A
  second SIGTERM ends it at once (exit 1). SIGHUP is ignored. Give the stop more than 20 s: `docker stop -t 30`,
  systemd's `TimeoutStopSec=30`.
- **In a container, run it with an init** (`docker run --init`, or `init: true` in compose). As PID 1 without one,
  a SIGTERM during the recovery, before the server subscribes to it, is ignored, and `docker stop` waits out its
  timeout.
- **Any stop is safe.** A write is acknowledged only after it is synced (ADR-0001), so a stop at any moment, a
  `kill -9` included, loses no acknowledged write; after a kill the requests in progress fail and their clients
  retry, and the next start replays the journal.
- **Restart:** stop and start. Recovery replays the journal since the last checkpoint: seconds, unless the upkeep
  was failing (see *Watching it*).
- **Options are the command line.** Changing one is a restart. The credentials file and the certificate files
  are the exceptions: they are read again when they change.
- **One process per store.** Nothing else may open the directory while the server runs, `fsck` included.

## Watching it

- **`$ADMIN stats`** prints the server's counters as JSON. The ones that say something is wrong:

  | Field | Should be | If not |
  |---|---|---|
  | `eventsPending` | near 0 | a webhook is down or slow: *Event notifications* |
  | `eventsDropped` | 0 | events were lost to a full outbox: *Event notifications* |
  | `eventDeliveryFailures` | steady | rising: a webhook is failing now |
  | `auditLinesDropped` | 0 | the audit log cannot keep up or cannot be written: *The audit log* |
  | `rateLimited` | as you expect | clients are being slowed: *Rate limits* |
  | `journalRotationFailures` | 0 | the volume or the descriptors are short: *Space*, and ADR-0039 |
  | `uncheckpointedBytes` | under about 64 MiB | the upkeep is not checkpointing: read stderr |
  | `compactionDebtBytes` | not growing without end | the upkeep is behind: read stderr |
  | `volumeAvailableBytes` | well above the reserve (256 MiB) | *Space* |

- **`$ADMIN buckets`** prints every bucket with the versions and bytes it holds, its quota, its versioning, and
  which configurations it has (ADR-0054).
- **stderr** has the server's own events, one line each: the address it listens on, a 5xx it answered (with the
  path), a failed upkeep round, a journal failure (once), a certificate or credentials reload, an audit log that
  cannot be written. Keep it.
- **A 5xx** other than SlowDown is the server's fault and is on stderr. `ServiceUnavailable` on writes with
  reads still working is a failed journal: *Integrity*.
- **A GET cut off** (ADR-0153): `cosmostore: GET (serve) <bucket>/<key> ended short: <sent> of <planned> bytes sent:
  <why>`. The client saw a body shorter than its `Content-Length` (`IncompleteRead` in Python, a size mismatch in
  the CLI) and should try again; the object itself is whole. By `<why>`:
  - `a write to the client failed: connection reset by peer` or `connection closed`: the client went away. Normal in
    small numbers (a cancelled download, a client's own timeout). Many of them: look at the clients' timeouts and
    the network.
  - `a write to the client failed: timed out`: the client stopped reading for 30 s (CeeSafe.Web's write limit).
  - `the last flush to the client failed: …`: as a failed write, at the body's end. `<sent>` counts what was handed
    to the connection, so the client may have got less.
  - `a write to the client failed: Input/output error (errno N)`: an error CeeSafe does not name. Note N and the
    time, and report it: this is the failure M44 is after.
  - `the store's read ended early` or `the store's read failed: <code>`: the store, not the client. Run `fsck` on a
    copy (*Integrity*) and report it. The connection is closed, so the client fails at once and tries again; every
    try fails the same way until the object is repaired.
  - On a cluster, `GET (front)` or `GET (leader)` with `the shard's answer ended early`, `the shard's answer
    stalled` or `a read of the shard's answer failed`: the node leading the bucket's shard stopped answering
    mid-body; its own stderr says more. The path is given without its query (for a copy, its source's), and an answer
    with no declared length reads `of an undeclared number of bytes`.

## Access keys

The credentials file has one `access-key secret-key` pair a line. The server reads it again when its modification
time changes, within one upkeep round (10 s unless `--maintain-seconds` says otherwise), and logs
`credentials reloaded: N keys accepted, M revoked` (ADR-0050).

- **Add a key:** append its line.
- **Rotate a key's secret:** change the secret on its line. The old secret stops working at the reload; there is
  no overlap, so update the clients at the same moment, or add a second key, move the clients, then remove the
  first.
- **Revoke a key:** delete its line. Until the reload (up to a round) it still works.
- **Write the file whole:** write a new file and rename it over the old one. A file caught half written is tried
  again the next round, and one with no key at all is refused (`credentials reload failed, keeping the keys in
  use`): the keys in use stay.
- **A policy that names a revoked key** keeps its statement, which then matches no one (ADR-0043).
- A server takes 4,095 reloads in its life; after that it says so and a restart takes the file as it is.
- **The `admin` command signs with the file's first line.** Keep an operator's key there.

## TLS certificates

Replace the certificate and key files in place (both, with the same names). The server loads them within a round
and logs `TLS certificate reloaded`; if they do not load it keeps the old ones and says so (ADR-0019). New
connections get the new certificate; open ones are not closed.

## HTTP/2

`serve … --tls-cert … --tls-key … --http2` offers HTTP/2 by ALPN, `h2` before `http/1.1` (ADR-0183). A client that
offers `h2` (the Go SDK, rclone, curl) sends its requests as streams of one connection; one that does not (the AWS
CLI, boto3, the JavaScript, Java and .NET SDKs) stays on HTTP/1.1, on the same port. In the clear, a client that
opens with HTTP/2's preface (h2c, prior knowledge) is served over HTTP/2 with or without the option.

- **Which clients use it:** the audit log's `protocol` field (`grep -c '"protocol":"HTTP/2"' audit.log`).
- **To turn it off:** restart without `--http2`; clients fall back to HTTP/1.1 by themselves.
- **Rate limits** count requests, so a client's streams count as its requests did over many connections.

## HTTP/3

`serve … --tls-cert … --tls-key … --http3` also serves HTTP/3 over QUIC, on UDP at the same address and port
(ADR-0184), and logs `cosmostore: and HTTP/3 over UDP on the same port`. HTTP/1.1 and HTTP/2 answers carry
`alt-svc: h3=":<port>"; ma=86400`, so a client that speaks HTTP/3 (browsers, curl with `--alt-svc`) moves there; the AWS
SDKs and CLI, boto3 and rclone stay on TCP.

- **The firewall** must pass UDP to the port. Without it, clients that tried HTTP/3 fall back to TCP after a timeout.
- **OpenSSL 3.5 or later** is needed: an older one is refused at start (`--http3 needs OpenSSL 3.5 or later`).
- **Certificate reloads** reach QUIC too: new handshakes over either present the new certificate.
- **Stopping:** SIGTERM sends each HTTP/3 connection GOAWAY; its requests in flight finish within the same 20 s.
- **If QUIC fails** while serving, `cosmostore: HTTP/3 stopped (QUIC failed); HTTP/1.1 and HTTP/2 go on` is logged
  and TCP goes on. Restart to bring HTTP/3 back.
- **Which clients use it:** `grep -c '"protocol":"HTTP/3"' audit.log`.
- **To turn it off:** restart without `--http3`; the `alt-svc` header goes, and clients forget it within its day.

## Encryption keys

- **The key file** (`serve --sse-key-file <file>`, ADR-0046 §4) has one `<key id> <base64 of 32 bytes>` per line;
  `#` starts a comment. Make a key with `head -c 32 /dev/urandom | base64`. Key ids are 1 to 32 of
  `A-Z a-z 0-9 _ -`. The file is read once, at start; a file that does not parse stops `serve`. Without the option,
  a request for SSE-S3 is refused with `InvalidRequest`.
- **Keep it off the data's volume**, readable only by the server's user, and backed up apart from the data:
  whoever has both reads everything, and losing a key loses every object sealed under it.
- **Rotate:** put a new line first and keep the old ones, then restart. New objects are sealed under the first
  key; every key in the file opens what it sealed. An object stays under its key until it is written again: a
  CopyObject onto itself with `x-amz-server-side-encryption: AES256` seals it again under the first key, and once
  nothing is under an old key, its line can go.
- **A bucket's default** (PutBucketEncryption with `AES256`) seals every object written without fields of its own;
  it needs the key file, and is refused without one. It does not seal objects already stored.
- **SSE-KMS's key file** (`--kms-key-file`) has the same format; a request picks a key by id (or an ARN ending in
  `key/<id>`), and the first is the default. Keep its keys apart from the master keys: an id names a key of one
  kind. A KMS key is not rotated under its id: add a key with a new id, point clients or the bucket default at it,
  and copy objects onto themselves with `--ssekms-key-id <new id>`; remove the old line when nothing is under it.
- **Requiring encryption:** a bucket policy that denies `s3:PutObject` unless
  `s3:x-amz-server-side-encryption` is `AES256` (or `aws:kms`), or a bucket default, which seals what comes without
  fields. A policy sees only the request's fields, not the default.
- **SSE-C** needs TLS: over plain HTTP a request with a customer key is refused (`InvalidRequest`). The key is never
  stored or logged; an object under it cannot be read without it, by anyone, and a lost key loses the object.
- **An object whose key is not in the file** cannot be read: `InternalError`, and stderr says
  `an object is sealed under a master key that is not in the key file: <id>`. Put the key back and restart.
- `fsck` checks a sealed object's length and its extents' CRCs without the keys; its MD5 is the plaintext's, which
  only a GET checks, and every GET checks each chunk it reads.

## Space

- **The store refuses a write that would take the volume into its reserve** (256 MiB) with `InsufficientStorage`
  (507), before a byte is written (ADR-0006, ADR-0040). Deletes still work: a full store can always be emptied.
- **Find what uses it:** `$ADMIN buckets` gives each bucket's bytes. Those are the objects' sizes; `usedBytes` in
  the stats is what the store occupies, which is more: noncurrent versions, unfinished multipart uploads
  (`uploads` in the stats; aborted after `--upload-expiry-hours`, 168 by default), and space compaction has yet
  to give back (`compactionDebtBytes`).
- **Free it:** delete objects; in a bucket with versioning delete the *versions* (a delete without a version id
  only adds a marker), or put lifecycle rules for noncurrent versions (ADR-0042). Space returns as the upkeep
  compacts, over the next rounds.
- **Keep a bucket to a size:** `$ADMIN quota photos 107374182400 0` (100 GiB, any number of objects);
  `$ADMIN quota photos` shows the limits and the use; `$ADMIN quota photos off` takes it off (ADR-0052). Past it
  a write is `QuotaExceeded` (403); deletes are never refused. A quota below what the bucket holds deletes
  nothing: the bucket takes no more until it is under.

## Who can read a bucket

- **Is it public?** `aws s3api get-bucket-policy-status --bucket photos` answers for its policy and its ACL
  (ADR-0044, ADR-0045). `$ADMIN buckets` shows which buckets have a policy or an ACL at all.
- **Close it without touching its policy or ACLs:**

  ```sh
  aws s3api put-public-access-block --bucket photos --public-access-block-configuration \
    BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true
  ```

  From the next request on, a public policy and public ACLs open nothing, the ACLs of single objects included
  (`IgnorePublicAcls`); keys are not affected. A policy that allows only fixed addresses is not public, and goes
  on working: remove it if those addresses should be closed too.
- **A policy that locks every key out** can still be replaced: a key is never refused the policy calls.
- **An anonymous request for a key that is not there** is 404 for a requester who may list the bucket and 403
  for one who may not; that is S3's behaviour, not a fault.

## Object Lock

- **A locked version cannot be removed through the API** until its retention ends and its legal hold is off:
  `AccessDenied`, for a delete that names it and for lifecycle rules alike (ADR-0047). A delete without a
  version id still succeeds: it writes a delete marker, and the version is still there.
- **See why:** `aws s3api get-object-retention --bucket b --key k --version-id v` and `get-object-legal-hold`.
- **Governance retention** gives way to `--bypass-governance-retention` on the delete, or on a
  `put-object-retention` that shortens it. **Compliance retention gives way to nothing,** for anyone, until its
  date: check a default retention's mode before you set one on a bucket.
- **The clock is the server's.** A server whose clock is wrong ends retentions early or late.
- **A bucket with locked versions cannot be deleted** until they can be. Its versioning cannot be suspended, and
  object lock cannot be taken off it.

## Event notifications

Rules live on the bucket (`put-bucket-notification-configuration`, queue configurations whose ARN is
`arn:cosmostore:sqs::<id>:webhook`); the webhooks they may name are the lines `<id> <url>` of the file given to
`--notify-targets`, read at start (ADR-0048).

- **On a cluster:** give every `cosmostore node` the same `--notify-targets` file; each shard's leader delivers its
  events, and a new leader goes on where the last delivery it knows of stopped (ADR-0078 §4), so a leader's loss can
  deliver a few events again.

- **Delivery is at least once, in order.** A webhook must answer 2xx; anything else is tried again after 1 s,
  doubling to 60 s. Consumers must accept an event twice, and order events of a key by `sequencer`.
- **A webhook is down:** `eventsPending` grows and `eventDeliveryFailures` rises. Nothing is lost while fewer
  than 100,000 events wait, across restarts and crashes too. **Events for other webhooks wait behind it:**
  delivery is one queue. Bring the webhook back, or remove the rules that name it (events already waiting for it
  still wait).
- **`eventsDropped` is above 0:** the outbox was full and the oldest events went. They are not recoverable from
  the server; list the bucket to find what changed.
- **Change the targets:** edit the file and restart. A rule whose target is no longer in the file stays, and its
  events are passed over.
- **`outbox.cursor`** in the store's directory says how far delivery has got. Leave it alone. Without it (deleted
  while the server is stopped) nothing is lost, and the events since the last checkpoint are delivered again.

## The audit log

`--audit-log /var/log/cosmostore/audit.log` appends a line of JSON for every request: `time`, `id` (the
`x-amz-request-id` the client saw), `remote`, `requester` (an access key, `anonymous`, or `-` for a request that
was not authenticated), `method`, `protocol` (`HTTP/1.1`, `HTTP/2` or `HTTP/3`, ADR-0183), `path`, `query` (the parameters'
names only), `result` and `micros`
(ADR-0051).

- **Who deleted it?** `grep '"method":"DELETE"' audit.log | grep '"path":"/photos/cat.jpg"'`.
- **What did a key do?** `grep '"requester":"AKIA…"' audit.log`.
- **What was refused?** `grep '"result":"AccessDenied"' audit.log`.
- **Rotate it:** rename the file. The next batch begins a new one under the old name; no signal is needed.
- **It is written after the response.** A crash loses the last moments' lines, and a queue of 8,192 lines that
  fills drops lines and counts them (`auditLinesDropped`). If that count moves, the log's volume is too slow or
  full; `the audit log could not be written` on stderr says the writes are failing.
- **It holds no secret,** but it holds every key name and address: protect it as such.

## Server access logs

A bucket owner's view, per bucket, in S3's access log format (ADR-0072): `aws s3api put-bucket-logging --bucket
photos --bucket-logging-status '{"LoggingEnabled":{"TargetBucket":"logs","TargetPrefix":"photos/"}}'`, and the
bucket's requests arrive as objects `photos/YYYY-mm-DD-HH-MM-SS-<random>` in `logs`, every five minutes
(`serve --access-log-seconds` to change it). Tools that read S3's access logs read these.

- **It is best effort,** as S3's: a crash loses the lines not yet delivered, and a full queue drops lines. If the
  target bucket is deleted, deliveries fail (`an access log could not be delivered` on stderr) until logging is
  turned off or the bucket is made again.
- **Query values are not logged,** only the parameters' names: a presigned URL's signature never lands in a bucket.
- **On a cluster** (ADR-0078 §4): each node delivers the lines of the requests its shards served, every
  `--access-log-seconds` (300 by default), through its own S3 port signed with the first key of the credentials
  file. A target bucket in another shard is not checked when logging is put: a wrong one loses its lines (the node's
  log says so). A node that stops loses the lines it had not delivered, as `serve` does.
- **Bytes sent and object size are `-`.**

## Static websites

`serve --website-domain web.example.org` makes `<bucket>.web.example.org` a bucket's website on the S3 port
(ADR-0073): point a wildcard DNS name at it. A bucket becomes a website with `aws s3api put-bucket-website --bucket
site --website-configuration '{"IndexDocument":{"Suffix":"index.html"},"ErrorDocument":{"Key":"error.html"}}'` and a
policy that lets anyone read it (`"Principal":"*"`, `"Action":"s3:GetObject"`, and no public-access block in the
way).

- **Visitors are anonymous,** whatever they send: GET and HEAD only, HTML errors, a folder's `index.html`, a
  `/folder` redirected to `/folder/`, the error document with a 404 or 403, routing rules, an object's
  `x-amz-website-redirect-location`, or `RedirectAllRequestsTo`.
- **A custom domain** must take the `<bucket>.<website domain>` form, or go through a proxy that sets that `Host`.
- **HTTPS** is whatever `serve` listens with.
- **On a cluster:** give every `cosmostore node` the same `--website-domain` (ADR-0078 §3), and point the wildcard
  name at all of them.

## Inventory reports

`aws s3api put-bucket-inventory-configuration --bucket photos --id daily --inventory-configuration
'{"Id":"daily","IsEnabled":true,"Destination":{"S3BucketDestination":{"Bucket":"arn:aws:s3:::reports","Format":"CSV","Prefix":"inv"}},"Schedule":{"Frequency":"Daily"},"IncludedObjectVersions":"Current","OptionalFields":["Size","ETag"]}'`
writes a report of `photos` to `reports` under `inv/photos/daily/` every day (ADR-0074): gzip CSV data files and a
`manifest.json` in a folder named for its time, as S3's reports are laid out.

- **The first report** comes within a minute of the configuration; then one a day (or a week). After a restart the
  next is due a day after the newest one in the destination.
- **CSV only** (ORC and Parquet are `NotImplemented`), and the gzip files are not compressed (CEESAFE_GAPS G35): plan
  their space as the CSV's.
- **On a cluster** (ADR-0078 §4): the leader of the source bucket's shard writes its reports, through its node's S3
  port; `--inventory-day-seconds` as on `serve`. A destination in another shard is not checked when the
  configuration is put: a wrong one shows as "an inventory report could not be written" in the leader's log.

## Temporary credentials (STS)

`serve --sts-key-file sts.keys --roles-file roles` turns on `aws sts get-session-token` and `aws sts assume-role` on the
S3 port (ADR-0075). `sts.keys` holds `<id> <base64 of 32 bytes>` lines (`printf 'sts1 %s\n' "$(head -c 32 /dev/urandom
| base64)"`); keep it like the credentials file. `roles` holds a role a line:
`reader 3600 {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::photos","arn:aws:s3:::photos/*"]}]}`.

- **Any key may assume any role**; a role only narrows what its session may do. `ListBuckets` needs
  `s3:ListAllMyBuckets` with `"Resource":"*"`, `CreateBucket` `s3:CreateBucket`.
- **Revoking:** a session lasts until it expires, unless its key leaves the credentials file (its sessions stop at
  once) or its role leaves the roles file (at the next start).
- **Rotating the token key:** put the new key first and keep the old one until the longest session has expired
  (36 hours at most).
- **Errors:** `InvalidToken` (a token another key sealed, or changed), `ExpiredToken`.
- **On a cluster:** give every `cosmostore node` the same `--sts-key-file` and `--roles-file` (ADR-0078 §2); a token
  made through one node works through all of them.

## Access points

`aws s3control create-access-point --account-id 000000000000 --name analytics --bucket photos` (any 12-digit
account id; with the endpoint as `http://<domain>:<port>`, since the CLI sends to `<account>.<domain>`) gives an
alias; requests through it use the alias as the bucket, or the ARN `arn:aws:s3:us-east-1:<account>:accesspoint/analytics`
(ADR-0076).

- **Its policy** (`put-access-point-policy`) names resources as `arn:aws:s3:us-east-1:<account>:accesspoint/analytics`
  and `.../object/<key pattern>`; a Deny there refuses requests through it, not to the bucket itself.
- **Anonymous reads through it** need its policy and the bucket's to allow them, and its public-access block off
  (`--public-access-block-configuration` at creation: it is all on otherwise, and cannot change later).
- **Through it** only objects, listings, uploads and batch deletes; bucket configuration goes to the bucket.
- **On a cluster** (ADR-0078 §5): S3 Control works through any node, and a name is the cluster's, whatever shard its
  bucket is on. Give every `cosmostore node` the same `--domain` (as `serve`'s domain) for ARNs, whose host is
  `<name>-<account>.<domain>`; aliases need nothing. A CreateAccessPoint that said ServiceUnavailable holds its name for a
  minute (another create of it waits); after that the name may be taken again. A name still claimed with no access
  point behind it is let go by `delete-access-point` of it.

## Replication

`aws s3api put-bucket-replication --bucket photos --replication-configuration
'{"Role":"arn:aws:iam::000000000000:role/r","Rules":[{"ID":"all","Priority":1,"Status":"Enabled","Filter":{"Prefix":""},"DeleteMarkerReplication":{"Status":"Enabled"},"Destination":{"Bucket":"arn:aws:s3:::photos-backup"}}]}'`
copies new versions of `photos` to `photos-backup` on the same server (ADR-0077); both need versioning enabled.

- **Replicas keep their source's version id, ETag, metadata and encryption**, and say `x-amz-replication-status:
  REPLICA`; a source version says `PENDING`, `COMPLETED` or `FAILED` on HEAD and GET.
- **Replication rides the notifications' outbox:** it is at least once and in order, and a backlog there (a webhook
  that is down) holds replication too. `FAILED` means the destination refused the replica (it was deleted, or lost
  its versioning): see the server's log; such versions are not retried.
- **Not replicated:** objects that were there before the rule, version removals, replicas themselves. Destinations on
  other servers are in the next paragraph; tag filters are not done yet.

**To another S3 endpoint:** `serve --replication-targets targets` with lines of `<id> <url> <access key> <secret key>
[region]` (keep the file like the credentials file), and a rule's destination
`arn:cosmostore:s3::<id>:<bucket>`. Replicas go there as PUTs or multipart uploads with the same parts, so ETags
match (not for SSE-KMS); SSE-S3 and SSE-KMS objects are sent decrypted and sealed there with SSE-S3, so use an
`https://` URL; SSE-C objects are refused. The replica gets that endpoint's own version id. A refusal (403, 404...)
marks the version `FAILED` and shows in the log; an unreachable endpoint holds the outbox until it is back.

**On a cluster** (ADR-0078 §4): give every `cosmostore node` the same `--replication-targets` file (or none). Each
shard's leader sends its replicas; one into a bucket of the cluster goes through that node's own S3 port, signed with
the first key of the credentials file, so keep that key there and not revoked. Replicas keep their source's id and
ETag across shards. A destination in another shard is not checked when the rule is put: a wrong one shows as `FAILED`.
A multipart object's replica goes as an upload with the same parts. SSE-C objects are not replicated within a
cluster (`FAILED`).

## Rate limits

`--rate-limit-address <n>` and `--rate-limit-key <n>` set the most requests a second from one address and by one
access key (ADR-0053). Past them a request is `SlowDown` (503) with `Retry-After: 1`; the AWS SDKs wait and try
again by themselves.

- **Clients report SlowDown:** `rateLimited` in the stats counts them, and the audit log shows who
  (`grep '"result":"SlowDown"'`). Raise the limit (a restart) or slow the client.
- **Clients behind one address** (a NAT, a proxy) share its limit. No proxy header is trusted.
- The limits are the same for every key and address.

## CORS

A browser needs the bucket's CORS rules to allow the page's origin, the method and the headers the script sets
(`put-bucket-cors`, ADR-0049).

- **A preflight answered 403** means no rule allows that origin, method and those headers together; 400 means
  it sent no `Origin` or no `Access-Control-Request-Method`. Reproduce it:

  ```sh
  curl -i -X OPTIONS -H 'Origin: https://app.example' -H 'Access-Control-Request-Method: PUT' \
       -H 'Access-Control-Request-Headers: content-type' https://s3.example:9000/photos/cat.jpg
  ```

- **The request works from `curl` and not from the page:** CORS is the browser's to enforce. The server never
  refuses a request for its origin; it only leaves the `Access-Control-Allow-Origin` field out.

## Integrity

- **After a crash or a power loss:** start the server. Recovery is the normal start.
- **To check a store,** stop the server and run `cosmostore fsck /var/lib/cosmostore`. It reads every live
  object and checks its records, extents, size and MD5; it changes nothing and exits 1 if anything is wrong
  (ADR-0006).
- **The journal failed** (a write or sync error: stderr says so once, and writes answer `ServiceUnavailable`
  while reads go on): the store has stopped itself rather than acknowledge what it cannot make durable. Find the
  cause on the volume, then restart. Out of descriptors is not this: those requests get 503 and the store goes
  on (ADR-0039).
- **A read answers `InternalError`, or breaks off partway,** and stderr names the path: an object's bytes did
  not check. Run `fsck` to
  see how far it goes, and restore that object.

## Upgrades

- **A newer build reads an older store.** It writes its own checkpoint format at its next checkpoint (within
  minutes under load, or at 64 MiB of journal).
- **An older build does not read a newer store.** It refuses a newer checkpoint, and a journal with records it
  does not know (an ACL or a lock set on an object, a newer bucket configuration). Going back means restoring a
  backup taken before the upgrade.
- **So:** back up, upgrade, run `fsck` if you can afford the stop, and keep the backup until you are sure.
- The checkpoint format of each feature is in its ADR (formats 7 to 13 are ADR-0043 to ADR-0052).

## Releases and deploys

A release is a tag (ADR-0159). The image is built once, by CI, from pinned inputs; the image pushed is the one its
smokes ran against; and every box names it by its version.

- **Releasing:**
  1. move `version` in `ceesafe.toml` and `VERSION` in `src/main.cee` together; CI checks they agree;
  2. tag the commit `v<version>` and push the tag. CI runs only then: the release calls it (`ci.yml`, about 45
     minutes) and publishes nothing unless it passes. To check a commit before tagging it, run `ci` by hand
     (`gh workflow run ci --ref main`);
  3. `.github/workflows/release.yml` runs `deploy/build.sh`: the C emitted twice and compared, with ceesafec exactly
     as `deploy/pins.env` pins it and CeeSafe.Web at `ceesafe.toml`'s commit;
  4. it compiles the C and builds the runtime image once. It runs `cosmostore version`, the S3, stop and backup
     smokes against that image's binary on Linux (`deploy/Dockerfile.check` adds their tools on top of it). Only then
     does it push that same image as `ghcr.io/ceesafe/cosmostore:<version>`, and as `latest` unless the version is a
     prerelease. The image is public: no login is needed to pull it.
  - A manual run of the workflow (Actions, "release", "Run workflow"), on any branch or tag, builds and checks
    without publishing.
  - The release's `c-sha256` is of the C as emitted on Linux x64. The same commit emitted on a Mac gives another,
    since the C is the host platform's.
- **What an image is:** `docker run --rm ghcr.io/ceesafe/cosmostore:<version>` prints its version, and
  `/usr/share/cosmostore/BUILD` in it names the commit, ceesafec's version, CeeSafe.Web's commit and the C's SHA-256.
- **Deploying to the production boxes** (hanan, binfadel): since 4 Dec 2026 their services run from the owner's
  deployment repository, which pins each image by digest. This repository's part ends at the published image:
  - hand over the release's image digest (`docker buildx imagetools inspect ghcr.io/ceesafe/cosmostore:<version>`)
    to the owner, who deploys it there;
  - a change to `deploy/health.py`, `deploy/backup.sh` or their units is said to the owner, since the boxes run
    copies of them kept with the deployment;
  - the checks after a deploy stay the same:
    - healthy, and the open's lines (`opened in`);
    - `cosmostore version` in the container;
    - anonymous HEAD and GET of public invoice PDFs;
    - an invoice link through the box's public S3 host;
    - no storage errors in zatca's log.
- **Rolling back:** the deployment's previous digest. A store written by a newer build may not be readable by an
  older one (see "Upgrades").

## Backups and restores

`serve --backup-dir <dir> [--backup-keep <n>]` takes backups of the running store on request (ADR-0161). The
directory must be on the store's volume, beside its directory, since a backup is hard links (`serve` checks it at its
start): `/data/cosmostore/backups`
on both boxes.

- **Taking one:** `cosmostore admin <endpoint> <credentials-file> backup`.
  - Only the credentials file's first key may; one backup runs at a time (a second is 409 OperationAborted).
  - The server writes a checkpoint (unless nothing was written since its last one, which it then uses), then links
    that checkpoint, the journal segments before it, and the extents it names into
    `<backup-dir>/<YYYYMMDD>T<HHMMSS>Z-<lsn>/`. Writes go on meanwhile; a write acknowledged before the
    backup began is in it, and none after its checkpoint.
  - It answers its name, files, bytes and extents when it is complete, and logs a line. On hanan it takes seconds,
    and writes no data but the checkpoint.
  - The newest `--backup-keep` (2 by default) are kept; older ones go when a new one completes.
  - **Space:** a backup keeps the extents it names. An object deleted after a backup frees its space only when the
    last backup holding it goes, about two days later with two kept. A backup on the same volume does not survive
    the volume: copy it elsewhere (below).
- **Off the box:** each box sends its backups to the other every night (`deploy/backup.sh`, run by
  `cosmostore-backup.timer` at 02:30 box time).
  - It goes as `cosmobackup`, whose key may only run rsync into `/data/cosmostore-copies/<box>/` there, and only
    from the sending box's address (`from=`, `command="/usr/bin/rrsync …"`, `restrict` in its `authorized_keys`).
  - There, the newest copy of each of the last 7 days and 4 weeks is kept; only new extents travel each night.
  - `journalctl -u cosmostore-backup` shows each run's line, `FAILED` on a failure.
  - To restore from the other box's copy, run `cosmostore restore /data/cosmostore-copies/<box>/<name> <new-store-dir>`
    there, or copy it back first.
- **Listing them:** `cosmostore admin <endpoint> <credentials-file> backups`, for the first key too. A backup is complete only once its
  `BACKUP` file is whole. A directory without one is a backup a crash or failure left part way; it is never listed,
  and the next backup removes it.
- **Restoring:** `cosmostore restore <backup-dir>/<name> <new-store-dir>`.
  - It checks the backup: its `BACKUP` whole, each file it lists with its size, and the count of its extents.
  - It restores into a new directory: links on the same volume, copies otherwise. The segment the restored store
    appends to is always copied, so the backup never changes.
  - Then it checks the new store as `fsck` does. Exit status 0 means a clean store.
  - Point `serve` at the new directory (the `command:` in the box's compose file) and start it. The old directory
    stays until you remove it.
- **Not in a backup:**
  - the credentials file;
  - the key files (`--sse-key-file`, `--kms-key-file`, `--sts-key-file`): an encrypted object is unreadable
    without its key;
  - the targets files and the certificates.
  Keep copies of those beside the backups.
- **A cluster's node** takes no backup (501 NotImplemented).
- **Without `--backup-dir`:** a backup is NotImplemented. A copy of the stopped store's directory is a backup too,
  and so is a snapshot of the volume taken while the server runs. A copy of the files of a running server is *not*:
  the files change under the copy.

## Alerts

Each box checks itself every 15 minutes and mails the owner when a check changes (ADR-0163): `deploy/health.py`, run
by `cosmostore-health.timer`, its config a `health.conf` beside it on the box (root's, mode 600: it holds the mail
server's token).

- **The checks:**
  - **server:** the stats answer;
  - **journal:** it has not failed;
  - **backup:** the last one is under 26 h old, and the last nightly run succeeded;
  - **copy:** the newest copy *from the other box* is under 26 h old, so a box that stopped sending is seen by its
    peer;
  - **disk:** `/data` has at least 15 % free;
  - **log:** no `journal failed`, `maintenance failed`, `backup failed`, `ended short` or `replica was refused` line
    since the last run.
  - **A box without backups** (kinan, which takes none and keeps no one's copies, on the owner's word) has
    `CHECKS_OFF=backup,copy` and no `PEER` in its config: those two are not run, mailed or sent to the bus, and its
    weekly summary names them as turned off.
- **The mail:**
  - `[cosmostore <box>] FAILING: <checks>` when a check fails, `still failing` every 24 h, `cleared` when it clears;
  - a bad log line is mailed once, with the lines;
  - `[cosmostore <box>] weekly: all well` (or what is failing) every Monday at 08:00, from
    `cosmostore-health-summary.timer`. **No weekly mail by Monday noon means the alerts themselves are broken:** look
    at `journalctl -u cosmostore-health` on both boxes.
  - The mail goes through the mail server's transactional API (`https://mail.murshisoft.com/postmark/email`, the
    token being `/mailserver-new/.env`'s `COSMOMAIL_POSTMARK_TOKEN`), from `cosmostore-alerts@murshisoft.com`.
  - A mail the API does not take is sent on the next run. `health.py` sends its own User-Agent, since cee-proxy
    refuses Python's default.
- **Every mail goes through hanan's mail server.** If hanan, its mail server or cee-proxy is down, no alert can be
  sent from either box, so the weekly summary's absence is then the only sign. A second route is the owner's to
  choose (ADR-0163, the M49 exit review's I1).
- **Bad log lines** are mailed once a day per kind, with a count. A client's own cut-off (a write or the last flush
  to the client failed) is not one. A check that cannot be told for a day is mailed as failing.
- **By hand:** `python3 -I <dir>/health.py <dir>/health.conf`, in the directory the box's copy is installed in, prints each check
  as a JSON line, under the subject `cosmostore.<box>.health.<check>` a NATS publisher would use later.
- **A drill without harm:** a copy of the config with its own `STATE_DIR`, and a check made to fail by a setting
  (`ENDPOINT=http://127.0.0.1:1`, `MIN_FREE_PERCENT=100`, `COPY_MAX_HOURS=0`, `BACKUP_MAX_HOURS=0`), then run once
  with them and once without.

## A cluster (preview, M6)

A cluster of nodes replicates each shard over Raft (ADR-0056 to ADR-0061) and serves S3 through any node. A large
object's extents are on a majority of its shard's replicas before its write is answered; a replica that missed some
(down, or behind a snapshot) fetches them within seconds. A PUT or a part is of up to 5 GiB, as on S3: its body is
streamed to the shard's leader, which writes it as it comes, pushes its extents and then commits it under the shard's
gate (ADR-0186). Other request bodies are at most 64 MiB. A GET's answer is streamed, whole or ranged, of any size (ADR-0140 §6).
A copy between buckets of two shards reads its source through the destination's node, as the client: the source's
bucket's policy decides it, as for a GET. A copy is of up to 5 GiB, as on S3. Its data is read, written and sent
to the shard's other replicas outside the shard's one-write-at-a-time gate, and only its commit is under it, so a
long copy does not hold the shard's other writes (ADR-0146). The front waits up to 30 minutes for a copy's answer.
If the destination's leader changes mid-copy, the copy answers 503, and the client's retry copies it again.
A copy still running after 10 seconds answers 200 then and sends a space every 10 seconds, as AWS does, so an SDK's
default read timeout does not run out (ADR-0148). Its result, or an `<Error>` if it fails after all, follows in the
body. Since M46 (ADR-0157), that early 200 carries the headers an answer within the time carries: the new version's
`x-amz-version-id`, `x-amz-copy-source-version-id` and the encryption fields, decided before the copy (on a cluster, by
a plan step at the shard's leader). If versioning is enabled on the bucket while the copy runs, the version written is
a new id, not the one the 200 named: read it from a HEAD of the key.
SSE-C is not taken on a cluster's S3 port, which has no TLS, so neither is a copy's SSE-C key.
A streamed answer whose shard's node sends nothing for 30 s (its first byte, or the next bytes of its body) is cut
short, and the client's transfer ends before its length: the client retries. `--stream-idle-ms` changes the 30 s, for
tests (ADR-0142 §2).

- **While nodes are being upgraded to M37 or later,** a whole GET past 64 MiB fails through a node not yet upgraded,
  or from a shard whose leader is one: upgrade every node, or read in ranges until then (the M37 exit review's B1).
- **A role made through IAM** is seen by every node within 2 s and the IAM shard's replication: a table
  replication's Put that names it may be refused as unknown in that window. Retry, as for AWS's IAM, whose new roles
  may not work at once (ADR-0142 §4).

- **The cluster file** is the same on every node: `cluster` (16 hex digits), `shards`, `replicas`, `secret-file`,
  and a `node <id> peer=<address:port> domain=<rack>` line per node (ADR-0059 §1). Make the secret with
  `head -c 32 /dev/urandom | base64 > cluster.key`, copy it to every node, and keep it as secret as the access
  keys: whoever holds it can speak for a node.
- **Start a node** with `cosmostore node <dir> --cluster-file <file> --node <id> --listen <[address:]port>
  --credentials <file>` (without the last two, it replicates and serves no S3). Its first start in an empty
  directory needs `--init` when the cluster is being formed (or the node was never part of it), or `--join` when it
  joins or comes back after losing its disk; later starts need neither, and a node refuses another node's or another
  cluster's directory (its `cosmo-node` file, ADR-0066). Its shards' replicas are under
  `<dir>/shard-<2 hex>`. Point clients at any node's S3 port: a request goes to its bucket's leader, and a write is
  answered once a majority holds it. A node that is down is caught up when it comes back, from its peers' logs or, if it fell
  behind a checkpoint, from a snapshot; it deposes no working leader.
- **Watch it** with `cosmostore cluster-status --cluster-file <file> --node <id>`: a line per replica (shard, role,
  term, leader, last entry, commit, applied). Each shard should have one leader, and the nodes the same applied
  index once writes stop.
- **A slow tick** on a node's stderr: `cosmostore: a slow tick of shard S: A ms for its replica's lock, B for its
  store's, C working (D before its thread ran, E its tick and drain, F its upkeep, G before the loop went on)`. A
  node's ticks carry its leaders' heartbeats, so ticks past about 3 s cost elections, and a term that keeps rising
  in `cluster-status`. The largest number says where:
  - `G before the loop went on`: the node's event loop was busy with something else. Too few cores for the load
    (busy neighbours, a small VM); report it with the time, as M44 fixed one such cause (ADR-0153 slice 5).
  - `E`, `F`: the shard's own work (a large batch, a checkpoint or compaction): its disk is slow.
  - `A`, `B`: another request held the shard's locks.
- **The peer port** is plain HTTP unless the cluster file says `peer-tls ca=<pem>` (ADR-0186 §2). Every request is
  signed (HMAC-SHA256 under the secret, with a time and a nonce), so a node takes only messages its peers sent (a
  streamed write's head is signed before its body is written, and its body in a trailer before it is committed); without
  TLS the traffic itself can be read, so run plain peer ports on a private network. With TLS, a peer whose certificate
  is not the cluster CA's, or does not name its `peer=` address, is not reached: the shards it holds show it as
  unreachable in `cluster-status`. Check its certificate with `openssl s_client -connect <peer> -CAfile ca.pem
  -verify_ip <address>`. Renew one with `tools/cluster_ca.sh <dir> <cluster-file> <id>`; the node reloads it.
- **Clocks** must be within a minute of each other: a request more than 60 s off is refused.
- **Scrub** (ADR-0063): every node checks its replicas' data once an hour (`--scrub-seconds` to change it) and puts a
  damaged copy right from another replica; the status has a line `# scrub <checked> <damaged> <repaired>
  <fetched>`. A log line `scrub: a damaged record no replica could repair` means every copy was damaged: restore
  that object from a backup.
- **Streamed writes** (ADR-0186 §6): a PUT or a part whose body is over 64 KiB goes from the node a client reached to
  the shard's leader as it arrives. The status's `# streamed <sent> <taken> <cut>` counts those this node sent, those
  it took as the leader, and those it sent that were cut off before an answer (the leader changed, or the link
  failed). A cut-off write is answered 503 SlowDown and the client sends it again. A steadily rising `<cut>` with no
  leader changes points at the peer link.
- **Erasure coding** (ADR-0064): a shard with three voters or more codes a large object's extents once they are a
  day old (`--code-after-seconds` to change it) into Reed-Solomon pieces, one per voter: 2+1 on three voters, 3+2 on
  five, so a cold object costs 1.5× its size on three nodes instead of 3×, and still survives a node lost. Its files
  are `piece-<id>-<index>.cp` beside the extents. The first read of a coded object answers 503 (SlowDown) while a
  node decodes it from its peers' pieces, and the client's retry reads it; the decoded copy is kept an hour. Let
  clients retry (the AWS CLI's `AWS_MAX_ATTEMPTS`, 5 or more). With more nodes down than the code survives (two of
  three), a coded object cannot be read until one comes back.
- **A node's disk lost:** take it out first (`cluster-leave`), wait until the status shows it in no shard's voters
  or learners, then start it on the empty directory with `--join` and `cluster-join` it again (ADR-0065 §7,
  ADR-0066; `tools/cluster_chaos.py --disk-loss` does exactly this under load). `--join` refuses while a peer still
  lists the node as a voter. Never use `--init` there: it is the operator's word that the node was never part of the
  cluster, and a voter started so would vote again in terms it voted in. Any node can be taken out so: group 0 moves
  its vote off a node that leaves (ADR-0067).
- **A write through a node that is not its shard's leader is done once** (ADR-0068): the node gives it a request id
  and sends it again while the leader's answer does not come, and the leader answers a write it has done with the
  answer it gave. A client's own retry is a write of its own, as S3 has it.
- **Testing a build against faults** (ADR-0065): `tools/cluster_chaos.sh` runs three nodes on one machine behind a
  proxy of its own (no firewall rule), kills, pauses and partitions them for a minute while clients race, and checks
  what the clients saw for linearizability (`RUNS`, `SECONDS_EACH`, `NODES=5`). `tools/chaos_mutants.sh` checks that
  it still catches stale reads. `tools/cluster_chaos.py --outbox` also turns on a webhook and replication to a bucket
  of the other shard, kills shard leaders among the faults (`kill-leader`), and after the heal checks every
  acknowledged write's event was delivered at least once, the first deliveries in the shard's order, and the replicas'
  bucket holding exactly the source's versions (ADR-0078 §4).
- **Rolling restarts and upgrades:** restart one node at a time, the next only once the status shows the first's
  replicas at the others' applied index; a node reads older formats, so upgrade forwards, never back.
- **Stopping a node:** SIGTERM. It stops accepting S3 connections and lets the requests in flight finish for up to
  20 s, while its Raft goes on so their writes commit; then `cosmostore: stopped`, exit 0. The shards it led elect
  another leader in 3 to 6 s (ADR-0150), and requests through the other nodes wait for it. A second SIGTERM ends it
  at once; SIGHUP is ignored. Each shard's open writes its lines as `serve`'s does.
- **Adding and removing nodes** (ADR-0062): put every node that may take part in the cluster file from the start,
  the ones to add later with the word `standby`, and start them; `cosmostore cluster-join --cluster-file <file>
  --node <id>` makes one active and shards move onto it, one replica at a time; `cluster-leave` moves every shard
  off a node, after which it can be stopped. A node removed keeps its data directory; remove it by hand once the
  status shows it in no shard's voters or learners. Group 0 (three voters among the active nodes) moves as shards
  do (ADR-0067).

## Not yet

- **Encryption at rest** is SSE-S3, SSE-KMS and SSE-C on every write and read, with `serve --sse-key-file` and
  `--kms-key-file`, and a bucket's default (ADR-0046, ADR-0055). There is no KMS service behind SSE-KMS: its keys
  are a file. An encryption context and `aws:kms:dsse` are refused with `NotImplemented`, never ignored. Keys, metadata, sizes and an
  SSE-S3 object's ETag (its plaintext's MD5) are not encrypted; for those, encrypt the volume too.
- A cluster takes a PUT or a part of up to 5 GiB, streamed (ADR-0186), and other request bodies of up to 64 MiB (a
  GET's answer is streamed, of any size, and a copy reads its source from any shard, ADR-0144); it has no rate
  limits, audit log or backups on its S3 port (notifications came with ADR-0078 and
  encryption keys with ADR-0092), and takes one write at a time per shard; membership is the cluster file's (item 6).
- No call to force a credentials reload or an upkeep round (both come within a round), nor to change an option
  without a restart.
