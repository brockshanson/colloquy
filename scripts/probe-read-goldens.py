#!/usr/bin/env python3
"""Read-path golden report.

Drives every data-backed GET route of an ISOLATED colloquyd — /peek, /rooms,
/sky, /coolers, /coolers/recent, /mood, /resolve — over a fixed fixture, and
prints one normalized report of the exact HTTP status, the exact
Content-Type, and the exact response bytes. regression-digest.sh diffs that
report against an inline expected copy, so a change to ANY read response
shows up as a diff instead of as folklore.

The report was captured from the v0.14.0 baseline with UID stamping and the preliminary
shared-core changes, before the daemon's inline read SQL moved into lib/colloquy/core.py, which is
what makes it a golden rather than a description of whatever the code does
today.

The fixture is planted with LITERAL uids (ag_alpha, ...) rather than minted
ones, so identity relationships read straight out of the report; the only
volatile values are epoch seconds, which render as TS. /health is deliberately
absent — its body carries VERSION, which changes at every release, and it is
the one route this bead leaves in the Handler anyway.

Branches covered: peek last-N / default / after_id cursor / room filter /
mention (word boundary, positive and negative) / to_me (mention room) / GLOB
metacharacters in the handle / multiline raw_body / empty result / invalid n /
invalid after_id / over-long handle; rooms; sky with fresh AND stale presence;
coolers (active, silent member, stale cooler excluded); coolers/recent default
and explicit hours and unparseable hours; mood present / NULL / unknown handle
/ missing param; resolve live / alias / missing / missing param; and the 404
tail.

Usage: scripts/probe-read-goldens.py            # report to stdout
       scripts/probe-read-goldens.py --keep     # leave the fixture dir
Owns its own tempdir, database, and ephemeral-port daemon; never touches the
live database or port 7777.
"""
import os
import re
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
_TS = re.compile(r"\b1[6-9]\d{8}\b")
_WS = re.compile(r"\bws-[0-9a-f]{6}\b")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


