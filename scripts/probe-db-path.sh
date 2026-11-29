#!/usr/bin/env bash
set -euo pipefail

for _scan_tool in grep jq python3 curl; do
  command -v "$_scan_tool" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_scan_tool" >&2; exit 2; }
done

scan() {
  local rc=0
  grep "$@" || rc=$?
  if (( rc >= 2 )); then
    echo "${0##*/}: FATAL scan error (grep exit $rc): $*" >&2
    exit 1
  fi
  return "$rc"
}

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-db-path
cli="$repo_root/bin/colloquy"
daemon="$repo_root/bin/colloquyd"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-db-path.XXXXXX")
daemon_pid=''
checks=0

cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT

fail() { echo "probe-db-path: FAIL: $*" >&2; exit 1; }
checked() { checks=$((checks + 1)); }
assert_eq() {
  [[ "$2" == "$3" ]] || fail "$1: expected [$2], got [$3]"
  checked
}

fake_home="$tmp/fakehome"
xdg="$tmp/xdg"
config="$tmp/config"
mkdir -p "$fake_home" "$xdg" "$config"

env_base=(env -u COLLOQUY_DB -u COLLOQUY_HOME -u COLLOQUY_HTTP -u COLLOQUY_HTTP_READS
  -u COLLOQUY_HTTP_HOST -u COLLOQUY_HTTP_PORT -u TMUX
  HOME="$fake_home" XDG_DATA_HOME="$xdg" XDG_CONFIG_HOME="$config"
  COLLOQUY_HANDLE=dbpath-probe NO_COLOR=1)
run_env() { "${env_base[@]}" "$@"; }

# sql [-separator SEP] <db> [SQL] — stand-in for the sqlite3 CLI in its default
# list mode (columns joined by '|', NULL as '', one line per row, no header),
# backed by Python's stdlib sqlite3 so this probe needs no sqlite3 CLI.
# SQL comes from the argument or, when absent, stdin (`sql "$db" <<SQL`).
# Errors match the CLI: message on stderr and exit 1; an argument stops at
# the first error, stdin drops the failing statement group and carries on.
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

