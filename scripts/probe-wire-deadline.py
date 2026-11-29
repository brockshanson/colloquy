#!/usr/bin/env python3
"""probe-wire-deadline: wire.get/post keep a wall-clock deadline, and a write
that times out after it was sent says the outcome is unknown.

urllib's timeout= is a per-socket-operation inactivity
timeout, not a deadline. A daemon (or a tunnel) that drips one byte every
150 ms never trips it, so wire.get(timeout=0.3) ran for as long as the drip
lasted, where the Bash twin's `curl --max-time` would have stopped. The
checks below drip the status line, the headers and the body separately,
because a deadline that only bounds the body still hangs on the other two.

a POST that timed out after the request was sent was
reported as "failed (is colloquyd running?)". The daemon may already have
committed the note, so that hint invites a retry that posts it twice.
The stall server reads the whole request, then says nothing.

Standalone: needs only a supported Python interpreter and this checkout's lib/. It talks
to loopback listeners it owns and never touches a colloquy store or daemon.
Each check is shown red on v0.16.0 by running this file against that
tree: `git worktree add /tmp/v016 v0.16.0 && scripts/probe-wire-deadline.py
--lib /tmp/v016/lib`.

Exit 0 when every check holds, 1 otherwise.
"""
import argparse
import os
import socket
import sys
import threading
import time

ap = argparse.ArgumentParser()
ap.add_argument("--lib", default=os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "..", "lib"))
args = ap.parse_args()
sys.path.insert(0, os.path.abspath(args.lib))
os.environ.pop("COLLOQUY_FIXTURE_HTTP", None)

from colloquy import wire  # noqa: E402

TIMEOUT = 0.3
SLACK = 0.2          # acceptance: timeout + 0.2 s
DRIP = 0.15          # one byte every 150 ms
failures = 0


def ok(msg):
    print("  ok   " + msg)


def bad(msg):
    global failures
    failures += 1
    print("  FAIL " + msg)


class Listener:
    """One loopback listener; `serve(conn)` runs per connection on its own
    thread. Threads are daemons and every conn is closed when the probe
    stops, so a drip that outlives its check cannot hold the process."""

    def __init__(self, serve):
        self.sock = socket.socket()
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(8)
        self.port = self.sock.getsockname()[1]
        self.serve = serve
        self.stop = threading.Event()
        self.conns = []
        threading.Thread(target=self._accept, daemon=True).start()

    def _accept(self):
        while not self.stop.is_set():
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            self.conns.append(conn)
            threading.Thread(target=self._run, args=(conn,),
                             daemon=True).start()

    def _run(self, conn):
        try:
            self.serve(conn, self.stop)
        except OSError:
            pass
        finally:
            conn.close()

    def close(self):
        self.stop.set()
        self.sock.close()
        for c in self.conns:
            try:
                c.close()
            except OSError:
                pass


def read_request(conn):
    """Read one whole HTTP request (head + Content-Length body)."""
    data = b""
    while b"\r\n\r\n" not in data:
        chunk = conn.recv(4096)
        if not chunk:
            return data
        data += chunk
    head, _, body = data.partition(b"\r\n\r\n")
    length = 0
    for line in head.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        if name.strip().lower() == b"content-length":
            length = int(value.strip())
    while len(body) < length:
        chunk = conn.recv(4096)
        if not chunk:
            break
        body += chunk
    return head + b"\r\n\r\n" + body


def drip(conn, stop, data):
    for i in range(len(data)):
        if stop.is_set():
            return
        conn.sendall(data[i:i + 1])
        time.sleep(DRIP)


def reply(body):
    return (b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n"
            b"Content-Length: %d\r\nConnection: close\r\n\r\n" % len(body)
            + body)


# Long enough that the drip outlasts the deadline in every phase.
PEEK_BODY = b"[" + b" " * 16 + b"]"
SAY_BODY = b'{"ok":true,"id":1}'


def drip_where(where, body):
    """Serve a reply, dripping one part of it: 'status' (status line),
    'headers' (status line sent, headers dripped), or 'body'."""
    whole = reply(body)
    head_end = whole.index(b"\r\n\r\n") + 4
    status_end = whole.index(b"\r\n") + 2

    def serve(conn, stop):
        read_request(conn)
        if where == "status":
            drip(conn, stop, whole)
        elif where == "headers":
            conn.sendall(whole[:status_end])
            drip(conn, stop, whole[status_end:])
        else:
            conn.sendall(whole[:head_end])
            drip(conn, stop, whole[head_end:])
    return serve


