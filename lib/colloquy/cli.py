"""CLI adapter for the shared read, identity, and ambient command spine.

`python3 -m colloquy.cli <verb> ...` carries migrated verb BODIES;
bin/colloquy keeps dispatch, arg parsing, and --help text, handing over
already-validated public inputs. The adapter repeats identity-boundary guards
at its own write edge. This argv contract is internal to bin/colloquy — not a
public surface.

Transport rules are bin/colloquy's, unchanged:
  1. no COLLOQUY_HTTP        → reads use local SQLite (via colloquy.db/core);
  2. COLLOQUY_HTTP set       → reads use the daemon (via colloquy.wire);
  3. COLLOQUY_HTTP_READS=0   → reads forced local while writes stay HTTP.
`log` is local-only by design; bin/colloquy refuses it before reaching here.

Public stdout is the contract: every line and every JSON byte this module
emits matches the pre-migration Bash renderer, with ONE sanctioned addition
(shared render contract): flat JSON message objects gain
a trailing named `tier` field — decay computed once, in colloquy.render —
while the daemon's positional row keeps raw bloom at position 2, untouched.
"""
import json
import os
import re
import shlex
import signal
import sqlite3
import sys
import time

from .runtime import require_supported

require_supported()

from . import core, db, render, wire


def db_path():
    return db.resolve_db_path()[0]


def data_dir():
    return os.path.dirname(db_path()) or "."


def _fixture_guard(json_mode):
    """Twin of bin/colloquy's _cq_fixture_guard. Inside a
    scripts/with-fixture.sh fixture (COLLOQUY_FIXTURE_ROOT set), refuse to
    run unless the store and config sit under the fixture root and
    COLLOQUY_HTTP is exactly the fixture's own (COLLOQUY_FIXTURE_HTTP), so a
    nested login shell that restored the live environment fails closed."""
    fx = os.environ.get("COLLOQUY_FIXTURE_ROOT") or ""
    if not fx:
        return
    root = fx.rstrip("/") + "/"
    path = db_path()
    config = (os.environ.get("XDG_CONFIG_HOME")
              or os.path.join(os.path.expanduser("~"), ".config")) + "/colloquy"
    http = os.environ.get("COLLOQUY_HTTP") or ""
    want = os.environ.get("COLLOQUY_FIXTURE_HTTP") or ""
    why = ""
    if "/../" in path:
        why = "the database path %s climbs out with '..'" % path
    elif not path.startswith(root):
        why = "the database %s is outside it" % path
    elif not config.startswith(root):
        why = "the config dir %s is outside it" % config
    elif http != want:
        why = "COLLOQUY_HTTP=%s is not the fixture's own (%s)" % (
            http, want or "none: direct-SQLite mode")
    if why:
        cq_err(json_mode, "usage", fx,
               "scripts/with-fixture.sh -- <command>   (run it directly; "
               "never through bash -l/-lc or a profile)",
               "refusing to run: inside a with-fixture.sh fixture (%s) but "
               "%s — a nested login shell or profile probably restored the "
               "live environment" % (fx, why))


def http_reads():
    if not os.environ.get("COLLOQUY_HTTP"):
        return False
    if (os.environ.get("COLLOQUY_HTTP_READS") or "1") == "0":
        return False
    return True


def ensure_conn():
    """Direct-mode connection: create the data dir + schema (the core is the
    only DDL owner), mirroring bin/colloquy's ensure_db. An unsafe
    COLLOQUY_TRUST_DOMAIN is refused here, once, before any direct read or
    write can raise on it."""
    try:
        core.env_trust_domain()
    except ValueError as e:
        cq_err(False, "usage", os.environ.get(core.TRUST_DOMAIN_ENV, ""),
               "unset COLLOQUY_TRUST_DOMAIN, or use 1-64 of [A-Za-z0-9._-]",
               str(e))
    db.ensure_store_dir(db_path())
    conn = db.connect(db_path())
    db.ensure_db(conn)
    return conn


def _env_float(name, default):
    try:
        return float(os.environ.get(name) or "")
    except ValueError:
        return default


def _env_int(name, default):
    try:
        return int(os.environ.get(name) or "")
    except ValueError:
        return default


_ERR_CODES = {"usage": 2, "not-found": 3, "conflict": 5}

_JSON_ERRORS = False


def cq_err(json_mode, err_type, err_input, suggestion, message):
    """Machine-parseable die: same bytes as bin/colloquy's cq_err. JSON mode
    emits one object on stderr with json.dumps-per-value (ensure_ascii, like
    the json_obj shell-out it twins); plain mode is the colloquy:/try: pair.
    Exits the process."""
    sys.exit(_cq_err_emit(json_mode, err_type, err_input, suggestion, message))


def _cq_err_emit(json_mode, err_type, err_input, suggestion, message,
                 data=None):
    """cq_err without the exit, for a verb that has a true partial answer
    (resolve's derived document, digest's delivered rows — contract §2.1)
    and then exits with the returned code.

    Under --json the error is the contract's failure envelope on stdout,
    {"ok":false[,"data":…],"error":{…}}, and the same error object on one
    stderr line, as before the envelope, so a caller that reads only stderr
    keeps working. `data` is pre-serialized JSON."""
    code = _ERR_CODES.get(err_type, 1)
    if json_mode or _JSON_ERRORS:
        obj = "{" + ",".join(
            '"%s":%s' % (k, json.dumps(v))
            for k, v in (("error", err_type), ("exit", code),
                         ("input", err_input),
                         ("suggestion", suggestion), ("message", message))
        ) + "}"
        sys.stdout.write('{"ok":false,%s"error":%s}\n'
                         % ('"data":%s,' % data if data is not None else "",
                            obj))
        sys.stdout.flush()
        sys.stderr.write(obj + "\n")
    else:
        sys.stderr.write("colloquy: %s\n" % message)
        if suggestion:
            sys.stderr.write("  try: %s\n" % suggestion)
    return code


def _http_fail(json_mode, path, err):
    url = (os.environ.get("COLLOQUY_HTTP") or "") + path
    cq_err(json_mode, wire.error_type(err), url, wire.suggestion(err),
           wire.fail_msg(url, "HTTP read from", err))


def _http_write_fail(path, err):
    url = (os.environ.get("COLLOQUY_HTTP") or "") + path
    verb = path.strip("/").split("?")[0] or None
    cq_err(False, wire.error_type(err), url, wire.suggestion(err, verb),
           wire.fail_msg(url, "HTTP post to", err))


def _dumps(obj):
    """Compact JSON, raw UTF-8 — the byte twin of `jq -c`."""
    return json.dumps(obj, separators=(",", ":"), ensure_ascii=False)


def _ok(raw):
    """The contract's success envelope around pre-serialized `data`
    (docs/cli-contract.md §2.1, D1-B): one line, {"ok":true,"data":…}.
    Every --json answer leaves through here or _emit_ok, so the envelope
    has one spelling; a verb builds today's value and hands it over."""
    return '{"ok":true,"data":%s}' % raw


def _emit_ok(data, flush=False):
    print(_ok(_dumps(data)), flush=flush)


def _flat_obj(row, thresholds, now=None):
    """Positional row (daemon wire OR core's eff-extended select) → the flat
    read vocabulary + the R7 `tier` field appended last.

    Decay computes from the effective timestamp: direct-SQL
    rows carry MAX(ts, touched_at) at trailing position 9; wire rows stop at
    8 and fall back to ts — the wire carries no touched_at (frozen)."""
    obj = wire.peek_row(row)
    if now is None:
        now = render.render_now()
    eff = render.effective_ts(row[1], row[9] if len(row) > 9 else None)
    obj["tier"] = render.bloom_tier(now - eff, int(row[2]), thresholds)
    return obj


def _row_eff(row):
    """Trailing effective-ts of a direct-SQL row, None for a wire row."""
    return row[9] if len(row) > 9 else None


def _mention_handles(csv):
    """--mentions 'a,@b,' → ['a', 'b'] (case preserved; matching lowers)."""
    out = []
    for part in (csv or "").split(","):
        part = part.lstrip("@") if part.startswith("@") else part
        if part:
            out.append(part)
    return out


def _lev(a, b):
    """Damerau-Levenshtein (OSA): adjacent transpositions cost 1."""
    la, lb = len(a), len(b)
    if la == 0:
        return lb
    if lb == 0:
        return la
    pp = []
    prev = list(range(lb + 1))
    for i in range(1, la + 1):
        cur = [i] + [0] * lb
        for j in range(1, lb + 1):
            cost = 0 if a[i - 1] == b[j - 1] else 1
            m = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            if i > 1 and j > 1 and a[i - 1] == b[j - 2] and a[i - 2] == b[j - 1]:
                m = min(m, pp[j - 2] + 1)
            cur[j] = m
        pp = prev
        prev = cur
    return prev[lb]


def _did_you_mean(user_input, candidates):
    best, bestd = "", 3
    low = user_input.lower()
    for c in candidates:
        c = c.lower()
        if not c or c == low:
            continue
        if abs(len(c) - len(low)) >= bestd:
            continue
        d = _lev(low, c)
        if d < bestd:
            bestd, best = d, c
            if d == 1:
                break
    if best and bestd == 2 and len(low) <= 4:
        best = ""
    return best


def _recent_room_names(conn, days=7):
    cutoff = int(time.time()) - days * 86400
    if http_reads():
        try:
            rows = wire.get_json("/rooms")
        except (wire.WireError, ValueError):
            return []
        return [r[0] for r in rows if r[2] >= cutoff]
    return core.recent_room_names(conn, cutoff=cutoff)


def _room_nudge(conn, c, room, before=None):
    """Read-side did-you-mean: one stderr line when the room
    has no history and a 7d-active room is within 2 edits.  Returns True
    when it printed, so the caller's empty-state hint can stand down."""
    if not room.startswith("#"):
        return False
    if http_reads():
        try:
            rows = wire.get_json("/peek?room=%s&n=2" % wire.quote(room))
        except (wire.WireError, ValueError):
            return False
        b = before or 0
        prior = len([r for r in rows if b == 0 or r[0] < b])
    else:
        prior = core.room_prior_count(conn, room=room, before=before)
    if prior != 0:
        return False
    sugg = _did_you_mean(room, _recent_room_names(conn))
    if not sugg:
        return False
    sys.stderr.write("%s  ↳ %s has no history — did you mean %s?%s\n"
                     % (c["DIM"], room, sugg, c["RST"]))
    return True


