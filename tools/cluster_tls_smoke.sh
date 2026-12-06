#!/usr/bin/env bash
# TLS on a three-node cluster (ADR-0186). Slice 1, the front: each node's S3 port over TLS with its own certificate
# (`node … --tls-cert --tls-key --http2`), the AWS CLI through one node and its effect seen through the others, a 20 MB
# object in extents, HTTP/2 by ALPN, plain HTTP refused, a certificate reloaded, and SIGTERM. Then the refusals of bad
# setups. Exit status 1 if any check fails.
#
#   tools/cluster_tls_smoke.sh                ports 19600 and up
#   COSMO_PORT_BASE=29600 tools/cluster_tls_smoke.sh
set -u
cd "$(dirname "$0")/.."
BIN="$(pwd)/${COSMOSTORE:-out/cosmostore}"
BASE="${COSMO_PORT_BASE:-19600}"
openssl=${OPENSSL:-$(command -v /opt/homebrew/opt/openssl@3/bin/openssl || command -v openssl)}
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
        echo "cluster tls smoke: still running after TERM:$alive; killed" >&2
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

export AWS_ACCESS_KEY_ID=AKIACLUSTERTLS000001 AWS_SECRET_ACCESS_KEY=clustertlssecret0123456789 AWS_DEFAULT_REGION=us-east-1
export AWS_MAX_ATTEMPTS=6 AWS_RETRY_MODE=standard AWS_EC2_METADATA_DISABLED=true
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > credentials
head -c 32 /dev/urandom | base64 > cluster.key
cat > cluster.conf <<EOF
cluster 00c1a55e5e0c1a77
shards 8
replicas 3
secret-file $WORK/cluster.key
node 1 peer=127.0.0.1:$((BASE + 1)) domain=a
node 2 peer=127.0.0.1:$((BASE + 2)) domain=b
node 3 peer=127.0.0.1:$((BASE + 3)) domain=c
EOF

# A CA, and each node's front certificate, for localhost and 127.0.0.1, signed by it. (Apple's TLS, the AWS CLI's on
# macOS, also wants serverAuth.)
"$openssl" req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=CosmoStore cluster test CA" \
    -keyout ca.key -out ca.pem 2> /dev/null
printf 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nkeyUsage=digitalSignature\n' > san.ext
cert() { # cert <name>: <name>.pem and <name>.key
    "$openssl" req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=localhost" \
        -keyout "$1.key" -out "$1.csr" 2> /dev/null
    "$openssl" x509 -req -in "$1.csr" -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile san.ext \
        -out "$1.pem" 2> /dev/null
}
for n in 1 2 3; do cert "front$n"; done
[ -s front3.pem ] && pass "certificates made" || fail "certificates made"
export AWS_CA_BUNDLE="$WORK/ca.pem"

# Bad setups, refused before anything opens.
refused() { # refused <what> <expected line> <args…>
    local what="$1" want="$2"
    shift 2
    mkdir -p bad
    "$BIN" node "$WORK/bad" --init --cluster-file cluster.conf --node 1 "$@" > bad.out 2>&1
    check "refused: $what" "$(head -1 bad.out)" "$want"
}
refused "--tls-cert without --tls-key" "--tls-cert and --tls-key go together" \
    --listen $((BASE + 11)) --credentials credentials --tls-cert front1.pem
refused "--http2 without TLS" "--http2 offers h2 over TLS: it needs --tls-cert and --tls-key" \
    --listen $((BASE + 11)) --credentials credentials --http2
refused "TLS without an S3 port" "--tls-cert serves the node's S3 port: it needs --listen and --credentials" \
    --tls-cert front1.pem --tls-key front1.key
refused "a key that is not the certificate's" "the TLS certificate and key could not be used together" \
    --listen $((BASE + 11)) --credentials credentials --tls-cert front1.pem --tls-key front2.key
rm -rf bad

start() {
    mkdir -p "d$1"
    "$BIN" node "$WORK/d$1" --init --cluster-file cluster.conf --node "$1" --listen $((BASE + 10 + $1)) \
        --credentials credentials --tls-cert "front$1.pem" --tls-key "front$1.key" --http2 >> "log$1" 2>&1 &
    PIDS[$1]=$!
}
on() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "https://localhost:$((BASE + 10 + n))" "$@"; }
status() { "$BIN" cluster-status --cluster-file cluster.conf --node "$1" 2>/dev/null | tail -n +2 | grep -v "^#"; }

