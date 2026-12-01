#!/bin/sh
# A GET whose store read stops partway (ADR-0153 slice 2): the client must see the body cut off at once, on a
# connection the server closes, never wait for the rest or read the next answer as its body; and the server must
# write its `ended short` line and go on serving.
#
# usage: tools/short_answer_check.sh BIN [PORT]
# It puts a 64 MiB object on `serve`, halves the largest of its extent files on disk, and GETs it.
bin=${1:?usage: short_answer_check.sh BIN [PORT]}
port=${2:-9471}
work=$(mktemp -d)
server=
trap 'kill -9 $server 2>/dev/null; rm -rf "$work"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

export AWS_ACCESS_KEY_ID=AKIASHORTCHECK000001
export AWS_SECRET_ACCESS_KEY=short/secret/0123456789abcdefghijk
export AWS_DEFAULT_REGION=us-east-1
export AWS_EC2_METADATA_DISABLED=true
export AWS_ENDPOINT_URL="http://127.0.0.1:$port"
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > "$work/credentials"

"$bin" serve "$work/store" "$port" "$work/credentials" 2> "$work/server.log" &
server=$!
i=0
until grep -q "serving S3" "$work/server.log"; do
    i=$((i + 1))
    if [ $i -gt 600 ]; then
        echo "short answer check: the server did not start"
        cat "$work/server.log"
        exit 1
    fi
    sleep 0.1
done

passed=0
failed=0
check() {
    if [ "$1" = 0 ]; then
        passed=$((passed + 1))
        echo "ok   $2"
    else
        failed=$((failed + 1))
        echo "FAIL $2"
    fi
}

aws s3api create-bucket --bucket short > /dev/null || exit 1
head -c 67108864 /dev/urandom > "$work/obj"
aws s3 cp --only-show-errors "$work/obj" s3://short/obj || exit 1
echo small > "$work/small"
aws s3 cp --only-show-errors "$work/small" s3://short/small || exit 1
big=$(find "$work/store" -type f -size +4M -exec ls -s {} + | sort -n | tail -1 | awk '{print $2}')
[ -n "$big" ] || { echo "short answer check: no extent file found"; exit 1; }
size=$(wc -c < "$big" | tr -d ' ')
python3 -I -c 'import os, sys; os.truncate(sys.argv[1], int(sys.argv[2]) // 2)' "$big" "$size"

# Two GETs on one curl: the damaged object, then a small one. A connection kept open after a short body would let the
# second request's answer be read as the first's rest; closed, curl opens a new one.
start=$(date +%s)
curl -sS -v --max-time 60 --aws-sigv4 "aws:amz:us-east-1:s3" --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
    -o "$work/got" "$AWS_ENDPOINT_URL/short/obj" -o "$work/got-small" "$AWS_ENDPOINT_URL/short/small" \
    > "$work/curl.out" 2>&1
took=$(( $(date +%s) - start ))
got=$(wc -c < "$work/got" | tr -d ' ')
[ "$got" -lt 67108864 ]
check $? "the damaged object's body is cut off ($got of 67108864 bytes)"
[ "$took" -lt 30 ]
check $? "the client is told at once, not after a timeout ($took s)"
grep -qE "transfer closed with [0-9]+ bytes remaining|end of response with [0-9]+ bytes missing" "$work/curl.out"
check $? "the client sees the connection closed before the declared length"
! grep -q "Re-using existing connection" "$work/curl.out"
check $? "the connection is not used again after the short answer"
cmp -s "$work/small" "$work/got-small"
check $? "the next request, on a new connection, is answered whole"
grep -q "cosmostore: GET (serve) short/obj ended short: $got of 67108864 bytes sent: " "$work/server.log"
check $? "the server's line says how much was sent, and why"
aws s3api head-object --bucket short --key small > /dev/null 2>&1
check $? "the server goes on serving"

grep "ended short" "$work/server.log" | head -3
echo "short answer check: $passed passed, $failed failed"
[ $failed = 0 ]
