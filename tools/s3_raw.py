#!/usr/bin/env python3
"""A raw SigV4 S3 client for what the AWS CLI does not do (ADR-0008 tests), standard library only.

usage:
  s3_raw.py chunked-put  ENDPOINT BUCKET KEY FILE [CHUNK]   signed aws-chunked PUT (STREAMING-AWS4-HMAC-SHA256-PAYLOAD)
  s3_raw.py bad-chunk    ENDPOINT BUCKET KEY FILE           the same with one data byte changed: expects 403
  s3_raw.py abort-get    ENDPOINT BUCKET KEY BYTES          reads BYTES of a GET, then drops the connection
  s3_raw.py slow-put     ENDPOINT BUCKET KEY BYTES SECONDS  a PUT whose body takes SECONDS to send: its status, or
                                                           "cut off" when the server closes first
  s3_raw.py copy-raw     ENDPOINT BUCKET KEY SOURCE [NAME:VALUE...]
  s3_raw.py copy-head    ENDPOINT BUCKET KEY SOURCE [NAME:VALUE...]
  s3_raw.py copy-during  ENDPOINT BUCKET KEY SOURCE put:KEY|delete:KEY[?uploadId=ID] [NAME:VALUE...]
                                                            a CopyObject, its answer read whole (chunked or not):
                                                            prints its status, `chunked` or `whole`, the spaces between
                                                            its XML declaration and its element, and that element's
                                                            name, or its error code (`Error:<Code>`)
  s3_raw.py copy-abort   ENDPOINT BUCKET KEY SOURCE      a CopyObject whose client goes once its answer's head comes:
                                                            prints that head's status
  s3_raw.py timed-get    ENDPOINT BUCKET KEY SECONDS OUT  a GET read to its end, or until the connection closes or
                                                            goes SECONDS without a byte: prints its status, the body's
                                                            bytes got and its content-length, and the seconds taken;
                                                            the body goes to OUT
  s3_raw.py put-with     ENDPOINT BUCKET KEY TEXT NAME:VALUE...
                                                            a PUT of TEXT with these fields, signed (a NAME that
                                                            starts with `!` is sent unsigned, without it): prints its
                                                            status, version id and error code (`-` for none)
  s3_raw.py express      ENDPOINT KEY SECRET TOKEN METHOD PATH[?QUERY] [NAME:VALUE...]
                                                            a request signed for `s3express` (directory buckets,
                                                            ADR-0080) with KEY and SECRET (empty: the environment's)
                                                            and TOKEN in x-amz-s3session-token (empty: none): prints
                                                            its status and body
  s3_raw.py presign      ENDPOINT METHOD BUCKET KEY SECONDS [SUBRESOURCE]
                                                            prints a presigned URL (query auth, ADR-0011), with
                                                            `?SUBRESOURCE` if one is given (`quota`, ADR-0052)

Credentials come from AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY; the region is us-east-1.
"""
import datetime
import hashlib
import hmac
import os
import socket
import sys
import time
import urllib.parse

REGION = "us-east-1"


def sign(key, msg):
    return hmac.new(key, msg.encode(), hashlib.sha256).digest()


def signing_key(secret, date, service="s3"):
    k = sign(("AWS4" + secret).encode(), date)
    k = sign(k, REGION)
    k = sign(k, service)
    return sign(k, "aws4_request")


def canonical_query(query):
    pairs = urllib.parse.parse_qsl(query, keep_blank_values=True)
    return "&".join(f"{urllib.parse.quote(k, safe='-_.~')}={urllib.parse.quote(v, safe='-_.~')}" for k, v in sorted(pairs))


