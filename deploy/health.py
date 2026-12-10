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
"at"} (the log's with "event": true), printed and appended to STATE_DIR/health.jsonl, which the alert bus's
publisher on the box sends on (ADR-0163 §2; zatca-deploy ops/alerts).

The mail goes through the mail server's transactional API (Postmark's: POST MAIL_API with X-Postmark-Server-Token). A
mail the API does not take leaves the state as it was, so the next run sends it again. Exit status 0 unless the run
itself failed (a bad config); a failing check is not a failing run.

The config is KEY=VALUE lines (# comments, values optionally quoted):
  BOX, PEER                   this box and the one whose copies it keeps (PEER needed only with the copy check)
  CHECKS_OFF                  checks not run on this box, comma-separated: e.g. `backup,copy` on a box that takes no
                              backups and keeps no one's copies. Not run means no line, no mail, nothing on the bus;
                              the weekly summary names them. The server check cannot be turned off.
  ADMIN                       the command that runs `cosmostore admin` (default: docker exec cosmostore cosmostore admin)
  ENDPOINT, CREDENTIALS       as ADMIN reaches the server
  DATA                        the volume to watch (default /data)
  COPIES_DIR                  default /data/cosmostore-copies/<PEER>
  BACKUP_UNIT                 default cosmostore-backup.service
  BACKUP_MAX_HOURS, COPY_MAX_HOURS (26), MIN_FREE_PERCENT (15), REMIND_HOURS (24)
  MAIL                        on (default) or off: off, the checks mail nothing and only their JSON lines tell, for a
                              box whose alert bus notifier mails them (zatca-deploy ops/alerts). The weekly summary
                              still mails.
  MAIL_API, MAIL_TOKEN, MAIL_FROM, MAIL_TO   needed with MAIL=on, and for the summary
  STATE_DIR                   default /var/lib/cosmostore-health
  LOGS                        the command that prints the server's log since {since} (RFC 3339)
                              (default: docker logs --since {since} cosmostore)
  ROTATE_BYTES                health.jsonl is renamed health.jsonl.1 past this size (default 2 MB)
  SYSTEMCTL                   default systemctl (tests set a stand-in)
  NOW                         Unix seconds, for tests; default the clock
"""
import datetime, json, os, re, shlex, subprocess, sys, time, urllib.error, urllib.request

# The log's bad lines, by name. A GET cut short by its own client (a write or the last flush to the client failed) is
# the client's doing, not the store's, and is left out (the M49 exit review).
BAD_LINES = [
    ("journal", "cosmostore: the journal failed"),
    ("maintenance", "cosmostore: maintenance failed: "),
    ("backup", "cosmostore: a backup failed: "),
    ("ended-short", " ended short: "),
    ("replica-refused", "cosmostore: a replica was refused"),
]
CLIENT_SIDE = ["a write to the client failed", "the last flush to the client failed"]
CHECKS = ["server", "journal", "backup", "copy", "disk", "log"]
MAIL_KEYS = ["MAIL_API", "MAIL_TOKEN", "MAIL_FROM", "MAIL_TO"]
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
    off = [c.strip() for c in conf.get("CHECKS_OFF", "").split(",") if c.strip()]
    for check in off:
        if check not in CHECKS:
            sys.exit("health: CHECKS_OFF names %s, which is not a check (%s)" % (check, ", ".join(CHECKS)))
    if "server" in off:
        sys.exit("health: the server check cannot be turned off")
    conf["CHECKS"] = [c for c in CHECKS if c not in off]
    conf.setdefault("MAIL", "on")
    if conf["MAIL"] not in ("on", "off"):
        sys.exit("health: MAIL is on or off")
    needed = ["BOX", "ENDPOINT", "CREDENTIALS"] + (MAIL_KEYS if conf["MAIL"] == "on" else [])
    for key in needed + (["PEER"] if "copy" in conf["CHECKS"] else []):
        if not conf.get(key):
            sys.exit("health: the config needs %s" % key)
    conf.setdefault("ADMIN", "docker exec cosmostore cosmostore admin")
    conf.setdefault("DATA", "/data")
    if conf.get("PEER"):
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
    return subprocess.run(command, capture_output=True, text=True, errors="replace", timeout=timeout)


def stats_of(conf):
    """The server's stats, or the reason there are none. Tried a second time after RETRY_SECONDS (5): one slow answer
    under load is not a failing server (the M49 exit review)."""
    stats, why = stats_once(conf)
    if stats is None:
        time.sleep(number(conf, "RETRY_SECONDS", 5))
        stats, why = stats_once(conf)
    return stats, why


def stats_once(conf):
    try:
        out = run(shlex.split(conf["ADMIN"]) + [conf["ENDPOINT"], conf["CREDENTIALS"], "stats"], 10)
    except subprocess.TimeoutExpired:
        return None, "no answer within 10 s"
    except OSError as e:
        return None, "cannot run the admin command: %s" % e
    if out.returncode != 0:
        return None, (out.stderr or out.stdout).strip()[:300] or "exit status %d" % out.returncode
    try:
        stats = json.loads(out.stdout)
    except ValueError:
        return None, "the stats are not JSON"
    if not isinstance(stats, dict):
        return None, "the stats are not a JSON object"
    return stats, None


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
    """Each check's (status, detail); `unknown` when it cannot be told (the journal while the server is down). A check
    that raises anything is `unknown` with the error, so one bad value never stops the others or the mail."""
    results = {}
    try:
        check_into(conf, state, now, results)
    except Exception as e:  # noqa: a guard, by design
        for check in conf["CHECKS"]:
            results.setdefault(check, ("unknown", "the check raised %s: %s" % (type(e).__name__, e)))
    results.setdefault("logsRead", None)
    return results


def check_into(conf, state, now, results):
    stats, why = stats_of(conf)
    results["server"] = ("ok", "the stats answer") if stats is not None else ("fail", "the server: " + why)
    if stats is None:
        results["journal"] = ("unknown", "the server does not answer")
    elif stats.get("journalFailed") is None:
        results["journal"] = ("unknown", "the server cannot tell")
    elif stats.get("journalFailed"):
        results["journal"] = ("fail", "the journal has failed: the store refuses writes until a restart")
    else:
        results["journal"] = ("ok", "the journal has not failed")

    if "backup" in conf["CHECKS"]:
        check_backup(conf, stats, now, results)
    if "copy" in conf["CHECKS"]:
        check_copy(conf, now, results)

    try:
        v = os.statvfs(conf["DATA"])
        free = 100.0 * v.f_bavail / v.f_blocks if v.f_blocks else 0.0
        need = number(conf, "MIN_FREE_PERCENT", 15)
        detail = "%s has %.1f %% free (%.0f GB)" % (conf["DATA"], free, v.f_bavail * v.f_frsize / 1e9)
        results["disk"] = ("ok" if free >= need else "fail", detail + ("" if free >= need else ", under %g %%" % need))
    except OSError as e:
        results["disk"] = ("fail", "%s cannot be looked at: %s" % (conf["DATA"], e))

    started = now_of(conf)
    since = state.get("logsSince") or iso(now - 900)
    try:
        out = run(shlex.split(conf["LOGS"].replace("{since}", since)), 30)
        if out.returncode != 0:
            # The log could not be read: not "no bad line" (the M49 exit review).
            results["log"] = ("unknown", "the log cannot be read: %s" % ((out.stderr or out.stdout).strip()[:300]
                                                                         or "exit status %d" % out.returncode))
        else:
            hits = {}
            for line in (out.stdout + out.stderr).splitlines():
                if any(c in line for c in CLIENT_SIDE):
                    continue
                for name, pattern in BAD_LINES:
                    if pattern in line:
                        hits.setdefault(name, []).append(line)
                        break
            results["log"] = ("fail", hits) if hits else ("ok", "no bad line since %s" % since)
    except (OSError, subprocess.TimeoutExpired) as e:
        results["log"] = ("unknown", "the log cannot be read: %s" % e)
    # The next run reads from when this one began to read: a line is never lost, at most read twice.
    results["logsRead"] = started
    return results


def check_backup(conf, stats, now, results):
    max_backup = number(conf, "BACKUP_MAX_HOURS", 26) * 3600
    unit = backup_unit_result(conf)
    if stats is None:
        results["backup"] = ("unknown", "the server does not answer")
    elif not stats.get("backupDir"):
        results["backup"] = ("fail", "the server takes no backups (no --backup-dir)")
    elif stats.get("lastBackupError"):
        results["backup"] = ("fail", "the server: " + str(stats["lastBackupError"]))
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


def check_copy(conf, now, results):
    max_copy = number(conf, "COPY_MAX_HOURS", 26) * 3600
    copy = newest_copy(conf)
    if copy is None:
        results["copy"] = ("fail", "no complete copy from %s in %s" % (conf["PEER"], conf["COPIES_DIR"]))
    elif now - copy[1] > max_copy:
        results["copy"] = ("fail", "the newest copy from %s, %s, is %s old" % (conf["PEER"], copy[0], hours(now - copy[1])))
    else:
        results["copy"] = ("ok", "the newest copy from %s, %s, is %s old" % (conf["PEER"], copy[0], hours(now - copy[1])))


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
    """The results as JSON lines: printed, and appended to STATE_DIR/health.jsonl, the file the alert bus's publisher
    sends from its saved offset (zatca-deploy ops/alerts). Only ever appended to; past ROTATE_BYTES (2 MB, some two
    months) it is renamed health.jsonl.1, which the publisher finishes by its inode before it starts the new file.
    The log check's line is an event ("event": true): bad lines seen in this run, not a state that later clears."""
    lines = []
    for check in conf["CHECKS"]:
        status, detail = results[check]
        line = {"subject": "cosmostore.%s.health.%s" % (conf["BOX"], check), "box": conf["BOX"], "check": check,
                "status": status, "detail": detail, "at": iso(now)}
        if check == "log":
            line["event"] = True
        lines.append(json.dumps(line))
    for line in lines:
        print(line)
    os.makedirs(conf["STATE_DIR"], mode=0o700, exist_ok=True)
    path = os.path.join(conf["STATE_DIR"], "health.jsonl")
    try:
        if os.path.getsize(path) > number(conf, "ROTATE_BYTES", 2 * 1024 * 1024):
            os.replace(path, path + ".1")
    except OSError:
        pass
    with open(path, "a") as f:
        f.write("".join(line + "\n" for line in lines))


def log_detail(hits):
    """A log failure's detail: each kind's count and its last lines."""
    if isinstance(hits, str):
        return hits
    out = []
    for name, lines in sorted(hits.items()):
        out.append("%s: %d line(s), the last:" % (name, len(lines)))
        out += ["  " + l for l in lines[-5:]]
    return "\n".join(out)


def checks(conf):
    now = now_of(conf)
    state = load_state(conf)
    state.setdefault("checks", {})
    state.setdefault("logMailed", {})
    results = check_all(conf, state, now)
    remind = number(conf, "REMIND_HOURS", 24) * 3600
    # A check that cannot be told for REMIND_HOURS is mailed as failing (the M49 exit review): an alert that cannot
    # run is itself a problem.
    for check in conf["CHECKS"]:
        status, detail = results[check]
        entry = state["checks"].get(check, {"status": "ok"})
        if status == "unknown":
            since = entry.get("unknownSince", now)
            if now - since >= remind:
                results[check] = ("fail", "cannot be told for %s: %s" % (hours(now - since), detail))
    # The log: each kind mailed at most once per REMIND_HOURS, with its count (the M49 exit review); the others are
    # counted until they are.
    log_mail = {}
    if results["log"][0] == "fail" and not isinstance(results["log"][1], str):
        for name, lines in results["log"][1].items():
            quiet = state.get("logQuiet", {}).get(name, 0)
            if now - state["logMailed"].get(name, 0) >= remind:
                log_mail[name] = lines if not quiet else lines + ["(and %d more since the last mail of these)" % quiet]
            else:
                state.setdefault("logQuiet", {})[name] = quiet + len(lines)
    try:
        record(conf, {c: (results[c][0], log_detail(results[c][1])) for c in conf["CHECKS"]}, now)
    except OSError as e:
        # The record is not the alert: a full disk must still be mailed (the M49 exit review).
        print("health: the JSON lines were not kept: %s" % e)
    failing, cleared, reminders = [], [], []
    for check in conf["CHECKS"]:
        status, detail = results[check]
        if status == "unknown":
            continue
        before = state["checks"].get(check, {"status": "ok"})
        if check == "log" and not isinstance(detail, str):
            # Bad lines: mailed by kind (above), never "cleared".
            if log_mail:
                failing.append(check)
            continue
        if check == "log" and status == "ok":
            # No bad line: nothing to clear, unless the log could not be told before.
            if before.get("status") == "fail":
                cleared.append(check)
            continue
        if status == "fail" and before["status"] != "fail":
            failing.append(check)
        elif status == "fail" and now - before.get("mailed", 0) >= remind:
            reminders.append(check)
        elif status == "ok" and before["status"] == "fail":
            cleared.append(check)
    changed = failing + reminders + cleared
    if changed and conf["MAIL"] == "off":
        print("health: not mailed (MAIL=off): %s" % ", ".join(changed))
    elif changed:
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
            if check == "log" and not isinstance(detail, str):
                detail = log_detail(log_mail)
            word = "cleared" if check in cleared else ("still failing" if check in reminders else "FAILING")
            body.append("%s: %s\n  %s" % (check, word, detail.replace("\n", "\n  ")))
        body += ["", "Every check now:"]
        for check in conf["CHECKS"]:
            status, detail = results[check]
            body.append("  %-8s %-7s %s" % (check, status, log_detail(detail).split("\n")[0]))
        if not send_mail(conf, subject, "\n".join(body) + "\n"):
            # Nothing recorded: the next run finds the same changes and mails them, the log's lines too. The run
            # fails, so the timer's unit shows it (the M49 exit review).
            return 1
    for check in conf["CHECKS"]:
        status, detail = results[check]
        entry = state["checks"].get(check, {"status": "ok"})
        if status == "unknown":
            entry.setdefault("unknownSince", now)
            state["checks"][check] = entry
            continue
        entry.pop("unknownSince", None)
        if check == "log" and not isinstance(detail, str):
            state["checks"][check] = entry
            continue
        if check in changed:
            entry["mailed"] = now
        if status != entry["status"]:
            entry["since"] = now
        entry["status"] = status
        state["checks"][check] = entry
    for name in log_mail:
        state["logMailed"][name] = now
        state.get("logQuiet", {}).pop(name, None)
    if results["log"][0] != "unknown" and results.get("logsRead") is not None:
        state["logsSince"] = iso(results["logsRead"])
    save_state(conf, state)
    return 0


def summary(conf):
    for key in MAIL_KEYS:
        if not conf.get(key):
            sys.exit("health: the summary needs %s" % key)
    now = now_of(conf)
    state = load_state(conf)
    results = check_all(conf, dict(state, logsSince=iso(now - 7 * 86400)), now)
    failing = [c for c in conf["CHECKS"] if results[c][0] == "fail"]
    subject = "[cosmostore %s] weekly: %s" % (conf["BOX"], "all well" if not failing else "FAILING: " + ", ".join(failing))
    body = ["cosmostore on %s, the week to %s." % (conf["BOX"], iso(now)), ""]
    for check in conf["CHECKS"]:
        status, detail = results[check]
        body.append("%-8s %-7s %s" % (check, status, log_detail(detail).replace("\n", "\n" + " " * 17)))
    try:
        out = run(shlex.split(conf["ADMIN"]) + [conf["ENDPOINT"], conf["CREDENTIALS"], "backups"], 30)
        backups = json.loads(out.stdout).get("backups", [])
        body += ["", "Backups here:"] + ["  %s (%s extents)" % (b.get("name"), b.get("extents")) for b in backups]
    except (OSError, ValueError, AttributeError, subprocess.TimeoutExpired):
        body += ["", "Backups here: the server did not list them."]
    if "copy" in conf["CHECKS"]:
        try:
            copies = sorted(n for n in os.listdir(conf["COPIES_DIR"]) if COPY_NAME.match(n))
            body += ["", "Copies from %s here:" % conf["PEER"]]
            for n in copies:
                taken = datetime.datetime.strptime(n[:16], "%Y%m%dT%H%M%SZ").replace(tzinfo=datetime.timezone.utc)
                body.append("  %s (%s old)" % (n, hours(now - taken.timestamp())))
        except OSError:
            body += ["", "Copies from %s: none here." % conf["PEER"]]
    off = [c for c in CHECKS if c not in conf["CHECKS"]]
    if off:
        body += ["", "Turned off on this box (CHECKS_OFF): %s." % ", ".join(off)]
    return 0 if send_mail(conf, subject, "\n".join(body) + "\n") else 1


def main():
    if len(sys.argv) not in (2, 3) or (len(sys.argv) == 3 and sys.argv[2] != "--summary"):
        sys.exit("usage: health.py <config> [--summary]")
    conf = read_config(sys.argv[1])
    return summary(conf) if len(sys.argv) == 3 else checks(conf)


if __name__ == "__main__":
    sys.exit(main())
