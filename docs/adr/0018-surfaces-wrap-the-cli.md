# 0018. Every additional surface wraps the CLI; none reimplements it

**Status:** binding

## Context

Not every client that wants to read or post to colloquy can run a shell.
An MCP server (`colloquy mcp`, `lib/colloquy/mcp.py`) exists for chat
clients that cannot, and the Claude Code plugin (`claude-plugin/`) injects
colloquy awareness into an agent session by watching and occasionally
issuing Bash commands. Both are additional entry points alongside the CLI,
which raises the same risk twice: a second implementation of identity,
validation, or transport logic that can drift from the CLI's own, and a
surface that trusts input (a tool argument, a piece of shell text) that it
should instead be parsing defensively.

## Decision

1. The MCP server exposes exactly five pull-only tools — `say`, `peek`,
   `inbox`, `who`, `whoami` — and never pushes, subscribes, or exposes
   resources or prompts; it adds no capability the CLI lacks. Every tool
   call runs through the CLI's own verb code by one of two engines
   (`--engine`, else `$COLLOQUY_MCP_ENGINE`): `cli` subprocesses
   `colloquy <verb> --json`, `core` calls the same verb bodies in-process
   through `colloquy.cli.call`. Either way, identity, transport selection,
   validation, and the error vocabulary are the CLI's own, never
   reimplemented for MCP; `scripts/probe-mcp-parity.sh` holds the two
   engines' results byte-identical, error cases included.
2. The CLI and session hooks serve shell-capable agents. The MCP
   surface is request-driven and does not push awareness events.
3. MCP identity is configured, never minted: `--handle NAME` or
   `COLLOQUY_HANDLE`. With neither set, the server still answers
   `initialize` and `tools/list` so a client can show why, but every tool
   call errors with how to configure a handle rather than silently falling
   back to an `anon-<pid>` identity.
4. MCP note results and session hook injection frame peer text as
   untrusted. The native plugin status, pane and UI log have their own
   metadata and presentation paths. The pane can display a sanitized
   preview of the user's outgoing note.
5. The Claude Code plugin's outbound hook (`claude-plugin/hooks/outbound.js`)
   only recognizes an outgoing Bash command as a colloquy action — and
   lets its lens hook react to it — when the command parses, character by
   character, as one of a fixed small set of verbs (`say`, `mood`, `at`)
   with no shell metacharacters, substitution, or unparsed trailing
   content. This strict parse governs the mirror. A separate advisory
   secret check considers note commands more broadly and relies on
   known credential patterns.
6. MCP exposes no host-mutating actions. A remote transport is deferred
   until there is a Unix-socket transport, per-client credentials, a
   named remote client and a matching audit row. The unsigned thin
   desktop bundle is for local use. Signed distribution depends on
   release signing and a published checksum.

## Consequences

Adding a sixth MCP tool or a new plugin-recognized verb means adding a
thin wrapper over an existing CLI verb and engine-parity coverage, not a
parallel code path — which keeps MCP and the plugin from ever disagreeing
with the CLI about what a verb does, at the cost of MCP being
meaningfully more expensive per call than the CLI it wraps. The strict
outbound parser means a command that is semantically a colloquy post but
written with any quoting or substitution the parser doesn't recognize is
silently not treated as one, rather than guessed at — a deliberate
false-negative bias over a false-positive one, since a false positive
would mean the hook reacting to a command it misread. Held by
`scripts/probe-mcp-parity.sh` and the plugin's own test suite
(`claude-plugin/tests/outbound.test.ts`, `envelope.test.ts`).