def authorize(method, host, path, headers, payload_hash, service="s3", access=None, secret=None, query=""):
    access = access or os.environ["AWS_ACCESS_KEY_ID"]
    secret = secret or os.environ["AWS_SECRET_ACCESS_KEY"]
    now = datetime.datetime.now(datetime.timezone.utc)
    amz_date = now.strftime("%Y%m%dT%H%M%SZ")
    date = amz_date[:8]
    headers = dict(headers)
    headers["host"] = host
    headers["x-amz-date"] = amz_date
    headers["x-amz-content-sha256"] = payload_hash
    names = sorted(headers)
    canonical = "\n".join([
        method,
        path,
        canonical_query(query),
        "".join(f"{n}:{headers[n].strip()}\n" for n in names),
        ";".join(names),
        payload_hash,
    ])
    scope = f"{date}/{REGION}/{service}/aws4_request"
    sts = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    key = signing_key(secret, date, service)
    signature = hmac.new(key, sts.encode(), hashlib.sha256).hexdigest()
    headers["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access}/{scope}, SignedHeaders={';'.join(names)}, Signature={signature}"
    )
    return headers, key, amz_date, scope, signature


def connect(endpoint):
    u = urllib.parse.urlparse(endpoint)
    return socket.create_connection((u.hostname, u.port or 80)), f"{u.hostname}:{u.port or 80}"


def read_response(s):
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1])
    fields = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
    length = int(fields.get("content-length", "0"))
    while len(rest) < length:
        chunk = s.recv(65536)
        if not chunk:
            break
        rest += chunk
    return status, fields, rest


def chunked_put(endpoint, bucket, key, path, chunk=65536, corrupt=False):
    data = open(path, "rb").read()
    s, host = connect(endpoint)
    target = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    chunks = [data[i:i + chunk] for i in range(0, len(data), chunk)] + [b""]
    sig_len = 64
    body_len = sum(len(f"{len(c):x};chunk-signature=") + sig_len + 2 + len(c) + 2 for c in chunks)
    headers = {
        "content-encoding": "aws-chunked",
        "x-amz-decoded-content-length": str(len(data)),
        "content-length": str(body_len),
    }
    headers, skey, amz_date, scope, previous = authorize(
        "PUT", host, target, headers, "STREAMING-AWS4-HMAC-SHA256-PAYLOAD")
    body = b""
    empty = hashlib.sha256(b"").hexdigest()
    for c in chunks:
        sts = "\n".join(["AWS4-HMAC-SHA256-PAYLOAD", amz_date, scope, previous, empty, hashlib.sha256(c).hexdigest()])
        previous = hmac.new(skey, sts.encode(), hashlib.sha256).hexdigest()
        body += f"{len(c):x};chunk-signature={previous}\r\n".encode() + c + b"\r\n"
    assert len(body) == body_len
    if corrupt and len(data) > 0:
        at = body.index(b"\r\n") + 2 + len(data[:chunk]) // 2
        body = body[:at] + bytes([body[at] ^ 1]) + body[at + 1:]
    request = f"PUT {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n"
    s.sendall(request.encode() + body)
    status, fields, rest = read_response(s)
    s.close()
    return status, fields.get("etag", ""), rest


def abort_get(endpoint, bucket, key, nbytes):
    s, host = connect(endpoint)
    s.settimeout(30)
    target = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    headers, *_ = authorize("GET", host, target, {}, hashlib.sha256(b"").hexdigest())
    request = f"GET {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n"
    s.sendall(request.encode())
    got = b""
    try:
        while len(got) < nbytes:
            chunk = s.recv(16384)
            if not chunk:
                break
            got += chunk
    except socket.timeout:
        pass
    s.close()
    return got[:12]


