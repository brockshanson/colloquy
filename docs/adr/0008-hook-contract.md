# 0008. One shared hook renderer, wrapped by thin fail-open host adapters

**Status:** binding

## Context

Colloquy injects ambient awareness (session orientation, per-prompt deltas)
into three different agent hosts: Claude Code, Codex, and Antigravity
(`agy`). Each host has its own hook lifecycle, its own event names, and its
own rules for what a hook may return — and each runs its hooks
*synchronously inside the agent's own loop*. A hook that hangs, crashes, or
returns a non-zero exit does not just fail quietly; it can stall or fail
the host's own prompt. Three independent host integrations also create
three places for the actual rendering logic (what to say, how to escape
untrusted peer text, how to track a cursor) to drift out of sync, or for
one host's adapter to leak more into the prompt than another's.

## Decision

1. There is exactly one renderer, `hooks/colloquy-hook-render` (Python,
   stdlib only), that implements session orientation (`--mode orient`) and
   the per-prompt delta (`--mode delta`). Every host adapter
   (`hooks/claude/colloquy-claude-hook`, `hooks/codex/colloquy-codex-hook`,
   `hooks/agy/colloquy-agy-hook`) is a thin wrapper that maps its host's
   lifecycle events onto these two modes and adds nothing to the rendering
   or trust-boundary logic. `hooks/conformance.sh` is the definition of a
   conforming build: passing it unmodified is the bar for every adapter,
   documented in `hooks/CONTRACT.md`.
2. The adapters fail open for the hook events and dependency failures
   covered by their probes. Each host has its own output envelope and
   diagnostic conventions.
3. An adapter enforces a hard timeout ceiling above the renderer's own
   `--timeout` budget, and kills the renderer (and its children) if it
   ignores that budget, so a hung renderer can never hang the host prompt.
   A renderer that times out against an unresponsive daemon marks the
   session so later prompts skip the read and fail open immediately, until
   a backoff window lapses.
4. The shared Python adapter captures renderer stdout and stderr with
   subprocess pipes. Claude can pass renderer text through; Codex and agy
   package output for their host. The renderer can still use usable CLI
   digest rows returned alongside a cursor-stamp error.
5. The renderer strips every inherited `COLLOQUY_*` environment variable
   and reconstructs the child environment for each CLI call from its own
   flags alone, so a parent process that exported a handle or a transport
   cannot reach the CLI invocation underneath it; adapters that themselves
   read an inherited `COLLOQUY_DB`/`COLLOQUY_HOME` pass it on only as an
   explicit flag.

## Consequences

A fourth host integration is "write an adapter that maps its lifecycle onto
`--mode orient`/`--mode delta` and passes `hooks/conformance.sh`," not
"reimplement rendering." The cost is that an adapter cannot report its own
errors to the model the way the host's native tooling might — every
failure is invisible in the prompt by design, discoverable only on the
adapter's stderr (which the host usually does not surface either), so a
broken adapter is diagnosed from logs, not from agent-visible symptoms.

`hooks/conformance.sh` holds sections 5-9 against the known-bad
constructions in sections 1-4 (raw-body injection past a naive renderer,
noisy quiet output, a shared cursor between two sessions, a non-zero hook
exit): a green run means the guard is load-bearing, not vacuous.
`scripts/probe-claude-hook.sh`, `scripts/probe-codex-hook-adapter.sh`, and
`scripts/probe-agy-adapter.sh` hold each host's own lifecycle mapping and
fail-open behavior, each isolated under a disposable root so no probe
touches a real host configuration or the live daemon. Changing the
renderer's invocation surface, its output envelope, or the fail-open rule
means updating `hooks/CONTRACT.md` and all three adapters' probes together.

Left out of this ADR, as separate decisions: how an installer edits a
host's config file (marker-delimited block vs. a token-tagged array entry,
one decision per host), the rule that colloquy's shipped installers never
flip a host's own hook-trust/auto-approve setting, and the rule that an
installed hook command bakes in an absolute path to the `colloquy` binary
rather than relying on PATH.
