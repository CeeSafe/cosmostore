#!/bin/sh
# A box's nightly backup, off the box (ADR-0161 §3). Run by a timer (deploy/cosmostore-backup.timer):
#   1. the running server takes a backup (`cosmostore admin ... backup`, through the container);
#   2. it is sent to the other box with rsync. `--link-dest` names the previous copy there, so only new extents travel,
#      and the receiving side keeps one copy of each extent across its copies. `BACKUP` goes last, so a copy is
#      complete exactly when its `BACKUP` is there;
#   3. on the other box, the newest copy of each of the last KEEP_DAILY days and of the last KEEP_WEEKLY ISO weeks is
#      kept, and the rest is removed (an rsync of an empty directory with `--delete`, the kept ones excluded: the
#      receiving key may run rsync only, through rrsync);
#   4. one line on stdout, for the timer's journal. Any failure exits non-zero.
#
# usage: deploy/backup.sh <config-file>
# The config file sets, as shell variables:
#   BOX           this box's name, as the other box keeps its copies under it (`hanan`)
#   DEST          rsync's destination: `cosmobackup@<other box>:` with rrsync on the other side rooted at
#                 /data/cosmostore-copies/<BOX>, or a local directory (tests)
#   BACKUP_DIR    the server's --backup-dir, as this host sees it (`/data/cosmostore/backups`)
#   ADMIN         the command that runs `cosmostore admin` (default: `docker exec cosmostore cosmostore admin`)
#   ENDPOINT      the server, as ADMIN reaches it (default: http://127.0.0.1:9200)
#   CREDENTIALS   the credentials file, as ADMIN reads it (default: /data/cosmostore/credentials)
#   SSH_KEY       the key for DEST (default: /root/.ssh/cosmobackup); unused for a local DEST
#   KEEP_DAILY    default 7; KEEP_WEEKLY default 4
set -eu
[ $# -eq 1 ] || { echo "usage: deploy/backup.sh <config-file>" >&2; exit 2; }
. "$1"
ADMIN=${ADMIN:-docker exec cosmostore cosmostore admin}
ENDPOINT=${ENDPOINT:-http://127.0.0.1:9200}
CREDENTIALS=${CREDENTIALS:-/data/cosmostore/credentials}
SSH_KEY=${SSH_KEY:-/root/.ssh/cosmobackup}
KEEP_DAILY=${KEEP_DAILY:-7}
KEEP_WEEKLY=${KEEP_WEEKLY:-4}
: "${BOX:?}" "${DEST:?}" "${BACKUP_DIR:?}"

started=$(date +%s)
fail() { echo "cosmostore-backup: $BOX: FAILED: $*"; exit 1; }

case "$DEST" in
    *:*) remote=1 ;;
    *) remote=0 ;;
esac
rs() {
    if [ "$remote" -eq 1 ]; then
        rsync -e "ssh -i $SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=yes" "$@"
    else
        rsync "$@"
    fi
}
# The destination's root, with a trailing slash (DEST `user@host:` is rrsync's root).
case "$DEST" in
    */ | *:) root=$DEST ;;
    *) root=$DEST/ ;;
esac

# 1. The backup.
answer=$($ADMIN "$ENDPOINT" "$CREDENTIALS" backup) || fail "the server did not take a backup: $answer"
name=$(printf '%s' "$answer" | python3 -c 'import json, sys; print(json.load(sys.stdin)["name"])' 2> /dev/null || true)
[ -n "$name" ] || fail "no backup's name in the answer: $answer"
[ -f "$BACKUP_DIR/$name/BACKUP" ] || fail "$BACKUP_DIR/$name/BACKUP is not there"

# The copies already there, complete ones only (their BACKUP is there), oldest first.
list() {
    rs --list-only "$root" 2> /dev/null | awk '{ print $NF }' |
        grep -E '^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{16}$' | sort | while read -r d; do
            if rs --list-only "$root$d/BACKUP" > /dev/null 2>&1; then echo "$d"; fi
        done
}
previous=$(list | grep -v "^$name\$" | tail -1 || true)

# 2. The copy: everything but BACKUP, then BACKUP.
link=
[ -n "$previous" ] && link="--link-dest=../$previous"
# shellcheck disable=SC2086
rs -aH $link --exclude=/BACKUP "$BACKUP_DIR/$name/" "$root$name/" || fail "rsync of $name"
rs -a "$BACKUP_DIR/$name/BACKUP" "$root$name/BACKUP" || fail "rsync of $name/BACKUP"

# 3. Retention on the other box: the newest of each of the last KEEP_DAILY days and KEEP_WEEKLY ISO weeks.
kept=$(list | python3 -c '
import datetime, sys
names = sorted(l.strip() for l in sys.stdin if l.strip())
daily, weekly = int(sys.argv[1]), int(sys.argv[2])
def when(n): return datetime.datetime.strptime(n[:16], "%Y%m%dT%H%M%SZ")
keep, days, weeks = set(), [], []
for n in reversed(names):
    d = when(n).date()
    if d not in days and len(days) < daily:
        days.append(d); keep.add(n)
    w = d.isocalendar()[:2]
    if w not in weeks and len(weeks) < weekly:
        weeks.append(w); keep.add(n)
print("\n".join(sorted(keep)))
' "$KEEP_DAILY" "$KEEP_WEEKLY")
echo "$kept" | grep -q "^$name\$" || fail "retention would remove the copy just made"
empty=$(mktemp -d)
trap 'rm -rf "$empty"' EXIT
excludes=
for k in $kept; do excludes="$excludes --exclude=/$k/"; done
# Removes every other entry at the root, a copy left part way too; the kept ones are excluded, so never touched.
# shellcheck disable=SC2086
rs -r --delete $excludes "$empty/" "$root" || fail "retention on the other box"

count=$(echo "$kept" | grep -c . || true)
echo "cosmostore-backup: $BOX: $name sent to $DEST in $(($(date +%s) - started)) s${previous:+, linked to $previous}; $count copies kept there"
