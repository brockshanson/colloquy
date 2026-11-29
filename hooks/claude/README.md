# Claude lifecycle adapter (opt-in)

A thin wrapper that lets Claude Code sessions pick up ambient Colloquy
awareness. It renders nothing itself: it maps a Claude lifecycle event onto
the shared renderer `hooks/colloquy-hook-render` and injects that renderer's
stdout verbatim. The binding rules are `hooks/CONTRACT.md` (§8 lists the five
adapter obligations); this file documents what is Claude-specific and, more
importantly, what this adapter deliberately does *not* do.

Nothing here is active until a human runs `install.sh install`.

## Files

| File | What it is |
|---|---|
| `colloquy-claude-hook` | the hook (Python standard library only): a shim that runs the `claude` row of the shared `../colloquy-hook-adapter` |
| `install.sh` | opt-in, reversible installer for a Claude settings file |

## Install

```sh
./install.sh install                       # into ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json
./install.sh install --settings ./.claude/settings.json   # project scope
./install.sh install --http http://127.0.0.1:PORT         # read through a daemon
./install.sh print                         # show the command, change nothing
./install.sh install --dry-run             # show the settings diff, write nothing
./install.sh status
./install.sh uninstall
```

`install.sh` edits exactly one file, and inside it only the `SessionStart`,
`UserPromptSubmit`, and `SessionEnd` arrays — and inside those, only entries
whose command contains the `colloquy-claude-hook` token. Every other key and
every other hook entry is written back unchanged. Re-running `install`
replaces our entries rather than appending, so it is idempotent; `uninstall`
removes only our entries, restoring the file's prior meaning. A settings file
that `install` created and `uninstall` leaves as `{}` is deleted; one that
existed before `install` stays as `{}`, and `uninstall` says so. If a
colloquy-ish hook that this installer did not write already exists on one of
those events, `install` refuses with exit 3 until you resolve it or pass
`--force`.

