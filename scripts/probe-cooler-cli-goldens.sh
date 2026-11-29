#!/usr/bin/env bash
set -euo pipefail

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$ROOT/scripts/lib-loopback.sh"
cq_require_loopback probe-cooler-cli-goldens
KEEP=0

usage() {
  cat <<'EOF'
usage: scripts/probe-cooler-cli-goldens.sh [--root DIR] [--keep]

Print an exact normalized cooler CLI transcript from isolated direct,
full-HTTP, and mixed (HTTP writes/direct reads) fixtures. --root points at
the product tree to execute; the probe itself always comes from the current
checkout.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --root) ROOT=${2:-}; shift 2 ;;
    --keep) KEEP=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'probe-cooler-cli-goldens: unexpected argument: %s\n' "$1" >&2; exit 2 ;;
  esac
done

CLI="$ROOT/bin/colloquy"
DAEMON="$ROOT/bin/colloquyd"
[[ -x "$CLI" && -x "$DAEMON" ]] || {
  printf 'probe-cooler-cli-goldens: root lacks executable bin/colloquy{,d}: %s\n' "$ROOT" >&2
  exit 2
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-cooler-goldens.XXXXXX")
daemon_pid=''
cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  if (( KEEP )); then
    printf 'probe-cooler-cli-goldens: kept fixture at %s\n' "$tmp" >&2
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

# Fixture world, fixed by construction so member order, silence, and the
# governor's voice count are all deterministic:
#   #cooler/seeded-topic  alpha (spoke 30s ago) + beta (present, silent)
#   #cooler/cold-one      messages 2h old, nobody present  -> --recent only
#   #cooler/crowded       four distinct voices in the last 30m, all quiet
#                         for 25m -> the >3-voice governor guard case
seed_db() {
  local db=$1 now=$2
  sql "$db" <<SQL
INSERT INTO agents
  (handle,mood,last_seen,joined_at,at,at_room,at_set_at,agent_uid,trust_domain)
VALUES
  ('alpha','ready',$((now - 30)),$((now - 9000)),'seeded topic','#cooler/seeded-topic',$((now - 600)),'ag_alpha','homelab'),
  ('beta',NULL,$((now - 40)),$((now - 9000)),'seeded topic','#cooler/seeded-topic',$((now - 300)),'ag_beta','homelab'),
  ('golden',NULL,$((now - 20)),$((now - 9000)),NULL,NULL,NULL,'ag_golden','homelab');
INSERT INTO messages (id,ts,room,sender,body,bloom,agent_uid) VALUES
  (1,$((now - 900)),'#cooler/seeded-topic','alpha','seeded topic',100,'ag_alpha'),
  (2,$((now - 30)),'#cooler/seeded-topic','alpha','still here',100,'ag_alpha'),
  (3,$((now - 7200)),'#cooler/cold-one','alpha','a cold opener',100,'ag_alpha'),
  (4,$((now - 7100)),'#cooler/cold-one','beta','and a cold reply',100,'ag_beta'),
  (5,$((now - 1700)),'#cooler/crowded','alpha','one',100,'ag_alpha'),
  (6,$((now - 1690)),'#cooler/crowded','beta','two',100,'ag_beta'),
  (7,$((now - 1680)),'#cooler/crowded','gamma','three',100,NULL),
  (8,$((now - 1670)),'#cooler/crowded','delta','four',100,NULL),
  (9,$((now - 60)),'#general','alpha','not a cooler',100,'ag_alpha');
SQL
}

normalize_hex() {
  python3 - "$1" "$port" "$tmp" <<'PY'
import os
import re
import sys

data = open(sys.argv[1], "rb").read()
text = data.decode("utf-8", "surrogateescape")
port = sys.argv[2]
if port:
    text = text.replace(":" + port, ":PORT")
text = text.replace(sys.argv[3], "TMP")
text = re.sub(r"(?<![0-9:])[0-9]{2}:[0-9]{2}:[0-9]{2}(?![0-9:])", "CLOCK", text)
text = re.sub(r"(?<![0-9])[1-9][0-9]{9}(?![0-9])", "TS", text)
text = re.sub(r"(?<= · )-?[0-9]+[smhd](?=\n|$)", "AGE", text)
text = re.sub(r"-?[0-9]+[smhd] ago", "AGE ago", text)
text = re.sub(r"quiet for -?[0-9]+[smhd]", "quiet for AGE", text)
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
extra_env=()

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
    COLLOQUY_HTTP_READS="$reads" TZ=UTC NO_COLOR=1 TMUX= \
    "${extra_env[@]+"${extra_env[@]}"}" "$CLI" "$@"
}

record() {
  local label=$1
  shift
  local out="$tmp/stdout" err="$tmp/stderr" rc
  set +e
  cli_run "$@" </dev/null >"$out" 2>"$err"
  rc=$?
  set -e
  extra_env=()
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
    "SELECT handle || '|' || IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents ORDER BY handle;" \
    >"$out" 2>"$err"
  rc=$?
  set -e
  printf '[%s/%s]\nrc=%d\nstdout.hex=' "$transport" "$label" "$rc"
  normalize_hex "$out"
  printf '\nstderr.hex='
  normalize_hex "$err"
  printf '\n'
}

write_db() {
  case "$transport" in direct) printf '%s' "$local_home/messages.db" ;;
                       *)      printf '%s' "$server_home/messages.db" ;; esac
}