def _peek_empty_hint(room, after_id):
    """An empty read says so on STDERR (stdout stays 0 bytes), so a
    cold agent can tell "worked, nothing there" from "did nothing"."""
    where = room or "any room"
    if after_id is not None:
        msg = "no messages in %s after id %d" % (where, after_id)
    elif room:
        msg = "no messages in %s yet" % room
    else:
        msg = "no messages yet — colloquy say '#room' 'message' posts one"
    sys.stderr.write("colloquy peek: %s\n" % render.sanitize_render(msg))


def cmd_peek(args):
    room = args.get("room") or ""
    n = int(args.get("n") or 20)
    after_id = int(args["after-id"]) if args.get("after-id") else None
    json_mode = args.get("json", False)
    quiet = args.get("quiet", False)
    force_all = args.get("all", False)
    c = render.colors(sys.stdout.isatty())
    thresholds = render.bloom_thresholds()

    if http_reads():
        conn = None
        auto = ""
        if not room and not force_all:
            pwd_room = core.normalize_room(os.path.basename(os.getcwd()))
            if pwd_room:
                try:
                    probe = wire.get_json(
                        "/peek?room=%s&n=1" % wire.quote(pwd_room))
                except (wire.WireError, ValueError):
                    probe = []
                if probe:
                    room = pwd_room
                    auto = " (auto from $PWD; --all overrides)"
                    sys.stderr.write(
                        "colloquy peek: scope auto-derived from $PWD → %s "
                        "(--all reads every room)\n" % room)
        fetch_n = 2000 if after_id is not None else n
        q = "?n=%d" % fetch_n
        if after_id is not None:
            q += "&after_id=%d" % after_id
        if room:
            q += "&room=" + wire.quote(room)
        try:
            rows = wire.get_json("/peek" + q)
        except wire.WireError as e:
            _http_fail(json_mode, "/peek", e)
        except ValueError:
            rows = []
        if after_id is not None:
# Client-side belt against an older daemon that ignored the
# cursor param: drop already-seen rows, keep the first n.
            rows = [r for r in rows if r[0] > after_id][:n]
        nudged = False
        if room and after_id is None and not auto and len(rows) == 0:
            nudged = _room_nudge(conn, c, room)
        if not rows and not json_mode and not quiet and not nudged:
            _peek_empty_hint(room, after_id)
        if json_mode:
            _emit_ok([_flat_obj(r, thresholds) for r in rows])
            return 0
        if sys.stdout.isatty() and not quiet:
            print("%s── peek (via %s): %s (last %d)%s ──%s"
                  % (c["DIM"], os.environ.get("COLLOQUY_HTTP") or "",
                     room or "all rooms", n, auto, c["RST"]))
        for r in rows:
            print(render.format_row(c, r[0], r[1], r[2], r[3], r[4], r[5],
                                    thresholds=thresholds))
        return 0

    conn = ensure_conn()
    auto = ""
    if not room and not force_all:
        pwd_room = core.normalize_room(os.path.basename(os.getcwd()))
        if pwd_room and core.room_has_activity(conn, room=pwd_room):
            room = pwd_room
            auto = " (auto from $PWD; --all overrides)"
            sys.stderr.write(
                "colloquy peek: scope auto-derived from $PWD → %s "
                "(--all reads every room)\n" % room)
    rows = core.peek(conn, room=room or None, n=n, after_id=after_id,
                     eff=True)
    if json_mode:
        _emit_ok([_flat_obj(r, thresholds) for r in rows])
        return 0
    if sys.stdout.isatty() and not quiet:
        print("%s── peek: %s (last %d)%s ──%s"
              % (c["DIM"], room or "all rooms", n, auto, c["RST"]))
    for r in rows:
        print(render.format_row(c, r[0], r[1], r[2], r[3], r[4], r[5],
                                thresholds=thresholds, eff=_row_eff(r)))
    nudged = False
    if room and after_id is None and not auto:
        nudged = _room_nudge(conn, c, room)
    if not rows and not quiet and not nudged:
        _peek_empty_hint(room, after_id)
    return 0


def cmd_tail(args):
    room = args.get("room") or ""
    exclude = args.get("exclude") or ""
    mentions = args.get("mentions") or ""
    to_me = args.get("to-me", False)
    since_now = args.get("since-now", False)
    n_override = args.get("n") or ""
    json_mode = args.get("json", False)
    c = render.colors(sys.stdout.isatty())
    thresholds = render.bloom_thresholds()
    poll = _env_float("COLLOQUY_POLL", 0.5)
    scrollback = int(n_override) if n_override else _env_int(
        "COLLOQUY_SCROLLBACK", 20)

    def emit_human(row):
        print(render.format_row(c, row[0], row[1], row[2], row[3], row[4],
                                render.flat(row[5]), thresholds=thresholds,
                                eff=_row_eff(row)),
              flush=True)

    def emit_json(obj):
        _emit_ok(obj, flush=True)

    if http_reads():
        roomq = "&room=" + wire.quote(room) if room else ""
        if sys.stdout.isatty() and not json_mode:
            scope = room or "all rooms"
            if to_me:
                scope = "to @%s (@room + mentions)" % mentions
            excl = " (excl. %s)" % exclude if exclude else ""
            men = " (@%s)" % mentions if mentions and not to_me else ""
            print("%s── %s%s%s (via %s) ──%s"
                  % (c["DIM"], scope, men, excl,
                     os.environ.get("COLLOQUY_HTTP") or "", c["RST"]))

        def keep(row, wm):
            if row[0] <= wm:
                return False
            if exclude and row[4] == exclude:
                return False
            if not mentions:
                return True
            body = (row[5] if row[5] is not None else "")
            if render.mention_match(body, [mentions.lower()]):
                return True
            return to_me and (row[3] or "").lower() == "@" + mentions
        try:
            rows = wire.get_json(
                "/peek?n=%d%s" % (scrollback, roomq), timeout=5)
        except wire.WireError as e:
            _http_fail(json_mode, "/peek", e)
        except ValueError:
            rows = []
        wm = rows[-1][0] if rows else 0
        if not since_now:
            for r in rows:
                if keep(r, 0):
                    if json_mode:
                        emit_json(_flat_obj(r, thresholds))
                    else:
                        emit_human(r)
        recheck_every = max(1, int(30 / poll)) if poll > 0 else 60
        empties, recheck = 0, False
        while True:
            time.sleep(poll)
            try:
                rows = wire.get_json(
                    "/peek?n=500&after_id=%d%s" % (wm, roomq), timeout=5)
            except (wire.WireError, ValueError):
                sys.stderr.write("%scolloquy tail: daemon hiccup — retrying%s\n"
                                 % (c["DIM"], c["RST"]))
                recheck = True
                continue
            if not rows:
                empties += 1
                if recheck or empties >= recheck_every:
                    recheck, empties = False, 0
                    try:
                        newest = wire.get_json("/peek?n=1", timeout=5)
                    except (wire.WireError, ValueError):
                        recheck = True
                        continue
                    top = newest[-1][0] if newest else 0
                    if top < wm:
                        sys.stderr.write(
                            "%scolloquy tail: the daemon's newest message is "
                            "#%d, behind this tail's #%d (a replaced store?) "
                            "— following from #%d%s\n"
                            % (c["DIM"], top, wm, top, c["RST"]))
                        wm = top
                continue
            empties = 0
            batch_max = rows[-1][0]
            if batch_max <= wm:
                continue
            for r in rows:
                if keep(r, wm):
                    if json_mode:
                        emit_json(_flat_obj(r, thresholds))
                    else:
                        emit_human(r)
            wm = batch_max

    conn = ensure_conn()
    if exclude:
        try:
            seen = core.sender_post_count(
                conn, sender=exclude, room=room or None)
        except sqlite3.Error:
            seen = None
        if seen == 0:
            sys.stderr.write(
                "colloquy tail: note — %s has no posts in %s (yet); check "
                "the handle matches what you post with.\n"
                % (exclude, room or "any room"))
    if sys.stdout.isatty() and not json_mode:
        scope = room or "all rooms"
        if to_me:
            scope = "to @%s (@room + mentions)" % mentions
        excl = " (excl. %s)" % exclude if exclude else ""
        men = " (@%s)" % mentions if mentions and not to_me else ""
        print("%s── %s%s%s ──%s" % (c["DIM"], scope, men, excl, c["RST"]))

    filters = dict(room=room or None, exclude=exclude or None,
                   mention=mentions or None, to_me=to_me)
    last_id = core.tail_max_id(conn, **filters)
    first_id = last_id - scrollback if last_id > scrollback else 0
    if since_now:
        first_id = last_id

    def emit_batch(after):
        rows = core.tail_rows(conn, after_id=after, **filters)
        for r in rows:
            if json_mode:
                emit_json(_flat_obj(r, thresholds))
            else:
                emit_human(r)
        return rows[-1][0] if rows else None

    try:
        newest = emit_batch(first_id)
        if newest is not None:
            last_id = newest
    except sqlite3.Error as e:
        if json_mode:
            sys.stderr.write("colloquy tail: sqlite hiccup — %s\n" % e)
        else:
            sys.stderr.write("%scolloquy tail: sqlite hiccup — %s%s\n"
                             % (c["DIM"], e, c["RST"]))
    while True:
        time.sleep(poll)
        try:
            newest = emit_batch(last_id)
        except sqlite3.Error as e:
            if json_mode:
                sys.stderr.write("colloquy tail: sqlite hiccup — %s\n" % e)
            else:
                sys.stderr.write("%scolloquy tail: sqlite hiccup — %s%s\n"
                                 % (c["DIM"], e, c["RST"]))
            continue
        if newest is not None:
            last_id = newest


FRAME_ENABLED = True
FRAME_SILENCE_THRESHOLD = 1800


