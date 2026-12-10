#!/bin/sh
# deploy/health.py against a local server and a stand-in for the mail server's transactional API (ADR-0163 §5).
# Each check is made to fail and then to clear; one mail per change, the reminder, the log's one-shot mail, a mail the
# API refuses sent again, the weekly summary, and the JSON lines.
#
# usage: deploy/health_test.sh [binary] [port]
set -u
bin=$(cd "$(dirname "${1:-out/cosmostore}")" && pwd)/$(basename "${1:-out/cosmostore}")
port=${2:-9371}
mailport=$((port + 1))
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
server=
mail=
trap 'kill -9 "$server" "$mail" 2>/dev/null; rm -rf "$work"' EXIT

export AWS_ACCESS_KEY_ID=AKIAHEALTH0000000001
export AWS_SECRET_ACCESS_KEY=health/secret/0123456789abcdefghijk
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

# The stand-in API: each POST appended to mails.jsonl; with `refuse` there, it answers errorCode 300.
cat > "$work/mailapi.py" <<'EOF'
import json, os, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
work = sys.argv[2]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        body["token"] = self.headers.get("X-Postmark-Server-Token")
        body["agent"] = self.headers.get("User-Agent")
        refused = os.path.exists(os.path.join(work, "refuse"))
        if not refused:
            with open(os.path.join(work, "mails.jsonl"), "a") as f:
                f.write(json.dumps(body) + "\n")
        reply = {"errorCode": 300, "message": "refused"} if refused else {"errorCode": 0, "messageID": "m1"}
        data = json.dumps(reply).encode()
        self.send_response(422 if refused else 200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
EOF
python3 "$work/mailapi.py" "$mailport" "$work" &
mail=$!

start() {
    : > "$work/server.log"
    "$bin" serve "$work/store" "$port" "$work/credentials" --backup-dir "$work/backups" 2>> "$work/server.log" &
    server=$!
    i=0
    while [ $i -lt 600 ] && ! grep -q "serving S3" "$work/server.log"; do sleep 0.1; i=$((i + 1)); done
}
start
aws s3 mb s3://data > /dev/null
echo hi | aws s3 cp - s3://data/x > /dev/null
"$bin" admin "http://127.0.0.1:$port" "$work/credentials" backup > /dev/null

# The peer's copy: a complete one, named now.
copyname=$(python3 -c 'import datetime; print(datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-%016x" % 7)')
mkdir -p "$work/copies/$copyname"
echo end > "$work/copies/$copyname/BACKUP"
# The backup unit's last result, and the log's new lines, as the test sets them.
echo success > "$work/unit-result"
: > "$work/injected.log"
cat > "$work/systemctl.sh" <<EOF
#!/bin/sh
cat "$work/unit-result"
EOF
cat > "$work/logs.sh" <<EOF
#!/bin/sh
echo "\$1" > "$work/since"
[ -f "$work/logs-fail" ] && { echo "Error response from daemon: No such container" >&2; exit 1; }
cat "$work/injected.log"
EOF

conf() { # conf [KEY=VALUE...]: the config, with overrides
    {
        echo "BOX=testbox"
        echo "PEER=peerbox"
        echo "ADMIN=\"$bin admin\""
        echo "ENDPOINT=http://127.0.0.1:$port"
        echo "CREDENTIALS=$work/credentials"
        echo "DATA=$work"
        echo "COPIES_DIR=$work/copies"
        echo "STATE_DIR=$work/state"
        echo "MAIL_API=http://127.0.0.1:$mailport/postmark/email"
        echo "MAIL_TOKEN=test-token"
        echo "MAIL_FROM=cosmostore-alerts@example.com"
        echo "MAIL_TO=owner@example.com"
        echo "LOGS=sh $work/logs.sh {since}"
        echo "SYSTEMCTL=sh $work/systemctl.sh"
        # The test's disk may have any free space: the disk is checked only where a case sets its threshold.
        echo "MIN_FREE_PERCENT=0"
        echo "RETRY_SECONDS=0"
        for o in "$@"; do echo "$o"; done
    } > "$work/health.conf"
}
health() { python3 -I "$here/health.py" "$work/health.conf" "$@" > "$work/run.out" 2>&1; }
mails() { [ -f "$work/mails.jsonl" ] && wc -l < "$work/mails.jsonl" | tr -d ' ' || echo 0; }
lastsubject() { tail -1 "$work/mails.jsonl" | python3 -c 'import json,sys; print(json.load(sys.stdin)["Subject"])'; }
now=$(date +%s)

conf "NOW=$now"
health
check "all well: the run succeeds" "$?" 0
check "and mails nothing" "$(mails)" 0
check "it writes a JSON line per check, NATS subjects" \
    "$(grep -c '"subject": "cosmostore.testbox.health.' "$work/state/health.jsonl")" 6
check "the log's line is an event" "$(grep -c '"check": "log".*"event": true' "$work/state/health.jsonl")" 1
# The alert bus's publisher reads the file from its saved offset: it is only appended to, and past ROTATE_BYTES
# renamed health.jsonl.1, so the inode tells the publisher which file its offset is in.
inode=$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino)' "$work/state/health.jsonl")
health
check "a second run appends: 12 lines, the same file" \
    "$(wc -l < "$work/state/health.jsonl" | tr -d ' ') $(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_ino == int(sys.argv[2]))' "$work/state/health.jsonl" "$inode")" \
    "12 True"