def timed_get(endpoint, bucket, key, idle, out):
    import time
    start = time.time()
    s, host = connect(endpoint)
    s.settimeout(idle)
    target = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    headers, *_ = authorize("GET", host, target, {}, hashlib.sha256(b"").hexdigest())
    request = f"GET {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n"
    s.sendall(request.encode())
    data = b""
    status, length, got = 0, -1, 0
    with open(out, "wb") as f:
        try:
            while b"\r\n\r\n" not in data:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            head, _, rest = data.partition(b"\r\n\r\n")
            lines = head.decode("latin-1").split("\r\n")
            status = int(lines[0].split()[1]) if lines and len(lines[0].split()) > 1 else 0
            fields = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
            length = int(fields.get("content-length", "-1"))
            f.write(rest)
            got = len(rest)
            while length < 0 or got < length:
                chunk = s.recv(262144)
                if not chunk:
                    break
                f.write(chunk)
                got += len(chunk)
        except (socket.timeout, OSError):
            pass
    s.close()
    return status, got, length, time.time() - start


def copy_raw(endpoint, bucket, key, source, fields):
    status, framing, spaces, element, _, _ = copy_raw_full(endpoint, bucket, key, source, fields)
    return status, framing, spaces, element


def copy_head(endpoint, bucket, key, source, fields):
    """A copy's status, framing and element, then the head's fields a client reads (ADR-0157 §1): its version id,
    its source's, its encryption, each "-" when absent; and for an <Error>, whether it names a request id."""
    status, framing, _, element, head, text = copy_raw_full(endpoint, bucket, key, source, fields)
    rid = "-"
    if "<Error>" in text:
        found = text.split("<RequestId>", 1)[1].split("</RequestId>", 1)[0] if "<RequestId>" in text else ""
        rid = "rid" if found and found == head.get("x-amz-request-id", "") else "norid"
    return (status, framing, element, head.get("x-amz-version-id", "-"),
            head.get("x-amz-copy-source-version-id", "-"), head.get("x-amz-server-side-encryption", "-"), rid)


def copy_send(endpoint, bucket, key, source, fields):
    s, host = connect(endpoint)
    # A key may end in "?<query>": an UploadPartCopy's partNumber and uploadId.
    key, _, query = key.partition("?")
    path = f"/{bucket}/{urllib.parse.quote(key)}"
    extra = {n.lower(): v for n, v in (f.split(":", 1) for f in fields)}
    extra["x-amz-copy-source"] = source
    headers, *_ = authorize("PUT", host, path, extra, hashlib.sha256(b"").hexdigest(), query=query)
    target = path + ("?" + query if query else "")
    s.sendall((f"PUT {target} HTTP/1.1\r\n" + "".join(f"{n}: {v}\r\n" for n, v in headers.items())
               + "content-length: 0\r\nconnection: close\r\n\r\n").encode())
    return s


def recv_all(s, data=b""):
    while True:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    s.close()
    return data


def raw_request(endpoint, method, bucket, key):
    """A signed request with no body (its key may end in "?<query>"): its status."""
    s, host = connect(endpoint)
    key, _, query = key.partition("?")
    path = f"/{bucket}/{urllib.parse.quote(key)}"
    headers, *_ = authorize(method, host, path, {}, hashlib.sha256(b"").hexdigest(), query=query)
    target = path + ("?" + query if query else "")
    s.sendall((f"{method} {target} HTTP/1.1\r\n" + "".join(f"{n}: {v}\r\n" for n, v in headers.items())
               + "content-length: 0\r\nconnection: close\r\n\r\n").encode())
    status, _, _ = read_response(s)
    s.close()
    return status


def copy_during(endpoint, bucket, key, source, action, fields):
    """A long copy and, once its early 200 came (so it is still running), another request (ADR-0157 §4): "put:KEY"
    writes KEY in the bucket, "delete:KEY" (with "?uploadId=..." to abort an upload) deletes. Its status and the
    copy's, and the copy's element."""
    s = copy_send(endpoint, bucket, key, source, fields)
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = s.recv(65536)
        if not chunk:
            break
        data += chunk
    verb, _, target = action.partition(":")
    if verb == "put":
        other = put_with(endpoint, bucket, target, "written during the copy", [])[0]
    else:
        other = raw_request(endpoint, "DELETE", bucket, target)
    status, framing, _, element, _, _ = parse_copy(recv_all(s, data))
    return other, status, framing, element


