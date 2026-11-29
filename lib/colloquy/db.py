"""Schema owner for colloquy.

THE one DDL source. Every CREATE TABLE / CREATE INDEX / ALTER TABLE for the
messages database lives in this module and nowhere else — the daemon calls
ensure_db() on startup, the CLI calls it via `python3 -m colloquy.ensure`.
The regression harness guards against a second DDL site. This module owns
the shared schema for both transports.

Anti-formalism applies here too: plain functions over a sqlite3.Connection,
no ORM, no dataclass layer. Keep imports cheap (sqlite3 only — never
http.server).

MIGRATIONS is APPEND-ONLY: never reorder, never remove. PRAGMA user_version
records how many entries have been applied, so a warm database executes
zero DDL — ensure_db() is a no-op after its first run (this
replaced 11 unconditional sqlite3 subprocess spawns per CLI invocation).
"""
import contextlib
import os
import sqlite3


def default_db_path(environ=None):
    """${XDG_DATA_HOME:-$HOME/.local/share}/colloquy/messages.db."""
    env = os.environ if environ is None else environ
    base = env.get("XDG_DATA_HOME") or os.path.join(
        os.path.expanduser("~"), ".local", "share")
    return os.path.join(base, "colloquy", "messages.db")


def resolve_db_path(environ=None):
    """THE database-path rule, shared by the CLI adapter and colloquyd. Returns
    (path, source), where source names the variable that decided:

      COLLOQUY_DB    an explicit file
      COLLOQUY_HOME  $COLLOQUY_HOME/messages.db
      XDG_DATA_HOME  $XDG_DATA_HOME/colloquy/messages.db
      default        ~/.local/share/colloquy/messages.db

    Empty counts as unset, matching ${VAR:-} in the Bash twin at the top of
    bin/colloquy — keep the two in step. One rule for both, so a unit that
    sets COLLOQUY_HOME is honored by the daemon as well as the CLI.
    """
    env = os.environ if environ is None else environ
    if env.get("COLLOQUY_DB"):
        return env["COLLOQUY_DB"], "COLLOQUY_DB"
    if env.get("COLLOQUY_HOME"):
        return os.path.join(env["COLLOQUY_HOME"], "messages.db"), "COLLOQUY_HOME"
    return (default_db_path(env),
            "XDG_DATA_HOME" if env.get("XDG_DATA_HOME") else "default")


class StoreError(sqlite3.Error):
    """The store could not be opened or read, said in the house form:
    `message` is what failed and why, `hint` the next
    command. A sqlite3.Error subclass on purpose, so the adapter's existing
    best-effort `except sqlite3.Error` sites keep degrading as before; the
    top-level handlers (cli.main, colloquy.ensure, colloquyd) print it
    instead of a traceback."""

    def __init__(self, message, hint):
        super().__init__(message)
        self.message = message
        self.hint = hint


def describe_error(err, path):
    """Map an OSError/sqlite3.Error met while opening or reading the store at
    `path` to a StoreError. Classifies by SQLite's own words, because the
    exception class alone does not separate "corrupt" from "locked"."""
    if isinstance(err, StoreError):
        return err
    text = str(err)
    low = text.lower()
    q = "'" + path.replace("'", "'\\''") + "'"
    if isinstance(err, OSError):
        target = err.filename or os.path.dirname(path) or "."
        return StoreError(
            "cannot create the database directory %s: %s"
            % (target, err.strerror or text),
            "colloquy doctor   (names the variable that chose this path; "
            "point COLLOQUY_DB at a file in a directory you can write)")
    if "not a database" in low or "malformed" in low or "corrupt" in low:
        return StoreError(
            "the database at %s is not a readable SQLite store (%s)"
            % (path, text),
            "sqlite3 %s 'PRAGMA integrity_check'   (then restore a backup, "
            "or move the file and its -wal/-shm aside to start fresh)" % q)
    if "unable to open" in low or "readonly" in low or "read-only" in low:
        d = os.path.dirname(path) or "."
        dq = "'" + d.replace("'", "'\\''") + "'"
        how = "" if "unable to open" in low else " for writing"
        return StoreError(
            "cannot open the database at %s%s (%s)" % (path, how, text),
            "ls -ld %s %s   (fix the permissions shown, or point COLLOQUY_DB "
            "at a file you can write)" % (dq, q))
    if "locked" in low or "busy" in low:
        return StoreError(
            "the database at %s stayed locked past the 5 s busy timeout (%s)"
            % (path, text),
            "retry the command   (a long write elsewhere holds the lock)")
    return StoreError("database error at %s: %s" % (path, text),
                      "colloquy doctor")