class _Frame(object):
    """The reader's temporal frame (twin of _frame_prepare/_frame_stamp).
    Line 1 of the cursor file is the watermark (v1); line 2, when present,
    is 'frame seeded=<epoch> read=<epoch>' (v2 — persisted last-read; old
    readers keep consuming line 1)."""

    def __init__(self, path, enabled=None, threshold=None):
        self.path = path
        self.enabled = FRAME_ENABLED if enabled is None else enabled
        self.threshold = (FRAME_SILENCE_THRESHOLD if threshold is None
                          else threshold)
        self.cursor_existed = False
        self.cursor_id = ""
        self.cursor_garbage = False
        self.meta_valid = False
        self.seeded = None
        self.read_at = None
        self.since = None
        self.session_age = None
        self.now = render.render_now()
        if os.path.isfile(path):
            self.cursor_existed = True
            try:
                with open(path) as f:
                    line1 = f.readline().rstrip("\n")
                    line2 = f.readline().rstrip("\n")
            except OSError:
                line1, line2 = "", ""
            self.cursor_id = re.sub(r"\D", "", line1)
            self.cursor_garbage = self.cursor_id == ""
            m = re.match(r"^frame seeded=([0-9]+) read=([0-9]+)$", line2)
            if m:
                self.meta_valid = True
                self.seeded = int(m.group(1))
                self.read_at = int(m.group(2))
                if self.now >= self.read_at:
                    self.since = self.now - self.read_at
                if self.now >= self.seeded:
                    self.session_age = self.now - self.seeded
        iso = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(self.now))
        m = re.match(r"^(.*[0-9])([+-][0-9][0-9])([0-9][0-9])$", iso)
        self.now_iso = (m.group(1) + m.group(2) + ":" + m.group(3)) if m else iso

    def breaks_silence(self):
        return (self.enabled and self.threshold > 0
                and self.since is not None
                and self.since > self.threshold)

    def render_text(self):
        if not self.enabled:
            return None
        out = "  ~ now " + render.fmt_time(self.now, "%H:%M %Z")
        if self.since is not None:
            out += " · last look %s ago" % render.duration(self.since)
        if self.session_age is not None:
            out += " · session %s" % render.duration(self.session_age, True)
        return out

    def stamp(self, watermark):
        if self.meta_valid:
            seeded = self.seeded
        elif not self.cursor_existed:
            seeded = self.now
        else:
            seeded = None
        return _write_cursor(self.path, str(watermark), seeded,
                             self.now if seeded is not None else None,
                             make_parent=False)


def _write_cursor(path, value, seeded=None, read_at=None, make_parent=True):
    """Cursor write that never raises. Returns None on success, else the
    OSError's reason. Callers decide what a failure means: inbox still
    ignores it; digest reports it and exits 1 after its stdout is complete —
    otherwise a read-only state dir makes every delta read as a first
    sight, exit 0, forever."""
    if value == "":
        return None
    try:
        d = os.path.dirname(path)
        if d and make_parent:
            os.makedirs(d, mode=0o700, exist_ok=True)
    except OSError:
        pass
    if isinstance(seeded, int) and isinstance(read_at, int):
        text = "%s\nframe seeded=%d read=%d\n" % (value, seeded, read_at)
    else:
        text = "%s\n" % value
    real = os.path.realpath(path)
    tmp = "%s.%d.tmp" % (real, os.getpid())
    try:
        try:
            mode = os.stat(real).st_mode & 0o7777
        except OSError:
            mode = 0o600
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except OSError:
        return _write_cursor_in_place(path, text)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
        if mode != 0o600:
            os.chmod(tmp, mode)
        os.replace(tmp, real)
    except OSError as e:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        return e.strerror or e.__class__.__name__
    return None


def _write_cursor_in_place(path, text):
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w") as f:
            f.write(text)
    except OSError as e:
        return e.strerror or e.__class__.__name__
    return None


def _ahead_warning(verb, cursor_file, last, store_max, then):
    """One stderr line for a cursor past the store's newest id: the store
    was replaced or restored, or COLLOQUY_HTTP now names a different daemon —
    otherwise an HTTP digest keeps such a cursor forever and every delta
    reads empty, exit 0."""
    sys.stderr.write(
        "colloquy: warning: %s cursor %s is at #%s but the store's newest "
        "message is #%d (the store was replaced, or COLLOQUY_HTTP names a "
        "different daemon); %s\n" % (verb, cursor_file, last, store_max, then))


def _digest_stamp_error(frame, watermark):
    """Stamp the cursor. None on success, else the cq_err arguments
    (input, suggestion, message) for the failure."""
    reason = frame.stamp(watermark)
    if reason is None:
        return None
    d = os.path.dirname(frame.path) or "."
    if not os.path.isdir(d):
        return (frame.path, "mkdir -p %s" % shlex.quote(d),
                "digest could not write its cursor %s: directory %s does not "
                "exist (digest does not create it)" % (frame.path, d))
    return (frame.path, "colloquy doctor --agent --cursor-dir %s" % d,
            "digest could not write its cursor %s (%s); every delta will "
            "look like a first sight and deliver nothing until it is "
            "writable" % (frame.path, reason))


def _digest_stamp(frame, watermark, json_mode, data=None):
    """Stamp the cursor; on failure, the error and exit code 1. In text
    mode the read has already been written to stdout by then — direct
    callers keep it; the non-zero exit says the NEXT read cannot be right.
    Under --json (contract D9) `data` is the read, and it leaves in ONE
    envelope: ok:true when the cursor was saved, else ok:false carrying
    both the notes and the error."""
    err = _digest_stamp_error(frame, watermark)
    if err is None:
        if data is not None:
            print(_ok(data))
        return 0
    return _cq_err_emit(json_mode, "fail", *err, data=data)


_FIRST_SIGHT_SCAN = 2000
_FIRST_SIGHT_WINDOW = 86400


def _first_sight_mentions(rows, handles_low, now):
    if not handles_low:
        return []
    out = []
    for r in rows:
        body = r[8] if len(r) > 8 and r[8] is not None else r[5]
        if now - int(r[1]) <= _FIRST_SIGHT_WINDOW and \
                render.mention_match(body, handles_low):
            out.append(r)
    return out


def cmd_digest(args):
    cursor_file = args.get("cursor") or ""
    mentions = _mention_handles(args.get("mentions") or "")
    limit = int(args.get("limit") or 15)
    orient = int(args["orient"]) if args.get("orient") else None
    if orient is not None:
        limit = orient
    json_mode = args.get("json", False)
    thresholds = render.bloom_thresholds()
    handles_low = [h.lower() for h in mentions]

    fr_enabled = None
    if args.get("frame-enabled") is not None:
        fr_enabled = args["frame-enabled"] not in ("0", "")
    fr_threshold = None
    if args.get("frame-threshold"):
        try:
            fr_threshold = int(args["frame-threshold"])
        except ValueError:
            fr_threshold = None
    frame = _Frame(cursor_file, enabled=fr_enabled, threshold=fr_threshold)
    last = frame.cursor_id
    ahead = None

    if http_reads():
        peek_q = "/peek?n=2000"
        if orient is None and last:
            peek_q += "&after_id=" + last
        try:
            raw = wire.get_json(peek_q)
        except wire.WireError as e:
            _http_fail(json_mode, "/peek", e)
        except ValueError:
            raw = []
        max_id = raw[-1][0] if raw else (int(last) if last else 0)
        after = int(last) if last else 0
        if orient is None and last and not raw:
            try:
                newest = wire.get_json("/peek?n=1")
            except (wire.WireError, ValueError):
                newest = None
            if isinstance(newest, list):
                store_max = newest[-1][0] if newest else 0
                if store_max < after:
                    ahead = store_max
        rows = [r for r in raw
                if (orient is not None or r[0] > after)
                and r[3] != "#wander" and not r[3].startswith("#wander/")]
        if orient is None and not last:
            rows = _first_sight_mentions(rows, handles_low, frame.now)
    else:
        conn = ensure_conn()
        max_id = core.max_message_id(conn)
        if orient is not None:
            rows = core.digest_orient(conn, n=orient)
        elif last:
            rows = core.digest_delta(conn, after_id=int(last))
            if not rows and int(last) > max_id:
                ahead = max_id
        else:
            rows = _first_sight_mentions(
                core.digest_orient(conn, n=_FIRST_SIGHT_SCAN),
                handles_low, frame.now)
        if rows:
            max_id = max(max_id, rows[-1][0])

    if frame.cursor_garbage and orient is None:
        sys.stderr.write(
            "colloquy: warning: cursor %s held no message id; reseeded at %s "
            "(anything posted while it was unreadable was skipped)\n"
            % (cursor_file, max_id))
    if ahead is not None:
        max_id = ahead
        _ahead_warning("digest", cursor_file, last, ahead,
                       "reseeded at #%d (posts the store already held before "
                       "this read are not replayed)" % ahead)

    if not last and orient is None and not json_mode and not rows:
        return _digest_stamp(frame, max_id, json_mode)

    if json_mode:
        messages = []
        for r in rows:
            obj = _flat_obj(r, thresholds, now=frame.now)
            tier = obj.pop("tier")
            obj["mention"] = render.mention_match(obj["body"], handles_low)
            obj["tier"] = tier
            messages.append(obj)
        if orient is not None:
            messages = messages[-orient:]
        out = {
            "frame": {
                "now": frame.now,
                "now_iso": frame.now_iso,
                "since_last_read": frame.since,
                "session_age": frame.session_age,
                "cursor_id": int(last) if last else None,
            },
            "messages": messages,
        }
        return _digest_stamp(frame, max_id, json_mode, data=_dumps(out))

    lines = []
    n = len(rows)
    if orient is None and n > limit:
        lines.append("  …%d earlier new messages — colloquy peek --after-id %s"
                     % (n - limit, last or "0"))
    # rows[-limit:] with limit 0 is the whole list — the same quirk as the
    # jq `.[-$limit:]` it replaces.
    for r in rows[-limit:]:
        body = r[8] if len(r) > 8 and r[8] is not None else r[5]
        mention = render.mention_match(body, handles_low)
        lines.append(render.envelope(
            r[0], r[3], r[4], render.ago(frame.now - r[1]), mention, body))
    body_text = "\n".join(lines)
    if body_text or orient is not None or frame.breaks_silence():
        ft = frame.render_text()
        if ft is not None:
            print(ft)
    if body_text:
        print(body_text)
    sys.stdout.flush()
    return _digest_stamp(frame, max_id, json_mode)