for n in 1 2 3; do start "$n"; done
for i in $(seq 1 100); do
    leaders=$(status 1 | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
    [ "$leaders" = "8" ] && break
    pause 0.2
done
check "every shard has a leader" "$leaders" "8"
for n in 1 2 3; do
    check "node $n says S3 is over TLS" "$(grep -c 'its peer and S3 ports open, S3 over TLS' "log$n")" 1
done

check "CreateBucket through node 1" "$(on 1 s3api create-bucket --bucket tls-c --query Location --output text 2>&1)" "/tls-c"
printf 'small object over TLS' > small.txt
etag=$(on 2 s3api put-object --bucket tls-c --key small --body small.txt --query ETag --output text 2>&1)
check "PutObject through node 2" "$etag" "\"$(md5 -q small.txt 2> /dev/null || md5sum small.txt | cut -d' ' -f1)\""
on 3 s3api get-object --bucket tls-c --key small got.txt > /dev/null 2>&1
cmp -s got.txt small.txt && pass "GetObject through node 3" || fail "GetObject through node 3"
head -c 20000000 /dev/urandom > big.bin
on 1 s3api put-object --bucket tls-c --key big --body big.bin > /dev/null 2>&1 && pass "a 20 MB PUT through node 1" \
    || fail "a 20 MB PUT through node 1"
on 2 s3api get-object --bucket tls-c --key big got.bin > /dev/null 2>&1
cmp -s got.bin big.bin && pass "its GET through node 2" || fail "its GET through node 2"
on 3 s3 cp --only-show-errors big.bin s3://tls-c/multi.bin > /dev/null 2>&1 &&
    on 1 s3 cp --only-show-errors s3://tls-c/multi.bin got.bin > /dev/null 2>&1
cmp -s got.bin big.bin && pass "the AWS CLI's multipart both ways, through nodes 3 and 1" \
    || fail "the AWS CLI's multipart both ways, through nodes 3 and 1"

# Copies to buckets on other shards: a copy's source is read through the node's own front (ADR-0144 §3), which with
# TLS is its plain copy on loopback (ADR-0186 §1). Six buckets on eight shards, so most are on other shards.
copied=0
for b in 1 2 3 4 5 6; do
    on 2 s3api create-bucket --bucket "dst-$b" > /dev/null 2>&1
    on 2 s3api copy-object --bucket "dst-$b" --key big --copy-source tls-c/big > /dev/null 2>&1 &&
        on 3 s3api get-object --bucket "dst-$b" --key big got.bin > /dev/null 2>&1 && cmp -s got.bin big.bin &&
        copied=$((copied + 1))
done
check "copies of the 20 MB object to six buckets, read back" "$copied" 6

url="https://localhost:$((BASE + 11))/"
check "h2 by ALPN" "$(curl -s -o /dev/null -w '%{ssl_verify_result} %{http_version}' --cacert ca.pem "$url")" "0 2"
check "http/1.1 still taken" "$(curl -s -o /dev/null -w '%{http_version}' --http1.1 --cacert ca.pem "$url")" "1.1"
check "a client that does not trust the CA" "$(curl -s -o /dev/null -w '%{http_code}' "$url")" "000"
check "plain HTTP to the TLS port" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$((BASE + 11))/")" "000"

# A renewed certificate, reloaded from the same files (ADR-0019).
served() {
    "$openssl" s_client -connect "127.0.0.1:$((BASE + 11))" -servername localhost < /dev/null 2> /dev/null \
        | "$openssl" x509 -noout -fingerprint -sha256 2> /dev/null
}
first=$(served)
cert renewed
cp renewed.key front1.key
cp renewed.pem front1.pem
wanted=$("$openssl" x509 -in renewed.pem -noout -fingerprint -sha256)
for i in $(seq 1 30); do grep -q "TLS certificate reloaded" log1 && break; pause 0.5; done
[ -n "$first" ] && [ "$first" != "$wanted" ] && [ "$(served)" = "$wanted" ] && pass "node 1's certificate reloaded" \
    || fail "node 1's certificate reloaded"
on 1 s3api head-object --bucket tls-c --key small > /dev/null 2>&1 && pass "and the CLI goes on through it" \
    || fail "and the CLI goes on through it"

for n in 1 2 3; do kill -TERM "${PIDS[$n]}"; done
for n in 1 2 3; do
    wait "${PIDS[$n]}" 2> /dev/null
    check "node $n stops: exit 0" "$?" 0
    PIDS[$n]=
done

echo "cluster tls smoke: $passed passed, $failed failed"
[ "$failed" = 0 ]
