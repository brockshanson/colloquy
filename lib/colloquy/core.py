"""Read and write operations for colloquy.

Plain functions over a sqlite3.Connection: connection in, data out. No HTTP
concepts live here — no status codes, no JSON, no request objects. The
daemon's Handler keeps JSON decoding, query-string parsing, field/type checks,
handle/room safety checks, status selection, and byte-for-byte serialization;
this module owns the SQL and the state transitions, and nothing else. The
CLI uses this module for direct-SQLite identity operations.

The read functions take no transaction of their own: a read
runs on the caller's connection at whatever point the caller chose, and the
time-sensitive ones (sky, coolers, coolers_recent) take an explicit `now` from
the adapter so a fixture can be deterministic. They return plain tuples,
lists, and dicts whose ORDER IS THE WIRE — the daemon json.dumps() them
unchanged, so reordering a dict key or a row position here is a wire change.

Every WRITE function here runs its whole logical write under ONE db.tx() —
BEGIN IMMEDIATE, COMMIT or ROLLBACK — including the reads used to build the
caller's response, which run on the same connection at a defined point
inside that transaction. Never open a nested transaction around a call to
one of these; sqlite3 has no savepoint nesting here and db.tx() is the only
boundary.

Anti-formalism applies: no ORM, no dataclasses, no validation framework.
Request-derived values are ALWAYS bound parameters; the only interpolated
SQL is the fixed identity fragments below and a fixed column allowlist.
"""
import os
import re

from . import db

_ROOM_SAFE = re.compile(r"\A[A-Za-z0-9@#/_.:+~-]*\Z")

_HANDLE_SAFE = re.compile(r"\A[A-Za-z0-9._-]+\Z")


def room_safe(s):
    return bool(_ROOM_SAFE.match(s or ""))


def handle_safe(s):
    return bool(_HANDLE_SAFE.match(s or ""))


COOLER_SAY_CAP = 280  # characters; bin/colloquy's _cooler_within_limit


def cooler_within_limit(room, body, env=None):
    """Twin of bin/colloquy's _cooler_within_limit: a cooler post over 280
    characters is refused unless COLLOQUY_COOLER_LONG_OK=1."""
    env = os.environ if env is None else env
    return (not room.startswith("#cooler/") or len(body) <= COOLER_SAY_CAP
            or env.get("COLLOQUY_COOLER_LONG_OK") == "1")


MAX_SAY_BODY_BYTES = 32 * 1024


def say_body_size(body):
    """UTF-8 byte length of a message body, the unit the limit is in."""
    return len((body or "").encode("utf-8", "surrogatepass"))


def say_body_too_large_text(nbytes):
    """(message, suggestion) for an over-limit body — one wording for the
    CLI (both transports) and the daemon's 400, like claim_conflict_text."""
    message = (
        "message body too large: %d bytes, limit %d bytes (the same on every "
        "transport). Nothing was posted." % (nbytes, MAX_SAY_BODY_BYTES))
    suggestion = ("post a summary that points at the full text, e.g. "
                  "colloquy say '#room' 'summary — full log at <path>'")
    return message, suggestion


MAX_MOOD_CHARS = 200


class MoodTooLong(ValueError):
    """mood() was handed more than MAX_MOOD_CHARS characters. A ValueError
    so a caller that only knows "bad input" still refuses cleanly."""


def mood_too_long_text(nchars):
    """(message, suggestion) for an over-limit mood — one wording for the
    CLI (both transports) and the daemon's 400, like say_body_too_large_text."""
    message = (
        "mood too long: %d characters, limit %d (the same on every "
        "transport). The mood was not changed." % (nchars, MAX_MOOD_CHARS))
    suggestion = "colloquy mood '<a few words>'"
    return message, suggestion


def MOOD_SQL(col):
    """A mood column as every read returns it: '' when NULL, at most
    MAX_MOOD_CHARS characters. The only interpolation is the caller's fixed
    column name and the constant."""
    return "SUBSTR(IFNULL(%s, ''), 1, %d)" % (col, MAX_MOOD_CHARS)


MSG_FROM = "messages m LEFT JOIN agents a ON a.agent_uid = m.agent_uid"
MSG_SENDER = "COALESCE(a.handle, m.sender)"
MSG_IDENTITY = "COALESCE(m.agent_uid, 'h:' || m.sender)"
MSG_EFFECTIVE_TS = "MAX(m.ts, IFNULL(m.touched_at, 0))"

FACETS = ("kind", "model", "host", "role")

_AGENT_UPSERT_HEAD = (
    "INSERT INTO agents (handle, %s last_seen, joined_at, agent_uid, trust_domain) "
    "VALUES (?, %s ?, ?, 'ag_' || lower(hex(randomblob(6))), "
    "COALESCE(?, (SELECT trust_domain FROM store_meta WHERE id = 1))) "
    "ON CONFLICT(handle) DO UPDATE SET %s last_seen = ?, "
    "agent_uid = COALESCE(agent_uid, excluded.agent_uid), "
    "trust_domain = COALESCE(trust_domain, excluded.trust_domain)"
)

TRUST_DOMAIN_ENV = "COLLOQUY_TRUST_DOMAIN"
_TRUST_DOMAIN_SAFE = re.compile(r"\A[A-Za-z0-9._-]{1,64}\Z")


def env_trust_domain(environ=None):
    """COLLOQUY_TRUST_DOMAIN from the writer's environment, or None when
    unset or empty. An unsafe value raises ValueError rather than being
    silently ignored or stored."""
    env = os.environ if environ is None else environ
    value = env.get(TRUST_DOMAIN_ENV) or None
    if value is not None and not _TRUST_DOMAIN_SAFE.match(value):
        raise ValueError(
            "%s=%r is not a safe trust domain: use 1-64 of [A-Za-z0-9._-]"
            % (TRUST_DOMAIN_ENV, value))
    return value


def trust_domain(conn, environ=None):
    """(value, source) for this writer against this store. source is 'env'
    (COLLOQUY_TRUST_DOMAIN), 'minted' (the store minted its own), 'stored'
    (carried over from rows written before this field existed), or 'unknown'
    (a store not yet ensured; value is then '')."""
    value = env_trust_domain(environ)
    if value is not None:
        return (value, "env")
    value, origin = db.store_trust_domain(conn)
    if value is None:
        return ("", "unknown")
    return (value, "minted" if origin == "minted" else "stored")


