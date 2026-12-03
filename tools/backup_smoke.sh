#!/bin/sh
# Backups of a running `serve` (ADR-0161), with the AWS CLI and `cosmostore admin`:
#   - PUTs, small (inline) and large (extents), keep going while a backup is taken;
#   - every object acknowledged before the backup began is in it: restored into a new directory
#     (`cosmostore restore`, which checks it as fsck does), served, and read back byte for byte;
#   - a write after the restore changes the restored store, not the backup;
#   - `backups` lists it; `--backup-keep 2` keeps the newest two;
#   - only the credentials file's first key takes a backup; without --backup-dir it is NotImplemented.
#
# usage: tools/backup_smoke.sh [binary] [port]
set -u
bin=$(cd "$(dirname "${1:-out/cosmostore}")" && pwd)/$(basename "${1:-out/cosmostore}")
port=${2:-9351}
port2=$((port + 1))
work=$(mktemp -d)
server=
restored=
writer=
trap 'kill -9 "$server" "$restored" "$writer" 2>/dev/null; rm -rf "$work"' EXIT

export AWS_ACCESS_KEY_ID=AKIABACKUPSMOKE00001
export AWS_SECRET_ACCESS_KEY=backup/secret/0123456789abcdefghij
export AWS_DEFAULT_REGION=us-east-1
export AWS_EC2_METADATA_DISABLED=true
export AWS_ENDPOINT_URL="http://127.0.0.1:$port"
{
    echo "$AWS_ACCESS_KEY_ID $AWS_SECRET_ACCESS_KEY"
    echo "AKIABACKUPSMOKE00002 second/secret/0123456789abcdefghij"
} > "$work/credentials"
echo "AKIABACKUPSMOKE00002 second/secret/0123456789abcdefghij" > "$work/second"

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

md5of() { md5 -q "$1" 2> /dev/null || md5sum "$1" | cut -d' ' -f1; }

# start <dir> <port> <log> [options...]: starts a server; its pid in `started`.
start() {
    dir=$1
    p=$2
    log=$3
    shift 3
    : > "$log"
    "$bin" serve "$dir" "$p" "$work/credentials" --maintain-seconds 1 "$@" 2>> "$log" &
    started=$!
    i=0
    while [ $i -lt 600 ]; do
        grep -q "serving S3" "$log" && return 0
        sleep 0.1
        i=$((i + 1))
    done
    echo "backup smoke: a server did not start"
    cat "$log"
    exit 1
}

admin() { "$bin" admin "http://127.0.0.1:$port" "$work/credentials" "$@"; }

start "$work/store" "$port" "$work/server.log" --backup-dir "$work/backups" --backup-keep 2
server=$started
aws s3 mb s3://data > /dev/null
mkdir -p "$work/objects"
# Before the backup: 20 small objects and 4 of 3 MB, each with its MD5.
for i in $(seq 1 20); do
    echo "small object $i" > "$work/objects/s$i"
    aws s3api put-object --bucket data --key "s$i" --body "$work/objects/s$i" > /dev/null
done
for i in 1 2 3 4; do
    head -c 3145728 /dev/urandom > "$work/objects/l$i"
    aws s3api put-object --bucket data --key "l$i" --body "$work/objects/l$i" > /dev/null
done
# A delete before the backup: the key is not in it.
aws s3api delete-object --bucket data --key s20 > /dev/null

# Writes go on while the backup is taken: overwrites of l1 and s1, deletes of l2 and s2, new keys w<i>.
(
    i=0
    while [ $i -lt 40 ]; do
        head -c 1048576 /dev/urandom | aws s3 cp - "s3://data/w$i" > /dev/null 2>&1
        i=$((i + 1))
    done
) &
writer=$!
sleep 0.3
head -c 2097152 /dev/urandom > "$work/l1-new"
aws s3api put-object --bucket data --key l1 --body "$work/l1-new" > /dev/null &
replacer=$!
aws s3api delete-object --bucket data --key l2 > /dev/null &
deleter=$!
admin backup > "$work/backup.json" 2> "$work/backup.err"
check "a backup is taken while writes go on" "$?" 0
wait "$writer" "$replacer" "$deleter"
writer=
name=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["name"])' "$work/backup.json" 2> /dev/null)
check "it answers its name" "$(echo "$name" | grep -cE '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{16}$')" 1
check "and logs a line" "$(grep -c "cosmostore: backup $name" "$work/server.log")" 1
# The stats a box's health checks read (ADR-0163 §1).
stat() { admin stats | python3 -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }
check "stats: the journal has not failed" "$(stat 'd["journalFailed"]')" False
check "stats: backups are on" "$(stat 'd["backupDir"]')" True
check "stats: the last backup is it" "$(stat 'd["lastBackup"]["name"]')" "$name"
check "backups lists it" "$(admin backups | python3 -c 'import json,sys; print([b["name"] for b in json.load(sys.stdin)["backups"]])')" "['$name']"