@contextlib.contextmanager
def _private_umask():
    """Owner-only creation for the store. The README's trust
    boundary is the user account, but SQLite creates files 0644 & ~umask, so
    under the common 022 umask any local uid could read every row. umask is
    process-global: callers hold it only around open, which in the daemon
    happens at import, before any thread starts."""
    old = os.umask(0o077)
    try:
        yield
    finally:
        os.umask(old)


def ensure_store_dir(path):
    """Create the directory holding the database at `path`, 0700 if new.

    Only the leaf is made private (makedirs applies `mode` to the last
    component alone), so a missing ~/.local/share is not narrowed on another
    application's behalf. An existing directory is never chmodded: tightening
    a store someone else may share is a decision, not a side effect
    (`doctor` reports loose modes instead).

    A directory that cannot be made raises StoreError, not
    the bare PermissionError traceback it used to."""
    try:
        os.makedirs(os.path.dirname(path) or ".", mode=0o700, exist_ok=True)
    except OSError as e:
        raise describe_error(e, path) from None


WAL_UNSAFE_FS = frozenset((
    "9p", "v9fs", "drvfs", "nfs", "nfs4", "cifs", "smb3", "smbfs",
    "afpfs", "webdav", "fuse.sshfs", "sshfs",
))


def _mount_rows(text):
    """(mountpoint, fstype) pairs from a mount table: Linux
    /proc/self/mountinfo, or `mount` output in the BSD/macOS shape
    ("src on /mp (type, opts)") or the Linux shape ("src on /mp type T
    (opts)"). Unparseable lines are skipped."""
    import re
    rows = []
    for line in text.splitlines():
        if " - " in line and not line.lstrip().startswith("/") \
                and line.split(" ", 1)[0].isdigit():
            pre, _, post = line.partition(" - ")
            fields = pre.split(" ")
            if len(fields) >= 5 and post.split(" "):
                mp = re.sub(r"\\([0-7]{3})",
                            lambda m: chr(int(m.group(1), 8)), fields[4])
                rows.append((mp, post.split(" ")[0]))
            continue
        m = re.match(r"^.*? on (/.*?) type (\S+) \(", line) \
            or re.match(r"^.*? on (/.*?) \(([^,)\s]+)", line)
        if m:
            rows.append((m.group(1), m.group(2)))
    return rows


def _mount_table():
    """The mount table text for this host, or "" when none can be read.
    Inside a with-fixture.sh fixture, CQ_MOUNTINFO names a planted table
    instead, so a probe can show the warning firing without a real 9p or
    NFS mount; outside a fixture it is ignored."""
    planted = os.environ.get("CQ_MOUNTINFO") \
        if os.environ.get("COLLOQUY_FIXTURE_ROOT") else None
    try:
        if planted:
            with open(planted, encoding="utf-8", errors="replace") as f:
                return f.read()
        if os.path.exists("/proc/self/mountinfo"):
            with open("/proc/self/mountinfo", encoding="utf-8",
                      errors="replace") as f:
                return f.read()
        import subprocess
        for exe in ("/sbin/mount", "/usr/sbin/mount", "/bin/mount"):
            if os.access(exe, os.X_OK):
                return subprocess.run(
                    [exe], capture_output=True, text=True, timeout=2.0,
                    errors="replace").stdout
    except Exception:
        return ""
    return ""


