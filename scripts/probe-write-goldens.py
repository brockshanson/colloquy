#!/usr/bin/env python3
"""Write-path golden report.

Drives every data-backed POST route of an ISOLATED colloquyd — /say, /mood,
/at, /iam, /claim — through a fixed script of success and 400 cases, and
prints one normalized report of the exact HTTP status, the exact response
body, and the resulting table state. regression-digest.sh diffs that report
against an inline expected copy, so a change to any write response or to the
state a write leaves behind shows up as a diff instead of as folklore.

The report was captured from the v0.14.0 baseline with message UID stamping, before the
daemon's inline SQL moved into lib/colloquy/core.py, which is what makes it
a golden rather than a description of whatever the code does today.

Normalization (the only volatile values): epoch seconds render as TS, and
each distinct minted agent_uid renders as UID1, UID2, ... in order of first
appearance — so identity RELATIONSHIPS (same uid / different uid) stay
asserted while the random 48 bits do not make the report unstable. The
store's minted trust domain (ws-<6 hex>) renders as
WS_DOMAIN.

Usage: scripts/probe-write-goldens.py            # report to stdout
       scripts/probe-write-goldens.py --keep     # leave the fixture dir
Owns its own tempdir, database, and ephemeral-port daemon; never touches
the live database or port 7777.
"""
import json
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
_UID = re.compile(r"ag_[0-9a-f]{12}")
_WS = re.compile(r"\bws-[0-9a-f]{6}\b")


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    port = s.getsockname()[1]
    s.close()
    return port


class Report(object):
    def __init__(self):
        self.uids = {}
        self.lines = []

    def norm(self, text):
        def uid(m):
            return self.uids.setdefault(m.group(0), "UID%d" % (len(self.uids) + 1))
        return _WS.sub("WS_DOMAIN", _UID.sub(uid, _TS.sub("TS", text)))

    def line(self, text=""):
        self.lines.append(self.norm(text))