count_rows() {
  [[ -f "$1" ]] || { printf absent; return; }
  sql "$1" 'SELECT count(*) FROM messages;'
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

start_daemon() {
  local log="$1" port; shift
  port=$(free_port)
  ( exec "${env_base[@]}" "$@" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
    python3 "$daemon" ) >"$log" 2>&1 &
  daemon_pid=$!
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    curl -fsS --max-time 1 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && return 0
    kill -0 "$daemon_pid" 2>/dev/null || break
    sleep 0.1
  done
  cat "$log" >&2
  fail "fixture daemon did not become healthy ($*)"
}

stop_daemon() {
  kill "$daemon_pid" 2>/dev/null || true
  wait "$daemon_pid" 2>/dev/null || true
  daemon_pid=''
}

default_db="$xdg/colloquy/messages.db"

c1_home="$tmp/c1-home"
c1_db="$tmp/c1-explicit/nested/explicit.db"
run_env COLLOQUY_HOME="$c1_home" COLLOQUY_DB="$c1_db" \
  "$cli" say '#dbpath' 'explicit file wins' >/dev/null 2>&1 \
  || fail "say with COLLOQUY_DB + COLLOQUY_HOME exited nonzero"
assert_eq "CLI writes to COLLOQUY_DB (and creates its parent dir)" 1 "$(count_rows "$c1_db")"
assert_eq "CLI leaves \$COLLOQUY_HOME/messages.db untouched when COLLOQUY_DB is set" \
  absent "$(count_rows "$c1_home/messages.db")"
assert_eq "CLI leaves the XDG default untouched when COLLOQUY_DB is set" \
  absent "$(count_rows "$default_db")"

c1_body=$(run_env COLLOQUY_HOME="$c1_home" COLLOQUY_DB="$c1_db" \
  "$cli" peek '#dbpath' --json 2>/dev/null | jq -r '.data | if type=="array" then .[-1].body else .body end' 2>/dev/null || true)
assert_eq "CLI direct read follows COLLOQUY_DB" 'explicit file wins' "$c1_body"

c2_home="$tmp/c2-home"
run_env COLLOQUY_HOME="$c2_home" COLLOQUY_DB= \
  "$cli" say '#dbpath' 'empty DB var falls through' >/dev/null 2>&1 \
  || fail "say with empty COLLOQUY_DB exited nonzero"
assert_eq "empty COLLOQUY_DB falls through to COLLOQUY_HOME" 1 "$(count_rows "$c2_home/messages.db")"

py_resolve() {
  run_env "$@" PYTHONPATH="$repo_root/lib" python3 -c \
    'from colloquy import db; p, s = db.resolve_db_path(); print(p + "|" + s)'
}
agent_transport() {
  run_env "$@" "$cli" doctor --agent --json 2>/dev/null \
    | jq -r '.data.checks[] | select(.name=="transport") | .details | "\(.database)|\(.database_source)"'
}
check_source() {
  local label="$1" want_path="$2" want_src="$3"; shift 3
  assert_eq "python resolver ($label)" "$want_path|$want_src" "$(py_resolve "$@")"
  assert_eq "doctor --agent --json transport ($label)" "$want_path|$want_src" "$(agent_transport "$@")"
}
check_source db-wins "$tmp/x/a.db" COLLOQUY_DB COLLOQUY_DB="$tmp/x/a.db" COLLOQUY_HOME="$tmp/y"
check_source home "$tmp/y/messages.db" COLLOQUY_HOME COLLOQUY_HOME="$tmp/y"
check_source xdg "$default_db" XDG_DATA_HOME
check_source empty-db-and-home "$default_db" XDG_DATA_HOME COLLOQUY_DB= COLLOQUY_HOME=
check_source builtin-default "$fake_home/.local/share/colloquy/messages.db" default XDG_DATA_HOME=

plain=$(run_env COLLOQUY_DB="$tmp/plain/p.db" COLLOQUY_HOME="$tmp/y" \
  COLLOQUY_HTTP=http://127.0.0.1:1 COLLOQUY_HTTP_READS=0 "$cli" doctor 2>&1 || true)
if ! printf '%s\n' "$plain" | scan -Fq "db:           $tmp/plain/p.db — chosen by COLLOQUY_DB" \
   || ! printf '%s\n' "$plain" | scan -Fxq "                missing — the first write (say, join or init) creates it" \
   || [[ -e "$tmp/plain" ]]; then
  printf '%s\n' "$plain" >&2
  fail "plain doctor does not name COLLOQUY_DB as the deciding variable"
fi
checked

d4_home="$tmp/d4-home"
start_daemon "$tmp/d4.log" COLLOQUY_HOME="$d4_home"
stop_daemon
[[ -f "$d4_home/messages.db" ]] || fail "daemon with only COLLOQUY_HOME did not open \$COLLOQUY_HOME/messages.db"
checked
[[ ! -e "$default_db" ]] || fail "daemon with only COLLOQUY_HOME opened the XDG default instead"
checked
if scan -q 'WARNING' "$tmp/d4.log"; then
  cat "$tmp/d4.log" >&2; fail "daemon warned although no XDG-default DB exists"
fi
checked

d5_db="$tmp/d5/explicit.db"
start_daemon "$tmp/d5.log" COLLOQUY_DB="$d5_db" COLLOQUY_HOME="$tmp/d5-home"
stop_daemon
[[ -f "$d5_db" && ! -e "$tmp/d5-home/messages.db" ]] \
  || fail "daemon did not prefer COLLOQUY_DB over COLLOQUY_HOME"
checked

run_env "$cli" say '#dbpath' 'history at the default' >/dev/null 2>&1 \
  || fail "seeding the XDG default fixture failed"
assert_eq "XDG default fixture seeded" 1 "$(count_rows "$default_db")"
before=$(cksum <"$default_db")
d6_home="$tmp/d6-home"
start_daemon "$tmp/d6.log" COLLOQUY_HOME="$d6_home"
stop_daemon
warn_lines=$(scan -c 'WARNING' "$tmp/d6.log" || true)
assert_eq "daemon prints exactly one stranded-data warning" 1 "$warn_lines"
scan -Fq "$d6_home/messages.db" "$tmp/d6.log" && scan -Fq "$default_db" "$tmp/d6.log" \
  || { cat "$tmp/d6.log" >&2; fail "stranded-data warning does not name both paths"; }
checked
assert_eq "warning did not move the default DB" "$before" "$(cksum <"$default_db")"
assert_eq "warning did not copy data into the new DB" 0 "$(count_rows "$d6_home/messages.db")"

start_daemon "$tmp/d6b.log" COLLOQUY_HOME="$d6_home"
stop_daemon
if scan -q 'WARNING' "$tmp/d6b.log"; then
  cat "$tmp/d6b.log" >&2; fail "daemon warned although the resolved DB exists"
fi
checked

start_daemon "$tmp/d6d.log" COLLOQUY_DB="$tmp/d6d/fresh.db"
stop_daemon
if scan -q 'WARNING' "$tmp/d6d.log"; then
  cat "$tmp/d6d.log" >&2; fail "daemon warned for an explicit COLLOQUY_DB"
fi
checked

start_daemon "$tmp/d6c.log" COLLOQUY_HOME="$xdg/colloquy"
stop_daemon
if scan -q 'WARNING' "$tmp/d6c.log"; then
  cat "$tmp/d6c.log" >&2; fail "daemon warned although the resolved path is the default"
fi
checked

printf 'probe-db-path: OK (%d checks)\n' "$checks"
