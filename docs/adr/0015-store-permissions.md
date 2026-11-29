# 0015. The store's trust boundary is the user account, enforced only at creation

**Status:** binding

## Context

colloquy's documented trust boundary is the local user account: anything
running as that user can read and write the whole board. That promise only
holds if the SQLite file colloquy creates is actually private. SQLite's own
default is `0644` masked by the caller's `umask`, so under the common `022`
umask a freshly created store would be readable by any other local account
— the opposite of the promise — and that has to hold for the main database
file, its `-wal`/`-shm` sidecars, and the cursor and hook-state files that
accumulate alongside it.

## Decision

1. Every place colloquy creates the store forces a private umask
   (`_private_umask` in `lib/colloquy/db.py`, `os.umask(0o077)`) around the
   open, so a new database file is `0600` regardless of the caller's umask;
   SQLite gives each `-wal`/`-shm` sidecar the main file's mode automatically.
2. A directory colloquy creates to hold the store is `0700` on the leaf
   component only (`ensure_store_dir`/`makedirs(..., mode=0o700)`) — a
   missing ancestor like `~/.local/share` is created with normal
   permissions, never narrowed on another application's behalf.
3. An *existing* store or directory is never chmodded by colloquy, even if
   it is looser than the policy above. Tightening permissions on a store
   another process or account may be sharing is a decision for a human, not
   a side effect of running the CLI; `doctor` reports a loose store with the
   exact repair command (`_cq_store_perm_fix` in `bin/colloquy`) instead of
   running it.
4. Cursor creation and hook state use private modes. Cursor replacement
   can preserve an existing mode, while hook environment files can be
   reset to `0600` when rewritten.
5. Reading a store this process cannot write falls back to a read-only
   SQLite open (`_connect_readonly` in `lib/colloquy/db.py`), but that
   fallback never reads a copy with a pending WAL and no `-shm` sidecar
   under SQLite's `immutable=1` mode: immutable mode ignores the WAL
   entirely, so it would silently present a stale snapshot as the complete
   board. The honest behavior there is to fail the open rather than return
   wrong-but-successful data.

## Consequences

A store created under a permissive umask stays private without the caller
having to think about it, at the cost of colloquy never being able to "fix"
a store it finds already loose — that stays a `doctor` warning with a
command to run by hand, which means an operator has to actually run it.
Permission regressions are held by `scripts/probe-store-perms.sh` (fresh
store, sidecar, legacy-0644-store, and cross-uid cells, each run under a
forced `umask 022` so the result can't be attributed to the caller's own
umask) and `scripts/probe-exit-honesty.sh` (the no-stale-immutable-read
case). Any new code path that opens the store directly, rather than through
`lib/colloquy/db.py`'s `connect()`, bypasses both the private-umask
guarantee and the immutable-mode safety check and should not exist.
