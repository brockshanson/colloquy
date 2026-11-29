#!/usr/bin/env bash
set -euo pipefail

for _scan_tool in grep awk sed; do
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
cli=${1:-"$repo_root/bin/colloquy"}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-agents-snippet.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

expected_plain='For Colloquy identity and core workflow guidance, run `colloquy agents`.'
expected_json='{"ok":true,"data":{"snippet":"For Colloquy identity and core workflow guidance, run `colloquy agents`."}}'
checks=0

fail() {
  printf 'probe-agents-snippet: FAIL — %s\n' "$*" >&2
  exit 1
}

assert_file() {
  local label=$1 expected=$2 actual=$3
  printf '%s\n' "$expected" >"$tmp/expected"
  if ! diff -u "$tmp/expected" "$actual"; then
    fail "$label"
  fi
  checks=$((checks + 1))
}

assert_empty() {
  [[ ! -s "$2" ]] || fail "$1 (expected empty file: $2)"
  checks=$((checks + 1))
}

snapshot() {
  python3 - "$1" <<'PY'
import hashlib
import os
import stat
import sys

root = os.path.abspath(sys.argv[1])
for base, dirs, files in os.walk(root):
    dirs.sort()
    files.sort()
    rel_base = os.path.relpath(base, root)
    st = os.lstat(base)
    print("d\t%s\t%o" % (rel_base, stat.S_IMODE(st.st_mode)))
    for name in files:
        path = os.path.join(base, name)
        rel = os.path.relpath(path, root)
        st = os.lstat(path)
        if stat.S_ISLNK(st.st_mode):
            print("l\t%s\t%o\t%s" %
                  (rel, stat.S_IMODE(st.st_mode), os.readlink(path)))
        else:
            with open(path, "rb") as handle:
                digest = hashlib.sha256(handle.read()).hexdigest()
            print("f\t%s\t%o\t%d\t%s" %
                  (rel, stat.S_IMODE(st.st_mode), st.st_size, digest))
PY
}

state="$tmp/state"
mkdir -p "$state/home" "$state/xdg-data" "$state/xdg-config" \
  "$state/colloquy-home" "$state/work"
for seed in home xdg-data xdg-config colloquy-home work; do
  printf 'sentinel:%s\n' "$seed" >"$state/$seed/KEEP"
done
for instruction_file in AGENTS.md CLAUDE.md GEMINI.md; do
  printf 'owner-managed:%s\n' "$instruction_file" \
    >"$state/work/$instruction_file"
done
snapshot "$state" >"$tmp/before.snapshot"

run_cli() {
  local stdout=$1 stderr=$2
  shift 2
  (
    cd "$state/work"
    env HOME="$state/home" \
      XDG_DATA_HOME="$state/xdg-data" \
      XDG_CONFIG_HOME="$state/xdg-config" \
      COLLOQUY_HOME="$state/colloquy-home" \
      COLLOQUY_HTTP='http://127.0.0.1:1' \
      COLLOQUY_HANDLE='fixture-owner-must-not-appear' \
      NO_COLOR=0 \
      "$cli" "$@"
  ) >"$stdout" 2>"$stderr"
}

run_cli "$tmp/plain.out" "$tmp/plain.err" agents --snippet
assert_file 'plain output is the exact one-line Markdown nudge' \
  "$expected_plain" "$tmp/plain.out"
assert_empty 'plain stderr is byte-empty' "$tmp/plain.err"

run_cli "$tmp/json.out" "$tmp/json.err" agents --snippet --json
assert_file 'machine output is the exact one-object JSON line' \
  "$expected_json" "$tmp/json.out"
assert_empty 'machine stderr is byte-empty' "$tmp/json.err"

run_cli "$tmp/json-reordered.out" "$tmp/json-reordered.err" agents --json --snippet
assert_file 'machine flags are order-independent' \
  "$expected_json" "$tmp/json-reordered.out"
assert_empty 'reordered machine stderr is byte-empty' "$tmp/json-reordered.err"

run_cli "$tmp/front.out" "$tmp/front.err" agents
run_cli "$tmp/help.out" "$tmp/help.err" agents --help
assert_empty 'front-desk stderr is byte-empty' "$tmp/front.err"
assert_empty 'front-desk help stderr is byte-empty' "$tmp/help.err"
if ! diff -u "$tmp/front.out" "$tmp/help.out"; then
  fail 'agents with no arguments no longer matches agents --help'
fi
checks=$((checks + 1))
scan -F 'colloquy agents --snippet' "$tmp/help.out" >/dev/null \
  || fail 'front desk does not discover --snippet'
checks=$((checks + 1))

run_cli "$tmp/root-help.out" "$tmp/root-help.err" help
assert_empty 'root help stderr is byte-empty' "$tmp/root-help.err"
scan -F 'colloquy agents --snippet' "$tmp/root-help.out" >/dev/null \
  || fail 'root help does not discover --snippet'
checks=$((checks + 1))

snapshot "$state" >"$tmp/after.snapshot"
if ! diff -u "$tmp/before.snapshot" "$tmp/after.snapshot"; then
  fail 'snippet/help mutated the isolated filesystem snapshot'
fi
checks=$((checks + 1))

printf 'probe-agents-snippet: OK (%d checks; exact plain/JSON output, read-only snapshot)\n' "$checks"
