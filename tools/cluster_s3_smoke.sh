#!/usr/bin/env bash
# S3 on a three-node cluster (ADR-0060, ADR-0061, M6 items 4 and 5): every call through one node and its effect seen through the
# others; a conditional write that sees the write before it, through another node; versioning, tags, copies, a
# batch delete; ListBuckets merged across shards, the same from every node; then the leader of a bucket's shard
# killed, and the run going on through the other nodes, every acknowledged write still there.
# Large objects (extents, ADR-0061): a 20 MB PUT and a 40 MB multipart upload through two nodes, read through a third;
# every node ends with every extent; they survive the leader's loss.
#
#   tools/cluster_s3_smoke.sh                ports 19500 and up
#   COSMO_PORT_BASE=29500 tools/cluster_s3_smoke.sh
set -u
cd "$(dirname "$0")/.."
BIN="$(pwd)/${COSMOSTORE:-out/cosmostore}"
BASE="${COSMO_PORT_BASE:-19500}"
WORK=$(mktemp -d)
PIDS=()
passed=0
failed=0

cleanup() {
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    # Ten seconds to go; then a process still there is named and killed, so a run never hangs here (one once did,
    # 11 hours, on a node TERM had not stopped).
    for i in $(seq 1 50); do
        alive=""
        for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
        [ -z "$alive" ] && break
        perl -e 'select(undef, undef, undef, 0.2)'
    done
    if [ -n "$alive" ]; then
        echo "cluster smoke: still running after TERM:$alive; killed" >&2
        for p in $alive; do kill -9 "$p" 2>/dev/null; done
    fi
    wait 2>/dev/null
    rm -rf "$WORK"
}
trap cleanup EXIT
cd "$WORK"

