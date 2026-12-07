#!/usr/bin/env bash
# Writes on a three-node cluster whose bodies are streamed, never held whole (ADR-0186 §5 to §9): from the front to
# the shard's leader, and there into the shard's S3 server, in a copy's three steps. Objects on either side of the
# 64 KiB threshold, and of 5, 40 and 70 MB, PUT through every node and read back through another; a chunked PUT;
# Content-MD5, right and wrong; a trailing checksum (aws-chunked); multipart uploads, one with 200 MiB parts; a 1 GiB
# PUT read back whole, the nodes' memory staying under 256 MiB meanwhile; the leader killed during a PUT, which its
# client sends again until it is whole; and `cluster-status`'s count of streamed writes. Then SIGTERM. Exit status 1
# if any check fails.
#
#   tools/cluster_write_smoke.sh                ports 19700 and up
#   COSMO_PORT_BASE=29700 tools/cluster_write_smoke.sh
set -u
cd "$(dirname "$0")/.."
BIN="$(pwd)/${COSMOSTORE:-out/cosmostore}"
BASE="${COSMO_PORT_BASE:-19700}"
WORK=$(mktemp -d)
PIDS=()
passed=0
failed=0

cleanup() {
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    for i in $(seq 1 50); do
        alive=""
        for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill -0 "$p" 2>/dev/null && alive="$alive $p"; done
        [ -z "$alive" ] && break
        perl -e 'select(undef, undef, undef, 0.2)'
    done
    if [ -n "$alive" ]; then
        echo "cluster write smoke: still running after TERM:$alive; killed" >&2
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

export AWS_ACCESS_KEY_ID=AKIACLUSTERWRITE0001 AWS_SECRET_ACCESS_KEY=clusterwritesecret0123456789 AWS_DEFAULT_REGION=us-east-1
export AWS_MAX_ATTEMPTS=1 AWS_EC2_METADATA_DISABLED=true
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > credentials
head -c 32 /dev/urandom | base64 > cluster.key
cat > cluster.conf <<EOF
cluster 00c1a55e5e0c1a78
shards 4
replicas 3
secret-file $WORK/cluster.key
node 1 peer=127.0.0.1:$((BASE + 1)) domain=a
node 2 peer=127.0.0.1:$((BASE + 2)) domain=b
node 3 peer=127.0.0.1:$((BASE + 3)) domain=c
EOF

start() {
    mkdir -p "d$1"
    "$BIN" node "$WORK/d$1" --init --cluster-file cluster.conf --node "$1" --listen $((BASE + 10 + $1)) \
        --credentials credentials >> "log$1" 2>&1 &
    PIDS[$1]=$!
}
port() { echo $((BASE + 10 + $1)); }
on() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "http://127.0.0.1:$(port "$n")" "$@"; }
status() { "$BIN" cluster-status --cluster-file cluster.conf --node "$1" 2>/dev/null; }
# streamed <field>: a `# streamed` field (1 sent, 2 taken, 3 cut), summed over the nodes.
streamed() {
    local sum=0 n v
    for n in 1 2 3; do
        v=$(status "$n" | awk -v f="$1" '$1 == "#" && $2 == "streamed" { print $(2 + f) }')
        sum=$((sum + ${v:-0}))
    done
    echo "$sum"
}
# cput <node> <path> <file> [curl options…]: a PUT signed by curl (SigV4); its status, its answer in put.out.
cput() {
    local n="$1" path="$2" file="$3"
    shift 3
    curl -s -o put.out -w '%{http_code}' --aws-sigv4 "aws:amz:us-east-1:s3" \
        --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" -H "x-amz-content-sha256: UNSIGNED-PAYLOAD" \
        -T "$file" "$@" "http://127.0.0.1:$(port "$n")/$path"
}