def store_fs_type(path):
    """The filesystem type holding `path` (the store, or where it will be
    created), from the longest mount point containing its nearest existing
    ancestor; None when the mount table cannot be read."""
    probe = os.path.realpath(os.path.dirname(os.path.abspath(path)) or "/")
    while not os.path.exists(probe) and probe != "/":
        probe = os.path.dirname(probe)
    return _fs_for(probe, _mount_rows(_mount_table()))


def _fs_for(probe, rows):
    """The type of the longest mount point in `rows` containing `probe`."""
    best, best_type = "", None
    for mp, fstype in rows:
        mp_n = mp.rstrip("/") or "/"
        if probe == mp_n or mp_n == "/" or probe.startswith(mp_n + "/"):
            if len(mp_n) >= len(best):
                best, best_type = mp_n, fstype
    return best_type


def wal_unsafe_fs(path):
    """The filesystem type when the store at `path` sits on one where
    SQLite's WAL mode is unsafe (network and 9p filesystems do not reliably
    provide the shared memory WAL needs, so concurrent writers can corrupt
    the store without an error), else None."""
    fstype = store_fs_type(path)
    return fstype if fstype in WAL_UNSAFE_FS else None


def wal_unsafe_warning(path, fstype):
    return ("colloquy: WARN the store %s is on %s, where SQLite WAL is not "
            "safe; keep it on a local filesystem (on WSL, under the Linux "
            "home, never /mnt/*), e.g. COLLOQUY_DB=~/.local/share/colloquy/"
            "messages.db" % (path, fstype))


def connect(path, *, check_same_thread=True):
    """Open a colloquy SQLite connection with the shared runtime policy.

    A database file created here is 0600. Its -wal/-shm sidecars follow
    without further help: SQLite gives each sidecar the main file's mode, so
    a new store's sidecars are 0600 whatever process later opens them, and an
    existing 0644 store keeps 0644 sidecars and keeps working unchanged.

    An unopenable or corrupt file raises StoreError: the
    journal_mode PRAGMA is the first statement that reads the header, so a
    non-database file fails here rather than deep inside a verb.

    A store created here on a filesystem where WAL is unsafe (see
    wal_unsafe_fs) gets a one-time warning on stderr; `doctor` repeats it.

    A store we cannot write still reads: see _connect_readonly.
    Writes through such a connection fail with SQLite's own "attempt to write
    a readonly database", which describe_error turns into the same StoreError
    a writable-open failure gives, so `say` still exits 1 with the reason."""
    created = not os.path.exists(path)
    try:
        conn = _connect_rw(path, check_same_thread)
        if created:
            fstype = wal_unsafe_fs(path)
            if fstype:
                import sys
                print(wal_unsafe_warning(path, fstype), file=sys.stderr)
        return conn
    except StoreError as rw_err:
        if not _readonly_candidate(path, rw_err):
            raise
        conn = _connect_readonly(path, check_same_thread)
        if conn is None:
            raise
        return conn


def _readonly_candidate(path, err):
    """True when a failed writable open looks like permissions, not damage:
    the file exists and SQLite said readonly / unable to open."""
    low = str(err).lower()
    return os.path.isfile(path) and (
        "readonly" in low or "read-only" in low or "unable to open" in low)