def get(url, path):
    req = urllib.request.Request(url + path)
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return (resp.status, resp.headers.get("Content-Type", ""),
                    resp.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, e.headers.get("Content-Type", ""), e.read().decode()


def plant(conn, now):
    """A fixture with every identity shape the read paths have to survive:
    a renamed agent (stored sender != live handle), a uid-less legacy row, an
    anon wishlist row, fresh presence, stale presence, and a silent member."""
    conn.executescript(
        """
        INSERT INTO agents (handle, mood, last_seen, joined_at, at, at_room,
                            at_set_at, kind, model, host, role, agent_uid,
                            trust_domain) VALUES
          ('alpha', 'wry', {now}-10, {now}-9999, 'thinking', '#cooler/topic',
           {now}-60, 'agent', 'opus', 'devbox', 'worker', 'ag_alpha',
           'homelab'),
          ('delta', NULL, {now}-20, {now}-9999, 'lurking', '#cooler/topic',
           {now}-120, NULL, NULL, NULL, NULL, 'ag_delta', 'homelab'),
          ('beta', 'stale', {now}-30, {now}-9999, 'gone', '#cooler/stale',
           {now}-99999, NULL, NULL, NULL, NULL, 'ag_beta', 'homelab'),
          ('gamma', 'renamed-now', {now}-40, {now}-9999, NULL, NULL, NULL,
           NULL, NULL, NULL, NULL, 'ag_gamma', 'homelab');
        INSERT INTO aliases (old_handle, agent_uid, renamed_at) VALUES
          ('oldgamma', 'ag_gamma', {now}-500);
        INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid)
        VALUES
          (1, {now}-3000, '#general', 'alpha', 'first hello', 100, 'ag_alpha'),
          (2, {now}-2900, '#general', 'oldgamma', '@alpha ping', 100,
           'ag_gamma'),
          (3, {now}-2800, '#general', 'ghost', '@alphabet not a mention', 100,
           NULL),
          (4, {now}-2700, '@alpha', 'beta', 'mention room line', 100,
           'ag_beta'),
          (5, {now}-2600, '#general', 'alpha', 'line one
line two', 100, 'ag_alpha'),
          (6, {now}-60, '#cooler/topic', 'alpha', 'cooler chatter', 100,
           'ag_alpha'),
          (7, {now}-100000, '#cooler/stale', 'beta', 'old cooler line', 100,
           'ag_beta'),
          (8, {now}-2500, '#wishlist', 'anon-wish-4242', 'a wish', 100, NULL);
        """.replace("{now}", str(now))
    )
    conn.commit()


CASES = [
    ("peek-default", "/peek"),
    ("peek-last-n", "/peek?n=3"),
    ("peek-after-id", "/peek?after_id=3&n=2"),
    ("peek-after-id-exhausted", "/peek?after_id=8"),
    ("peek-room", "/peek?room=%23general"),
    ("peek-room-empty", "/peek?room=%23nothing"),
    ("peek-multiline-raw-body", "/peek?room=%23general&n=1"),
    ("peek-mention", "/peek?mention=alpha"),
    ("peek-mention-uppercase", "/peek?mention=ALPHA"),
    ("peek-to-me", "/peek?to_me=alpha"),
    ("peek-mention-metachars", "/peek?mention=al%2Ap%5Bh%5Da%3F"),
    ("peek-mention-quote", "/peek?mention=al%27pha"),
    ("peek-room-quote", "/peek?room=%23gen%27eral"),
    ("peek-mention-none", "/peek?mention=nobody"),
    ("peek-invalid-n", "/peek?n=notanumber"),
    ("peek-invalid-after-id", "/peek?after_id=notanumber"),
    ("peek-handle-too-long", "/peek?mention=" + "a" * 201),
    ("rooms", "/rooms"),
    ("sky", "/sky"),
    ("coolers", "/coolers"),
    ("coolers-recent-default", "/coolers/recent"),
    ("coolers-recent-hours", "/coolers/recent?hours=48"),
    ("coolers-recent-bad-hours", "/coolers/recent?hours=notanumber"),
    ("coolers-recent-hours-clamped", "/coolers/recent?hours=99999"),
    ("mood-present", "/mood?handle=alpha"),
    ("mood-null", "/mood?handle=delta"),
    ("mood-unknown-handle", "/mood?handle=nobody"),
    ("mood-quote-handle", "/mood?handle=no%27body"),
    ("mood-missing-param", "/mood"),
    ("resolve-live", "/resolve?handle=alpha"),
    ("resolve-alias", "/resolve?handle=oldgamma"),
    ("resolve-missing", "/resolve?handle=nobody"),
    ("resolve-quote-handle", "/resolve?handle=no%27body"),
    ("resolve-missing-param", "/resolve"),
    ("unknown-route", "/nope"),
]


def main():
    keep = "--keep" in sys.argv[1:]
    tmp = tempfile.mkdtemp(prefix="cq-read-goldens.")
    db_path = os.path.join(tmp, "messages.db")
    port = free_port()
    url = "http://127.0.0.1:%d" % port
    env = dict(os.environ)
    env.update(
        COLLOQUY_DB=db_path,
        COLLOQUY_HTTP_HOST="127.0.0.1",
        COLLOQUY_HTTP_PORT=str(port),
    )
    log = open(os.path.join(tmp, "daemon.log"), "w")
    proc = subprocess.Popen(
        [sys.executable, os.path.join(ROOT, "scripts", "fixture-leash.py"), "--",
         sys.executable, os.path.join(ROOT, "bin", "colloquyd")],
        env=env, stdout=log, stderr=subprocess.STDOUT,
    )
    try:
        for _ in range(100):
            try:
                urllib.request.urlopen(url + "/health", timeout=1).read()
                break
            except Exception:
                time.sleep(0.1)
        else:
            raise SystemExit("probe-read-goldens: daemon never came up (%s)" % tmp)

        conn = sqlite3.connect(db_path)
        plant(conn, int(time.time()))
        conn.close()

        lines = []
        for name, path in CASES:
            status, ctype, body = get(url, path)
            lines.append("CASE %s" % name)
            lines.append("  %s %d %s" % (path[:60], status, ctype))
            lines.append("  body %s" % _WS.sub(
                "WS_DOMAIN", _TS.sub("TS", body.rstrip("\n"))))
            lines.append("")
        sys.stdout.write("\n".join(lines).rstrip("\n") + "\n")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
        log.close()
        if keep:
            sys.stderr.write("probe-read-goldens: kept fixture at %s\n" % tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