def copy_raw_full(endpoint, bucket, key, source, fields):
    s = copy_send(endpoint, bucket, key, source, fields)
    return parse_copy(recv_all(s))


def parse_copy(data):
    head, _, rest = data.partition(b"\r\n\r\n")
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1])
    fields_ = {l.split(":", 1)[0].lower(): l.split(":", 1)[1].strip() for l in lines[1:] if ":" in l}
    chunked = fields_.get("transfer-encoding", "").lower() == "chunked"
    body = b""
    if chunked:
        while rest:
            size_line, _, rest = rest.partition(b"\r\n")
            size = int(size_line.split(b";")[0], 16)
            if size == 0:
                break
            body += rest[:size]
            rest = rest[size + 2:]
    else:
        body = rest
    text = body.decode(errors="replace")
    declaration = '<?xml version="1.0" encoding="UTF-8"?>\n'
    after = text[len(declaration):] if text.startswith(declaration) else text
    spaces = len(after) - len(after.lstrip(" "))
    element = after.lstrip(" ").split(">", 1)[0].lstrip("<").split(" ", 1)[0]
    if element == "Error":
        element = "Error:" + after.split("<Code>", 1)[1].split("</Code>", 1)[0]
    return status, "chunked" if chunked else "whole", spaces, element, fields_, text


def copy_abort(endpoint, bucket, key, source):
    s, host = connect(endpoint)
    s.settimeout(120)
    path = f"/{bucket}/{urllib.parse.quote(key)}"
    headers, *_ = authorize("PUT", host, path, {"x-amz-copy-source": source}, hashlib.sha256(b"").hexdigest())
    s.sendall((f"PUT {path} HTTP/1.1\r\n" + "".join(f"{n}: {v}\r\n" for n, v in headers.items())
               + "content-length: 0\r\n\r\n").encode())
    data = b""
    try:
        while b"\r\n\r\n" not in data:
            chunk = s.recv(4096)
            if not chunk:
                break
            data += chunk
    except socket.timeout:
        pass
    s.close()
    first = data.split(b"\r\n", 1)[0].split()
    return int(first[1]) if len(first) > 1 else 0


def presign(endpoint, method, bucket, key, seconds, subresource=None):
    access = os.environ["AWS_ACCESS_KEY_ID"]
    secret = os.environ["AWS_SECRET_ACCESS_KEY"]
    host = urllib.parse.urlsplit(endpoint).netloc
    amz_date = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    date = amz_date[:8]
    scope = f"{date}/{REGION}/s3/aws4_request"
    path = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    params = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{access}/{scope}",
        "X-Amz-Date": amz_date,
        "X-Amz-Expires": str(seconds),
        "X-Amz-SignedHeaders": "host",
    }
    if subresource:
        params[subresource] = ""
    query = "&".join(f"{urllib.parse.quote(k, safe='~')}={urllib.parse.quote(v, safe='~')}" for k, v in sorted(params.items()))
    canonical = "\n".join([method, path, query, f"host:{host}\n", "host", "UNSIGNED-PAYLOAD"])
    sts = "\n".join(["AWS4-HMAC-SHA256", amz_date, scope, hashlib.sha256(canonical.encode()).hexdigest()])
    signature = hmac.new(signing_key(secret, date), sts.encode(), hashlib.sha256).hexdigest()
    return f"{endpoint}{path}?{query}&X-Amz-Signature={signature}"


