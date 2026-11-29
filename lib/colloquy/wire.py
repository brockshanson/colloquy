"""HTTP client for the CLI adapter.

urllib.request in place of curl, keeping bin/colloquy's error vocabulary:
a request either returns the daemon's body text, or raises WireError
carrying what fail_msg needs — the HTTP status + body when the
daemon answered at all, or code None (the old literal CONN) when the
connection itself failed. The caller decides whether that is fatal
(cq_err fail) or a retry (a tail poll tick).

Also owns the positional-row → flat-object mapping the Bash side kept in
CQ_PEEK_ROW_JQ. The daemon's /peek row is APPEND-ONLY:
[id, ts, bloom, room, sender, body, agent_uid, mood, raw_body] — position 5
is the one-line flattened body, position 8 the raw multiline one;
the // fallbacks keep old daemons working.
"""
import functools
import http.client
import io
import json
import os
import shlex
import socket
import time
import urllib.error
import urllib.parse
import urllib.request


class WireError(Exception):
    """A failed HTTP exchange. code is the int status for a daemon answer
    >= 400, None when the connection itself failed (the old CONN case).
    error_type is the --json envelope's "error" for this failure; callers
    that render one read it rather than branching on subclasses. A failure
    with no status (the connection itself) is "unreachable"; a daemon that
    answered >= 400 is "fail" (docs/cli-contract.md §2.4)."""

    @property
    def error_type(self):
        return "unreachable" if self.code is None else "fail"

    def __init__(self, code, body):
        super().__init__(code, body)
        self.code = code
        self.body = body


class BadURL(WireError):
    """COLLOQUY_HTTP itself is unusable: not a daemon
    answer and not a dead daemon, so neither the "daemon answered" nor the
    liveness wording may describe it. code stays None for callers that
    only branch on code; fail_msg and suggestion recognize the subclass."""

    error_type = "usage"

    def __init__(self, base, reason):
        super().__init__(None, reason)
        self.base = base
        self.reason = reason


class NotColloquyd(WireError):
    """Something answered COLLOQUY_HTTP with a 2xx, but not with the
    daemon's reply for that endpoint: another dev server on the port, a
    stale tunnel, a typo. Counting that as success
    printed "posted" for a note that went nowhere, so it is a failure.
    code is the 2xx status; body is what came back."""

    error_type = "unreachable"

    def __init__(self, code, body, expected):
        super().__init__(code, body)
        self.expected = expected


class NotHTTP(WireError):
    """Something accepted the connection but did not complete an HTTP reply:
    an SSH banner on a mixed-up tunnel port, or a daemon that died
    mid-response. The stdlib HTTP layer raises
    HTTPException for those, which is neither OSError nor URLError, so it escaped as a
    traceback. code stays None: nothing colloquyd-shaped answered, so the
    liveness branch of suggestion() (doctor) is still the next step."""

    def __init__(self, reason):
        super().__init__(None, reason)
        self.reason = reason


class OutcomeUnknown(WireError):
    """A write was sent whole, then no complete reply came back before the
    deadline. The daemon may already have committed it, so
    "failed (is colloquyd running?)" was wrong twice over: the daemon was
    running, and the hint invited a retry that posts the note again. code
    stays None (no status came back); error_type is distinct so --json
    callers can tell "did not happen" from "may have happened"."""

    error_type = "outcome-unknown"  # contract §2.4's name

    def __init__(self, timeout, room=None):
        super().__init__(None, "no reply within %gs" % timeout)
        self.timeout = timeout
        self.room = room


def error_type(err):
    """The --json "error" value for a WireError: usage, unreachable,
    outcome-unknown or fail. The one place the contract's names live."""
    return getattr(err, "error_type", "fail")


EXAMPLE_URL = "http://127.0.0.1:7777"

class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class _Deadline:
    def __init__(self, seconds):
        self.at = time.monotonic() + seconds
        # Set once the whole request has gone out and the reply is awaited:
        # a timeout after that point may follow a committed write.
        self.sent = False

    def remaining(self):
        left = self.at - time.monotonic()
        if left <= 0:
            raise socket.timeout("timed out")
        return left