# Only the first key, and one at a time is checked by the store's tests.
"$bin" admin "http://127.0.0.1:$port" "$work/second" backup > /dev/null 2> "$work/denied.err"
check "another key may not take one" "$(grep -c AccessDenied "$work/denied.err")" 1

# Restored into a new directory, checked, served on another port.
"$bin" restore "$work/backups/$name" "$work/restored" > "$work/restore.out" 2>&1
check "restore checks it as fsck does" "$?" 0
check "and says what it did" "$(grep -c '^restored ' "$work/restore.out")" 1
check "fsck finds no problem" "$(grep -c 'problems 0, orphan extents 0' "$work/restore.out")" 1
start "$work/restored" "$port2" "$work/restored.log"
restored=$started
export AWS_ENDPOINT_URL="http://127.0.0.1:$port2"
same=0
for i in $(seq 1 19); do
    aws s3api get-object --bucket data --key "s$i" "$work/got" > /dev/null 2>&1
    [ "$(md5of "$work/got")" = "$(md5of "$work/objects/s$i")" ] && same=$((same + 1))
done
check "every small object acknowledged before the backup reads back" "$same" 19
same=0
for i in 3 4; do
    aws s3api get-object --bucket data --key "l$i" "$work/got" > /dev/null 2>&1
    [ "$(md5of "$work/got")" = "$(md5of "$work/objects/l$i")" ] && same=$((same + 1))
done
check "and every large one untouched since" "$same" 2
# l1 and l2 changed during the backup: each holds its old or its new state, never anything else.
aws s3api get-object --bucket data --key l1 "$work/got" > /dev/null 2>&1
got=$(md5of "$work/got")
check "a key replaced during it holds a whole version" \
    "$([ "$got" = "$(md5of "$work/objects/l1")" ] || [ "$got" = "$(md5of "$work/l1-new")" ] && echo whole)" whole
check "a key deleted before it is not in it" \
    "$(aws s3api head-object --bucket data --key s20 > /dev/null 2>&1 && echo there || echo gone)" gone
# A write to the restored store does not change the backup: restored again, it is not there.
echo after | aws s3 cp - s3://data/after-restore > /dev/null
"$bin" restore "$work/backups/$name" "$work/restored-2" > /dev/null 2>&1
check "restored again, it opens" "$?" 0
kill "$restored"
wait "$restored" 2> /dev/null
start "$work/restored-2" "$port2" "$work/restored-2.log"
restored=$started
check "the backup is as it was" \
    "$(aws s3api head-object --bucket data --key after-restore > /dev/null 2>&1 && echo changed || echo unchanged)" unchanged
kill "$restored"
wait "$restored" 2> /dev/null
restored=
"$bin" restore "$work/backups/$name" "$work/restored-2" > /dev/null 2> "$work/again.err"
check "restore refuses a directory that exists" "$(grep -c 'exists already' "$work/again.err")" 1
export AWS_ENDPOINT_URL="http://127.0.0.1:$port"

# Two more: the newest two are kept.
echo one | aws s3 cp - s3://data/k1 > /dev/null
admin backup > /dev/null 2>&1
echo two | aws s3 cp - s3://data/k2 > /dev/null
admin backup > /dev/null 2>&1
check "the newest two are kept" "$(admin backups | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["backups"]))')" 2
check "the first is gone" "$([ -d "$work/backups/$name" ] && echo there || echo gone)" gone
kill "$server"
wait "$server" 2> /dev/null

# Without --backup-dir: NotImplemented.
start "$work/store" "$port" "$work/server.log"
server=$started
admin backup > /dev/null 2> "$work/none.err"
check "without --backup-dir it is NotImplemented" "$(grep -c NotImplemented "$work/none.err")" 1
check "and the stats say so" "$(stat '(d["backupDir"], d["lastBackup"])')" "(False, None)"
kill "$server"
wait "$server" 2> /dev/null
server=

echo "backup smoke: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
