#!/bin/sh
# A ranged GET is never cut off (ADR-0153): `serve` with large objects, read in 8 MiB ranges by many workers at once,
# each answer counted against its Content-Length and compared with the object (tools/range_check.py), with or without
# busy processes beside it. The server's `ended short` lines (slice 1) are printed and counted.
#
# usage: tools/range_check.sh [binary] [port]
#   RANGE_CLUSTER =1: three nodes instead (ports PORT+1 to PORT+3 for peers, PORT+11 to PORT+13 for S3), the objects
#                 written through node 1 and read through all three in turn, so most reads go through a peer
#   RANGE_SIZES   object sizes in MiB (default "200 512 1024")
#   RANGE_ROUNDS  rounds of reading every object whole (default 3)
#   RANGE_WORKERS ranged GETs at once (default 16)
#   RANGE_MODE    fast, slow, pause:S or mixed (default mixed)
#   RANGE_BUSY    busy processes started beside it (default 0; the M42 load check used twice the cores)
#   RANGE_PART    the range's size in bytes (default 8388608, the CLI's)
set -u
bin=$(cd "$(dirname "${1:-out/cosmostore}")" && pwd)/$(basename "${1:-out/cosmostore}")
port=${2:-9351}
sizes=${RANGE_SIZES:-200 512 1024}
rounds=${RANGE_ROUNDS:-3}
workers=${RANGE_WORKERS:-16}
mode=${RANGE_MODE:-mixed}
busy=${RANGE_BUSY:-0}
part=${RANGE_PART:-8388608}
tools=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
server=
busyPids=
trap 'kill -9 $server $busyPids 2>/dev/null; rm -rf "$work"' EXIT
# A shell such as dash runs no EXIT trap on a signal it does not trap: so INT and TERM exit through it.
trap 'exit 130' INT
trap 'exit 143' TERM

export AWS_ACCESS_KEY_ID=AKIARANGECHECK000001
export AWS_SECRET_ACCESS_KEY=range/secret/0123456789abcdefghijk
export AWS_DEFAULT_REGION=us-east-1
export AWS_EC2_METADATA_DISABLED=true
export AWS_ENDPOINT_URL="http://127.0.0.1:$port"
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > "$work/credentials"

cluster=${RANGE_CLUSTER:-0}
if [ "$cluster" = 1 ]; then
    head -c 32 /dev/urandom | base64 > "$work/cluster.key"
    {
        echo "cluster 00c1a55e5e0c1a57"
        echo "shards 8"
        echo "replicas 3"
        echo "secret-file $work/cluster.key"
        echo "node 1 peer=127.0.0.1:$((port + 1)) domain=a"
        echo "node 2 peer=127.0.0.1:$((port + 2)) domain=b"
        echo "node 3 peer=127.0.0.1:$((port + 3)) domain=c"
    } > "$work/cluster.conf"
    for n in 1 2 3; do
        mkdir -p "$work/d$n"
        "$bin" node "$work/d$n" --init --cluster-file "$work/cluster.conf" --node "$n" --listen $((port + 10 + n)) \
            --peer-listen $((port + n)) --credentials "$work/credentials" >> "$work/server.log" 2>&1 &
        server="$server $!"
    done
    i=0
    while :; do
        leaders=$("$bin" cluster-status --cluster-file "$work/cluster.conf" --node 1 2>/dev/null | tail -n +2 |
            grep -v "^#" | awk '$1 != 65535 && $4 != 0' | wc -l | tr -d ' ')
        [ "$leaders" = 8 ] && break
        i=$((i + 1))
        if [ $i -gt 300 ]; then
            echo "range check: the cluster has no leader for every shard"
            tail -30 "$work/server.log"
            exit 1
        fi
        sleep 0.2
    done
    export AWS_ENDPOINT_URL="http://127.0.0.1:$((port + 11))"
    endpoints="http://127.0.0.1:$((port + 11)),http://127.0.0.1:$((port + 12)),http://127.0.0.1:$((port + 13))"
else
    "$bin" serve "$work/store" "$port" "$work/credentials" 2> "$work/server.log" &
    server=$!
    i=0
    until grep -q "serving S3" "$work/server.log"; do
        i=$((i + 1))
        if [ $i -gt 600 ]; then
            echo "range check: the server did not start"
            cat "$work/server.log"
            exit 1
        fi
        sleep 0.1
    done
    endpoints=$AWS_ENDPOINT_URL
fi

aws s3api create-bucket --bucket ranges > /dev/null || exit 1
objects=
for mib in $sizes; do
    head -c $((mib * 1048576)) /dev/urandom > "$work/obj$mib"
    aws s3 cp --only-show-errors "$work/obj$mib" "s3://ranges/obj$mib" || exit 1
    objects="$objects obj$mib=$work/obj$mib"
done

if [ "$busy" -gt 0 ]; then
    n=0
    while [ $n -lt "$busy" ]; do
        sh -c 'while :; do :; done' &
        busyPids="$busyPids $!"
        n=$((n + 1))
    done
fi

echo "range check: sizes [$sizes] MiB, $rounds rounds, $workers workers, $mode, $busy busy, parts of $part bytes," \
    "$([ "$cluster" = 1 ] && echo "a cluster of three" || echo serve)"
# shellcheck disable=SC2086
python3 "$tools/range_check.py" "$endpoints" ranges "$rounds" "$workers" "$part" "$mode" $objects
code=$?

if [ -n "$busyPids" ]; then
    # shellcheck disable=SC2086
    kill -9 $busyPids 2>/dev/null
    # shellcheck disable=SC2086
    wait $busyPids 2>/dev/null
fi
busyPids=
lines=$(grep -c "ended short" "$work/server.log")
grep "ended short" "$work/server.log"
echo "range check: the server's short lines: $lines"
# shellcheck disable=SC2086
kill $server 2>/dev/null
# shellcheck disable=SC2086
wait $server 2>/dev/null
server=
exit $code