def put_with(endpoint, bucket, key, text, fields):
    body = text.encode()
    s, host = connect(endpoint)
    path = f"/{bucket}/{urllib.parse.quote(key)}"
    pairs = [f.split(":", 1) for f in fields]
    extra = {n: v for n, v in pairs if not n.startswith("!")}
    unsigned = {n[1:]: v for n, v in pairs if n.startswith("!")}
    headers, *_ = authorize("PUT", host, path, extra, hashlib.sha256(body).hexdigest())
    headers.update(unsigned)
    headers["content-length"] = str(len(body))
    s.sendall((f"PUT {path} HTTP/1.1\r\n" + "".join(f"{n}: {v}\r\n" for n, v in headers.items())
               + "connection: close\r\n\r\n").encode() + body)
    status, got, answer = read_response(s)
    s.close()
    code = "-"
    text = answer.decode(errors="replace")
    if "<Code>" in text:
        code = text.split("<Code>", 1)[1].split("</Code>", 1)[0]
    return status, got.get("x-amz-version-id", "-"), code


def express(endpoint, access, secret, token, method, target, *fields):
    s, host = connect(endpoint)
    path, _, query = target.partition("?")
    extra = {"x-amz-s3session-token": token} if token else {}
    for f in fields:  # more headers, as name:value
        name, _, value = f.partition(":")
        extra[name.lower()] = value
    body = b"x" if method == "PUT" else b""
    headers, *_ = authorize(method, host, path, extra, hashlib.sha256(body).hexdigest(), "s3express",
                            access or None, secret or None, query)
    headers["content-length"] = str(len(body))
    s.sendall((f"{method} {target} HTTP/1.1\r\n" + "".join(f"{n}: {v}\r\n" for n, v in headers.items())
               + "connection: close\r\n\r\n").encode() + body)
    status, _, rest = read_response(s)
    s.close()
    return status, rest.decode(errors="replace")


def slow_put(endpoint, bucket, key, size, seconds):
    """A PUT of `size` bytes sent evenly over `seconds`: a request a drain must cut off when it outlasts the grace.
    Returns its status, or "cut off" when the server closed the connection first."""
    s, host = connect(endpoint)
    s.settimeout(seconds + 30)
    target = "/" + bucket + "/" + urllib.parse.quote(key, safe="/~")
    headers, *_ = authorize("PUT", host, target, {"content-length": str(size)}, "UNSIGNED-PAYLOAD")
    try:
        s.sendall((f"PUT {target} HTTP/1.1\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers.items()) + "\r\n").encode())
        step = max(1, size // max(1, int(seconds * 10)))
        sent = 0
        while sent < size:
            n = min(step, size - sent)
            s.sendall(b"x" * n)
            sent += n
            time.sleep(0.1)
        status, _, _ = read_response(s)
        return str(status)
    except (OSError, ValueError, IndexError):
        return "cut off"
    finally:
        s.close()


def main():
    cmd = sys.argv[1]
    if cmd in ("chunked-put", "bad-chunk"):
        chunk = int(sys.argv[6]) if len(sys.argv) > 6 else 65536
        status, etag, rest = chunked_put(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], chunk, cmd == "bad-chunk")
        print(status, etag)
        if status >= 300:
            print(rest.decode(errors="replace"))
    elif cmd == "presign":
        print(presign(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], int(sys.argv[6]), sys.argv[7] if len(sys.argv) > 7 else None))
    elif cmd == "put-with":
        status, version, code = put_with(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6:])
        print(status, version, code)
    elif cmd == "express":
        status, text = express(*sys.argv[2:])
        print(status, text if status < 300 else "")
    elif cmd == "copy-abort":
        print(copy_abort(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5]))
    elif cmd == "copy-raw":
        print(*copy_raw(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6:]))
    elif cmd == "copy-during":
        print(*copy_during(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7:]))
    elif cmd == "copy-head":
        print(*copy_head(sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6:]))
    elif cmd == "timed-get":
        status, got, length, took = timed_get(sys.argv[2], sys.argv[3], sys.argv[4], float(sys.argv[5]), sys.argv[6])
        print(status, got, length, "%.1f" % took)
    elif cmd == "slow-put":
        print(slow_put(sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]), float(sys.argv[6])))
    elif cmd == "abort-get":
        print(abort_get(sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])))
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