def cmd_inbox(args):
    me = args.get("me") or ""
    cursor_file = args.get("cursor") or ""
    n = int(args.get("n") or 20)
    json_mode = args.get("json", False)
    keep = args.get("peek", False)
    all_mode = args.get("all", False)
    c = render.colors(sys.stdout.isatty())
    thresholds = render.bloom_thresholds()

    last = ""
    if cursor_file and os.path.isfile(cursor_file):
        try:
            with open(cursor_file) as f:
                data = f.read()
        except OSError:
            data = ""
        data = re.sub(r"\n+$", "", data)
        if re.fullmatch(r"[0-9]+", data):
            last = data
    since = 0 if all_mode else int(last or 0)
    store_max = None

    if http_reads():
        try:
            newest = wire.get_json("/peek?n=1", timeout=5)
        except wire.WireError as e:
            _http_fail(json_mode, "/peek", e)
        except ValueError:
            newest = []
        else:
            store_max = newest[-1][0] if newest else 0
        max_id = newest[-1][0] if newest else 0
        if store_max is not None and since > store_max:
            _ahead_warning("inbox", cursor_file, last, store_max,
                           "reading from the start, like a first read")
            since = 0
        page = 2000
        try:
            raw = wire.get_json(
                "/peek?n=%d&after_id=%d&to_me=%s"
                % (page, since, wire.quote(me)), timeout=5)
        except wire.WireError as e:
            _http_fail(json_mode, "/peek", e)
        except ValueError:
            raw = []
        if len(raw) >= page:
            max_id = raw[-1][0]
        rows = []
        for r in raw:
            if r[0] <= since:
                continue
            if (r[4] or "").lower() == me:
                continue
            body_flat = r[5] if r[5] is not None else ""
            if (render.mention_match(body_flat, [me])
                    or (r[3] or "").lower() == "@" + me):
                rows.append(r)
    else:
        conn = ensure_conn()
        max_id = store_max = core.max_message_id(conn)
        if since > store_max:
            _ahead_warning("inbox", cursor_file, last, store_max,
                           "reading from the start, like a first read")
            since = 0
        rows = core.inbox_rows(conn, me=me, since=since)
    if rows:
        max_id = max(max_id, rows[-1][0])
    if max_id == 0 and last and store_max is None:
        max_id = int(last)

    if json_mode:
        _emit_ok([_flat_obj(r, thresholds) for r in rows])
    elif not rows:
        sys.stderr.write("%sinbox zero — nothing new directed at @%s%s\n"
                         % (c["DIM"], render.sanitize_render(me), c["RST"]))
    else:
        now = int(time.time())
        lines = []
        total = len(rows)
        if total > n:
            lines.append(
                "  …%d earlier — colloquy peek --after-id %d, or inbox --all"
                % (total - n, since))
        for r in rows[-n:]:
            body = r[8] if len(r) > 8 and r[8] is not None else r[5]
            lines.append("  %s %s %s (%s) %s %s"
                         % (r[0], render.sanitize_render(r[3]),
                            render.sanitize_render(r[4]),
                            render.ago(now - r[1]), render.SEP,
                            render.sanitize_render(body)))
        sys.stdout.write("".join(line + "\n" for line in lines))
    if not keep and not all_mode and cursor_file:
        _write_cursor(cursor_file, str(max_id))
    return 0


def cmd_log(args):
    """Row stream for the fzf browser. Local-only by design — bin/colloquy
    refuses HTTP-routed hosts before invoking this."""
    room = args.get("room") or ""
    conn = ensure_conn()
    out = []
    now = render.render_now()
    for msg_id, ts, _bloom, r, s, b in core.log_rows(conn, room=room or None):
        t = render.row_time(ts, now)
        out.append("%-7s %s  %-14s %-16s %s"
                   % ("#%s" % msg_id, t, render.sanitize_render(r),
                      render.sanitize_render(s), render.sanitize_render(b)))
    sys.stdout.write("".join(line + "\n" for line in out))
    return 0


def derive_kind(handle):
    for kind in ("claude", "codex", "gemini", "human"):
        if handle == kind or handle.startswith(kind + "-"):
            return kind
    if handle.startswith("anon-"):
        return "other"
    return ""


def derive_role(handle):
    return handle.split("-", 1)[1] if "-" in handle else ""


def derive_host():
    host = os.environ.get("COLLOQUY_HOST")
    if host:
        return host
    try:
        import socket
        return socket.gethostname().split(".")[0]
    except OSError:
        return ""


def otel_provider(kind):
    """colloquy kind (a model FAMILY) → OTel gen_ai.provider.name (a VENDOR).
    Only the LLM families map; empty means the caller OMITS the alias rather
    than emit a wrong one."""
    return {"claude": "anthropic", "codex": "openai",
            "gemini": "gcp.gemini"}.get(kind, "")


def identity_display(handle, kind, host, role):
    """Canonical one-line attribution (c2 decision)."""
    cap = {"claude": "Claude", "codex": "Codex", "gemini": "Gemini",
           "human": "Human"}.get(kind)
    if cap is None:
        cap = handle if kind in ("", "other") else kind
    out = cap
    if host:
        out += " · " + host
    if role:
        out += " · " + role
    return out


def _json_obj(pairs):
    """Byte twin of bin/colloquy's json_obj: keys spliced verbatim, each
    VALUE through json.dumps with its default ensure_ascii=True (the shell
    version pipes every value through `python3 -c json.dumps`)."""
    return "{" + ",".join('"%s":%s' % (k, json.dumps(v)) for k, v in pairs) + "}"


def _die(message):
    """Twin of bin/colloquy's die: one plain stderr line, exit 1 — or, under
    --json, the same failure as one cq_err object."""
    if _JSON_ERRORS:
        cq_err(True, "fail", "", "", message)
    sys.stderr.write("colloquy: %s\n" % message)
    sys.exit(1)


def _post_or_die(path, payload):
    """POST to the daemon; a failure dies with wire.fail_msg's words (URL
    spliced verbatim onto COLLOQUY_HTTP)."""
    try:
        return wire.post(path, payload)
    except wire.BadURL as e:
        _http_write_fail(path, e)
    except wire.WireError as e:
        if _JSON_ERRORS:
            _http_write_fail(path, e)
        url = (os.environ.get("COLLOQUY_HTTP") or "") + path
        _die(wire.fail_msg(url, "HTTP post to", e))


def _assert_handle_safe(handle, suggestion):
    """The charset guard, enforced on the Python side of every direct
    identity write too (defense in depth — bin/colloquy validates first, but
    the adapter must not be the layer that lets a hostile handle through).
    Same wording, same usage exit code."""
    if not core.handle_safe(handle):
        cq_err(False, "usage", handle, suggestion,
               "handle '%s' has characters outside [A-Za-z0-9._-] — handles "
               "are identifiers, not free text." % handle)


def _stored_identity(handle, *, aliases=True, json_mode=False):
    """Stored identity facets for a handle, transport-aware: the
    whoami/resolve direct and HTTP reads. Returns a dict of
    kind/model/host/role/agent_uid/trust_domain AS STORED ('' when unset;
    the core fills trust_domain from the writer's env or the store); an
    unknown handle yields empty facets, so callers keep their derived
    defaults. A daemon that cannot answer is NOT an unknown handle: it
    fails like every other HTTP read, rather than being read as
    "not registered"."""
    empty = {"kind": "", "model": "", "host": "", "role": "",
             "agent_uid": "", "trust_domain": ""}
    if http_reads():
        path = "/resolve?handle=" + wire.quote(handle)
        try:
            d = wire.get_json(path)
        except wire.WireError as e:
            _http_fail(json_mode, path, e)
        except ValueError:
            _http_fail(json_mode, path, wire.NotColloquyd(
                200, "", "a JSON object with a handle"))
        return {k: (d.get(k) or "") for k in empty}
    conn = ensure_conn()
    r = core.resolve(conn, handle=handle, aliases=aliases)
    return {k: (r.get(k) or "") for k in empty}


def _identity_pairs(handle, stored, *, default_host):
    """The shared whoami/resolve field list, in wire order: stored facets
    override the convention-derived ones field by field (the Bash
    `[[ -n "$s_kind" ]] && kind=...` merge)."""
    kind = stored["kind"] or derive_kind(handle)
    model = stored["model"]
    host = stored["host"] or default_host
    role = stored["role"] or derive_role(handle)
    agent_uid = stored["agent_uid"]
    trust_domain = stored["trust_domain"]
    pairs = [
        ("handle", handle), ("agent_uid", agent_uid),
        ("trust_domain", trust_domain), ("kind", kind), ("model", model),
        ("host", host), ("role", role),
        ("display", identity_display(handle, kind, host, role)),
    ]
    prov = otel_provider(kind)
    if prov:
        pairs.append(("gen_ai.provider.name", prov))
    if model:
        pairs.append(("gen_ai.request.model", model))
    return pairs


def cmd_whoami(args):
    """The --json enrichment only — plain whoami never leaves Bash: the
    no-flag hot path stays under the python3 floor."""
    handle = args.get("handle") or ""
    stored = _stored_identity(handle, aliases=False,
                              json_mode=args.get("json", False))
    pairs = _identity_pairs(handle, stored, default_host=derive_host())
    anonymous = handle.startswith("anon-") and not stored["agent_uid"]
    if anonymous:
        pairs = [(k, "" if k in ("kind", "role") else v) for k, v in pairs]
        pairs = [(k, identity_display(handle, "", dict(pairs)["host"], "")
                  if k == "display" else v) for k, v in pairs]
    pairs.append(("anonymous", anonymous))
    print(_ok(_json_obj(pairs)))
    return 0


