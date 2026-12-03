#!/usr/bin/env python3
"""A box's health checks, mailed to the owner (ADR-0163). Run by cosmostore-health.timer every 15 minutes:

    python3 -I health.py <config>              the checks; a mail when one changes, and every REMIND_HOURS while failing
    python3 -I health.py <config> --summary    the weekly summary: every check's state, the backups, the copies

The checks:
  server   the stats answer through the container within 10 s
  journal  the stats say the journal has not failed
  backup   the newest backup is under BACKUP_MAX_HOURS old, and the last backup run ended in success
  copy     the newest complete copy received from PEER is under COPY_MAX_HOURS old (a peer that stopped sending)
  disk     DATA has at least MIN_FREE_PERCENT free
  log      no bad line in the server's log since the last run; mailed once with the lines, never "cleared"

Each result is also a JSON line, {"subject": "cosmostore.<box>.health.<check>", "box", "check", "status", "detail",
"at"}, printed and appended to STATE_DIR/health.jsonl: the shape a NATS publisher would send (ADR-0163 §2).

The mail goes through the mail server's transactional API (Postmark's: POST MAIL_API with X-Postmark-Server-Token). A
mail the API does not take leaves the state as it was, so the next run sends it again. Exit status 0 unless the run
itself failed (a bad config); a failing check is not a failing run.

The config is KEY=VALUE lines (# comments, values optionally quoted):
  BOX, PEER                   this box and the one whose copies it keeps
  ADMIN                       the command that runs `cosmostore admin` (default: docker exec cosmostore cosmostore admin)
  ENDPOINT, CREDENTIALS       as ADMIN reaches the server
  DATA                        the volume to watch (default /data)
  COPIES_DIR                  default /data/cosmostore-copies/<PEER>
  BACKUP_UNIT                 default cosmostore-backup.service
  BACKUP_MAX_HOURS, COPY_MAX_HOURS (26), MIN_FREE_PERCENT (15), REMIND_HOURS (24)
  MAIL_API, MAIL_TOKEN, MAIL_FROM, MAIL_TO
  STATE_DIR                   default /var/lib/cosmostore-health
  LOGS                        the command that prints the server's log since {since} (RFC 3339)
                              (default: docker logs --since {since} cosmostore)
  SYSTEMCTL                   default systemctl (tests set a stand-in)
  NOW                         Unix seconds, for tests; default the clock
"""
import datetime, json, os, re, shlex, subprocess, sys, time, urllib.error, urllib.request

BAD_LINES = [
    "cosmostore: the journal failed",
    "cosmostore: maintenance failed: ",
    "cosmostore: a backup failed: ",
    " ended short: ",
    "cosmostore: a replica was refused",
]
CHECKS = ["server", "journal", "backup", "copy", "disk", "log"]
COPY_NAME = re.compile(r"^(\d{8}T\d{6}Z)-[0-9a-f]{16}$")


def read_config(path):
    conf = {}
    with open(path) as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, value = line.split("=", 1)
            value = value.strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            conf[key.strip()] = value
    for key in ["BOX", "PEER", "ENDPOINT", "CREDENTIALS", "MAIL_API", "MAIL_TOKEN", "MAIL_FROM", "MAIL_TO"]:
        if not conf.get(key):
            sys.exit("health: the config needs %s" % key)
    conf.setdefault("ADMIN", "docker exec cosmostore cosmostore admin")
    conf.setdefault("DATA", "/data")
    conf.setdefault("COPIES_DIR", "/data/cosmostore-copies/" + conf["PEER"])
    conf.setdefault("BACKUP_UNIT", "cosmostore-backup.service")
    conf.setdefault("STATE_DIR", "/var/lib/cosmostore-health")
    conf.setdefault("LOGS", "docker logs --since {since} cosmostore")
    conf.setdefault("SYSTEMCTL", "systemctl")
    return conf


def number(conf, key, default):
    try:
        return float(conf.get(key, default))
    except ValueError:
        sys.exit("health: %s is not a number" % key)


