#!/usr/bin/env python3
"""a mood is capped, at write and at read.

/peek repeats the sender's mood in every row, so before the cap one 200 KB
POST /mood made a 200-row peek 40 MB for every polling client. This probe
holds the cap on every path that can write or read a mood:

  write, HTTP   POST /mood over the cap is a 4xx and the stored mood is
                unchanged; one exactly at the cap is accepted.
  write, core   core.mood refuses the same value (it is what the direct
                path, `cq_py mood`, calls).
  write, CLI    `colloquy mood <over-cap>` in direct mode exits 2 with one
                `colloquy:` line and stores nothing. This cell needs the
                bin/colloquy/cli.py half (lane L1's file); it reports
                PENDING rather than FAIL until that lands, unless --strict.
  read          a legacy over-length mood planted straight into SQLite comes
                back truncated to the cap from /peek, /sky, /mood?handle=
                and the direct-mode core reads (peek, sky, mood_of,
                mood_entry); `colloquy who`/`sky` render from those.
  size          a 200-row /peek whose sender carries a capped mood is under
                100 KB.

Every store and daemon is a fixture (temp dir, ephemeral port); nothing
reaches the live service. Run against v0.16.0 (0e3b2f5) the write and read
cells fail. Standalone: not wired into a gate list.
Usage: python3 scripts/probe-daemon-mood.py [--strict]
"""
import json
import os
import re
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "lib"))
from colloquy import core, db  # noqa: E402

CAP = getattr(core, "MAX_MOOD_CHARS", 200)
STRICT = "--strict" in sys.argv
fails, pending = [], []


def check(ok, what, cli_half=False):
    if ok:
        print("ok      " + what)
    elif cli_half and not STRICT:
        print("PENDING " + what)
        pending.append(what)
    else:
        print("FAIL    " + what)
        fails.append(what)


opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def req(port, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    r = urllib.request.Request("http://127.0.0.1:%d%s" % (port, path),
                               data=data, method=method)
    if data is not None:
        r.add_header("Content-Type", "application/json")
    try:
        with opener.open(r, timeout=10) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()


def clean_env(tmp, **extra):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("COLLOQUY_")}
    env.update(COLLOQUY_HOME=str(Path(tmp) / "store"), COLLOQUY_DB="",
               COLLOQUY_HTTP="", **extra)
    return env


huge = "m" * (200 * 1024)
legacy = "L" * 5000

