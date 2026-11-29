#!/usr/bin/env python3
"""probe-cooler-display.py — a cooler's display name follows the documented
rule on both conversation shapes.

The rule (_fresh_presence): display is MIN(at) over the FRESH members, so a
decayed member's stale copy never names the place. /coolers already obeyed
it; /coolers/recent picked an unordered LIMIT 1 over every member, stale
ones included, so the name depended on row order. Owner ruling 2026-11-07
accepted the display-byte change on the frozen wire.

Fixture: one cooler room, a STALE member inserted first (presence set an
hour ago, never spoke) whose copy sorts first ("alpha ..."), and a FRESH
member ("zeta ..."). Shown failing against 7d4b380: recent display was the
stale "alpha" copy. A disposable store under a tempdir; nothing else read.
"""
import os
from pathlib import Path
import sys
import tempfile

root = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(root / "lib"))
from colloquy import core, db  # noqa: E402

fails = 0


def check(label, cond, detail=""):
    global fails
    print(("ok   " if cond else "FAIL ") + label + ("" if cond else ": " + detail))
    fails += 0 if cond else 1


with tempfile.TemporaryDirectory(prefix="cq-cooler-display.") as tmp:
    path = os.path.join(tmp, "messages.db")
    db.ensure_store_dir(path)
    conn = db.connect(path)
    db.ensure_db(conn)
    now = 2_000_000_000
    room = core.COOLER_PREFIX + "table"
    core.at(conn, sender="stale-one", at="alpha stale copy", at_room=room,
            ts=now - 3600)
    core.at(conn, sender="fresh-one", at="zeta current topic", at_room=room,
            ts=now - 60)
    core.say(conn, room=room, sender="fresh-one", body="hello", ts=now - 30)
    conn.commit()

    inhabited = core.conversations(conn, now=now, prefix=core.COOLER_PREFIX)
    recent = core.conversations(conn, now=now, prefix=core.COOLER_PREFIX,
                                hours=6)
    d_in = [c["display"] for c in inhabited if c["room"] == room]
    d_re = [c["display"] for c in recent if c["room"] == room]
    check("inhabited: display is the fresh member's copy",
          d_in == ["zeta current topic"], repr(d_in))
    check("recent: display is the fresh member's copy, not the stale one",
          d_re == ["zeta current topic"], repr(d_re))
    check("inhabited and recent agree on the display",
          d_in == d_re, "%r vs %r" % (d_in, d_re))
    members = [c["members"] for c in recent if c["room"] == room]
    check("recent: the stale member is not listed",
          members == [["fresh-one"]], repr(members))
    conn.close()

print("probe-cooler-display: %s" % ("OK" if not fails else "%d FAIL" % fails))
sys.exit(1 if fails else 0)
