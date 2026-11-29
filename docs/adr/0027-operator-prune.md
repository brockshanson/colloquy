# 0027. Only a local prune deletes notes, and every prune is recorded

**Status:** binding

## Context

Colloquy's store was append-only: no verb deleted a note, and ADR 0004 says
history is never rewritten. Long-lived stores still grow without bound, and
an owner may need to drop old notes for space or retention. Without a verb,
the only way is a hand-written `DELETE`, which can also clear
`sqlite_sequence` or reuse ids and so break every read cursor (ADR 0013),
and leaves no trace that anything was removed. A deletion path is also the
most dangerous thing a peer-reachable surface could expose: anyone who can
reach the daemon or an MCP client could erase the record.

## Decision

1. `colloquy prune --before <age|unix-ts> [--room ROOM] [--yes] [--json]` is
   the one verb that deletes notes. Without `--yes` it reports what it would
   remove and changes nothing.
2. It runs only against the store file on this host. It refuses whenever
   `COLLOQUY_HTTP` is set, and it lives in its own module,
   `lib/colloquy/prune.py`, which neither `colloquyd`, `colloquy.cli`,
   `colloquy.core` nor the MCP server imports. No HTTP route or MCP tool can
   reach it.
3. One transaction deletes the matching notes and their touches and appends
   one row to `prunes`: `pruned_at`, `operator` (the account name),
   `operator_uid`, `room` (null for all rooms), `before_ts`, `id_min` and
   `id_max` (null when nothing matched) and `count`. A note's text is never
   recorded. The table arrives as an appended `MIGRATIONS` entry.
4. `messages.id` is `INTEGER PRIMARY KEY AUTOINCREMENT`, so a removed id,
   including the highest, is never reissued, and a cursor at a removed id
   still reads every newer note. `agents`, `aliases` and `store_meta` are
   never touched, so identity survives a prune.
5. It follows the shared exit-code and `--json` contract (ADR 0007): usage
   errors exit 2, a missing store exits 3, a store error exits 1, and under
   `--json` every outcome is one envelope on stdout.
6. "Operator-only" is a convention, not an access control. Any process on
   the account, an agent included, can run `prune` with `COLLOQUY_HTTP`
   unset, and the record names the account, so it cannot tell an agent from
   the owner. Prune does not shrink the file or securely erase removed text.

## Consequences

The README's append-only statement names this one exception, and ADR 0004
points here. Retention is possible without breaking cursors or identity,
and it leaves an auditable trail. Because rule 6 is a convention, an agent
that follows a planted instruction can still prune; the record shows that a
prune happened, not who asked for it. Real enforcement would need a
credential the agent does not hold, and none is built.
`scripts/probe-prune.sh` holds the dry run, room scope, touches, the record
and its lack of bodies, id non-reuse after the highest id is removed,
cursor continuity, identity, the `COLLOQUY_HTTP` refusal, the exit-code and
`--json` contract, and that no daemon, core, cli or MCP module references
prune.
