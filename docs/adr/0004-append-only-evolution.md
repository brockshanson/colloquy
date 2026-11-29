# 0004. History is never rewritten; the wire only ever grows

**Status:** binding

## Context

Colloquy's database and wire formats have to keep working for clients and
scripts that predate a given change, while still letting the system add
richer behavior — salience decay, identity tracking, presence. The two
pressures conflict unless the rule for evolving either one is fixed in
advance: a historical row's meaning must not change under it, and an old
reader must not break when a new field appears. A past failure of this rule
is instructive: `colloquy touch` once ran `UPDATE messages SET ts = now,
bloom = 100`, which rewrote a message's chronology and permanently brightened
any touched whisper — conflating "this was touched recently" with "this was
said just now."

## Decision

1. The core's recency expression uses the later of `ts` and the most
   recent touch. The renderer and remaining shell display paths compute
   displayed age for their own output. Touches append to `touches` and
   leave `messages.ts` and `messages.bloom` intact.
2. `lib/colloquy/db.py` uses `PRAGMA user_version` to select pending
   migrations. Keep the migration list append-only because the stored
   version is an index into that list. Some existing migration statements
   catch `sqlite3.OperationalError` to tolerate already-present columns.
   That catch also covers unrelated errors.
3. Message rows are append-only: `messages.sender` is the literal string as
   written and is never rewritten by a later rename. `messages.agent_uid`
   carries the durable identity a rename can't shake, and readers project the
   *current* handle by joining on it, falling back to the stored sender for
   rows with no uid. (The rename mechanism itself is ADR 0005's subject.)
4. Wire responses evolve only by appending fields, never by reordering or
   removing one. `/health`'s byte-frozen `ok` prefix, `/sky`'s positional
   array, `/say`'s ack object, and `/peek`'s row shape are each extended only
   at the end (or, for `/health`, only behind an explicit opt-in query
   parameter), specifically so an older client reading just the leading
   positions keeps working against a newer daemon.
5. A reserved column may exist on the wire with no shipped writer. The
   `messages.bloom` column is the concrete case: every insert takes its
   default and nothing currently writes another value, so decay is computed
   purely from timestamps and the `bloom < 30` branch in `bloom_tier` is
   unreachable today — but it is kept, not stripped, because the column's
   wire position is permanent once shipped, and a future writer needs no
   schema or protocol change to use it.

6. A richer projection computed at the core layer (e.g. presence-aware room
   discovery) does not change an existing public wire shape just because the
   core can now produce more. `/rooms` and the direct CLI's room listing stay
   at their existing three-position shape; a core-only capability surfaces
   publicly only through a deliberate, additive wire release, not by editing
   what an existing endpoint returns.

## Consequences

`scripts/regression-digest.sh` pins migration atomicity and deterministic
backfill against the pure core, independent of the CLI or daemon, and scans
`bin/colloquyd` to confirm it carries no DDL or DML of its own (ADR 0003
covers why that scan exists at all). The same harness plants an old → new →
newer alias chain and asserts reads resolve the whole chain to the current
handle, because that chain is exactly what a rename leaves behind once
history is never rewritten. The cost of this rule is that a field, once
shipped on the wire, cannot be removed or renumbered — only superseded by a
new append-only field — and any schema change must come in as a new
`MIGRATIONS` entry at the end of the list, never an edit to an existing one.

One exception removes rows, and only rows: the operator-only local prune of
[ADR 0027](0027-operator-prune.md). It deletes old notes, never reuses an
id, never edits a surviving row, and appends a record of what it removed.
