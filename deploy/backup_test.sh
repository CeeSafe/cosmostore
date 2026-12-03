#!/bin/sh
# deploy/backup.sh against a local server, a local directory standing for the other box (ADR-0161 §5):
#   - a run sends the backup whole, BACKUP last; the copy restores and checks clean;
#   - a second run links the extents both copies hold (one inode), and sends only the new ones;
#   - retention keeps the newest of each of the last 7 days and 4 ISO weeks, and removes the rest, a copy left part
#     way (no BACKUP) too;
#   - a server that is not there fails the run with a line, and changes nothing there.
# Needs rsync 3 (macOS's openrsync lacks --link-dest's behaviour here: Homebrew's rsync is used when it is there).
#
# usage: deploy/backup_test.sh [binary] [port]
set -u
bin=$(cd "$(dirname "${1:-out/cosmostore}")" && pwd)/$(basename "${1:-out/cosmostore}")
port=${2:-9361}
here=$(cd "$(dirname "$0")" && pwd)
[ -x /opt/homebrew/bin/rsync ] && PATH=/opt/homebrew/bin:$PATH && export PATH
work=$(mktemp -d)
server=
trap 'kill -9 "$server" 2>/dev/null; rm -rf "$work"' EXIT

export AWS_ACCESS_KEY_ID=AKIABACKUPSHIP000001
export AWS_SECRET_ACCESS_KEY=ship/secret/0123456789abcdefghijkl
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

: > "$work/server.log"
"$bin" serve "$work/store" "$port" "$work/credentials" --backup-dir "$work/backups" 2>> "$work/server.log" &
server=$!
i=0
while [ $i -lt 600 ] && ! grep -q "serving S3" "$work/server.log"; do sleep 0.1; i=$((i + 1)); done

mkdir -p "$work/other"
cat > "$work/backup.conf" <<EOF
BOX=testbox
DEST=$work/other/testbox
BACKUP_DIR=$work/backups
ADMIN="$bin admin"
ENDPOINT=http://127.0.0.1:$port
CREDENTIALS=$work/credentials
EOF
mkdir -p "$work/other/testbox"

aws s3 mb s3://data > /dev/null
for i in 1 2 3; do head -c 200000 /dev/urandom | aws s3 cp - "s3://data/big$i" > /dev/null; done
echo small | aws s3 cp - s3://data/small > /dev/null

sh "$here/backup.sh" "$work/backup.conf" > "$work/run1.out" 2>&1
check "a run succeeds" "$?" 0
check "and says so in one line" "$(grep -c '^cosmostore-backup: testbox: .* sent to ' "$work/run1.out")" 1
first=$(ls "$work/other/testbox" | head -1)
check "the copy is there, BACKUP last" "$([ -f "$work/other/testbox/$first/BACKUP" ] && echo yes)" yes
"$bin" restore "$work/other/testbox/$first" "$work/restored" > "$work/restore.out" 2>&1
check "the copy restores and checks clean" "$?" 0

