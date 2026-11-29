#!/usr/bin/env bash
set -uo pipefail

for _t in python3 jq perl; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_t" >&2; exit 2; }
done

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="${CQ_PROBE_CLI:-$repo_root/bin/colloquy}"
root=$(mktemp -d "${TMPDIR:-/tmp}/cqroomlb.XXXXXX")
trap 'rm -rf "$root"' EXIT
fails=0
cell() {
  printf '%-4s %s\n' "$1" "$2"
  [[ "$1" == FAIL ]] && fails=$((fails + 1))
  return 0
}

db="$root/store/messages.db"
base_env=(
  HOME="$root/home" XDG_DATA_HOME="$root/xdg" XDG_CONFIG_HOME="$root/config"
  XDG_STATE_HOME="$root/state" COLLOQUY_HOME= COLLOQUY_DB="$db"
  COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=lb-probe
  COLLOQUY_FIXTURE_ROOT= COLLOQUY_FIXTURE_HTTP= COLLOQUY_POLL=0.1
)
mkdir -p "$root/home" "$root/config"
cq() { env "${base_env[@]}" "$cli" "$@"; }
rows() {
  python3 -c '
import sqlite3, sys
try:
    print(sqlite3.connect(sys.argv[1]).execute("SELECT COUNT(*) FROM messages").fetchone()[0])
except sqlite3.Error:
    print(0)' "$db"
}

cq say '#lb' 'seed' >/dev/null 2>&1
seed=$(rows)
LF=$'\n' CR=$'\r'

expect_usage() {
  local label=$1; shift
  local before rc
  before=$(rows)
  perl -e 'alarm shift; exec @ARGV' 10 env "${base_env[@]}" "$cli" "$@" >"$root/out" 2>"$root/err" </dev/null; rc=$?
  if (( rc == 2 )) && grep -q 'cannot contain a line break' "$root/err" && [[ "$(rows)" == "$before" ]]; then
    cell PASS "$label: usage error (exit 2), nothing written"
  else
    cell FAIL "$label: exit $rc, $(head -1 "$root/err"); rows $before -> $(rows)"
  fi
}

expect_usage "say with a trailing LF" say "#lb$LF" 'should not post'
expect_usage "say with a trailing CR" say "#lb$CR" 'should not post'
expect_usage "say with an embedded LF" say "#l${LF}b" 'should not post'
expect_usage "peek with a trailing LF" peek "#lb$LF"
expect_usage "tail with a trailing LF" tail -n 1 "#lb$LF"
expect_usage "at with a trailing LF" at "#lb$LF"
expect_usage "prune --room with a trailing LF" prune --before 1d --room "#lb$LF"
if cq say '#lb' 'plain room still posts' >/dev/null 2>&1 && (( $(rows) == seed + 1 )); then
  cell PASS "a plain room still posts"
else
  cell FAIL "a plain room did not post"
fi

cat >"$root/mcp.py" <<'PY'
import json, subprocess, sys
cli, engine, room, tool = sys.argv[1:5]
p = subprocess.Popen([cli, "mcp", "--handle", "lb-probe", "--engine", engine],
                     stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.DEVNULL, text=True)
def call(i, method, params):
    p.stdin.write(json.dumps({"jsonrpc": "2.0", "id": i, "method": method,
                              "params": params}) + "\n")
    p.stdin.flush()
    return json.loads(p.stdout.readline())
call(1, "initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                       "clientInfo": {"name": "probe", "version": "0"}})
args = {"room": room, "body": "should not post"} if tool == "say" else {"room": room}
r = call(2, "tools/call", {"name": tool, "arguments": args})["result"]
p.stdin.close(); p.wait(timeout=10)
text = " ".join(c.get("text", "") for c in r.get("content", []))
print(json.dumps({"isError": r.get("isError", False), "text": text}))
PY
for engine in cli core; do
  for tool in say peek; do
    before=$(rows)
    out=$(env "${base_env[@]}" python3 "$root/mcp.py" "$cli" "$engine" "#lb$LF" "$tool" 2>&1)
    if [[ "$(jq -r .isError <<<"$out" 2>/dev/null)" == true ]] \
       && jq -r .text <<<"$out" | grep -q 'cannot contain a line break' \
       && [[ "$(rows)" == "$before" ]]; then
      cell PASS "MCP $engine engine: $tool with a trailing LF is refused, nothing written"
    else
      cell FAIL "MCP $engine engine: $tool with a trailing LF: $out; rows $before -> $(rows)"
    fi
  done
done

if (( fails )); then
  echo "probe-room-linebreak: FAIL ($fails)"
  exit 1
fi
echo "probe-room-linebreak: OK (say, peek, tail, at, prune --room; MCP cli and core engines)"
