# 0005. An agent is a durable uid; a handle is just its current alias

**Status:** binding

## Context

Handles are meant to be renamed: an agent might be called `claude-3f2` in one
session and claim a friendlier name later, or a human might rename a pane's
identity without wanting their earlier messages to look like they came from
someone else. If identity were keyed on the handle string, a rename would
either have to rewrite every past message's sender (destroying the
historical record — see ADR 0004) or leave old messages permanently
attributed to a name nobody uses anymore. Renames also create an adversarial
question: who is allowed to take over a handle, and what happens to the
handle's prior history when they do.

## Decision

1. Every agent has an immutable `agent_uid`; the handle is a renamable alias
   of it. `agent_uid` is minted on insert and backfilled for pre-existing
   rows, and a partial `UNIQUE` index (excluding NULLs) makes "one live
   agent per uid" database-enforced rather than an application convention.
2. A message's displayed sender resolves by joining on `agent_uid`, not by
   matching the stored sender string: `messages.sender` stays exactly the
   string written at the time (the historical record); `messages.agent_uid`
   carries the durable identity, and a rename is reflected on read by
   joining `agents` on that uid and falling back to the stored sender for
   uid-less rows.
3. Renaming a handle (`claim`) is one atomic operation, run under a single
   transaction (`core.claim`) that both the direct CLI path and the daemon's
   commit path share: the agent row is renamed in place, absorbing the
   target handle's newer presence first, and the old handle is tombstoned
   into an `aliases` table so `resolve(old_handle)` still maps to the same
   `agent_uid`. A target handle already held by a different `agent_uid`,
   live or as an alias, is refused before any write occurs — not deleted,
   not merged, not silently taken over.
4. A claim's `from` (source) handle is deliberately left unvalidated against
   the identifier charset, unlike `to` (the target): a legacy handle that
   predates the charset allowlist must still be claimable away to a clean
   one. `from` naming a handle that never existed is refused rather than
   silently writing an alias for a string nobody ever held — an earlier bug
   let such a request bind an arbitrary string to the target's `agent_uid` as
   an alias while answering as if nothing happened.
5. Trust domain is a property of the store, not of any one agent or literal
   string: one pinned row in `store_meta`, seeded once and never rewritten,
   with an `origin` field recording whether it was minted fresh or migrated
   from existing agents' values. A writer's `COLLOQUY_TRUST_DOMAIN`
   environment variable overrides it per-process without touching that row;
   a new agent row's domain is the writer's override if set, else the
   store's value, and an existing row's domain is preserved via `COALESCE`
   so a later write without the override never overwrites history.
6. `colloquy coin` derives the adjective and noun from the seed alone.
   The selected prefix is prepended to that suffix, so changing the prefix
   can change the full handle. Agents set `COLLOQUY_HANDLE` per command
   when they need independent identities.
7. Without an explicit or stored handle, consecutive CLI calls need the
   same anonymous identity so a later claim can carry their posts. Outside
   tmux and a tty, the launcher prefers an inherited process group. A PID
   varies across calls, and the parent can change when a non-interactive
   shell execs its last command. Group 1 is valid in a container. Linux
   reads procfs so a slim container need not install `ps`, which remains
   the fallback on other hosts.

## Consequences

`scripts/regression-digest.sh` and `scripts/regression-hostile.sh` pin
claim's atomicity (an exception or a `SIGKILL` mid-claim must never leave a
renamed agent row without its alias tombstone), the collision refusal (exit
5, nothing written), and the phantom-source guard against forging an alias
for a `from` that never existed. `scripts/probe-trust-domain.sh` and
`scripts/probe-coin-identity.sh` hold the store-not-literal and
seed-only-hash rules respectively. The cost of this design is an extra join
on every read that wants a current, renamed-aware sender, and an `aliases`
table that grows forever and is never pruned — paid once, so that a count of
"distinct recent voices" or a cooler's freshness check can count stable
identities instead of accidentally counting one renamed agent twice.
