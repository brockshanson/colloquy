#!/usr/bin/env bash
# with-fixture.sh — the ONE documented entry point for isolated manual
# testing against colloquy.
#
# "Set COLLOQUY_HOME to a tempdir" LOOKS like isolation but is not: test
# traffic reaches a real database that way. Two root causes, and you must
# defeat BOTH:
#
#   (a) COLLOQUY_HTTP OVERRIDES COLLOQUY_HOME. If COLLOQUY_HTTP is set (a
#       multi-host deployment usually sets it), reads/writes route to the
#       REAL daemon and a temp COLLOQUY_HOME just sits there unused.
#   (b) SHELL STATE DOES NOT PERSIST BETWEEN AGENT Bash-TOOL CALLS. So the
#       natural-looking form —
#         call 1: export COLLOQUY_HOME=$(mktemp -d); unset COLLOQUY_HTTP
#         call 2: colloquy say '#test' 'fixture'
#       — silently runs call 2 with the REAL environment restored from the
#       user's shell profile. The isolation appears to be established and
#       is not.
#
# A THIRD trap, unrelated to (a)/(b) but easy to hit while trying to fix
# them: an INHERITED COLLOQUY_DB outranks a fixture COLLOQUY_HOME. The CLI
# and colloquyd share one rule: COLLOQUY_DB, then $COLLOQUY_HOME/messages.db,
# then the XDG default — so a COLLOQUY_DB left in your shell beats the temp
# COLLOQUY_HOME you set. This script always sets COLLOQUY_HOME and
# COLLOQUY_DB together, pointed at the SAME file.
#
# A FOURTH trap, syntactic: `helper VAR=x cmd` (a bare word `VAR=x` passed
# as an ARGUMENT to another program) does NOT set an environment variable —
# it is just a string, indistinguishable to the shell from any other
# argument. Assignment-prefix syntax (`VAR=x cmd`) only takes effect when
# VAR=x sits directly in front of the command actually being invoked by the
# CURRENT shell. If you need a wrapper program to inject an assignment into
# a command it then runs, that program must call env(1) or build the
# assignment into its own exec — bare argument-passing will not do it.
#
# This script defeats all four by doing setup AND running your command in
# ONE process, with every var set inline on the command that actually runs
# (never exported-then-relied-on across a call boundary), pointing DB access
# at COLLOQUY_DB explicitly (not just COLLOQUY_HOME), and defaulting
# COLLOQUY_HTTP to empty so accidental inheritance from your shell profile
# cannot route around the isolation.
#
# Usage:
#   scripts/with-fixture.sh -- <command...>            # direct SQLite, isolated
#   scripts/with-fixture.sh --daemon -- <command...>   # + isolated daemon, HTTP-routed
#   scripts/with-fixture.sh --keep -- <command...>     # don't rm the fixture dir after
#   scripts/with-fixture.sh --keep-handle -- <command...>  # pass the caller's COLLOQUY_HANDLE through
#
# Examples:
#   scripts/with-fixture.sh -- bin/colloquy say '#test' 'fixture message'
#   scripts/with-fixture.sh --daemon -- bin/colloquy say '#test' 'fixture message'
#   scripts/with-fixture.sh --keep --daemon -- bin/colloquy doctor
#   scripts/with-fixture.sh -- env COLLOQUY_HANDLE=probe bin/colloquy say '#test' 'as probe'
#
# A FIFTH trap: a nested LOGIN shell (`with-fixture.sh -- bash -lc '...'`)
# re-sources the user's profile, which re-exports the live COLLOQUY_HTTP, so
# an "isolated" write lands on the live daemon. Two defences, both
# fail-closed:
#   1. a login-shell child (bash/sh/zsh/dash/ksh with -l, --login, or a
#      short-flag cluster containing l, such as -lc) is refused up front;
#   2. the command runs with COLLOQUY_FIXTURE_ROOT (this fixture's dir) and
#      COLLOQUY_FIXTURE_HTTP (the only daemon URL it vouches for; empty in
#      direct mode) exported. A profile re-source does not unset them, and
#      bin/colloquy (and its Python adapter) refuse to run, exit 2, when the
#      store or config is outside the root or COLLOQUY_HTTP differs. To point
#      a fixture command at a different daemon on purpose, set both
#      COLLOQUY_HTTP and COLLOQUY_FIXTURE_HTTP to it. `doctor` also reads
#      COLLOQUY_FIXTURE_ROOT: in direct mode it skips its courtesy probe of
#      127.0.0.1:7777 ("not probed: fixture"), so a fixture never reaches the
#      live daemon that way either.
#
# A SIXTH trap: identity is ambient too. Passing the caller's
# COLLOQUY_HANDLE straight through would make a fixture post carry a REAL
# handle, and anything that leaked would be attributed to a real agent. The
# command runs with COLLOQUY_HANDLE and COLLOQUY_SESSION removed, so it
# resolves identity from the fixture alone (the per-pane handle file lives
# in the fixture's XDG_CONFIG_HOME; with nothing set it is anon-<key>). Give
# the fixture a handle on purpose with `-- env COLLOQUY_HANDLE=x cmd`, or
# pass --keep-handle to let the caller's handle and session through
# unchanged.
#
# The command runs with COLLOQUY_HOME, XDG_CONFIG_HOME, and COLLOQUY_DB all
# pointed inside a fresh mktemp directory. Without --daemon, COLLOQUY_HTTP is
# cleared so the CLI takes its direct-SQLite path. With --daemon, an
# ephemeral-port colloquyd is started against the SAME COLLOQUY_DB and
# COLLOQUY_HTTP is set to it, so HTTP-routed behavior can be tested without
# ever touching port 7777 or the real database. Never reaches the live
# daemon or database if used as documented; nothing here helps you if you
# still set COLLOQUY_HTTP by hand afterward or run a second Bash-tool call
# with variables from the first.

