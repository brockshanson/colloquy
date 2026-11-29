# 0011. Every test fixture runs in one process, with every isolating variable set inline

**Status:** binding

## Context

Nearly every behavior Colloquy's gates check for — error handling, hook
rendering, install/uninstall, the daemon's HTTP surface — has to be
exercised against a real store and, for some cases, a real daemon, without
ever touching the operator's actual message database or the real
`colloquy` identity. "Set `COLLOQUY_HOME` to a temp directory" looks like
isolation and repeatedly was not: `COLLOQUY_HTTP`, when set (as it is on
any multi-host deployment), overrides `COLLOQUY_HOME` and routes
reads/writes straight to the real daemon; shell state set in one agent
tool call does not persist into the next, so `export COLLOQUY_HOME=...`
followed by a separate command silently runs that command against the real
environment; a `COLLOQUY_DB` left in the environment outranks a fixture's
`COLLOQUY_HOME`; and a login shell (`bash -lc '...'`) re-sources the user's
profile, which re-exports the live `COLLOQUY_HTTP` and routes an
"isolated" write at the real daemon. Each of these was found by test
traffic actually reaching a real database.

## Decision

1. Use `scripts/with-fixture.sh` for manual isolated CLI sessions. Its
   setup and command share the fixture variables in one invocation. Some
   gates construct and pass their own separate scratch roots and endpoints.
2. Inside a fixture, `COLLOQUY_FIXTURE_ROOT` (the fixture's own directory)
   and `COLLOQUY_FIXTURE_HTTP` (the one daemon URL the fixture vouches for;
   empty in direct mode) are exported alongside the isolating variables. A
   shared guard — `_cq_fixture_guard` in `bin/colloquy`, and its twin
   `_fixture_guard` in `lib/colloquy/cli.py` — fails closed (exit `2`) if
   the store, the config directory, or `COLLOQUY_HTTP` ever resolves
   outside that root, which is what catches a nested login shell silently
   re-exporting the live `COLLOQUY_HTTP` even though the sentinel
   variables themselves survive the re-source.
3. `with-fixture.sh` refuses to start a login-shell child at all (`bash`,
   `sh`, `zsh`, `dash`, `ksh` with `-l`, `--login`, or a short-flag cluster
   containing `l`) before running anything, as the first line of defense
   against the same re-sourcing failure mode.
4. A fixture strips the caller's ambient identity (`COLLOQUY_HANDLE`,
   `COLLOQUY_SESSION`) by default, so a fixture command resolves to an
   anonymous identity rather than silently attributing fixture traffic to
   whichever real agent's handle happened to be set in the environment.
   Giving a fixture a deliberate identity requires an explicit inner `env
   COLLOQUY_HANDLE=x` or `--keep-handle`.
5. The shared fixture daemon launcher owns the loopback endpoint and
   clears inherited daemon log and Unix-socket destinations. Its health
   check goes directly to that loopback endpoint, not through a proxy.
   `with-fixture.sh --daemon` uses that launcher with the same private
   database path its child receives. Fixtures that use `scripts/fixture-leash.py`
   tie the listener to their
   owner process. Other probes manage the subprocesses they start.
6. Consumers of `cq_require_loopback` report a skip when the host cannot
   bind loopback. `CQ_REQUIRE_LOOPBACK=1` makes that failure fatal, and
   `CQ_SIMULATE_NO_LOOPBACK=1` exercises the skip branch.

## Consequences

A probe written against `with-fixture.sh` cannot reach the live store by
accident the way a hand-rolled "export then run" sequence can — but it
also cannot be split across two separate shell invocations, which rules
out the most natural-looking way an agent or a human types a quick manual
test. `scripts/probe-fixture-handle.sh`, `scripts/probe-fixture-reap.sh`,
and the fixture-isolation sections of `scripts/regression-hostile.sh`
each demonstrate one of these failure modes
firing against the pre-fix script before asserting the fix is inert, which
is the project's general rule for any safety assertion (see ADR 0012).
Every script that sources `bin/colloquy` for helper-level probes also has
to enter a modern Bash itself first, since stock macOS Bash 3.2 would make
the product's own re-exec restart the sourcing script recursively inside a
command substitution. Changing what `with-fixture.sh` isolates, or adding
a new ambient variable the CLI reads, means updating both guard twins and
the probes that hold them to the known-bad case.
