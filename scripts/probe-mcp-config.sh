#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"
command -v python3 >/dev/null 2>&1 \
  || { echo "probe-mcp-config: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-mcp-config.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

written() {
  find "$1" -mindepth 1 \( -type f -o -type l \) -print 2>/dev/null | sed "s|^$1/||"
}

echo "== known-bad: the no-write check catches a writer =="
mkdir -p "$tmp/kb/home"
HOME="$tmp/kb/home" sh -c 'mkdir -p "$HOME/Library/Application Support/Claude" && echo {} >"$HOME/Library/Application Support/Claude/claude_desktop_config.json"'
if [[ -n "$(written "$tmp/kb")" ]]; then
  ok "known-bad: a stand-in that writes claude_desktop_config.json is caught"
else
  bad "known-bad: the no-write check saw nothing from a writer"
fi

echo "== print-config =="
# Runs inside a fixture so COLLOQUY_DB/HOME point at a temp store; HOME and
# XDG_* are redirected again, inside it, to dirs the probe watches.
cat >"$tmp/run.sh" <<SH
#!/usr/bin/env bash
w="$tmp/watch"
mkdir -p "\$w/home" "\$w/state" "\$w/data" "\$w/cache"
HOME="\$w/home" XDG_STATE_HOME="\$w/state" XDG_DATA_HOME="\$w/data" XDG_CACHE_HOME="\$w/cache" \\
  "$cli" mcp --print-config --handle desk-config >"$tmp/stanza.json" 2>"$tmp/stanza.err"
echo \$? >"$tmp/stanza.rc"
HOME="\$w/home" COLLOQUY_HANDLE=desk-from-env "$cli" mcp --print-config >"$tmp/nohandle.out" 2>"$tmp/nohandle.err"
echo \$? >"$tmp/nohandle.rc"
python3 "$tmp/launch.py" "$tmp/stanza.json" >"$tmp/launch.out" 2>&1
echo \$? >"$tmp/launch.rc"
SH
chmod +x "$tmp/run.sh"

cat >"$tmp/launch.py" <<'PY'
"""Launch the stanza the way a chat app does: a bare environment holding
only the stanza's env and HOME. argv: stanza.json"""
import json, os, subprocess, sys
st = json.load(open(sys.argv[1]))["mcpServers"]["colloquy"]
# Fail closed: the bare launch drops the fixture sentinels, so it may run
# only if the stanza itself pins the fixture's store and names no daemon.
root = os.environ["COLLOQUY_FIXTURE_ROOT"]
if not st["env"].get("COLLOQUY_DB", "").startswith(root + "/") or st["env"].get("COLLOQUY_HTTP"):
    sys.exit("refusing to launch: stanza env does not pin the fixture store: %r" % st["env"])
env = dict(st["env"], HOME=os.environ["HOME"])
p = subprocess.Popen([st["command"]] + st["args"], env=env, stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
def call(i, method, params):
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": i, "method": method,
                               "params": params}) + "\n").encode())
    p.stdin.flush()
    return json.loads(p.stdout.readline())
init = call(1, "initialize", {"protocolVersion": "2025-06-18"})
who = call(2, "tools/call", {"name": "whoami", "arguments": {}})
p.stdin.close(); p.wait(timeout=10)
text = who["result"]["content"][0]["text"]
print(text)
sys.exit(0 if init["result"]["serverInfo"]["name"] == "colloquy"
         and not who["result"]["isError"] and text.startswith("posting as desk-config ")
         else 1)
PY

env -u COLLOQUY_HANDLE "$fixture" -- "$tmp/run.sh" 2>/dev/null

if [[ "$(cat "$tmp/stanza.rc")" == 0 ]] && python3 -c '
import json, sys
st = json.load(open(sys.argv[1]))["mcpServers"]["colloquy"]
assert st["args"] == ["mcp", "--handle", "desk-config"], st["args"]
assert st["command"].startswith("/"), st["command"]
assert all(d.startswith("/") for d in st["env"]["PATH"].split(":")), st["env"]
' "$tmp/stanza.json" 2>"$tmp/shape.err"; then
  ok "print-config exits 0 with one absolute stanza for the given handle"
else
  bad "print-config (rc=$(cat "$tmp/stanza.rc")): $(head -c 300 "$tmp/stanza.err" "$tmp/shape.err")"
fi

w=$(written "$tmp/watch")
if [[ -z "$w" ]]; then
  ok "print-config wrote nothing under HOME or any XDG directory"
else
  bad "print-config wrote: $w"
fi

cmd=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mcpServers"]["colloquy"]["command"])' "$tmp/stanza.json" 2>/dev/null)
spath=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["mcpServers"]["colloquy"]["env"]["PATH"])' "$tmp/stanza.json" 2>/dev/null)
major=$(env -i PATH="$spath" bash -c 'echo "${BASH_VERSINFO[0]}"' 2>/dev/null)
if [[ -x "$cmd" && -f "$cmd" ]] && env -i PATH="$spath" sh -c 'command -v jq && command -v python3' >/dev/null 2>&1 \
   && [[ "${major:-0}" -ge 4 ]]; then
  ok "stanza PATH resolves bash $major, jq and python3; command is an executable file"
else
  bad "stanza PATH '$spath' / command '$cmd': bash major ${major:-none}, or jq/python3 missing"
fi

if [[ "$(cat "$tmp/launch.rc")" == 0 ]]; then
  ok "launched as a chat app would (env -i + stanza env): $(head -1 "$tmp/launch.out")"
else
  bad "stanza launch: $(tail -3 "$tmp/launch.out")"
fi

if [[ "$(cat "$tmp/nohandle.rc")" == 2 && ! -s "$tmp/nohandle.out" ]] && grep -q -- '--handle' "$tmp/nohandle.err"; then
  ok "no --handle is a usage error (exit 2) even with COLLOQUY_HANDLE set; nothing printed"
else
  bad "no --handle (rc=$(cat "$tmp/nohandle.rc")): $(head -c 200 "$tmp/nohandle.out")"
fi

echo "== a PATH without jq =="
mkdir -p "$tmp/bin-nojq"
ln -s "$(command -v python3)" "$tmp/bin-nojq/python3"
for b in /opt/homebrew/bin/bash /usr/local/bin/bash "$(command -v bash)"; do
  [[ -x "$b" ]] && { ln -s "$b" "$tmp/bin-nojq/bash"; break; }
done
out=$(env -i HOME="$tmp/kb/home" PATH="$tmp/bin-nojq" PYTHONPATH="$repo_root/lib" \
      python3 -m colloquy.mcp --print-config --handle desk-config --colloquy "$cli" 2>"$tmp/nojq.err"); nrc=$?
if [[ $nrc -eq 1 && -z "$out" ]] && grep -q 'missing: jq' "$tmp/nojq.err"; then
  ok "a PATH without jq exits 1, prints nothing, and names jq"
else
  bad "PATH without jq (rc=$nrc): $(head -c 300 "$tmp/nojq.err")"
fi

if (( fails > 0 )); then
  printf 'probe-mcp-config: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-mcp-config: OK (%d checks; print, never write; verified PATH; launches bare)\n' "$checks"
