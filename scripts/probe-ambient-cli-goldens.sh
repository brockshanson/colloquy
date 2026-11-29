#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$ROOT/scripts/lib-loopback.sh"
cq_require_loopback probe-ambient-cli-goldens
SUITE=ambient
KEEP=0

usage() {
  cat <<'EOF'
usage: scripts/probe-ambient-cli-goldens.sh [--suite ambient|at] [--root DIR] [--keep]

Print an exact normalized CLI transcript from isolated direct, full-HTTP, and
mixed (HTTP writes/direct reads) fixtures. --root points at the product tree
to execute; the probe itself always comes from the current checkout.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --suite) SUITE=${2:-}; shift 2 ;;
    --root) ROOT=${2:-}; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'probe-ambient-cli-goldens: unexpected argument: %s\n' "$1" >&2; exit 2 ;;
  esac
done
case "$SUITE" in ambient|at) ;; *) printf 'probe-ambient-cli-goldens: bad suite: %s\n' "$SUITE" >&2; exit 2 ;; esac

CLI="$ROOT/bin/colloquy"
DAEMON="$ROOT/bin/colloquyd"
[[ -x "$CLI" && -x "$DAEMON" ]] || {
  printf 'probe-ambient-cli-goldens: root lacks executable bin/colloquy{,d}: %s\n' "$ROOT" >&2
  exit 2
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-ambient-goldens.XXXXXX")
daemon_pid=''
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  if (( KEEP )); then
    printf 'probe-ambient-cli-goldens: kept fixture at %s\n' "$tmp" >&2
  else
    rm -rf "$tmp"
  fi
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

sql() {
  local sep='|'
  if [[ "${1:-}" == -separator ]]; then sep=$2; shift 2; fi
  python3 -c '
import sqlite3, sys
sep, db = sys.argv[1].encode(), sys.argv[2]
conn = sqlite3.connect(db, isolation_level=None)
conn.text_factory = bytes
out, rc = sys.stdout.buffer, 0
def cell(v):
    if v is None:
        return b""
    if isinstance(v, bytes):
        return v
    if isinstance(v, float):  # the CLI renders REAL as %!.15g, -0.0 as 0.0
        return b"0.0" if v == 0 else conn.execute("SELECT printf(?, ?)", ("%!.15g", v)).fetchone()[0]
    return str(v).encode()
def run(chunk):  # each statement in order; stops at the first error
    global rc
    stmt, parts = "", chunk.split(";")
    try:
        for piece in parts[:-1]:
            stmt += piece + ";"
            if sqlite3.complete_statement(stmt):
                for row in conn.execute(stmt):
                    out.write(sep.join(cell(v) for v in row) + b"\n")
                stmt = ""
        if (stmt + parts[-1]).strip():
            for row in conn.execute(stmt + parts[-1]):
                out.write(sep.join(cell(v) for v in row) + b"\n")
    except Exception as e:
        out.flush()
        print("Error: %s" % e, file=sys.stderr)
        rc = 1
if len(sys.argv) > 3:
    run(sys.argv[3])
else:
    buf = ""
    for line in sys.stdin.buffer.read().decode("utf-8", "surrogateescape").splitlines(True):
        buf += line
        if sqlite3.complete_statement(buf):
            run(buf)
            buf = ""
    run(buf)
out.flush()
sys.exit(rc)
' "$sep" "$@"
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

init_home() {
  local home=$1 config=$2
  mkdir -p "$home" "$config"
  env COLLOQUY_DB= COLLOQUY_HOME="$home" XDG_CONFIG_HOME="$config" \
    COLLOQUY_HANDLE=golden COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
    "$CLI" init >/dev/null
}

seed_db() {
  local db=$1 now=$2
  sql "$db" <<SQL
INSERT INTO agents
  (handle,mood,last_seen,joined_at,at,at_room,at_set_at,agent_uid,trust_domain)
VALUES
  ('alpha','ready',$((now - 30)),$((now - 900)),NULL,NULL,NULL,'ag_alpha','homelab'),
  ('golden',NULL,$((now - 20)),$((now - 900)),NULL,NULL,NULL,'ag_golden','homelab');
INSERT INTO messages (id,ts,room,sender,body,bloom,agent_uid)
VALUES (1,$((now - 10)),'#golden','alpha','seed',100,'ag_alpha');
SQL
}

normalize_hex() {
  python3 - "$1" "$port" <<'PY'
import re
import sys

data = open(sys.argv[1], "rb").read()
text = data.decode("utf-8", "surrogateescape")
port = sys.argv[2]
if port:
    text = text.replace(":" + port, ":PORT")
# Epoch seconds are fixture-relative and public age strings may cross a second
# while the pre-migration Bash body calls wall time. Their positions and
# delimiters remain pinned; only the volatile atom is normalized.
text = re.sub(r"(?<![0-9])[1-9][0-9]{9}(?![0-9])", "TS", text)
text = re.sub(r"(?<= · )-?[0-9]+[smhd](?=\n|$)", "AGE", text)
text = re.sub(r"-?[0-9]+[smhd] ago", "AGE ago", text)
sys.stdout.write(text.encode("utf-8", "surrogateescape").hex() or "-")
PY
}

transport=''
local_home=''
client_home=''
server_home=''
config_home=''
http_url=''
handle=golden
port=''

cli_run() {
  local home reads http
  case "$transport" in
    direct) home=$local_home; http=''; reads=0 ;;
    http)   home=$client_home; http=$http_url; reads=1 ;;
    mixed)  home=$local_home; http=$http_url; reads=0 ;;
    *) return 70 ;;
  esac
  env COLLOQUY_DB= COLLOQUY_HOME="$home" XDG_CONFIG_HOME="$config_home" \
    COLLOQUY_HANDLE="$handle" COLLOQUY_HTTP="$http" \
    COLLOQUY_HTTP_READS="$reads" RENDER_NOW="$fixture_now" TZ=UTC \
    NO_COLOR=1 "$CLI" "$@"
}

