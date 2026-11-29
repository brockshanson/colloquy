#!/usr/bin/env bash
set -uo pipefail

for _t in python3 curl; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_t" >&2; exit 2; }
done

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-store-perms
cli="$repo_root/bin/colloquy"
daemon="$repo_root/bin/colloquyd"
root=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-store-perms.XXXXXX")
# Traversable by other uids, so the 2nd-uid cell is gated by the store's own
# modes and not by mktemp's 0700.
chmod 755 "$root"
daemon_pid=''
fails=0

cleanup() {
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null; wait "$daemon_pid" 2>/dev/null
  fi
  rm -rf "$root"
}
trap cleanup EXIT

mode() { # octal permission bits, BSD or GNU stat
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || echo missing
}
cell() {
  printf '%-4s %-8s %s\n' "$1" "$2" "$3"
  [[ "$1" == FAIL ]] && fails=$((fails + 1))
  return 0
}
expect_mode() {
  local got rel=${2#"$root"/}; got=$(mode "$2")
  if [[ "$got" == "$3" ]]; then cell PASS "$1" "$rel is $got"
  else cell FAIL "$1" "$rel is $got, want $3"; fi
}

base_env=(
  HOME="$root/fakehome" XDG_DATA_HOME="$root/xdg" XDG_CONFIG_HOME="$root/config"
  XDG_STATE_HOME="$root/state" COLLOQUY_DB= COLLOQUY_HTTP_READS=
  COLLOQUY_HANDLE=probe-perms
)
mkdir -p "$root/fakehome" "$root/config"
run022() { env "${base_env[@]}" COLLOQUY_HTTP= bash -c 'umask 022; exec "$@"' _ "$@"; }
cq() {
  local store=$1 http=$2; shift 2
  env "${base_env[@]}" COLLOQUY_HOME="$store" COLLOQUY_HTTP="$http" \
    bash -c 'umask 022; exec "$@"' _ "$cli" "$@"
}

# Holds a read transaction open from a plain umask-022 process and reports
# the sidecar modes SQLite gives it. Python stdlib only, no colloquy code.
sidecars_from_other_process() {
  bash -c 'umask 022; exec python3 - "$1"' _ "$1" <<'PY'
import os, sqlite3, sys
p = sys.argv[1]
c = sqlite3.connect(p, isolation_level=None)
c.execute("BEGIN"); c.execute("SELECT count(*) FROM messages").fetchone()
for s in ("-wal", "-shm"):
    try: print(s, oct(os.stat(p + s).st_mode & 0o777)[2:])
    except FileNotFoundError: print(s, "missing")
c.execute("COMMIT"); c.close()
PY
}

mkdir -p "$root/direct"            # parent exists 0755; the store dir does not
d_store="$root/direct/store"
if cq "$d_store" '' say '#probe' 'direct' >/dev/null 2>"$root/direct.err"; then
  expect_mode direct "$d_store" 700
  expect_mode direct "$d_store/messages.db" 600
  while read -r s m; do
    if [[ "$m" == 600 ]]; then cell PASS sidecar "messages.db$s is $m"
    else cell FAIL sidecar "messages.db$s is $m, want 600"; fi
  done < <(sidecars_from_other_process "$d_store/messages.db")
else
  cell FAIL direct "say failed: $(head -c 300 "$root/direct.err")"
fi

mkdir -p "$root/daemon"
q_store="$root/daemon/store"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
env "${base_env[@]}" COLLOQUY_HOME="$q_store" COLLOQUY_HTTP= \
  COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
  bash -c 'umask 022; exec python3 "$1"' _ "$daemon" >"$root/daemon.log" 2>&1 &
daemon_pid=$!
up=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  curl -fsS "http://127.0.0.1:$port/health" >/dev/null 2>&1 && { up=1; break; }
  sleep 0.1
done
if [[ "$up" == 1 ]] && cq "$q_store" "http://127.0.0.1:$port" say '#probe' 'daemon' >/dev/null 2>"$root/daemon.err"; then
  expect_mode daemon "$q_store" 700
  expect_mode daemon "$q_store/messages.db" 600
  expect_mode daemon "$q_store/messages.db-wal" 600
  expect_mode daemon "$q_store/messages.db-shm" 600
else
  cell FAIL daemon "daemon up=$up; $(head -c 300 "$root/daemon.err" "$root/daemon.log" 2>/dev/null)"
fi

l_store="$root/legacy/store"
mkdir -p "$l_store"; chmod 755 "$l_store"
bash -c 'umask 022; exec python3 -c "import sqlite3,sys; sqlite3.connect(sys.argv[1]).close()" "$1"' _ "$l_store/messages.db"
if cq "$l_store" '' say '#probe' 'legacy-row' >/dev/null 2>"$root/legacy.err" \
   && cq "$l_store" '' peek '#probe' 2>/dev/null | grep -q 'legacy-row'; then
  cell PASS legacy "say+peek work on a pre-existing 0644 store"
else
  cell FAIL legacy "say/peek failed: $(head -c 300 "$root/legacy.err")"
fi
expect_mode legacy "$l_store" 755
expect_mode legacy "$l_store/messages.db" 644

render="$repo_root/hooks/colloquy-hook-render"
cq "$d_store" '' inbox --cursor "$root/cur-inbox/leaf/cursor" >/dev/null 2>&1
expect_mode cursor "$root/cur-inbox/leaf" 700
expect_mode cursor "$root/cur-inbox/leaf/cursor" 600
mkdir -p "$root/cur-digest"
cq "$d_store" '' digest --cursor "$root/cur-digest/cursor" >/dev/null 2>&1
expect_mode cursor "$root/cur-digest/cursor" 600
run022 python3 "$render" --mode orient --session perms-s1 --state-dir "$root/st-render" \
  --colloquy "$cli" --home "$d_store" --http '' >/dev/null 2>&1
expect_mode render "$root/st-render" 700
for f in "$root"/st-render/*; do [[ -f "$f" ]] && expect_mode render "$f" 600; done
printf '{"hook_event_name":"SessionStart","session_id":"perms-c1","cwd":"/x","transcript_path":""}' \
  | run022 python3 "$repo_root/hooks/claude/colloquy-claude-hook" --render "$render" \
      --colloquy "$cli" --home "$d_store" --http '' --state-dir "$root/st-claude" >/dev/null 2>&1
expect_mode claude "$root/st-claude" 700
for f in "$root"/st-claude/*; do [[ -f "$f" ]] && expect_mode claude "$f" 600; done
printf '{"conversationId":"perms-a1","workspacePaths":["/x"],"transcriptPath":"","invocationNum":0,"initialNumSteps":1}' \
  | run022 "$repo_root/hooks/agy/colloquy-agy-hook" --state-dir "$root/st-agy" --home "$d_store" \
      --http '' --prefix agy --colloquy "$cli" >/dev/null 2>&1
expect_mode agy "$root/st-agy" 700
for f in "$root"/st-agy/*; do [[ -f "$f" ]] && expect_mode agy "$f" 600; done
# The MCP server's inbox cursor is tested separately here, since no other
# cell in this probe exercises it and a 0755 state directory would pass
# every other check. Driven through its default state dir
# ($XDG_STATE_HOME/colloquy/mcp), as a chat app launches it, with one
# initialize and one inbox tool call.
run022 env COLLOQUY_HOME="$d_store" python3 -c '
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1], "mcp", "--handle", "probe-perms"],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, text=True)
for m in ({"jsonrpc": "2.0", "id": 1, "method": "initialize",
           "params": {"protocolVersion": "2025-06-18", "capabilities": {},
                      "clientInfo": {"name": "probe-store-perms", "version": "0"}}},
          {"jsonrpc": "2.0", "method": "notifications/initialized"},
          {"jsonrpc": "2.0", "id": 2, "method": "tools/call",
           "params": {"name": "inbox", "arguments": {}}}):
    p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
    if "id" in m:
        p.stdout.readline()
p.stdin.close(); p.wait(timeout=20)' "$cli" >/dev/null 2>&1
expect_mode mcp "$root/state/colloquy/mcp" 700
expect_mode mcp "$root/state/colloquy/mcp/inbox-probe-perms" 600
nstate=$(find "$root"/st-render "$root"/st-claude "$root"/st-agy -type f 2>/dev/null | wc -l | tr -d ' ')
if (( nstate >= 3 )); then cell PASS state "$nstate hook state files were written and checked"
else cell FAIL state "only $nstate hook state files were written; the cells above checked too little"; fi
mkdir -p "$root/cur-legacy"; printf '1\n' >"$root/cur-legacy/cursor"; chmod 644 "$root/cur-legacy/cursor"
cq "$d_store" '' inbox --cursor "$root/cur-legacy/cursor" >/dev/null 2>&1
expect_mode cursor-legacy "$root/cur-legacy/cursor" 644

target="$d_store/messages.db"
if sudo -n -u nobody /usr/bin/true 2>/dev/null; then
  if [[ -e "$target" ]] && err=$(sudo -n -u nobody /bin/cat "$target" 2>&1 >/dev/null); then
    cell FAIL 2nd-uid "uid nobody read $target"
  else
    cell PASS 2nd-uid "uid nobody refused: ${err:-no store}"
  fi
else
  cell SKIP 2nd-uid "no passwordless sudo; run by hand: sudo -u nobody cat <fresh store>/messages.db  (expect: Permission denied)"
fi

echo "probe-store-perms: $fails failing cell(s)"
(( fails == 0 ))
