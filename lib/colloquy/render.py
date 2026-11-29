"""Render vocabulary for colloquy.

The one place decay, previews, timestamps, and the mention predicate are
computed (shared render contract): tier is computed HERE,
once, and emitted as a named `tier` field wherever the CLI speaks flat JSON —
the daemon's positional row keeps raw bloom at position 2 and is never
redefined. The Bash twins of fmt_time and sanitize_render in bin/colloquy
remain for the surfaces still rendered in Bash; keep them in step.

Anti-formalism applies: plain functions over plain values. Strings in,
strings out. Nothing here touches the database or the network.
"""
import os
import re
import sys
import time

def bloom_thresholds():
    def _env_int(name, default):
        raw = os.environ.get(name) or ""
        try:
            return int(raw)
        except ValueError:
            return default
    return (
        _env_int("COLLOQUY_BLOOM_T1", 120),
        _env_int("COLLOQUY_BLOOM_T2", 900),
        _env_int("COLLOQUY_BLOOM_T3", 7200),
    )


def bloom_tier(age, bloom=100, thresholds=None):
    """Decay tier given age (seconds) + bloom (0-100). Lower bloom collapses
    to faded.

    `bloom` is a RESERVED column: nothing writes a value other
    than the default 100, so in practice the tier is a function of age alone
    and the `bloom < 30` branch is unreachable through any shipped code path.
    It is retained rather than stripped so a future writer needs no schema or
    wire change. Do not describe it publicly as a knob anyone can turn."""
    if thresholds is None:
        thresholds = bloom_thresholds()
    t1, t2, t3 = thresholds
    if bloom < 30:
        return 3
    if age < t1:
        return 0
    if age < t2:
        return 1
    if age < t3:
        return 2
    return 3


def render_now():
    """The render clock: RENDER_NOW (fixture determinism) or wall time."""
    raw = os.environ.get("RENDER_NOW") or ""
    try:
        return int(raw)
    except ValueError:
        return int(time.time())


def fmt_time(ts, fmt="%H:%M:%S"):
    """Epoch → local-time string (twin of fmt_time; honors TZ)."""
    return time.strftime(fmt, time.localtime(int(ts)))


DATED_AFTER = 86400


def row_time(ts, now):
    """The time column of a message row: HH:MM:SS within a day of `now`,
    'YYYY-MM-DD HH:MM' beyond it. Age is from the true ts, never the touched
    basis: a touched message is still as old as it is."""
    if int(now) - int(ts) >= DATED_AFTER:
        return fmt_time(ts, "%Y-%m-%d %H:%M")
    return fmt_time(ts)


MAX_LINES = 20
_LINEBREAKS = re.compile("[\r\n\u0085\u2028\u2029]")
_LINES = re.compile("\r\n|[\r\n\u0085\u2028\u2029]")
# NEL (U+0085) is a C1 code but a line break: excluded here, mapped above.
_CTRL = re.compile(
    "[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x84\x86-\x9f"
    "\u202a-\u202e\u2066-\u2069]")
_SURROGATE = re.compile("[\ud800-\udfff]")


def cap_lines(s):
    """The first MAX_LINES lines of s, then '\\n[... N more lines]' if any
    were cut. Breaks are CRLF or any single break character; the kept text
    keeps its own breaks for the caller to map."""
    cut = last = None
    for i, m in enumerate(_LINES.finditer(s)):
        if i == MAX_LINES - 1:
            cut = m
        last = i
    if cut is None:
        return s
    more = last + 2 - MAX_LINES
    return s[:cut.start()] + "\n[... %d more line%s]" % (
        more, "" if more == 1 else "s")


def sanitize_render(s):
    s = _CTRL.sub("", _SURROGATE.sub("\ufffd", str(s)))
    return _LINEBREAKS.sub(" / ", cap_lines(s))


def tmux_title_safe(value):
    """Neutralize tmux format introducers in peer-writable display text.

    tmux expands ``#{...}``, ``#[...]`` and ``#(...)`` in pane titles and
    status strings. The Bash launcher keeps a byte twin for the interactive
    chat/panes surfaces; this is the seam available to the separately-owned
    Python status body. Iterate to a fixed point because removing one
    introducer can create another across the deletion boundary (for example
    ``##[{pane_id}``).
    """
    value = str(value)
    while True:
        previous = value
        value = value.replace("#{", "").replace("#[", "").replace("#(", "")
        if value == previous:
            return value


_COLOR_KEYS = (
    "DIM", "RST", "ROOM", "SENDER", "MOOD", "BODY", "MENTION",
    "ROOM_T1", "SENDER_T1", "BODY_T1",
    "ROOM_T2", "SENDER_T2", "BODY_T2",
    "ROOM_T3", "SENDER_T3", "BODY_T3",
)

