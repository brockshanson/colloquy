#!/usr/bin/env python3
"""Regression probe for the state-machine audit.

docs/state-machines.md names each machine, its invariants and its
transitions; every cell here holds one reachable invalid state found by
that audit. House rule (regression-hostile): a check does not count until it
is shown to fail against the known-bad state, so each cell first proves the
hazard exists (the KNOWN-BAD line) and then that the fixed path avoids it.

  A  digest cursor ahead of the store (HTTP and direct): reseeded with a
     warning, and the next post is delivered.
  B  digest/inbox read MAX(id) before the rows: a post landing between them
     is delivered once, not again on the next read.
  C  inbox over HTTP with a full 2000-row page: the cursor advances only
     through the page, and the next read delivers the rest.
  D  inbox cursor ahead of the store: re-read like a first read.
  E  a cursor writer killed mid-write leaves the old cursor whole.
  F  cooler --listen against an unreachable daemon refuses to arm instead
     of starting from #0 and replaying the room.
  G  HTTP tail follows a daemon that comes back on a smaller store.
  H  presence: no `at` display without an `at_room`, on both write paths.

Isolation: every store, config dir and daemon is created under one temp
directory; COLLOQUY_* is stripped from the inherited environment and set
explicitly on every child, so nothing reaches a live store or daemon.
Daemons bind 127.0.0.1 on a free port (never 7777).
"""
import sys
sys.dont_write_bytecode = True
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time
import urllib.request

REPO = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
CLI = os.path.join(REPO, "bin", "colloquy")
DAEMON = os.path.join(REPO, "bin", "colloquyd")
LEASH = os.path.join(REPO, "scripts", "fixture-leash.py")
sys.path.insert(0, os.path.join(REPO, "lib"))

TMP = tempfile.mkdtemp(prefix="cq-statemachines.")
CHECKS = 0
PROCS = []


def fail(msg):
    print("probe-state-machines: FAIL: %s" % msg, file=sys.stderr)
    cleanup()
    sys.exit(1)


def ok(msg):
    global CHECKS
    CHECKS += 1
    print("ok  %s" % msg)


def known_bad(msg):
    print("ok  KNOWN-BAD fires: %s" % msg)


def cleanup():
    for p in PROCS:
        if p.poll() is None:
            p.kill()
            p.wait()
    shutil.rmtree(TMP, ignore_errors=True)


def base_env(home, http=""):
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("COLLOQUY_") and k not in ("TMUX", "TMUX_PANE")}
    os.makedirs(home, exist_ok=True)
    env.update(XDG_CONFIG_HOME=os.path.join(home, "cfg"),
               COLLOQUY_HOME=home, COLLOQUY_DB=os.path.join(home, "messages.db"),
               COLLOQUY_HTTP=http, COLLOQUY_LOG_FILE="",
               COLLOQUY_QUIET_ANON="1")
    return env


def cli(env, *argv, handle=None, timeout=30, extra=None):
    e = dict(env)
    if handle:
        e["COLLOQUY_HANDLE"] = handle
    if extra:
        e.update(extra)
    return subprocess.run([CLI] + list(argv), env=e, capture_output=True,
                          text=True, timeout=timeout, stdin=subprocess.DEVNULL)


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    if port == 7777:
        fail("picked the live port 7777")
    return port


def start_daemon(db, port):
    env = {k: v for k, v in os.environ.items() if not k.startswith("COLLOQUY_")}
    env.update(COLLOQUY_DB=db, COLLOQUY_HTTP_HOST="127.0.0.1",
               COLLOQUY_HTTP_PORT=str(port), COLLOQUY_LOG_FILE="")
    log = open(db + ".daemon.log", "a")
    p = subprocess.Popen([sys.executable, "-I", LEASH, "--", sys.executable, "-I", DAEMON], env=env,
                         stdout=log, stderr=log, stdin=subprocess.DEVNULL)
    PROCS.append(p)
    url = "http://127.0.0.1:%d" % port
    for _ in range(200):
        try:
            urllib.request.urlopen(url + "/health", timeout=1).read()
            return p, url
        except OSError:
            if p.poll() is not None:
                break
            time.sleep(0.05)
    fail("daemon on %s never came up (%s)" % (url, db + ".daemon.log"))


