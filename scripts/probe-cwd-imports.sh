#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"
render="$repo_root/hooks/colloquy-hook-render"

command -v python3 >/dev/null 2>&1 \
  || { echo "probe-cwd-imports: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-cwd-imports.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

canary="$tmp/cwd"
markers="$tmp/markers"
mkdir -p "$canary/colloquy" "$tmp/state"
printf 'open("%s", "a").write("json.py\\n")\n' "$markers" >"$canary/json.py"
printf 'open("%s", "a").write("colloquy/\\n")\n' "$markers" >"$canary/colloquy/__init__.py"
printf 'open("%s", "a").write("sqlite3.py\\n")\n' "$markers" >"$canary/sqlite3.py"

fired() { [[ -s "$markers" ]] && sort -u "$markers" | tr '\n' ' '; }

rm -f "$markers"
( cd "$canary" && python3 -c 'import json' ) >/dev/null 2>&1
if [[ -n "$(fired)" ]]; then
  ok "known-bad: a plain python3 -c from the canary cwd imports $(fired)"
else
  bad "the canary never fired for a plain python3 -c — the checks below would prove nothing"
fi

check() {
  local label=$1 snippet=$2
  rm -f "$markers"
  ( cd "$canary" && "$fixture" -- env COLLOQUY_HANDLE=cwd-probe \
      CLI="$cli" RENDER="$render" STATE="$tmp/state" \
      bash -c "$snippet" ) >"$tmp/out" 2>&1 </dev/null
  if [[ -n "$(fired)" ]]; then
    bad "$label: imported from the cwd: $(fired)"
  else
    ok "$label: nothing imported from the cwd"
  fi
}

check "say"            '"$CLI" say "#cwd" "probe"'
check "peek"           '"$CLI" peek "#cwd" -n 1'
check "whoami --json"  '"$CLI" whoami --json'
check "tail (2s)"      'perl -e "alarm 2; exec @ARGV" "$CLI" tail "#cwd"'
check "doctor"         '"$CLI" doctor'
check "doctor --agent" '"$CLI" doctor --agent'
check "mcp tools/call" '
printf "%s\n" \
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"p\",\"version\":\"0\"}}}" \
  "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}" \
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"peek\",\"arguments\":{\"room\":\"#cwd\"}}}" \
  | "$CLI" mcp --handle cwd-probe'
check "claude hook"    '
printf "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"cwd-c\",\"cwd\":\"%s\"}" "$PWD" \
  | python3 "${RENDER%/*}/claude/colloquy-claude-hook" --render "$RENDER" --colloquy "$CLI" \
      --home "$COLLOQUY_HOME" --http "" --state-dir "$STATE/claude"'
check "codex hook"     '
printf "{\"session_id\":\"cwd-x\",\"hook_event_name\":\"SessionStart\",\"cwd\":\"%s\",\"source\":\"startup\"}" "$PWD" \
  | "${RENDER%/*}/codex/colloquy-codex-hook" --colloquy "$CLI" --state-dir "$STATE/codex" \
      --home "$COLLOQUY_HOME" --http "" --render "$RENDER"'
check "agy hook"       '
printf "{\"conversationId\":\"cwd-a\",\"workspacePaths\":[\"%s\"],\"invocationNum\":0}" "$PWD" \
  | "${RENDER%/*}/agy/colloquy-agy-hook" --state-dir "$STATE/agy" --home "$COLLOQUY_HOME" \
      --http "" --prefix agy --colloquy "$CLI"'

if (( fails > 0 )); then
  printf 'probe-cwd-imports: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-cwd-imports: OK (%d checks; json.py, sqlite3.py and colloquy/ in the cwd are never imported)\n' "$checks"