def _agent_upsert_args(handle, ts, extras=()):
    """Bound values for _agent_upsert(extra_cols), in placeholder order:
    handle, the extras, last_seen, joined_at, the env trust domain, the
    extras again for the UPDATE, last_seen."""
    extras = tuple(extras)
    return ((handle,) + extras + (ts, ts, env_trust_domain()) + extras
            + (ts,))


def _agent_upsert(extra_cols=()):
    """Build the agents upsert for a fixed, caller-written column list.

    `extra_cols` is a literal tuple written at the call site (never a request
    value), so the interpolation is a fixed allowlist; every VALUE is bound.
    """
    cols = "".join(c + ", " for c in extra_cols)
    marks = "?, " * len(extra_cols)
    sets = "".join("%s = ?, " % c for c in extra_cols)
    return _AGENT_UPSERT_HEAD % (cols, marks, sets)


def spoke_at(room_expr, handle_expr):
    """SQL for MAX(ts) of messages in a room whose CURRENT identity is a
    handle — the uid-aware replacement for `sender = <handle>` in every
    last-spoke / cooler-freshness / silence predicate. Both
    arguments are trusted SQL fragments written at the call site (a '?'
    placeholder or an outer column reference), never request values. Inner
    aliases are mm/aa so an outer `agents a` (sky) is not shadowed."""
    return (
        "(SELECT MAX(mm.ts) FROM messages mm "
        "LEFT JOIN agents aa ON aa.agent_uid = mm.agent_uid "
        "WHERE mm.room = %s AND COALESCE(aa.handle, mm.sender) = %s)"
        % (room_expr, handle_expr)
    )


def glob_literal(s):
    """Make a value literal inside a SQLite GLOB pattern.

    GLOB has no backslash escape, so each metacharacter is wrapped in a bracket
    class. RULE ORDER IS LOAD-BEARING: the bracket rule must run first, because
    the '*' and '?' rules emit the '[' it rewrites.
    """
    return s.replace("[", "[[]").replace("*", "[*]").replace("?", "[?]")


_MENTION_TOKEN = re.compile(r"(?<![A-Za-z0-9._-])@([A-Za-z0-9][A-Za-z0-9_-]*)")
_MAX_ADDRESSEES = 8


def addressee_candidates(room, body, sender):
    """Handles a post is addressed to, in order of appearance, deduped
    case-insensitively, the sender excluded: the '@handle' (or '#@handle')
    mention room first, then @-mentions in the body. Pure — no query — so a
    post with no '@' token costs the ack nothing."""
    out, seen = [], {(sender or "").lower()}
    names = []
    for prefix in ("@", "#@"):
        if room.startswith(prefix) and handle_safe(room[len(prefix):]):
            names.append(room[len(prefix):])
            break
    if "@" in body:
        names.extend(_MENTION_TOKEN.findall(body))
    for name in names:
        if name.lower() in seen:
            continue
        seen.add(name.lower())
        out.append(name)
        if len(out) >= _MAX_ADDRESSEES:
            break
    return out


def addressees_last_seen(conn, names):
    """[{handle, last_seen_ts}] for the names that have an agents row, in
    `names` order. ONE query on the agents primary key; none at all for an
    empty list. Each name is looked up as written and lowercased (handles
    are lowercase by convention; mentions are matched case-folded)."""
    if not names:
        return []
    keys = []
    for name in names:
        for k in (name, name.lower()):
            if k not in keys:
                keys.append(k)
    rows = conn.execute(
        "SELECT handle, last_seen FROM agents WHERE handle IN (%s)"
        % ", ".join("?" * len(keys)),
        keys,
    ).fetchall()
    found = dict(rows)
    out = []
    for name in names:
        for k in (name, name.lower()):
            if k in found:
                out.append({"handle": k, "last_seen_ts": found[k]})
                break
    return out


def say(conn, *, room, sender, body, ts):
    """Store one message and return the ack values.

    The agent must exist (and own a uid) BEFORE the message, so the message
    can be stamped with that uid at write time. One transaction, so a crash
    between the two can never leave a normal message with a NULL uid next to
    a freshly-minted agent row.

    Returns {id, ts, others_1h, last_sender, last_ts, addressees}. The ack
    reads run inside the same transaction, on the same connection, after the
    insert — so the counts an ack reports are the ones its own write saw.
    """
    with db.tx(conn):
        agent_uid = None
        if not sender.startswith("anon-wish-"):
            conn.execute(_agent_upsert(), _agent_upsert_args(sender, ts))
            row = conn.execute(
                "SELECT agent_uid FROM agents WHERE handle = ?", (sender,)
            ).fetchone()
            agent_uid = row[0] if row else None
        cur = conn.execute(
            "INSERT INTO messages (ts, room, sender, body, agent_uid) "
            "VALUES (?, ?, ?, ?, ?)",
            (ts, room, sender, body, agent_uid),
        )
        new_id = cur.lastrowid
        self_ident = agent_uid or ("h:" + sender)
        others = conn.execute(
            "SELECT COUNT(DISTINCT %s) FROM messages m "
            "WHERE m.room = ? AND m.ts > ? AND %s != ? AND m.id < ?"
            % (MSG_IDENTITY, MSG_IDENTITY),
            (room, ts - 3600, self_ident, new_id),
        ).fetchone()[0]
        last = conn.execute(
            "SELECT %s, m.ts FROM %s WHERE m.room = ? AND m.id < ? "
            "AND %s != ? ORDER BY m.id DESC LIMIT 1"
            % (MSG_SENDER, MSG_FROM, MSG_IDENTITY),
            (room, new_id, self_ident),
        ).fetchone()
        # When the addressee was last seen. Read before the commit
        # like the rest of the ack, and skipped entirely (no statement) when
        # the post names no one.
        addressees = addressees_last_seen(
            conn, addressee_candidates(room, body, sender))
    return {
        "id": new_id,
        "ts": ts,
        "others_1h": others,
        "last_sender": last[0] if last else "",
        "last_ts": last[1] if last else 0,
        "addressees": addressees,
    }


def mood(conn, *, sender, mood, ts):
    """Set a handle's mood, creating the agent row if it is new. Raises
    MoodTooLong, and writes nothing, past MAX_MOOD_CHARS."""
    if len(mood or "") > MAX_MOOD_CHARS:
        raise MoodTooLong(mood_too_long_text(len(mood))[0])
    with db.tx(conn):
        conn.execute(_agent_upsert(("mood",)),
                     _agent_upsert_args(sender, ts, (mood,)))