def stop_daemon(p):
    p.terminate()
    try:
        p.wait(5)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()


def get(url, path):
    with urllib.request.urlopen(url + path, timeout=5) as r:
        return json.loads(r.read())


def post(url, path, payload):
    req = urllib.request.Request(url + path, data=json.dumps(payload).encode(),
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=5) as r:
        return r.read()


def cursor_value(path):
    with open(path) as f:
        return f.readline().strip()


def digest_ids(env, cursor, **kw):
    r = cli(env, "digest", "--cursor", cursor, "--json", **kw)
    if r.returncode != 0:
        fail("digest rc=%d err=%s" % (r.returncode, r.stderr))
    doc = json.loads(r.stdout)
    data = doc.get("data", doc) if isinstance(doc, dict) and "ok" in doc else doc
    return [m["id"] for m in data["messages"]], r.stderr


def inbox_ids(env, cursor, handle="me"):
    r = cli(env, "inbox", "--json", "--cursor", cursor, handle=handle)
    if r.returncode != 0:
        fail("inbox rc=%d err=%s" % (r.returncode, r.stderr))
    doc = json.loads(r.stdout)
    data = doc.get("data", doc) if isinstance(doc, dict) and "ok" in doc else doc
    return [m["id"] for m in data], r.stderr


def cell_a():
    for mode in ("http", "direct"):
        home = os.path.join(TMP, "a-" + mode)
        os.makedirs(home, exist_ok=True)
        url = ""
        if mode == "http":
            _, url = start_daemon(os.path.join(home, "server.db"), free_port())
        env = base_env(home, url)
        cur = os.path.join(home, "cursor")
        with open(cur, "w") as f:
            f.write("5000\n")
        for body in ("one", "two"):
            r = cli(env, "say", "-q", "#a", body, handle="alice")
            if r.returncode:
                fail("A %s: say failed: %s" % (mode, r.stderr))
        if mode == "http":
            if get(url, "/peek?n=2000&after_id=5000") != [] or \
                    get(url, "/peek?n=1")[-1][0] != 2:
                fail("A http: hazard not constructed")
            known_bad("A http: after_id=5000 answers [] while the store holds "
                      "#1..#2 — the old digest kept cursor 5000 for ever")
        ids, err = digest_ids(env, cur)
        if ids or "is at #5000 but the store's newest message is #2" not in err:
            fail("A %s: ahead cursor not reported (ids=%s err=%r)" % (mode, ids, err))
        if cursor_value(cur) != "2":
            fail("A %s: cursor not reseeded (%s)" % (mode, cursor_value(cur)))
        ok("A %s: ahead cursor reseeded at #2 with a warning" % mode)
        cli(env, "say", "-q", "#a", "three", handle="alice")
        ids, err = digest_ids(env, cur)
        if ids != [3]:
            fail("A %s: post after reseed not delivered (ids=%s)" % (mode, ids))
        ok("A %s: the next post is delivered" % mode)


