#!/bin/sh
# The graceful stop of `serve` (ADR-0151 slice 2), with the AWS CLI:
#   - SIGTERM while a large PUT runs: the PUT completes, no new request is served, the server writes a checkpoint and
#     exits 0 within the drain's 20 s;
#   - the next start replays no record (the open's lines, slice 1), and every object is there, the large one whole;
#   - SIGHUP is ignored; SIGINT stops it too;
#   - a second SIGTERM during a drain ends the process at once;
#   - a request that outlasts the drain's 20 s is cut off, and the server still checkpoints and exits 0.
#
# usage: tools/stop_smoke.sh [binary] [port]
set -u
bin=$(cd "$(dirname "${1:-out/cosmostore}")" && pwd)/$(basename "${1:-out/cosmostore}")
port=${2:-9341}
work=$(mktemp -d)
server=
trap 'kill -9 "$server" 2>/dev/null; rm -rf "$work"' EXIT

export AWS_ACCESS_KEY_ID=AKIASTOPSMOKE0000001
export AWS_SECRET_ACCESS_KEY=stop/secret/0123456789abcdefghijkl
export AWS_DEFAULT_REGION=us-east-1
export AWS_EC2_METADATA_DISABLED=true
export AWS_ENDPOINT_URL="http://127.0.0.1:$port"
echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY" > "$work/credentials"

passed=0
failed=0
check() {
    if [ "$2" = "$3" ]; then
        passed=$((passed + 1))
        echo "ok   $1"
    else
        failed=$((failed + 1))
        echo "FAIL $1: expected [$3], got [$2]"
    fi
}

start() {
    : > "$work/server.log"
    "$bin" serve "$work/store" "$port" "$work/credentials" --audit-log "$work/audit.log" 2>> "$work/server.log" &
    server=$!
    i=0
    while [ $i -lt 600 ]; do
        grep -q "serving S3" "$work/server.log" && return 0
        sleep 0.1
        i=$((i + 1))
    done
    echo "stop smoke: the server did not start"
    cat "$work/server.log"
    exit 1
}

# Waits for the server to exit; sets `code` and `took` (whole seconds since `since`).
waitExit() {
    wait "$server" 2> /dev/null
    code=$?
    took=$(($(date +%s) - since))
}

now() { python3 -c 'import time; print(time.time())'; }

# Waits until a client's connection to the server is open, then a little more, so a request is in flight when the
# signal comes: the CLI hashes a body before it connects (the M43 exit review's M5).
inFlight() {
    i=0
    while [ $i -lt 300 ] && ! lsof -nP -a -p "$server" -iTCP:"$port" -sTCP:ESTABLISHED > /dev/null 2>&1; do
        sleep 0.05
        i=$((i + 1))
    done
    sleep 0.3
}

start
aws s3 mb s3://stop > /dev/null
for i in 1 2 3 4 5; do echo "small $i" | aws s3 cp - "s3://stop/small-$i" > /dev/null; done
head -c 536870912 /dev/urandom > "$work/large"
want=$(md5 -q "$work/large" 2> /dev/null || md5sum "$work/large" | cut -d' ' -f1)

# A large PUT in flight, then SIGTERM.
(aws s3api put-object --bucket stop --key large --body "$work/large" > /dev/null 2> "$work/put.err"; echo $? > "$work/put.code"; now > "$work/put.end") &
putter=$!
inFlight
termAt=$(now)
since=$(date +%s)
kill -TERM "$server"
sleep 0.3
# The drain closes the listener (G45, ADR-0155 slice 1): a new connection is refused at once, not left to time out.
# curl exits 7 when the connection is refused, 28 when it times out.
curl -s -o /dev/null --max-time 1 "http://127.0.0.1:$port/" 2> /dev/null
check "a new connection during the drain is refused at once" "$?" 7
waitExit
wait "$putter"
check "SIGTERM: exit 0" "$code" 0
check "SIGTERM: stopped within the drain's 20 s and 5 ($took s)" "$([ "$took" -le 25 ] && echo within)" within
check "the large PUT, in flight at SIGTERM, completed" "$(cat "$work/put.code")" 0
check "it ended after the SIGTERM" "$(python3 -c "print('after' if $(cat "$work/put.end") > $termAt else 'before')")" after
check "a line: stopping (SIGTERM)" "$(grep -c 'cosmostore: stopping (SIGTERM)' "$work/server.log")" 1
check "a line: stopped, a checkpoint written" "$(grep -c 'cosmostore: stopped, a checkpoint written' "$work/server.log")" 1
# The last request's audit line, written at the stop though the audit writer was cancelled (the M43 exit review's M2).
check "the audit log has the large PUT, the last request" "$(python3 -I -c 'import json,sys
print(sum(1 for l in open(sys.argv[1]) if json.loads(l)["method"] == "PUT" and json.loads(l)["path"].endswith("/large")))' "$work/audit.log")" 1