class _DeadlineReader(io.RawIOBase):
    """The response's raw stream: recv_into under the time left. `held` is
    the socket's own makefile(); keeping it open until
    this reader closes holds the socket's io reference, so urllib closing
    the connection's socket after getresponse() does not close the fd under
    the body read."""

    def __init__(self, sock, deadline, held):
        super().__init__()
        self._sock = sock
        self._deadline = deadline
        self._held = held

    def readable(self):
        return True

    def readinto(self, b):
        self._sock.settimeout(self._deadline.remaining())
        return self._sock.recv_into(b)

    def fileno(self):
        return self._sock.fileno()

    def close(self):
        if not self.closed:
            self._held.close()
        super().close()


class _DeadlineSocket:
    """The connection's socket, seen through the deadline: sendall and the
    response's makefile() go through the time left; everything else is the
    socket's own. Wrapping the socket rather than subclassing the stock
    connection keeps every connection the stock urllib handlers' own
    (probe-no-egress refuses raw connection classes in shipped code)."""

    def __init__(self, sock, deadline):
        self._sock = sock
        self._deadline = deadline

    def sendall(self, data, *args):
        self._sock.settimeout(self._deadline.remaining())
        return self._sock.sendall(data, *args)

    def makefile(self, mode="r", *args, **kwargs):
        held = self._sock.makefile(mode, *args, **kwargs)
        if "r" not in mode:
            return held
        return io.BufferedReader(
            _DeadlineReader(self._sock, self._deadline, held))

    def __getattr__(self, name):
        return getattr(self._sock, name)


def _unix_connect(conn, path):
    """Connect `conn` to the daemon's AF_UNIX socket at `path` in place of
    the TCP connect it would make; a filesystem path, nothing outward."""
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        sock.settimeout(conn.timeout)
        sock.connect(path)
    except BaseException:
        sock.close()
        raise
    conn.sock = sock


def _deadline_connection(http_class, deadline, *args, unix_path=None,
                         **kwargs):
    """Build the connection the stock handler asked for, then bound it:
    the connect by the time left, the socket by _DeadlineSocket, and mark
    the request sent once the reply is awaited. With unix_path, the connect
    goes to that socket instead of the URL's host."""
    conn = http_class(*args, **kwargs)
    connect, getresponse = conn.connect, conn.getresponse

    def deadline_connect():
        left = deadline.remaining()
        if not isinstance(conn.timeout, (int, float)) or conn.timeout > left:
            conn.timeout = left
        if unix_path:
            _unix_connect(conn, unix_path)
        else:
            connect()
        conn.sock = _DeadlineSocket(conn.sock, deadline)

    def deadline_getresponse(*a, **kw):
        deadline.sent = True
        return getresponse(*a, **kw)

    conn.connect = deadline_connect
    conn.getresponse = deadline_getresponse
    return conn


class _DeadlineOpen:
    """Handler mixin: a request carrying .deadline opens on the stock
    connection class wrapped by _deadline_connection, so the stock
    handler's own arguments (TLS context and so on) pass through."""

    def do_open(self, http_class, req, **kwargs):
        deadline = getattr(req, "deadline", None)
        unix_path = getattr(req, "unix_path", None)
        if unix_path and deadline is None:
            deadline = _Deadline(kwargs.get("timeout") or req.timeout or 5)
        if deadline is not None:
            http_class = functools.partial(_deadline_connection, http_class,
                                           deadline, unix_path=unix_path)
        return super().do_open(http_class, req, **kwargs)


class _DeadlineHTTPHandler(_DeadlineOpen, urllib.request.HTTPHandler):
    pass


_HANDLERS = [_DeadlineHTTPHandler()]
if hasattr(urllib.request, "HTTPSHandler"):
    class _DeadlineHTTPSHandler(_DeadlineOpen, urllib.request.HTTPSHandler):
        pass

    _HANDLERS.append(_DeadlineHTTPSHandler())


_OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}),
                                      _NoRedirect(), *_HANDLERS)


