# shellcheck shell=bash
# lib-fixture-daemon.sh — one ephemeral colloquyd for a probe's http cell.
# Sourced, not run.
#
# A surfaces.tsv row with an http transport is certified by its probe, so the
# probe must reach a daemon: this starts one on a free loopback port (never
# 7777, the live default) with its own database, posts a canary to it over
# HTTP, and lets the probe show the canary arriving through the surface under
# test and NOT through a direct read of an empty local store. A probe that
# passes the cell prints a line starting `surface-http-canary:`, the evidence
# scripts/probe-surface.sh requires of every hook-* http row.
#
#   fixture_daemon_start <dir> <cli> <daemon> [db-path]   sets FIXTURE_URL FIXTURE_PID FIXTURE_DB
#   fixture_daemon_say <handle> <room> <body>   posts over HTTP, never to a local store
#   fixture_daemon_rows <body>                  rows holding <body> in the daemon's store
#   fixture_daemon_stop [--no-wait]             signal the child; EXIT owners can leave reaping to the leash

FIXTURE_URL='' FIXTURE_PID='' FIXTURE_DB='' FIXTURE_DIR='' FIXTURE_CLI=''
# The daemon runs under fixture-leash.py, which execs it in
# place, so FIXTURE_PID is the daemon itself, and leaves a detached watcher
# that stops it if the probe dies without reaching fixture_daemon_stop
# (SIGKILL, a missed trap).
FIXTURE_LEASH="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/fixture-leash.py"

fixture_daemon_start() {
  FIXTURE_DIR=$1 FIXTURE_CLI=$2
  local daemon=$3 port _
  mkdir -p "$FIXTURE_DIR/sayer" "$FIXTURE_DIR/cfg"
  FIXTURE_DB=${4:-"$FIXTURE_DIR/server.db"}
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()') \
    || return 1
  [[ "$port" != 7777 ]] || { echo "fixture daemon: picked the live port 7777" >&2; return 1; }
  FIXTURE_URL="http://127.0.0.1:$port"
  env -u COLLOQUY_HTTP COLLOQUY_DB="$FIXTURE_DB" COLLOQUY_HTTP_HOST=127.0.0.1 \
    COLLOQUY_HTTP_PORT="$port" COLLOQUY_LOG_FILE= COLLOQUY_SOCKET= \
    python3 "$FIXTURE_LEASH" -- "$daemon" >"$FIXTURE_DIR/daemon.log" 2>&1 &
  FIXTURE_PID=$!
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 20 ))"); do
    python3 -c '
import http.client, sys
prefix = b"ok colloquyd/"
conn = http.client.HTTPConnection("127.0.0.1", int(sys.argv[1]), timeout=1)
conn.request("GET", "/health")
reply = conn.getresponse()
sys.exit(reply.status != 200 or reply.read(len(prefix)) != prefix)
' "$port" >/dev/null 2>&1 && return 0
    kill -0 "$FIXTURE_PID" 2>/dev/null || break
    sleep 0.05
  done
  echo "fixture daemon: not ready at $FIXTURE_URL" >&2
  cat "$FIXTURE_DIR/daemon.log" >&2 2>/dev/null
  return 1
}

fixture_daemon_say() {
  env -u COLLOQUY_HTTP_READS -u COLLOQUY_SESSION -u TMUX -u TMUX_PANE \
    COLLOQUY_DB= COLLOQUY_HOME="$FIXTURE_DIR/sayer" XDG_CONFIG_HOME="$FIXTURE_DIR/cfg" \
    COLLOQUY_HTTP="$FIXTURE_URL" COLLOQUY_HANDLE="$1" \
    "$FIXTURE_CLI" say "$2" "$3" >/dev/null 2>"$FIXTURE_DIR/say.err" \
    || { cat "$FIXTURE_DIR/say.err" >&2; return 1; }
}

fixture_daemon_rows() {
  python3 - "$FIXTURE_DB" "$1" <<'PY'
import sqlite3, sys
c = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
print(c.execute("SELECT count(*) FROM messages WHERE body LIKE ?",
                ("%" + sys.argv[2] + "%",)).fetchone()[0])
PY
}

fixture_daemon_stop() {
  [[ -n "$FIXTURE_PID" ]] || return 0
  kill "$FIXTURE_PID" 2>/dev/null || true
  [[ ${1:-} == --no-wait ]] || wait "$FIXTURE_PID" 2>/dev/null || true
  FIXTURE_PID=''
  return 0
}
