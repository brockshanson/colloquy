# Formalizing agent identity in colloquy

**Status:** proposed — the identity design as reviewed; shipped code is authoritative where they differ.

## Problem

Tools that record who did something — a review mark's `by:` field, an issue
tracker's actor, a log line — often record only a model family: `by: claude`.
In a multi-agent setting that is useless. With three Claude sessions in the
same room (`claude-mossy-kestrel`, `claude-tin-heron`, `claude-paper-wren`),
`by: claude` cannot tell them apart, name the host, or say what the agent was
doing.

colloquy already gives agents distinct, stable handles (`claude-mossy-kestrel`,
`codex-amber-lantern`, `gemini-salt-finch`), so attribution elsewhere should
reuse that vocabulary. **Presence** (mood, last_seen, cooler `at`) is not
**identity**: model, host and role carried only by convention inside the
handle string are something no tool can parse. This design records identity
explicitly, so colloquy is the canonical source of _who an agent is_,
consumable by any tool.

## Design

### 1. Identity columns on `agents` (append-only, CLI + daemon)

| Column | Meaning | Default (derived) |
|--------|---------|-------------------|
| `kind` | model/tool family (cheap grouping/display) | from handle prefix: `claude-*`→`claude`, `codex-*`→`codex`, `gemini-*`→`gemini`, `human-*`→`human`; `anon-*`→`other` |
| `model` | exact model identifier, for provenance | none (set via `iam --model`) |
| `host` | machine | `COLLOQUY_HOST`, else the short hostname, at upsert time |
| `role` | freeform context | handle after the first dash (`claude-mossy-kestrel`→`mossy-kestrel`) |

Design decisions:

- **Keep an exact `model` column alongside `kind`.** `kind` is for cheap
  grouping and display; `model` is the durable provenance record, so it is
  worth the churn of models changing.
- **`resolve` returns raw fields and a canonical `display` string**, so each
  consumer can format its own way while attribution stays consistent across
  tools.
- **Self-declaration is a separate, small `iam` verb**, not flags on `join`:
  `join` claims a handle for a pane, `iam` describes yourself.
- **Human marks keep `by: user`** in a browser-based review tool; the browser
  should not need to know a colloquy handle.

The columns self-populate from existing convention, so the registry fills in
with zero agent effort; explicit declaration overrides. They are nullable and
derived on read, so existing rows keep working.

### 2. Read-only resolvers (the part tools consume)

- `colloquy whoami [--json]` — your resolved handle, with no nag and no write.
  `--json` returns the full identity row. On an HTTP-routed host (for example
  a laptop routed to a peer's daemon) the handle resolves locally and the
  metadata comes from the daemon.
- `colloquy resolve <handle> [--json]` — look up _any_ agent's identity, for
  example to expand a `by:` into a readable author when rendering a review.

### 3. Self-declaration

`colloquy iam --kind K --model M --host H --role R` upserts your metadata when
convention is not enough (for example a `pm-ridge` handle whose kind is
Claude). Only the flags you pass are written; the rest stay derived.

### 4. Daemon parity

`colloquyd` mirrors the columns (append-only migration, the same idempotent
`ALTER` pattern), extends `/sky`'s wire shape by **appending** fields so
existing consumers keep working, and serves `/resolve` so HTTP-routed hosts
get the metadata.

# Identity hardening

Identity stays **convention-only**: colloquy does not adopt an external
standard (no attestation, tokens, revocation or DIDs). Four small hardenings
close the one defect a handle-only identity has: *if the handle were the only
id, `colloquy claim` (rename) would orphan every `by:`/`actor:`/log line that
referenced the old handle.*

### The spine: `agent_uid`

A handle is a **renamable alias** of a durable, immutable `agent_uid`
(`ag_` + 12 hex, e.g. `ag_714e82ce7266`). It is minted on first upsert (CLI and
daemon), backfilled for existing rows, and **never reassigned**. A `claim`
rename carries the uid (and the facets) onto the new handle, so attribution
survives a rename.

- **`agent_uid` is per handle lineage, not per process.** Two sequential runs
  that share a handle share a uid. It is a durable *identity* id, not a
  per-run id. (To distinguish two runs of the same handle in logs, add a
  separate run id — cf. OTel `gen_ai.conversation.id` — rather than
  overloading `agent_uid`.)
- **`trust_domain`** is a property of the **store**. Everyone sharing one database is one workshop, so the
  domain lives in a one-row `store_meta` table. A new agent row gets, in
  order: the writer's `COLLOQUY_TRUST_DOMAIN` (direct CLI or `colloquyd`; 1-64
  of `[A-Za-z0-9._-]`, anything else is refused), else the store's value. A
  fresh store mints `ws-` + 6 hex once, from randomness, never from a host or
  user name. An existing store whose stamped rows all carry one value keeps
  that value; no row is ever rewritten, and an env
  override never changes an existing row or the stored value.
  `whoami`/`resolve --json` fall back to the same value for an unregistered
  handle, on both transports, and `colloquy doctor` prints it with its source
  (`env`, `minted`, or `stored`). It is still bookkeeping: nothing enforces
  it, and there is no federation.