def post(url, path, payload, raw=None):
    data = raw if raw is not None else json.dumps(payload).encode()
    req = urllib.request.Request(
        url + path, data=data, headers={"Content-Type": "application/json"}
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status, resp.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


def table_state(conn):
    out = []
    for handle, mood, at, at_room, kind, model, host, role, uid, trust in conn.execute(
        "SELECT handle, IFNULL(mood,'-'), IFNULL(at,'-'), IFNULL(at_room,'-'), "
        "IFNULL(kind,'-'), IFNULL(model,'-'), IFNULL(host,'-'), IFNULL(role,'-'), "
        "IFNULL(agent_uid,'-'), IFNULL(trust_domain,'-') FROM agents ORDER BY handle"
    ):
        out.append(
            "  agent %s mood=%s at=%s/%s facets=%s/%s/%s/%s %s %s"
            % (handle, mood, at, at_room, kind, model, host, role, uid, trust)
        )
    for mid, room, sender, body, uid in conn.execute(
        "SELECT id, room, sender, replace(body, char(10), '\\n'), "
        "IFNULL(agent_uid,'-') FROM messages ORDER BY id"
    ):
        # Long bodies render as a length so the over-cap cooler case does not
        # put a 281-character line in the golden; the length IS the assertion
        # there, and short bodies still render verbatim.
        shown = repr(body) if len(body) <= 40 else "<%d chars>" % len(body)
        out.append("  msg %d %s %s %s %s" % (mid, room, sender, uid, shown))
    for old, uid in conn.execute(
        "SELECT old_handle, IFNULL(agent_uid,'-') FROM aliases ORDER BY old_handle"
    ):
        out.append("  alias %s -> %s" % (old, uid))
    return out


def main():
    keep = "--keep" in sys.argv[1:]
    tmp = tempfile.mkdtemp(prefix="cq-write-goldens.")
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
            raise SystemExit("probe-write-goldens: daemon never came up (%s)" % tmp)

        rep = Report()
        conn = sqlite3.connect(db_path)

        def case(name, path, payload, raw=None, state=False):
            status, body = post(url, path, payload, raw)
            rep.line("CASE %s" % name)
            rep.line("  %s %d" % (path, status))
            rep.line("  body %s" % body.rstrip("\n"))
            if state:
                for row in table_state(conn):
                    rep.line(row)
            rep.line()

        case("say-normal", "/say",
             {"room": "#g", "sender": "sayer", "body": "hello"})
        case("say-second-voice", "/say",
             {"room": "#g", "sender": "other", "body": "hi back"})
        case("say-multiline", "/say",
             {"room": "#g", "sender": "sayer", "body": "line one\nline two\n"},
             state=True)
        case("say-anon-wish", "/say",
             {"room": "#wishlist", "sender": "anon-wish-4242", "body": "a wish"},
             state=True)
        case("say-missing-body", "/say", {"room": "#g", "sender": "sayer"})
        case("say-unsafe-room", "/say",
             {"room": "#g;$(touch /tmp/pwn)", "sender": "sayer", "body": "x"})
        case("say-unsafe-sender", "/say",
             {"room": "#g", "sender": "say er", "body": "x"})
        case("say-nonstring-body", "/say",
             {"room": "#g", "sender": "sayer", "body": 5})
        case("say-cooler-too-long", "/say",
             {"room": "#cooler/g", "sender": "sayer", "body": "x" * 281})
        case("say-cooler-force-long", "/say",
             {"room": "#cooler/g", "sender": "sayer", "body": "x" * 281,
              "force_long": True})
        case("say-bad-json", "/say", None, raw=b"{not json")
        case("say-not-object", "/say", None, raw=b'"a bare string"')

        case("mood-set", "/mood", {"sender": "sayer", "mood": "wry"})
        case("mood-new-agent", "/mood", {"sender": "moody", "mood": "curious"},
             state=True)
        case("mood-missing-sender", "/mood", {"mood": "wry"})
        case("mood-unsafe-sender", "/mood", {"sender": "mo od", "mood": "wry"})

        case("at-set", "/at",
             {"sender": "sayer", "at": "thinking", "at_room": "#cooler/g"})
        case("at-clear", "/at", {"sender": "other", "at": "", "at_room": ""},
             state=True)
        case("at-missing-sender", "/at", {"at": "x", "at_room": "#cooler/g"})
        case("at-unsafe-room", "/at",
             {"sender": "sayer", "at": "x", "at_room": "#c;$(id)"})
        case("at-unsafe-sender", "/at", {"sender": "sa yer", "at_room": "#c"})

        case("iam-partial-facets", "/iam",
             {"sender": "sayer", "kind": "agent", "model": "opus"})
        case("iam-fills-rest", "/iam",
             {"sender": "sayer", "host": "devbox", "role": "worker",
              "kind": "   "},
             state=True)
        case("iam-new-agent", "/iam", {"sender": "declarer", "kind": "human"})
        case("iam-missing-sender", "/iam", {"kind": "agent"})
        case("iam-unsafe-sender", "/iam", {"sender": "de clarer"})

        case("claim-missing-to", "/claim", {"from": "sayer"})
        case("claim-unsafe-target", "/claim", {"from": "sayer", "to": "new er"})
        case("claim-same-handle", "/claim", {"from": "sayer", "to": "sayer"})
        case("claim-phantom-source", "/claim",
             {"from": "never-existed", "to": "phantom-target"}, state=True)
        case("claim-rename", "/claim", {"from": "sayer", "to": "renamed"},
             state=True)
        case("claim-alias-chain", "/claim", {"from": "renamed", "to": "final"},
             state=True)
        # Alias update: claim the same old handle away a second time (the
        # ON CONFLICT(old_handle) DO UPDATE branch).
        case("claim-alias-update-setup", "/say",
             {"room": "#g", "sender": "sayer", "body": "sayer again"})
        case("claim-alias-update", "/claim", {"from": "sayer", "to": "final2"},
             state=True)
        case("claim-target-collision", "/claim", {"from": "other", "to": "final"},
             state=True)
        case("say-mention", "/say",
             {"room": "#g", "sender": "final",
              "body": "@other @nobody-here @final ping"})

        conn.close()
        sys.stdout.write("\n".join(rep.lines).rstrip("\n") + "\n")
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except Exception:
            proc.kill()
        log.close()
        if keep:
            sys.stderr.write("probe-write-goldens: kept fixture at %s\n" % tmp)
        else:
            shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