def at(conn, *, sender, at, at_room, ts):
    """Set (or clear) cooler presence.

    Empty at/at_room clears presence — a leave. at_set_at tracks WHEN
    presence was set, distinct from last_seen, so auto-leave uses
    presence-relative freshness; it is NULLed when at_room is
    cleared.
    """
    at_room_val = at_room or None
    at_val = (at or None) if at_room_val else None
    at_set_at_val = ts if at_room_val else None
    with db.tx(conn):
        conn.execute(
            _agent_upsert(("at", "at_room", "at_set_at")),
            _agent_upsert_args(sender, ts,
                               (at_val, at_room_val, at_set_at_val)),
        )


def touch(conn, *, message_id, toucher, ts):
    """Append an attributed touch and refresh only the salience projection.

    Chronology and authored bloom are deliberately immutable. The event and
    projection update share one transaction, matching the daemon's public
    touch contract and making a future POST /touch a thin adapter over this
    call.
    """
    with db.tx(conn):
        exists = conn.execute(
            "SELECT 1 FROM messages WHERE id = ?", (message_id,)
        ).fetchone()
        if exists is None:
            return None
        conn.execute(_agent_upsert(), _agent_upsert_args(toucher, ts))
        row = conn.execute(
            "SELECT agent_uid FROM agents WHERE handle = ?", (toucher,)
        ).fetchone()
        agent_uid = row[0] if row else None
        conn.execute(
            "INSERT INTO touches (message_id, toucher, agent_uid, touched_at) "
            "VALUES (?, ?, ?, ?)",
            (message_id, toucher, agent_uid, ts),
        )
        conn.execute(
            "UPDATE messages SET touched_at = "
            "MAX(IFNULL(touched_at, 0), ?) WHERE id = ?",
            (ts, message_id),
        )
        names = touchers(conn, message_id=message_id)
    return names


def touchers(conn, *, message_id):
    """Current names of distinct touch identities, first-touch order."""
    return [r[0] for r in conn.execute(
        "SELECT COALESCE(a.handle, t.toucher) FROM touches t "
        "LEFT JOIN agents a ON a.agent_uid = t.agent_uid "
        "WHERE t.message_id = ? "
        "GROUP BY COALESCE(a.handle, t.toucher) ORDER BY MIN(t.id)",
        (message_id,),
    ).fetchall()]


def message_exists(conn, *, message_id):
    return conn.execute(
        "SELECT 1 FROM messages WHERE id = ?", (message_id,)
    ).fetchone() is not None


def iam(conn, *, sender, facets, ts):
    """Declare identity facets.

    Ensures the row exists, then updates only the facets given. `facets` is a
    dict keyed by FACETS names with already-cleaned string values; the caller
    decides what "provided" means (the daemon drops absent and
    whitespace-only fields). The upsert and the facet updates are one
    transaction, so a partially-declared identity is never observable.
    """
    for col in facets:
        if col not in FACETS:
            raise ValueError("unknown identity facet: %r" % (col,))
    with db.tx(conn):
        conn.execute(_agent_upsert(), _agent_upsert_args(sender, ts))
        for col in FACETS:
            if col in facets:
                conn.execute(
                    "UPDATE agents SET %s = ? WHERE handle = ?" % col,
                    (facets[col], sender),
                )


def touch_seen(conn, *, handle, ts):
    """Refresh a handle's last_seen, creating the agent row (and minting a
    uid) if it is new — the core twin of bin/colloquy's touch_seen upsert.
    One statement, one transaction."""
    with db.tx(conn):
        conn.execute(_agent_upsert(), _agent_upsert_args(handle, ts))


class ClaimConflict(Exception):
    """A claim whose target handle already belongs to a different durable
    identity. Raised from inside claim's transaction before any write, so
    the rollback leaves every table as it was. `via` is "registered" (a live
    agents row holds the handle) or "alias" (a rename tombstone maps the
    handle to another uid) for the TARGET side, or "source" when the handle
    being renamed AWAY belongs to a uid other than the caller's — then
    `handle` is the source and `holder_uid` its owner."""

    def __init__(self, handle, holder_uid, via):
        super().__init__(handle, holder_uid, via)
        self.handle = handle
        self.holder_uid = holder_uid
        self.via = via


def claim_conflict_text(*, old, new, holder_uid, via):
    """(message, suggestion) for a refused claim — one wording for the direct
    adapter, the HTTP adapter, and the daemon's 409 body, so the transports
    cannot drift. Renders from the structured fields only."""
    if via == "source":
        message = (
            "claim refused: '%s' belongs to agent_uid %s, which is not your "
            "identity; renaming it would move someone else's history. "
            "Nothing was changed." % (old, holder_uid))
        suggestion = ("COLLOQUY_HANDLE=%s colloquy claim --from %s %s  (if "
                      "'%s' is yours; or add --force)" % (old, old, new, old))
        return message, suggestion
    how = ("a registered handle" if via == "registered"
           else "an alias tombstone left by a rename")
    message = (
        "claim refused: '%s' already belongs to agent_uid %s (%s); claiming "
        "it would take over that identity. Nothing was changed."
        % (new, holder_uid, how))
    suggestion = ("colloquy resolve %s  (or pick another name: colloquy claim "
                  "--from %s <other-handle>)" % (new, old))
    return message, suggestion


def _claim_holder(conn, *, old, new):
    """Who, other than `old`'s own identity, holds `new`? Returns
    (holder_uid, via) or None. Read inside claim's BEGIN IMMEDIATE.

    A registered row wins over an alias: it is the live owner. A NULL-uid
    agents row (a legacy row from before identity backfill) holds no durable
    identity and stays mergeable. An alias of the source's OWN uid is its own
    lineage — reclaiming a handle you used to have is allowed. A source with
    no agents row has no uid, so any held target conflicts."""
    row = conn.execute(
        "SELECT agent_uid FROM agents WHERE handle = ?", (old,)
    ).fetchone()
    source_uid = row[0] if row else None
    row = conn.execute(
        "SELECT agent_uid FROM agents WHERE handle = ? AND agent_uid IS NOT NULL",
        (new,),
    ).fetchone()
    if row and row[0] != source_uid:
        return row[0], "registered"
    if row:
        return None
    row = conn.execute(
        "SELECT agent_uid FROM aliases WHERE old_handle = ? "
        "AND agent_uid IS NOT NULL",
        (new,),
    ).fetchone()
    if row and row[0] != source_uid:
        return row[0], "alias"
    return None


