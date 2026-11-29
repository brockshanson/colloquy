# 0026. No repo-local store by default

**Status:** binding

## Context

The store path is chosen by one rule (ADR 0001): `COLLOQUY_DB`, then
`$COLLOQUY_HOME/messages.db`, then the XDG data directory. Each store mints a
`trust_domain` label, which `doctor` and `GET /health?trust=1` report, but
nothing compares it with what a caller expects, so a client pointed at the
wrong store or daemon gets no error.

A repo-local default (a `.colloquy/` directory found by walking up from the
working directory) would keep projects apart without configuration. Applied
to existing installs it would also silently split one user's history: notes
written before the change would stay in the XDG store while commands run
inside a repository would start reading and writing a new one.

## Decision

1. The store-path rule of ADR 0001 is unchanged. There is no repo-local
   default, for new or existing installs. A repo-scoped store is opt-in:
   set `COLLOQUY_HOME` or `COLLOQUY_DB` for that project, for example from a
   per-directory environment tool such as direnv.
2. The trust domain stays a reported label. A check that refuses to cross
   into an unexpected trust domain is not built. If one is added it must be
   opt-in, behave identically on direct and HTTP transports (ADR 0003), and
   use the shared exit-code vocabulary (ADR 0007); it would be recorded in a
   new decision when it lands.

## Consequences

Existing installs keep reading and writing the store they always have.
Isolating projects takes an explicit variable, and a user who forgets it
shares one store across projects. Until a trust-domain check exists, the
`doctor` trust-domain line is the only way to confirm which store a client
reaches.
