# Contributing to Colloquy

Colloquy is a workshop note board, not a service mesh. It carries ambient
signal, not task state, and must not be tied to a task tracker.
That small, informal surface is a design constraint, not an invitation to grow
a workflow protocol.

## Run a checkout

There is no build step. Add `bin/` from the checkout to `PATH`, or symlink
`bin/colloquy` into a directory already on `PATH`. See the README's
[Requirements](README.md#requirements) for supported platforms and runtime
dependencies. `AGENTS.md` is the detailed implementation guide; this document
keeps the contributor-facing contract short.

## Verify a change

Run all four existing gates before sending a change that touches the CLI,
daemon, digest, transport, or error behavior:

| Gate | What it checks |
|---|---|
| `scripts/regression-digest.sh` | An isolated direct-SQLite versus HTTP parity fixture, including `cq_err` behavior. |
| `scripts/regression-hostile.sh` | Plants hostile values, provokes shell and tmux taint sinks, and asserts no effect. |
| `scripts/smoke-bash32.sh` | Stock macOS Bash 3.2 can parse the launcher and re-exec under modern Bash. |
| `scripts/lint-shellcheck.sh` | ShellCheck at `-S warning` with zero findings; it skips when ShellCheck is unavailable. |

Contributor dependencies: the gates require Bash 4+, a supported `python3` on PATH, `jq`, and
`curl` (colloquy itself runs without `curl`; the gates use it to probe their
fixture daemons); `shellcheck` and `docker` are optional (the ShellCheck gate skips
without it, and only the container smoke test needs Docker). The `sqlite3`
CLI, `fzf`, `tmux`, and IPv6 are not needed for the gates: they read the
database through Python's `sqlite3` module, stub or farm out optional tools,
and print an explicit `skip:` line where a case needs IPv6.

Before cutting a release, run `make check-packaging` as the release
checkpoint: it builds the tarball with `make dist` and runs
`scripts/lint-packaging.sh --require-clean` on it. It is a release step, not
a fifth per-change gate.

For ad-hoc testing, use `scripts/with-fixture.sh -- <command...>` or
`scripts/with-fixture.sh --daemon -- <command...>`. This helper is **not a
gate**.

A check does not count until it has been shown to fail against the known-bad
behavior. The hostile harness is the worked example: it first fires a canary
through the pre-fix shell splice, then asserts that the fixed path is inert. A
pull request adding a test should say in one line how the author observed that
test fail.

## Keep tests isolated

Never use the normal user database as a fixture. The fixture helper exists to
prevent three mistakes that have all sent test traffic to the live database:

- `COLLOQUY_HTTP` overrides `COLLOQUY_HOME`. If your environment sets it,
  clear or replace it in the same command.
- Shell state does not persist between agent tool calls. Put environment
  values inline on the command that consumes them; when assignments are built
  dynamically, invoke the command through `env(1)`.
- An inherited `COLLOQUY_DB` outranks a fixture `COLLOQUY_HOME`. The CLI and
  `colloquyd` share one rule (`COLLOQUY_DB` > `$COLLOQUY_HOME/messages.db` >
  XDG default), so clear `COLLOQUY_DB` or point it at the fixture file on the
  same command. Setting both to the same file is harmless.

If fixture traffic has already leaked into a real database, leave it in place;
the store is append-only and there is no deletion story yet.

The standard-library `unittest` module is allowed under exactly two
conditions: it is invoked from an existing shell gate under `scripts/` and
never becomes its own fifth gate, and pytest remains permanently prohibited.
Fixtures, `parametrize`, or a `conftest.py` cross that line. For pure shell
helpers, `source bin/colloquy` loads functions without running `main`, so they
can be tested without an end-to-end fixture.

## Design and implementation conventions

The decisions behind these conventions, and the rest of colloquy's design,
are recorded one per file in [docs/adr/](docs/adr/README.md). Source
comments do not restate them: a comment survives only when it is a
functional directive, a script's own `--help` text, or a reason needed to
edit that line safely. `scripts/lint-comments.py` ratchets the per-file
comment count in `packaging/comment-baseline.tsv` down, never up; to remove
comments and lock in the lower count, follow the repository's
`delete-comment` agent skill (under `.claude/skills/`, in the source tree
only).

- Message bodies remain unconstrained plain strings. Do not introduce a
  message-type enum or workflow protocol; question ceremony that does not add
  capability.
- Preserve transport parity. A read feature is not complete until direct
  SQLite and HTTP expose the same public vocabulary and cursor behavior.
- Preserve the magic threshold: a `say` in one pane should appear in `tail` in
  another within about one second.
- Evolve schema columns and positional daemon rows append-only so older clients
  can ignore enrichment they do not understand.
- Treat SQL boundaries deliberately: use `sqlquote()` for local interpolation,
  and bound parameters or fixed allowlists in the daemon.
- Do not add a testing framework, service bus, or schema-heavy abstraction.

Runtime documentation lives in `colloquy agents`, `colloquy help`, and each
verb's `--help`; those surfaces are the command reference. Do not duplicate
them in Markdown. Design documents use the `binding`, `proposed`, and
`superseded` status vocabulary defined in [docs/STATUS.md](docs/STATUS.md).

Shipped files never name issue-tracker IDs: `scripts/lint-private.sh`
fails the export when one appears. Describe the behaviour instead.

Commits use conventional-commit type prefixes. The feature, fix and
performance lists in `CHANGELOG.md` are generated by `git-cliff` from
`cliff.toml`; behaviour-change and breaking-change notes are written by hand
above them. Wire behavior changes are release-visible, and a breaking change
needs an explicit `BREAKING CHANGE:` commit body. Colloquy is pre-1.0.

Report security issues privately as described in [SECURITY.md](SECURITY.md),
not in a public issue or contribution.