set -u

USE_DAEMON=0
KEEP=0
KEEP_HANDLE=0
CMD=()

while (( $# > 0 )); do
  case "$1" in
    --daemon) USE_DAEMON=1; shift ;;
    --keep)   KEEP=1; shift ;;
    --keep-handle) KEEP_HANDLE=1; shift ;;
    --help|-h)
      awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"
      exit 0 ;;
    --) shift; CMD=("$@"); break ;;
    *)
      echo "with-fixture: unexpected arg '$1' (flags must come before --)" >&2
      echo "usage: with-fixture.sh [--daemon] [--keep] [--keep-handle] -- <command...>" >&2
      exit 2 ;;
  esac
done

if [[ ${#CMD[@]} -eq 0 ]]; then
  echo "with-fixture: no command given after --" >&2
  echo "usage: with-fixture.sh [--daemon] [--keep] [--keep-handle] -- <command...>" >&2
  exit 2
fi

_wf_is_login_shell() {
  local i=0 a
  if [[ "${CMD[0]##*/}" == env ]]; then
    i=1
    while (( i < ${#CMD[@]} )) && [[ "${CMD[i]}" == *=* || "${CMD[i]}" == -* ]]; do
      i=$((i + 1))
    done
  fi
  (( i < ${#CMD[@]} )) || return 1
  case "${CMD[i]##*/}" in bash|sh|zsh|dash|ksh) ;; *) return 1 ;; esac
  for a in "${CMD[@]:i+1}"; do
    case "$a" in
      --login) return 0 ;;
      --) return 1 ;;
      --*) ;;
      -*l*) return 0 ;;
      -*) ;;
      *) return 1 ;;
    esac
  done
  return 1
}
if _wf_is_login_shell; then
  echo "with-fixture: refusing a login-shell child (${CMD[*]}): it re-sources your profile, which can re-export the live COLLOQUY_HTTP and send the 'isolated' command to the live daemon" >&2
  echo "  try: scripts/with-fixture.sh -- bash -c '...'   (no -l), or run the command directly" >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cq-fixture.XXXXXX")"
HOME_DIR="$TMP/home"
CONFIG_DIR="$TMP/config"
DB="$HOME_DIR/messages.db"
mkdir -p "$HOME_DIR" "$CONFIG_DIR"

cleanup() {
  declare -F fixture_daemon_stop >/dev/null && fixture_daemon_stop --no-wait
  if [[ "$KEEP" == "1" ]]; then
    echo "with-fixture: kept fixture at $TMP" >&2
  else
    rm -rf "$TMP"
  fi
}
trap cleanup EXIT

echo "with-fixture: isolated fixture at $TMP (db=$DB)" >&2

if [[ "$KEEP_HANDLE" == "1" ]]; then
  IDENTITY=(env)
else
  IDENTITY=(env -u COLLOQUY_HANDLE -u COLLOQUY_SESSION)
  if [[ -n "${COLLOQUY_HANDLE:-}" ]]; then
    echo "with-fixture: caller's COLLOQUY_HANDLE not passed through (use -- env COLLOQUY_HANDLE=x ..., or --keep-handle)" >&2
  fi
fi

rc=0
if [[ "$USE_DAEMON" == "1" ]]; then
  # shellcheck source=lib-fixture-daemon.sh
  . "$ROOT/scripts/lib-fixture-daemon.sh"
  if ! fixture_daemon_start "$TMP" "$ROOT/bin/colloquy" "$ROOT/bin/colloquyd" "$DB"; then
    echo "with-fixture: isolated daemon never came up — see $TMP/daemon.log" >&2
    exit 1
  fi
  echo "with-fixture: isolated daemon on ${FIXTURE_URL#http://} (pid $FIXTURE_PID)" >&2
  COLLOQUY_HOME="$HOME_DIR" XDG_CONFIG_HOME="$CONFIG_DIR" COLLOQUY_DB="$DB" \
    COLLOQUY_HTTP="$FIXTURE_URL" \
    COLLOQUY_FIXTURE_ROOT="$TMP" COLLOQUY_FIXTURE_HTTP="$FIXTURE_URL" \
    "${IDENTITY[@]}" "${CMD[@]}"
  rc=$?
else
  echo "with-fixture: direct-SQLite mode (COLLOQUY_HTTP cleared)" >&2
  COLLOQUY_HOME="$HOME_DIR" XDG_CONFIG_HOME="$CONFIG_DIR" COLLOQUY_DB="$DB" \
    COLLOQUY_HTTP='' \
    COLLOQUY_FIXTURE_ROOT="$TMP" COLLOQUY_FIXTURE_HTTP='' \
    "${IDENTITY[@]}" "${CMD[@]}"
  rc=$?
fi

exit "$rc"
