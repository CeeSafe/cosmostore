#!/usr/bin/env bash
# Writes on a three-node cluster whose bodies are streamed from the front to the shard's leader (ADR-0186 §5, §6).
# Objects on either side of the 64 KiB threshold, and of 5 and 40 MB, PUT through every node and read back through
# another; a chunked PUT of unknown length through every node; Content-MD5, right and wrong, on a streamed PUT; a
# multipart upload; a body past the front's limit refused; and `cluster-status`'s count of streamed writes, which shows
# the bodies went as streams. Then SIGTERM. Exit status 1 if any check fails.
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

# A body of unknown length (chunked), streamed through every node to the leader, which refuses it: S3 wants the
# length (`serve` answers 411 MissingContentLength). Here 403, since curl signs `transfer-encoding`, a hop's field
# that no forward keeps, and the leader checks the signature first. Nothing is stored either way.
codes=""
for n in 1 2 3; do codes="$codes $(cput "$n" "wbk/chunked-$n" s5m.bin -H "Transfer-Encoding: chunked")"; done
check "a chunked 5 MB PUT through each node: refused by the leader" "$codes" " 403 403 403"
check "and nothing stored" \
    "$(on 1 s3api list-objects-v2 --bucket wbk --prefix chunked --query 'KeyCount' --output text 2>&1)" None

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

# Past the front's limit (64 MiB): a declared length refused before anything is read (413); a chunked body once it
# passes the limit, mid-stream (400 EntityTooLarge); through a node that leads and through ones that do not.
head -c 70000000 /dev/zero > big.bin
codes=""
for n in 1 2 3; do codes="$codes $(cput "$n" "wbk/too-big-$n" big.bin)"; done
check "a 70 MB PUT of declared length refused through each node" "$codes" " 413 413 413"
codes=""
large=0
for n in 1 2 3; do
    codes="$codes $(cput "$n" "wbk/too-big-$n" big.bin -H "Transfer-Encoding: chunked")"
    grep -q EntityTooLarge put.out && large=$((large + 1))
done
check "a 70 MB chunked PUT refused through each node" "$codes" " 400 400 400"
check "each with EntityTooLarge" "$large" 3
check "and nothing stored" \
    "$(on 1 s3api list-objects-v2 --bucket wbk --prefix too-big --query 'KeyCount' --output text 2>&1)" None
check "streamed writes cut off, still" "$(streamed 3)" 0

for n in 1 2 3; do kill -TERM "${PIDS[$n]}"; done
for n in 1 2 3; do
    wait "${PIDS[$n]}" 2> /dev/null
    check "node $n stops: exit 0" "$?" 0
    PIDS[$n]=
done

echo "cluster write smoke: $passed passed, $failed failed"
[ "$failed" = 0 ]
