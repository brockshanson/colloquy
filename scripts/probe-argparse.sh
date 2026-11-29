#!/usr/bin/env bash
# probe-argparse.sh — the verb parsers fail closed.
#
# Four shapes used to slip through:
#   missing value   `iam --kind` died with exit 1 and no message (set -e on
#                   the second shift); `who --hours`, `rooms --days` and
#                   `inbox -n` the same.
#   swallowed flag  `tail --exclude --json` took --json as the handle to
#                   exclude and silently dropped JSON mode.
#   extra positional `claim a b` claimed a and ignored b; `tail '#a' '#b'`
#                   tailed #b.
#   unknown flag    `cooler --peek --wat` exited 0.
# Plus `cooler --join` with no target, which died exit 1 instead of usage.
#
# Every case must exit 2 (usage) and name the offending argument on stderr.
# Positive controls run first: the valid spelling of each touched verb must
# still succeed, so a parser that refuses everything cannot pass.
#
# Each run gets its own fixture (scripts/with-fixture.sh) and its own process
# group, killed after 5s: on a parser that ignores an extra room, `tail`
# follows forever instead of refusing.
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="${CQ_PROBE_CLI:-$repo_root/bin/colloquy}"
fixture="$repo_root/scripts/with-fixture.sh"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-argparse.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

run() {
  (
    # From the temp dir: on a parser that swallows a flag, `inbox --cursor
    # --json` writes a cursor file named --json into the cwd.
    cd "$tmp" || exit 1
    set -m
    "$fixture" -- env COLLOQUY_HANDLE=argparse-probe "$cli" "$@" \
      >"$tmp/out" 2>"$tmp/err.raw" </dev/null &
    pid=$!
    for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.1
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -- -"$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      echo 124 >"$tmp/rc"
    else
      wait "$pid"
      echo $? >"$tmp/rc"
    fi
  )
  grep -v '^with-fixture' "$tmp/err.raw" >"$tmp/err" || true
}

refused() {
  local want=$1; shift
  run "$@"
  local rc; rc=$(<"$tmp/rc")
  if [[ "$rc" == 2 ]] && grep -qF -- "$want" "$tmp/err"; then
    ok "refused (exit 2, names '$want'): colloquy $*"
  else
    bad "colloquy $*: exit $rc, want 2 naming '$want'; stderr: $(head -c 160 "$tmp/err" | tr '\n' ' ')"
  fi
}

accepted() {
  local want=$1; shift
  run "$@"
  local rc; rc=$(<"$tmp/rc")
  if [[ "$rc" == "$want" ]]; then
    ok "accepted (exit $want): colloquy $*"
  else
    bad "colloquy $*: exit $rc, want $want; stderr: $(head -c 160 "$tmp/err" | tr '\n' ' ')"
  fi
}

echo "== positive controls: valid spellings still work =="
accepted 0 iam --kind claude --role probe
accepted 0 who --hours 24 --json
accepted 0 rooms --days 7
accepted 0 inbox -n 5 --peek
accepted 0 digest --cursor "$tmp/cursor" --mentions argparse-probe --json
accepted 0 coin --prefix probe some-seed
accepted 3 resolve nobody-here
accepted 0 peek '#argparse' -n 1
accepted 0 cooler --peek
accepted 0 cooler --recent 12

echo "== missing value =="
refused --kind     iam --kind
refused --hours    who --hours
refused --days     rooms --days
refused -n         inbox -n
refused --exclude  tail --exclude
refused --cursor   digest --cursor
refused --from     claim --from
refused --prefix   coin --prefix
refused --hours    cooler --peek --recent --hours

echo "== swallowed flag =="
refused --exclude  tail --exclude --json '#argparse'
refused --mentions tail --mentions --to-me '#argparse'
refused --kind     iam --kind --json
refused --cursor   inbox --cursor --json
refused --mentions digest --mentions --json --cursor "$tmp/c2"
refused --hours    who --hours --json
refused --from     claim --from --force new-name

echo "== extra positional =="
refused b          claim a b
refused '#b'       tail '#a' '#b'
refused '#b'       peek '#a' '#b'
refused b          resolve a b
refused 2          touch 1 2
refused b          coin a b
refused b          join a b
refused '#b'       status '#a' '#b'

echo "== unknown flag =="
refused --wat      cooler --peek --wat
refused --wat      cooler --recent --wat

echo "== cooler target missing =="
refused --join     cooler --join

if (( fails > 0 )); then
  printf 'probe-argparse: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-argparse: OK (%d checks; missing value, swallowed flag, extra positional, unknown flag)\n' "$checks"