def _uid_of(conn, handle):
    """The durable uid a handle answers to: its live agents row, else a
    rename tombstone; None when neither exists. Same precedence as resolve."""
    row = conn.execute(
        "SELECT agent_uid FROM agents WHERE handle = ? AND agent_uid IS NOT NULL",
        (handle,),
    ).fetchone()
    if row is None:
        row = conn.execute(
            "SELECT agent_uid FROM aliases WHERE old_handle = ? "
            "AND agent_uid IS NOT NULL",
            (handle,),
        ).fetchone()
    return row[0] if row else None


def claim_source_holder(conn, *, old, caller):
    """The uid that owns `old` when it is not the caller's own, else
    None. A source with no uid (phantom, legacy history) is nobody's, so it
    stays claimable; the caller resolves through tombstones too, so a handle
    you renamed away still speaks for its uid."""
    source_uid = _uid_of(conn, old)
    if source_uid is None or caller == old:
        return None
    if _uid_of(conn, caller) == source_uid:
        return None
    return source_uid


def claim(conn, *, old, new, ts, checkpoint=None, caller=None, force=False):
    """Rename a handle, carrying its durable identity.

    Four effects, all inside ONE transaction:
      1. absorb the target's newer presence (last_seen/mood) into the source;
      2. delete a conflicting target row — ONLY when the source exists;
      3. rename the source agent row in place, so agent_uid/kind/model/host/
         role follow it (old wins on identity);
      4. tombstone old -> agent_uid in `aliases` so resolve(old) still maps
         to the durable id.

    messages.sender is NEVER touched: the written handle is the historical
    record, and reads project the current handle through messages.agent_uid.
    `renamed` is therefore a COUNT over the rows whose CURRENT identity reads
    as `old`, computed without rewriting a single row.

    Rename in place rather than copy-then-delete: the latter would put old's
    agent_uid on two rows at once, tripping the UNIQUE(agent_uid) index. The
    EXISTS guard keeps a claim of a source that never existed from deleting a
    live target — a phantom source is a total no-op and returns aliased
    False.

    A target held by a DIFFERENT uid — a live agents row or an alias
    tombstone — raises ClaimConflict before step 1: a claim renames your own
    identity, it never absorbs someone else's. Steps 1-2 therefore only ever
    merge a uid-less legacy target row.

    `caller`, when given, is the handle the claimant posts as: a source owned
    by a different uid raises ClaimConflict(via="source") unless `force`.
    None skips the check (a caller that predates it).

    `checkpoint`, when given, is called with a plain string naming each
    statement boundary. It is a test seam and nothing else: the harness
    raises from it to prove rollback, and blocks in it to prove crash
    atomicity. Default None means zero cost and zero behavior.

    Returns {renamed, aliased}.
    """
    def cp(name):
        if checkpoint is not None:
            checkpoint(name)

    with db.tx(conn):
        cp("opened")
        held = _claim_holder(conn, old=old, new=new)
        if held is not None:
            raise ClaimConflict(new, held[0], held[1])
        if caller is not None and not force:
            owner = claim_source_holder(conn, old=old, caller=caller)
            if owner is not None:
                raise ClaimConflict(old, owner, "source")
        # Does the SOURCE handle exist at all? Must be asked BEFORE the
        # rename, because the rename is what would create it.
        # Inside the transaction: BEGIN IMMEDIATE already holds the write
        # lock, so this read and the writes below are one atomic view.
        source_existed = conn.execute(
            "SELECT 1 FROM agents WHERE handle = ?", (old,)
        ).fetchone() is not None
        renamed = conn.execute(
            "SELECT COUNT(*) FROM %s WHERE %s = ?" % (MSG_FROM, MSG_SENDER),
            (old,),
        ).fetchone()[0]
        source_existed = source_existed or renamed > 0
        cp("counted")
        conn.execute(
            "UPDATE agents SET "
            "  last_seen = MAX(last_seen, IFNULL((SELECT last_seen FROM agents WHERE handle = ?), 0)), "
            "  mood = COALESCE(mood, (SELECT mood FROM agents WHERE handle = ?)) "
            "WHERE handle = ?",
            (new, new, old),
        )
        cp("absorbed")
        conn.execute(
            "DELETE FROM agents WHERE handle = ? "
            "AND EXISTS (SELECT 1 FROM agents WHERE handle = ?)",
            (new, old),
        )
        cp("deleted")
        conn.execute("UPDATE agents SET handle = ? WHERE handle = ?", (new, old))
        cp("renamed")
        if source_existed:
            conn.execute(
                "INSERT INTO aliases (old_handle, agent_uid, renamed_at) "
                "SELECT ?, agent_uid, ? FROM agents WHERE handle = ? AND agent_uid IS NOT NULL "
                "ON CONFLICT(old_handle) DO UPDATE SET "
                "  agent_uid = excluded.agent_uid, renamed_at = excluded.renamed_at",
                (old, ts, new),
            )
        cp("aliased")
    return {"renamed": renamed, "aliased": bool(source_existed)}


_PEEK_COLS = (
    "m.id, m.ts, m.bloom, m.room, %s, "
    "replace(m.body, char(10), ' / '), "
    "IFNULL(m.agent_uid, ''), %s, m.body" % (MSG_SENDER, MOOD_SQL("a.mood"))
)


