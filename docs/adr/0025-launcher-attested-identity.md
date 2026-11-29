# 0025. Identity stays convention-only; launchers pin, they do not attest

**Status:** binding

## Context

A launcher can fix which handle a process posts as: `colloquy mcp --handle
NAME` outranks `COLLOQUY_HANDLE` and forces that handle into every child it
runs, and no MCP tool argument selects an identity. Once a note is stored,
though, a reader cannot tell a note from a pinned launcher from one a script
wrote with the same handle. Over HTTP the daemon takes `sender` from the
request body after checking only its syntax.

`docs/agent-identity-design.md` rules attestation out on purpose: identity
is convention-only, with no tokens, signatures, revocation or DIDs. Any
provenance field would also become a permanent part of the wire (ADR 0004),
and over a loopback TCP port the daemon cannot know which process is
calling.

## Decision

1. Identity stays convention-only. `messages.sender` is the handle as
   declared, and `messages.agent_uid` is the durable identity resolved under
   ADR 0005. Nothing in a note claims to be attested.
2. Launchers pin the handle at the process boundary by setting
   `COLLOQUY_HANDLE` for what they run. They write no token or provenance
   marker into notes.
3. The daemon keeps accepting `sender` from the `/say` body.

## Consequences

A handle remains an assertion, as SECURITY.md says, and any process on the
account can post as any handle. No schema or wire change is needed.

One premise is weaker than it was: on a Unix socket (`COLLOQUY_SOCKET`) the
daemon could read the connecting process's uid from the kernel
(`SO_PEERCRED` on Linux, `getpeereid` on macOS). That would make an
attestation of *which account* posted checkable without tokens. It still
could not tell two processes of one account apart, so it would attest the
account, not the launcher. It is recorded as a possible future change, not a
commitment; adopting it would supersede this record and arrive as an
appended column under ADR 0004.
