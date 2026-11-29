#!/usr/bin/env python3
"""fake-listener.py <dir> — one loopback listener that is NOT colloquyd, for
the listener-identity cells of probe-exit-honesty and probe-doctor-matrix.

COLLOQUY_HTTP can name the wrong thing: an SSH tunnel's port, a web dev
server, a daemon that dies mid-reply, a listener that accepts and never
answers. Each connection reads its behaviour from <dir>/mode, so one
listener serves every cell:

  ssh        an SSH banner, no HTTP at all
  html       HTTP 200 text/html "<html>hi</html>" (a web dev server)
  truncated  a 200 header promising 100 bytes, then 10 and close
  stall      reads the request, then holds the connection open silently
  json       HTTP 201 application/json with the bytes of <dir>/body — a
             listener that speaks colloquyd's shape but chooses every field
             (regression-hostile's /say ack cells)

The URL (http://127.0.0.1:PORT, an ephemeral port, never 7777) is written
atomically to <dir>/url once the socket is listening.
"""
import os
import socket
import sys
import threading
import time

d = sys.argv[1]


def read_request(conn):
    conn.settimeout(2)
    data = b""
    try:
        while b"\r\n\r\n" not in data:
            chunk = conn.recv(65536)
            if not chunk:
                break
            data += chunk
    except OSError:
        pass


def serve(conn):
    with conn:
        try:
            mode = open(os.path.join(d, "mode")).read().strip()
        except OSError:
            mode = "html"
        if mode == "ssh":
            conn.sendall(b"SSH-2.0-OpenSSH_9.6\r\n")
            time.sleep(0.5)
            return
        read_request(conn)
        if mode == "stall":
            time.sleep(60)
            return
        if mode == "json":
            with open(os.path.join(d, "body"), "rb") as f:
                body = f.read()
            conn.sendall(b"HTTP/1.1 201 Created\r\nContent-Type: application/json\r\n"
                         b"Content-Length: %d\r\nConnection: close\r\n\r\n"
                         % len(body) + body)
            return
        if mode == "truncated":
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                         b"Content-Length: 100\r\nConnection: close\r\n\r\n"
                         b'[[1,"2026-')
            return
        body = b"<html>hi</html>"
        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n"
                     b"Content-Length: %d\r\nConnection: close\r\n\r\n"
                     % len(body) + body)


s = socket.socket()
s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
s.bind(("127.0.0.1", 0))
s.listen(32)
with open(os.path.join(d, "url.tmp"), "w") as f:
    f.write("http://127.0.0.1:%d\n" % s.getsockname()[1])
os.rename(os.path.join(d, "url.tmp"), os.path.join(d, "url"))
while True:
    c, _ = s.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
