#!/usr/bin/env python3
"""Many concurrent ranged GETs of large objects, each answer's bytes counted against its Content-Length and compared
with the object (ADR-0153 slice 1), standard library only.

usage:
  range_check.py ENDPOINT[,ENDPOINT...] BUCKET ROUNDS WORKERS PART MODE KEY=FILE [KEY=FILE...]

Each round reads every object whole in PART-byte ranges, WORKERS ranges at once, each on its own connection, as the
CLI's downloads do. Several endpoints (a cluster's nodes) are used in turn, one for each range. MODE says how each
worker reads its answer:
  fast       1 MiB reads, as fast as they come;
  slow       64 KiB reads, 4 ms apart (about 16 MB/s for each);
  pause:S    as fast, but one worker in eight stops reading for S seconds halfway through its part;
  mixed      a third of each.

Prints a line for each short or wrong answer and, at the end,
`range check: N answers, S short, W wrong, E failed`; exits 1 if any was short, wrong or failed.
Credentials come from AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY (s3_raw.py signs).
"""
import concurrent.futures
import hashlib
import os
import random
import socket
import sys
import threading
import time
import urllib.parse

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import s3_raw  # noqa: E402

EMPTY = hashlib.sha256(b"").hexdigest()


def read_head(s):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(65536)
        if not chunk:
            raise ConnectionError(f"closed before the head ({len(data)} bytes)")
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1])
    fields = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
    return status, fields, rest


def ranged_get(endpoint, bucket, key, first, last, mode, pause):
    """One ranged GET on a connection of its own: (status, got, length, body, why) where why says how it ended."""
    try:
        s, host = s3_raw.connect(endpoint)
    except OSError as e:
        # Counted as a FAILED range, not a traceback (the M44 exit review).
        return 0, 0, -1, b"", f"connect error {e.__class__.__name__}"
    s.settimeout(120)
    target = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    headers, *_ = s3_raw.authorize("GET", host, target, {"range": f"bytes={first}-{last}"}, EMPTY)
    request = f"GET {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n"
    status, length, why = 0, -1, "whole"
    body = bytearray()
    try:
        s.sendall(request.encode())
        status, fields, rest = read_head(s)
        length = int(fields.get("content-length", "-1"))
        body += rest
        step = 65536 if mode == "slow" else 1048576
        paused = pause <= 0
        while len(body) < length:
            if not paused and len(body) >= length // 2:
                time.sleep(pause)
                paused = True
            chunk = s.recv(step)
            if not chunk:
                why = "closed"
                break
            body += chunk
            if mode == "slow":
                time.sleep(0.004)
    except socket.timeout:
        why = "client timeout"
    except OSError as e:
        why = f"error {e.__class__.__name__}"
    finally:
        s.close()
    return status, len(body), length, body, why


def main():
    endpoints, bucket = sys.argv[1].split(","), sys.argv[2]
    rounds, workers, part = int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
    mode = sys.argv[6]
    objects = []
    for arg in sys.argv[7:]:
        key, _, path = arg.partition("=")
        objects.append((key, path, os.path.getsize(path)))
    pause = float(mode.split(":")[1]) if mode.startswith("pause:") else 0.0
    counts = {"answers": 0, "short": 0, "wrong": 0, "failed": 0}
    lock = threading.Lock()
    rng = random.Random(153)

    def one(endpoint, key, path, size, first, last, m, p):
        status, got, length, body, why = ranged_get(endpoint, bucket, key, first, last, m, p)
        want = last - first + 1
        line = None
        with lock:
            counts["answers"] += 1
            if status != 206:
                counts["failed"] += 1
                line = f"FAILED {key} bytes={first}-{last} via {endpoint}: status {status}, {why}"
            elif got < length or length != want:
                counts["short"] += 1
                line = f"SHORT  {key} bytes={first}-{last} via {endpoint}: {got} of {length} bytes ({why}), {m}"
        if line is None:
            with open(path, "rb") as f:
                f.seek(first)
                if f.read(want) != bytes(body):
                    with lock:
                        counts["wrong"] += 1
                    line = f"WRONG  {key} bytes={first}-{last} via {endpoint}: its bytes differ"
        if line:
            print(line, flush=True)

    turn = 0
    started = time.time()
    with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
        for _ in range(rounds):
            jobs = []
            for key, path, size in objects:
                for first in range(0, size, part):
                    last = min(first + part, size) - 1
                    m = mode
                    if mode == "mixed":
                        m = rng.choice(["fast", "slow", "pause"])
                    p = 0.0
                    if m.startswith("pause"):
                        p = (pause or 5.0) if rng.random() < 0.125 else 0.0
                        m = "fast"
                    endpoint = endpoints[turn % len(endpoints)]
                    turn += 1
                    jobs.append(pool.submit(one, endpoint, key, path, size, first, last, m, p))
            for j in jobs:
                j.result()
    took = time.time() - started
    print(
        f"range check: {counts['answers']} answers, {counts['short']} short, {counts['wrong']} wrong, "
        f"{counts['failed']} failed ({took:.0f} s)",
        flush=True,
    )
    sys.exit(1 if counts["short"] or counts["wrong"] or counts["failed"] else 0)


if __name__ == "__main__":
    main()