def _json_of(kind, *keys):
    def check(body):
        try:
            value = json.loads(body)
        except ValueError:
            return False
        return isinstance(value, kind) and all(k in value for k in keys)
    return check


def _is_int(v):
    return isinstance(v, int) and not isinstance(v, bool)


def _peek_rows(body):
    """/peek's reply: a JSON array of positional rows [id, ts, bloom, room,
    sender, body, agent_uid?, mood?, raw_body?] with an integer id, ts and
    bloom, string room/sender/body, and string-or-null extras. Renderers
    print the id raw-ish (#<id>), so a string id from whoever answers
    COLLOQUY_HTTP could carry a newline and a fake END marker out of the
    UNTRUSTED fence."""
    try:
        rows = json.loads(body)
    except ValueError:
        return False
    if not isinstance(rows, list):
        return False
    for row in rows:
        if not (isinstance(row, list) and len(row) >= 6
                and _is_int(row[0]) and _is_int(row[1]) and _is_int(row[2])
                and all(isinstance(v, str) for v in row[3:6])
                and all(v is None or isinstance(v, str) for v in row[6:9])):
            return False
    return True


def _text_ok(body):
    return body.strip() == "ok"


def _say_ack(body):
    """/say's reply: the literal "ok" (a daemon predating write acknowledgements) or colloquyd's JSON
    ack. ok:true alone is not enough: whoever answers COLLOQUY_HTTP chooses
    every other field, and consumers treat them as colloquyd's — the Bash ack
    line arithmetic-evaluates others_1h (where a string such as
    "BASH_VERSINFO[$(cmd)]" runs cmd) and the MCP say result prints id. So
    each field colloquyd sends must have colloquyd's type when present
    (absent fields stay legal: older daemons sent fewer)."""
    if _text_ok(body):
        return True
    try:
        value = json.loads(body)
    except ValueError:
        return False
    if not (isinstance(value, dict) and value.get("ok") is True):
        return False
    for key in ("id", "ts", "others_1h", "last_ts"):
        if key in value and not _is_int(value[key]):
            return False
    if value.get("last_sender") is not None and not isinstance(value["last_sender"], str):
        return False
    addressees = value.get("addressees")
    if addressees is not None:
        if not isinstance(addressees, list):
            return False
        for a in addressees:
            if not (isinstance(a, dict) and isinstance(a.get("handle"), str)
                    and (a.get("last_seen_ts") is None or _is_int(a["last_seen_ts"]))):
                return False
    return True


_REPLIES = {
    ("GET", "/health"): ("'ok colloquyd/<version>'",
                         lambda b: b.startswith("ok colloquyd/")),
    ("GET", "/peek"): ("a JSON array of message rows", _peek_rows),
    ("GET", "/rooms"): ("a JSON array", _json_of(list)),
    ("GET", "/sky"): ("a JSON array", _json_of(list)),
    ("GET", "/coolers"): ("a JSON array", _json_of(list)),
    ("GET", "/coolers/recent"): ("a JSON array", _json_of(list)),
    ("GET", "/mood"): ("a JSON object with a mood", _json_of(dict, "mood")),
    ("GET", "/resolve"): ("a JSON object with a handle",
                          _json_of(dict, "handle")),
    ("POST", "/say"): ("'ok' or a JSON ack with ok:true and colloquyd's field types",
                       _say_ack),
    ("POST", "/mood"): ("'ok'", _text_ok),
    ("POST", "/at"): ("'ok'", _text_ok),
    ("POST", "/iam"): ("'ok'", _text_ok),
    ("POST", "/claim"): ("a JSON object with renamed",
                         lambda b: _text_ok(b) or _json_of(dict, "renamed")(b)),
}


def _reply(method, path, status, body):
    """Return body when it is colloquyd's reply for this endpoint; raise
    NotColloquyd when it is not."""
    rule = _REPLIES.get((method, path.split("?", 1)[0]))
    if rule and not rule[1](body):
        raise NotColloquyd(status, body, rule[0])
    return body


