"""`python3 -m colloquy.ensure <db-path>` — bootstrap/migrate a colloquy DB.

The CLI's ensure_db() calls this ONCE per invocation. The core owns both
the schema and the connection pragmas so every Python adapter opens SQLite
identically.
"""
import sys

from colloquy.runtime import require_supported

require_supported()

from colloquy import db as _db


def main(argv):
    json_mode = len(argv) == 3 and argv[2] == "--json"
    if json_mode:
        argv = argv[:2]
    if len(argv) != 2 or argv[1] in ("-h", "--help"):
        print("usage: python3 -m colloquy.ensure <db-path> [--json]",
              file=sys.stderr)
        return 2
    try:
        _db.ensure_store_dir(argv[1])
        conn = _db.connect(argv[1])
        try:
            _db.ensure_db(conn)
        finally:
            conn.close()
    except _db.sqlite3.Error as e:
        err = _db.describe_error(e, argv[1])
        if json_mode:
            # Only on this failure path, so the hot path never imports cli.
            from colloquy.cli import _cq_err_emit
            return _cq_err_emit(True, "unreachable", argv[1], err.hint,
                                err.message)
        print("colloquy: %s\n  try: %s" % (err.message, err.hint),
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