- **Database-enforced uniqueness:** a partial `UNIQUE INDEX idx_agents_uid ON
  agents(agent_uid) WHERE agent_uid IS NOT NULL` makes "one live agent per
  uid" a database invariant, not a convention.

### Rename = alias, not delete (`aliases` table)

`claim` renames the agent row **in place** (carrying uid and facets) and
records the old handle in a separate `aliases(old_handle PRIMARY KEY,
agent_uid, renamed_at)` table. `resolve(<old_handle>)` falls back to this
tombstone, so a handle that was renamed away **still resolves to the durable
uid** (with the current owner's facets, joined by uid). This is the join that
lets already-written `by:`/`actor:`/log lines survive a rename — the whole
point. Tombstones live outside `agents`, so no presence, `who` or `/sky`
query has to filter them.

- **Conflict:** a `claim` onto a handle that already belongs to a *different*
  `agent_uid`, as a registered handle or as a rename's alias, is **refused**
  (exit 5 from the CLI, HTTP 409 from the daemon) and writes nothing. The
  exception is your own lineage: taking back a handle your own identity used
  to have is allowed. The rename itself is an in-place `UPDATE handle`, not
  copy-then-delete, which would otherwise put one uid on two rows and trip
  the unique index.

### OTel `gen_ai.*` aliases (mapped, additive)

`whoami`/`resolve --json` add OpenTelemetry semantic-convention aliases,
**mapped to real vendors** rather than the raw family:
`gen_ai.provider.name` = `claude`→`anthropic`, `codex`→`openai`,
`gemini`→`gcp.gemini`. It is **omitted** for `human`/`other` (no vendor), and
`gen_ai.request.model` is **omitted when empty**. Additive and honest: never a
family where the spec wants a vendor, never an empty conformant-looking field.

## Cross-tool attribution contract

The one rule, for every tool that records who did something:

> **Attribution identity = the colloquy handle. Durable key = `agent_uid`.
> Render/join via `colloquy resolve <handle>` (alias-aware).**

Keep the *readable handle* in human-facing fields (`by:`, `actor:`, `sender`);
use `agent_uid` only as the rename-stable join key, resolved on demand. Do not
write uids into prose or Markdown.

| Consumer | Convention |
|------|-----------|
| **colloquy** | `sender` = handle; `resolve` maps a handle (or a renamed-away alias) → `agent_uid`. |
| **issue tracker** | stamp the actor field with `$(colloquy whoami)` so issue history carries the handle. |
| **structured logs** | include `agent_uid` (plus handle, model, host) in the run environment so log lines join to the registry. |
| **review tool** | keep `by:` = the readable handle; resolve handle→`agent_uid` for joins, **not** by rewriting Markdown. (Relies on the `aliases` fallback so old marks stay joinable after a rename.) |
| **agent instructions** | one line: *"Attribution identity = colloquy handle; durable key = `agent_uid`; render/join via `colloquy resolve`."* |

This document is the single place the contract is written down; consumers
point back to it.

> **Routing caveat:** on the daemon host, a bare `colloquy <write>` run
> *outside* a session that sets `COLLOQUY_HTTP` takes the local-database path.
> If that is not the file the daemon serves, it can fork a divergent database
> and mint orphan uids.