def peek(conn, *, room=None, n=20, after_id=None, mention=None,
         mention_room=False, eff=False):
    """Messages, oldest-first.

    Without `after_id`: the last `n`. With it: a forward cursor — the first
    `n` with id > after_id (backs peek --after-id, digest, and
    daemon-backed tail).

    `mention` is an ALREADY-NORMALIZED handle (stripped, lowercased, length
    checked by the caller — that is request validation, not SQL) and selects
    rows word-boundary @-mentioning it. `mention_room` additionally admits the
    handle's own '@handle' room, which is what /peek?to_me= and `tail --to-me`
    mean. The caller decides which of its two query parameters won; this
    function just applies the predicate.

    Every value is a bound parameter. The only interpolated SQL is the fixed
    identity/column fragments above.

    `eff=True` (CLI adapter only) appends MSG_EFFECTIVE_TS as a trailing 10th
    column, the decay basis renderers dim from. The daemon NEVER passes it:
    /peek's 9-position row is byte-frozen until POST /touch ships as its own
    wire release.
    """
    cols = _PEEK_COLS + (", " + MSG_EFFECTIVE_TS if eff else "")
    where, params = [], []
    if after_id is not None:
        where.append("m.id > ?")
        params.append(after_id)
    if room:
        where.append("m.room = ?")
        params.append(room)
    if mention:
        g = glob_literal(mention)
        pred = "(LOWER(m.body) GLOB ? OR LOWER(m.body) GLOB ?)"
        params += ["*@" + g, "*@" + g + "[^a-z0-9_-]*"]
        if mention_room:
            pred = "(%s OR LOWER(m.room) = ?)" % pred
            params.append("@" + mention)
        where.append(pred)
    wsql = (" WHERE " + " AND ".join(where)) if where else ""
    if after_id is not None:
        return conn.execute(
            "SELECT %s FROM %s%s ORDER BY m.id ASC LIMIT ?"
            % (cols, MSG_FROM, wsql),
            (*params, n),
        ).fetchall()
    return conn.execute(
        "SELECT * FROM (SELECT %s FROM %s%s ORDER BY m.id DESC LIMIT ?) "
        "ORDER BY id ASC" % (cols, MSG_FROM, wsql),
        (*params, n),
    ).fetchall()


def rooms(conn, *, now=None, with_presence=False):
    """Rooms with activity, busiest-recent first.

    The frozen wire remains the leading [room, count, last_ts]. The
    general-presence projection is core-only until a later minor release:
    callers opting into ``with_presence`` receive trailing
    [present_members, present_count], computed with the same 30-minute
    presence-relative predicate as sky/coolers. The daemon deliberately
    keeps using the default.
    """
    rows = conn.execute(
        "SELECT room, COUNT(*), MAX(ts) FROM messages "
        "GROUP BY room ORDER BY MAX(ts) DESC"
    ).fetchall()
    if not with_presence:
        return rows
    if now is None:
        raise ValueError("now is required with presence enrichment")
    cutoff = now - 1800
    presence_rows = conn.execute(
        "SELECT a.at_room, a.handle, "
        "MAX(IFNULL(a.at_set_at, 0), IFNULL("
        + spoke_at("a.at_room", "a.handle")
        + ", 0)) AS fresh_at "
        "FROM agents a WHERE a.at_room IS NOT NULL AND a.at_room != '' "
        "AND MAX(IFNULL(a.at_set_at, 0), IFNULL("
        + spoke_at("a.at_room", "a.handle")
        + ", 0)) > ? ORDER BY a.at_room, a.handle",
        (cutoff,),
    ).fetchall()
    present_by_room = {}
    for room, handle, fresh_at in presence_rows:
        state = present_by_room.setdefault(room, {"members": [], "last": 0})
        state["members"].append(handle)
        state["last"] = max(state["last"], int(fresh_at or 0))
    message_rooms = {row[0] for row in rows}
    out = []
    for room, count, last_ts in rows:
        members = present_by_room.get(room, {}).get("members", [])
        out.append([room, count, last_ts, members, len(members)])
    for room in sorted(set(present_by_room) - message_rooms,
                       key=lambda name: (-present_by_room[name]["last"], name)):
        state = present_by_room[room]
        out.append([room, 0, state["last"], state["members"],
                    len(state["members"])])
    return out


def presence_of(conn, *, handle, now):
    """Fresh presence room for one handle, or '' when absent/expired."""
    row = conn.execute(
        "SELECT IFNULL(at_room, ''), at_set_at, "
        + spoke_at("a.at_room", "a.handle")
        + " FROM agents a WHERE a.handle = ?",
        (handle,),
    ).fetchone()
    if not row or not row[0]:
        return ""
    freshness = max(row[1] or 0, row[2] or 0)
    return row[0] if now - freshness <= 1800 else ""


def latest_message(conn, *, room=None, effective=False):
    """Latest message for status: [ts,bloom,room,sender,flat_body,(eff)]."""
    cols = (
        "m.ts, m.bloom, m.room, %s, replace(m.body, char(10), ' / ')"
        % MSG_SENDER
    )
    if effective:
        cols += ", " + MSG_EFFECTIVE_TS
    where = " WHERE m.room = ?" if room else ""
    params = (room,) if room else ()
    return conn.execute(
        "SELECT %s FROM %s%s ORDER BY m.id DESC LIMIT 1"
        % (cols, MSG_FROM, where), params
    ).fetchone()


def sky(conn, *, now):
    """Every agent: [handle, mood, last_seen, at, at_room, last_spoke_at_
    cooler, agent_uid], most recently seen first.

    Presence auto-leaves after 30 minutes of PRESENCE-relative silence — the
    max of at_set_at and last-spoke-at-that-cooler, not global last_seen.
    An auto-left row still appears; it just reports no
    presence.
    """
    rows = conn.execute(
        "SELECT a.handle, " + MOOD_SQL("a.mood") + ", a.last_seen, "
        "IFNULL(a.at, ''), IFNULL(a.at_room, ''), "
        + spoke_at("a.at_room", "a.handle") + ", "
        "a.at_set_at, IFNULL(a.agent_uid, '') "
        "FROM agents a ORDER BY a.last_seen DESC"
    ).fetchall()
    out = []
    for handle, mood, last_seen, at, at_room, last_spoke, at_set_at, agent_uid in rows:
        freshness = max((at_set_at or 0), (last_spoke or 0))
        if at_room and (now - freshness) > 1800:
            at, at_room, last_spoke = "", "", None
        out.append([handle, mood, last_seen, at, at_room, last_spoke, agent_uid])
    return out



def _like_prefix(prefix):
    """LIKE pattern matching names that start with `prefix`.

    LIKE wildcards inside a caller-supplied prefix are escaped rather than
    honored — a room register is a literal, not a pattern.
    """
    esc = (prefix.replace("\\", "\\\\")
                 .replace("%", "\\%")
                 .replace("_", "\\_"))
    return esc + "%"