def _connect_readonly(path, check_same_thread):
    """Open `path` for reading only, or return None.

    The writable open fails on a store we may read but not write because
    `PRAGMA journal_mode = WAL`, like any WAL reader, needs the -shm index,
    and in a directory we cannot write a missing -shm cannot be created.
    macOS masks this in casual testing: its system SQLite keeps -wal/-shm
    after the last close. On Linux they are deleted at close, so the next
    reader of a read-only copy finds none.

    1. `mode=ro`: enough whenever a readable -shm exists (a live writer, or
       a persisted index). No WAL pragma: a reader cannot change the mode.
    2. `immutable=1`, only when no writer can be running and nothing is
       pending in a WAL: the directory is not writable by us, there is no
       -shm (every WAL connection, writer or reader, creates one), and the
       -wal is absent or empty (immutable ignores the WAL, so a non-empty
       one would be silently skipped). immutable also skips locking, so a
       writer that starts mid-read could be read torn; with no -shm present
       none is active, and read verbs are single short queries. The cost: a
       long `tail` on such a store will not see messages written after it
       opened. Measured on SQLite 3.53: `mode=ro` alone fails in exactly
       this no-sidecar case, which is why step 2 exists."""
    import urllib.parse  # lazy: only the fallback pays for it
    absolute = os.path.abspath(path)
    quoted = urllib.parse.quote(absolute)
    shm, wal = absolute + "-shm", absolute + "-wal"
    attempts = ["mode=ro"]
    if (not os.access(os.path.dirname(absolute), os.W_OK)
            and not os.path.exists(shm)
            and (not os.path.exists(wal) or os.path.getsize(wal) == 0)):
        attempts.append("immutable=1")
    for q in attempts:
        conn = None
        try:
            conn = sqlite3.connect("file:%s?%s" % (quoted, q), uri=True,
                                   timeout=5.0,
                                   check_same_thread=check_same_thread,
                                   isolation_level=None)
            conn.execute("PRAGMA busy_timeout = 5000")
            # Force a real read through the WAL index; connect() is lazy.
            conn.execute("SELECT count(*) FROM sqlite_master").fetchone()
            return conn
        except sqlite3.Error:
            if conn is not None:
                conn.close()
    return None


def _connect_rw(path, check_same_thread):
    with _private_umask():
        try:
            conn = sqlite3.connect(
                path,
                timeout=5.0,
                check_same_thread=check_same_thread,
                isolation_level=None,
            )
        except sqlite3.Error as e:
            raise describe_error(e, path) from None
        try:
            conn.execute("PRAGMA busy_timeout = 5000")
            conn.execute("PRAGMA journal_mode = WAL")
            conn.execute("PRAGMA synchronous = NORMAL")
            conn.execute("PRAGMA wal_autocheckpoint = 200")
        except sqlite3.Error as e:
            conn.close()
            raise describe_error(e, path) from None
        except Exception:
            conn.close()
            raise
    return conn


@contextlib.contextmanager
def tx(conn):
    """Run a write unit under BEGIN IMMEDIATE, committing or rolling back."""
    conn.execute("BEGIN IMMEDIATE")
    try:
        yield conn
        conn.execute("COMMIT")
    except BaseException:
        if conn.in_transaction:
            conn.execute("ROLLBACK")
        raise

SCHEMA_BOOTSTRAP = """
CREATE TABLE IF NOT EXISTS agents (
  handle TEXT PRIMARY KEY,
  mood TEXT,
  last_seen INTEGER NOT NULL,
  joined_at INTEGER NOT NULL
);
CREATE TABLE IF NOT EXISTS messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  ts INTEGER NOT NULL,
  room TEXT NOT NULL,
  sender TEXT NOT NULL,
  body TEXT NOT NULL,
  -- bloom: reserved; always 100
  bloom INTEGER NOT NULL DEFAULT 100
);
CREATE INDEX IF NOT EXISTS idx_messages_room_id ON messages(room, id);
CREATE INDEX IF NOT EXISTS idx_messages_ts ON messages(ts);
CREATE TABLE IF NOT EXISTS aliases (
  old_handle TEXT PRIMARY KEY,
  agent_uid TEXT,
  renamed_at INTEGER
);
"""