def cell_b():
    home = os.path.join(TMP, "b")
    env = base_env(home)
    cli(env, "say", "-q", "#b", "seed", handle="alice")
    for k in list(os.environ):
        if k.startswith("COLLOQUY_"):
            del os.environ[k]
    os.environ.update({k: v for k, v in env.items() if k.startswith("COLLOQUY_")})
    from colloquy import cli as cqcli, core
    real = core.max_message_id
    seen = {}

    def racing_max(conn):
        m = real(conn)
        seen["max"] = m
        side = sqlite3.connect(env["COLLOQUY_DB"])
        side.execute("INSERT INTO messages (ts, room, sender, body) VALUES "
                     "(?, '#b', 'bob', 'landed between @me')", (int(time.time()),))
        side.commit()
        side.close()
        return m

    for verb, args in (("digest", {"cursor": os.path.join(home, "dc"), "json": True}),
                       ("inbox", {"cursor": os.path.join(home, "ic"), "json": True,
                                  "me": "me"})):
        with open(args["cursor"], "w") as f:
            f.write("1\n")
        core.max_message_id = racing_max
        try:
            rc, out, err = cqcli.call(verb, dict(args))
        finally:
            core.max_message_id = real
        if rc:
            fail("B %s: rc=%d err=%s" % (verb, rc, err))
        doc = json.loads(out)
        doc = doc["data"] if isinstance(doc, dict) and "ok" in doc else doc
        rows = doc["messages"] if verb == "digest" else doc
        got = [m["id"] for m in rows]
        if not got or max(got) <= seen["max"]:
            fail("B %s: race not constructed (got=%s max=%s)" % (verb, got, seen))
        known_bad("B %s: delivered #%d while MAX(id) read #%d — the old stamp "
                  "re-delivered it" % (verb, max(got), seen["max"]))
        rc, out, err = cqcli.call(verb, dict(args))
        doc = json.loads(out)
        doc = doc["data"] if isinstance(doc, dict) and "ok" in doc else doc
        again = [m["id"] for m in (doc["messages"] if verb == "digest" else doc)]
        if set(again) & set(got):
            fail("B %s: re-delivered %s" % (verb, sorted(set(again) & set(got))))
        ok("B %s: a post landing between MAX(id) and the rows is delivered once"
           % verb)


def cell_cd():
    home = os.path.join(TMP, "c")
    os.makedirs(home, exist_ok=True)
    db = os.path.join(home, "server.db")
    _, url = start_daemon(db, free_port())
    env = base_env(home, url)
    now = int(time.time())
    side = sqlite3.connect(db)
    side.executemany(
        "INSERT INTO messages (ts, room, sender, body) VALUES (?, '#c', 'bob', ?)",
        [(now, "hey @me %d" % i) for i in range(2003)])
    side.commit()
    side.close()
    cur = os.path.join(home, "inbox-cursor")
    with open(cur, "w") as f:
        f.write("0\n")
    top = get(url, "/peek?n=1")[-1][0]
    first, _ = inbox_ids(env, cur)
    if len(first) != 2000 or top <= first[-1]:
        fail("C: page not full (%d rows, top %d)" % (len(first), top))
    known_bad("C: the page ends at #%d but MAX(id) is #%d — the old cursor "
              "jumped there and skipped %d mentions" % (first[-1], top,
                                                         top - first[-1]))
    if cursor_value(cur) != str(first[-1]):
        fail("C: cursor %s, want %d" % (cursor_value(cur), first[-1]))
    rest, _ = inbox_ids(env, cur)
    if rest != list(range(first[-1] + 1, top + 1)):
        fail("C: second read %s" % rest[:5])
    ok("C: a full page advances the cursor through the page; the rest follow")

    with open(cur, "w") as f:
        f.write("99999\n")
    if get(url, "/peek?n=2000&after_id=99999&to_me=me") != []:
        fail("D: hazard not constructed")
    known_bad("D: after_id=99999 answers [] on a store whose newest is #%d" % top)
    again, err = inbox_ids(env, cur)
    if not again or "is at #99999" not in err:
        fail("D: ahead inbox cursor not re-read (n=%d err=%r)" % (len(again), err))
    ok("D: an ahead inbox cursor reads like a first read, with a warning")


KILL_CHILD = r"""
import os, sys
sys.path.insert(0, sys.argv[1])
from colloquy import cli
real_fdopen = os.fdopen
class Dying:
    def __init__(self, f): self.f = f
    def __enter__(self): return self
    def __exit__(self, *a): return False
    def write(self, s):
        self.f.write(s[:1]); self.f.flush()
        os._exit(9)          # SIGKILL-shaped: no cleanup, no finally
os.fdopen = lambda fd, *a, **k: Dying(real_fdopen(fd, *a, **k))
writer = cli._write_cursor_in_place if sys.argv[3] == "bad" else cli._write_cursor
if sys.argv[3] == "bad":
    writer(sys.argv[2], "4242\n")
else:
    writer(sys.argv[2], "4242")
"""


