#!/usr/bin/env python3
"""idle and slow clients must not exhaust colloquyd's fds.

Before the fix the request handler had no socket timeout, so each idle TCP
connection held a thread and an fd forever. Under launchd's 256-fd soft
limit, ~250 idle clients (any local account or tunnel peer) left the daemon
unable to accept, and /health stopped answering: every agent went deaf,
because hooks fail open.

This probe starts a fixture daemon (own temp store, ephemeral port, never
the live service) with RLIMIT_NOFILE=256, opens 300 idle connections, and
asserts:

  1. once the per-connection timeout has elapsed, /health answers within
     2 s, and the daemon has closed the idle sockets it accepted;
  2. a client that dribbles its request line one byte at a time (each byte
     inside the idle timeout) is still cut off by the whole-request
     deadline;
  3. a slow but valid client, whose pauses stay inside the idle timeout,
     still gets its 200.

Run against v0.16.0 (0e3b2f5) it fails at (1): /health never answers.
Standalone: not wired into a gate list (the integrator does that).
Usage: python3 scripts/probe-daemon-idle.py [--quick] [path/to/colloquyd]
(--quick skips the ~45 s dribble check.)
"""
import os
import re
import resource
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_ARGS = [a for a in sys.argv[1:] if not a.startswith("--")]
DAEMON = Path(_ARGS[0]) if _ARGS else ROOT / "bin" / "colloquyd"
# Mirrors colloquyd's _IDLE_TIMEOUT_S / _REQUEST_DEADLINE_S. The probe reads
# them from the daemon source when present so a retune does not silently
# leave the probe waiting the wrong amount; on a pre-fix daemon (no
# constants) it uses the values the fix ships with.
IDLE, DEADLINE = 10.0, 30.0
src = DAEMON.read_text()
m = re.search(r"^_IDLE_TIMEOUT_S = ([0-9.]+)", src, re.M)
if m:
    IDLE = float(m.group(1))
m = re.search(r"^_REQUEST_DEADLINE_S = ([0-9.]+)", src, re.M)
if m:
    DEADLINE = float(m.group(1))

N_IDLE = 300
FD_LIMIT = 256

fails = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what)
    if not ok:
        fails.append(what)


def health(port, timeout):
    """One GET /health; returns the status line or the error it met."""
    try:
        with socket.create_connection(("127.0.0.1", port), timeout=timeout) as s:
            s.settimeout(timeout)
            s.sendall(b"GET /health HTTP/1.0\r\nHost: 127.0.0.1\r\n\r\n")
            data = b""
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
            return data.split(b"\r\n", 1)[0].decode("latin-1")
    except OSError as e:
        return "error: %s" % type(e).__name__


def limit_fds():
    resource.setrlimit(resource.RLIMIT_NOFILE, (FD_LIMIT, FD_LIMIT))


# The probe itself holds 300+ sockets; raise its own soft limit.
soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
want = 2048 if hard == resource.RLIM_INFINITY else min(2048, hard)
if soft < want:
    resource.setrlimit(resource.RLIMIT_NOFILE, (want, hard))