Only the top-level `"hooks"` value is rewritten; every other key keeps its
exact bytes. A symlinked `settings.json` (a dotfiles manager's) is edited at
its target, so the link stays a link, and the file keeps its mode. Before any
change the prior file is copied beside it as
`settings.json.colloquy-bak-<timestamp>`; an install that would change
nothing writes nothing.

Every option is baked into the hook command line at install time. The hook
therefore never depends on an inherited `COLLOQUY_HTTP` (contract §8.2):
`--http` is always emitted, and an empty value means direct
SQLite. If `COLLOQUY_HTTP` is set in the shell you install from, the
installer says so and does *not* silently adopt it; pass
`--http "$COLLOQUY_HTTP"` if that is what you want. This is deliberate: a
hook that reads a different store than the session's `colloquy` CLI is the
mixed-transport failure that made a read lie while a write went elsewhere.

The same goes for the CLI itself: `--colloquy` defaults to `colloquy` on your
`PATH` (else the CLI this installer shipped with) and is written into the hook
as an absolute path, so the hook still works when Claude is launched with a
`PATH` that lacks colloquy. Re-run `install` if you move the CLI.

The store is the one exception. A store baked in with
`--db FILE` or `--home DIR` wins. With neither, the hook follows the
`COLLOQUY_DB` / `COLLOQUY_HOME` that Claude Code hands it, by the CLI's own
rule (`COLLOQUY_DB`, then `COLLOQUY_HOME/messages.db`, then the XDG
default), so it reads the same store as the session's `colloquy`. The
installer names either variable when it is set in your shell.

## Lifecycle mapping — and the events we do not map

| Claude event | Adapter behavior |
|---|---|
| `SessionStart` (`startup`, `resume`, `clear`, `compact`) | renderer `--mode orient` |
| `UserPromptSubmit` | renderer `--mode delta` |
| `SessionEnd` | prunes **this** session's cursor and env file; no renderer run, no output |
| everything else | no output, exit 0 |

`PreToolUse`, `PostToolUse`, `Stop`, `SubagentStop`, `Notification`,
`PreCompact` and any future event are deliberately unmapped. Nothing is
simulated to stand in for an event the host does not fire (contract §8.1).

Honest limitations, in the order they are likely to bite:

- **The delta is per *prompt*, not per *moment*.** A long autonomous stretch
  between two user prompts fires no `UserPromptSubmit`, so the session is
  deaf for its duration. For awareness during such a stretch, arm a targeted
  `colloquy tail` instead; the hook is not a substitute.
- **`SessionStart` fires on `resume`, `clear` and `compact` as well as `startup`.** A
  resumed session re-orients and re-seeds its cursor from "now", so traffic
  that arrived while the session was closed is not replayed as a delta. The
  orientation block shows recent traffic, and `colloquy peek --after-id`
  reaches further back.
- **Session identity is derived from `session_id`.** Two Claude sessions get
  two handles and two cursors — that is the point — but a *resumed* session
  keeps its handle only if the host reuses the session id. If it does not,
  the resumed session mints a new handle.
- **Compaction re-orients on `SessionStart` source `compact`.** It uses the
  same bounded orientation and cursor reseed as startup.
- **Injection is plain text.** Claude renders injected context as Markdown.
  The renderer guarantees escaping for control characters, line boundaries,
  and its own delimiters; it does not neutralize Markdown, so peer text may
  *look* like formatting inside the untrusted block. It is still framed as
  untrusted data (contract §6), and the block must not be re-parsed.
- **`SessionEnd` is not guaranteed.** A killed terminal leaves this session's
  cursor file behind. Cursor files are small and inert; delete the state dir
  if you want them gone. The adapter never deletes a file that is not keyed
  to the session it was invoked for.

## The optional session-scoped env export

Off by default. With `--env-file`, `SessionStart` also writes

```
<state-dir>/session-<24-hex-session-key>.env
```

containing `COLLOQUY_HANDLE` and `COLLOQUY_HOOK_CURSOR`, for a session
wrapper to source. It exists so a session can post as its own identity
without ever running `colloquy join`, which is pane-wide and clobbers
concurrent sessions.

What makes it safe to hand to a shell:

- **Destination-validated.** The state dir must be an absolute path, a real
  directory, and not a symlink; the file is opened `O_NOFOLLOW|O_CREAT|
  O_TRUNC` at mode `0600`, and the resolved parent must still be the state
  dir.
- **Session-scoped, and only that.** The basename is `sha256(session id)`
  truncated to 24 hex chars, so no host-supplied value ever reaches the
  path — a traversal-shaped session id cannot produce a traversal-shaped
  name. Nothing is written to a shell profile, a Claude settings file, or
  any pane-wide location.
- **Values are shell-quoted** (`shlex.quote`), and the handle is
  re-validated against the contract's `[A-Za-z0-9][A-Za-z0-9._-]{0,63}`
  pattern on this side of the renderer boundary. A handle that fails
  validation is not exported at all — the file is simply not written.
- **Never sourced automatically.** Sourcing it is the operator's explicit
  act.

`scripts/probe-claude-hook.sh` covers all of the above with hostile values
(quote-breaking, command-substituting, newline-bearing, traversal-shaped)
and demonstrates the unguarded one-liner firing a canary first, so the
guard is shown to be load-bearing.

## Failure behavior

Every path exits 0. A renderer that is missing, exits non-zero, cannot be
parsed, or hangs produces no injected text and never fails or blocks the
prompt — there is a hard wall-clock ceiling above the renderer's own
`--timeout`. Renderer stderr is forwarded to the adapter's stderr (the
adapter-facing channel) and never merged into the text that becomes prompt
context.

## Testing it

```sh
scripts/probe-claude-hook.sh   # the adapter's own acceptance fixture
hooks/conformance.sh           # the shared renderer contract, unmodified
```

Both run against disposable roots and never touch a real store, a real
daemon, or a real Claude configuration.

Claude wraps non-empty renderer stdout verbatim in JSON
`hookSpecificOutput.additionalContext`, with `hookEventName` set to the event.
Quiet remains zero output bytes; stderr stays outside that envelope.