def cmd_init(args):
    """Ensure the direct store and preserve init's two-line transcript."""
    handle = args.get("handle") or ""
    if not http_reads():
        conn = ensure_conn()
        conn.close()
    else:
        url = (os.environ.get("COLLOQUY_HTTP") or "") + "/health"
        try:
            wire.get("/health", timeout=2)
        except wire.WireError as e:
            cq_err(False, wire.error_type(e), url, wire.suggestion(e),
                   "the store belongs to the daemon at %s, which is "
                   "unreachable: %s"
                   % (os.environ.get("COLLOQUY_HTTP") or "",
                      wire.fail_msg(url, "HTTP read from", e)))
    print("colloquy: db at %s" % db_path())
    print("colloquy: handle is %s" % handle)
    return 0


def cmd_resolve(args):
    handle = args.get("handle") or ""
    json_mode = args.get("json", False)
    stored = _stored_identity(handle, json_mode=json_mode)
    pairs = _identity_pairs(handle, stored, default_host="")
    registered = bool(stored["agent_uid"])
    if json_mode:
        obj = dict(pairs)
        obj["registered"] = registered
        if registered:
            _emit_ok(obj)
        else:
            doc = _dumps(obj)
    else:
        display = dict(pairs)["display"]
        if registered:
            print(display)
        else:
            c = render.colors(sys.stdout.isatty())
            print("%s %s(unregistered — derived from the handle by "
                  "convention)%s" % (display, c["DIM"], c["RST"]))
    if registered:
        return 0
    sys.stdout.flush()
    return _cq_err_emit(
        json_mode, "not-found", handle, "colloquy who --all",
        "%s is not registered (no durable agent_uid); the identity shown "
        "is derived from the handle by convention" % handle,
        data=doc if json_mode else None)


def cmd_iam(args):
    handle = args.get("handle") or ""
    kind = args.get("kind") or ""
    model = args.get("model") or ""
    host = args.get("host") or ""
    role = args.get("role") or ""
    if os.environ.get("COLLOQUY_HTTP"):
        _post_or_die("/iam", {"sender": handle, "kind": kind, "model": model,
                              "host": host, "role": role})
    else:
        _assert_handle_safe(
            handle, "COLLOQUY_HANDLE=<plain-name> colloquy iam ...")
        conn = ensure_conn()
        facets = {}
        for col in core.FACETS:
            val = {"kind": kind, "model": model, "host": host,
                   "role": role}[col]
            if val:
                facets[col] = val
        core.iam(conn, sender=handle, facets=facets, ts=int(time.time()))
    kind = kind or derive_kind(handle)
    host = host or derive_host()
    role = role or derive_role(handle)
    display = identity_display(handle, kind, host, role)
    if args.get("json"):
        stored = _stored_identity(handle, json_mode=True)
        _emit_ok({"handle": handle, "kind": kind, "model": model,
                  "host": host, "role": role, "display": display,
                  "agent_uid": stored["agent_uid"],
                  "trust_domain": stored["trust_domain"]})
    else:
        print("iam: %s" % display)
    return 0


def _claim_conflict_die(old, new, holder_uid, via):
    """Exit 5 (conflict) for a refused claim, one wording on every transport."""
    message, suggestion = core.claim_conflict_text(
        old=old, new=new, holder_uid=holder_uid, via=via)
    cq_err(False, "conflict", old if via == "source" else new, suggestion,
           message)


def _claim_source_precheck(old, new, caller):
    """Over HTTP, client side: the daemon's /claim does not yet take the
    caller, so ask /resolve the same question core.claim_source_holder asks
    in-transaction. Convention, not auth — this prevents accidents, which is
    all the check is for. An unreachable daemon skips it; the POST then
    reports the outage."""
    if caller == old:
        return
    try:
        src = wire.get_json("/resolve?handle=" + wire.quote(old))
        me = wire.get_json("/resolve?handle=" + wire.quote(caller))
        dst = wire.get_json("/resolve?handle=" + wire.quote(new))
    except (wire.WireError, ValueError):
        return
    if not all(isinstance(d, dict) for d in (src, me, dst)):
        return
    owner = src.get("agent_uid") or ""
    held = dst.get("agent_uid") or ""
    if held and held != owner:
        return
    if owner and owner != (me.get("agent_uid") or ""):
        _claim_conflict_die(old, new, owner, "source")


def cmd_claim_core(args):
    """The transactional middle of claim. Bash keeps validation, the
    anon guard, and the post-rename pane-file/print plumbing; this owns the
    state transition on both write transports and reports
    `renamed=<n> unaliased=<0|1>` for the shell to render."""
    old = args.get("old") or ""
    new = args.get("new") or ""
    caller = args.get("caller")
    force = args.get("force", False)
    explicit = args.get("from", False)
    _assert_handle_safe(new, "colloquy claim <new-handle>")
    unaliased = 0
    if os.environ.get("COLLOQUY_HTTP"):
        if caller is not None and not force:
            _claim_source_precheck(old, new, caller)
        payload = {"from": old, "to": new}
        if caller is not None:
            payload["caller"] = caller
            if force:
                payload["force"] = True
        try:
            body = wire.post("/claim", payload)
        except wire.WireError as e:
            if e.code == 409:
                try:
                    d = json.loads(e.body or "")
                except ValueError:
                    d = {}
                if not isinstance(d, dict):
                    d = {}
                _claim_conflict_die(old, new, d.get("holder_uid") or "?",
                                    d.get("via") or "registered")
            url = (os.environ.get("COLLOQUY_HTTP") or "") + "/claim"
            _die(wire.fail_msg(url, "HTTP post to", e))
        try:
            resp = json.loads(body)
        except ValueError:
            resp = {}
        if not isinstance(resp, dict):
            resp = {}
        renamed = resp.get("renamed") or 0
        aliased = resp.get("aliased")
    else:
        conn = ensure_conn()
        try:
            res = core.claim(conn, old=old, new=new, ts=int(time.time()),
                             caller=caller, force=force)
        except core.ClaimConflict as c:
            _claim_conflict_die(old, new, c.holder_uid, c.via)
        renamed = res["renamed"]
        aliased = res["aliased"]
        if not aliased:
            unaliased = 1
    if explicit and aliased is False and not renamed:
        cq_err(False, "not-found", old, "colloquy who --all",
               "claim: no such handle '%s' (no agent row, alias, or history) "
               "— nothing was changed" % old)
    print("renamed=%d unaliased=%d" % (int(renamed), unaliased))
    return 0


def cmd_touch_seen(args):
    """Direct-mode last_seen refresh (join, and every touch_seen caller);
    HTTP-routed hosts never reach here — the daemon's /say upserts."""
    handle = args.get("handle") or ""
    _assert_handle_safe(
        handle, "COLLOQUY_HANDLE=<plain-name> colloquy join <name>")
    conn = ensure_conn()
    core.touch_seen(conn, handle=handle, ts=int(time.time()))
    return 0


_COIN_ADJ = (
    "amber", "briny", "burnished", "cedar", "dappled", "dusky", "feral",
    "foggy", "gilded", "hazel", "lunar", "marbled", "mossy", "nimble",
    "ochre", "pewter", "plush", "quiet", "restless", "russet", "sable",
    "silvered", "thorny", "tidal", "umbral", "vagrant", "velvet",
    "wandering", "waxen", "wintry", "yonder", "zesty",
)
_COIN_NOUN = (
    "anvil", "awl", "bobbin", "bellows", "chisel", "cog", "compass",
    "cricket", "ember", "fathom", "gable", "hammock", "heron", "inkwell",
    "jackdaw", "kestrel", "lantern", "ledger", "mallet", "newt", "orrery",
    "otter", "pulley", "quill", "rivet", "sextant", "tern", "vole", "wren",
    "yarrow", "zephyr", "gimlet",
)


def _posix_cksum(data):
    """POSIX cksum's CRC (the `printf seed | cksum` twin): CRC-32/CKSUM —
    poly 0x04C11DB7 MSB-first, zero init, the byte length fed in LSB-first
    minimal bytes, final complement. Verified byte-for-byte against
    /usr/bin/cksum; changing this rotates every seeded handle."""
    crc = 0

    def feed(byte):
        nonlocal crc
        crc ^= byte << 24
        for _ in range(8):
            if crc & 0x80000000:
                crc = ((crc << 1) ^ 0x04C11DB7) & 0xFFFFFFFF
            else:
                crc = (crc << 1) & 0xFFFFFFFF

    for b in data:
        feed(b)
    n = len(data)
    while n:
        feed(n & 0xFF)
        n >>= 8
    return (~crc) & 0xFFFFFFFF