with tempfile.TemporaryDirectory(prefix="colloquy-mood-") as tmp:
    log = Path(tmp) / "daemon.log"
    store = Path(tmp) / "store" / "messages.db"
    proc = subprocess.Popen(
        [sys.executable, str(ROOT / "scripts" / "fixture-leash.py"), "--",
         sys.executable, str(ROOT / "bin" / "colloquyd")],
        env=clean_env(tmp, COLLOQUY_HTTP_HOST="127.0.0.1",
                      COLLOQUY_HTTP_PORT="0", COLLOQUY_LOG_FILE=str(log)),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        port = None
        for _ in range(200):
            if log.exists():
                m = re.search(r"listening on [^ ]*:(\d+) ", log.read_text())
                if m:
                    port = int(m.group(1))
                    break
            if proc.poll() is not None:
                sys.exit("daemon exited at startup (rc %s)" % proc.returncode)
            time.sleep(0.05)
        if port is None:
            sys.exit("daemon did not report a port")

        st, _ = req(port, "POST", "/mood", {"sender": "probe", "mood": "calm"})
        check(st == 200, "positive control: a short mood is accepted (%d)" % st)
        st, body = req(port, "POST", "/mood", {"sender": "probe", "mood": huge})
        check(400 <= st < 500, "POST /mood with a 200 KB value is refused "
              "with a 4xx (got %d)" % st)
        st, body = req(port, "GET", "/mood?handle=probe")
        got = json.loads(body or b"{}").get("mood")
        check(got == "calm", "the refused write left the stored mood "
              "unchanged (%r)" % (got[:20] + "..." if got and len(got) > 20 else got))
        st, _ = req(port, "POST", "/mood",
                    {"sender": "probe", "mood": "é" * CAP})
        check(st == 200, "a mood of exactly %d characters (multi-byte) is "
              "accepted: the cap counts characters, not bytes (%d)"
              % (CAP, st))
        st, _ = req(port, "POST", "/mood",
                    {"sender": "probe", "mood": "é" * (CAP + 1)})
        check(400 <= st < 500, "one character over the cap is refused (%d)"
              % st)

        conn = db.connect(str(store))
        try:
            core.mood(conn, sender="direct", mood=huge, ts=int(time.time()))
            refused = False
        except ValueError:
            refused = True
        stored = core.mood_of(conn, handle="direct")
        check(refused and stored == "", "core.mood refuses an over-cap mood "
              "and stores nothing (refused=%s, stored %d chars)"
              % (refused, len(stored)))
        conn.close()

        cli = subprocess.run(
            [str(ROOT / "scripts" / "with-fixture.sh"), "--",
             str(ROOT / "bin" / "colloquy"), "mood", "x" * (CAP + 50)],
            env=dict(os.environ, COLLOQUY_HANDLE="probe-cli"),
            capture_output=True, text=True)
        err_lines = [l for l in cli.stderr.splitlines()
                     if l.strip() and not l.startswith("with-fixture:")]
        check(cli.returncode == 2 and err_lines
              and err_lines[0].startswith("colloquy:")
              and "Traceback" not in cli.stderr,
              "direct `colloquy mood <over-cap>` exits 2 with a colloquy: "
              "line (rc %d, stderr %r)"
              % (cli.returncode, "\n".join(err_lines)[:160]), cli_half=True)

        for _ in range(200):
            st, _ = req(port, "POST", "/say", {"sender": "legacy",
                                               "room": "#probe",
                                               "body": "row"})
            assert st == 201, st
        # Written before the cap existed: set straight in SQLite, under the
        # API, after the posts created the agents row.
        raw = sqlite3.connect(str(store))
        raw.execute("UPDATE agents SET mood = ? WHERE handle = 'legacy'",
                    (legacy,))
        raw.commit()
        raw.close()
        st, body = req(port, "GET", "/peek?room=%23probe&n=200")
        rows = json.loads(body)
        moods = {len(r[7]) for r in rows}
        check(len(rows) == 200 and moods == {CAP}, "/peek carries the "
              "legacy mood truncated to %d (lengths seen: %s)"
              % (CAP, sorted(moods)))
        check(len(body) < 100 * 1024, "a 200-row /peek with one capped mood "
              "is under 100 KB (%d bytes)" % len(body))
        st, body = req(port, "GET", "/sky")
        sky = {r[0]: r[1] for r in json.loads(body)}
        check(len(sky.get("legacy", "")) == CAP, "/sky truncates the legacy "
              "mood (%d chars)" % len(sky.get("legacy", "")))
        st, body = req(port, "GET", "/mood?handle=legacy")
        got = json.loads(body).get("mood", "")
        check(len(got) == CAP, "/mood?handle= truncates the legacy mood "
              "(%d chars)" % len(got))

        conn = db.connect(str(store))
        lens = {
            "peek": {len(r[7]) for r in core.peek(conn, room="#probe", n=5)},
            "sky": len({r[0]: r[1] for r in core.sky(conn, now=int(time.time()))}["legacy"]),
            "mood_of": len(core.mood_of(conn, handle="legacy")),
            "mood_entry": len(core.mood_entry(conn, handle="legacy")[1]),
        }
        conn.close()
        check(lens["peek"] == {CAP} and lens["sky"] == lens["mood_of"]
              == lens["mood_entry"] == CAP,
              "direct-mode core reads truncate the legacy mood (%s)" % lens)
    finally:
        proc.terminate()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            proc.kill()

if pending:
    print("probe-daemon-mood: %d cell(s) pending the cli.py half "
          "(--strict to fail on them)" % len(pending))
if fails:
    print("probe-daemon-mood: %d check(s) failed" % len(fails))
    sys.exit(1)
print("probe-daemon-mood: all checks passed"
      + (" except pending cells" if pending else ""))
