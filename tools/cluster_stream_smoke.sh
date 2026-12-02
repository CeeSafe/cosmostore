#!/usr/bin/env bash
# A GET's answer streamed through a cluster's front (ADR-0140 §6), and what can go wrong with it (ADR-0142 §2).
# Three nodes; every node's peer port is reached through `stall_proxy.py`, which can stop answering mid-answer.
# - A 72 MiB object, in a bucket whose shard's leader is node 2, is read whole in one GET through nodes 1 and 3 (40 MiB
#   with OLD_BIN: an old leader answers a peer whole, up to 64 MiB, the M37 exit review's B1).
# - A peer that stalls mid-answer: the read through node 1 ends within the node's `--stream-idle-ms` and 5 s, cut
#   short, never a short success. A peer that answers nothing: the read ends with no 200 within twice that. Node 1
#   serves the next read.
# - Clients gone mid-answer: 50 reads through node 1 each closed after 1 MiB. Node 1 keeps serving, and its open
#   files come back to within 8 of where they were.
# With OLD_BIN set, node 2 runs that binary (a node not yet upgraded, before streaming: the M37 exit review's H1), so
# the whole reads through nodes 1 and 3 are of a leader that answers unframed. The stall's checks then still run.
#
#   tools/cluster_stream_smoke.sh                ports 21500 and up
#   OLD_BIN=out/cosmostore-old tools/cluster_stream_smoke.sh
set -u
BIN="$(pwd)/${COSMOSTORE:-out/cosmostore}"
OLD="${OLD_BIN:+$(cd "$(dirname "$OLD_BIN")" && pwd)/$(basename "$OLD_BIN")}"
BASE="${COSMO_PORT_BASE:-21500}"
IDLE_MS=2000
TOOLS="$(pwd)/tools"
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
    for p in $alive; do kill -9 "$p" 2>/dev/null; done
    wait 2>/dev/null
    if [ "$failed" != 0 ]; then for n in 1 2 3; do echo "--- log$n"; tail -20 "$WORK/log$n"; done; echo "--- s3_raw"; tail -20 "$WORK/raw.err" 2>/dev/null; fi
    rm -rf "$WORK"
}
trap cleanup EXIT
cd "$WORK"

