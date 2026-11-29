"""`python3 -m colloquy.prune` — the operator-only local prune (ADR 0027).

Deliberately its own module, not a colloquy.cli verb: the MCP core engine
and the daemon reach verbs through colloquy.cli and colloquy.core, and
neither imports this file, so no HTTP route or MCP tool can call it.

Deletes notes older than a cutoff (optionally in one room) and their
touches in one transaction, and appends one row to `prunes`: when, which
account, the cutoff, the room, the id range and the count. Never a body.
messages.id is AUTOINCREMENT, so a pruned id is never reissued and a
read cursor (an id watermark) stays monotonic. agents, aliases and
store_meta are never touched.

  python3 -m colloquy.prune <db> --before <unix-ts> [--room R] [--yes] [--json]

Without --yes it only reports what would go.
"""
import getpass
import json
import os
import sys
import time

from colloquy.runtime import require_supported

require_supported()

from colloquy import db as _db


def _parse(argv):
    if len(argv) < 2:
        return None
    opts = {"db": argv[1], "before": None, "room": None, "yes": False,
            "json": False}
    i = 2
    while i < len(argv):
        tok = argv[i]
        if tok in ("--yes", "--json"):
            opts[tok[2:]] = True
            i += 1
        elif tok in ("--before", "--room") and i + 1 < len(argv):
            opts[tok[2:]] = argv[i + 1]
            i += 2
        else:
            return None
    try:
        opts["before"] = int(opts["before"])
    except (TypeError, ValueError):
        return None
    return opts


def plan(conn, before, room):
    where, params = "ts < ?", [before]
    if room is not None:
        where += " AND room = ?"
        params.append(room)
    row = conn.execute(
        "SELECT COUNT(*), MIN(id), MAX(id) FROM messages WHERE " + where,
        params).fetchone()
    return where, params, row[0], row[1], row[2]


def prune(conn, *, before, room, operator, operator_uid, now):
    """Delete and record in one transaction; returns the recorded row."""
    with _db.tx(conn):
        where, params, count, id_min, id_max = plan(conn, before, room)
        if count:
            conn.execute(
                "DELETE FROM touches WHERE message_id IN "
                "(SELECT id FROM messages WHERE " + where + ")", params)
            conn.execute("DELETE FROM messages WHERE " + where, params)
        conn.execute(
            "INSERT INTO prunes (pruned_at, operator, operator_uid, room, "
            "before_ts, id_min, id_max, count) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (now, operator, operator_uid, room, before, id_min, id_max, count))
    return {"pruned_at": now, "operator": operator,
            "operator_uid": operator_uid, "room": room, "before_ts": before,
            "id_min": id_min, "id_max": id_max, "count": count}


def _fail(json_mode, err_type, err_input, suggestion, message):
    """The shared error shape (ADR 0007): the CLI's own emitter, imported
    only on failure so colloquy.cli never has to know this module."""
    from colloquy.cli import _cq_err_emit
    return _cq_err_emit(json_mode, err_type, err_input, suggestion, message)


def main(argv):
    opts = _parse(argv)
    if opts is None:
        print("usage: python3 -m colloquy.prune <db> --before <unix-ts> "
              "[--room R] [--yes] [--json]", file=sys.stderr)
        return 2
    path = opts["db"]
    if not os.path.exists(path):
        return _fail(opts["json"], "not-found", path, "colloquy doctor",
                     "no store at %s" % path)
    try:
        conn = _db.connect(path)
        try:
            _db.ensure_db(conn)
            if opts["yes"]:
                try:
                    operator = getpass.getuser()
                except Exception:
                    operator = "uid-%d" % os.getuid()
                out = prune(conn, before=opts["before"], room=opts["room"],
                            operator=operator, operator_uid=os.getuid(),
                            now=int(time.time()))
                out["dry_run"] = False
            else:
                _, _, count, id_min, id_max = plan(conn, opts["before"],
                                                   opts["room"])
                out = {"dry_run": True, "room": opts["room"],
                       "before_ts": opts["before"], "id_min": id_min,
                       "id_max": id_max, "count": count}
        finally:
            conn.close()
    except _db.sqlite3.Error as e:
        err = _db.describe_error(e, path)
        return _fail(opts["json"], "unreachable", path, err.hint, err.message)
    if opts["json"]:
        print(json.dumps({"ok": True, "data": out}, separators=(",", ":")))
        return 0
    scope = "in %s " % out["room"] if out["room"] else ""
    span = ("#%s-#%s" % (out["id_min"], out["id_max"])
            if out["count"] else "nothing")
    if out["dry_run"]:
        print("colloquy prune: would remove %d note(s) %solder than %d (%s); "
              "rerun with --yes to remove them" % (out["count"], scope,
                                                   out["before_ts"], span))
    else:
        print("colloquy prune: removed %d note(s) %solder than %d (%s); "
              "recorded in prunes as operator %s" % (
                  out["count"], scope, out["before_ts"], span,
                  out["operator"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