def check_base(base):
    """Why `base` is not a usable daemon URL, or None when it is. Checked
    before any request: urllib would otherwise raise a bare ValueError
    ("unknown url type") that crashed say with a traceback and that peek's
    JSON-decode handler swallowed into a silent exit 0."""
    if base.startswith("unix:"):
        path = base[len("unix:"):]
        if not path.startswith("/"):
            return "a unix: daemon URL needs an absolute socket path"
        return None
    try:
        parts = urllib.parse.urlsplit(base)
        parts.port  # parses the port; raises ValueError when it is not one
    except ValueError as e:
        return str(e)
    if parts.scheme not in ("http", "https"):
        return "it does not start with http://, https:// or unix:/"
    if not parts.hostname:
        return "it names no host"
    return None


def base_url():
    """COLLOQUY_HTTP, validated; raises BadURL when it is set but unusable."""
    base = os.environ.get("COLLOQUY_HTTP") or ""
    if base:
        reason = check_base(base)
        if reason:
            raise BadURL(base, reason)
    return base


def _target(base):
    """(URL prefix, socket path or None) for a validated base. A unix:
    base is spoken to as http://localhost, which the daemon's Host gate
    accepts, over the socket."""
    base = base[:-1] if base.endswith("/") else base
    if base.startswith("unix:"):
        return "http://localhost", base[len("unix:"):]
    return base, None


def _request(base, path, data=None, headers=None):
    prefix, unix_path = _target(base)
    req = urllib.request.Request(prefix + path, data=data,
                                 headers=headers or {})
    req.unix_path = unix_path
    return req


def open_url(url, timeout=2):
    """Open `url` through the no-proxy, no-redirect opener; a url under a
    unix: COLLOQUY_HTTP goes over its socket. For doctor's probes."""
    base = os.environ.get("COLLOQUY_HTTP") or ""
    if base.startswith("unix:") and url.startswith(base.rstrip("/")):
        req = _request(base, url[len(base.rstrip("/")):])
    else:
        req = urllib.request.Request(url)
    return _OPENER.open(req, timeout=timeout)


def quote(value):
    """RFC-3986 percent-encoding of everything reserved — the twin of the
    Bash side's `jq -sRr @uri` (unreserved = ALPHA / DIGIT / - . _ ~)."""
    return urllib.parse.quote(str(value), safe="")


def _is_timeout(e):
    reason = e.reason if isinstance(e, urllib.error.URLError) else e
    return isinstance(reason, socket.timeout)