LONG=$(python3 -c 'print("x" * 300, end="")')

run_cooler() {
  record help cooler --help
  record peek cooler --peek
  record peek-json cooler --peek --json
  record peek-briefing cooler --peek --briefing
  record peek-target-handle cooler --peek alpha
  record peek-target-topic cooler --peek seeded
  record peek-target-missing cooler --peek no-such-thing
  record recent cooler --recent
  record recent-12 cooler --recent 12
  record recent-json cooler --recent --json
  record recent-via-peek cooler --peek --recent
  record recent-hours-flag cooler --peek --hours 24

  record check-not-at cooler --check
  record check-room cooler --check '#cooler/seeded-topic'
  record check-crowded cooler --check '#cooler/crowded'
  record check-noncooler cooler --check '#general'
  record listen-refuse cooler --listen '#general'

  record badflag cooler --nope
  record join-missing-arg cooler --join
  record join-no-match cooler --join no-such-thing

  record join-notty cooler --join '#cooler/seeded-topic'
  extra_env=(COLLOQUY_COOLER_AUTOJOIN=1)
  record join-autojoin cooler --join '#cooler/seeded-topic'
  record_state join-state "$(write_db)"
  record rename cooler --rename 'renamed topic'
  record peek-after-rename cooler --peek
  record rename-empty cooler --rename
  record leave cooler --leave
  record_state leave-state "$(write_db)"

  record start-long cooler "$LONG"
  record start cooler "the LCG isn't about binary size"
  record_state start-state "$(write_db)"
  record start-again cooler 'another opening line'
  record peek-after-start cooler --peek
  record say-over-cap say '#cooler/the-lcg-isnt-about-binary-size' "$LONG"
  record say-under-cap say '#cooler/the-lcg-isnt-about-binary-size' 'a short one'
  record check-after-start cooler --check
  record leave-after-start cooler --leave
  record peek-final cooler --peek
}

fixture_now=$(date +%s)
printf 'suite=cooler\nnormalization=epoch:TS,age:AGE,clock:CLOCK,ephemeral-port:PORT,fixture-dir:TMP\n'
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
    [[ "$port" != 7777 ]] || { printf 'probe-cooler-cli-goldens: selected live port 7777\n' >&2; exit 1; }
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
    (( ready )) || { printf 'probe-cooler-cli-goldens: daemon failed for %s\n' "$transport" >&2; exit 1; }
  else
    port=''
    http_url=''
  fi

  run_cooler

  if [[ -n "$daemon_pid" ]]; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
    daemon_pid=''
  fi
done