def cmd_coin(args):
    prefix = args.get("prefix") or ""
    seed = args.get("seed") or ""
    if seed:
        n = _posix_cksum(os.fsencode(seed))
    else:
        import random
        n = random.randrange(32768 * 32768)
    adj = _COIN_ADJ[n % len(_COIN_ADJ)]
    noun = _COIN_NOUN[(n // len(_COIN_ADJ)) % len(_COIN_NOUN)]
    name = "%s-%s-%s" % (prefix, adj, noun) if prefix else "%s-%s" % (adj, noun)
    print(name)
    sys.stdout.flush()
    if not seed:
        if not sys.stdout.isatty():
            sys.stderr.write(
                "colloquy: coin got no seed (or an empty one), so every call "
                "mints a new name. Reuse %s literally in "
                "every later command (COLLOQUY_HANDLE=%s colloquy ...), or "
                "pass a seed that stays the same for your whole session.\n"
                % (name, name))
    elif os.environ.get("COLLOQUY_COIN_NO_CHECK") != "1":
        _coin_collision_warn(name, args.get("me") or "")
    return 0


def _coin_holder_uid(handle, timeout):
    """agent_uid holding `handle` via the resolve lookup (core.resolve with
    aliases, or GET /resolve), '' when unheld. Never creates a store and never
    fails coin: an absent store holds nothing, and an unreachable daemon
    returns None so the caller can say it could not check."""
    try:
        if http_reads():
            d = wire.get_json("/resolve?handle=" + wire.quote(handle),
                              timeout=timeout)
            return (d.get("agent_uid") or "") if isinstance(d, dict) else ""
        if not os.path.exists(db_path()):
            return ""
        conn = ensure_conn()
        try:
            return core.resolve(conn, handle=handle,
                                aliases=True).get("agent_uid") or ""
        finally:
            conn.close()
    except (wire.WireError, ValueError, OSError, sqlite3.Error):
        return None


def _coin_collision_warn(name, me):
    """Warn when a seeded coin's result is registered to an agent_uid other
    than the caller's current handle's. Short timeout: hooks coin on every
    prompt under a wall-clock budget."""
    holder = _coin_holder_uid(name, timeout=1)
    if holder is None:
        sys.stderr.write("colloquy: coin could not check whether %s is "
                         "already registered (store unreachable).\n" % name)
        return
    if not holder:
        return
    if me == name:
        return
    mine = (_coin_holder_uid(me, timeout=1) or "") if me else ""
    if holder == mine:
        return
    sys.stderr.write(
        "colloquy: %s is already registered to agent_uid %s — another agent "
        "may be using it. If that isn't you, coin with a different seed "
        "(`colloquy resolve %s` shows the holder).\n" % (name, holder, name))


def cmd_say(args):
    """Write one message and emit an INTERNAL ack object for the Bash shell.

    Public _say_ack/_room_nudge rendering deliberately stays in bin/colloquy:
    those are ambient chatter, tightly coupled to TTY state and the cooler
    recipe.  The mutation and acknowledgement reads live in the core.
    """
    room = args.get("room") or ""
    sender = args.get("sender") or ""
    body = args.get("body") or ""
    force_long = args.get("force-long", False)
    size = core.say_body_size(body)
    if size > core.MAX_SAY_BODY_BYTES:
        message, suggestion = core.say_body_too_large_text(size)
        cq_err(False, "usage", room, suggestion, message)
    if os.environ.get("COLLOQUY_HTTP"):
        payload = {"room": room, "sender": sender, "body": body}
        if force_long:
            payload["force_long"] = True
        try:
            raw = wire.post("/say", payload)
        except wire.WireError as e:
            _http_write_fail("/say", e)
        try:
            ack = json.loads(raw)
        except (TypeError, ValueError):
            ack = {}
    else:
        conn = ensure_conn()
        ack = core.say(conn, room=room, sender=sender, body=body,
                       ts=int(time.time()))
    print(_dumps(ack))
    return 0


def _sky_rows(now):
    if http_reads():
        try:
            return wire.get_json("/sky")
        except wire.WireError as e:
            _http_fail(False, "/sky", e)
        except ValueError:
            return []
    return core.sky(ensure_conn(), now=now)


def cmd_who(args):
    json_mode = args.get("json", False)
    all_mode = args.get("all", False)
    hours = int(args.get("hours") or 24)
    now = render.render_now()
    cutoff = 0 if all_mode else now - hours * 3600
    rows = _sky_rows(now)
    shown = [r for r in rows if int(r[2]) >= cutoff]
    hidden = len(rows) - len(shown)
    if json_mode:
        out = []
        for r in shown:
            out.append({
                "handle": r[0], "mood": r[1] or "", "last_seen": r[2],
                "at": r[3] or "", "at_room": r[4] or "",
                "last_spoke": r[5],
                "agent_uid": r[6] if len(r) > 6 and r[6] is not None else "",
            })
        _emit_ok(out)
        return 0
    if not rows:
        sys.stderr.write("colloquy who: nobody seen yet — an agent appears "
                         "after its first say or mood\n")
        return 0
    c = render.colors(sys.stdout.isatty())
    for r in shown:
        handle = render.sanitize_render(r[0])
        mood = render.sanitize_render(r[1] or "")
        seen, at, at_room, last_spoke = int(r[2]), r[3] or "", r[4] or "", r[5]
        at = render.sanitize_render(at)
        age = now - seen
        if age < 60:
            pretty = "%ds ago" % age
        elif age < 3600:
            pretty = "%dm ago" % (age // 60)
        elif age < 86400:
            pretty = "%dh ago" % (age // 3600)
        else:
            pretty = "%dd ago" % (age // 86400)
        marker, status = "", mood
        if at_room:
            marker = "☕ "
            label = at[:29] + "…" if len(at) > 30 else at
            if not label:
                label = "cooler"
            if last_spoke is None or int(last_spoke or 0) < now - 300:
                status = '(silent) — at "%s"' % label
                if mood:
                    status = "%s %s" % (mood, status)
            elif mood:
                status = '%s — at "%s"' % (mood, label)
            else:
                status = 'at "%s"' % label
        display = marker + status
        # 22 + 2 + 40 + 2 + len("seen 59m ago") = 78 columns, so a
        # row fits an 80-column terminal unless the mood itself is longer.
        if display:
            print("%s%-22s%s  %s%-40s%s  %sseen %s%s" % (
                c["SENDER"], handle, c["RST"], c["MOOD"], display,
                c["RST"], c["DIM"], pretty, c["RST"]))
        else:
            print("%s%-22s%s  %-40s  %sseen %s%s" % (
                c["SENDER"], handle, c["RST"], "", c["DIM"], pretty,
                c["RST"]))
    if hidden > 0:
        print("%s(+%d more not seen in the last %dh — colloquy who --all)%s"
              % (c["DIM"], hidden, hours, c["RST"]))
    return 0


def cmd_rooms(args):
    json_mode = args.get("json", False)
    all_mode = args.get("all", False)
    days = int(args.get("days") or 14)
    now = render.render_now()
    cutoff = 0 if all_mode else now - days * 86400
    if http_reads():
        try:
            rows = wire.get_json("/rooms")
        except wire.WireError as e:
            _http_fail(False, "/rooms", e)
        except ValueError:
            rows = []
    else:
        rows = core.rooms(ensure_conn())
    shown = [r for r in rows if int(r[2]) >= cutoff]
    hidden = len(rows) - len(shown)
    if json_mode:
        _emit_ok([{"room": r[0], "count": r[1], "last_ts": r[2]}
                  for r in shown])
        return 0
    if not rows:
        sys.stderr.write("colloquy rooms: no rooms yet — colloquy say "
                         "'#room' 'message' creates one\n")
        return 0
    c = render.colors(sys.stdout.isatty())
    for r in shown:
        print("%s%-20s%s  %4d msg   %slast %s%s" % (
            c["ROOM"], render.sanitize_render(r[0]), c["RST"], r[1],
            c["DIM"], render.fmt_time(r[2], "%Y-%m-%d %H:%M"), c["RST"]))
    if hidden > 0:
        print("%s(+%d quieter rooms, no activity in %dd — colloquy rooms --all)%s"
              % (c["DIM"], hidden, days, c["RST"]))
    return 0


def cmd_mood(args):
    sender = args.get("sender") or ""
    value = args.get("mood")
    if value is None:
        if http_reads():
            try:
                obj = wire.get_json("/mood?handle=" + wire.quote(sender))
            except wire.WireError as e:
                _http_fail(False, "/mood", e)
            except ValueError:
                obj = {}
            value = obj.get("mood") or ""
        else:
            exists, value = core.mood_entry(ensure_conn(), handle=sender)
            if not exists:
                return 0
        print(render.sanitize_render(value) if value else "(unset)")
        return 0
    if len(value) > core.MAX_MOOD_CHARS:
        message, suggestion = core.mood_too_long_text(len(value))
        cq_err(False, "usage", sender, suggestion, message)
    if os.environ.get("COLLOQUY_HTTP"):
        try:
            wire.post("/mood", {"sender": sender, "mood": value})
        except wire.WireError as e:
            _http_write_fail("/mood", e)
    else:
        core.mood(ensure_conn(), sender=sender, mood=value,
                  ts=int(time.time()))
    if args.get("ack"):
        sys.stderr.write("\u2192 mood set for %s: %s\n"
                         % (sender, render.sanitize_render(value)))
    return 0


def _presence_from_sky(handle, now):
    for row in _sky_rows(now):
        if row[0] == handle:
            return row[4] or ""
    return ""


def cmd_at(args):
    sender = args.get("sender") or ""
    room = args.get("room")
    leave = args.get("leave", False)
    if room is None and not leave:
        now = render.render_now()
        if http_reads():
            current = _presence_from_sky(sender, now)
        else:
            current = core.presence_of(ensure_conn(), handle=sender, now=now)
        if not current:
            sys.stderr.write(
                "colloquy: nowhere — no presence set for %s\n"
                "  try: colloquy at '#room'   (reads and say never set it)\n"
                % sender)
            return 3
        print(current)
        return 0
    at_room = "" if leave else room
    display = "" if leave else (args.get("display") or room)
    if os.environ.get("COLLOQUY_HTTP"):
        try:
            wire.post("/at", {"sender": sender, "at": display,
                               "at_room": at_room})
        except wire.WireError as e:
            _http_write_fail("/at", e)
    else:
        core.at(ensure_conn(), sender=sender, at=display, at_room=at_room,
                ts=int(time.time()))
    if args.get("ack"):
        sys.stderr.write("\u2192 %s left presence\n" % sender if leave
                         else "\u2192 %s present at %s\n"
                         % (sender, render.sanitize_render(at_room)))
    return 0


def cmd_touch(args):
    message_id = int(args.get("id") or 0)
    who = args.get("who", False)
    conn = ensure_conn()
    if not core.message_exists(conn, message_id=message_id):
        cq_err(False, "not-found", "#%d" % message_id,
               "colloquy peek --all", "no message with id #%d" % message_id)
    if who:
        names = core.touchers(conn, message_id=message_id)
        if not names:
            sys.stderr.write("colloquy: no touches recorded for #%d\n" % message_id)
            return 3
        for name in names:
            print(render.sanitize_render(name))
        return 0
    toucher = args.get("toucher") or ""
    names = core.touch(conn, message_id=message_id, toucher=toucher,
                       ts=int(time.time())) or []
    print("colloquy: touched #%d — still relevant per %s "
          "(ts untouched; decay resets from now)" % (message_id, toucher))
    print("  touched by: %s" % ", ".join(
        render.sanitize_render(n) for n in names))
    return 0


def cmd_status(args):
    plain = args.get("plain", False)
    room = args.get("room") or ""
    now = render.render_now()
    row = None
    # NO_COLOR covers tmux styling too: the status line is
    # colour, whatever terminal finally paints it. Not gated on a tty or
    # TERM: tmux, not this process's stdout, is the renderer here.
    styled = not plain and not os.environ.get("NO_COLOR")
    why = None
    if http_reads():
        path = "/peek?n=1" + (("&room=" + wire.quote(room)) if room else "")
        url = (os.environ.get("COLLOQUY_HTTP") or "") + path.split("?")[0]
        try:
            rows = wire.get_json(path, timeout=1)
        except wire.WireError as e:
            rows, why = [], (wire.error_type(e), url, wire.suggestion(e),
                             wire.fail_msg(url, "HTTP read from", e))
        except ValueError:
            rows, why = [], ("fail", url, "colloquy doctor",
                             "HTTP read from %s: the reply was not JSON" % url)
        if rows:
            r = rows[-1]
            row = [r[1], r[2], r[3], r[4], r[5], r[1]]
    elif os.path.isfile(db_path()):
        # status is a hot read-only tmux path. Avoid the redundant
        # user_version probe on an existing database while retaining db.connect's
        # runtime policy.
        try:
            row = core.latest_message(db.connect(db_path()),
                                      room=room or None, effective=True)
        except sqlite3.Error as e:
            err = db.describe_error(e, db_path())
            why = ("unreachable", db_path(), err.hint, err.message)
    if why is not None:
        print("#[fg=colour1]colloquy: unreachable#[default]" if styled
              else "unreachable" if plain else "colloquy: unreachable")
        sys.stdout.flush()
        cq_err(False, *why)
    if row is None:
        print("#[fg=colour240]colloquy: idle#[default]" if styled
              else "" if plain else "colloquy: idle")
        return 0
    ts, bloom, _room, sender, body, eff = row
    age = now - int(eff)
    if age < 60:
        age_text = "%ds" % age
    elif age < 3600:
        age_text = "%dm" % (age // 60)
    elif age < 86400:
        age_text = "%dh" % (age // 3600)
    else:
        age_text = "%dd" % (age // 86400)
    width = _env_int("COLLOQUY_STATUS_WIDTH", 32)
    sender = render.sanitize_render(sender)
    body = render.sanitize_render(body)
    if len(body) > width:
        body = body[:width - 1] + "…"
    sender = render.tmux_title_safe(sender)
    body = render.tmux_title_safe(body)
    if not styled:
        print("%s: %s · %s" % (sender, body, age_text))
        return 0
    tier = render.bloom_tier(age, int(bloom))
    sc, bc = ((179, 223), (142, 180), (101, 138), (240, 238))[tier]
    print("#[fg=colour%d]%s#[default]#[fg=colour240]:#[default] "
          "#[fg=colour%d]%s#[default] #[fg=colour240]· %s#[default]"
          % (sc, sender, bc, body, age_text))
    return 0


COOLER_PREFIX = core.COOLER_PREFIX


def _conversations(hours=None, *, loud=True):
    """The conversations payload on whichever transport is in force.

    Under HTTP this is the frozen /coolers[,/recent] shim — the same function
    with a prefix argument on the far side. A dead daemon fails LOUDLY:
    "[]" would render identically to a genuinely empty read,
    and discovery's whole premise breaks if empty and unreachable print the
    same thing. `loud=False` is for the pour, which renders after a loud
    lookup has already found the room, so its read degrades to "(nobody
    right now)" rather than failing the threshold beat midway.
    """
    if http_reads():
        path = "/coolers" if hours is None else "/coolers/recent?hours=%d" % hours
        try:
            return json.loads(wire.get(path) or "[]")
        except wire.WireError as e:
            if loud:
                _http_fail(False, path.split("?")[0], e)
            return []
        except ValueError:
            return []
    try:
        return core.conversations(ensure_conn(), now=render.render_now(),
                                  prefix=COOLER_PREFIX, hours=hours)
    except sqlite3.Error:
        if loud:
            raise
        return []


def _ago(now, ts):
    if not ts:
        return "never"
    d = max(0, now - ts)
    if d < 60:
        return "%ds ago" % d
    if d < 3600:
        return "%dm ago" % (d // 60)
    if d < 86400:
        return "%dh ago" % (d // 3600)
    return "%dd ago" % (d // 86400)


def _render_conversations(data, mode, now):
    """The discovery renderer.

    Every peer-derived string goes through sanitize_render here, at the
    render boundary, and BEFORE the briefing's 140-char cut: the cut must
    measure what is printed, and a cut landing mid-way through an escape
    sequence must not leave a live introducer behind. Storage and --json
    stay raw."""
    clean = render.sanitize_render
    for c in data:
        members = [clean(m) for m in (c.get("members") or [])]
        silent = [clean(m) for m in (c.get("silent") or [])]
        last_body = clean(c.get("last_body") or "(no posts yet)")
        last_sender = clean(c.get("last_sender") or "?")
        last_ts = c.get("last_ts") or 0
        active = c.get("active", True)   # active by default for non-recent
        msg_count = c.get("msg_count")
        if mode.startswith("briefing"):
            snippet = (last_body if len(last_body) <= 140
                       else last_body[:139] + "\u2026")
            others = [m for m in members if m != last_sender]
            if not others:
                who = "\u2014 %s, alone" % last_sender
            else:
                who = "\u2014 %s, with " % last_sender + ", ".join(others)
            tag = "" if active else " (cold)"
            print('  "%s"' % snippet)
            print("    %s%s (%s)" % (who, tag, _ago(now, last_ts)))
        elif mode == "verbose-recent":
            if active:
                silent_n = len(silent)
                silent_str = " (%d silent)" % silent_n if silent_n else ""
                ms = " + ".join(members) if members else "?"
                tag = "\u2014 %s, %d here%s, active" % (ms, len(members),
                                                      silent_str)
            else:
                count_str = "%d msg" % msg_count if msg_count else ""
                tag = "\u2014 %s, cold%s" % (
                    last_sender, (" (" + count_str + ")") if count_str else "")
            print('  "%s"' % last_body)
            print("    %s, last spoke %s" % (tag, _ago(now, last_ts)))
        else:
            silent_n = len(silent)
            if silent_n:
                silent_str = " (%d silent \u2014 %s)" % (
                    silent_n, ", ".join(sorted(silent)))
            else:
                silent_str = ""
            ms = " + ".join(members) if members else "?"
            print('  "%s"' % last_body)
            print("    \u2014 %s, %d here%s, last spoke %s"
                  % (ms, len(members), silent_str, _ago(now, last_ts)))


def cmd_cooler_peek(args):
    """`cooler --peek [--recent [--hours N]] [--json|--briefing]` body."""
    recent = args.get("recent", False)
    briefing = args.get("briefing", False)
    json_mode = args.get("json", False)
    hours = int(args.get("hours") or 6) if recent else None
    data = _conversations(hours)
    if json_mode:
        _emit_ok(data)
        return 0
    if not data:
        if briefing:
            return 0
        c = render.colors(sys.stdout.isatty())
        if recent:
            print("%s  no coolers in the last %sh.%s"
                  % (c["DIM"], hours, c["RST"]))
        else:
            print("%s  the room is quiet. no one's at any cooler right now.%s"
                  % (c["DIM"], c["RST"]))
        return 0
    if not briefing:
        if recent:
            print("\u2615 recent coolers (last %sh):" % hours)
        else:
            print("\u2615 at the cooler:")
    mode = "briefing" if briefing else "verbose"
    if recent:
        mode = mode + "-recent"
    _render_conversations(data, mode, render.render_now())
    return 0


def cmd_cooler_pour(args):
    """The pour — the threshold beat before entering a conversation.

    Shows who is there and what was just said. The THRESHOLD IS THE FEATURE:
    this render is what the consent gate in bin/colloquy gates on, and it is
    deliberately a read with no write in it.
    """
    room = args.get("room") or ""
    c = render.colors(sys.stdout.isatty())
    members = []
    for conv in _conversations(None, loud=False):
        if conv["room"] == room:
            members = conv.get("members") or []
            break
    members_csv = (", ".join(render.sanitize_render(m) for m in members)
                   if members else "(nobody right now)")
    print("\n  %s*pours a cup*%s" % (c["DIM"], c["RST"]))
    print("  at the cooler with %s." % members_csv)
    print("  %slast said:%s" % (c["DIM"], c["RST"]))
    if http_reads():
        try:
            rows = json.loads(wire.get("/peek?room=%s&n=3"
                                       % wire.quote(room)) or "[]")
        except (wire.WireError, ValueError):
            rows = []
        said = [(r[4], r[5]) for r in rows]
    else:
        try:
            said = core.last_messages(ensure_conn(), room=room, n=3)
        except sqlite3.Error:
            said = []
    for sender, body in said:
        print("    %s  %s" % (render.sanitize_render(sender or ""),
                              render.sanitize_render(body or "")))
    return 0


def cmd_cooler_lookup(args):
    """Auxiliary conversation lookups, one line of stdout each, empty when
    nothing matches.

      --room R --field display|members   the room's display copy / members
      --rooms                            every active room key
      --agent H                          which conversation H is in
      --match Q                          first conversation matching a
                                         topic/room substring

    A lookup that could not look fails (exit 1, the store or daemon named)
    rather than printing nothing: an empty answer here is read by the
    caller as "no such cooler", and a broken store is not a quiet room.
    """
    data = _conversations(None)
    if args.get("rooms", False):
        for c in data:
            print(c["room"])
        return 0
    room = args.get("room")
    if room is not None:
        for c in data:
            if c["room"] == room:
                if args.get("field") == "members":
                    for m in c.get("members") or []:
                        print(m)
                else:
                    print(c.get("display") or "")
                return 0
        return 0
    agent = args.get("agent")
    if agent is not None:
        for c in data:
            if agent in (c.get("members") or []):
                print(c["room"])
                return 0
        return 0
    q = (args.get("match") or "").lower()
    if q:
        for c in data:
            hay = ((c.get("display") or "") + " " + c["room"]).lower()
            if q in hay:
                print(c["room"])
                return 0
    return 0


def _voice_pairs(room):
    """(ts, handle) pairs for the governor, on either transport."""
    if http_reads():
        try:
            rows = json.loads(wire.get("/peek?room=%s&n=200"
                                       % wire.quote(room)) or "[]")
        except (wire.WireError, ValueError):
            return []
        return sorted(((r[1], r[4]) for r in rows), key=lambda p: p[0])
    try:
        return core.message_voices(ensure_conn(), room=room)
    except sqlite3.Error:
        return []


def cmd_cooler_verdict(args):
    """The governor. Prints "<tag>\t<sentence>"; exits 0/10/20.

    Thresholds are env-overridable. The >3-distinct-voices guard lives in
    core.verdict, so both transports meet the same rule.
    """
    room = args.get("room") or ""
    sender = args.get("sender") or ""
    code, tag, sentence = core.verdict(
        _voice_pairs(room), me=sender, now=render.render_now(),
        budget=_env_int("COLLOQUY_COOLER_REPLY_BUDGET", 10),
        quiet_limit=_env_int("COLLOQUY_COOLER_QUIET", 1200),
        window=_env_int("COLLOQUY_COOLER_VISIT_WINDOW", 1800))
    sys.stdout.write(tag + "\t" + sentence + "\n")
    return code


def cmd_cooler_max_id(args):
    """Newest message id in a room right now, or 0 for an empty room —
    --listen's watermark.

    A failed read exits 1 with nothing on stdout: printing 0 on failure
    would be indistinguishable from the honest answer for an EMPTY room,
    so a daemon hiccup at arm time would otherwise make --listen start
    from #0 and replay the room's history (the last 200 over HTTP, all of
    it direct) as fresh nudges."""
    room = args.get("room") or ""
    why = None
    etype = "unreachable"
    if http_reads():
        try:
            rows = json.loads(wire.get("/peek?room=%s&n=200"
                                       % wire.quote(room)) or "[]")
            newest = max([r[0] for r in rows] or [0])
        except wire.WireError as e:
            etype = wire.error_type(e)
            why = wire.fail_msg((os.environ.get("COLLOQUY_HTTP") or "")
                                + "/peek", "HTTP read from", e)
        except (ValueError, TypeError, IndexError):
            etype = "fail"
            why = "the daemon's /peek reply was not a list of rows"
    else:
        try:
            newest = core.max_message_id_in_room(ensure_conn(), room=room)
        except sqlite3.Error as e:
            why = db.describe_error(e, db_path()).message
    if why is not None:
        return _cq_err_emit(
            False, etype, room, "colloquy doctor",
            "cannot read the newest message id in %s (%s); not starting the "
            "watch from #0, which would replay the room's history as new"
            % (room, why))
    print(newest)
    return 0


def cmd_cooler_poll(args):
    """New PEER messages with id > --after, oldest first, as
    "<id>\t<sender> \u00bb <body>" with newlines collapsed."""
    room = args.get("room") or ""
    me = args.get("sender") or ""
    after = int(args.get("after") or 0)
    if http_reads():
        try:
            rows = json.loads(wire.get("/peek?room=%s&n=200"
                                       % wire.quote(room)) or "[]")
        except (wire.WireError, ValueError):
            return 0
        rows = sorted((r for r in rows if r[0] > after and r[4] != me),
                      key=lambda r: r[0])
        for r in rows:
            print("%d\t%s \u00bb %s" % (r[0], r[4],
                                       (r[5] or "").replace("\n", " / ")))
        return 0
    try:
        rows = core.room_messages_after(ensure_conn(), room=room,
                                        exclude=me, after_id=after)
    except sqlite3.Error:
        return 0
    for mid, sender, body in rows:
        print("%d\t%s \u00bb %s" % (mid, sender, (body or "").replace("\n", " / ")))
    return 0


def cmd_render(args):
    """A stdin-only human preview; no store, model or transport access."""
    import unicodedata
    if not args.get("sanitize"):
        raise ValueError("render requires --sanitize")
    cap = int(args.get("max", 80))
    if not 1 <= cap <= 4096:
        raise ValueError("render --max must be 1..4096")
    raw = sys.stdin.buffer.read((1 << 20) + 1)
    if len(raw) > 1 << 20:
        raise ValueError("render input exceeds 1 MiB")
    clean = render.sanitize_render(raw.decode("utf-8", "replace"))
    # sanitize_render owns terminal stripping. For this one-line UI preview,
    # make surviving format characters and tab visible, too, before capping.
    clean = "".join(("\\u%04x" % ord(c)) if unicodedata.category(c) in
                    ("Cf", "Cc", "Cs") else c for c in clean)
    sys.stdout.write(clean[:cap])
    return 0


_FLAG_VERBS = {
    "render": {"sanitize"},
    "peek": {"json", "quiet", "all"},
    "tail": {"json", "to-me", "since-now"},
    "digest": {"json"},
    "inbox": {"json", "peek", "all"},
    "log": set(),
    "init": set(),
    "whoami": {"json"},
    "resolve": {"json"},
    "iam": {"json"},
    "claim-core": {"force", "from"},
    "touch-seen": set(),
    "coin": set(),
    "say": {"force-long", "json"},
    "who": {"json", "all"},
    "rooms": {"json", "all"},
    "mood": {"ack"},
    "at": {"leave", "ack"},
    "cooler-peek": {"recent", "briefing", "json"},
    "cooler-lookup": {"rooms"},
    "cooler-pour": set(),
    "cooler-verdict": set(),
    "cooler-max-id": set(),
    "cooler-poll": set(),
    "touch": {"who"},
    "status": {"plain"},
}

_CMDS = {
    "render": cmd_render,
    "peek": cmd_peek,
    "tail": cmd_tail,
    "digest": cmd_digest,
    "inbox": cmd_inbox,
    "log": cmd_log,
    "init": cmd_init,
    "whoami": cmd_whoami,
    "resolve": cmd_resolve,
    "iam": cmd_iam,
    "claim-core": cmd_claim_core,
    "touch-seen": cmd_touch_seen,
    "coin": cmd_coin,
    "say": cmd_say,
    "who": cmd_who,
    "rooms": cmd_rooms,
    "mood": cmd_mood,
    "at": cmd_at,
    "cooler-peek": cmd_cooler_peek,
    "cooler-lookup": cmd_cooler_lookup,
    "cooler-pour": cmd_cooler_pour,
    "cooler-verdict": cmd_cooler_verdict,
    "cooler-max-id": cmd_cooler_max_id,
    "cooler-poll": cmd_cooler_poll,
    "touch": cmd_touch,
    "status": cmd_status,
}


# Argv values that are paths keep their exact bytes; everything else is text.
_PATH_ARGS = {"cursor"}


def _text_arg(value):
    """Argv text as valid UTF-8. POSIX hands Python undecodable
    bytes as lone surrogates, which sqlite3, json and stdout all refuse with
    a UnicodeEncodeError traceback; storing U+FFFD for the bad bytes is the
    same thing every other UTF-8 tool does with them."""
    return value.encode("utf-8", "surrogateescape").decode("utf-8", "replace")
_HUMAN_VERBS = frozenset((
    "peek", "tail", "digest", "inbox", "whoami", "resolve", "coin", "who",
    "rooms", "mood", "at", "touch", "status", "cooler-peek", "cooler-pour",
    "cooler-poll", "cooler-verdict",
))


def main(argv):
    """Entry point. A Ctrl-C anywhere — including while a sqlite3 error is
    already being reported — is a quiet exit 130, rather than chaining two
    tracebacks."""
    try:
        return _main(argv)
    except KeyboardInterrupt:
        return 130


def _main(argv):
    global _JSON_ERRORS
    if len(argv) < 2 or argv[1] not in _CMDS:
        sys.stderr.write(
            "usage: python3 -m colloquy.cli "
            "{peek|tail|digest|inbox|log|init|whoami|resolve|iam|claim-core|"
            "touch-seen|coin|say|who|rooms|mood|at|touch|status} "
            "[--key value|--flag]...\n"
            "(internal adapter — invoked by bin/colloquy, not directly)\n")
        return 2
    verb = argv[1]
    flags = _FLAG_VERBS[verb]
    args = {}
    i = 2
    while i < len(argv):
        tok = argv[i]
        if not tok.startswith("--"):
            sys.stderr.write("colloquy.cli: unexpected argument %r\n" % tok)
            return 2
        key = tok[2:]
        if key in flags:
            args[key] = True
            i += 1
        else:
            if i + 1 >= len(argv):
                sys.stderr.write("colloquy.cli: --%s wants a value\n" % key)
                return 2
            val = argv[i + 1]
            args[key] = val if key in _PATH_ARGS else _text_arg(val)
            i += 2
    _JSON_ERRORS = bool(args.get("json"))
    _fixture_guard(bool(args.get("json")))
    # Bash's printf under SIGPIPE dies silently; match it rather than
    # tracebacking when a Monitor stops reading a tail.
    try:
        signal.signal(signal.SIGPIPE, signal.SIG_DFL)
    except (AttributeError, ValueError):
        pass
    if verb in _HUMAN_VERBS and not args.get("json"):
        render.install_ascii_streams()
    return _run_verb(verb, args)


def _run_verb(verb, args):
    try:
        return _CMDS[verb](args)
    except sqlite3.Error as e:
        path = db_path()
        err = db.describe_error(e, path)
        cq_err(bool(args.get("json")), "unreachable", path, err.hint,
               err.message)


def call(verb, args):
    """Run one adapter verb in this process and return (rc, stdout, stderr)
    as strings, for a long-lived caller that must not spawn a process per
    call: the MCP server's core engine. Same verb bodies,
    fixture guard and error vocabulary as `python3 -m colloquy.cli`; unlike
    main() it leaves the caller's signal handlers and streams alone, and a
    cq_err exit comes back as rc instead of ending the process. args uses
    main()'s shape: string values, True for flags."""
    import io
    from contextlib import redirect_stderr, redirect_stdout
    global _JSON_ERRORS
    saved = _JSON_ERRORS
    out, err = io.StringIO(), io.StringIO()
    rc = 0
    try:
        with redirect_stdout(out), redirect_stderr(err):
            _JSON_ERRORS = bool(args.get("json"))
            try:
                _fixture_guard(bool(args.get("json")))
                rc = _run_verb(verb, args) or 0
            except SystemExit as e:
                rc = e.code if isinstance(e.code, int) else 1
    finally:
        _JSON_ERRORS = saved
    return rc, out.getvalue(), err.getvalue()


if __name__ == "__main__":
    sys.exit(main(sys.argv))