conf "NOW=$now" "ROTATE_BYTES=100"
health
check "past ROTATE_BYTES: the old lines in health.jsonl.1, 6 new ones" \
    "$(wc -l < "$work/state/health.jsonl.1" | tr -d ' ') $(wc -l < "$work/state/health.jsonl" | tr -d ' ')" "12 6"
conf "NOW=$now"

# The server stops: one mail; a second run, none; it starts again: cleared.
kill "$server"; wait "$server" 2> /dev/null
health
check "the server stopped: a mail" "$(mails) $(lastsubject)" "1 [cosmostore testbox] FAILING: server"
health
check "still stopped: no second mail" "$(mails)" 1
start
health
check "it answers again: cleared" "$(mails) $(lastsubject)" "2 [cosmostore testbox] cleared: server"

# The disk: a threshold above what is free.
conf "NOW=$now" "MIN_FREE_PERCENT=100"
health
check "the disk under its threshold: a mail" "$(lastsubject)" "[cosmostore testbox] FAILING: disk"
check "with the token, from and to, and its own User-Agent" "$(tail -1 "$work/mails.jsonl" | python3 -c 'import json,sys; m=json.load(sys.stdin); print(m["token"], m["From"], m["To"], m["Tag"], m["agent"])')" \
    "test-token cosmostore-alerts@example.com owner@example.com cosmostore-health cosmostore-health/1.0"
# A day later, still failing: a reminder.
conf "NOW=$((now + 25 * 3600))" "MIN_FREE_PERCENT=100" "BACKUP_MAX_HOURS=1000" "COPY_MAX_HOURS=1000"
health
check "a day later: a reminder" "$(lastsubject)" "[cosmostore testbox] still failing: disk"
conf "NOW=$((now + 25 * 3600))" "BACKUP_MAX_HOURS=1000" "COPY_MAX_HOURS=1000"
health
check "the threshold back: cleared" "$(lastsubject)" "[cosmostore testbox] cleared: disk"

# Old backups and copies: 27 hours on.
conf "NOW=$((now + 27 * 3600))"
health
check "a backup and a copy 27 h old: one mail for both" "$(lastsubject)" "[cosmostore testbox] FAILING: backup, copy"
check "naming their ages" "$(tail -1 "$work/mails.jsonl" | grep -c 'is 27.0 h old')" 1
conf "NOW=$now"
health
check "back to now: both cleared" "$(lastsubject)" "[cosmostore testbox] cleared: backup, copy"

# A failed backup run.
echo failed > "$work/unit-result"
health
check "the backup run failed: a mail" "$(lastsubject)" "[cosmostore testbox] FAILING: backup"
echo success > "$work/unit-result"
health
check "it succeeds again: cleared" "$(lastsubject)" "[cosmostore testbox] cleared: backup"

# A bad log line: mailed once, with the line; the next run, nothing.
echo "cosmostore: the journal failed (write failed, errno 5); writes are refused until a restart" > "$work/injected.log"
before=$(mails)
health
check "a bad log line: a mail" "$(lastsubject)" "[cosmostore testbox] FAILING: log"
check "with the line in it" "$(tail -1 "$work/mails.jsonl" | grep -c 'errno 5')" 1
: > "$work/injected.log"
health
check "and once only, no 'cleared'" "$(mails)" "$((before + 1))"