# The next start replays nothing, and everything is there.
start
check "the next start replays no record" "$(grep -c 'journal replayed: 0 records' "$work/server.log")" 1
check "an open line with its time" "$(grep -c 'store .*: opened in ' "$work/server.log")" 1
count=$(aws s3api list-objects-v2 --bucket stop --query 'length(Contents)' --output text)
check "every object after the restart" "$count" 6
aws s3 cp --only-show-errors s3://stop/large "$work/large.back" 2> "$work/get.err"
got=$(md5 -q "$work/large.back" 2> /dev/null || md5sum "$work/large.back" 2> /dev/null | cut -d' ' -f1)
check "the large object whole" "$got" "$want"
[ "$got" = "$want" ] || { cat "$work/get.err"; aws s3api head-object --bucket stop --key large; }

# SIGHUP is ignored; SIGINT stops.
kill -HUP "$server"
sleep 0.5
check "SIGHUP: still serving" "$(aws s3api head-object --bucket stop --key small-1 > /dev/null 2>&1 && echo serving)" serving
check "a line: SIGHUP ignored" "$(grep -c 'SIGHUP ignored' "$work/server.log")" 1
# SIGUSR1 and SIGUSR2 too (since ceesafec 0.95.72 a subscription keeps them, CeeSafe ADR 0326; they used to end it).
kill -USR1 "$server"
kill -USR2 "$server"
sleep 0.5
check "SIGUSR1, SIGUSR2: still serving" "$(aws s3api head-object --bucket stop --key small-1 > /dev/null 2>&1 && echo serving)" serving
check "lines: SIGUSR1 and SIGUSR2 ignored" "$(grep -c 'SIGUSR[12] ignored' "$work/server.log")" 2
since=$(date +%s)
kill -INT "$server"
waitExit
check "SIGINT: exit 0" "$code" 0
check "SIGINT: stopped at once with nothing in flight ($took s)" "$([ "$took" -le 3 ] && echo prompt)" prompt
check "a line: nothing written since the last checkpoint" "$(grep -c 'stopped, nothing written since the last checkpoint' "$work/server.log")" 1

# A second SIGTERM during a drain ends it at once.
start
(aws s3api put-object --bucket stop --key large2 --body "$work/large" > /dev/null 2>&1) &
putter=$!
inFlight
since=$(date +%s)
# The second once the first is taken (the "stopping" line), while the PUT still runs: two sent back to back are
# one, as the system merges a signal pending twice.
kill -TERM "$server"
i=0
while [ $i -lt 100 ] && ! grep -q "cosmostore: stopping (SIGTERM)" "$work/server.log"; do sleep 0.02; i=$((i + 1)); done
kill -TERM "$server"
waitExit
wait "$putter" 2> /dev/null
check "a second SIGTERM: exit 1" "$code" 1
check "a second SIGTERM: at once ($took s)" "$([ "$took" -le 2 ] && echo prompt)" prompt
check "a line: stopping at once" "$(grep -c 'stopping at once (SIGTERM, the second)' "$work/server.log")" 1
start
check "after a second SIGTERM, the next start finds every object" "$(aws s3api head-object --bucket stop --key large > /dev/null 2>&1 && echo found)" found
# The PUT cut off by the second SIGTERM: absent, or whole if it was acknowledged first, never part of it.
large2="absent or whole"
if aws s3api head-object --bucket stop --key large2 > /dev/null 2>&1; then
    aws s3 cp --only-show-errors s3://stop/large2 "$work/large2.back" 2> /dev/null
    got2=$(md5 -q "$work/large2.back" 2> /dev/null || md5sum "$work/large2.back" 2> /dev/null | cut -d' ' -f1)
    [ "$got2" = "$want" ] || large2="part of it ($got2)"
fi
check "the PUT cut off by it" "$large2" "absent or whole"
kill -TERM "$server"
waitExit

# A forced drain (the M43 exit review's B8): a PUT whose body takes 40 s, SIGTERM during it. The drain gives it its
# 20 s, then cuts it off; the server says so, checkpoints and exits 0, and the PUT is not stored.
start
tools=$(cd "$(dirname "$0")" && pwd)
(python3 -I "$tools/s3_raw.py" slow-put "$AWS_ENDPOINT_URL" stop slow 400000 40 > "$work/slow.out" 2>&1) &
putter=$!
inFlight
since=$(date +%s)
kill -TERM "$server"
waitExit
wait "$putter"
check "a forced drain: exit 0" "$code" 0
check "a forced drain: ended after its 20 s, not before or long after ($took s)" "$([ "$took" -ge 19 ] && [ "$took" -le 25 ] && echo after-20)" after-20
check "a forced drain: a line says the request was cut off" "$(grep -c 'requests still in flight after 20 s were cut off' "$work/server.log")" 1
check "a forced drain: still a checkpoint" "$(grep -c 'cosmostore: stopped, a checkpoint written\|stopped, nothing written since the last checkpoint' "$work/server.log")" 1
check "a forced drain: the client's PUT was cut off" "$(cat "$work/slow.out")" "cut off"
start
check "a forced drain: the cut-off PUT is not stored" "$(aws s3api head-object --bucket stop --key slow > /dev/null 2>&1 && echo stored || echo absent)" absent
kill -TERM "$server"
waitExit

echo "stop smoke: $passed passed, $failed failed"
[ "$failed" = 0 ]