pass() { echo "ok   $1"; passed=$((passed + 1)); }
fail() { echo "FAIL $1"; failed=$((failed + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$3], got [$2]"; fi; }
pause() { perl -e "select(undef, undef, undef, $1)"; }

export AWS_ACCESS_KEY_ID=AKIACLUSTERSMOKE0001 AWS_SECRET_ACCESS_KEY=clustersmokesecret0123456789 AWS_DEFAULT_REGION=us-east-1
export AWS_MAX_ATTEMPTS=6 AWS_RETRY_MODE=standard
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > credentials
# Users (ADR-0088 §5): the same users file on every node.
printf '%s\n' "AKIACLUSTERREADER001 reader/secret/0123456789abcdefgh" "AKIACLUSTERANALYST01 analyst/secret/0123456789abcdefg" \
    "AKIACLUSTERTEMPKEY01 temp/secret/0123456789abcdefghij" "AKIACLUSTERWRITER001 writer/secret/0123456789abcdefgh" >> credentials
# The account's key, named: a key the users file does not name is refused.
echo "account $AWS_ACCESS_KEY_ID,AKIACLUSTERTEMPKEY01" > users
cat >> users <<'USERS'
reader:AIDACREADER01 AKIACLUSTERREADER001 {"Version":"2012-10-17","Statement":{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::team-c","arn:aws:s3:::team-c/*"]}}
writer:AIDACWRITER01 AKIACLUSTERWRITER001 {"Version":"2012-10-17","Statement":{"Effect":"Allow","Action":"s3:*","Resource":["arn:aws:s3:::wsrc-c","arn:aws:s3:::wsrc-c/*","arn:aws:s3:::wdst-c","arn:aws:s3:::wdst-c/*"]}}
analyst:AIDACANALYST1 AKIACLUSTERANALYST01 {"Version":"2012-10-17","Statement":{"Effect":"Allow","Action":["s3tables:Get*","s3tables:List*"],"Resource":["arn:aws:s3tables:*:*:bucket/lake-c","arn:aws:s3tables:*:*:bucket/lake-c/table/*"]}}
USERS
head -c 32 /dev/urandom | base64 > cluster.key
cat > cluster.conf <<EOF
cluster 00c1a55e5e0c1a55
shards 8
replicas 3
secret-file $WORK/cluster.key
node 1 peer=127.0.0.1:$((BASE + 1)) domain=a
node 2 peer=127.0.0.1:$((BASE + 2)) domain=b
node 3 peer=127.0.0.1:$((BASE + 3)) domain=c
EOF

# Event notifications (ADR-0078 §4): a webhook the shards' leaders deliver to.
hookport=$((BASE + 40))
: > hook.out
python3 -I "$OLDPWD/tools/webhook.py" "$hookport" "$WORK/hook.out" &
PIDS[9]=$!
printf 'hook http://127.0.0.1:%s/events\n' "$hookport" > targets
# Replication to "another endpoint" (ADR-0078 §4): node 1's own front stands in for one.
printf 'far http://127.0.0.1:%s %s %s\n' "$((BASE + 11))" "$AWS_ACCESS_KEY_ID" "$AWS_SECRET_ACCESS_KEY" > reptargets
# STS (ADR-0078 §2): the same token keys and roles on every node.
printf 'sts1 %s\n' "$(head -c 32 /dev/urandom | base64)" > sts.keys
# SSE's keys (ADR-0092 §2): the same files on every node.
printf 'sse1 %s\n' "$(head -c 32 /dev/urandom | base64)" > sse.keys
printf 'app-default %s\norders %s\n' "$(head -c 32 /dev/urandom | base64)" "$(head -c 32 /dev/urandom | base64)" > kms.keys
cat > roles <<'ROLES'
reader 3600 {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":["s3:GetObject","s3:ListBucket"],"Resource":["arn:aws:s3:::alpha","arn:aws:s3:::alpha/*"]}]}
# The role table replication names (ADR-0140 §3): one this server has.
replicator 3600 {"Version":"2012-10-17","Statement":[{"Effect":"Allow","Action":"s3tables:*","Resource":"*"}]}
ROLES
start() {
    mkdir -p "d$1"
    "$BIN" node "$WORK/d$1" --init --cluster-file cluster.conf --node "$1" --listen $((BASE + 10 + $1)) --credentials credentials --users-file users --sts-key-file sts.keys --roles-file "${ROLES_FILE:-roles}" --sse-key-file sse.keys --kms-key-file kms.keys --website-domain web.localhost --domain localhost --notify-targets targets --replication-targets reptargets --access-log-seconds 2 --inventory-day-seconds 4 --tables-day-seconds 24 --lifecycle-seconds 2 --zone-id local-az1 --restore-hour-seconds 1 $([ "$1" = 3 ] && echo --copy-keepalive-ms 50) >> "log$1" 2>&1 &
    PIDS[$1]=$!
}
# The AWS CLI against node n's S3 port.
on() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "http://127.0.0.1:$((BASE + 10 + n))" "$@"; }
code() { local n="$1"; shift; on "$n" "$@" 2>&1 | sed -n 's/.*error occurred (\([A-Za-z0-9]*\)).*/\1/p' | head -1; }
status() { "$BIN" cluster-status --cluster-file cluster.conf --node "$1" 2>/dev/null | tail -n +2 | grep -v "^#"; }

for n in 1 2 3; do start "$n"; done
# Every shard has a leader.
for i in $(seq 1 100); do
    leaders=$(status 1 | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
    [ "$leaders" = "8" ] && break
    pause 0.2
done
check "every shard has a leader" "$leaders" "8"

printf 'small object one' > one.txt
printf 'small object two' > two.txt
check "CreateBucket through node 1" "$(on 1 s3api create-bucket --bucket alpha --query Location --output text 2>&1)" "/alpha"
check "CreateBucket through node 2" "$(on 2 s3api create-bucket --bucket beta --query Location --output text 2>&1)" "/beta"
check "CreateBucket again through node 3" "$(code 3 s3api create-bucket --bucket alpha)" "BucketAlreadyOwnedByYou"
# A bucket made with object lock and an ACL in one request (ADR-0128 §1, the M31 exit review): its configuration
# written into the bucket its request made.
check "CreateBucket with object lock through node 2" "$(on 2 s3api create-bucket --bucket locked-c --object-lock-enabled-for-bucket --acl public-read --query Location --output text 2>&1)" "/locked-c"
check "its lock, through node 3" "$(on 3 s3api get-object-lock-configuration --bucket locked-c --query ObjectLockConfiguration.ObjectLockEnabled --output text 2>&1)" Enabled
check "its versioning" "$(on 1 s3api get-bucket-versioning --bucket locked-c --query Status --output text 2>&1)" Enabled
check "its ACL" "$(on 1 s3api get-bucket-acl --bucket locked-c --query 'Grants[?Grantee.URI==`http://acs.amazonaws.com/groups/global/AllUsers`].Permission' --output text 2>&1)" READ
on 1 s3api delete-bucket --bucket locked-c > /dev/null 2>&1 && pass "and deleted, empty" || fail "and deleted, empty"
for n in 1 2 3; do
    check "ListBuckets through node $n, merged across shards" "$(on "$n" s3api list-buckets --query 'Buckets[].Name' --output text 2>&1)" "alpha	beta"
done

etag=$(on 2 s3api put-object --bucket alpha --key k/one --body one.txt --query ETag --output text 2>&1)
check "PutObject through node 2" "$etag" "\"$(md5 -q one.txt 2>/dev/null || md5sum one.txt | cut -d' ' -f1)\""
check "GetObject through node 3 sees it" "$(on 3 s3api get-object --bucket alpha --key k/one got.txt --query ETag --output text 2>&1 && cat got.txt)" "$etag
small object one"
check "HeadObject through node 1" "$(on 1 s3api head-object --bucket alpha --key k/one --query ContentLength --output text 2>&1)" "16"
check "If-None-Match * through node 1 sees the write through node 2" "$(code 1 s3api put-object --bucket alpha --key k/one --body two.txt --if-none-match '*')" "PreconditionFailed"
check "If-None-Match * on a new key" "$(on 3 s3api put-object --bucket alpha --key k/two --body two.txt --if-none-match '*' --query ETag --output text 2>&1 | wc -c | tr -d ' ')" "35"
check "ListObjectsV2 through node 2" "$(on 2 s3api list-objects-v2 --bucket alpha --query 'Contents[].Key' --output text 2>&1)" "k/one	k/two"

on 1 s3api put-bucket-versioning --bucket beta --versioning-configuration Status=Enabled > /dev/null 2>&1
check "versioning through node 1, seen through node 3" "$(on 3 s3api get-bucket-versioning --bucket beta --query Status --output text 2>&1)" "Enabled"
on 2 s3api put-object --bucket beta --key v --body one.txt > /dev/null 2>&1
on 3 s3api put-object --bucket beta --key v --body two.txt > /dev/null 2>&1
check "two versions, written through two nodes" "$(on 1 s3api list-object-versions --bucket beta --query 'length(Versions)' --output text 2>&1)" "2"
on 2 s3api put-object-tagging --bucket alpha --key k/one --tagging 'TagSet=[{Key=colour,Value=green}]' > /dev/null 2>&1
check "tags through node 2, read through node 1" "$(on 1 s3api get-object-tagging --bucket alpha --key k/one --query 'TagSet[0].Value' --output text 2>&1)" "green"
on 3 s3api copy-object --bucket alpha --key k/copied --copy-source alpha/k/two > /dev/null 2>&1
check "CopyObject within a bucket" "$(on 2 s3api get-object --bucket alpha --key k/copied got2.txt > /dev/null 2>&1 && cat got2.txt)" "small object two"
# Copies between buckets of two shards (ADR-0144): alpha's and beta's. The destination's shard reads the source through
# its node's front, as the client, from alpha's shard.
check "CopyObject between buckets of two shards" "$(on 1 s3api copy-object --bucket beta --key copied --copy-source alpha/k/two --query 'CopyObjectResult.ETag' --output text 2>&1)" "\"$(md5 -q two.txt 2>/dev/null || md5sum two.txt | cut -d' ' -f1)\""
check "its bytes, read through node 3" "$(on 3 s3 cp s3://beta/copied - 2>&1)" "small object two"
check "its tags copied (COPY)" "$(on 2 s3api copy-object --bucket beta --key tagged --copy-source alpha/k/one > /dev/null 2>&1; on 3 s3api get-object-tagging --bucket beta --key tagged --query 'TagSet[0].Value' --output text 2>&1)" green
check "its tags replaced (REPLACE)" "$(on 2 s3api copy-object --bucket beta --key retagged --copy-source alpha/k/one --tagging-directive REPLACE --tagging 'colour=red' > /dev/null 2>&1; on 1 s3api get-object-tagging --bucket beta --key retagged --query 'TagSet[0].Value' --output text 2>&1)" red
check "its metadata replaced (REPLACE)" "$(on 3 s3api copy-object --bucket beta --key remeta --copy-source alpha/k/one --metadata-directive REPLACE --content-type text/x-copied --metadata note=fresh > /dev/null 2>&1; on 2 s3api head-object --bucket beta --key remeta --query '[ContentType,Metadata.note]' --output text 2>&1 | tr '\t' ' ')" "text/x-copied fresh"
check "the source's condition, at its shard: PreconditionFailed" "$(code 1 s3api copy-object --bucket beta --key nope --copy-source alpha/k/one --copy-source-if-match '"0123"')" PreconditionFailed
check "a source not there: NoSuchKey" "$(code 2 s3api copy-object --bucket beta --key nope --copy-source alpha/k/none)" NoSuchKey
check "nothing made for them" "$(code 3 s3api head-object --bucket beta --key nope)" 404
oldest=$(on 1 s3api list-object-versions --bucket beta --prefix v --query 'Versions[-1].VersionId' --output text 2>&1)
check "a version of a versioned source" "$(on 2 s3api copy-object --bucket alpha --key fromv --copy-source "beta/v?versionId=$oldest" --query CopySourceVersionId --output text 2>&1) $(on 3 s3 cp s3://alpha/fromv - 2>&1)" "$oldest small object one"
upload=$(on 1 s3api create-multipart-upload --bucket beta --key ranged --query UploadId --output text 2>&1)
petag=$(on 2 s3api upload-part-copy --bucket beta --key ranged --upload-id "$upload" --part-number 1 --copy-source alpha/k/one --copy-source-range bytes=0-4 --query CopyPartResult.ETag --output text 2>&1)
on 3 s3api complete-multipart-upload --bucket beta --key ranged --upload-id "$upload" --multipart-upload "{\"Parts\":[{\"PartNumber\":1,\"ETag\":$petag}]}" > /dev/null 2>&1
check "UploadPartCopy of a range, from another shard" "$(on 1 s3 cp s3://beta/ranged - 2>&1)" "small"
head -c $((100 << 20)) /dev/urandom > big100.bin
on 1 s3 cp big100.bin s3://alpha/big100 > /dev/null 2>&1
on 2 s3 cp s3://alpha/big100 s3://beta/big100 > /dev/null 2>&1
on 3 s3 cp s3://beta/big100 big100.got > /dev/null 2>&1
check "100 MiB by the CLI's multipart copy, between two shards" "$(cmp -s big100.got big100.bin && echo same)" same
# One CopyObject past 64 MiB (ADR-0146): its data written and pushed outside its shard's gate, only its commit under it.
# While it runs, small writes to its shard go on: ones that waited for its gate would all end after it.
head -c $((256 << 20)) /dev/urandom > big256.bin
on 1 s3 cp big256.bin s3://alpha/big256 > /dev/null 2>&1
for dst in beta alpha; do
    rm -f smalls.out; printf 'x' > tiny.txt
    ( for i in $(seq 1 40); do on 3 s3api put-object --bucket "$dst" --key "tiny$i" --body tiny.txt > /dev/null 2>&1 && date +%s >> smalls.out; done ) &
    smallPid=$!
    copied=$(on 2 s3api copy-object --bucket "$dst" --key whole256 --copy-source alpha/big256 --cli-read-timeout 0 --query CopyObjectResult.ETag --output text 2>&1)
    copyEnd=$(date +%s)
    wait "$smallPid"
    during=$(awk -v e="$copyEnd" '$1 < e' smalls.out | wc -l | tr -d ' ')
    check "one CopyObject of 256 MiB into $dst" "$copied" "\"$(md5 -q big256.bin 2>/dev/null || md5sum big256.bin | cut -d' ' -f1)\""
    check "its bytes, into $dst" "$(on 3 s3 cp "s3://$dst/whole256" whole256.got > /dev/null 2>&1; cmp -s whole256.got big256.bin && echo same)" same
    check "small writes to its shard answered while it ran, into $dst ($during)" "$([ "$during" -ge 3 ] && echo some)" some
    on 1 s3api delete-object --bucket "$dst" --key whole256 > /dev/null 2>&1
    for i in $(seq 1 40); do on 1 s3api delete-object --bucket "$dst" --key "tiny$i" > /dev/null 2>&1; done
done
on 1 s3api delete-object --bucket alpha --key big256 > /dev/null 2>&1
# A copy source sent wholly encoded is routed by its bucket decoded (the M39 exit review's M2).
check "a copy source wholly URL-encoded" "$(python3 -I "$OLDPWD/tools/s3_raw.py" put-with "http://127.0.0.1:$((BASE + 13))" beta encoded '' x-amz-copy-source:alpha%2Fk%2Ftwo | cut -d' ' -f1) $(on 1 s3 cp s3://beta/encoded - 2>&1)" "200 small object two"
check "aws s3 sync between two shards' buckets (k/one, k/two, k/copied)" "$(on 1 s3 sync s3://alpha/k s3://beta/synced > /dev/null 2>&1; on 2 s3 ls s3://beta/synced/ | wc -l | tr -d ' ')" 3
printf 'sealed, copied' > sealed.txt
on 1 s3api put-object --bucket alpha --key sse3 --body sealed.txt --server-side-encryption AES256 > /dev/null 2>&1
# Under app-default, which the key-removal checks below keep: beta keeps its versions.
check "an SSE-S3 source, sealed again under SSE-KMS" "$(on 2 s3api copy-object --bucket beta --key ssek --copy-source alpha/sse3 --server-side-encryption aws:kms --ssekms-key-id app-default --query SSEKMSKeyId --output text 2>&1) $(on 3 s3 cp s3://beta/ssek - 2>&1)" "app-default sealed, copied"
check "an SSE-KMS source, copied in the clear" "$(on 1 s3api copy-object --bucket alpha --key plainagain --copy-source beta/ssek > /dev/null 2>&1; on 2 s3api head-object --bucket alpha --key plainagain --query ServerSideEncryption --output text 2>&1) $(on 2 s3 cp s3://alpha/plainagain - 2>&1)" "None sealed, copied"
on 3 s3api put-object --bucket alpha --key arch --body one.txt --storage-class GLACIER > /dev/null 2>&1
check "an archived source: InvalidObjectState" "$(code 1 s3api copy-object --bucket beta --key arch --copy-source alpha/arch)" InvalidObjectState
# Read as the client at the source's shard: a user beta's policy lets write is refused alpha's object, until alpha's
# policy lets it read.
on 1 s3api put-bucket-policy --bucket beta --policy '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::000000000000:user/writer"},"Action":"s3:PutObject","Resource":"arn:aws:s3:::beta/*"}]}' > /dev/null 2>&1
check "a user who may write beta, not read alpha: AccessDenied" "$(AWS_ACCESS_KEY_ID=AKIACLUSTERWRITER001 AWS_SECRET_ACCESS_KEY=writer/secret/0123456789abcdefgh code 2 s3api copy-object --bucket beta --key bywriter --copy-source alpha/k/two)" AccessDenied
on 1 s3api put-bucket-policy --bucket alpha --policy '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"AWS":"arn:aws:iam::000000000000:user/writer"},"Action":"s3:GetObject","Resource":"arn:aws:s3:::alpha/k/two"}]}' > /dev/null 2>&1
check "and once alpha's policy lets them read it, copied" "$(AWS_ACCESS_KEY_ID=AKIACLUSTERWRITER001 AWS_SECRET_ACCESS_KEY=writer/secret/0123456789abcdefgh on 3 s3api copy-object --bucket beta --key bywriter --copy-source alpha/k/two > /dev/null 2>&1; on 1 s3 cp s3://beta/bywriter - 2>&1)" "small object two"
on 2 s3api delete-bucket-policy --bucket alpha > /dev/null 2>&1
on 2 s3api delete-bucket-policy --bucket beta > /dev/null 2>&1
# A copy read is a node's, stamped: a client's is refused, never routed as the copy it names (ADR-0144 §2).
# Unsigned, so only the front's refusal answers it: stripped, it would be a request like any other.
check "a client's copy read field: refused" "$(python3 -I "$OLDPWD/tools/s3_raw.py" put-with "http://127.0.0.1:$((BASE + 11))" beta forged text x-amz-copy-source:alpha/k/two '!x-cosmo-copy-read:1' | cut -d' ' -f1,3)" "403 AccessDenied"
presigned=$(python3 -I "$OLDPWD/tools/s3_raw.py" presign "http://127.0.0.1:$((BASE + 12))" PUT beta presigned 300)
check "a presigned copy from another shard: NotImplemented" "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -H 'x-amz-copy-source: alpha/k/two' "$presigned")" 501
check "neither made anything" "$(code 1 s3api head-object --bucket beta --key forged; code 1 s3api head-object --bucket beta --key presigned)" "404
404"
for k in fromv big100 sse3 plainagain arch; do on 1 s3api delete-object --bucket alpha --key "$k" > /dev/null 2>&1; done
check "DeleteObjects through node 1" "$(on 1 s3api delete-objects --bucket alpha --delete 'Objects=[{Key=k/two},{Key=k/copied}]' --query 'length(Deleted)' --output text 2>&1)" "2"
check "the delete seen through node 3" "$(code 3 s3api head-object --bucket alpha --key k/two)" "404"

# Large objects: extents pushed to a majority before their records are proposed (ADR-0061). A follower of alpha's shard
# is down while they are written, so it must fetch them when it comes back.
md5of() { md5 -q "$1" 2>/dev/null || md5sum "$1" | cut -d' ' -f1; }
aShard=$(status 1 | awk '$1 != 65535' | sort -k7 -n -r | head -1 | awk '{ print $1 }')
aLeader=$(status 1 | awk -v s="$aShard" '$1 == s { print $4 }')
down=$(( aLeader % 3 + 1 ))
up=$(( down % 3 + 1 ))
[ "$up" = "$aLeader" ] || up="$aLeader"
kill -9 "${PIDS[$down]}" 2>/dev/null
wait "${PIDS[$down]}" 2>/dev/null
PIDS[$down]=""
live=()
for n in 1 2 3; do [ "$n" != "$down" ] && live+=("$n"); done
head -c 20000000 /dev/urandom > big.bin
head -c 41943040 /dev/urandom > huge.bin
check "node $down down: a 20 MB PUT through node ${live[0]}" "$(on "${live[0]}" s3api put-object --bucket alpha --key big --body big.bin --query ETag --output text 2>&1)" "\"$(md5of big.bin)\""
on "${live[1]}" s3 cp huge.bin s3://alpha/huge > /dev/null 2>&1
check "a 40 MB multipart upload through node ${live[1]}" "$(on "${live[0]}" s3api head-object --bucket alpha --key huge --query ContentLength --output text 2>&1)" "41943040"
on "${live[1]}" s3api get-object --bucket alpha --key big big.got > /dev/null 2>&1
check "the 20 MB object read through node ${live[1]}" "$(md5of big.got)" "$(md5of big.bin)"
on "${live[0]}" s3 cp s3://alpha/huge huge.got > /dev/null 2>&1
check "the multipart object read through node ${live[0]}, by ranges" "$(md5of huge.got)" "$(md5of huge.bin)"
extents() { find "d$1" -name 'ext-*.ce' | wc -l | tr -d ' '; }
check "the extents are on the two live nodes" "$([ "$(extents "${live[0]}")" -ge 6 ] && [ "$(extents "${live[0]}")" = "$(extents "${live[1]}")" ] && echo yes)" "yes"
# The nodes' files compared (ADR-0096 §6): node $down comes back with a roles file of its own, the same roles and a
# comment more, so its digest differs and cluster-status says so; the others agree.
check "cluster-status: the files agree" "$("$BIN" cluster-status --cluster-file cluster.conf --node "${live[0]}" 2>/dev/null | grep -c '^# files agree')" 1
{ cat roles; echo "# node $down's own copy"; } > roles.own
ROLES_FILE=roles.own start "$down"
for i in $(seq 1 75); do
    [ "$(extents "$down")" = "$(extents "${live[0]}")" ] && break
    pause 0.2
done
check "node $down back: it fetched the extents it missed" "$(extents "$down")" "$(extents "${live[0]}")"
check "cluster-status: node $down's roles file differs" "$("$BIN" cluster-status --cluster-file cluster.conf --node "${live[0]}" 2>/dev/null | grep '^# file-differs' | cut -d' ' -f3)" roles-file
differs=$("$BIN" cluster-status --cluster-file cluster.conf --node "${live[0]}" 2>/dev/null | grep '^# file-differs')
digestOf() { echo "$differs" | tr ' ' '\n' | sed -n "s/^node$1=//p"; }
check "cluster-status: node $down's digest is not the others', and theirs agree" "$([ -n "$(digestOf "$down")" ] && [ "$(digestOf "$down")" != "$(digestOf "${live[0]}")" ] && [ "$(digestOf "${live[0]}")" = "$(digestOf "${live[1]}")" ] && echo yes)" yes

# The leader of alpha's shard goes down; the others go on.
# Find alpha's shard by asking every node's status for the shard that has applied the most entries.
alphaShard=$(status 1 | awk '$1 != 65535' | sort -k7 -n -r | head -1 | awk '{ print $1 }')
leader=$(status 1 | awk -v s="$alphaShard" '$1 == s { print $4 }')
kill -9 "${PIDS[$leader]}" 2>/dev/null
wait "${PIDS[$leader]}" 2>/dev/null
PIDS[$leader]=""
other=$(( leader % 3 + 1 ))
third=$(( other % 3 + 1 ))
check "node $leader killed: a write through node $other goes on" "$(on "$other" s3api put-object --bucket alpha --key k/three --body two.txt --query ETag --output text 2>&1 | wc -c | tr -d ' ')" "35"
check "every acknowledged write is there, through node $third" "$(on "$third" s3api list-objects-v2 --bucket alpha --query 'Contents[].Key' --output text 2>&1)" "big	huge	k/one	k/three"
check "and its tags" "$(on "$third" s3api get-object-tagging --bucket alpha --key k/one --query 'TagSet[0].Value' --output text 2>&1)" "green"
check "ListBuckets with a node down" "$(on "$other" s3api list-buckets --query 'Buckets[].Name' --output text 2>&1)" "alpha	beta"
rm -f big.got huge.got
for i in $(seq 1 25); do
    on "$third" s3api get-object --bucket alpha --key big big.got > /dev/null 2>&1 && [ "$(md5of big.got)" = "$(md5of big.bin)" ] && break
    pause 0.4
done
check "the 20 MB object survives the leader's loss" "$(md5of big.got)" "$(md5of big.bin)"
on "$other" s3 cp s3://alpha/huge huge.got > /dev/null 2>&1
check "and the multipart one" "$(md5of huge.got)" "$(md5of huge.bin)"

# It comes back and serves too.
start "$leader"
for i in $(seq 1 50); do
    got=$(on "$leader" s3api head-object --bucket alpha --key k/three --query ContentLength --output text 2>/dev/null)
    [ "$got" = "16" ] && break
    pause 0.2
done
check "node $leader back: it serves the write made while it was down" "$got" "16"

# STS on a cluster (ADR-0078 §2): a session made through one node signs through the others, and a role narrows it.
read -r sk ss st <<< "$(on 1 sts get-session-token --duration-seconds 900 --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>&1)"
check "get-session-token through node 1" "${sk:0:4}" ASIA
check "its session writes through node 2" "$(AWS_ACCESS_KEY_ID="$sk" AWS_SECRET_ACCESS_KEY="$ss" AWS_SESSION_TOKEN="$st" on 2 s3api put-object --bucket beta --key by-session --body one.txt --query ETag --output text 2>&1 | wc -c | tr -d ' ')" 35
read -r rk rs rt <<< "$(on 3 sts assume-role --role-arn arn:aws:iam::000000000000:role/reader --role-session-name smoke --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>&1)"
check "assume-role through node 3" "${rk:0:4}" ASIA
check "the role reads through node 1" "$(AWS_ACCESS_KEY_ID="$rk" AWS_SECRET_ACCESS_KEY="$rs" AWS_SESSION_TOKEN="$rt" on 1 s3api head-object --bucket alpha --key k/three --query ContentLength --output text 2>&1)" 16
check "but does not write through node 2" "$(AWS_ACCESS_KEY_ID="$rk" AWS_SECRET_ACCESS_KEY="$rs" AWS_SESSION_TOKEN="$rt" code 2 s3api put-object --bucket alpha --key no --body one.txt)" AccessDenied
check "nor read beta" "$(AWS_ACCESS_KEY_ID="$rk" AWS_SECRET_ACCESS_KEY="$rs" AWS_SESSION_TOKEN="$rt" code 1 s3api head-object --bucket beta --key by-session)" 403

# A bucket's website on a cluster (ADR-0078 §3): configured through one node, served by every one.
on 1 s3api create-bucket --bucket site > /dev/null 2>&1
printf 'home' > home.html; printf 'oops' > oops.html
on 1 s3 cp home.html s3://site/index.html > /dev/null 2>&1
on 2 s3 cp oops.html s3://site/error.html > /dev/null 2>&1
on 3 s3api put-bucket-policy --bucket site --policy '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":"*","Action":"s3:GetObject","Resource":"arn:aws:s3:::site/*"}]}' > /dev/null 2>&1
on 2 s3api put-bucket-website --bucket site --website-configuration '{"IndexDocument":{"Suffix":"index.html"},"ErrorDocument":{"Key":"error.html"}}' > /dev/null 2>&1 && pass "put-bucket-website through node 2" || fail "put-bucket-website through node 2"
for n in 1 2 3; do
    port=$((BASE + 10 + n))
    check "the site through node $n" "$(curl -s -w ' %{http_code}' -H "Host: site.web.localhost:$port" "http://127.0.0.1:$port/")" "home 200"
done
check "its error document" "$(curl -s -w ' %{http_code}' -H "Host: site.web.localhost:$((BASE + 13))" "http://127.0.0.1:$((BASE + 13))/nothing")" "oops 404"

# Replication on a cluster (ADR-0078 §4): the source's shard's leader sends each replica through its node's front, to
# a bucket of another shard, with the source's version id and ETag; or to another endpoint.
shardOf() { python3 -c 'import hashlib,sys; d=hashlib.sha256(bytes.fromhex("00c1a55e5e0c1a55")+sys.argv[1].encode()).digest(); print(int.from_bytes(d[:8],"big") % 8)' "$1"; }
rdst=""
for c in rdst rdst1 rdst2 rdst3 rdst4 rdst5 rdst6 rdst7; do [ "$(shardOf "$c")" != "$(shardOf rsrc)" ] && { rdst=$c; break; }; done
on 1 s3api create-bucket --bucket rsrc > /dev/null 2>&1
on 2 s3api create-bucket --bucket "$rdst" > /dev/null 2>&1
on 3 s3api create-bucket --bucket faraway > /dev/null 2>&1
n=1
for b in rsrc "$rdst" faraway; do on "$n" s3api put-bucket-versioning --bucket "$b" --versioning-configuration Status=Enabled > /dev/null 2>&1; n=$((n % 3 + 1)); done
rconf='{"Role":"r","Rules":[{"ID":"here","Priority":1,"Status":"Enabled","Filter":{"Prefix":"r/"},"DeleteMarkerReplication":{"Status":"Enabled"},"Destination":{"Bucket":"arn:aws:s3:::RDST"}},{"ID":"far","Priority":2,"Status":"Enabled","Filter":{"Prefix":"f/"},"DeleteMarkerReplication":{"Status":"Enabled"},"Destination":{"Bucket":"arn:cosmostore:s3::far:faraway"}},{"ID":"lost","Priority":3,"Status":"Enabled","Filter":{"Prefix":"lost/"},"DeleteMarkerReplication":{"Status":"Disabled"},"Destination":{"Bucket":"arn:cosmostore:s3::far:nobucket"}}]}'
on 3 s3api put-bucket-replication --bucket rsrc --replication-configuration "${rconf/RDST/$rdst}" > /dev/null 2>&1 && pass "put-bucket-replication through node 3 (to $rdst, shard $(shardOf "$rdst"); the source's is $(shardOf rsrc))" || fail "put-bucket-replication through node 3"
printf 'replicate me' > r1.txt
head -c 9437184 /dev/urandom > r2.bin
on 1 s3api put-object --bucket rsrc --key r/small.txt --body r1.txt > /dev/null 2>&1
on 2 s3 cp r2.bin s3://rsrc/r/multi.bin > /dev/null 2>&1
# Over the 64 MiB a request through the front may hold: its replica is an upload with its parts.
head -c 75497472 /dev/urandom > r3.bin
on 3 s3 cp r3.bin s3://rsrc/r/large.bin > /dev/null 2>&1
on 3 s3api put-object --bucket rsrc --key f/small.txt --body r1.txt --metadata colour=blue > /dev/null 2>&1
on 1 s3api put-object --bucket rsrc --key lost/x.txt --body r1.txt > /dev/null 2>&1
# A second refusal in the same batch: each is noted, neither drops the other (found with M13's cluster smoke).
on 2 s3api put-object --bucket rsrc --key lost/y.txt --body r1.txt > /dev/null 2>&1
# A sealed source (ADR-0092 §2): the delivery task opens it with the node's keys, and its replica reads.
on 2 s3api put-object --bucket rsrc --key r/sealed.txt --body r1.txt --server-side-encryption AES256 > /dev/null 2>&1
status_of() { on "$1" s3api head-object --bucket rsrc --key "$2" --query ReplicationStatus --output text 2>/dev/null; }
replicated() {
    for i in $(seq 1 80); do [ "$(status_of 3 "$1")" = COMPLETED ] && return 0; pause 0.25; done
    return 1
}
for k in r/small.txt r/multi.bin r/large.bin r/sealed.txt; do
    replicated "$k" && pass "$k replicated" || fail "$k replicated: $(status_of 3 "$k")"
    sv=$(on 1 s3api head-object --bucket rsrc --key "$k" --query '[VersionId,ETag]' --output text 2>&1)
    check "$k keeps its version id and ETag, read through node 2" "$(on 2 s3api head-object --bucket "$rdst" --key "$k" --query '[VersionId,ETag]' --output text 2>&1)" "$sv"
    check "$k is a replica" "$(on 3 s3api head-object --bucket "$rdst" --key "$k" --query ReplicationStatus --output text 2>&1)" REPLICA
done
# A client's replica fields (the M7 review's B2): only this node's own delivery may send them (its stamp); a client's
# never reach the shard, so its signature over them fails, and no version takes the id it names.
forged=$(python3 -I "$OLDPWD/tools/s3_raw.py" put-with "http://127.0.0.1:$((BASE + 12))" "$rdst" forged.txt "forged" x-cosmo-replica-version:0123456789abcdef0123456789abcdef x-cosmo-replica-md5:0123456789abcdef0123456789abcdef 2>&1)
check "a client's replica fields are not taken" "$(echo "$forged" | awk '{print ($1 >= 400 || $2 != "0123456789abcdef0123456789abcdef") ? "refused" : "taken: " $0}')" refused
check "the same status through every node" "$(status_of 1 r/multi.bin) $(status_of 2 r/multi.bin)" "COMPLETED COMPLETED"
check "a multipart ETag" "$(on 1 s3api head-object --bucket "$rdst" --key r/multi.bin --query ETag --output text 2>&1 | grep -c -- '-2"')" 1
check "the multipart replica's bytes" "$(on 3 s3 cp "s3://$rdst/r/multi.bin" - 2>/dev/null | cmp -s - r2.bin && echo same)" same
check "the 72 MiB replica's bytes" "$(on 1 s3 cp "s3://$rdst/r/large.bin" - 2>/dev/null | cmp -s - r3.bin && echo same)" same
# Read whole in one GET through each node, past the 64 MiB a request may hold: a GET's answer is streamed (ADR-0140 §6).
for n in 1 2 3; do
    rm -f whole.bin
    on "$n" s3api get-object --bucket "$rdst" --key r/large.bin whole.bin > /dev/null 2>&1
    check "the 72 MiB replica in one GET through node $n" "$(cmp -s whole.bin r3.bin && echo same)" same
done
check "its second part, by number" "$(on 2 s3api head-object --bucket "$rdst" --key r/multi.bin --part-number 2 --query ContentLength --output text 2>&1)" 1048576
marker=$(on 2 s3api delete-object --bucket rsrc --key r/small.txt --query VersionId --output text 2>&1)
for i in $(seq 1 40); do
    got=$(on 3 s3api list-object-versions --bucket "$rdst" --prefix r/small.txt --query 'DeleteMarkers[0].VersionId' --output text 2>/dev/null)
    [ "$got" = "$marker" ] && break
    pause 0.25
done
check "a delete marker replicated with its id" "$got" "$marker"
replicated f/small.txt && pass "to another endpoint: replicated" || fail "to another endpoint: replicated: $(status_of 3 f/small.txt)"
check "its ETag there" "$(on 2 s3api head-object --bucket faraway --key f/small.txt --query ETag --output text 2>&1)" "$(on 1 s3api head-object --bucket rsrc --key f/small.txt --query ETag --output text 2>&1)"
check "its metadata there" "$(on 2 s3api head-object --bucket faraway --key f/small.txt --query Metadata.colour --output text 2>&1)" blue
for i in $(seq 1 60); do [ "$(status_of 2 lost/x.txt)" = FAILED ] && break; pause 0.25; done
check "a destination that refuses: FAILED, through every node" "$(status_of 1 lost/x.txt) $(status_of 2 lost/x.txt) $(status_of 3 lost/x.txt)" "FAILED FAILED FAILED"
for i in $(seq 1 60); do [ "$(status_of 2 lost/y.txt)" = FAILED ] && break; pause 0.25; done
check "and a second refusal of the batch, FAILED too" "$(status_of 1 lost/x.txt) $(status_of 3 lost/y.txt)" "FAILED FAILED"

# Access logs on a cluster (ADR-0078 §4): each request's line, queued on the node whose shard served it, delivered as
# an object through that node's front, into a target that may be another shard's.
logsb=""
for c in logs logs1 logs2 logs3 logs4 logs5 logs6 logs7; do [ "$(shardOf "$c")" != "$(shardOf logged)" ] && { logsb=$c; break; }; done
on 1 s3api create-bucket --bucket logged > /dev/null 2>&1
on 2 s3api create-bucket --bucket "$logsb" > /dev/null 2>&1
on 2 s3api put-bucket-logging --bucket logged --bucket-logging-status "{\"LoggingEnabled\":{\"TargetBucket\":\"$logsb\",\"TargetPrefix\":\"in/\"}}" > /dev/null 2>&1 && pass "put-bucket-logging through node 2 (into $logsb, another shard)" || fail "put-bucket-logging through node 2"
for n in 1 2 3; do on "$n" s3api put-object --bucket logged --key "seen$n" --body one.txt > /dev/null 2>&1; done
on 3 s3api get-object --bucket logged --key seen1 got.txt > /dev/null 2>&1
loglines() {
    rm -rf logsdir; mkdir logsdir
    on 1 s3 cp --recursive "s3://$logsb/in/" logsdir/ > /dev/null 2>&1
    cat logsdir/* 2>/dev/null
}
# Both kinds of line: the GET's may land in a later log object than the PUTs'.
for i in $(seq 1 40); do
    got=$(loglines)
    [ "$(printf '%s\n' "$got" | grep -c 'REST.PUT.OBJECT seen')" = 3 ] && [ "$(printf '%s\n' "$got" | grep -c 'REST.GET.OBJECT seen1')" = 1 ] && break
    pause 0.5
done
check "the three PUTs through three nodes, in its access log" "$(loglines | grep -c 'REST.PUT.OBJECT seen')" 3
check "and the GET" "$(loglines | grep -c 'REST.GET.OBJECT seen1')" 1
check "a line names its bucket and requester" "$(loglines | grep 'REST.PUT.OBJECT seen2' | awk '{ print $2, $6 }')" "logged $AWS_ACCESS_KEY_ID"
# A bucket that logs into itself: the log objects' own PUTs are not logged, so it stops once requests do.
on 3 s3api create-bucket --bucket selflog > /dev/null 2>&1
on 3 s3api put-bucket-logging --bucket selflog --bucket-logging-status '{"LoggingEnabled":{"TargetBucket":"selflog","TargetPrefix":"log/"}}' > /dev/null 2>&1
on 1 s3api put-object --bucket selflog --key x --body one.txt > /dev/null 2>&1
selfcount() { on 2 s3api list-objects-v2 --bucket selflog --prefix log/ --query 'length(Contents)' --output text 2>/dev/null; }
for i in $(seq 1 40); do [ "$(selfcount)" != None ] && [ "$(selfcount)" -ge 1 ] 2>/dev/null && break; pause 0.5; done
pause 7
first=$(selfcount)
pause 7
check "a bucket logging into itself stops (each listing adds one object, its deliveries none)" "$(selfcount)" "$((first + 1))"

# Inventory on a cluster (ADR-0078 §4): the source's shard's leader makes the report and writes it through its node's
# front, into a destination of another shard.
invdst=""
for c in invdst invdst1 invdst2 invdst3 invdst4 invdst5 invdst6 invdst7; do [ "$(shardOf "$c")" != "$(shardOf inv)" ] && { invdst=$c; break; }; done
on 1 s3api create-bucket --bucket inv > /dev/null 2>&1
on 2 s3api create-bucket --bucket "$invdst" > /dev/null 2>&1
for n in 1 2 3; do on "$n" s3api put-object --bucket inv --key "i$n" --body one.txt > /dev/null 2>&1; done
on 3 s3api put-bucket-inventory-configuration --bucket inv --id daily --inventory-configuration "{\"Id\":\"daily\",\"IsEnabled\":true,\"Destination\":{\"S3BucketDestination\":{\"Bucket\":\"arn:aws:s3:::$invdst\",\"Format\":\"CSV\",\"Prefix\":\"rep\"}},\"Schedule\":{\"Frequency\":\"Daily\"},\"IncludedObjectVersions\":\"Current\",\"OptionalFields\":[\"Size\",\"ETag\"]}" > /dev/null 2>&1 && pass "put-bucket-inventory-configuration through node 3 (into $invdst, another shard)" || fail "put-bucket-inventory-configuration through node 3"
for i in $(seq 1 80); do
    m=$(on 1 s3api list-objects-v2 --bucket "$invdst" --prefix rep/inv/daily/ --query "Contents[?ends_with(Key, 'manifest.json')].Key | [0]" --output text 2>/dev/null)
    [ -n "$m" ] && [ "$m" != "None" ] && break
    pause 0.25
done
check "a report is written" "$([ -n "$m" ] && [ "$m" != "None" ] && echo yes)" yes
on 2 s3api delete-bucket-inventory-configuration --bucket inv --id daily > /dev/null 2>&1
pause 1
on 2 s3 cp "s3://$invdst/$m" manifest.json > /dev/null 2>&1
on 3 s3 cp "s3://$invdst/${m%manifest.json}manifest.checksum" manifest.checksum > /dev/null 2>&1
check "its manifest's checksum" "$(cat manifest.checksum)" "$(python3 -c 'import hashlib; print(hashlib.md5(open("manifest.json","rb").read()).hexdigest())')"
data=$(python3 -c 'import json,sys; print(json.load(open("manifest.json"))["files"][0]["key"])')
on 1 s3 cp "s3://$invdst/$data" data.csv.gz > /dev/null 2>&1
check "its CSV: a row per object, with the bucket, key, size and ETag" "$(python3 -c 'import gzip,csv; r=list(csv.reader(gzip.open("data.csv.gz","rt"))); print(len(r), len(r[0]), r[0][0], sorted(x[1] for x in r))')" "3 4 inv ['i1', 'i2', 'i3']"

# Access Points on a cluster (ADR-0078 §5): names claimed in group 0, unique across shards; S3 Control through any
# node; an alias or an ARN's host routed to its bucket's shard.
ctl() { local n="$1"; shift; AWS_ENDPOINT_URL="http://localhost:$((BASE + 10 + n))" aws --no-cli-pager s3control "$@" --account-id 000000000000; }
apon() { local n="$1"; shift; AWS_ENDPOINT_URL="http://localhost:$((BASE + 10 + n))" aws --no-cli-pager "$@"; }
errcode() { "$@" 2>&1 | sed -n 's/.*error occurred (\([A-Za-z0-9]*\)).*/\1/p' | head -1; }
apb=""
for c in apb apb1 apb2 apb3 apb4 apb5 apb6 apb7; do [ "$(shardOf "$c")" != "$(shardOf apa)" ] && { apb=$c; break; }; done
on 1 s3api create-bucket --bucket apa > /dev/null 2>&1
on 2 s3api create-bucket --bucket "$apb" > /dev/null 2>&1
printf 'through a door' > ap.txt
alias=$(ctl 1 create-access-point --name door --bucket apa --query Alias --output text 2>&1)
check "create-access-point through node 1 gives an alias" "${alias: -8}" "-s3alias"
check "get-access-point through node 3" "$(ctl 3 get-access-point --name door --query '[Bucket,Alias]' --output text 2>&1)" "apa	$alias"
check "the name again, for a bucket of another shard, through node 2" "$(errcode ctl 2 create-access-point --name door --bucket "$apb")" AccessPointAlreadyOwnedByYou
check "a bucket that is not there" "$(errcode ctl 2 create-access-point --name nowhere --bucket nobucket)" NoSuchBucket
check "leaves its name unclaimed" "$(errcode ctl 3 get-access-point --name nowhere)" NoSuchAccessPoint
ctl 2 create-access-point --name window --bucket "$apb" > /dev/null 2>&1 && pass "another, on $apb (shard $(shardOf "$apb"); apa's is $(shardOf apa))" || fail "another, on $apb"
check "list-access-points through node 3: every shard's" "$(ctl 3 list-access-points --query 'AccessPointList[].Name' --output text 2>&1 | tr '\t' ' ')" "door window"
check "and a bucket's, through node 1" "$(ctl 1 list-access-points --bucket "$apb" --query 'AccessPointList[].Name' --output text 2>&1)" window
on 2 s3api put-object --bucket "$alias" --key ap/door.txt --body ap.txt > /dev/null 2>&1 && pass "a write by its alias through node 2" || fail "a write by its alias through node 2"
check "lands in its bucket, read through node 3" "$(on 3 s3 cp s3://apa/ap/door.txt - 2>&1)" "through a door"
check "a listing by its alias through node 1" "$(on 1 s3api list-objects-v2 --bucket "$alias" --query 'Contents[].Key' --output text 2>&1)" ap/door.txt
check "a read by its ARN through node 3" "$(apon 3 s3api get-object --bucket arn:aws:s3:us-east-1:000000000000:accesspoint/door --key ap/door.txt ap.out > /dev/null 2>&1; cat ap.out 2>&1)" "through a door"
ctl 1 put-access-point-policy --name door --policy '{"Version":"2012-10-17","Statement":[{"Effect":"Deny","Principal":{"AWS":"arn:aws:iam:::user/'"$AWS_ACCESS_KEY_ID"'"},"Action":"s3:PutObject","Resource":"arn:aws:s3:us-east-1:000000000000:accesspoint/door/object/*"}]}' > /dev/null 2>&1 && pass "put-access-point-policy through node 1" || fail "put-access-point-policy through node 1"
check "its policy denies a write through it, through node 3" "$(errcode on 3 s3api put-object --bucket "$alias" --key ap/no.txt --body ap.txt)" AccessDenied
ctl 2 delete-access-point --name door > /dev/null 2>&1 && pass "delete-access-point through node 2" || fail "delete-access-point through node 2"
check "gone through node 1" "$(errcode ctl 1 get-access-point --name door)" NoSuchAccessPoint
check "and its alias with it" "$(errcode on 3 s3api list-objects-v2 --bucket "$alias")" NoSuchBucket
ctl 3 create-access-point --name door --bucket "$apb" > /dev/null 2>&1 && pass "its name free again, taken for $apb" || fail "its name free again, taken for $apb"
on 1 s3api delete-bucket --bucket "$apb" > /dev/null 2>&1
ctl 2 create-access-point --name window --bucket apa > /dev/null 2>&1 && pass "a deleted bucket's names are let go" || fail "a deleted bucket's names are let go"
check "and the access point is apa's" "$(ctl 1 get-access-point --name window --query Bucket --output text 2>&1)" apa

# Directory buckets on a cluster (ADR-0080 §8): made through one node, listed through every one (the shards merged),
# used with CreateSession's sessions through the others; a session from one node opens on another (STS's keys).
dirconf='Location={Type=AvailabilityZone,Name=local-az1},Bucket={DataRedundancy=SingleAvailabilityZone,Type=Directory}'
# Object calls through `localhost`: the AWS CRT puts a directory bucket only in its CreateSession's host name.
onl() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "http://localhost:$((BASE + 10 + n))" "$@"; }
for d in a b c; do on 1 s3api create-bucket --bucket "$d--local-az1--x-s3" --create-bucket-configuration "$dirconf" > /dev/null 2>&1; done
for n in 2 3; do
    check "list-directory-buckets through node $n, merged across shards" "$(on "$n" s3api list-directory-buckets --query 'Buckets[].Name' --output text 2>&1)" "a--local-az1--x-s3	b--local-az1--x-s3	c--local-az1--x-s3"
done
check "and not in list-buckets" "$(on 2 s3api list-buckets --query "length(Buckets[?ends_with(Name, '--x-s3')])" 2>&1)" 0
printf 'in a directory' > dir.txt
on 2 s3api put-object --bucket b--local-az1--x-s3 --key k/one --body dir.txt > /dev/null 2>&1 && pass "a PUT with a session, through node 2" || fail "a PUT with a session, through node 2"
check "read through node 3" "$(onl 3 s3 cp s3://b--local-az1--x-s3/k/one - 2>&1)" "in a directory"
read -r xk xs xt <<< "$(on 1 s3api create-session --bucket b--local-az1--x-s3 --session-mode ReadOnly --query 'Credentials.[AccessKeyId,SecretAccessKey,SessionToken]' --output text 2>&1)"
express() { python3 -I "$OLDPWD/tools/s3_raw.py" express "http://127.0.0.1:$((BASE + 10 + $1))" "${@:2}"; }
check "a session from node 1 reads through node 3" "$(express 3 "$xk" "$xs" "$xt" GET /b--local-az1--x-s3/k/one)" "200 in a directory"
check "but does not write through node 2" "$(express 2 "$xk" "$xs" "$xt" PUT /b--local-az1--x-s3/k/two | cut -d' ' -f1)" 403
check "nor reaches S3 Control through node 1" "$(express 1 "$xk" "$xs" "$xt" GET /v20180820/accesspoint x-amz-account-id:000000000000 | cut -d' ' -f1)" 403
check "nor lists buckets through node 2" "$(express 2 "$xk" "$xs" "$xt" GET / | cut -d' ' -f1)" 403
check "the storage class through node 2" "$(on 2 s3api list-objects-v2 --bucket b--local-az1--x-s3 --query 'Contents[0].StorageClass' --output text 2>&1)" EXPRESS_ONEZONE
on 1 s3api put-object --bucket b--local-az1--x-s3 --key k/two --body dir.txt > /dev/null 2>&1
on 2 s3api put-object --bucket b--local-az1--x-s3 --key k/three --body dir.txt > /dev/null 2>&1
check "rename-object through node 2" "$(on 2 s3api rename-object --bucket b--local-az1--x-s3 --key k/four --rename-source /k/three > /dev/null 2>&1; echo $?)" 0
check "the renamed object through node 1" "$(onl 1 s3 cp s3://b--local-az1--x-s3/k/four - 2>&1)" "in a directory"
on 3 s3api delete-object --bucket b--local-az1--x-s3 --key k/four > /dev/null 2>&1
check "delete-objects through node 3" "$(on 3 s3api delete-objects --bucket b--local-az1--x-s3 --delete 'Objects=[{Key=k/one},{Key=k/two}]' --query 'length(Deleted)' 2>&1)" 2
# A directory bucket's access point (ADR-0082 §5): claimed by name, made through one node, used through the others.
ctl 1 create-access-point --name dir-door--local-az1--xa-s3 --bucket b--local-az1--x-s3 --scope 'Prefixes=[pub/]' > /dev/null 2>&1 && pass "a directory access point through node 1" || fail "a directory access point through node 1"
ctl 2 create-access-point --name dir-gate--local-az1--xa-s3 --bucket c--local-az1--x-s3 > /dev/null 2>&1 && pass "another, on c (shard $(shardOf c--local-az1--x-s3); b's is $(shardOf b--local-az1--x-s3))" || fail "another, on c"
check "listed through node 3, merged" "$(ctl 3 list-access-points-for-directory-buckets --query 'AccessPointList[].Name' --output text 2>&1)" "dir-door--local-az1--xa-s3	dir-gate--local-az1--xa-s3"
check "one page of one, then the next" "$(t=$(ctl 3 list-access-points-for-directory-buckets --max-results 1 --query NextToken --output text 2>&1); ctl 1 list-access-points-for-directory-buckets --max-results 1 --next-token "$t" --query 'AccessPointList[].Name' --output text 2>&1)" "dir-gate--local-az1--xa-s3"
check "its scope through node 2" "$(ctl 2 get-access-point-scope --name dir-door--local-az1--xa-s3 --query 'Scope.Prefixes[0]' --output text 2>&1)" "pub/"
on 2 s3api put-object --bucket dir-door--local-az1--xa-s3 --key pub/x --body dir.txt > /dev/null 2>&1 && pass "a PUT through it, node 2" || fail "a PUT through it, node 2"
check "read through it, node 3" "$(on 3 s3api get-object --bucket dir-door--local-az1--xa-s3 --key pub/x dir.out > /dev/null 2>&1; cat dir.out)" "in a directory"
check "outside its scope, node 1" "$(on 1 s3api get-object --bucket dir-door--local-az1--xa-s3 --key k/one dir.out 2>&1 | grep -o AccessDenied | head -1)" AccessDenied
on 1 s3api delete-object --bucket b--local-az1--x-s3 --key pub/x > /dev/null 2>&1
ctl 3 delete-access-point --name dir-door--local-az1--xa-s3 > /dev/null 2>&1 && pass "deleted through node 3" || fail "deleted through node 3"
ctl 1 create-access-point --name dir-door--local-az1--xa-s3 --bucket c--local-az1--x-s3 > /dev/null 2>&1 && pass "its name free again" || fail "its name free again"
for n in dir-door dir-gate; do ctl 2 delete-access-point --name "$n--local-az1--xa-s3" > /dev/null 2>&1; done
onl 3 s3 rm --recursive s3://b--local-az1--x-s3/ > /dev/null 2>&1 # the CRT's deletes, by host name too
for d in a b c; do on 3 s3api delete-bucket --bucket "$d--local-az1--x-s3" > /dev/null 2>&1; done
check "deleted through node 3" "$(on 1 s3api list-directory-buckets --query 'length(Buckets)' 2>&1)" 0

# S3 Tables on a cluster (ADR-0083 §7): a table bucket's calls on its hidden bucket's shard, through every node.
for t in tables-a tables-b; do on 1 s3tables create-table-bucket --name "$t" > /dev/null 2>&1; done
pass "two table buckets, on shards $(shardOf tables-a--table-s3) and $(shardOf tables-b--table-s3)"
check "list-table-buckets through node 2, merged" "$(on 2 s3tables list-table-buckets --query 'tableBuckets[].name' --output text 2>&1)" "tables-a	tables-b"
check "one page, then the next" "$(t=$(on 3 s3tables list-table-buckets --max-buckets 1 --query continuationToken --output text 2>&1); on 1 s3tables list-table-buckets --max-buckets 1 --continuation-token "$t" --query 'tableBuckets[].name' --output text 2>&1)" "tables-b"
tba=arn:aws:s3tables:us-east-1:000000000000:bucket/tables-b
on 3 s3tables create-namespace --table-bucket-arn "$tba" --namespace sales > /dev/null 2>&1
on 2 s3tables create-table --table-bucket-arn "$tba" --namespace sales --name orders --format ICEBERG > /dev/null 2>&1
read -r cwh ctok <<< "$(on 1 s3tables get-table --table-bucket-arn "$tba" --namespace sales --name orders --query '[warehouseLocation,versionToken]' --output text 2>&1)"
cwb=${cwh#s3://}; cwb=${cwb%%/*}; cpre=${cwh#s3://*/}
on 3 s3api put-object --bucket "$cwb" --key "$cpre/metadata/00001-a.metadata.json" --body dir.txt > /dev/null 2>&1
check "update-table-metadata-location through node 2" "$(on 2 s3tables update-table-metadata-location --table-bucket-arn "$tba" --namespace sales --name orders --version-token "$ctok" --metadata-location "$cwh/metadata/00001-a.metadata.json" --query metadataLocation --output text 2>&1)" "$cwh/metadata/00001-a.metadata.json"
check "a stale token through node 3" "$(on 3 s3tables update-table-metadata-location --table-bucket-arn "$tba" --namespace sales --name orders --version-token "$ctok" --metadata-location "$cwh/metadata/00002-b.metadata.json" 2>&1 | grep -o ConflictException | head -1)" ConflictException
# GetTable by the table's ARN, routed by it (M9's exit review, B8); a rename onto a table there refused on the shard.
ctarn=$(on 1 s3tables get-table --table-bucket-arn "$tba" --namespace sales --name orders --query tableARN --output text 2>&1)
check "get-table by its ARN through node 3" "$(on 3 s3tables get-table --table-arn "$ctarn" --query name --output text 2>&1)" orders
on 2 s3tables create-table --table-bucket-arn "$tba" --namespace sales --name other --format ICEBERG > /dev/null 2>&1
check "a rename onto a table there" "$(on 3 s3tables rename-table --table-bucket-arn "$tba" --namespace sales --name other --new-name orders 2>&1 | grep -o ConflictException | head -1)" ConflictException
# A table bucket's policy put through one node decides a call through another, on the bucket's shard (ADR-0084).
on 1 s3tables put-table-bucket-policy --table-bucket-arn "$tba" --resource-policy "{\"Statement\":{\"Effect\":\"Deny\",\"Principal\":\"*\",\"Action\":\"s3tables:DeleteTable\",\"Resource\":\"$tba/table/*\"}}" > /dev/null 2>&1
check "a table bucket's policy through node 1, its Deny through node 2" "$(on 2 s3tables delete-table --table-bucket-arn "$tba" --namespace sales --name other 2>&1 | grep -o ForbiddenException | head -1)" ForbiddenException
on 3 s3tables delete-table-bucket-policy --table-bucket-arn "$tba" > /dev/null 2>&1
on 1 s3tables delete-table --table-bucket-arn "$tba" --namespace sales --name other > /dev/null 2>&1
on 1 s3tables delete-table --table-bucket-arn "$tba" --namespace sales --name orders > /dev/null 2>&1
check "its files gone with it" "$(on 2 s3api list-objects-v2 --bucket "$cwb" --prefix "$cpre/" --query 'length(Contents || `[]`)' 2>&1)" 0
on 2 s3tables delete-namespace --table-bucket-arn "$tba" --namespace sales > /dev/null 2>&1
# PyIceberg through node 2, its catalog and its files on the table bucket's shard.
if [ -n "${ICEBERG_PYTHON:-}" ]; then
    if "$ICEBERG_PYTHON" "$OLDPWD/tools/iceberg_check.py" "http://127.0.0.1:$((BASE + 12))" > iceberg.out 2>&1; then
        pass "PyIceberg through node 2: $(grep -c '^ok' iceberg.out) checks"
    else
        fail "PyIceberg through node 2"; cat iceberg.out
    fi
    # Table maintenance (ADR-0086 §5): each table's jobs asked for by its shard's leader, through its front.
    if "$ICEBERG_PYTHON" "$OLDPWD/tools/maintenance_check.py" "http://127.0.0.1:$((BASE + 12))" 24 > maintenance.out 2>&1; then
        pass "table maintenance through node 2: $(grep -c '^ok' maintenance.out) checks"
    else
        fail "table maintenance through node 2"; cat maintenance.out
    fi
    # Compaction (ADR-0098 §4): asked for by each table's shard leader, as the other jobs are.
    if "$ICEBERG_PYTHON" "$OLDPWD/tools/compaction_check.py" "http://127.0.0.1:$((BASE + 13))" 24 > compaction.out 2>&1; then
        pass "compaction through node 3: $(grep -c '^ok' compaction.out) checks"
    else
        fail "compaction through node 3"; cat compaction.out
    fi
fi
for t in tables-a tables-b; do on 3 s3tables delete-table-bucket --table-bucket-arn "arn:aws:s3tables:us-east-1:000000000000:bucket/$t" > /dev/null 2>&1; done
check "deleted through node 3" "$(on 1 s3tables list-table-buckets --query 'length(tableBuckets)' 2>&1)" 0

# Users on a cluster (ADR-0088 §5): each shard decides a user's request as `serve` does, through any node.
reader() { AWS_ACCESS_KEY_ID=AKIACLUSTERREADER001 AWS_SECRET_ACCESS_KEY=reader/secret/0123456789abcdefgh on "$@"; }
analyst() { AWS_ACCESS_KEY_ID=AKIACLUSTERANALYST01 AWS_SECRET_ACCESS_KEY=analyst/secret/0123456789abcdefg on "$@"; }
denied() { "$@" 2>&1 | grep -o 'AccessDenied\|ForbiddenException' | head -1; }
on 1 s3api create-bucket --bucket team-c > /dev/null 2>&1
on 1 s3api create-bucket --bucket other-c > /dev/null 2>&1
on 2 s3api put-object --bucket team-c --key a.txt --body one.txt > /dev/null 2>&1
on 2 s3api put-object --bucket other-c --key a.txt --body one.txt > /dev/null 2>&1
reader 2 s3api get-object --bucket team-c --key a.txt users.out > /dev/null 2>&1 && pass "a user reads through node 2" || fail "a user reads through node 2"
check "not writes, through node 3" "$(denied reader 3 s3api put-object --bucket team-c --key b.txt --body one.txt)" AccessDenied
check "nor another bucket, through node 1" "$(denied reader 1 s3api get-object --bucket other-c --key a.txt users.out)" AccessDenied
check "nor every bucket, merged on the front" "$(denied reader 1 s3api list-buckets)" AccessDenied
lakec=$(on 1 s3tables create-table-bucket --name lake-c --query arn --output text 2>&1)
on 2 s3tables create-namespace --table-bucket-arn "$lakec" --namespace ns > /dev/null 2>&1
on 3 s3tables create-table --table-bucket-arn "$lakec" --namespace ns --name t --format ICEBERG > /dev/null 2>&1
check "a user reads a table through node 3" "$(analyst 3 s3tables get-table --table-bucket-arn "$lakec" --namespace ns --name t --query name --output text 2>&1)" t
check "and drops none, through node 2" "$(denied analyst 2 s3tables delete-table --table-bucket-arn "$lakec" --namespace ns --name t)" ForbiddenException
on 1 s3tables delete-table --table-bucket-arn "$lakec" --namespace ns --name t > /dev/null 2>&1
on 1 s3tables delete-namespace --table-bucket-arn "$lakec" --namespace ns > /dev/null 2>&1
for attempt in 1 2 3; do on 1 s3tables delete-table-bucket --table-bucket-arn "$lakec" > /dev/null 2>&1 && break; pause 0.5; done
# Each node reloads its files (ADR-0092 §1): a key and a user removed are refused through every node, no restart.
temp() { AWS_ACCESS_KEY_ID=AKIACLUSTERTEMPKEY01 AWS_SECRET_ACCESS_KEY=temp/secret/0123456789abcdefghij on "$@"; }
errcodeof() { "$@" 2>&1 | sed -n 's/.*error occurred (\([A-Za-z0-9]*\)).*/\1/p' | head -1; }
temp 3 s3api list-buckets > /dev/null 2>&1 && pass "a second account key, through node 3" || fail "a second account key, through node 3"
sed -i.bak '/^AKIACLUSTERTEMPKEY01 /d' credentials
sed -i.bak 's/^account \(.*\),AKIACLUSTERTEMPKEY01$/account \1/; /^reader:/d' users
sleep 5
for n in 1 2 3; do
    check "a key removed is refused through node $n, without a restart" "$(errcodeof temp "$n" s3api list-buckets)" InvalidAccessKeyId
done
check "and a user removed, through node 2" "$(errcodeof reader 2 s3api get-object --bucket team-c --key a.txt users.out)" InvalidAccessKeyId
check "the account's key still, through node 1" "$(on 1 s3api head-bucket --bucket team-c > /dev/null 2>&1 && echo ok)" ok
grep -q "credentials reloaded" log1 && pass "node 1 logs its reload" || fail "node 1 logs its reload"

# The long tail on a cluster (ADR-0090 §7): each item through other nodes.
on 1 s3api create-bucket --bucket tail-c > /dev/null 2>&1
on 2 s3api put-object --bucket tail-c --key ia --body one.txt --storage-class STANDARD_IA > /dev/null 2>&1
check "a storage class through node 2, seen through node 3" "$(on 3 s3api head-object --bucket tail-c --key ia --query StorageClass --output text 2>&1)" STANDARD_IA
check "and listed through node 1" "$(on 1 s3api list-objects-v2 --bucket tail-c --query 'Contents[0].StorageClass' --output text 2>&1)" STANDARD_IA
on 3 s3api put-object --bucket tail-c --key g --body one.txt --storage-class GLACIER > /dev/null 2>&1
check "an archive class taken through node 3, its read refused through node 1" "$(code 1 s3api get-object --bucket tail-c --key g g.out)" InvalidObjectState
# A restore on a cluster (ADR-0102 §7): asked through node 2, its state through the shard's log, read through node 1
# once ready (an hour is a second: Bulk's 8 hours on GLACIER take 8 s, long enough that a second ask under a loaded
# machine's slow clients still finds it in progress, where Standard's 4 s was not).
on 2 s3api restore-object --bucket tail-c --key g --restore-request '{"Days":1,"GlacierJobParameters":{"Tier":"Bulk"}}' > /dev/null 2>&1
check "restoring, seen through node 3" "$(on 3 s3api head-object --bucket tail-c --key g --query Restore --output text 2>&1)" 'ongoing-request="true"'
check "a second restore through node 1" "$(code 1 s3api restore-object --bucket tail-c --key g --restore-request '{"Days":1,"GlacierJobParameters":{"Tier":"Bulk"}}')" RestoreAlreadyInProgress
pause 9
check "restored: read through node 1" "$(on 1 s3 cp s3://tail-c/g - 2>&1)" "$(cat one.txt)"
on 1 s3api put-bucket-lifecycle-configuration --bucket tail-c --lifecycle-configuration '{"Rules":[{"ID":"tiers","Status":"Enabled","Filter":{},"Transitions":[{"Days":30,"StorageClass":"STANDARD_IA"}]}]}' > /dev/null 2>&1
check "lifecycle transitions through node 1, read through node 2" "$(on 2 s3api get-bucket-lifecycle-configuration --bucket tail-c --query 'Rules[0].Transitions[0].StorageClass' --output text 2>&1)" STANDARD_IA
tu1=$(on 3 s3api create-multipart-upload --bucket tail-c --key logs/a --query UploadId --output text 2>&1)
tu2=$(on 1 s3api create-multipart-upload --bucket tail-c --key top --query UploadId --output text 2>&1)
check "uploads rolled up by a delimiter, through node 2" "$(on 2 s3api list-multipart-uploads --bucket tail-c --delimiter / --query '[CommonPrefixes[0].Prefix,Uploads[0].Key]' --output text 2>&1)" "logs/	top"
on 1 s3api abort-multipart-upload --bucket tail-c --key logs/a --upload-id "$tu1" > /dev/null 2>&1
on 2 s3api abort-multipart-upload --bucket tail-c --key top --upload-id "$tu2" > /dev/null 2>&1
printf 'abc' > sha1.txt
on 3 s3api put-object --bucket tail-c --key sha1 --body sha1.txt --checksum-algorithm SHA1 > /dev/null 2>&1
check "a SHA-1 checksum through node 3, returned through node 1" "$(on 1 s3api head-object --bucket tail-c --key sha1 --checksum-mode ENABLED --query ChecksumSHA1 --output text 2>&1)" "qZk+NkcGgWq6PiVxeFDCbJzQ2J0="
on 1 s3api delete-bucket-lifecycle --bucket tail-c > /dev/null 2>&1
for k in ia sha1; do on 2 s3api delete-object --bucket tail-c --key "$k" > /dev/null 2>&1; done
on 3 s3api delete-bucket --bucket tail-c > /dev/null 2>&1
# Configurations decided at delivery on a cluster (ADR-0094 §4): the writer's replication and logs go while its policy
# allows them; narrowed in every node's users file, the destination's shard refuses the next ones.
writer() { AWS_ACCESS_KEY_ID=AKIACLUSTERWRITER001 AWS_SECRET_ACCESS_KEY=writer/secret/0123456789abcdefgh on "$@"; }
for b in wsrc-c wdst-c; do on 1 s3api create-bucket --bucket $b > /dev/null 2>&1; on 2 s3api put-bucket-versioning --bucket $b --versioning-configuration Status=Enabled > /dev/null 2>&1; done
writer 3 s3api put-bucket-replication --bucket wsrc-c --replication-configuration '{"Role":"arn:aws:iam::000000000000:role/r","Rules":[{"ID":"w","Status":"Enabled","Priority":1,"Filter":{},"DeleteMarkerReplication":{"Status":"Disabled"},"Destination":{"Bucket":"arn:aws:s3:::wdst-c"}}]}' > /dev/null 2>&1 && pass "a user's replication through node 3 (wdst-c on shard $(shardOf wdst-c), wsrc-c on $(shardOf wsrc-c))" || fail "a user's replication through node 3"
writer 1 s3api put-object --bucket wsrc-c --key one.txt --body one.txt > /dev/null 2>&1
wstat() { on "$1" s3api head-object --bucket wsrc-c --key "$2" --query ReplicationStatus --output text 2>/dev/null; }
for i in $(seq 1 60); do [ "$(wstat 2 one.txt)" = COMPLETED ] && break; pause 0.25; done
check "replicated while its policy allows it" "$(wstat 2 one.txt)" COMPLETED
sed -i.bak 's#"arn:aws:s3:::wsrc-c","arn:aws:s3:::wsrc-c/\*","arn:aws:s3:::wdst-c","arn:aws:s3:::wdst-c/\*"#"arn:aws:s3:::wsrc-c","arn:aws:s3:::wsrc-c/*"#' users
sleep 5
writer 2 s3api put-object --bucket wsrc-c --key two.txt --body one.txt > /dev/null 2>&1
for i in $(seq 1 80); do [ "$(wstat 3 two.txt)" = FAILED ] && break; pause 0.25; done
check "narrowed, the next replica is refused by the destination's shard (FAILED)" "$(wstat 1 two.txt)" FAILED
check "and nothing of it there" "$(code 2 s3api head-object --bucket wdst-c --key two.txt)" 404
# SSE on a cluster (ADR-0092 §2): SSE-S3 and SSE-KMS with an encryption context, put through one node, read through
# the others; a bucket's default encryption.
on 1 s3api create-bucket --bucket sse-c > /dev/null 2>&1
printf 'sealed on a cluster' > sse.txt
check "SSE-S3 through node 1" "$(on 1 s3api put-object --bucket sse-c --key s3 --body sse.txt --server-side-encryption AES256 --query ServerSideEncryption --output text 2>&1)" AES256
check "read through node 2" "$(on 2 s3 cp s3://sse-c/s3 - 2>&1)" "sealed on a cluster"
ctx=$(printf '{"team":"blue"}' | base64)
check "SSE-KMS with a context through node 2" "$(on 2 s3api put-object --bucket sse-c --key kms --body sse.txt --server-side-encryption aws:kms --ssekms-key-id orders --ssekms-encryption-context "$ctx" --query '[SSEKMSKeyId,SSEKMSEncryptionContext]' --output text 2>&1 | tr '\t' ' ')" "orders $ctx"
check "read through node 3" "$(on 3 s3 cp s3://sse-c/kms - 2>&1)" "sealed on a cluster"
check "its key named through node 1" "$(on 1 s3api head-object --bucket sse-c --key kms --query SSEKMSKeyId --output text 2>&1)" orders
on 3 s3api put-bucket-encryption --bucket sse-c --server-side-encryption-configuration '{"Rules":[{"ApplyServerSideEncryptionByDefault":{"SSEAlgorithm":"aws:kms"}}]}' > /dev/null 2>&1
check "a bucket's default SSE-KMS, through node 1" "$(on 1 s3api put-object --bucket sse-c --key dflt --body sse.txt --query '[ServerSideEncryption,SSEKMSKeyId]' --output text 2>&1 | tr '\t' ' ')" "aws:kms app-default"
for k in s3 kms dflt; do on 2 s3api delete-object --bucket sse-c --key "$k" > /dev/null 2>&1; done
on 1 s3api delete-bucket-encryption --bucket sse-c > /dev/null 2>&1
on 3 s3api delete-bucket --bucket sse-c > /dev/null 2>&1
# Lifecycle runs on each shard's leader (the M12 exit review's A3): a rule dated in the past expires one object and
# moves another, seen through other nodes.
on 1 s3api create-bucket --bucket life-c > /dev/null 2>&1
on 2 s3api put-object --bucket life-c --key exp/a --body one.txt > /dev/null 2>&1
on 3 s3api put-object --bucket life-c --key mv/b --body one.txt > /dev/null 2>&1
on 1 s3api put-bucket-lifecycle-configuration --bucket life-c --lifecycle-configuration '{"Rules":[{"ID":"e","Status":"Enabled","Filter":{"Prefix":"exp/"},"Expiration":{"Date":"2020-01-01T00:00:00Z"}},{"ID":"t","Status":"Enabled","Filter":{"And":{"Prefix":"mv/","ObjectSizeGreaterThan":0}},"Transitions":[{"Date":"2020-01-01T00:00:00Z","StorageClass":"STANDARD_IA"}]}]}' > /dev/null 2>&1
for i in $(seq 1 30); do
    [ "$(on 2 s3api head-object --bucket life-c --key mv/b --query StorageClass --output text 2>&1)" = STANDARD_IA ] && break
    sleep 1
done
check "a transition applied on a cluster, seen through node 2" "$(on 2 s3api head-object --bucket life-c --key mv/b --query StorageClass --output text 2>&1)" STANDARD_IA
check "and an expiration, seen through node 3" "$(code 3 s3api head-object --bucket life-c --key exp/a)" 404
on 1 s3api delete-bucket-lifecycle --bucket life-c > /dev/null 2>&1
on 2 s3api delete-object --bucket life-c --key mv/b > /dev/null 2>&1
on 3 s3api delete-bucket --bucket life-c > /dev/null 2>&1

# Event notifications on a cluster (ADR-0078 §4): the shard's leader delivers, and a new one goes on.
keys() { python3 -c 'import json,sys
print(" ".join(json.loads(l)["Records"][0]["s3"]["object"]["key"] for l in open(sys.argv[1]) if l.strip()))' hook.out; }
on 1 s3api create-bucket --bucket events > /dev/null 2>&1
on 2 s3api put-bucket-notification-configuration --bucket events --notification-configuration '{"QueueConfigurations":[{"Id":"all","QueueArn":"arn:cosmostore:sqs::hook:webhook","Events":["s3:ObjectCreated:*"]}]}' > /dev/null 2>&1 && pass "a notification rule through node 2" || fail "a notification rule through node 2"
for n in 1 2 3; do on "$n" s3api put-object --bucket events --key "e$n" --body one.txt > /dev/null 2>&1; done
for i in $(seq 1 50); do [ "$(keys)" = "e1 e2 e3" ] && break; pause 0.2; done
check "three writes through three nodes, delivered in order" "$(keys)" "e1 e2 e3"
eventsShard=$(python3 -c 'import hashlib; d=hashlib.sha256(bytes.fromhex("00c1a55e5e0c1a55")+b"events").digest(); print(int.from_bytes(d[:8],"big") % 8)')
eventsLeader=$(status 1 | awk -v s="$eventsShard" '$1 == s { print $4 }')
kill -9 "${PIDS[$eventsLeader]}" 2>/dev/null
wait "${PIDS[$eventsLeader]}" 2>/dev/null
PIDS[$eventsLeader]=""
survivor=$(( eventsLeader % 3 + 1 ))
for i in $(seq 1 25); do on "$survivor" s3api put-object --bucket events --key e4 --body one.txt > /dev/null 2>&1 && break; pause 0.4; done
for i in $(seq 1 100); do keys | grep -q "e4$" && break; pause 0.2; done
check "its leader (node $eventsLeader) killed: the next leader delivers" "$(keys | tr ' ' '\n' | tail -1)" e4
check "and nothing delivered before is lost" "$(keys | tr ' ' '\n' | sort -u | tr '\n' ' ')" "e1 e2 e3 e4 "

# Key rotation on a cluster (ADR-0100 §4): a key put first; each shard's leader re-wraps what the old one sealed,
# through its log; a node takes the old key's removal once every shard's leader counts none under it, and refuses the
# key in use.
# Every node answers for a removal to be taken (the M17 exit review): the one killed above comes back first.
start "$eventsLeader"
for i in $(seq 1 60); do "$BIN" cluster-status --cluster-file cluster.conf --node "$eventsLeader" > /dev/null 2>&1 && break; pause 0.5; done
pause 12 # a cycle of every node's re-wrap gate (10 s)
on "$survivor" s3api create-bucket --bucket rotate > /dev/null 2>&1
printf 'rotated on a cluster' > rotate.txt
check "an SSE-S3 object before the rotation" "$(on "$survivor" s3api put-object --bucket rotate --key a --body rotate.txt --server-side-encryption AES256 --query ServerSideEncryption --output text 2>&1)" AES256
cp sse.keys sse.keys.kept
# Each key file written whole and moved into place: a node that read one half-written would see two changes, and say
# each (a flake CI found on a88348c).
{ printf 'sse2 %s\n' "$(head -c 32 /dev/urandom | base64)"; cat sse.keys.kept; } > sse.keys.next && mv sse.keys.next sse.keys
pause 4
running() { for n in 1 2 3; do [ -n "${PIDS[$n]}" ] && grep -c "$1" "log$n"; done | sort -u; }
check "a key put first: the running nodes take it" "$(running "SSE key file reloaded: 2 keys")" 1
# What every shard's leader counts under sse1, from every node's status (each lists the shards it leads), or "unknown"
# until every shard has a leader that reported (one not caught up reports none, which must not read as 0).
underOld() { for n in 1 2 3; do "$BIN" cluster-status --cluster-file cluster.conf --node "$n" 2>/dev/null; done | awk -v shards=8 '$2 == "sealed-led" { led[$3] = 1 } $2 == "sealed" && $4 == "v1.s3.sse1." { n += $5 } END { c = 0; for (s in led) c++; if (c < shards) print "unknown"; else print n + 0 }'; }
for i in $(seq 1 60); do [ "$(underOld)" = 0 ] && break; pause 0.5; done
check "the leaders re-wrapped what the old key sealed" "$(underOld)" 0
check "the object reads after" "$(on "$survivor" s3 cp s3://rotate/a - 2>&1)" "rotated on a cluster"
grep '^sse2 ' sse.keys > sse.keys.next && mv sse.keys.next sse.keys
# A removal whose counts are not known yet waits, and is tried again each cycle (a slow runner's leaders after the
# restart): up to a minute.
for i in $(seq 1 60); do [ "$(running "SSE key file reloaded: 1 keys")" = 1 ] && break; pause 1; done
check "the old key removed: the running nodes take it" "$(running "SSE key file reloaded: 1 keys")" 1
for n in 1 2 3; do
    [ -n "${PIDS[$n]}" ] || continue
    check "the object reads through node $n, the old key gone" "$(on "$n" s3 cp s3://rotate/a - 2>&1)" "rotated on a cluster"
done
cp sse.keys sse.keys.sse2
printf 'sse3 %s\n' "$(head -c 32 /dev/urandom | base64)" > sse.keys.next && mv sse.keys.next sse.keys
pause 4
# Not taken: every node has sse2 first, so it waits (and, were it not, versions are sealed under it: refused).
check "the key in use removed: the running nodes do not take it" "$(running "SSE key file reload waits: .*node has the key first\|SSE key file reload waits: [0-9]* versions.*(sse2)")" 1
cp sse.keys.sse2 sse.keys
# A KMS key's removal retires it first (ADR-0106 §1.1): every node seals nothing new under it, while what it sealed
# still reads; the removal is taken once nothing is under it, and then the key is not known.
kmscode() { on "$@" 2>&1 | sed -n 's/.*error occurred (\([A-Za-z0-9.]*\)).*/\1/p' | head -1; }
on "$survivor" s3api create-bucket --bucket retire > /dev/null 2>&1
check "an SSE-KMS object under orders" "$(on "$survivor" s3api put-object --bucket retire --key a --body rotate.txt --server-side-encryption aws:kms --ssekms-key-id orders --query SSEKMSKeyId --output text 2>&1)" orders
cp kms.keys kms.keys.kept
grep '^app-default ' kms.keys.kept > kms.keys.next && mv kms.keys.next kms.keys
for i in $(seq 1 30); do [ "$(running "KMS key file reload: orders retiring")" = 1 ] && break; pause 0.5; done
check "orders removed from the file: the running nodes retire it" "$(running "KMS key file reload: orders retiring")" 1
for n in 1 2 3; do
    [ -n "${PIDS[$n]}" ] || continue
    check "a new seal under it refused through node $n" "$(kmscode "$n" s3api put-object --bucket retire --key b --body rotate.txt --server-side-encryption aws:kms --ssekms-key-id orders)" KMS.KMSInvalidStateException
    check "its status says it retires, node $n" "$("$BIN" cluster-status --cluster-file cluster.conf --node "$n" 2>/dev/null | grep '^# keys kms ' | grep -c 'orders:[0-9]*:retiring')" 1
done
check "what it sealed still reads" "$(on "$survivor" s3 cp s3://retire/a - 2>&1)" "rotated on a cluster"
pause 6
check "and the removal waits for it" "$(running "KMS key file reloaded: 1 keys")" 0
on "$survivor" s3api copy-object --bucket retire --key a --copy-source retire/a --server-side-encryption aws:kms --ssekms-key-id app-default > /dev/null 2>&1
for i in $(seq 1 60); do [ "$(running "KMS key file reloaded: 1 keys")" = 1 ] && break; pause 1; done
check "re-sealed under another key: the running nodes take the removal" "$(running "KMS key file reloaded: 1 keys")" 1
check "the object reads after" "$(on "$survivor" s3 cp s3://retire/a - 2>&1)" "rotated on a cluster"
check "and orders is not known any more" "$(kmscode "$survivor" s3api put-object --bucket retire --key b --body rotate.txt --server-side-encryption aws:kms --ssekms-key-id orders)" InvalidArgument

# The IAM API on a cluster (ADR-0104 §3, §4): a user made through node 1, its records in their shard; every node takes
# them within its 2 s reload, from its own replica or a peer's.
check "iam create-user through node 1" "$(on 1 iam create-user --user-name ops --query User.UserName --output text 2>&1)" ops
opskey=$(on 1 iam create-access-key --user-name ops --query 'AccessKey.[AccessKeyId,SecretAccessKey]' --output text 2>&1)
on 1 iam put-user-policy --user-name ops --policy-name lists --policy-document '{"Version":"2012-10-17","Statement":{"Effect":"Allow","Action":"s3:ListAllMyBuckets","Resource":"*"}}' > /dev/null 2>&1
check "the user listed through node 2" "$(on 2 iam list-users --query 'Users[?UserName==`ops`].UserName' --output text 2>&1)" ops
ops() { AWS_ACCESS_KEY_ID="$(echo "$opskey" | cut -f1)" AWS_SECRET_ACCESS_KEY="$(echo "$opskey" | cut -f2)" on "$@"; }
for n in 1 2 3; do
    [ -n "${PIDS[$n]}" ] || continue
    for i in $(seq 1 30); do [ "$(ops "$n" s3api list-buckets --query 'length(Buckets) > `0`' --output text 2>&1)" = True ] && break; pause 0.5; done
    check "its key works through node $n" "$(ops "$n" s3api list-buckets --query 'length(Buckets) > `0`' --output text 2>&1)" True
done
check "and no more than its policy" "$(code 2 s3api list-objects-v2 --bucket alpha --max-keys 1 >/dev/null; AWS_ACCESS_KEY_ID="$(echo "$opskey" | cut -f1)" AWS_SECRET_ACCESS_KEY="$(echo "$opskey" | cut -f2)" code 3 s3api list-objects-v2 --bucket alpha)" AccessDenied
on 1 iam delete-access-key --user-name ops --access-key-id "$(echo "$opskey" | cut -f1)" > /dev/null 2>&1
on 1 iam delete-user-policy --user-name ops --policy-name lists > /dev/null 2>&1
check "the user deleted through node 3" "$(code 3 iam delete-user --user-name ops)" ""
for i in $(seq 1 30); do [ "$(ops 2 s3api list-buckets 2>&1 | grep -c InvalidAccessKeyId)" = 1 ] && break; pause 0.5; done
check "its key refused through node 2 after" "$(ops 2 s3api list-buckets 2>&1 | sed -n 's/.*error occurred (\([A-Za-z0-9]*\)).*/\1/p')" InvalidAccessKeyId
# The records' peer endpoint, which a node without a replica of their shard asks (ADR-0104 §4): every node here holds
# one, so it is asked directly. Signed as nodes sign their asks, it answers `<generation>` and the record; unsigned,
# or under another secret, it refuses (the M19 exit review: nodes' own asks were refused).
check "/cluster/iam answers a node's signed ask" "$(python3 -I "$OLDPWD/tools/peer_get.py" cluster.conf cluster.key $((BASE + 2)) /cluster/iam | sed 's/^200 [0-9][0-9]*$/200 generation/')" "200 generation"
check "and refuses an unsigned one" "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$((BASE + 2))/cluster/iam")" 403
head -c 32 /dev/urandom | base64 > other.key
check "and one under another secret" "$(python3 -I "$OLDPWD/tools/peer_get.py" cluster.conf other.key $((BASE + 2)) /cluster/iam | cut -d' ' -f1)" 403

head -c $((100 << 20)) /dev/urandom > kept100.bin
on 1 s3 cp kept100.bin s3://alpha/kept100 > /dev/null 2>&1
# A long copy's answer kept alive by the client's node's front (ADR-0148 §3): a 200, the XML declaration, spaces,
# then its result, or an <Error> when it fails at its commit.
# - Node 3 runs with --copy-keepalive-ms 50, so copies through nodes 1 and 2 answer with every header.
# - Last in the smoke: its copy that fails at its commit leaves orphan extents until the sweep, which the extent
#   counts above would see.
# Tried again on ServiceUnavailable, as a client does: on a busy machine a shard's leader may change mid-copy.
copyraw() { local r=""; for t in 1 2 3; do r=$(python3 -I "$OLDPWD/tools/s3_raw.py" copy-raw "$@"); case "$r" in *ServiceUnavailable*|503*) pause 2 ;; *) break ;; esac; done; echo "$r"; }
check "a long copy between two shards answered 200, kept alive, then its result" "$(copyraw "http://127.0.0.1:$((BASE + 13))" beta kept alpha/kept100 | awk '{ print $1, $2, ($3 > 0) ? "spaces" : "none", $4 }')" "200 chunked spaces CopyObjectResult"
check "a failure at its commit: an <Error> in its body" "$(copyraw "http://127.0.0.1:$((BASE + 13))" beta kept alpha/kept100 'if-none-match:*' | awk '{ print $1, $4 }')" "200 Error:PreconditionFailed"
# Its head (ADR-0157 §1): the plan's, decided by the destination's shard before the copy, with the early 200: the new
# version's id (the one its commit writes), the source's version, the encryption; an <Error> after it names a request.
copyhead() { local r=""; for t in 1 2 3; do r=$(python3 -I "$OLDPWD/tools/s3_raw.py" copy-head "$@"); case "$r" in *ServiceUnavailable*|503*) pause 2 ;; *) break ;; esac; done; echo "$r"; }
on 1 s3api create-bucket --bucket keptv > /dev/null 2>&1
on 1 s3api put-bucket-versioning --bucket keptv --versioning-configuration Status=Enabled > /dev/null 2>&1
kvhead=$(copyhead "http://127.0.0.1:$((BASE + 13))" keptv a alpha/kept100)
check "a long copy into a versioned bucket: its early 200 has the new version's id" "$(echo "$kvhead" | awk '{ print $1, $2, $3, ($4 != "-") ? "id" : "none", $5, $6 }')" "200 chunked CopyObjectResult id - -"
check "the id it wrote" "$(on 1 s3api head-object --bucket keptv --key a --query VersionId --output text 2>&1)" "$(echo "$kvhead" | awk '{ print $4 }')"
kshead=$(copyhead "http://127.0.0.1:$((BASE + 13))" keptv b keptv/a 'x-amz-server-side-encryption:AES256')
check "from a versioned source, sealed: its version and the encryption in the early 200" "$(echo "$kshead" | awk '{ print $1, $2, ($4 != "-") ? "id" : "none", $5, $6 }')" "200 chunked id $(echo "$kvhead" | awk '{ print $4 }') AES256"
check "within the time, through node 1: the CLI reads the version id" "$(on 1 s3api copy-object --bucket keptv --key c --copy-source alpha/kept100 --query VersionId --output text 2>&1 | grep -c '^[A-Za-z0-9._-]\{16,\}$')" 1
check "an <Error> after the 200 names its request" "$(copyhead "http://127.0.0.1:$((BASE + 13))" keptv a alpha/kept100 'if-none-match:*' | awk '{ print $1, $3, $7 }')" "200 Error:PreconditionFailed rid"
# Beside a long copy through a front, once its early 200 came (ADR-0157 §4): an UploadPartCopy kept alive and
# completed; a write of its destination failing its condition at the commit; an upload aborted under its part; two
# copies to one key at once.
kpup=$(on 1 s3api create-multipart-upload --bucket beta --key kparts --query UploadId --output text 2>&1)
check "an UploadPartCopy kept alive through a front" "$(copyhead "http://127.0.0.1:$((BASE + 13))" beta "kparts?partNumber=1&uploadId=$kpup" alpha/kept100 | awk '{ print $1, $2, $3 }')" "200 chunked CopyPartResult"
kpetag=$(on 1 s3api list-parts --bucket beta --key kparts --upload-id "$kpup" --query 'Parts[0].ETag' --output text 2>&1)
on 1 s3api complete-multipart-upload --bucket beta --key kparts --upload-id "$kpup" --multipart-upload "{\"Parts\":[{\"PartNumber\":1,\"ETag\":$kpetag}]}" > /dev/null 2>&1
check "and completed, its bytes" "$(on 1 s3 cp s3://beta/kparts kparts.got > /dev/null 2>&1; cmp -s kparts.got kept100.bin && echo same)" same
check "a destination written during the copy: its condition fails at the commit, after the 200" "$(python3 -I "$OLDPWD/tools/s3_raw.py" copy-during "http://127.0.0.1:$((BASE + 13))" beta late alpha/kept100 put:late 'if-none-match:*')" "200 200 chunked Error:PreconditionFailed"
kaup=$(on 1 s3api create-multipart-upload --bucket beta --key kab --query UploadId --output text 2>&1)
check "an upload aborted during its part's copy: NoSuchUpload, after the 200" "$(python3 -I "$OLDPWD/tools/s3_raw.py" copy-during "http://127.0.0.1:$((BASE + 13))" beta "kab?partNumber=1&uploadId=$kaup" alpha/kept100 "delete:kab?uploadId=$kaup")" "204 200 chunked Error:NoSuchUpload"
copyraw "http://127.0.0.1:$((BASE + 13))" beta twin alpha/kept100 > twin1.out &
ktwin=$!
copyraw "http://127.0.0.1:$((BASE + 13))" beta twin alpha/kept100 > twin2.out
wait "$ktwin"
check "two copies to one key at once: both answered whole" "$(awk '{ print $1, $4 }' twin1.out twin2.out | sort -u)" "200 CopyObjectResult"
check "and the key holds the source whole" "$(on 1 s3 cp s3://beta/twin twin.got > /dev/null 2>&1; cmp -s twin.got kept100.bin && echo same)" same
# Its client gone mid-copy: the copy runs to its end at its leader, never cut off mid-commit (the M41 exit review's H1),
# so the shard takes its next writes at once.
check "a client gone during a long copy: its answer's head came" "$(python3 -I "$OLDPWD/tools/s3_raw.py" copy-abort "http://127.0.0.1:$((BASE + 13))" beta gone alpha/kept100)" 200
pause 5
for n in 1 2 3; do
    check "and beta's shard takes the next write through node $n" "$(echo "next $n" | AWS_MAX_ATTEMPTS=1 on "$n" s3 cp - "s3://beta/next$n" > /dev/null 2>&1 && on "$n" s3 cp "s3://beta/next$n" - 2>&1)" "next $n"
done

# A node's graceful stop (ADR-0151 slice 2): SIGTERM while a large PUT runs through its S3 port. The PUT completes,
# the node says it stopped and exits 0 within its drain; restarted, it serves again. SIGHUP is ignored.
# 60 MiB: one PUT through a front takes up to 64 (FRONT_MAX_BODY).
head -c 62914560 /dev/urandom > "$WORK/stop.body"
# Buckets on several shards, some of them led by node 2, for writes through node 1 during node 2's drain (the M43
# exit review's H1: the shards' S3 servers must go on serving while the front drains).
for b in 1 2 3 4 5 6; do on 1 s3 mb "s3://drain-$b" > /dev/null 2>&1; done
(on 2 s3api put-object --bucket alpha --key stopping --body "$WORK/stop.body" > /dev/null 2> "$WORK/stop.err"; echo $? > "$WORK/stop.code"; python3 -c 'import time; print(time.time())' > "$WORK/stop.end") &
stopPut=$!
for i in $(seq 1 300); do lsof -nP -a -p "${PIDS[2]}" -iTCP:$((BASE + 12)) -sTCP:ESTABLISHED > /dev/null 2>&1 && break; pause 0.05; done
pause 0.3
stopAtF=$(python3 -c 'import time; print(time.time())')
stopAt=$(date +%s)
kill -TERM "${PIDS[2]}"
pause 0.2
drainWriters=()
for b in 1 2 3 4 5 6; do
    (echo "during $b" | AWS_MAX_ATTEMPTS=1 on 1 s3 cp - "s3://drain-$b/during" > /dev/null 2>&1 && echo ok > "$WORK/drain-$b") &
    drainWriters+=($!)
done
for p in "${drainWriters[@]}"; do wait "$p"; done
wait "${PIDS[2]}" 2> /dev/null
stopCode=$?
stopTook=$(($(date +%s) - stopAt))
wait "$stopPut"
check "a node's SIGTERM: exit 0" "$stopCode" 0
check "a node's SIGTERM: within its drain's 20 s and 5 ($stopTook s)" "$([ "$stopTook" -le 25 ] && echo within)" within
check "the PUT through it, in flight at SIGTERM, completed" "$(cat "$WORK/stop.code")" 0
check "it ended after the SIGTERM" "$(python3 -c "print('after' if $(cat "$WORK/stop.end") > $stopAtF else 'before')")" after
check "writes through node 1 to six buckets during node 2's drain, one try each" "$(cat "$WORK"/drain-* 2>/dev/null | grep -c ok)" 6
check "its lines: stopping, stopped" "$(grep -c 'cosmostore: stopping (SIGTERM)\|^cosmostore: stopped$' log2)" 2
check "its shards' opens said their times" "$([ "$(grep -c 'store .*: opened in ' log2)" -gt 0 ] && echo said)" said
start 2
for i in $(seq 1 60); do on 2 s3api head-object --bucket alpha --key stopping > /dev/null 2>&1 && break; pause 0.5; done
check "restarted, it serves the object written through it" "$(on 2 s3api head-object --bucket alpha --key stopping --query ContentLength --output text 2>/dev/null)" 62914560
kill -HUP "${PIDS[1]}"
pause 1
check "a node's SIGHUP: ignored, still serving" "$(on 1 s3api head-object --bucket alpha --key stopping > /dev/null 2>&1 && echo serving)" serving

echo "cluster s3 smoke: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