def now_of(conf):
    return float(conf["NOW"]) if conf.get("NOW") else time.time()


def iso(t):
    return datetime.datetime.fromtimestamp(t, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def hours(seconds):
    return "%.1f h" % (seconds / 3600.0)


def run(command, timeout):
    return subprocess.run(command, capture_output=True, text=True, timeout=timeout)


def stats_of(conf):
    """The server's stats, or the reason there are none."""
    try:
        out = run(shlex.split(conf["ADMIN"]) + [conf["ENDPOINT"], conf["CREDENTIALS"], "stats"], 10)
    except subprocess.TimeoutExpired:
        return None, "no answer within 10 s"
    except OSError as e:
        return None, "cannot run the admin command: %s" % e
    if out.returncode != 0:
        return None, (out.stderr or out.stdout).strip()[:300] or "exit status %d" % out.returncode
    try:
        return json.loads(out.stdout), None
    except ValueError:
        return None, "the stats are not JSON"


def backup_unit_result(conf):
    """`success`, or what the last run of the backup's unit ended in."""
    try:
        out = run(shlex.split(conf["SYSTEMCTL"]) + ["show", conf["BACKUP_UNIT"], "-p", "Result", "--value"], 10)
        return out.stdout.strip() or "unknown"
    except (OSError, subprocess.TimeoutExpired) as e:
        return "unknown (%s)" % e


def newest_copy(conf):
    """The newest complete copy received from the peer: (name, its time), or None."""
    try:
        names = sorted(os.listdir(conf["COPIES_DIR"]))
    except OSError:
        return None
    for name in reversed(names):
        m = COPY_NAME.match(name)
        if m and os.path.isfile(os.path.join(conf["COPIES_DIR"], name, "BACKUP")):
            t = datetime.datetime.strptime(m.group(1), "%Y%m%dT%H%M%SZ").replace(tzinfo=datetime.timezone.utc)
            return name, t.timestamp()
    return None


def check_all(conf, state, now):
    """Each check's (status, detail); `unknown` when it cannot be told (the journal while the server is down)."""
    results = {}
    stats, why = stats_of(conf)
    results["server"] = ("ok", "the stats answer") if stats is not None else ("fail", "the server: " + why)
    if stats is None:
        results["journal"] = ("unknown", "the server does not answer")
    elif stats.get("journalFailed"):
        results["journal"] = ("fail", "the journal has failed: the store refuses writes until a restart")
    else:
        results["journal"] = ("ok", "the journal has not failed")

    max_backup = number(conf, "BACKUP_MAX_HOURS", 26) * 3600
    unit = backup_unit_result(conf)
    if stats is None:
        results["backup"] = ("unknown", "the server does not answer")
    elif not stats.get("backupDir"):
        results["backup"] = ("fail", "the server takes no backups (no --backup-dir)")
    elif not stats.get("lastBackup"):
        results["backup"] = ("fail", "no backup yet")
    else:
        last = stats["lastBackup"]
        age = now - last.get("takenMillis", 0) / 1000.0
        if age > max_backup:
            results["backup"] = ("fail", "the last backup, %s, is %s old" % (last.get("name"), hours(age)))
        elif not unit.startswith("success"):
            results["backup"] = ("fail", "the last backup run ended in %s (journalctl -u %s)" % (unit, conf["BACKUP_UNIT"]))
        else:
            results["backup"] = ("ok", "the last backup, %s, is %s old" % (last.get("name"), hours(age)))

    max_copy = number(conf, "COPY_MAX_HOURS", 26) * 3600
    copy = newest_copy(conf)
    if copy is None:
        results["copy"] = ("fail", "no complete copy from %s in %s" % (conf["PEER"], conf["COPIES_DIR"]))
    elif now - copy[1] > max_copy:
        results["copy"] = ("fail", "the newest copy from %s, %s, is %s old" % (conf["PEER"], copy[0], hours(now - copy[1])))
    else:
        results["copy"] = ("ok", "the newest copy from %s, %s, is %s old" % (conf["PEER"], copy[0], hours(now - copy[1])))

    try:
        v = os.statvfs(conf["DATA"])
        free = 100.0 * v.f_bavail / v.f_blocks if v.f_blocks else 0.0
        need = number(conf, "MIN_FREE_PERCENT", 15)
        detail = "%s has %.1f %% free (%.0f GB)" % (conf["DATA"], free, v.f_bavail * v.f_frsize / 1e9)
        results["disk"] = ("ok" if free >= need else "fail", detail + ("" if free >= need else ", under %g %%" % need))
    except OSError as e:
        results["disk"] = ("fail", "%s cannot be looked at: %s" % (conf["DATA"], e))

    since = state.get("logsSince") or iso(now - 900)
    try:
        out = run(shlex.split(conf["LOGS"].replace("{since}", since)), 30)
        text = out.stdout + out.stderr
        bad = [l for l in text.splitlines() if any(b in l for b in BAD_LINES)]
        if bad:
            results["log"] = ("fail", "%d bad line(s) since %s:\n%s" % (len(bad), since, "\n".join(bad[-20:])))
        else:
            results["log"] = ("ok", "no bad line since %s" % since)
    except (OSError, subprocess.TimeoutExpired) as e:
        results["log"] = ("unknown", "the log cannot be read: %s" % e)
    return results


def send_mail(conf, subject, body):
    """True if the API took it (errorCode 0)."""
    message = json.dumps({"From": conf["MAIL_FROM"], "To": conf["MAIL_TO"], "Subject": subject, "TextBody": body,
                          "Tag": "cosmostore-health"}).encode()
    request = urllib.request.Request(conf["MAIL_API"], data=message, method="POST", headers={
        "X-Postmark-Server-Token": conf["MAIL_TOKEN"], "Content-Type": "application/json", "Accept": "application/json",
        # cee-proxy, in front of the mail server, refuses Python's default User-Agent as a bot's.
        "User-Agent": "cosmostore-health/1.0"})
    try:
        with urllib.request.urlopen(request, timeout=30) as answer:
            reply = json.loads(answer.read() or b"{}")
    except urllib.error.HTTPError as e:
        # The API answers a refusal with a 4xx and its reason in the body.
        try:
            reply = json.loads(e.read() or b"{}")
        except ValueError:
            reply = {}
        print("health: the mail API refused it (HTTP %d): %s" % (e.code, reply or e.reason))
        return False
    except (urllib.error.URLError, OSError, ValueError) as e:
        print("health: the mail was not sent: %s" % e)
        return False
    if reply.get("errorCode", reply.get("ErrorCode", -1)) != 0:
        print("health: the mail API refused it: %s" % reply)
        return False
    print("health: mailed %r, message %s" % (subject, reply.get("messageID", reply.get("MessageID"))))
    return True


def load_state(conf):
    try:
        with open(os.path.join(conf["STATE_DIR"], "state.json")) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {"checks": {}}


def save_state(conf, state):
    os.makedirs(conf["STATE_DIR"], mode=0o700, exist_ok=True)
    path = os.path.join(conf["STATE_DIR"], "state.json")
    with open(path + ".tmp", "w") as f:
        json.dump(state, f, indent=1, sort_keys=True)
        f.flush()
        os.fsync(f.fileno())
    os.replace(path + ".tmp", path)


def record(conf, results, now):
    """The results as JSON lines: printed, and kept in STATE_DIR/health.jsonl (its last 2000 lines)."""
    lines = []
    for check in CHECKS:
        status, detail = results[check]
        lines.append(json.dumps({"subject": "cosmostore.%s.health.%s" % (conf["BOX"], check), "box": conf["BOX"],
                                 "check": check, "status": status, "detail": detail, "at": iso(now)}))
    for line in lines:
        print(line)
    path = os.path.join(conf["STATE_DIR"], "health.jsonl")
    try:
        with open(path) as f:
            kept = f.read().splitlines()[-(2000 - len(lines)):]
    except OSError:
        kept = []
    os.makedirs(conf["STATE_DIR"], mode=0o700, exist_ok=True)
    with open(path, "w") as f:
        f.write("\n".join(kept + lines) + "\n")


def checks(conf):
    now = now_of(conf)
    state = load_state(conf)
    results = check_all(conf, state, now)
    record(conf, results, now)
    remind = number(conf, "REMIND_HOURS", 24) * 3600
    failing, cleared, reminders = [], [], []
    for check in CHECKS:
        status, detail = results[check]
        if status == "unknown":
            continue
        before = state["checks"].get(check, {"status": "ok"})
        if check == "log":
            if status == "fail":
                failing.append(check)
            continue
        if status == "fail" and before["status"] != "fail":
            failing.append(check)
        elif status == "fail" and now - before.get("mailed", 0) >= remind:
            reminders.append(check)
        elif status == "ok" and before["status"] == "fail":
            cleared.append(check)
    changed = failing + reminders + cleared
    if changed:
        parts = []
        if failing:
            parts.append("FAILING: " + ", ".join(failing))
        if reminders:
            parts.append("still failing: " + ", ".join(reminders))
        if cleared:
            parts.append("cleared: " + ", ".join(cleared))
        subject = "[cosmostore %s] %s" % (conf["BOX"], "; ".join(parts))
        body = ["cosmostore on %s, %s." % (conf["BOX"], iso(now)), ""]
        for check in changed:
            status, detail = results[check]
            word = "cleared" if check in cleared else ("still failing" if check in reminders else "FAILING")
            body.append("%s: %s\n  %s" % (check, word, detail.replace("\n", "\n  ")))
        body += ["", "Every check now:"]
        for check in CHECKS:
            status, detail = results[check]
            body.append("  %-8s %-7s %s" % (check, status, detail.split("\n")[0]))
        if not send_mail(conf, subject, "\n".join(body) + "\n"):
            # Nothing recorded: the next run finds the same changes and mails them. The log's lines too.
            return 0
    for check in CHECKS:
        status, detail = results[check]
        if status == "unknown" or check == "log":
            continue
        entry = state["checks"].get(check, {"status": "ok"})
        if check in changed:
            entry["mailed"] = now
        if status != entry["status"]:
            entry["since"] = now
        entry["status"] = status
        state["checks"][check] = entry
    if results["log"][0] != "unknown":
        state["logsSince"] = iso(now)
    save_state(conf, state)
    return 0


def summary(conf):
    now = now_of(conf)
    state = load_state(conf)
    results = check_all(conf, dict(state, logsSince=iso(now - 7 * 86400)), now)
    failing = [c for c in CHECKS if results[c][0] == "fail"]
    subject = "[cosmostore %s] weekly: %s" % (conf["BOX"], "all well" if not failing else "FAILING: " + ", ".join(failing))
    body = ["cosmostore on %s, the week to %s." % (conf["BOX"], iso(now)), ""]
    for check in CHECKS:
        status, detail = results[check]
        body.append("%-8s %-7s %s" % (check, status, detail.replace("\n", "\n" + " " * 17)))
    try:
        out = run(shlex.split(conf["ADMIN"]) + [conf["ENDPOINT"], conf["CREDENTIALS"], "backups"], 30)
        backups = json.loads(out.stdout).get("backups", [])
        body += ["", "Backups here:"] + ["  %s (%s extents)" % (b["name"], b["extents"]) for b in backups]
    except (OSError, ValueError, subprocess.TimeoutExpired):
        body += ["", "Backups here: the server did not list them."]
    try:
        copies = sorted(n for n in os.listdir(conf["COPIES_DIR"]) if COPY_NAME.match(n))
        body += ["", "Copies from %s here:" % conf["PEER"]] + ["  " + n for n in copies]
    except OSError:
        body += ["", "Copies from %s: none here." % conf["PEER"]]
    return 0 if send_mail(conf, subject, "\n".join(body) + "\n") else 1


def main():
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--summary"):
        sys.exit("usage: health.py <config> [--summary]")
    conf = read_config(sys.argv[1])
    return summary(conf) if len(sys.argv) == 3 else checks(conf)


if __name__ == "__main__":
    sys.exit(main())
