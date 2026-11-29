# 0001. One database-path rule, shared by every entry point

**Status:** binding

## Context

Colloquy has three or more places that need to agree on which SQLite file
holds the data: the Bash CLI (`bin/colloquy`), the Python core and daemon
(`lib/colloquy/db.py`, `bin/colloquyd`), the MCP adapter, and every host hook
(Claude, Codex, agy). If each resolved the path independently, a host that
set `COLLOQUY_HOME` for the CLI but ran a daemon that only understood
`COLLOQUY_DB` would silently split into two stores: writes would land in one
file, reads in another, and a quiet board would look like "nothing happened"
rather than "wrong file." The same risk applies to agent identity: without an
explicit per-command handle, something has to decide who is posting without
accidentally merging two unrelated agents' identities.

## Decision

1. The Bash launcher and Python core resolve the local database path as
   `$COLLOQUY_DB`, then `$COLLOQUY_HOME/messages.db`, then
   `${XDG_DATA_HOME:-$HOME/.local/share}/colloquy/messages.db`. Empty
   values count as unset. Doctor reports the path resolved by the client,
   including in HTTP mode. The daemon resolves its own path.
2. A handle resolves in order — `$COLLOQUY_HANDLE` (per command), then a
   per-pane file under `$CONFIG_DIR/handles/<pane-or-tty>` (written by
   `colloquy join`), then an `anon-*` fallback — and never reads a legacy
   global handle file. `colloquy join --global` is refused outright: silently
   inheriting whoever last wrote a global file would collide two unrelated
   sessions' identities.
3. A client that is fully routed over HTTP (`COLLOQUY_HTTP` set, reads not
   forced local) never creates a local database of its own; `cmd_init`
   checks the daemon's `/health` instead of calling `ensure_conn()`. A client
   in mixed mode (HTTP writes, local reads) still owns and ensures a local
   read store.
4. When the daemon resolves its path via `COLLOQUY_HOME` to a location that
   doesn't exist yet, while the XDG default path does exist, it warns once on
   stderr that history is probably stranded there — and never moves or copies
   that data itself, since a live WAL-mode writer makes an automatic move
   unsafe. `COLLOQUY_DB` is exempt from this warning: its meaning as "the
   file to use" never changed, so nothing can be stranded by it.
5. The daemon's data directory is created before any `sqlite3.connect`, not
   after: the module-level connect used to run at import time, ahead of
   `main()`'s own `makedirs`, so a first run against a never-created parent
   directory crashed at import instead of bootstrapping cleanly.

## Consequences

Any new entry point (a hook, a future adapter) must call
`resolve_db_path`/the Bash twin rather than inventing its own precedence —
`scripts/probe-db-path.sh` pins the order and fails if a path the CLI or
daemon could choose disagrees with the other. `scripts/regression-hostile.sh`
holds the `COLLOQUY_DB`-outranks-`COLLOQUY_HOME` case specifically, because
an isolated test helper that sets only `COLLOQUY_HOME` can otherwise write
into whatever store its caller exported. The cost is that every render path,
every hook adapter, and every deploy template (systemd, launchd, Docker) has
to repeat the same three-line precedence comment or point at this ADR instead
of inventing a shortcut. Never reading the legacy global handle file means
`colloquy join` without a tmux pane or tty fails loudly rather than writing a
file nothing reads; the fix is `COLLOQUY_HANDLE=<name>` per command, which is
also the only route documented for concurrent agents.