def cell_e():
    for which in ("bad", "fixed"):
        path = os.path.join(TMP, "e-cursor-" + which)
        with open(path, "w") as f:
            f.write("1234\n")
        subprocess.run([sys.executable, "-I", "-c", KILL_CHILD,
                        os.path.join(REPO, "lib"), path, which])
        with open(path) as f:
            line = f.readline().strip()
        if which == "bad":
            if line == "1234":
                fail("E: known-bad in-place write survived the kill (vacuous)")
            known_bad("E: an in-place cursor write killed mid-way leaves %r "
                      "(next delta reseeds and skips)" % line)
        else:
            if line != "1234":
                fail("E: killed atomic write left %r" % line)
            ok("E: a writer killed mid-write leaves the old cursor whole")


def cell_f():
    home = os.path.join(TMP, "f")
    os.makedirs(home, exist_ok=True)
    _, url = start_daemon(os.path.join(home, "server.db"), free_port())
    env = base_env(home, url)
    for i in range(3):
        cli(env, "say", "-q", "#cooler/f", "old line %d" % i, handle="bob")
    pyenv = dict(env, PYTHONPATH=os.path.join(REPO, "lib"))
    r = subprocess.run([sys.executable, "-m", "colloquy.cli", "cooler-poll",
                        "--room", "#cooler/f", "--sender", "alice", "--after", "0"],
                       env=pyenv, capture_output=True, text=True,
                       cwd=os.path.join(REPO, "lib"))
    if r.stdout.count("old line") != 3:
        fail("F: replay hazard not constructed (%r)" % r.stdout)
    known_bad("F: a watch armed at #0 emits all 3 old lines as new nudges")
    dead = dict(env, COLLOQUY_HTTP="http://127.0.0.1:%d" % free_port())
    r = subprocess.run([sys.executable, "-m", "colloquy.cli",
                        "cooler-max-id", "--room", "#cooler/f"],
                       env=dict(dead, PYTHONPATH=os.path.join(REPO, "lib")),
                       capture_output=True, text=True,
                       cwd=os.path.join(REPO, "lib"))
    if r.returncode != 1 or r.stdout.strip():
        fail("F: max-id on a dead daemon rc=%d out=%r" % (r.returncode, r.stdout))
    ok("F: cooler-max-id on a dead daemon exits 1 with nothing on stdout")
    try:
        r = cli(dead, "cooler", "--listen", "#cooler/f", handle="alice",
                timeout=15, extra={"COLLOQUY_LISTEN_POLL": "0.1"})
    except subprocess.TimeoutExpired:
        fail("F: --listen kept running against a dead daemon")
    if r.returncode == 0 or r.stdout.strip():
        fail("F: --listen rc=%d out=%r" % (r.returncode, r.stdout))
    ok("F: --listen refuses to arm against a dead daemon (rc=%d)" % r.returncode)