pass() { echo "ok   $1"; passed=$((passed + 1)); }
fail() { echo "FAIL $1"; failed=$((failed + 1)); }
check() { if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected [$3], got [$2]"; fi; }
pause() { perl -e "select(undef, undef, undef, $1)"; }

export AWS_ACCESS_KEY_ID=AKIASTREAMSMOKE00001 AWS_SECRET_ACCESS_KEY=streamsmokesecret0123456789 AWS_DEFAULT_REGION=us-east-1
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > credentials
head -c 32 /dev/urandom | base64 > cluster.key
# A node's peer address is its proxy's; the node listens on its own port behind it.
cat > cluster.conf <<EOF
cluster 00c1a55e5e0c1a56
shards 8
replicas 3
secret-file $WORK/cluster.key
node 1 peer=127.0.0.1:$((BASE + 1)) domain=a
node 2 peer=127.0.0.1:$((BASE + 2)) domain=b
node 3 peer=127.0.0.1:$((BASE + 3)) domain=c
EOF
for n in 1 2 3; do
    python3 -I "$TOOLS/stall_proxy.py" $((BASE + n)) $((BASE + 20 + n)) "$WORK/stall" &
    PIDS[$((n + 3))]=$!
done
start() {
    mkdir -p "d$1"
    if [ "$1" = 2 ] && [ -n "$OLD" ]; then
        "$OLD" node "$WORK/d$1" --init --cluster-file cluster.conf --node "$1" --listen $((BASE + 10 + $1)) --peer-listen $((BASE + 20 + $1)) --credentials credentials >> "log$1" 2>&1 &
    else
        "$BIN" node "$WORK/d$1" --init --cluster-file cluster.conf --node "$1" --listen $((BASE + 10 + $1)) --peer-listen $((BASE + 20 + $1)) --credentials credentials --stream-idle-ms "$IDLE_MS" >> "log$1" 2>&1 &
    fi
    PIDS[$1]=$!
}
on() { local n="$1"; shift; aws --no-cli-pager --endpoint-url "http://127.0.0.1:$((BASE + 10 + n))" "$@"; }
status() { "$BIN" cluster-status --cluster-file cluster.conf --node "$1" 2>/dev/null | tail -n +2 | grep -v "^#"; }
raw() { python3 -I "$TOOLS/s3_raw.py" "$@" 2>> raw.err; }
endpoint() { echo "http://127.0.0.1:$((BASE + 10 + $1))"; }

# Node 2 first, a little before the others: with an election timeout of 3 s (ADR-0150) the first node up tends to
# win the shards' first elections, and the checks below need a shard node 2 leads.
start 2
pause 2
start 1
start 3
for i in $(seq 1 150); do
    leaders=$(status 1 | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
    [ "$leaders" = "8" ] && break
    pause 0.2
done
check "every shard has a leader" "$leaders" "8"

# A bucket whose shard's leader is node 2: each candidate's shard is the one whose log grew most for its writes.
lasts() { status 1 | awk '$1 != 65535 { print $1, $5, $4 }' | sort -n; }
bucket=""
for i in $(seq 1 24); do
    b="stream$i"
    before=$(lasts)
    on 1 s3api create-bucket --bucket "$b" > /dev/null 2>&1 || continue
    for k in 1 2 3 4 5 6; do echo "$k" | on 1 s3 cp - "s3://$b/w$k" > /dev/null 2>&1; done
    after=$(lasts)
    grew=$(paste -d' ' <(echo "$before") <(echo "$after") | awk '{ d = $5 - $2; if (d > best) { best = d; s = $4; l = $6 } } END { print s, l }')
    if [ "${grew#* }" = 2 ]; then bucket="$b"; shard="${grew%% *}"; break; fi
done
check "a bucket whose shard node 2 leads" "$([ -n "$bucket" ] && echo found)" found
# Before each read: node 2 still leads the bucket's shard (the M38 exit review), so the read is the one meant, through
# a peer; waited for up to 10 s if an election moved it.
leads2() {
    for i in $(seq 1 50); do
        [ "$(status 1 | awk -v s="$shard" '$1 == s { print $4 }')" = 2 ] && return 0
        pause 0.2
    done
    fail "node 2 no longer leads the bucket's shard ($1)"
    return 1
}

mib=72
[ -n "$OLD" ] && mib=40
head -c $((mib << 20)) /dev/urandom > big.bin
on 3 s3 cp big.bin "s3://$bucket/big.bin" > /dev/null 2>&1
check "$mib MiB put" "$(on 1 s3api head-object --bucket "$bucket" --key big.bin --query ContentLength --output text 2>&1)" $((mib << 20))
for n in 1 3; do
    leads2 "whole read through node $n"
    got=$(raw timed-get "$(endpoint $n)" "$bucket" big.bin 30 whole.bin)
    check "$mib MiB in one GET through node $n, its leader node 2${OLD:+ (not upgraded)}" "$(echo "$got" | awk '{ print $1, ($2 == $3) }') $(cmp -s whole.bin big.bin && echo same)" "200 1 same"
done

# A peer that stalls mid-answer: node 2's answers stop after 1 MiB.
leads2 "the stall"
touch stall
got=$(raw timed-get "$(endpoint 1)" "$bucket" big.bin 60 cut.bin)
rm -f stall
status_=$(echo "$got" | awk '{ print $1 }')
short=$(echo "$got" | awk '{ print ($2 < $3) ? 1 : 0 }')
took=$(echo "$got" | awk '{ print int($4) }')
if [ -n "$OLD" ]; then
    # An old leader's whole answer stalls before the head: the front's read of it fails, a 5xx or a closed exchange.
    check "a stalled old leader: no 200" "$([ "$status_" != 200 ] && echo none)" none
else
    check "a stalled peer: the head sent, the body cut short" "$status_ $short" "200 1"
fi
# Within the idle limit, the front's wait for a leader (8 s, ADR-0150) a stalled try may be tried again in, and 2 s.
check "a stalled peer: ended within the idle limit, the front's wait and 2 s ($took s)" "$([ "$took" -le $((IDLE_MS / 1000 + 10)) ] && echo within)" within
# A peer that answers nothing at all: the front's try ends at the idle limit, and it gives up as a read does.
leads2 "the silence"
echo 0 > stall
got=$(raw timed-get "$(endpoint 1)" "$bucket" big.bin 120 cut.bin)
rm -f stall
check "a silent peer: no 200" "$(echo "$got" | awk '{ print ($1 == 200) ? "200" : "none" }')" none
took=$(echo "$got" | awk '{ print int($4) }')
check "a silent peer: ended within twice the idle limit, the front's wait and 2 s ($took s)" "$([ "$took" -le $((2 * IDLE_MS / 1000 + 10)) ] && echo within)" within
# A peer that stops in the middle of its framed head (ADR-0157 §4, M38's test not written): 40 bytes, part of its
# HTTP head. The front's read of the head ends at the idle limit, as a silent peer's does.
leads2 "the half head"
echo 40 > stall
got=$(raw timed-get "$(endpoint 1)" "$bucket" big.bin 120 cut.bin)
rm -f stall
check "a peer stopped mid-head: no 200" "$(echo "$got" | awk '{ print ($1 == 200) ? "200" : "none" }')" none
took=$(echo "$got" | awk '{ print int($4) }')
check "a peer stopped mid-head: ended within twice the idle limit, the front's wait and 2 s ($took s)" "$([ "$took" -le $((2 * IDLE_MS / 1000 + 10)) ] && echo within)" within
# The same for a request answered whole, not streamed (a HEAD, through `routeRequest`): its try ends at the front's
# client's 30 s, and it gives up after it, not after 100 of them (the M38 exit review).
leads2 "the silent HEAD"
echo 0 > stall
began=$(date +%s)
headcode=$(AWS_MAX_ATTEMPTS=1 on 1 s3api head-object --bucket "$bucket" --key big.bin --cli-read-timeout 300 2>&1 | sed -n 's/.*error occurred (\([0-9A-Za-z]*\)).*/\1/p' | head -1)
took=$(( $(date +%s) - began ))
rm -f stall
check "a silent peer, a HEAD: refused, not answered ($headcode)" "$([ -n "$headcode" ] && echo refused)" refused
check "a silent peer, a HEAD: ended within the front's 30 s and 10 s ($took s)" "$([ "$took" -le 40 ] && echo within)" within
# A read after them: answered whole within 15 s (a stalled connection is closed at its next bytes).
for i in $(seq 1 15); do
    got=$(raw timed-get "$(endpoint 1)" "$bucket" big.bin 30 again.bin)
    [ "$(echo "$got" | awk '{ print $1 }')" = 200 ] && break
    pause 1
done
check "node 1 serves the next read whole" "$(echo "$got" | awk '{ print $1, ($2 == $3) }') $(cmp -s again.bin big.bin && echo same)" "200 1 same"

# Clients gone mid-answer (B7): the open files of node 1 (the front) and node 2 (the leader that was sending) come
# back.
openfiles() { lsof -p "${PIDS[$1]}" 2>/dev/null | wc -l | tr -d ' '; }
leads2 "clients gone"
pause 1
before1=$(openfiles 1)
before2=$(openfiles 2)
for i in $(seq 1 50); do raw abort-get "$(endpoint 1)" "$bucket" big.bin $((1 << 20)) > /dev/null; done
for n in 1 2; do
    before=$(eval echo "\$before$n")
    after=$before
    for i in $(seq 1 50); do
        after=$(openfiles $n)
        [ "$after" -le $((before + 8)) ] && break
        pause 0.2
    done
    check "50 clients gone mid-answer: node $n's open files back ($before, then $after)" "$([ "$after" -le $((before + 8)) ] && echo back)" back
done
got=$(raw timed-get "$(endpoint 1)" "$bucket" big.bin 30 last.bin)
check "node 1 serves a read whole after them" "$(echo "$got" | awk '{ print $1, ($2 == $3) }') $(cmp -s last.bin big.bin && echo same)" "200 1 same"

echo "cluster stream smoke: $passed passed, $failed failed"
[ "$failed" = 0 ]