# The same kind of line again within a day: counted, not mailed; a client's own cut-off is not a bad line.
echo "cosmostore: the journal failed (again)" > "$work/injected.log"
health
check "the same kind again within a day: no mail" "$(mails)" "$((before + 1))"
echo "cosmostore: GET (serve) data/x ended short: 10 of 100 bytes sent: a write to the client failed" > "$work/injected.log"
health
check "a client's own cut-off: no mail" "$(mails)" "$((before + 1))"
check "the log is read from where the last run began" "$(cut -c1-4 "$work/since")" "$(date -u +%Y)"
: > "$work/injected.log"
# The log cannot be read: unknown, not ok, and no mail; a day of it, a mail.
touch "$work/logs-fail"
health
check "the log unreadable: no mail" "$(mails)" "$((before + 1))"
check "and it says unknown" "$(grep -c '"check": "log", "status": "unknown"' "$work/run.out")" 1
conf "NOW=$((now + 25 * 3600))" "BACKUP_MAX_HOURS=1000" "COPY_MAX_HOURS=1000"
health
check "unknown for a day: mailed as failing" "$(lastsubject)" "[cosmostore testbox] FAILING: log"
check "saying it cannot be told" "$(tail -1 "$work/mails.jsonl" | grep -c 'cannot be told for')" 1
rm "$work/logs-fail"
conf "NOW=$now"
health
check "the log readable again: cleared" "$(lastsubject)" "[cosmostore testbox] cleared: log"

# The API refuses: nothing recorded, so the next run mails it; the run fails, so systemd shows it.
touch "$work/refuse"
kill "$server"; wait "$server" 2> /dev/null
health
check "the API refuses: the run fails" "$?" 1
check "and no mail is recorded sent" "$(grep -c 'refused' "$work/run.out")" 1
rm "$work/refuse"
health
check "the next run mails it" "$(lastsubject)" "[cosmostore testbox] FAILING: server"
start
health

# The weekly summary.
health --summary
check "the weekly summary" "$(lastsubject)" "[cosmostore testbox] weekly: all well"
check "listing the backups and the copies" \
    "$(tail -1 "$work/mails.jsonl" | python3 -c 'import json,sys; b=json.load(sys.stdin)["TextBody"]; print("Backups here:" in b, "Copies from peerbox here:" in b)')" "True True"

# A box with no backups and no peer (kinan): CHECKS_OFF=backup,copy, no PEER. 27 h on, when both would fail, it
# mails nothing and sends four lines; the summary names the two it does not run.
conf "NOW=$((now + 27 * 3600))" "CHECKS_OFF=backup, copy" "STATE_DIR=$work/state-off"
sed -i.bak -e '/^PEER=/d' -e '/^COPIES_DIR=/d' "$work/health.conf"
before=$(mails)
health
check "backup and copy off, no PEER: the run succeeds" "$?" 0
check "and mails nothing, though both would fail" "$(mails)" "$before"
check "four lines, none for backup or copy" \
    "$(wc -l < "$work/state-off/health.jsonl" | tr -d ' ') $(grep -c '"check": "\(backup\|copy\)"' "$work/state-off/health.jsonl")" "4 0"
health --summary
check "its summary: all well, naming the two off, no copies" \
    "$(tail -1 "$work/mails.jsonl" | python3 -c 'import json,sys; m=json.load(sys.stdin); b=m["TextBody"]; print(m["Subject"], "(CHECKS_OFF): backup, copy." in b, "Copies from" in b, "\nbackup " in b)')" \
    "[cosmostore testbox] weekly: all well True False False"
# MAIL=off: the checks mail nothing, their lines still kept; the summary still mails. No MAIL_* needed for the checks.
conf "NOW=$now" "MAIL=off" "STATE_DIR=$work/state-mailoff" "MIN_FREE_PERCENT=101"
sed -i.bak -e '/^MAIL_/d' "$work/health.conf"
before=$(mails)
health
check "MAIL=off without MAIL_*: the run succeeds" "$?" 0
check "a failing check is not mailed" "$(mails)" "$before"
check "but its line is kept" "$(grep -c '"check": "disk", "status": "fail"' "$work/state-mailoff/health.jsonl")" 1
check "and the run says so" "$(grep -c 'not mailed (MAIL=off): disk' "$work/run.out")" 1
health --summary
check "the summary without MAIL_*: refused" "$? $(grep -c 'summary needs MAIL_API' "$work/run.out")" "1 1"
conf "NOW=$now" "MAIL=sometimes" "STATE_DIR=$work/state-off"
health
check "MAIL neither on nor off: refused" "$? $(grep -c 'MAIL is on or off' "$work/run.out")" "1 1"
conf "NOW=$now" "STATE_DIR=$work/state-off"
sed -i.bak -e '/^PEER=/d' "$work/health.conf"
health
check "no PEER with the copy check on: the config is refused" "$? $(grep -c 'needs PEER' "$work/run.out")" "1 1"
conf "NOW=$now" "CHECKS_OFF=backups" "STATE_DIR=$work/state-off"
health
check "CHECKS_OFF naming no check: refused" "$? $(grep -c 'not a check' "$work/run.out")" "1 1"
conf "NOW=$now" "CHECKS_OFF=server" "STATE_DIR=$work/state-off"
health
check "the server check cannot be turned off" "$?" 1

kill "$server"; wait "$server" 2> /dev/null; server=
echo "health test: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
