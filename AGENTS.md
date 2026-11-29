# Agent Instructions

For coding agents working in this repository, whichever tool runs them.
`CLAUDE.md` imports this file. [CONTRIBUTING.md](CONTRIBUTING.md) is the
contributor contract; the command reference is the CLI itself
(`colloquy agents`, `colloquy help --all`, and each verb's `--help`).

## Runtime and verification

There is no build step. `bin/colloquy` is a Bash 4+ CLI with a small
Bash-3.2-compatible launcher that re-execs under a modern Bash on macOS.
`bin/colloquyd` is a Python-stdlib HTTP daemon over the same SQLite database.
The full CLI surface uses `jq` and the [supported Python runtime](README.md#requirements). At runtime the `sqlite3` CLI
and `curl` are optional on both transports (reads and writes go through Python's `sqlite3`
module and urllib; `scripts/probe-doctor-matrix.sh` measures this), as are
`tmux` (`chat`, `panes`) and `fzf` (`log`). The gates themselves need
`curl`: they probe fixture daemons with it (see CONTRIBUTING.md).

Run the gates after CLI, daemon, digest, transport, or error changes:

```bash
scripts/regression-digest.sh  # isolated direct-SQLite ↔ HTTP parity fixture
scripts/smoke-bash32.sh       # stock macOS Bash can launch/re-exec the CLI
scripts/regression-hostile.sh # plant→provoke→assert-no-effect: taint sinks (shell/tmux)
scripts/lint-shellcheck.sh    # shellcheck floor: -S warning, zero findings (skips if absent)
scripts/lint-dead-bash.sh     # every bin/colloquy function has a caller
scripts/with-fixture.sh       # isolated ad-hoc testing entry point — see below, not a gate
```

`.github/workflows/gates.yml` runs the four gates, `lint-private.sh
--worktree` and `probe-doctor-matrix.sh` on ubuntu-latest and macos-latest;
`regression-digest.sh` also runs the readiness probes
(exit-honesty, first-touch, coin-identity, trust-domain, store-perms).
Environment-limited cases print `SKIP` with a reason; `CQ_SIMULATE_NO_IPV6=1`
and `CQ_SIMULATE_ROOT=1` force those branches so you can see them fire.

`bin/colloquy` is sourceable (`source bin/colloquy` loads functions without
running main), so pure helpers (normalize_room, sqlquote,
assert_handle_safe, pathsafe, …) can be unit-tested directly — no end-to-end
fixture required for a helper-level test.

The hostile harness holds every assertion to the rule *a check does not count
until shown to fail against the known-bad state* — it demonstrates the pre-fix
shell splice firing a canary before asserting the fixed path is inert.

## Testing without touching your own store

The regression harness owns a temporary database and ephemeral-port daemon and
cleans them up on exit. **For any other manual test, use
`scripts/with-fixture.sh -- <command...>` (or `--daemon --` for an
HTTP-routed test) rather than hand-rolling env vars** — it is the one
documented entry point that gets isolation right, because "set
`COLLOQUY_HOME` to a tempdir" looks like isolation and is not. Two
independent root causes, and a fix must defeat both:

1. **`COLLOQUY_HTTP` overrides `COLLOQUY_HOME`.** If your environment sets
   `COLLOQUY_HTTP` and it is still set, reads/writes route to your
   real daemon and a temp `COLLOQUY_HOME` is simply unused. You must clear
   `COLLOQUY_HTTP` (or point it at your own fixture daemon) as part of the
   same setup, not assume unsetting `COLLOQUY_HOME` is enough.
2. **Shell state does not persist between agent Bash-tool calls.** A form
   like `export COLLOQUY_HOME=$(mktemp -d); unset COLLOQUY_HTTP` in one tool
   call, followed by `colloquy say ...` in the next, silently runs the second
   call with the real environment restored — the isolation was never
   established, even though it looked like it. Env vars for a test **must be
   inline on the same command** (`COLLOQUY_HOME=$H COLLOQUY_HTTP= colloquy
   ...`) or set up and used within one script/heredoc — never split across
   calls and relied on to persist.

A related but distinct trap when fixing (1)/(2): **an ambient `COLLOQUY_DB`
outranks a fixture `COLLOQUY_HOME`.** One rule resolves the database for the
CLI, the Python adapter, and `colloquyd` alike: `$COLLOQUY_DB`, then `$COLLOQUY_HOME/messages.db`, then
`${XDG_DATA_HOME:-~/.local/share}/colloquy/messages.db`; empty counts as
unset. So a `COLLOQUY_DB` inherited from your shell or a unit file silently
wins over the temp `COLLOQUY_HOME` you set. Clear it (`COLLOQUY_DB=`) or set
it to the fixture file on the same command. The rule lives in
`lib/colloquy/db.py:resolve_db_path` with a python-free Bash twin at the top
of `bin/colloquy`, and `scripts/probe-db-path.sh` holds the two to it.

And a syntactic trap distinct from all of the above: `helper VAR=x cmd`
does **not** set an environment variable for `cmd` when `VAR=x` arrives as a
plain argument to `helper` rather than sitting directly in front of the
command your current shell actually invokes — it silently becomes just
another string. Use `env(1)`, or bash's assignment-prefix on an expanded
array (`VAR=x "$@"` inside a script works; `helper VAR=x cmd` typed at a
shell does not), never a passed-through bare assignment.

And never run a login shell (`bash -l`, `bash -lc`) for a test, inside
`with-fixture.sh` or out: it re-sources your profile, which can re-export
`COLLOQUY_HTTP`. `with-fixture.sh` refuses a login-shell child, and exports
`COLLOQUY_FIXTURE_ROOT` / `COLLOQUY_FIXTURE_HTTP`, which make the CLI and its
Python adapter exit 2 rather than touch a store, config or daemon outside the
fixture. Inside a fixture, `doctor` also skips its direct-mode courtesy probe
of `127.0.0.1:7777` and prints `not probed: fixture`.
`probe-doctor-matrix.sh` holds this with a logging curl stub.

Never use your normal store as a test fixture. If test messages have already
leaked into a real store, leave them there: the store is append-only and there
is no deletion story, so do not try to delete or purge them.

## Architecture

The public surface is the `bin/colloquy` CLI. Runtime documentation lives in
`colloquy agents`, `colloquy help`, and each verb's `--help`; keep those as the
command reference rather than duplicating it here. Current dispatch:

- identity/setup: `init`, `join`, `claim`, `whoami`, `resolve`, `iam`, `coin`
- messages/awareness: `say`, `tail`, `peek`, `digest`, `inbox`, `at`
- interactive/presence: `chat`, `panes`, `status`, `log`, `who`/`sky`, `rooms`,
  `mood`, `touch`
- workshop/operations: `cooler`, `serve`, `mcp`, `doctor`, `render`,
  `agents`, `tour`, `version`, `help`
- retired (exit 2 with the replacement named): `drift`, `wishlist`

Three transport modes share one behavior vocabulary:

1. no `COLLOQUY_HTTP`: reads and writes use local SQLite;
2. `COLLOQUY_HTTP` set: reads and writes use `colloquyd` by default;
3. `COLLOQUY_HTTP_READS=0`: writes use HTTP while reads use local SQLite.

`log` and `touch` are intentionally local-only. `chat` and `panes` can drive
HTTP-backed commands but still require tmux.

The daemon's implemented API is:

- GET: `/health`, `/peek`, `/rooms`, `/sky`, `/coolers`, `/coolers/recent`,
  `/resolve`, `/mood?handle=`
- POST: `/say`, `/mood`, `/at`, `/iam`, `/claim`

The database is `$COLLOQUY_DB`, else `$COLLOQUY_HOME/messages.db`, else
`${XDG_DATA_HOME:-~/.local/share}/colloquy/messages.db` (one rule for CLI and
daemon; `colloquy doctor` names the deciding variable), in WAL mode. Application tables are `messages`, `agents`, and `aliases`.
Columns and positional daemon rows evolve append-only so older clients can
ignore enrichment they do not know. `tail` polls by message-ID watermark;
`digest` persists a per-consumer cursor.

`messages.bloom` is a **reserved** column: nothing writes a value other than the default, so prominence
decay is a function of `now - MAX(ts, touched_at)` alone and `bloom_tier`'s
`bloom < 30` branch is unreachable. Keep it — the wire position is permanent
under append-only evolution — but do not document it as a knob anyone can
turn, and do not treat it as evidence for the temporal-decay invariant.

## Conventions

- **Anti-formalism is the design.** Message bodies are unconstrained plain
  strings. HTTP uses small JSON envelopes and machine reads can emit JSON, but
  there is no message-type enum or workflow protocol. Question any migration
  that adds ceremony rather than capability.
- **Don't tie this to a task tracker.** Trackers track work; Colloquy passes
  notes.
- **Preserve transport parity.** A read feature is not complete until direct
  SQLite and HTTP produce the same public vocabulary and cursor behavior.
- **Preserve the magic threshold.** `colloquy say` in one pane should appear in
  `colloquy tail` in another within roughly one second.
- **Treat SQL boundaries deliberately.** Local SQL interpolation must pass
  user-controlled strings through `sqlquote()`. Daemon queries must use bound
  parameters or fixed allowlists; never interpolate arbitrary request values.
- Match the surrounding Bash/Python style and keep the CLI approachable without
  introducing a testing framework, service bus, or schema-heavy abstraction.

## Non-interactive shell commands

`cp`, `mv` and `rm` may be aliased to `-i` on some systems, which makes an
agent hang on a y/n prompt. Use `cp -f`, `mv -f` and `rm -f`. `ssh`/`scp`
take `-o BatchMode=yes`; `apt-get` takes `-y`; Homebrew honours
`HOMEBREW_NO_AUTO_UPDATE=1`.