def call(port, fn):
    os.environ["COLLOQUY_HTTP"] = "http://127.0.0.1:%d" % port
    t0 = time.monotonic()
    try:
        out, err = fn(), None
    except wire.WireError as e:
        out, err = None, e
    except Exception as e:  # a traceback escaping wire is its own failure
        out, err = None, e
    return time.monotonic() - t0, out, err


def get_peek():
    return wire.get("/peek?room=%23d&n=1", timeout=TIMEOUT)


def post_say():
    return wire.post("/say", {"room": "#d", "sender": "deadline-probe",
                              "body": "x"}, timeout=TIMEOUT)


print("probe-wire-deadline: wall-clock deadline")
for where in ("status", "headers", "body"):
    for name, fn, body in (("get", get_peek, PEEK_BODY),
                           ("post", post_say, SAY_BODY)):
        srv = Listener(drip_where(where, body))
        took, out, err = call(srv.port, fn)
        srv.close()
        label = "wire.%s, %s dripped at 1 byte/%dms" % (
            name, where, DRIP * 1000)
        if err is None:
            bad("%s: returned %r after %.2fs, wanted a timeout error"
                % (label, out, took))
        elif not isinstance(err, wire.WireError):
            bad("%s: raised %s, not WireError" % (label, type(err).__name__))
        elif took > TIMEOUT + SLACK:
            bad("%s: took %.2fs, deadline is %.1fs + %.1fs slack"
                % (label, took, TIMEOUT, SLACK))
        else:
            ok("%s: WireError after %.2fs" % (label, took))

for name, fn, body in (("get", get_peek, PEEK_BODY),
                       ("post", post_say, SAY_BODY)):
    def serve(conn, stop, body=body):
        read_request(conn)
        conn.sendall(reply(body))
    srv = Listener(serve)
    took, out, err = call(srv.port, fn)
    srv.close()
    if err is None and out == body.decode():
        ok("wire.%s, prompt reply: returned the body in %.2fs" % (name, took))
    else:
        bad("wire.%s, prompt reply: got %r / %r" % (name, out, err))

print("probe-wire-deadline: write timeout is 'outcome unknown' "
      "")


def stall(conn, stop):
    read_request(conn)
    stop.wait(5)


srv = Listener(stall)
took, out, err = call(srv.port, post_say)
url = "http://127.0.0.1:%d/say" % srv.port
srv.close()
if err is None:
    bad("stalled POST returned %r" % out)
else:
    msg = wire.fail_msg(url, "HTTP post to", err)
    hint = wire.suggestion(err, "say")
    if "is colloquyd running" in msg:
        bad("stalled POST still invites a retry: %s" % msg)
    elif "outcome unknown" not in msg:
        bad("stalled POST does not say the outcome is unknown: %s" % msg)
    else:
        ok("stalled POST: %s" % msg)
    if "peek" in hint and "doctor" not in hint:
        ok("stalled POST suggests: %s" % hint)
    else:
        bad("stalled POST suggests %r, wanted a peek before retrying" % hint)
    if getattr(err, "error_type", None) == "outcome-unknown":
        ok("stalled POST carries error_type 'outcome-unknown' for --json")
    else:
        bad("stalled POST error_type is %r, wanted 'outcome-unknown'"
            % getattr(err, "error_type", None))

srv = Listener(stall)
took, out, err = call(srv.port, get_peek)
url = "http://127.0.0.1:%d/peek" % srv.port
srv.close()
msg = wire.fail_msg(url, "HTTP read from", err) if err else repr(out)
if err is not None and "outcome unknown" not in msg:
    ok("stalled GET keeps the read wording: %s" % msg)
else:
    bad("stalled GET: %s" % msg)

s = socket.socket()
s.bind(("127.0.0.1", 0))
port = s.getsockname()[1]
s.close()
took, out, err = call(port, post_say)
url = "http://127.0.0.1:%d/say" % port
msg = wire.fail_msg(url, "HTTP post to", err) if err else repr(out)
if err is not None and msg == "HTTP post to %s failed (is colloquyd running?)" % url:
    ok("refused POST keeps the existing message: %s" % msg)
else:
    bad("refused POST: %s" % msg)
if err is not None and wire.suggestion(err, "say") == "colloquy doctor":
    ok("refused POST still suggests colloquy doctor")
else:
    bad("refused POST suggests %r" % (err and wire.suggestion(err, "say")))

print("probe-wire-deadline: %s" % ("PASS" if failures == 0
                                    else "%d FAILED" % failures))
sys.exit(1 if failures else 0)