_COLOR_ON = {
    "DIM": "\x1b[2m",
    "RST": "\x1b[0m",
    "ROOM": "\x1b[38;5;108m",
    "SENDER": "\x1b[38;5;179m",
    "MOOD": "\x1b[38;5;145m",
    "BODY": "\x1b[38;5;223m",
    "MENTION": "\x1b[38;5;37m",
    "ROOM_T1": "\x1b[38;5;71m", "SENDER_T1": "\x1b[38;5;142m", "BODY_T1": "\x1b[38;5;180m",
    "ROOM_T2": "\x1b[38;5;65m", "SENDER_T2": "\x1b[38;5;101m", "BODY_T2": "\x1b[38;5;138m",
    "ROOM_T3": "\x1b[38;5;240m", "SENDER_T3": "\x1b[38;5;240m", "BODY_T3": "\x1b[38;5;238m",
}


def color_ok(is_tty):
    """The one colour gate: a tty, NO_COLOR unset or empty (no-color.org),
    and a terminal that is not TERM=dumb."""
    return bool(is_tty and not os.environ.get("NO_COLOR")
                and os.environ.get("TERM") != "dumb")


def colors(is_tty):
    """Color table for a stream: real codes when color_ok, empty strings
    otherwise (piped output stays clean)."""
    if color_ok(is_tty):
        return dict(_COLOR_ON)
    return {k: "" for k in _COLOR_KEYS}


SEP = "»"

ASCII_GLYPHS = {
    "»": ">>",
    "→": "->",
    "↳": "->",
    "─": "-",
    "·": "-",
    "—": "--",
    "–": "-",
    "…": "...",
    "☕": "*",
    "▸": ">",
    "⏹": "[]",
    "⚠": "!",
}
_ASCII_TABLE = {ord(k): v for k, v in ASCII_GLYPHS.items()}


def glyphs_ascii(env=None):
    """True when the locale cannot show the decorative glyphs.

    COLLOQUY_GLYPHS=ascii|unicode wins. bin/colloquy always exports it,
    decided from the locale BEFORE Python starts: on a C locale Python
    coerces its own LC_CTYPE to C.UTF-8 (PEP 538), so the locale read below
    is only a fallback for a caller that did not come through the CLI."""
    env = os.environ if env is None else env
    forced = env.get("COLLOQUY_GLYPHS") or ""
    if forced in ("ascii", "unicode"):
        return forced == "ascii"
    loc =env.get("LC_ALL") or env.get("LC_CTYPE") or env.get("LANG") or ""
    if not loc:
        return False
    return re.search(r"utf-?8", loc, re.IGNORECASE) is None


def asciify(text):
    """Known glyphs to their ASCII stand-ins, anything else non-ASCII to '?'."""
    return (str(text).translate(_ASCII_TABLE)
            .encode("ascii", "replace").decode("ascii"))


class _AsciiStream(object):
    """A text stream that asciifies everything written through it."""

    def __init__(self, inner):
        self._inner = inner

    def write(self, s):
        return self._inner.write(asciify(s))

    def writelines(self, lines):
        for line in lines:
            self.write(line)

    def __getattr__(self, name):
        return getattr(self._inner, name)


def install_ascii_streams():
    """Wrap stdout and stderr when the locale is not UTF-8. Call once, only
    for a human-render verb (never --json, never a data feed Bash parses)."""
    if glyphs_ascii():
        sys.stdout = _AsciiStream(sys.stdout)
        sys.stderr = _AsciiStream(sys.stderr)


def effective_ts(ts, eff):
    """Coerce a row's effective-timestamp field to the decay basis: a valid
    eff wins, anything else (None, '', a non-numeric) falls back to ts —
    a forgiving rule, so an HTTP row's missing eff never fails a render."""
    try:
        return int(eff)
    except (TypeError, ValueError):
        return int(ts)


_MENTION_TOKEN = re.compile(r"(@[A-Za-z0-9_-]+)")


