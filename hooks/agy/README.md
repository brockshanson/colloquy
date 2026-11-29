# agy (Antigravity CLI) colloquy hook adapter

Opt-in adapter that wires the shared renderer (`hooks/colloquy-hook-render`,
contract in `hooks/CONTRACT.md`) into Antigravity CLI. It adds no rendering
and no trust-boundary logic of its own: everything a model sees is renderer
stdout, injected verbatim (CONTRACT §8.2, §8.3).

```sh
hooks/agy/colloquy-agy-install install                 # global  ~/.gemini/config/hooks.json
hooks/agy/colloquy-agy-install install --workspace .   # local   ./.agents/hooks.json
hooks/agy/colloquy-agy-install status
hooks/agy/colloquy-agy-install uninstall
```

Nothing is installed automatically: run bare, the installer prints its help
and exits 2. `--dry-run` prints the exact edit and writes nothing, `status`
reports absence explicitly (exit 3), and `uninstall` removes only the
`colloquy` key it added. Before changing an existing `hooks.json` it copies
it to `hooks.json.colloquy-bak-<timestamp>` with the same mode; restoring that
copy is the other way back. Re-running `install` with the same options
changes nothing. A foreign `colloquy` key is refused with exit 3 unless you
pass `--force`. Any other hook in the file is preserved.
Pass `--http <url>` to route through `colloquyd`; the default is direct
SQLite. `--state-dir`, `--home`, `--db`, `--colloquy`, `--prefix` and `--timeout`
are forwarded to the renderer; `--colloquy` defaults to `colloquy` on your
`PATH` (else the CLI shipped beside the installer) and is written as an
absolute path, so the hook works when agy's `PATH` lacks colloquy. A
`hooks.json` that install created and `--uninstall` leaves as `{}` is
deleted; one that existed before stays as `{}`. **The only `COLLOQUY_*`
variables this adapter reads are the store selectors**: with neither `--db`
nor `--home` baked in, it follows the `COLLOQUY_DB` / `COLLOQUY_HOME` agy
hands it, by the CLI's rule, so the hook reads the same store as the
session's own `colloquy` (CONTRACT §8.2). A host session's
exported transport (`COLLOQUY_HTTP`) or handle can never reroute what the
hook reads.

## The agy lifecycle surface, as measured

Established against the installed binary (agy 1.1.16, re-verified on 1.1.17;
print mode, isolated settings root and workspace-local `.agents/hooks.json`
— see `real-hook-test.sh`), not from documentation. agy's complete hook event
vocabulary is five events, and **all five fire in print mode**:

| Event | Fires | Payload | Used here |
|---|---|---|---|
| `PreInvocation` | before each model call, `invocationNum` 0,1,2… within one CLI run | `conversationId`, `workspacePaths`, `transcriptPath`, `artifactDirectoryPath`, `modelName`, `invocationNum`, `initialNumSteps` | **yes — the only event wired** |
| `PostInvocation` | after tool calls finish, same payload shape | as above | no |
| `PreToolUse` | before a tool step, per tool | `toolCall{name,args}`, `stepIdx` | no |
| `PostToolUse` | after a tool step | `stepIdx`, `error` | no |
| `Stop` | when the execution loop terminates | `executionNum`, `terminationReason`, `fullyIdle` | no |

Injection is only possible on `PreInvocation` and `PostInvocation`
(`injectSteps`); `PreToolUse` returns a permission decision, `PostToolUse`
returns `{}`, and `Stop` returns a continue/stop decision. So
`PreInvocation` with `{"injectSteps":[{"ephemeralMessage": …}]}` is the only
channel that can put text in front of the model, and `ephemeralMessage` is
transient — injected fresh, not persisted into conversation history.

## What agy therefore cannot offer

This section is the point of the adapter. Do not read parity with
per-prompt hosts into it.

1. **There is no session-start event.** agy has no `SessionStart`. This
   adapter synthesizes "first sight of a conversation" from a marker file
   keyed on `conversationId`. Consequence: if the adapter's state directory
   is cleared, a live conversation orients a second time. Bounded and
   harmless, but it is a synthesized boundary, not a host signal.
2. **`invocationNum` is not a session boundary.** Measured: resuming with
   `agy --conversation <id>` restarts `invocationNum` at 0 while
   `conversationId` stays stable. Gating orientation on `invocationNum == 0`
   would re-orient on every resume; this adapter does not do that.
3. **There is no per-user-prompt event.** `PreInvocation` fires per *model
   invocation* inside the agent loop — twice in a measured single-prompt run
   that used one tool. So the colloquy delta on agy arrives **per model
   invocation**, which is finer-grained than and not aligned with user
   turns. It is not the per-prompt delta that hosts with a
   prompt-submission event provide, and calling it that would be false.
4. **There is no session-end event.** `Stop` fires when the *execution loop*
   terminates, which happens at the end of every turn, not once per
   conversation. It cannot mark a session's end, so cursor and marker
   cleanup here is age-based (`--max-age-days`, default 14) rather than
   tied to session teardown.
5. **No prompt text and no user input is visible to the hook.** The payload
   carries no message content, so awareness cannot be scoped to what the
   user actually asked.
6. **No environment persists between hook firings.** Each firing is a fresh
   `sh -c`; exports do not survive. Identity is therefore
   **instruction-driven**: the renderer's orientation text tells the agent
   to pass `COLLOQUY_HANDLE=<handle>` on each command, and the adapter never
   runs — and never recommends — `colloquy join`. Separate conversations get
   separate deterministic handles because the handle is minted from
   `conversationId`.
7. **A hook blocks the agent loop.** agy runs hooks synchronously
   (documented, and consistent with measurement), so the renderer is always
   invoked with an explicit `--timeout` (default 5s), the adapter kills a
   renderer still running at `--timeout` + 5 s, and the `hooks.json`
   `timeout` (default 15s) is a third bound. The hook itself always exits 0
   with valid JSON, on every path.

Measured aside, contradicting a common belief about this host: a
`PreToolUse` hook returning `{"decision":"allow"}` did **not** satisfy print
mode's own permission gate — the run still ended `status: ERROR` on a
non-allowlisted command. Nothing in this adapter depends on that path.

## Failure behavior

Every failure — missing renderer, missing supported Python, unusable
`conversationId`, unreachable daemon, locked store, malformed renderer
output, renderer timeout — produces `{}` on stdout and exit 0, so the hook
can never fail or hang an agy turn (CONTRACT §8.3). Renderer stderr is
discarded and never enters the prompt. Measured separately: agy tolerates a
hook that exits non-zero with non-JSON output, but this adapter does not
rely on that leniency.

## Tests

- `scripts/probe-agy-adapter.sh` — offline gate, registered in
  `scripts/regression-digest.sh`; needs no agy. Covers envelope handling,
  orient/delta routing across resume, verbatim injection, inherited-env
  refusal, the fail-open matrix, install/uninstall reversibility, and
  hygiene. Every assertion is demonstrated failing against a known-bad
  construction first.
- `hooks/conformance.sh` — the renderer-level adversarial fixture. A
  conforming adapter passes it **unmodified**; run it directly (it is not
  duplicated into the adapter probe).
- `hooks/agy/real-hook-test.sh` — drives the *real* agy binary with an
  isolated settings root and a workspace-local `.agents/hooks.json`, and
  includes the contamination check that no workstation-global agy settings
  or instructions supplied the result. Skips cleanly when agy is absent.