record() {
  local label=$1
  shift
  local out="$tmp/stdout" err="$tmp/stderr" rc
  set +e
  cli_run "$@" >"$out" 2>"$err"
  rc=$?
  set -e
  printf '[%s/%s]\nrc=%d\nstdout.hex=' "$transport" "$label" "$rc"
  normalize_hex "$out"
  printf '\nstderr.hex='
  normalize_hex "$err"
  printf '\n'
}

record_state() {
  local label=$1 db=$2 out="$tmp/state" err="$tmp/state.err" rc
  set +e
  sql "$db" \
    "SELECT handle || '|' || IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='golden';" \
    >"$out" 2>"$err"
  rc=$?
  set -e
  printf '[%s/%s]\nrc=%d\nstdout.hex=' "$transport" "$label" "$rc"
  normalize_hex "$out"
  printf '\nstderr.hex='
  normalize_hex "$err"
  printf '\n'
}

run_ambient() {
  handle=golden; record say say '#golden' 'hello ambient'
  handle=golden; record who-json who --json --all
  handle=golden; record sky-json sky --json --all
  handle=golden; record rooms-json rooms --json --all
  handle=unknown; record mood-unknown mood
  handle=golden; record mood-set mood 'focused'
  handle=golden; record mood-read mood
  handle=golden; record touch touch 1
  handle=golden; record touch-who touch --who 1
  handle=golden; record status-plain status --plain
}

run_at() {
  handle=unknown; record at-unset at
  handle=golden; record at-set at '#ambient'
  case "$transport" in direct) record_state at-state "$local_home/messages.db" ;; *) record_state at-state "$server_home/messages.db" ;; esac
  handle=golden; record at-read at
  handle=golden; record at-two-rooms at '#one' '#two'
  handle=golden; record at-two-after-dash at -- '#one' '#two'
  handle=golden; record at-double-leave at --leave --leave
  handle=golden; record at-leave at --leave
  handle=golden; record at-after-leave at
}

fixture_now=$(date +%s)
printf 'suite=%s\nnormalization=epoch:TS,age:AGE,ephemeral-port:PORT\n' "$SUITE"
for transport in direct http mixed; do
  base="$tmp/$transport"
  local_home="$base/local"
  server_home="$base/server"
  client_home="$base/client"
  config_home="$base/config"
  mkdir -p "$client_home"
  init_home "$local_home" "$config_home"
  init_home "$server_home" "$config_home"
  seed_db "$local_home/messages.db" "$fixture_now"
  seed_db "$server_home/messages.db" "$fixture_now"

  if [[ "$transport" != direct ]]; then
    port=$(free_port)
    [[ "$port" != 7777 ]] || { printf 'probe-ambient-cli-goldens: selected live port 7777\n' >&2; exit 1; }
    http_url="http://127.0.0.1:$port"
    env COLLOQUY_DB="$server_home/messages.db" COLLOQUY_HTTP_HOST=127.0.0.1 \
      COLLOQUY_HTTP_PORT="$port" "$DAEMON" >"$base/daemon.log" 2>&1 &
    daemon_pid=$!
    ready=0
    for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 20 ))"); do
      if curl -fsS --max-time 1 "$http_url/health" >/dev/null 2>&1; then ready=1; break; fi
      kill -0 "$daemon_pid" 2>/dev/null || break
      sleep 0.05
    done
    (( ready )) || { printf 'probe-ambient-cli-goldens: daemon failed for %s\n' "$transport" >&2; exit 1; }
  else
    port=''
    http_url=''
  fi

  if [[ "$SUITE" == ambient ]]; then run_ambient; else run_at; fi

  if [[ -n "$daemon_pid" ]]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
    daemon_pid=''
  fi
done