with tempfile.TemporaryDirectory(prefix="colloquy-idle-") as tmp:
    log = Path(tmp) / "daemon.log"
    env = dict(os.environ, COLLOQUY_HOME=str(Path(tmp) / "store"),
               COLLOQUY_DB="", COLLOQUY_HTTP="",
               COLLOQUY_HTTP_HOST="127.0.0.1", COLLOQUY_HTTP_PORT="0",
               COLLOQUY_LOG_FILE=str(log))
    proc = subprocess.Popen([sys.executable, str(ROOT / "scripts" / "fixture-leash.py"), "--",
                             sys.executable, str(DAEMON)], env=env,
                            stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, preexec_fn=limit_fds)
    idle = []
    try:
        port = None
        for _ in range(200):
            if log.exists():
                mm = re.search(r"listening on [^ ]*:(\d+) ", log.read_text())
                if mm:
                    port = int(mm.group(1))
                    break
            if proc.poll() is not None:
                sys.exit("daemon exited at startup (rc %s)" % proc.returncode)
            time.sleep(0.05)
        if port is None:
            sys.exit("daemon did not report a port")
        check(health(port, 2).endswith("200 OK"), "positive control: /health "
              "answers before the flood")

        # (1) The flood. Sequential connects with a short timeout: the
        # listen backlog is small (5), and a connect completes in the kernel
        # before the daemon accepts it, so going flat out overflows the
        # backlog and macOS answers with a reset. A miss therefore backs off
        # and retries; only a run of misses (the daemon has stopped
        # accepting because it is out of fds) ends the flood.
        t0 = time.monotonic()
        misses = 0
        while len(idle) < N_IDLE and misses < 20:
            s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            s.settimeout(0.5)
            try:
                s.connect(("127.0.0.1", port))
            except OSError:
                s.close()
                misses += 1
                time.sleep(0.05)
                continue
            misses = 0
            idle.append(s)
        print("     %d idle connections open after %.1f s"
              % (len(idle), time.monotonic() - t0))
        during = health(port, 2)
        print("     /health during the flood: %s" % during)
        check(len(idle) >= FD_LIMIT - 32 or not during.endswith("200 OK"),
              "the flood reached the daemon's fd limit (%d open, /health %r)"
              % (len(idle), during))
        time.sleep(max(0.0, IDLE + 1.5 - (time.monotonic() - t0)))
        t1 = time.monotonic()
        after = "never"
        while time.monotonic() - t1 < IDLE + 4:
            after = health(port, 2)
            if after.endswith("200 OK"):
                break
        waited = time.monotonic() - t1
        check(after.endswith("200 OK") and waited <= 2.0,
              "/health answers within 2 s once the idle timeout has elapsed "
              "(got %r after %.1f s)" % (after, waited))

        closed = 0
        for s in idle:
            try:
                s.setblocking(True)
                s.settimeout(0.05)
                if s.recv(1) == b"":
                    closed += 1
            except (ConnectionResetError, BrokenPipeError):
                closed += 1
            except OSError:
                pass
        check(closed >= FD_LIMIT - 32, "the daemon closed the idle sockets "
              "it accepted (%d of %d closed)" % (closed, len(idle)))
        for s in idle:
            s.close()
        idle = []

        try:
            with socket.create_connection(("127.0.0.1", port), timeout=10) as s:
                for part in (b"GET /health HTTP/1.0\r\n",
                             b"Host: 127.0.0.1\r\n", b"\r\n"):
                    s.sendall(part)
                    time.sleep(min(2.0, IDLE / 3))
                slow = s.recv(4096).split(b"\r\n", 1)[0].decode("latin-1")
        except OSError as e:
            slow = "error: %s" % type(e).__name__
        check(slow.endswith("200 OK"), "a slow but valid client still "
              "succeeds (%r)" % slow)

        # (2) Dribbler: a byte every IDLE/2 s never trips the idle timeout;
        # only the whole-request deadline can end it.
        if "--quick" not in sys.argv:
            line = b"GET /health?" + b"x" * 4096
            start = time.monotonic()
            cut = None
            try:
                with socket.create_connection(("127.0.0.1", port)) as s:
                    s.settimeout(IDLE)
                    for i in range(len(line)):
                        s.sendall(line[i:i + 1])
                        if time.monotonic() - start > DEADLINE + IDLE + 5:
                            break
                        try:
                            s.settimeout(IDLE / 2)
                            if s.recv(1, socket.MSG_PEEK) == b"":
                                cut = time.monotonic() - start
                                break
                        except socket.timeout:
                            pass
                        except OSError:
                            cut = time.monotonic() - start
                            break
            except OSError:
                cut = time.monotonic() - start
            check(cut is not None and cut <= DEADLINE + IDLE,
                  "a dribbling client is cut off by the whole-request "
                  "deadline (%s)" % ("after %.1f s" % cut if cut else
                                     "still connected"))
    finally:
        for s in idle:
            s.close()
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()

if fails:
    print("probe-daemon-idle: %d check(s) failed" % len(fails))
    sys.exit(1)
print("probe-daemon-idle: all checks passed")