def _exchange(method, path, data, timeout, room=None):
    """One request to base+path; the error mapping get and post share.
    The Request is built inside the try so a URL urllib cannot use is BadURL
    on both methods, not a traceback on one. `timeout` is a wall-clock
    deadline over connect, send, headers and body."""
    base = base_url()
    deadline = _Deadline(timeout)
    try:
        if data is None:
            req = _request(base, path)
        else:
            req = _request(base, path, data=data,
                           headers={"Content-Type": "application/json"})
        req.deadline = deadline
        with _OPENER.open(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8", "replace")
            return _reply(method, path, resp.status, body)
    except urllib.error.HTTPError as e:
        try:
            body = e.read().decode("utf-8", "replace")
        except Exception:
            body = ""
        raise WireError(e.code, body)
    except (urllib.error.URLError, OSError) as e:
        if method == "POST" and deadline.sent and _is_timeout(e):
            raise OutcomeUnknown(timeout, room)
        raise WireError(None, str(e))
    except http.client.HTTPException as e:
        # BadStatusLine (not HTTP at all), IncompleteRead (cut off
        # mid-body), LineTooLong. RemoteDisconnected is also an OSError and
        # is caught above as a dead connection.
        # The detail can carry the listener's own bytes (an SSH banner):
        # one line, printable characters only, bounded.
        detail = "".join(c if c.isprintable() else " " for c in str(e))
        detail = " ".join(detail.split())[:80]
        raise NotHTTP("%s: %s" % (type(e).__name__, detail) if detail
                      else type(e).__name__)
    except ValueError as e:
        raise BadURL(os.environ.get("COLLOQUY_HTTP") or "", str(e))


def get(path, timeout=5):
    """GET base+path, returning the body text. Raises WireError like the
    Bash http_get: status >= 400 keeps the daemon's own words, connection
    failure (refused/DNS/timeout) becomes code None."""
    return _exchange("GET", path, None, timeout)


def fail_msg(url, verb, err):
    """Render whichever is more useful: the daemon's own words when it
    answered, the generic liveness guess only when nothing came back."""
    if isinstance(err, BadURL):
        return ("COLLOQUY_HTTP=%r is not a usable daemon URL: %s "
                "(want http://HOST:PORT, e.g. %s)"
                % (err.base, err.reason, EXAMPLE_URL))
    if isinstance(err, NotHTTP):
        return ("%s %s: the listener did not give a complete HTTP reply (%s) "
                "— is COLLOQUY_HTTP the colloquyd port?" % (verb, url, err.reason))
    if isinstance(err, OutcomeUnknown):
        return ("%s %s: no reply within %gs after the request was sent — "
                "outcome unknown: the daemon may have committed it; check "
                "with colloquy peek before retrying" % (verb, url, err.timeout))
    if isinstance(err, NotColloquyd):
        snippet = (err.body or "").replace("\n", " ")[:80]
        return ("%s %s: answered %s, but not as colloquyd (wanted %s, got %s)"
                % (verb, url, err.code, err.expected,
                   repr(snippet) if snippet else "an empty body"))
    if err.code is not None:
        snippet = (err.body or "").replace("\n", " ")
        return "%s %s: daemon answered %s — %s" % (
            verb, url, err.code, snippet or "<empty body>")
    return "%s %s failed (is colloquyd running?)" % (verb, url)


def suggestion(err, verb=None):
    """The next command for a failed exchange. `doctor` is
    the right next step only when nothing answered; a bad URL wants the
    variable fixed, and a daemon that answered a write with a 4xx refused
    the request itself, so the verb's own help is where the fix lives."""
    if isinstance(err, BadURL):
        return ("export COLLOQUY_HTTP=%s   (or unset COLLOQUY_HTTP to use "
                "the local database)" % EXAMPLE_URL)
    if isinstance(err, OutcomeUnknown):
        if err.room:
            return "colloquy peek %s -n 5" % shlex.quote(err.room)
        return "colloquy peek --all -n 5"
    if isinstance(err, NotColloquyd):
        return ("point COLLOQUY_HTTP at colloquyd: its /health answers "
                "'ok colloquyd/<version>'")
    if verb and err.code is not None and 400 <= err.code < 500:
        return "colloquy %s --help" % verb
    return "colloquy doctor"


def get_json(path, timeout=5):
    """GET and parse a JSON body."""
    return json.loads(get(path, timeout=timeout))


def post(path, payload, timeout=10):
    """POST one JSON object and return the response body text.

    Every CLI write goes through here (bin/colloquy's http_post retired
    with the legacy verb bodies).  Keep the error
    shape shared with get(): adapters need to distinguish a daemon answer
    from a connection failure without importing curl's exit vocabulary.
    """
    data = json.dumps(payload, separators=(",", ":"),
                      ensure_ascii=False).encode("utf-8")
    room = payload.get("room") if isinstance(payload, dict) else None
    return _exchange("POST", path, data, timeout,
                     room if isinstance(room, str) and room else None)


def peek_row(row):
    """Positional /peek row → the flat-object read vocabulary
    {id, ts, room, sender, body, agent_uid, mood} (raw body when the daemon
    sends one, flattened otherwise). Key order is the wire order; new fields
    are appended by the caller, never inserted."""
    raw = row[8] if len(row) > 8 and row[8] is not None else row[5]
    return {
        "id": row[0],
        "ts": row[1],
        "room": row[3],
        "sender": row[4],
        "body": raw,
        "agent_uid": (row[6] if len(row) > 6 and row[6] is not None else ""),
        "mood": (row[7] if len(row) > 7 and row[7] is not None else ""),
    }