MIGRATIONS = [
    "ALTER TABLE agents ADD COLUMN at TEXT",
    "ALTER TABLE agents ADD COLUMN at_room TEXT",
    "ALTER TABLE agents ADD COLUMN at_set_at INTEGER",
    "ALTER TABLE agents ADD COLUMN kind TEXT",
    "ALTER TABLE agents ADD COLUMN model TEXT",
    "ALTER TABLE agents ADD COLUMN host TEXT",
    "ALTER TABLE agents ADD COLUMN role TEXT",
    "ALTER TABLE agents ADD COLUMN agent_uid TEXT",
    "ALTER TABLE agents ADD COLUMN trust_domain TEXT",
    "CREATE UNIQUE INDEX IF NOT EXISTS idx_agents_uid "
    "ON agents(agent_uid) WHERE agent_uid IS NOT NULL",
    "ALTER TABLE messages ADD COLUMN agent_uid TEXT",
    "CREATE INDEX IF NOT EXISTS idx_messages_agent_uid ON messages(agent_uid)",
    "ALTER TABLE messages ADD COLUMN touched_at INTEGER",
    "CREATE TABLE IF NOT EXISTS touches ("
    "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
    "  message_id INTEGER NOT NULL,"
    "  toucher TEXT NOT NULL,"
    "  agent_uid TEXT,"
    "  touched_at INTEGER NOT NULL)",
    "CREATE INDEX IF NOT EXISTS idx_touches_message "
    "ON touches(message_id, id)",
    "CREATE TABLE IF NOT EXISTS store_meta ("
    "id INTEGER PRIMARY KEY CHECK (id = 1), "
    "trust_domain TEXT NOT NULL, "
    "origin TEXT NOT NULL)",
    "CREATE TABLE IF NOT EXISTS prunes ("
    "  id INTEGER PRIMARY KEY AUTOINCREMENT,"
    "  pruned_at INTEGER NOT NULL,"
    "  operator TEXT NOT NULL,"
    "  operator_uid INTEGER NOT NULL,"
    "  room TEXT,"
    "  before_ts INTEGER NOT NULL,"
    "  id_min INTEGER,"
    "  id_max INTEGER,"
    "  count INTEGER NOT NULL)",
]


def mint_trust_domain():
    """A fresh store's domain: 'ws-' + 6 hex chars. Random, so nothing
    about the host or the user leaks into it."""
    return "ws-" + os.urandom(3).hex()  # os, not secrets: keep imports cheap


def _seed_store_meta(conn):
    """Seed store_meta once. An existing store whose
    non-null agents.trust_domain values are all ONE value (in practice an
    older fixed literal) keeps that value, so it behaves exactly as
    before and no agents row is rewritten. A fresh store, a store with no
    stamped rows, or one with mixed values gets a minted domain. A row that
    already exists is never replaced."""
    if conn.execute("SELECT 1 FROM store_meta WHERE id = 1").fetchone():
        return
    seen = [r[0] for r in conn.execute(
        "SELECT DISTINCT trust_domain FROM agents "
        "WHERE trust_domain IS NOT NULL LIMIT 2")]
    if len(seen) == 1:
        value, origin = seen[0], "migrated"
    else:
        value, origin = mint_trust_domain(), "minted"
    conn.execute(
        "INSERT INTO store_meta (id, trust_domain, origin) VALUES (1, ?, ?)",
        (value, origin))


def store_trust_domain(conn):
    """(trust_domain, origin) persisted in the store, or (None, None) when
    the store predates this feature and has not been ensured yet."""
    try:
        row = conn.execute(
            "SELECT trust_domain, origin FROM store_meta WHERE id = 1"
        ).fetchone()
    except sqlite3.OperationalError:
        return (None, None)
    return (row[0], row[1]) if row else (None, None)


def _backfill_identity(conn):
    """One-time, idempotent identity backfill. Mints an
    agent_uid for every pre-existing row that lacks one and fills a NULL
    trust_domain with the store's domain (store_meta, seeded just before
    this runs — it was the literal 'homelab'). randomblob() is evaluated per-row, so a multi-row UPDATE
    gets distinct uids; the partial UNIQUE index would reject a collision
    (negligible at 48 bits / ~170 rows). Both UPDATEs touch 0 rows on any
    database ensured after this migration: new rows get their uid minted on
    insert (both write paths), so this only fires alongside migration work."""
    conn.execute(
        "UPDATE agents SET agent_uid = 'ag_' || lower(hex(randomblob(6))) "
        "WHERE agent_uid IS NULL"
    )
    conn.execute(
        "UPDATE agents SET trust_domain = "
        "(SELECT trust_domain FROM store_meta WHERE id = 1) "
        "WHERE trust_domain IS NULL"
    )


