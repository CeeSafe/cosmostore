#!/usr/bin/env bash
# A cluster's leaders under load (ADR-0150): three nodes, BUSY busy processes beside them, and copies of 70 MiB to
# 256 MiB between two shards' buckets. Fails on any change of a shard's term during the copies (an election), or a copy
# that does not answer its result.
#
#   tools/cluster_load_check.sh                 BUSY twice the machine's cores, ports 23500 and up
#   BUSY=16 tools/cluster_load_check.sh
set -u
BIN="$(pwd)/${COSMOSTORE:-out/cosmostore}"
BASE="${COSMO_PORT_BASE:-23500}"
# Twice the cores: on fewer, a node's heartbeats are not late enough to show what an election timeout of 1 s did
# (ADR-0150).
cores=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
BUSY="${BUSY:-$((2 * cores))}"
TOOLS="$(pwd)/tools"
WORK=$(mktemp -d)
PIDS=()
HOGS=()
passed=0
failed=0

cleanup() {
    for p in "${HOGS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
    wait 2>/dev/null
    # Every slow tick, pass or fail (ADR-0153): where a node's ticks spent their time.
    for n in 1 2 3; do grep -h "slow tick" "$WORK/log$n" 2>/dev/null | sed "s/^/node $n: /"; done
    if [ "$failed" != 0 ]; then for n in 1 2 3; do echo "--- log$n"; tail -20 "$WORK/log$n"; done; fi
    rm -rf "$WORK"
}
trap cleanup EXIT
cd "$WORK"

pass() { echo "ok   $1"; passed=$((passed + 1)); }
fail() { echo "FAIL $1"; failed=$((failed + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$3], got [$2]"; fi; }
pause() { perl -e "select(undef, undef, undef, $1)"; }

export AWS_ACCESS_KEY_ID=AKIALOADCHECK0000001 AWS_SECRET_ACCESS_KEY=loadchecksecret0123456789 AWS_DEFAULT_REGION=us-east-1
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > credentials
head -c 32 /dev/urandom | base64 > cluster.key
cat > cluster.conf <<CONF
cluster 00c1a55e5e0c1a58
shards 8
replicas 3
secret-file $WORK/cluster.key
node 1 peer=127.0.0.1:$((BASE + 1)) domain=a
node 2 peer=127.0.0.1:$((BASE + 2)) domain=b
node 3 peer=127.0.0.1:$((BASE + 3)) domain=c
CONF
for n in 1 2 3; do
    mkdir -p "d$n"
    "$BIN" node "$WORK/d$n" --init --cluster-file cluster.conf --node "$n" --listen $((BASE + 10 + n)) --credentials credentials >> "log$n" 2>&1 &
    PIDS[$n]=$!
done
on() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "http://127.0.0.1:$((BASE + 10 + n))" "$@"; }
status() { "$BIN" cluster-status --cluster-file cluster.conf --node "$1" 2>/dev/null | tail -n +2 | grep -v "^#"; }
# Each shard's highest term any node reports, summed (the M42 exit review's M4): a node slow to answer under load
# does not lower it.
terms() { for n in 1 2 3; do status "$n"; done | awk '$1 != 65535 { if ($3 > t[$1]) t[$1] = $3 } END { s = 0; for (k in t) s += t[k]; print s }'; }
# The shard a bucket's writes go to: the one whose log grows most for them.
lasts() { status 1 | awk '$1 != 65535 { print $1, $5 }' | sort -n; }
shardOf() {
    local before after
    before=$(lasts)
    for k in 1 2 3 4 5; do echo "$k" | on 1 s3 cp - "s3://$1/probe$k" > /dev/null 2>&1; done
    after=$(lasts)
    paste -d' ' <(echo "$before") <(echo "$after") | awk '{ d = $4 - $2; if (d > best) { best = d; s = $1 } } END { print s }'
}
for i in $(seq 1 150); do
    leaders=$(status 1 | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
    [ "$leaders" = 8 ] && break
    pause 0.2
done
check "every shard has a leader" "$leaders" 8
on 1 s3api create-bucket --bucket alpha > /dev/null 2>&1
on 1 s3api create-bucket --bucket beta > /dev/null 2>&1
check "alpha and beta are on two shards" "$([ "$(shardOf alpha)" != "$(shardOf beta)" ] && echo two)" two
for size in 70 100 256; do
    head -c $((size << 20)) /dev/urandom > "s$size.bin"
    on 1 s3 cp "s$size.bin" "s3://alpha/s$size" > /dev/null 2>&1
done
pause 2
# `exec`, so each PID is the busy process itself, which cleanup kills (the M42 exit review's L1).
for i in $(seq 1 "$BUSY"); do (exec yes > /dev/null) & HOGS[$i]=$!; done
pause 3
before=$(terms)
for size in 70 100 256; do
    got=$(python3 -I "$TOOLS/s3_raw.py" copy-raw "http://127.0.0.1:$((BASE + 12))" beta "c$size" "alpha/s$size")
    check "a copy of $size MiB between two shards, with $BUSY busy processes" "$(echo "$got" | awk '{ print $1, $4 }')" "200 CopyObjectResult"
    printf 'x' > tiny.txt
    check "a small write beside it" "$(AWS_MAX_ATTEMPTS=1 on 3 s3api put-object --bucket beta --key "tiny$size" --body tiny.txt > /dev/null 2>&1 && echo written)" written
done
after=$(terms)
check "no election during the copies (terms $before, then $after)" "$after" "$before"
for p in "${HOGS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
HOGS=()
# A write while its shard's leader is replaced waits for the new one, not 503 (the M42 exit review's M1): the front
# waits past an election of 3 to 6 s.
betaShard=$(shardOf beta)
leader=$(status 1 | awk -v s="$betaShard" '$1 == s { print $4 }')
other=$(( leader % 3 + 1 ))
kill -9 "${PIDS[$leader]}" 2>/dev/null
wait "${PIDS[$leader]}" 2>/dev/null
PIDS[$leader]=""
began=$(date +%s)
check "a write while beta's leader (node $leader) is replaced, one try" "$(AWS_MAX_ATTEMPTS=1 on "$other" s3api put-object --bucket beta --key during --body tiny.txt --cli-read-timeout 60 > /dev/null 2>&1 && echo written)" written
echo "     (answered after $(( $(date +%s) - began )) s)"
echo "cluster load check: $passed passed, $failed failed"
[ "$failed" = 0 ]