def cell_g():
    """Wait for the observed outage and the rewind before posting new traffic."""
    home = os.path.join(TMP, "g")
    os.makedirs(home, exist_ok=True)
    port = free_port()
    d1, url = start_daemon(os.path.join(home, "one.db"), port)
    env = base_env(home, url)
    for i in range(3):
        cli(env, "say", "-q", "#g", "before %d" % i, handle="bob")
    stdout = os.path.join(home, "tail.out")
    stderr = os.path.join(home, "tail.err")
    with open(stdout, "w") as out, open(stderr, "w") as err:
        tail = subprocess.Popen([CLI, "tail", "--json", "-n", "20", "#g"],
                                env=dict(env, COLLOQUY_POLL="0.1"),
                                stdout=out, stderr=err, stdin=subprocess.DEVNULL)
    PROCS.append(tail)

    def wait_for(path, text, secs):
        end = time.monotonic() + secs
        while time.monotonic() < end:
            with open(path) as f:
                if text in f.read():
                    return True
            if tail.poll() is not None:
                return False
            time.sleep(0.1)
        return False

    if not wait_for(stdout, "before 2", 10):
        fail("G: tail never printed the scrollback")
    stop_daemon(d1)
    if not wait_for(stderr, "daemon hiccup", 10):
        fail("G: tail never observed the daemon outage")
    _, url2 = start_daemon(os.path.join(home, "two.db"), port)
    if get(url2, "/peek?n=500&after_id=3&room=%23g") != []:
        fail("G: hazard not constructed")
    if not wait_for(stderr, "following from #0", 10):
        fail("G: tail never rewound to the empty replacement store")
    note = "after the swap"
    posted = cli(env, "say", "-q", "#g", note, handle="bob")
    if posted.returncode != 0:
        fail("G: post to replacement store failed: %s" % posted.stderr)
    rows = get(url2, "/peek?n=1&room=%23g")
    if len(rows) != 1 or rows[0][0] != 1 or rows[0][5] != note:
        fail("G: replacement store did not report the first new note")
    if get(url2, "/peek?n=500&after_id=3&room=%23g") != []:
        fail("G: the new store already passed #3; the cell is vacuous")
    known_bad("G: after_id=3 on the new store answers [] — the old tail "
              "never printed again")
    if not wait_for(stdout, note, 15):
        fail("G: tail did not follow the daemon onto the new store")
    ok("G: HTTP tail rewinds to the new store and prints its posts")
    tail.kill()
    tail.wait()


def cell_h():
    from colloquy import core, db
    path = os.path.join(TMP, "h.db")
    conn = db.connect(path)
    db.ensure_db(conn)
    conn.execute(core._agent_upsert(("at", "at_room", "at_set_at")),
                 core._agent_upsert_args("ghost", 1, ("somewhere", None, None)))
    bad = [r for r in core.sky(conn, now=2) if r[0] == "ghost"]
    if not bad or bad[0][3] != "somewhere":
        fail("H: hazard not constructed (%r)" % bad)
    known_bad("H: that row makes sky report at='somewhere' with no room, "
              "and nothing ever clears it")
    core.at(conn, sender="ghost", at="somewhere", at_room="", ts=1)
    row = conn.execute("SELECT at, at_room FROM agents WHERE handle='ghost'").fetchone()
    if row != (None, None):
        fail("H core: at without at_room stored as %r" % (row,))
    ok("H core: a display with no room stores no display")
    home = os.path.join(TMP, "h")
    os.makedirs(home, exist_ok=True)
    sdb = os.path.join(home, "server.db")
    _, url = start_daemon(sdb, free_port())
    post(url, "/at", {"sender": "ghost", "at": "somewhere", "at_room": ""})
    row = sqlite3.connect(sdb).execute(
        "SELECT at, at_room FROM agents WHERE handle='ghost'").fetchone()
    if row != (None, None):
        fail("H http: POST /at stored %r" % (row,))
    sky = [r for r in get(url, "/sky") if r[0] == "ghost"]
    if not sky or sky[0][3] != "":
        fail("H http: /sky reports a display for nowhere: %r" % sky)
    ok("H http: POST /at with no room leaves no display, and /sky shows none")


CELLS = {"a": cell_a, "b": cell_b, "cd": cell_cd, "e": cell_e, "f": cell_f,
         "g": cell_g, "h": cell_h}


def main():
    names = sys.argv[1:] or list(CELLS)
    unknown = [n for n in names if n not in CELLS]
    if unknown:
        print("usage: probe-state-machines.py [%s ...]" % "|".join(CELLS),
              file=sys.stderr)
        sys.exit(2)
    try:
        for name in names:
            CELLS[name]()
    finally:
        cleanup()
    print("probe-state-machines: ok (%d checks)" % CHECKS)


if __name__ == "__main__":
    main()