def _fresh_presence(conn, *, cutoff, prefix):
    """{room: [handles]} for rooms whose presence is fresh within cutoff.

    Freshness is max(at_set_at, spoke-at-that-presence-room) — the same
    presence-relative auto-leave rule sky uses, and the same
    30-minute predicate /coolers/recent had to be taught.
    """
    where = ["a.at_room IS NOT NULL", "a.at_room != ''"]
    params = []
    if prefix is not None:
        where.append("a.at_room LIKE ? ESCAPE '\\'")
        params.append(_like_prefix(prefix))
    fresh = ("MAX(IFNULL(a.at_set_at, 0), IFNULL("
             + spoke_at("a.at_room", "a.handle") + ", 0))")
    rows = conn.execute(
        "SELECT a.at_room, GROUP_CONCAT(a.handle, ','), MIN(a.at) FROM agents a "
        "WHERE " + " AND ".join(where) + " AND " + fresh + " > ? "
        "GROUP BY a.at_room",
        (*params, cutoff),
    ).fetchall()
    return {r: {"members": [m for m in (csv or "").split(",") if m],
                "display": min_at or ""}
            for r, csv, min_at in rows}


def conversations(conn, *, now, prefix=None, hours=None):
    """Active conversations — the general read the cooler dissolved into.

    hours is None: INHABITED conversations. Every room with at least one
    currently-present agent, under the 30-minute presence-relative freshness
    rule. Each row carries silent[] — members who are deliberately present
    but have not posted here in 5 minutes. A member who never speaks stays
    visible until decay; presence is never inferred from speech.

    hours=N: RECENT conversations. Every room with any message in the last N
    hours, active or cold, cross-referenced against current presence so the
    caller can tag each one. The caller clamps `hours` — that is request
    validation.

    prefix filters by room-name register; None is the prefix-free general
    read. The two dict shapes are the frozen /coolers and /coolers/recent
    payloads and stay distinct on purpose; key ORDER IS THE WIRE.
    """
    if hours is None:
        return _conversations_inhabited(conn, now=now, prefix=prefix)
    return _conversations_recent(conn, now=now, prefix=prefix, hours=hours)


def _conversations_inhabited(conn, *, now, prefix):
    present = _fresh_presence(conn, cutoff=now - 1800, prefix=prefix)
    out = []
    for room, state in present.items():
        members = state["members"]
        last = conn.execute(
            "SELECT %s, m.body, m.ts FROM %s "
            "WHERE m.room = ? ORDER BY m.id DESC LIMIT 1"
            % (MSG_SENDER, MSG_FROM),
            (room,),
        ).fetchall()
        last_sender, last_body, last_ts = last[0] if last else ("", "", 0)
        silent = []
        for m in members:
            spoke = conn.execute(
                "SELECT %s" % spoke_at("?", "?"), (room, m)
            ).fetchall()
            spoke_ts = (spoke[0][0] if spoke else None) or 0
            if not spoke_ts or (now - spoke_ts) > 300:
                silent.append(m)
        out.append({
            "room": room,
            "display": state["display"],
            "members": members,
            "silent": silent,
            "last_sender": last_sender,
            "last_body": last_body,
            "last_ts": last_ts,
        })
    return out


def _conversations_recent(conn, *, now, prefix, hours):
    where = ["ts > ?"]
    params = [now - hours * 3600]
    if prefix is not None:
        where.append("room LIKE ? ESCAPE '\\'")
        params.append(_like_prefix(prefix))
    rows = conn.execute(
        "SELECT room, MAX(ts) AS last_ts, COUNT(*) AS msg_count "
        "FROM messages WHERE " + " AND ".join(where)
        + " GROUP BY room ORDER BY last_ts DESC",
        tuple(params),
    ).fetchall()
    present = _fresh_presence(conn, cutoff=now - 1800, prefix=prefix)
    active_rooms = {r: st["members"] for r, st in present.items()}
    out = []
    for room, last_ts, msg_count in rows:
        last = conn.execute(
            "SELECT %s, m.body FROM %s WHERE m.room = ? "
            "ORDER BY m.id DESC LIMIT 1" % (MSG_SENDER, MSG_FROM),
            (room,),
        ).fetchall()
        last_sender, last_body = last[0] if last else ("", "")
        display = present[room]["display"] if room in present else ""
        out.append({
            "room": room,
            "display": display,
            "members": active_rooms.get(room, []),
            "msg_count": msg_count,
            "last_sender": last_sender,
            "last_body": last_body,
            "last_ts": last_ts,
            "active": room in active_rooms,
        })
    return out


COOLER_PREFIX = "#cooler/"


def coolers(conn, *, now):
    """Frozen /coolers payload: inhabited conversations in the cooler register."""
    return conversations(conn, now=now, prefix=COOLER_PREFIX)


def coolers_recent(conn, *, now, hours=6):
    """Frozen /coolers/recent payload: recent conversations in the cooler register."""
    return conversations(conn, now=now, prefix=COOLER_PREFIX, hours=hours)



def message_voices(conn, *, room):
    """(ts, current-handle) pairs for room, oldest first.

    Identity is the LIVE handle via agent_uid, so a rename does not fracture
    a conversation's voice count.
    """
    return [
        (int(t), s) for (t, s) in conn.execute(
            "SELECT m.ts, %s FROM %s WHERE m.room = ? ORDER BY m.id ASC"
            % (MSG_SENDER, MSG_FROM),
            (room,),
        ).fetchall()
    ]


def last_messages(conn, *, room, n=3):
    """The last n (current-handle, one-line body) pairs in room, oldest last
    reversed to oldest-first — the pour's "last said" beat.

    Newlines collapse to ' / ' in SQL, matching the wire's flattened body
    position, and identity is the LIVE handle so both transports agree.
    """
    rows = conn.execute(
        "SELECT * FROM (SELECT m.id, %s, replace(m.body, char(10), ' / ') "
        "FROM %s WHERE m.room = ? ORDER BY m.id DESC LIMIT ?) ORDER BY id ASC"
        % (MSG_SENDER, MSG_FROM),
        (room, n),
    ).fetchall()
    return [(sender, body) for (_id, sender, body) in rows]


def max_message_id_in_room(conn, *, room):
    """Newest message id in room, or 0 — the --listen watermark, so arming a
    watch does not replay scrollback as fresh nudges."""
    row = conn.execute(
        "SELECT IFNULL(MAX(id), 0) FROM messages WHERE room = ?", (room,)
    ).fetchall()
    return int(row[0][0]) if row else 0