def format_row(c, msg_id, ts, bloom, room, sender, body, now=None,
               thresholds=None, eff=None):
    """One human message line — the render contract every read verb shares.

    `body` arrives one-line (flattened upstream); CR and other C0 controls
    are scrubbed here. Returns
    the line WITHOUT a trailing newline.

    Flattened upstream means LF is already ' / ' (core's SQL and the wire
    both do it), so the line cap counts ' / ' segments here:
    a literal ' / ' in the text counts as a break, which can only shorten a
    very long row, never let one through.

    `eff` is the decay basis MAX(ts, touched_at) (core.MSG_EFFECTIVE_TS):
    age dims from it while the DISPLAYED time stays
    the true ts — a touched message reads as fresh but never lies about when
    it was said. HTTP-fed rows pass None (the wire carries no touched_at)
    and fall back to ts.
    """
    del msg_id  # part of the row vocabulary; the human line doesn't show it
    if now is None:
        now = render_now()
    room = sanitize_render(room)
    sender = sanitize_render(sender)
    body = sanitize_render(cap_flat(body))
    t = row_time(ts, now)
    tier = bloom_tier(now - effective_ts(ts, eff), int(bloom), thresholds)
    if tier == 0:
        cr, cs, cb = c["ROOM"], c["SENDER"], c["BODY"]
    elif tier == 1:
        cr, cs, cb = c["ROOM_T1"], c["SENDER_T1"], c["BODY_T1"]
    elif tier == 2:
        cr, cs, cb = c["ROOM_T2"], c["SENDER_T2"], c["BODY_T2"]
    else:
        cr, cs, cb = c["ROOM_T3"], c["SENDER_T3"], c["BODY_T3"]
    if c["MENTION"] and "@" in body:
        body = _MENTION_TOKEN.sub(c["MENTION"] + r"\1" + cb, body)
    return "%s%s%s  %s%-12s%s  %s%s%s %s%s%s %s%s%s" % (
        c["DIM"], t, c["RST"],
        cr, room, c["RST"],
        cs, sender, c["RST"],
        c["DIM"], SEP, c["RST"],
        cb, body, c["RST"],
    )


def cap_flat(body):
    """cap_lines for a body already flattened to ' / ' (see format_row)."""
    parts = str(body).split(" / ")
    if len(parts) <= MAX_LINES:
        return str(body)
    more = len(parts) - MAX_LINES
    return " / ".join(parts[:MAX_LINES]) + " / [... %d more line%s]" % (
        more, "" if more == 1 else "s")


def flat(body):
    """Newlines → ' / ' — the one-line body every human render uses. Capped
    at MAX_LINES like sanitize_render: peek and tail flatten
    before they sanitize, so the cap has to hold here too."""
    return cap_lines(str(body)).replace("\n", " / ")


def preview(body):
    """Digest's envelope preview: flattened, cut to 79 chars + '…' past 80."""
    f = flat(body)
    if len(f) > 80:
        return f[:79] + "…"
    return f


def ago(delta):
    """Compact relative age: 42s / 3m / 5h / 2d (floor division, like the jq
    twin — negative deltas floor toward -inf identically)."""
    d = int(delta)
    if d < 60:
        return "%ds" % d
    if d < 3600:
        return "%dm" % (d // 60)
    if d < 86400:
        return "%dh" % (d // 3600)
    return "%dd" % (d // 86400)


def mention_match(body, handles):
    """Word-boundary @-mention predicate, the regex dialect of the HTTP path:
    '@handle' at end of text or followed by a non-handle
    char, case-folded, handle treated as a literal. `handles` is an iterable
    of already-lowercased handle strings."""
    b = str(body).lower()
    for h in handles:
        if not h:
            continue
        if re.search("@" + re.escape(h) + "($|[^a-z0-9_-])", b):
            return True
    return False


def envelope(msg_id, room, sender, age_s, mention, body):
    """One digest envelope line: full flattened text for a mention, preview
    for the rest. No trailing newline.

    The → here is a MARKER, not a separator: in a digest it is the only
    thing that tells a mention from ambient traffic. Ambient lines carry the
    row separator SEP. inbox lists only mentions, so it carries SEP too
    (one separator glyph across the row renderers).

    Room, sender and body are peer-writable, so each passes sanitize_render
    (which also does flat's line-break collapse) before it reaches the
    terminal. The body is scrubbed BEFORE
    the preview cut, so stripped controls never count toward the 80
    characters."""
    room = sanitize_render(room)
    sender = sanitize_render(sender)
    body = sanitize_render(body)
    if mention:
        return "  %s %s %s (%s) \u2192 %s" % (msg_id, room, sender, age_s, body)
    return "  %s %s %s (%s) %s %s" % (msg_id, room, sender, age_s, SEP, preview(body))


def duration(seconds, compound=False):
    """Reader-frame durations: 42s / 5m / 3h / 2d, with an h+m / d+h remainder
    in compound (session) form — twin of _frame_duration."""
    s = int(seconds)
    if s < 60:
        return "%ds" % s
    if s < 3600:
        return "%dm" % (s // 60)
    if s < 86400:
        out = "%dh" % (s // 3600)
        if compound:
            rem = (s % 3600) // 60
            if rem > 0:
                out += "%dm" % rem
        return out
    out = "%dd" % (s // 86400)
    if compound:
        rem = (s % 86400) // 3600
        if rem > 0:
            out += "%dh" % rem
    return out
