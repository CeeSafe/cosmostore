#!/usr/bin/env python3
"""A TCP proxy that can stall: a peer that stops sending mid-answer (ADR-0142 §2).

    stall_proxy.py <listen port> <target port> <flag file>

Forwards every connection on 127.0.0.1:<listen port> to 127.0.0.1:<target port>, both ways.

- A connection opened while <flag file> exists stalls: its answer (target to client) is forwarded for 1 MiB (or as
  many bytes as the file holds, as a decimal number), then no more bytes of it are sent. The connection stays open,
  and silent.
- A connection opened before the flag is never stalled. That includes the shards' own long-lived traffic, so a stall
  reaches the reads it is meant for, not the raft messages that keep a shard's leader.
- Once the flag file is gone, a connection that dropped bytes is closed at its next bytes, since its stream is no
  longer whole.
"""
import os
import socket
import sys
import threading

STALL_AFTER = 1 << 20


def allowance(flag):
    try:
        text = open(flag).read().strip()
        return int(text) if text else STALL_AFTER
    except (OSError, ValueError):
        return STALL_AFTER


def pipe(src, dst, flag, answer):
    sent_since_flag = 0
    dropped = False
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            stalling = answer and os.path.exists(flag)
            if dropped and not stalling:
                break
            if stalling:
                room = allowance(flag) - sent_since_flag
                if room <= 0:
                    # Stalled: read on so the target is not held by a full buffer, send nothing.
                    dropped = True
                    continue
                if len(data) > room:
                    data = data[:room]
                    dropped = True
                sent_since_flag += len(data)
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass


def serve(listen_port, target_port, flag):
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", listen_port))
    server.listen(128)
    while True:
        client, _ = server.accept()
        try:
            target = socket.create_connection(("127.0.0.1", target_port))
        except OSError:
            client.close()
            continue
        threading.Thread(target=pipe, args=(client, target, flag, False), daemon=True).start()
        # Only a connection opened while the flag exists may stall.
        threading.Thread(target=pipe, args=(target, client, flag, os.path.exists(flag)), daemon=True).start()


if __name__ == "__main__":
    serve(int(sys.argv[1]), int(sys.argv[2]), sys.argv[3])