# The first copy's extents, held by links of their own: retention keeps one copy a day, so the second run removes
# the first copy, and its extents must still be the second's.
mkdir -p "$work/firstextents"
for f in "$work/other/testbox/$first/extents/"*; do ln "$f" "$work/firstextents/"; done
head -c 200000 /dev/urandom | aws s3 cp - s3://data/big4 > /dev/null
sleep 1.1 # a backup's name has its second
sh "$here/backup.sh" "$work/backup.conf" > "$work/run2.out" 2>&1
check "a second run succeeds" "$?" 0
check "linked to the first" "$(grep -c "linked to $first" "$work/run2.out")" 1
second=$(ls "$work/other/testbox" | sort | tail -1)
shared=$(python3 -c '
import os, sys
a, b = sys.argv[1], sys.argv[2]
names = set(os.listdir(a)) & set(os.listdir(b))
print(sum(1 for n in names if os.stat(os.path.join(a, n)).st_ino == os.stat(os.path.join(b, n)).st_ino), len(os.listdir(b)) - len(names))
' "$work/firstextents" "$work/other/testbox/$second/extents")
check "the extents both hold are one file there; big4's are new" "$shared" "$(ls "$work/firstextents" | wc -l | tr -d ' ') $(($(ls "$work/other/testbox/$second/extents" | wc -l) - $(ls "$work/firstextents" | wc -l)))"
check "one copy a day: the first is gone" "$([ -d "$work/other/testbox/$first" ] && echo there || echo gone)" gone

# Retention: copies dated over the last 60 days (one a day), plus one left part way.
python3 - "$work/other/testbox" "$work/other/testbox/$second/BACKUP" <<'EOF'
import datetime, os, shutil, sys
root, manifest = sys.argv[1], sys.argv[2]
today = datetime.datetime.now(datetime.timezone.utc).replace(hour=1, minute=0, second=0, microsecond=0)
for d in range(1, 61):
    name = (today - datetime.timedelta(days=d)).strftime("%Y%m%dT%H%M%SZ") + "-%016x" % d
    os.makedirs(os.path.join(root, name))
    shutil.copy(manifest, os.path.join(root, name, "BACKUP"))
os.makedirs(os.path.join(root, "20200101T000000Z-00000000000000ff"))  # part way: no BACKUP
EOF
sleep 1.1
sh "$here/backup.sh" "$work/backup.conf" > "$work/run3.out" 2>&1
check "a third run succeeds" "$?" 0
left=$(ls "$work/other/testbox" | wc -l | tr -d ' ')
days=$(ls "$work/other/testbox" | cut -c1-8 | sort -u | wc -l | tr -d ' ')
check "7 days and up to 4 more weeks are kept" "$([ "$left" -le 11 ] && [ "$left" -ge 8 ] && echo ok || echo "$left")" ok
check "one copy a day" "$days" "$left"
check "the part-way copy is gone" "$([ -d "$work/other/testbox/20200101T000000Z-00000000000000ff" ] && echo there || echo gone)" gone
check "the newest is kept" "$(ls "$work/other/testbox" | sort | tail -1 | cut -c1-16)" "$(sed -n 's/.*cosmostore-backup: testbox: \([0-9TZ]*\)-.*/\1/p' "$work/run3.out")"

# Through rrsync, as on the boxes: a remote DEST whose "ssh" runs rrsync rooted at the copies' directory, as the
# receiving box's authorized_keys does. Two runs: the second links to the first (rrsync refuses `..` in --link-dest).
# rrsync runs /usr/bin/rsync, which on macOS is openrsync: a copy of it runs the rsync 3 this test uses.
sed "s#^RSYNC = .*#RSYNC = '$(command -v rsync)'#" "$(command -v rrsync)" > "$work/rrsync"
mkdir -p "$work/other2/testbox"
cat > "$work/fakessh.sh" <<EOF
#!/bin/sh
# rsync runs: \$RSH [-l user] host command...
while [ "\$1" = "-l" ]; do shift 2; done
shift
SSH_ORIGINAL_COMMAND="\$*" exec python3 "$work/rrsync" "$work/other2/testbox"
EOF
sed -e "s#^DEST=.*#DEST=cosmobackup@localhost:#" "$work/backup.conf" > "$work/backup-rrsync.conf"
echo "RSH=\"sh $work/fakessh.sh\"" >> "$work/backup-rrsync.conf"
sleep 1.1 # a backup with nothing new in the same second would have the last one's name
sh "$here/backup.sh" "$work/backup-rrsync.conf" > "$work/rr1.out" 2>&1
check "through rrsync, a run succeeds" "$?" 0
sleep 1.1
sh "$here/backup.sh" "$work/backup-rrsync.conf" > "$work/rr2.out" 2>&1
check "and a second, linked to the first" "$? $(grep -c 'linked to ' "$work/rr2.out")" "0 1"
[ -s "$work/rr2.out" ] && sed -n 1,3p "$work/rr2.out" | grep FAILED

kill "$server"
wait "$server" 2> /dev/null
server=
before=$(ls "$work/other/testbox" | wc -l)
sh "$here/backup.sh" "$work/backup.conf" > "$work/run4.out" 2>&1
check "a server not there fails the run" "$?" 1
check "with a line" "$(grep -c '^cosmostore-backup: testbox: FAILED' "$work/run4.out")" 1
check "and nothing there changes" "$(ls "$work/other/testbox" | wc -l)" "$before"

echo "backup test: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
