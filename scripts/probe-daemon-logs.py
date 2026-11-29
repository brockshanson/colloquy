#!/usr/bin/env python3
"""Exercise actual rollover and a real daemon TERM boundary; no live service."""
import os
from pathlib import Path
import http.client
import re
import socket
import struct
import subprocess
import sys
import tempfile
import time
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "lib"))
from colloquy import daemon_log

with tempfile.TemporaryDirectory(prefix="colloquy-log-") as tmp:
    root = Path(tmp)
    path = root / "rotate.log"
    logger = daemon_log.configure(str(path), max_bytes=256, backups=2)
    for i in range(100):
        daemon_log.write(logger, "rollover-positive-" + str(i) + "x" * 60)
    for h in logger.handlers: h.flush()
    files = sorted(root.glob("rotate.log*"))
    assert len(files) == 3, len(files)
    assert all(p.stat().st_size <= 256 for p in files)
    pattern = re.compile(r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z pid=\d+ ")
    assert all(pattern.match(line) for p in files for line in p.read_text().splitlines())
    path = root / "daemon.log"
    env = dict(os.environ, COLLOQUY_HOME=str(root / "store"), COLLOQUY_DB="",
               COLLOQUY_HTTP_HOST="127.0.0.1", COLLOQUY_HTTP_PORT="0",
               COLLOQUY_LOG_FILE=str(path))
    proc = subprocess.Popen([str(Path(__file__).resolve().parents[1] / "bin/colloquyd")], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        for _ in range(100):
            if path.exists() and " start" in path.read_text(): break
            if proc.poll() is not None: raise AssertionError(proc.communicate())
            time.sleep(.05)
        else: raise AssertionError("daemon did not start")
        port = int(re.search(r"listening on [^ ]*:(\d+) ", path.read_text()).group(1))
        with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
            s.sendall(b"GET /\x1b]0;PWNED\x07\x1b[31m\xe2\x80\xae\xc2\x9b HTTP/1.1\r\n"
                      b"Host: 127.0.0.1\r\n\r\n")
            s.recv(65536)
        for _ in range(100):
            if "PWNED" in path.read_text(errors="replace"): break
            time.sleep(.05)
        raw = path.read_bytes()
        assert b"PWNED" in raw, "hostile request was not logged"
        hostile = re.compile(rb"[\x00-\x08\x0b-\x1f\x7f]|\xc2[\x80-\x9f]|\xe2\x80[\xaa-\xae]|\xe2\x81[\xa6-\xa9]")
        bad = [l for l in raw.splitlines() if hostile.search(l)]
        assert not bad, ("control bytes reached the log raw", bad)
        def ask(method, target, body=None):
            data = None if body is None else body.encode("utf-8", "surrogatepass")
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            try:
                conn.request(method, target, body=data, headers=(
                    {"Content-Type": "application/json"} if body is not None else {}))
                r = conn.getresponse()
                return r.status, r.read().decode("utf-8", "replace")
            finally:
                conn.close()
        lone = '"\\ud800"'
        cases = [
            ("GET", "/peek?after_id=" + "9" * 30, None),
            ("GET", "/peek?after_id=-" + "9" * 30, None),
            ("GET", "/coolers/recent?hours=soon", None),
            ("POST", "/say", '{"sender":"p","room":"#r","body":%s}' % lone),
            ("POST", "/say", '{"sender":"p","room":"#r","body":"x\\u0000y\\udfff"}'),
            ("POST", "/mood", '{"sender":"p","mood":%s}' % lone),
            ("POST", "/at", '{"sender":"p","at":%s,"at_room":"#cooler/x"}' % lone),
            ("POST", "/iam", '{"sender":"p","kind":%s}' % lone),
            ("POST", "/iam", '{"sender":"p","kind":["x"]}'),
            ("POST", "/claim", '{"from":%s,"to":"q"}' % lone),
        ]
        wrong = []
        for method, target, body in cases:
            try:
                status, text = ask(method, target, body)
            except (http.client.HTTPException, OSError) as e:
                status, text = None, repr(e)
            if status != 400 or not text.strip():
                wrong.append((method, target, body, status, text[:80]))
        assert not wrong, ("bad input not refused with a 400", wrong)
        with socket.create_connection(("127.0.0.1", port), timeout=5) as s:
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
            s.sendall(b"GET /sky HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        assert ask("GET", "/health")[0] == 200
        time.sleep(.3)
        proc.terminate()
        out, err = proc.communicate(timeout=5)
        assert proc.returncode == 0, (proc.returncode,err)
        lines = path.read_text().splitlines()
        assert all(pattern.match(line) for line in lines)
        assert any("signal SIGTERM" in line for line in lines)
        assert any(line.endswith(" stop") for line in lines)
        assert all("pid=" + str(proc.pid) in line for line in lines)
        assert not out and not err, (len(out), err.decode(errors="replace")[:400])
        assert "Traceback" not in path.read_text(), path.read_text()[-600:]
    finally:
        if proc.poll() is None: proc.kill(); proc.wait()
    env["COLLOQUY_LOG_FILE"] = str(root / "missing-dir" / "colloquyd.log")
    proc = subprocess.Popen([str(Path(__file__).resolve().parents[1] / "bin/colloquyd")], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        time.sleep(1.0)
        assert proc.poll() is None, ("daemon died over its log file", proc.communicate())
        proc.terminate()
        out, err = proc.communicate(timeout=5)
        err = err.decode()
        assert proc.returncode == 0, (proc.returncode, err)
        assert "log file unavailable" in err and "try:" in err, err
        assert all(pattern.match(line) for line in err.splitlines()), err
        assert " start" in err and err.rstrip().endswith(" stop"), err
    finally:
        if proc.poll() is None: proc.kill(); proc.wait()
print("daemon logs: PASS (real rotation, UTC, pid, start, SIGTERM, stop, hostile request line escaped, unopenable-file fallback)")
