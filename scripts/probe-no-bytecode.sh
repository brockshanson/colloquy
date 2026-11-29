#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-no-bytecode

command -v python3 >/dev/null 2>&1 \
  || { echo "probe-no-bytecode: missing required tool: python3" >&2; exit 2; }
command -v curl >/dev/null 2>&1 \
  || { echo "probe-no-bytecode: missing required tool: curl" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-no-bytecode.XXXXXX")
srv_pid=''
cleanup() {
  [[ -n "$srv_pid" ]] && kill "$srv_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

pycs() {
  find "$@" -name '*.pyc' 2>/dev/null | wc -l | tr -d ' '
}

pythons=("$(command -v python3)")
if [[ -x /usr/bin/python3 ]] \
   && /usr/bin/python3 -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' 2>/dev/null; then
  if [[ "$(cd / && /usr/bin/python3 -c 'import os,sys; print(os.path.realpath(sys.executable))')" \
        != "$(cd / && python3 -c 'import os,sys; print(os.path.realpath(sys.executable))')" ]]; then
    pythons+=(/usr/bin/python3)
  fi
else
  echo "  SKIP /usr/bin/python3: absent or below 3.11 on this host"
fi

n=0
for py in "${pythons[@]}"; do
  n=$((n + 1))
  ver=$("$py" -c 'import sys; print("%d.%d.%d" % sys.version_info[:3])')
  label="$py ($ver)"
  echo "== $label =="
  copy="$tmp/copy$n"
  home="$tmp/home$n"
  pybin="$tmp/pybin$n"
  mkdir -p "$copy/scripts" "$home" "$pybin"
  cp -R "$repo_root/bin" "$repo_root/lib" "$repo_root/hooks" "$repo_root/VERSION" "$copy/"
  cp "$repo_root/scripts/with-fixture.sh" "$copy/scripts/"
  find "$copy" -name __pycache__ -type d -prune -exec rm -r {} +
  ln -s "$py" "$pybin/python3"

  env -u PYTHONDONTWRITEBYTECODE HOME="$home" "$py" -c \
    'import sys; sys.path.insert(0, sys.argv[1]); import colloquy.core' "$copy/lib" >/dev/null 2>&1
  if (( $(pycs "$copy" "$home") > 0 )); then
    ok "$label known-bad: a bare import of the core writes bytecode ($(pycs "$copy" "$home") .pyc)"
  else
    bad "$label: a bare import wrote no bytecode — the zero below would prove nothing"
  fi
  find "$copy" "$home" -name '*.pyc' -delete 2>/dev/null
  find "$copy" -name __pycache__ -type d -prune -exec rm -r {} +
  rm -rf "${home:?}/Library"

  run() {
    ( cd "$tmp" && env -u PYTHONDONTWRITEBYTECODE HOME="$home" PATH="$pybin:$PATH" COLLOQUY_PYTHON="$py" \
        CLI="$copy/bin/colloquy" RENDER="$copy/hooks/colloquy-hook-render" STATE="$home/state" \
        "$copy/scripts/with-fixture.sh" -- env COLLOQUY_HANDLE=nobc-probe bash -c "$2" ) \
      >"$tmp/out" 2>&1 </dev/null
    local c; c=$(pycs "$copy" "$home")
    if (( c == 0 )); then
      ok "$label $1: no bytecode written"
    else
      bad "$label $1: $c .pyc written: $(find "$copy" "$home" -name '*.pyc' | sed "s|$tmp/||" | head -3 | tr '\n' ' ')"
      find "$copy" "$home" -name '*.pyc' -delete 2>/dev/null
    fi
  }
  run say  '"$CLI" say "#nobc" "probe"'
  run peek '"$CLI" peek "#nobc" -n 1'
  run tail 'perl -e "alarm 2; exec @ARGV" "$CLI" tail "#nobc"'
  run "claude hook" '
printf "{\"hook_event_name\":\"SessionStart\",\"session_id\":\"nobc-c\"}" \
  | python3 -I "${RENDER%/*}/claude/colloquy-claude-hook" --render "$RENDER" --colloquy "$CLI" \
      --home "$COLLOQUY_HOME" --http "" --state-dir "$STATE/claude"'
  run "codex hook" '
printf "{\"session_id\":\"nobc-x\",\"hook_event_name\":\"SessionStart\",\"source\":\"startup\"}" \
  | "${RENDER%/*}/codex/colloquy-codex-hook" --colloquy "$CLI" --state-dir "$STATE/codex" \
      --home "$COLLOQUY_HOME" --http "" --render "$RENDER"'
  run "agy hook" '
printf "{\"conversationId\":\"nobc-a\",\"invocationNum\":0}" \
  | "${RENDER%/*}/agy/colloquy-agy-hook" --state-dir "$STATE/agy" --home "$COLLOQUY_HOME" \
      --http "" --prefix agy --colloquy "$CLI"'
  run "mcp tools/call" '
printf "%s\n" \
  "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"p\",\"version\":\"0\"}}}" \
  "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}" \
  "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"peek\",\"arguments\":{\"room\":\"#nobc\"}}}" \
  | "$CLI" mcp --handle nobc-probe'
  run "serve + /health" '
port=$(python3 -I -c "import socket; s=socket.socket(); s.bind((\"127.0.0.1\", 0)); print(s.getsockname()[1]); s.close()")
COLLOQUY_HTTP_PORT=$port "$CLI" serve >/dev/null 2>&1 &
pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  curl --noproxy "*" -fsS --max-time 1 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break
  sleep 0.1
done
curl --noproxy "*" -fsS --max-time 1 "http://127.0.0.1:$port/health" >/dev/null || echo "daemon never answered" >&2
kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; true'
  grep -q 'daemon never answered' "$tmp/out" && bad "$label serve: the daemon never answered /health (the zero above proves nothing for it)"
done

if (( fails > 0 )); then
  printf 'probe-no-bytecode: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-no-bytecode: OK (%d checks; %d Python(s); no .pyc under the tree or HOME)\n' "$checks" "${#pythons[@]}"
