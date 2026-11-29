#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
want=${CQ_SKEW_VERSION:-$(cat "$repo_root/VERSION")}

fails=0
pass() { printf '  PASS %-7s %s\n' "$1" "$2"; }
fail() { printf '  FAIL %-7s %s\n' "$1" "$2"; fails=$((fails + 1)); }
skip() { printf '  SKIP %-7s %s\n' "$1" "$2"; }

check_cli() {
  local cv
  if ! command -v colloquy >/dev/null 2>&1; then
    skip cli "no colloquy on PATH"; return
  fi
  cv=$(colloquy version 2>/dev/null | awk '{print $NF; exit}')
  if [[ "$cv" == "$want" ]]; then pass cli "$(command -v colloquy) is $cv"
  else fail cli "$(command -v colloquy) is ${cv:-unreported}, this checkout is $want: make install"; fi
}

check_daemon() {
  local base body dv
  base=${COLLOQUY_HTTP:-http://127.0.0.1:7777}
  base=${base%/}
  if ! body=$(python3 -I -c '
import sys, urllib.request
o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
print(o.open(sys.argv[1] + "/health", timeout=3).read().decode("utf-8", "replace"))' "$base" 2>/dev/null); then
    skip daemon "nothing answered $base/health"; return
  fi
  case "$body" in
    *colloquyd/*) dv=${body#*colloquyd/}; dv=${dv%%[[:space:]]*} ;;
    *) dv='' ;;
  esac
  if [[ "$dv" == "$want" ]]; then pass daemon "$base is colloquyd $dv"
  else fail daemon "$base is colloquyd ${dv:-unreported}, this checkout is $want: restart colloquyd"; fi
}

check_plugin() {
  local rows rc name ver
  if ! command -v claude >/dev/null 2>&1; then
    skip plugin "no claude on PATH, so no Claude Code plugin to compare"; return
  fi
  local cfg="${CLAUDE_CONFIG_DIR:-${HOME:-}/.claude}"
  if [[ ! -d "$cfg" ]]; then
    skip plugin "no Claude Code config at $cfg, so no plugin installed (claude not run)"; return
  fi
  rows=$(claude plugin list --json 2>/dev/null | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
except ValueError:
    sys.exit(3)
rows = d if isinstance(d, list) else d.get("plugins", [])
for p in rows:
    pid = str(p.get("id") or p.get("name") or "")
    if pid.split("@")[0] == "colloquy":
        print(pid, p.get("version") or "unreported")')
  rc=$?
  if ((rc == 3)); then fail plugin "claude plugin list --json did not print JSON; cannot compare"; return; fi
  if [[ -z "$rows" ]]; then skip plugin "claude has no colloquy plugin installed"; return; fi
  while read -r name ver; do
    if [[ "$ver" == "$want" ]]; then pass plugin "$name is $ver"
    else
      fail plugin "$name is $ver, this checkout is $want: make claude-plugin, then claude plugin marketplace update ${name#*@} && claude plugin update $name, then restart Claude Code"
    fi
  done <<<"$rows"
}

self_test() {
  local t out bad=0
  t=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-skew-selftest.XXXXXX")
  trap 'rm -rf "$t"' RETURN
  mkdir -p "$t/bin" "$t/claude-config"
  printf '#!/usr/bin/env bash\necho "colloquy %s"\n' "$want" >"$t/bin/colloquy"
  stub_claude() {
    printf '#!/usr/bin/env bash\necho %q\n' \
      "[{\"id\":\"codex@openai-codex\",\"version\":\"1.0.4\"},{\"id\":\"colloquy@colloquy-local\",\"version\":\"$1\"}]" \
      >"$t/bin/claude"
    chmod +x "$t/bin/claude" "$t/bin/colloquy"
  }
  run() { PATH="$t/bin:$PATH" CLAUDE_CONFIG_DIR="$t/claude-config" CQ_SKEW_VERSION="$want" bash "$0" --plugin-only 2>&1; }
  stub_claude 0.15.0
  if out=$(run); then echo "  self-test FAIL: a 0.15.0 plugin under $want passed"; bad=1
  else
    grep -q 'FAIL plugin  colloquy@colloquy-local is 0.15.0' <<<"$out" \
      && echo "  self-test ok: a stale plugin (0.15.0) FAILs" \
      || { echo "  self-test FAIL: stale plugin failed for the wrong reason: $out"; bad=1; }
  fi
  stub_claude "$want"
  if out=$(run); then echo "  self-test ok: a matching plugin ($want) PASSes"
  else echo "  self-test FAIL: a matching plugin failed: $out"; bad=1; fi
  printf '#!/usr/bin/env bash\necho not-json\n' >"$t/bin/claude"
  if out=$(run); then echo "  self-test FAIL: unparseable claude output passed"; bad=1
  else echo "  self-test ok: unparseable claude output FAILs, not SKIPs"; fi
  stub_claude 0.15.0
  out=$(PATH="$t/bin:$PATH" CLAUDE_CONFIG_DIR="$t/absent" CQ_SKEW_VERSION="$want" bash "$0" --plugin-only 2>&1) \
    && grep -q 'SKIP plugin  no Claude Code config' <<<"$out" \
    && echo "  self-test ok: no Claude Code config is a SKIP and claude is not run" \
    || { echo "  self-test FAIL: no config: $out"; bad=1; }
  rm -f "$t/bin/claude"
  out=$(PATH="$t/bin:/usr/bin:/bin" CQ_SKEW_VERSION="$want" bash "$0" --plugin-only 2>&1) \
    && grep -q 'SKIP plugin' <<<"$out" \
    && echo "  self-test ok: no claude on PATH is an explicit SKIP" \
    || { echo "  self-test FAIL: no claude: $out"; bad=1; }
  return "$bad"
}

case "${1:-}" in
  --self-test) self_test; exit ;;
  --plugin-only) echo "installed versions vs this checkout ($want):"; check_plugin ;;
  '') echo "installed versions vs this checkout ($want):"; check_cli; check_daemon; check_plugin ;;
  *) echo "usage: check-install-skew.sh [--plugin-only | --self-test]" >&2; exit 2 ;;
esac
((fails == 0))