for n in 1 2 3; do start "$n"; done
for i in $(seq 1 100); do
    leaders=$(status 1 | tail -n +2 | grep -v "^#" | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
    [ "$leaders" = "4" ] && break
    pause 0.2
done
check "every shard has a leader" "$leaders" "4"
check "CreateBucket" "$(on 1 s3api create-bucket --bucket wbk --query Location --output text 2>&1)" "/wbk"

# On either side of the threshold, and larger: through every node, read back through the next. Two of the three are
# not the bucket's leader, so each of the three streamed sizes is sent as a stream twice.
head -c 65536 /dev/urandom > s64k.bin
head -c 65537 /dev/urandom > s64k1.bin
head -c 5000000 /dev/urandom > s5m.bin
head -c 40000000 /dev/urandom > s40m.bin
for f in s64k s64k1 s5m s40m; do
    good=0
    for n in 1 2 3; do
        next=$((n % 3 + 1))
        on "$n" s3api put-object --bucket wbk --key "$f-$n" --body "$f.bin" > /dev/null 2>&1 &&
            on "$next" s3api get-object --bucket wbk --key "$f-$n" got.bin > /dev/null 2>&1 && cmp -s got.bin "$f.bin" &&
            good=$((good + 1))
    done
    check "$f: PUT through each node, read back through another" "$good" 3
done
check "streamed writes sent: the three sizes past 64 KiB, through the two nodes that do not lead" "$(streamed 1)" 6
check "streamed writes taken" "$(streamed 2)" 6
check "streamed writes cut off" "$(streamed 3)" 0

# A body of unknown length (chunked), streamed through every node to the leader, whose S3 server refuses it as
# `serve` does: 411 MissingContentLength (S3 wants the length). Nothing is stored.
codes=""
missing=0
for n in 1 2 3; do
    codes="$codes $(cput "$n" "wbk/chunked-$n" s5m.bin -H "Transfer-Encoding: chunked")"
    grep -q MissingContentLength put.out && missing=$((missing + 1))
done
check "a chunked 5 MB PUT through each node: 411, as on serve" "$codes" " 411 411 411"
check "each MissingContentLength" "$missing" 3
check "and nothing stored" \
    "$(on 1 s3api list-objects-v2 --bucket wbk --prefix chunked --query 'KeyCount' --output text 2>&1)" None

# A trailing checksum (aws-chunked, its checksum in the body's trailer), through every node: stored as sent.
want=$(openssl dgst -sha256 -binary s5m.bin | base64)
good=0
for n in 1 2 3; do
    got=$(on "$n" s3api put-object --bucket wbk --key "sum-$n" --body s5m.bin --checksum-algorithm SHA256 \
        --query ChecksumSHA256 --output text 2>&1)
    [ "$got" = "$want" ] && good=$((good + 1))
done
check "a PUT with a trailing SHA-256, through each node, its checksum answered" "$good" 3

# Content-MD5 on a streamed PUT: the leader checks it against the body it was streamed.
md5=$(openssl md5 -binary s5m.bin | base64)
wrong=$(openssl md5 -binary s64k.bin | base64)
good=0
bad=0
for n in 1 2 3; do
    on "$n" s3api put-object --bucket wbk --key "md5-$n" --body s5m.bin --content-md5 "$md5" > /dev/null 2>&1 &&
        good=$((good + 1))
    on "$n" s3api put-object --bucket wbk --key "badmd5-$n" --body s5m.bin --content-md5 "$wrong" > put.err 2>&1 ||
        { grep -q "BadDigest" put.err && bad=$((bad + 1)); }
done
check "a streamed PUT with its Content-MD5, through each node" "$good" 3
check "a streamed PUT with a wrong Content-MD5 refused (BadDigest), through each node" "$bad" 3
check "no badly digested object stored" "$(on 1 s3api list-objects-v2 --bucket wbk --prefix badmd5 --query 'KeyCount' --output text 2>&1)" None

# A multipart upload: its parts are PUTs, streamed too.
head -c 30000000 /dev/urandom > multi.bin
good=0
for n in 1 2 3; do
    on "$n" s3 cp --only-show-errors multi.bin "s3://wbk/multi-$n" > /dev/null 2>&1 &&
        on 1 s3 cp --only-show-errors "s3://wbk/multi-$n" got.bin > /dev/null 2>&1 && cmp -s got.bin multi.bin &&
        good=$((good + 1))
done
check "a multipart upload of 30 MB through each node" "$good" 3

# Past what the front held before (64 MiB): a 70 MB PUT through every node, read back.
head -c 70000000 /dev/urandom > s70m.bin
good=0
for n in 1 2 3; do
    on "$n" s3api put-object --bucket wbk --key "s70m-$n" --body s70m.bin > /dev/null 2>&1 &&
        on $((n % 3 + 1)) s3api get-object --bucket wbk --key "s70m-$n" got.bin > /dev/null 2>&1 &&
        cmp -s got.bin s70m.bin && good=$((good + 1))
done
check "a 70 MB PUT through each node, read back through another" "$good" 3

# The bucket's leader, and a node that is not it: shard = SHA-256(cluster name ‖ bucket)'s first 8 bytes, modulo the
# shards (ADR-0060 §3).
shard=$(python3 -c 'import hashlib,sys; d=hashlib.sha256(bytes.fromhex("00c1a55e5e0c1a78")+b"wbk").digest(); print(int.from_bytes(d[:8],"big")%4)')
leaderOf() { status 1 | awk -v s="$shard" '$1 == s { print $4 }'; }
leader=$(leaderOf)
other=$((leader % 3 + 1))

# Multipart with 200 MiB parts (600 MiB, three of them) through a node that does not lead.
head -c 629145600 /dev/urandom > s600m.bin
printf '[default]\ns3 =\n    multipart_threshold = 200MB\n    multipart_chunksize = 200MB\n' > aws.conf
AWS_CONFIG_FILE="$WORK/aws.conf" on "$other" s3 cp --only-show-errors s600m.bin s3://wbk/s600m > /dev/null 2>&1 &&
    on "$leader" s3 cp --only-show-errors s3://wbk/s600m got.bin > /dev/null 2>&1 && cmp -s got.bin s600m.bin &&
    pass "a 600 MiB multipart upload in 200 MiB parts, through node $other" ||
    fail "a 600 MiB multipart upload in 200 MiB parts, through node $other"
rm -f s600m.bin got.bin

# A 1 GiB PUT through the node that does not lead, read back whole (its SHA-256), the nodes' memory sampled meanwhile.
head -c 1073741824 /dev/urandom > s1g.bin
sum1g=$(openssl dgst -sha256 s1g.bin | awk '{ print $NF }')
peak=0
before=(0 0 0 0)
peaks=(0 0 0 0)
for n in 1 2 3; do before[$n]=$(ps -o rss= -p "${PIDS[$n]}" 2> /dev/null | tr -d ' '); done
on "$other" s3api put-object --bucket wbk --key s1g --body s1g.bin > put1g.out 2>&1 &
putter=$!
while kill -0 "$putter" 2> /dev/null; do
    for n in 1 2 3; do
        rss=$(ps -o rss= -p "${PIDS[$n]}" 2> /dev/null | tr -d ' ')
        [ -n "$rss" ] && [ "$rss" -gt "${peaks[$n]}" ] && peaks[$n]=$rss
        [ -n "$rss" ] && [ "$rss" -gt "$peak" ] && peak=$rss
    done
    pause 0.2
done
for n in 1 2 3; do echo "     node $n: $((${before[$n]} / 1024)) MiB before, $((${peaks[$n]} / 1024)) MiB at most"; done
wait "$putter"
put1g=$?
check "a 1 GiB PUT through node $other" "$put1g" 0
[ "$put1g" = 0 ] || sed 's/^/     /' put1g.out
on "$leader" s3api get-object --bucket wbk --key s1g got.bin > /dev/null 2>&1
check "its GET through node $leader, whole" "$(openssl dgst -sha256 got.bin | awk '{ print $NF }')" "$sum1g"
rm -f got.bin
echo "     (the nodes' largest resident size during it: $((peak / 1024)) MiB)"
[ "$peak" -lt 262144 ] && pass "the nodes' memory under 256 MiB during it" ||
    fail "the nodes' memory under 256 MiB during it: $((peak / 1024)) MiB"

# The leader killed during a 1 GiB PUT: the PUT fails, and sent again (as an SDK does) it is done, whole; meanwhile the
# object is the old one or absent, never torn.
on "$other" s3api put-object --bucket wbk --key killed --body s5m.bin > /dev/null 2>&1
on "$other" s3api put-object --bucket wbk --key killed --body s1g.bin > killed.out 2>&1 &
putter=$!
pause 3
kill -9 "${PIDS[$leader]}"
wait "${PIDS[$leader]}" 2> /dev/null
PIDS[$leader]=
wait "$putter"
first=$?
check "the PUT the leader died under fails" "$( [ "$first" != 0 ] && echo failed )" failed
size=$(on "$other" s3api head-object --bucket wbk --key killed --query ContentLength --output text 2>&1)
check "the object meanwhile: the old one, whole" "$size" 5000000
done=1
for attempt in 1 2 3 4 5 6 7 8 9 10; do
    on "$other" s3api put-object --bucket wbk --key killed --body s1g.bin > /dev/null 2>&1 && { done=0; break; }
    pause 1
done
check "sent again, it is done" "$done" 0
on "$other" s3api get-object --bucket wbk --key killed got.bin > /dev/null 2>&1
check "and read back whole" "$(openssl dgst -sha256 got.bin | awk '{ print $NF }')" "$sum1g"
rm -f got.bin s1g.bin
start "$leader"
for i in $(seq 1 100); do
    [ "$(grep -c 'ports open' "log$leader")" = 2 ] && [ -n "$(status "$leader" | head -1)" ] && break
    pause 0.2
done


for n in 1 2 3; do kill -TERM "${PIDS[$n]}"; done
for n in 1 2 3; do
    wait "${PIDS[$n]}" 2> /dev/null
    code=$?
    check "node $n stops: exit 0" "$code" 0
    [ "$code" = 0 ] || tail -5 "log$n" | sed 's/^/     /'
    PIDS[$n]=
done

echo "cluster write smoke: $passed passed, $failed failed"
[ "$failed" = 0 ]