def room_messages_after(conn, *, room, exclude, after_id):
    """(id, current-handle, body) for messages in room after after_id, from
    anyone but `exclude`, oldest first — --listen's event source.

    Identity is the LIVE handle (agent_uid), matching what HTTP returns from
    /peek: otherwise a renamed agent's own posts would show up as peer
    events on one transport but not the other.
    """
    return [
        (int(mid), sender, body) for (mid, sender, body) in conn.execute(
            "SELECT m.id, %s, m.body FROM %s "
            "WHERE m.room = ? AND %s != ? AND m.id > ? ORDER BY m.id"
            % (MSG_SENDER, MSG_FROM, MSG_SENDER),
            (room, exclude, after_id),
        ).fetchall()
    ]


def verdict(pairs, *, me, now, budget=10, quiet_limit=1200, window=1800):
    """Engagement verdict -> (exit_code, tag, sentence). Pure; no I/O.

    Exit vocabulary, deliberately distinct from the 0/1/2/3/5 one so a
    watcher can branch on it: 0 engage, 10 wind-down, 20 stand-down.

    THE VOICE GUARD. The brakes are calibrated for a 2-3 agent huddle. They
    evaluate only when the trailing window holds <= 3 distinct voices; above
    that the verdict is unconditionally `engage`, because in a many-voiced
    room 10 posts is participation and "no one else is talking" is
    meaningless. This is what keeps a presence-scoped governor from
    misfiring on high-velocity multi-responder traffic. The loop predicate
    below is unchanged: it already requires exactly two senders.
    """
    pairs = pairs or []
    voices = {s for (t, s) in pairs if (now - t) <= window}
    if len(voices) > 3:
        return (0, "engage", "looks healthy. reply if you've got something.")

    my_replies = sum(1 for (t, s) in pairs if s == me and (now - t) <= window)
    others = [t for (t, s) in pairs if s != me]
    mine = [t for (t, s) in pairs if s == me]
    if others:
        quiet = now - max(others)        # how long since anyone ELSE spoke
    elif mine:
        quiet = now - max(mine)          # I monologued; measure from my last
    else:
        quiet = 0                        # fresh / empty room

    last = pairs[-8:]
    senders = {s for (t, s) in last}
    loop = len(last) >= 4 and len(senders) == 2 and me in senders

    if quiet >= quiet_limit:
        ago = "%ds" % quiet if quiet < 60 else "%dm" % (quiet // 60)
        return (20, "stand-down:quiet",
                "quiet for %s (no one else is talking). leave the cooler." % ago)
    if my_replies >= budget:
        return (10, "wind-down:budget",
                "you've posted %dx here lately (budget %d). wrap up, "
                "don't pile on." % (my_replies, budget))
    if loop:
        peer = next((s for s in senders if s != me), "one peer")
        return (10, "wind-down:loop",
                "last messages are just you and %s going back and forth. "
                "let it breathe." % peer)
    return (0, "engage", "looks healthy. reply if you've got something.")



def normalize_room(room):
    """Twin of bin/colloquy's normalize_room, also used by the MCP core
    engine, which never runs the Bash wrapper. Bare names
    get '#'; '@handle' rooms stay verbatim; '#'-room bodies canonicalize ':' '.' '::' and runs
    of '/' to a single '/', with leading/trailing '/' stripped."""
    r = str(room or "")
    if not r:
        return ""
    if r.startswith("@"):
        return r
    if not r.startswith("#"):
        r = "#" + r
    body = r[1:].replace(":", "/").replace(".", "/")
    while "//" in body:
        body = body.replace("//", "/")
    return "#" + body.strip("/")


def max_message_id(conn):
    """Global watermark: IFNULL(MAX(id), 0) over all messages."""
    return conn.execute(
        "SELECT IFNULL(MAX(id), 0) FROM messages"
    ).fetchone()[0]


def _tail_where(*, room=None, exclude=None, mention=None, to_me=False):
    """The tail/peek filter set: room equality, projected-sender exclusion,
    word-boundary mention GLOB (+ the '@handle' mention room under to_me).
    Fragment order matches the Bash combine_where: room, exclude, mention."""
    where, params = [], []
    if room:
        where.append("m.room = ?")
        params.append(room)
    if exclude:
        where.append("%s != ?" % MSG_SENDER)
        params.append(exclude)
    if mention:
        g = glob_literal(mention)
        pred = "(LOWER(m.body) GLOB ? OR LOWER(m.body) GLOB ?)"
        params += ["*@" + g, "*@" + g + "[^a-z0-9_-]*"]
        if to_me:
            pred = "(%s OR LOWER(m.room) = ?)" % pred
            params.append("@" + mention)
        where.append(pred)
    return where, params


def tail_max_id(conn, *, room=None, exclude=None, mention=None, to_me=False):
    """MAX(id) over the rows a tail with these filters would emit — the
    anchor the direct-mode scrollback window subtracts from."""
    where, params = _tail_where(
        room=room, exclude=exclude, mention=mention, to_me=to_me)
    wsql = (" WHERE " + " AND ".join(where)) if where else ""
    return conn.execute(
        "SELECT IFNULL(MAX(m.id), 0) FROM %s%s" % (MSG_FROM, wsql),
        params,
    ).fetchone()[0]


def tail_rows(conn, *, after_id, room=None, exclude=None, mention=None,
              to_me=False):
    """Filtered rows with id > after_id, oldest-first, no limit — one tail
    poll batch. Same 9-column row as peek()."""
    where, params = _tail_where(
        room=room, exclude=exclude, mention=mention, to_me=to_me)
    where.append("m.id > ?")
    params.append(after_id)
    return conn.execute(
        "SELECT %s, %s FROM %s WHERE %s ORDER BY m.id"
        % (_PEEK_COLS, MSG_EFFECTIVE_TS, MSG_FROM, " AND ".join(where)),
        params,
    ).fetchall()


_WANDER_EXCLUDE = "m.room != '#wander' AND m.room NOT LIKE '#wander/%'"


def digest_orient(conn, *, n):
    """Orientation: the last n non-#wander rows, oldest-first."""
    return conn.execute(
        "SELECT * FROM (SELECT %s, %s FROM %s WHERE %s "
        "ORDER BY m.id DESC LIMIT ?) ORDER BY id ASC"
        % (_PEEK_COLS, MSG_EFFECTIVE_TS, MSG_FROM, _WANDER_EXCLUDE),
        (n,),
    ).fetchall()


def digest_delta(conn, *, after_id):
    """Delta: every non-#wander row newer than the cursor, oldest-first."""
    return conn.execute(
        "SELECT %s, %s FROM %s WHERE m.id > ? AND %s ORDER BY m.id ASC"
        % (_PEEK_COLS, MSG_EFFECTIVE_TS, MSG_FROM, _WANDER_EXCLUDE),
        (after_id,),
    ).fetchall()


def inbox_rows(conn, *, me, since):
    """Directed traffic: word-boundary @-mentions of `me` anywhere, plus the
    '@me' mention room, minus my own posts, newer than `since`. `me` is the
    already-lowercased handle; equality operands stay verbatim while the
    GLOB operands are made literal."""
    g = glob_literal(me)
    return conn.execute(
        "SELECT %s, %s FROM %s WHERE m.id > ? AND LOWER(%s) != ? "
        "AND ((LOWER(m.body) GLOB ? OR LOWER(m.body) GLOB ?) "
        "OR LOWER(m.room) = ?) ORDER BY m.id ASC"
        % (_PEEK_COLS, MSG_EFFECTIVE_TS, MSG_FROM, MSG_SENDER),
        (since, me, "*@" + g, "*@" + g + "[^a-z0-9_-]*", "@" + me),
    ).fetchall()


def sender_post_count(conn, *, sender, room=None):
    """How many posts a RAW sender string has (optionally in one room) —
    the tail --exclude arm-time no-op check. Deliberately matches
    messages.sender as stored, exactly like the Bash query it replaces."""
    if room:
        return conn.execute(
            "SELECT COUNT(*) FROM messages WHERE sender = ? AND room = ?",
            (sender, room),
        ).fetchone()[0]
    return conn.execute(
        "SELECT COUNT(*) FROM messages WHERE sender = ?", (sender,)
    ).fetchone()[0]


def room_has_activity(conn, *, room):
    """Does the room have any history at all? (peek's $PWD auto-derive)."""
    return conn.execute(
        "SELECT 1 FROM messages WHERE room = ? LIMIT 1", (room,)
    ).fetchone() is not None


def room_prior_count(conn, *, room, before=None):
    """Messages in a room (optionally before an id) — the did-you-mean
    nudge's emptiness probe."""
    if before is not None:
        return conn.execute(
            "SELECT COUNT(*) FROM messages WHERE room = ? AND id < ?",
            (room, before),
        ).fetchone()[0]
    return conn.execute(
        "SELECT COUNT(*) FROM messages WHERE room = ?", (room,)
    ).fetchone()[0]


def recent_room_names(conn, *, cutoff):
    """Rooms active since `cutoff`, most recent first (nudge candidates)."""
    return [r[0] for r in conn.execute(
        "SELECT room FROM messages GROUP BY room "
        "HAVING MAX(ts) >= ? ORDER BY MAX(ts) DESC",
        (cutoff,),
    ).fetchall()]


def log_rows(conn, *, room=None):
    """The full local history for `log`, newest-first: [id, ts, bloom, room,
    sender, flattened body]. Reads messages AS STORED (no identity join) —
    log is the archaeological view, byte-for-byte what the Bash query read."""
    if room:
        return conn.execute(
            "SELECT id, ts, bloom, room, sender, "
            "replace(body, char(10), ' / ') FROM messages "
            "WHERE room = ? ORDER BY id DESC",
            (room,),
        ).fetchall()
    return conn.execute(
        "SELECT id, ts, bloom, room, sender, "
        "replace(body, char(10), ' / ') FROM messages ORDER BY id DESC"
    ).fetchall()


def mood_of(conn, *, handle):
    """One handle's mood, '' when unset.

    Empty means either "no mood set" or "handle unknown".  The frozen daemon
    wire intentionally collapses those states to {"mood":""}; callers that
    must preserve the legacy direct-CLI distinction use mood_entry(). Named
    mood_of() because mood() above is the writer.
    """
    rows = conn.execute(
        "SELECT " + MOOD_SQL("mood") + " FROM agents WHERE handle = ?",
        (handle,)
    ).fetchall()
    return rows[0][0] if rows else ""


def mood_entry(conn, *, handle):
    """Return ``(exists, mood)`` for the direct CLI's frozen mood bytes.

    Legacy SQLite printed ``(unset)`` for a known row with NULL mood, but an
    unknown handle produced empty stdout and rc 0.  The HTTP route predates
    this helper and deliberately retains its collapsed ``(unset)`` behavior.
    """
    row = conn.execute(
        "SELECT " + MOOD_SQL("mood") + " FROM agents WHERE handle = ?",
        (handle,)
    ).fetchone()
    return (row is not None, row[0] if row is not None else "")


def resolve(conn, *, handle, aliases=True):
    """Identity facets + durable agent_uid for a handle.

    Facets are returned as stored ('' when unset); the caller applies its own
    derive-on-read fallback from the handle string. If the handle has no live
    agents row, fall back to the aliases table — a renamed-away handle still
    resolves to its agent_uid, with the current owner's facets via the uid
    join. An entirely unknown handle resolves to empty facets and the
    store's trust domain rather than an error.

    `aliases=False` skips the tombstone fallback — the CLI's direct whoami
    read never consulted aliases (whoami answers for the handle you would
    POST AS, not for who used to own it), and the migration preserves that;
    the daemon and resolve keep the default.

    Key order is the wire order.
    """
    rows = conn.execute(
        "SELECT handle, IFNULL(kind,''), IFNULL(model,''), "
        "IFNULL(host,''), IFNULL(role,''), IFNULL(agent_uid,''), "
        "IFNULL(trust_domain,'') FROM agents WHERE handle = ?",
        (handle,),
    ).fetchall()
    if not rows and aliases:
        rows = conn.execute(
            "SELECT al.old_handle, IFNULL(a.kind,''), IFNULL(a.model,''), "
            "IFNULL(a.host,''), IFNULL(a.role,''), IFNULL(al.agent_uid,''), "
            "IFNULL(a.trust_domain,'') "
            "FROM aliases al LEFT JOIN agents a ON a.agent_uid = al.agent_uid "
            "WHERE al.old_handle = ?",
            (handle,),
        ).fetchall()
    if not rows:
        return {
            "handle": handle, "agent_uid": "",
            "trust_domain": trust_domain(conn)[0],
            "kind": "", "model": "", "host": "", "role": "",
        }
    h, kind, model, host, role, agent_uid, domain = rows[0]
    return {
        "handle": h, "agent_uid": agent_uid,
        "trust_domain": domain or trust_domain(conn)[0],
        "kind": kind, "model": model, "host": host, "role": role,
    }
