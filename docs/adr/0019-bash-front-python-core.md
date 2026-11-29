# 0019. Bash is the front door; Python is the one implementation behind it

**Status:** binding

## Context

colloquy ships as a Bash CLI (`bin/colloquy`) in front of Python
implementations of transport, queries, and rendering (`lib/colloquy/`),
plus a Python daemon (`bin/colloquyd`). That split only pays for itself if
each language is actually used where it fits — Bash for argument parsing,
help text, and dispatch, which is what a CLI's front door is made of;
Python for everything that has to behave identically across the
direct-SQLite and HTTP-daemon transports, which is awkward to duplicate
correctly in Bash. Getting the boundary wrong means either two
implementations of a verb's behavior (one per transport) or needless
Python startup cost on a pure dispatch path, and macOS still ships a Bash
old enough to not even parse the rest of the script.

## Decision

1. `bin/colloquy` re-execs itself under a modern Bash before any Bash 4+
   syntax is reached, because stock macOS Bash (3.2) cannot even *parse*
   the rest of the file — it would die in the parser before `help` or
   `doctor` could explain anything. Everything in that re-exec block itself
   stays Bash-3.2-parseable.
2. Every external dependency (`bash`, `jq`, `python3`, `sqlite3`, `curl`,
   `tmux`, `fzf`) is classified exactly once, in the single declarative
   table `CQ_DEP_INVENTORY`, as `hard` (load-bearing on every transport),
   `mode-conditional` (needed only on some transport — unused today, since
   reads and writes go through Python's `sqlite3` module and `urllib`), or
   `optional` (a feature degrades; nothing else breaks). Dispatch gating and
   every `doctor` report read this one table rather than each call site
   guarding itself; a reclassification is verified by hiding the
   dependency and checking which verbs still work
   (`scripts/probe-doctor-matrix.sh`), not by reading call sites.
3. Dispatch selects and checks a supported interpreter before running a
   Python-backed verb. `doctor` and `doctor --preflight` report the selected
   interpreter or the version found below the floor. Direct Python entry
   points check their running interpreter before importing the core.
4. The Bash CLI uses the selected interpreter with `-I` and passes the
   library path explicitly. Its bootstrap disables bytecode writing.
   Individual probes, utilities and other scripts have their own
   interpreter invocations.
5. Bash owns verb dispatch, argument parsing, `--help` text, and identity
   resolution. Each migrated verb crosses into the Python adapter
   (`lib/colloquy/cli.py`) exactly once per invocation; that adapter owns
   transport selection, queries, and rendering. There is exactly one
   implementation of each verb's behavior across every transport, not one
   per transport reimplemented on each side of the boundary.
6. Long-lived `tail` and `mcp` calls use `exec` at the launcher boundary.
   A caller that stops the PID it started must stop the actual worker.
   Otherwise a background poller can outlive its wrapper. Chat and panes
   keep their shell-owned readline and tmux orchestration.
7. Bash formats timestamps in-process when the interpreter supports
   `printf '%(…)T'`, avoiding a process per call. A format probe, instead
   of a version comparison, detects support. Older supported interpreters
   fall back to the host's BSD or GNU `date` syntax.

## Consequences

A verb's behavior only has to be fixed once, in the Python adapter, to fix
it for both the direct-SQLite and HTTP-daemon transports — the recurring
alternative bug class this prevents is a transport-specific reimplementation
quietly drifting from its twin. The cost is an extra process boundary: every
Python-backed invocation checks the interpreter version before starting
the core. Plain `whoami`, `version`, and `help` can run with Bash alone.
Held by `scripts/probe-doctor-matrix.sh` (dependency classification),
`scripts/smoke-bash32.sh` (the re-exec floor), and the transport-parity
gates in `scripts/regression-digest.sh`. A new verb that reads or writes
the store belongs behind this same one-call boundary; a verb that doesn't
need Python has no reason to cross it.
