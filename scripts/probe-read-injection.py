#!/usr/bin/env python3
"""Read-path SQL-boundary proofs.

Every request-derived value the read functions take — room, mention/to_me
handle, mood handle, resolve handle — is a BOUND PARAMETER; the only
interpolated SQL is the fixed identity/column fragments the module writes
itself. This probe pushes hostile values through core and asserts they are
inert, and then runs the SAME reads built by string interpolation (the shape
the rule exists to forbid) to prove each assertion can fail.

Without the known-bad half, "hostile input returned no rows" is
indistinguishable from "hostile input matched nothing" — which is exactly
what it looks like when the injection silently works on some other query.

Also covers GLOB escaping: a mention handle carrying *, ?, or
[ ] is a LITERAL handle, not a pattern, so glob_literal() must neutralize it.

Usage: scripts/probe-read-injection.py     # prints key=value results
Owns its own tempdir and databases; never touches the live database.
"""
import os
import shutil
import sqlite3
import sys
import tempfile

sys.path.insert(
    0, os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "lib")
)
from colloquy import core, db  # noqa: E402

# Hostile values, each shaped to make a DIFFERENT mistake visible.
ROOM_INJECTION = "#general' OR '1'='1"
MENTION_INJECTION = "alpha' OR '1'='1"
HANDLE_INJECTION = "nobody' OR handle='alpha"
GLOB_MENTION = "al*pha"
DROP_ROOM = "#x'; DROP TABLE messages; --"


def build(path):
    conn = db.connect(path)
    db.ensure_db(conn)
    conn.executescript(
        """
        INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid,
                            trust_domain, kind)
        VALUES ('alpha', 'wry', 100, 1, 'ag_alpha', 'homelab', 'agent');
        INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid)
        VALUES (1, 100, '#general', 'alpha', '@alpha ping', 100, 'ag_alpha'),
               (2, 101, '#other', 'alpha', 'elsewhere', 100, 'ag_alpha');
        """
    )
    conn.commit()
    return conn


def unsafe_peek(conn, *, room=None, mention=None, escape_glob=True):
    """The forbidden construction: the same read with the request value
    spliced into the SQL text. Deliberately unsafe — this function exists to
    fail, and is never imported by anything that serves a request."""
    where = []
    if room:
        where.append("m.room = '%s'" % room)
    if mention:
        g = core.glob_literal(mention) if escape_glob else mention
        where.append(
            "(LOWER(m.body) GLOB '*@%s' OR LOWER(m.body) GLOB '*@%s[^a-z0-9_-]*')"
            % (g, g)
        )
    wsql = (" WHERE " + " AND ".join(where)) if where else ""
    return conn.execute(
        "SELECT m.id FROM %s%s ORDER BY m.id ASC" % (core.MSG_FROM, wsql)
    ).fetchall()


def unsafe_mood(conn, handle):
    return conn.execute(
        "SELECT IFNULL(mood, '') FROM agents WHERE handle = '%s'" % handle
    ).fetchall()


def main():
    tmp = tempfile.mkdtemp(prefix="cq-read-injection.")
    out = []
    try:
        conn = build(os.path.join(tmp, "safe.db"))
        bad = build(os.path.join(tmp, "knownbad.db"))

        out.append(("safe_peek_room", len(core.peek(conn, room=ROOM_INJECTION))))
        out.append(("knownbad_peek_room", len(unsafe_peek(bad, room=ROOM_INJECTION))))

        out.append(
            ("safe_peek_mention", len(core.peek(conn, mention=MENTION_INJECTION)))
        )
        out.append(
            ("knownbad_peek_mention",
             len(unsafe_peek(bad, mention=MENTION_INJECTION)))
        )

        out.append(("safe_glob_mention", len(core.peek(conn, mention=GLOB_MENTION))))
        out.append(
            ("knownbad_glob_mention",
             len(unsafe_peek(bad, mention=GLOB_MENTION, escape_glob=False)))
        )

        out.append(("safe_mood", repr(core.mood_of(conn, handle=HANDLE_INJECTION))))
        out.append(("knownbad_mood", repr(unsafe_mood(bad, HANDLE_INJECTION)[0][0])))
        out.append(
            ("safe_resolve", repr(core.resolve(conn, handle=HANDLE_INJECTION)["agent_uid"]))
        )

        core.peek(conn, room=DROP_ROOM)
        core.rooms(conn)
        out.append(
            ("safe_messages_table",
             conn.execute(
                 "SELECT COUNT(*) FROM sqlite_master WHERE type='table' "
                 "AND name='messages'"
             ).fetchone()[0])
        )
        try:
            bad.executescript(
                "SELECT id FROM messages WHERE room = '%s';" % DROP_ROOM
            )
        except sqlite3.Error:
            pass
        out.append(
            ("knownbad_messages_table",
             bad.execute(
                 "SELECT COUNT(*) FROM sqlite_master WHERE type='table' "
                 "AND name='messages'"
             ).fetchone()[0])
        )

        conn.close()
        bad.close()
        for key, val in out:
            sys.stdout.write("%s=%s\n" % (key, val))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


if __name__ == "__main__":
    main()
