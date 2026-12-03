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
#   RSH           the remote shell rsync uses for a remote DEST (default: ssh with SSH_KEY, host keys checked); tests
#                 set one that runs rrsync locally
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

# A remote DEST is `user@host:`, its root rrsync's restricted directory; anything else is a local directory.
case "$DEST" in
    *@*:) remote=1 ;;
    *) remote=0 ;;
esac
RSH=${RSH:-ssh -i $SSH_KEY -o BatchMode=yes -o StrictHostKeyChecking=yes}
rs() {
    if [ "$remote" -eq 1 ]; then
        rsync -e "$RSH" "$@"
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

# What is there, in one listing (rsync stops on any error, and so does this run): `complete` the copies with their
# BACKUP, `partial` the directories with a copy's name and none. Retention acts only on what this listing showed.
look() {
    rs -r --list-only --include='/*/' --include='/*/BACKUP' --exclude='*' "$root" > "$listing" 2> "$listing.err" ||
        fail "listing $DEST: $(tr '\n' ' ' < "$listing.err")"
    awk '{ print $NF }' "$listing" | python3 -c '
import re, sys
name = re.compile(r"^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{16}$")
dirs, done = set(), set()
for line in sys.stdin:
    parts = line.strip().rstrip("/").split("/")
    if len(parts) == 1 and name.match(parts[0]): dirs.add(parts[0])
    if len(parts) == 2 and parts[1] == "BACKUP" and name.match(parts[0]): done.add(parts[0])
open(sys.argv[1], "w").write("".join(n + "\n" for n in sorted(done)))
open(sys.argv[2], "w").write("".join(n + "\n" for n in sorted(dirs - done)))
' "$complete" "$partial" || fail "reading the listing of $DEST"
}
scratch=$(mktemp -d)
trap 'rm -rf "$scratch"' EXIT
listing=$scratch/listing
complete=$scratch/complete
partial=$scratch/partial
look
previous=$(grep -v "^$name\$" "$complete" | tail -1 || true)

# 2. The copy: everything but BACKUP, then BACKUP.
# The previous copy, as rrsync takes it: a leading `/` is its restricted root (it refuses `..`).
link=
if [ -n "$previous" ]; then
    if [ "$remote" -eq 1 ]; then link="--link-dest=/$previous"; else link="--link-dest=$root$previous"; fi
fi
# shellcheck disable=SC2086
rs -aH $link --exclude=/BACKUP "$BACKUP_DIR/$name/" "$root$name/" || fail "rsync of $name"
rs -a "$BACKUP_DIR/$name/BACKUP" "$root$name/BACKUP" || fail "rsync of $name/BACKUP"

# 3. Retention on the other box: the newest of each of the last KEEP_DAILY days and KEEP_WEEKLY ISO weeks.
look
kept=$(python3 -c '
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
' "$KEEP_DAILY" "$KEEP_WEEKLY" < "$complete")
echo "$kept" | grep -q "^$name\$" || fail "retention would remove the copy just made"
# Removes, by name, only what the listing showed: complete copies past retention, and copies left part way (not the
# one just made). Everything else is excluded, so never touched: an empty directory as the source, with --delete.
echo "$kept" > "$scratch/kept"
mkdir "$scratch/empty"
filters=
for d in $(grep -vxF -f "$scratch/kept" "$complete" || true) $(grep -vxF "$name" "$partial" || true); do
    filters="$filters --include=/$d/***"
done
if [ -n "$filters" ]; then
    set -f # the filters' `***` is rsync's, not the shell's
    # shellcheck disable=SC2086
    rs -r --delete $filters --exclude='*' "$scratch/empty/" "$root" || fail "retention on $DEST"
    set +f
fi

count=$(echo "$kept" | grep -c . || true)
echo "cosmostore-backup: $BOX: $name sent to $DEST in $(($(date +%s) - started)) s${previous:+, linked to $previous}; $count copies kept there"
