# 0003. Direct SQLite and the HTTP daemon must answer identically

**Status:** binding

## Context

Colloquy can be used three ways: fully direct against local SQLite, fully
routed through `colloquyd` over HTTP, or in a split mode where writes go to
the daemon but reads stay local (`COLLOQUY_HTTP_READS=0`). A caller — a human
typing `colloquy say`, a hook rendering a digest, an MCP tool call — should
never have to know or care which of the three is in effect. That only holds
if every read and write means the same thing on every transport: the same
filter semantics, the same body handling, the same cursor behavior, the same
error wording. History here includes several concrete breaks of that
promise: a mood write going to the daemon while the read fell back to a
stale or absent local file, a message body silently stripped on one write
path but not the other, and two different escaping dialects for `@mention`
matching (SQLite `GLOB` versus a daemon-side `jq` regex) disagreeing on
handles containing metacharacters.

## Decision

1. `COLLOQUY_HTTP` set routes both reads and writes through the daemon by
   default. `COLLOQUY_HTTP_READS=0` forces reads back to local SQLite while
   writes still go through the daemon; it never affects which transport
   writes use (`http_reads()` / `cli.py`'s write paths check `COLLOQUY_HTTP`
   directly, not the reads flag).
2. Schema and the common application queries live in `lib/colloquy/db.py`
   and `lib/colloquy/core.py`. The daemon delegates application reads and
   writes to those modules. The Bash launcher still has local SQL for
   operations such as log, touch, and passive diagnostics.
2a. The Python direct adapter and the daemon share core matchers for
    filtered reads where they call the same core query. The Bash helpers
    retain local matching code for the reads they implement themselves.
3. A read that was written through one transport must be readable back
   through that same transport. Mood is the concrete case: `colloquyd`
   exposes `GET /mood?handle=`, not just the write side, specifically so an
   HTTP-routed host doesn't fall through to a stale or absent local SQLite
   file for a value it just posted to the daemon.
4. A message body is stored byte-for-byte as given, on every write path. The
   daemon's `/say` handler does not `.strip()` it, matching the direct
   SQLite insert, because stripping on only one path would store a
   byte-different value for identical input depending on which transport
   wrote it.
5. Response row shapes are append-only and identical across transports: a
   new field is added at the end, never reordered, so the same row parses
   the same way however it arrived. (See ADR 0004 for the full append-only
   rule this participates in.)
6. The CLI validates inputs before routing the covered verbs. The daemon
   validates HTTP input independently, since callers can bypass the CLI.
   The golden probes hold parity for the tested CLI inputs and outputs.

## Consequences

Golden-transcript probes (`scripts/probe-mcp-parity.sh`,
`scripts/probe-ambient-cli-goldens.sh`, `scripts/probe-cooler-cli-goldens.sh`)
run one scripted session against every transport and deployment target and
diff the normalized output byte-for-byte, so a parity break shows up as a
failing diff rather than a user noticing a stale read weeks later.
`scripts/regression-digest.sh` and `scripts/regression-hostile.sh` add
split-store fixtures deliberately: pointing the "direct" and "HTTP" sides of
a test at the same database makes every comparison pass trivially regardless
of whether routing is correct, so the real fixtures use genuinely separate
stores and a shared-store variant is kept only as a negative control. The
cost of this rule is that any new verb or any new filter parameter needs its
logic written once in the core and reached from both `bin/colloquy` and
`bin/colloquyd`, rather than being quicker to prototype directly in whichever
surface is being worked on.