def _backfill_message_uids(conn):
    """One-time, idempotent message-attribution backfill.

    Stamps messages.agent_uid for every pre-migration row whose sender still
    resolves DETERMINISTICALLY, in strict precedence order: an exact live
    agents.handle first, then an aliases.old_handle tombstone. Nothing is
    guessed — a sender matching neither (anon-wish, a handle whose agent row
    predates identity minting, a synthetic fixture) stays NULL and reads fall
    back to the stored sender. sender/body/ts/bloom are never touched.

    Runs after _backfill_identity so every live agent already has a uid.
    Both UPDATEs are `WHERE agent_uid IS NULL`, so a second run touches 0
    rows — and the user_version gate means there is normally no second run.
    """
    conn.execute(
        "UPDATE messages SET agent_uid = ("
        "  SELECT a.agent_uid FROM agents a WHERE a.handle = messages.sender) "
        "WHERE agent_uid IS NULL AND EXISTS ("
        "  SELECT 1 FROM agents a WHERE a.handle = messages.sender "
        "   AND a.agent_uid IS NOT NULL)"
    )
    conn.execute(
        "UPDATE messages SET agent_uid = ("
        "  SELECT al.agent_uid FROM aliases al "
        "   WHERE al.old_handle = messages.sender) "
        "WHERE agent_uid IS NULL AND EXISTS ("
        "  SELECT 1 FROM aliases al WHERE al.old_handle = messages.sender "
        "   AND al.agent_uid IS NOT NULL)"
    )


def unattributed_message_count(conn):
    """How many messages carry no agent_uid — the backfill's evidence number.

    Never zero in general: anon-wish posts are legitimately unattributed.
    Exposed so a release/migration check can record the count rather than
    infer it from a hand-written query.
    """
    return conn.execute(
        "SELECT COUNT(*) FROM messages WHERE agent_uid IS NULL"
    ).fetchone()[0]


def ensure_db(conn):
    """Bootstrap or migrate the database behind `conn` to the current schema.

    Gated on PRAGMA user_version: once it equals len(MIGRATIONS) the whole
    function is a single sub-ms PRAGMA read — zero DDL, zero ALTERs.

    Migrations, backfills, and the user_version advance run as ONE
    BEGIN IMMEDIATE unit. Per-migration version bumps were
    fine while every entry was a bare ALTER, but a migration that must be
    followed by a data repair cannot advance the version before that repair
    commits — a crash in between would leave a database reporting the new
    version with resolvable rows permanently skipped, and the user_version
    gate would never look again. All-or-nothing instead: a crash anywhere
    rolls back to the previous version and the next ensure redoes the whole
    (idempotent) block. BEGIN IMMEDIATE also holds the write lock across DDL
    and backfill, so a concurrent writer cannot slip a NULL-uid row in
    between them.

    The bootstrap executescript stays OUTSIDE the transaction: sqlite3's
    executescript implicitly commits on some Python versions, and it is
    IF NOT EXISTS throughout, so a crash after it leaves only tables that
    the next run would create anyway — user_version has not moved.

    The caller owns the connection (and, for the daemon, its lock).
    """
    ver = conn.execute("PRAGMA user_version").fetchone()[0]
    target = len(MIGRATIONS)
    if ver >= target:
        return
    conn.executescript(SCHEMA_BOOTSTRAP)
    with tx(conn):
        for n in range(ver, target):
            try:
                conn.execute(MIGRATIONS[n])
            except sqlite3.OperationalError:
                # Column already exists (a pre-user_version database whose
                # ALTERs were applied by the old dual-DDL code). Recording
                # the version below is exactly the repair. A prepare-time
                # error like this does not abort the enclosing transaction.
                pass
        # Seed BEFORE the identity backfill: it reads the distinct stamped
        # values the backfill would otherwise add to, and the backfill fills
        # NULLs from it.
        _seed_store_meta(conn)
        _backfill_identity(conn)
        _backfill_message_uids(conn)
        # PRAGMA takes no bound parameters; target is a trusted length.
        conn.execute("PRAGMA user_version = %d" % target)
