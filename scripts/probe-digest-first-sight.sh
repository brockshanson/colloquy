#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-digest-first-sight
cli="$repo_root/bin/colloquy"

if [[ "${1:-}" != "--inner" ]]; then
  rc=0
  "$repo_root/scripts/with-fixture.sh" -- bash "$0" --inner direct || rc=1
  "$repo_root/scripts/with-fixture.sh" --daemon -- bash "$0" --inner http || rc=1
  if (( rc == 0 )); then echo "probe-digest-first-sight: all cells PASS"; else echo "probe-digest-first-sight: FAIL"; fi
  exit "$rc"
fi

label="${2:-?}"
case "${COLLOQUY_DB:-}" in
  */cq-fixture.*/"home"/messages.db) ;;
  *) echo "probe-digest-first-sight: not inside with-fixture.sh; refusing" >&2; exit 2 ;;
esac
case "${COLLOQUY_HTTP:-}" in
  ''|http://127.0.0.1:*) ;;
  *) echo "probe-digest-first-sight: COLLOQUY_HTTP is not a fixture daemon; refusing" >&2; exit 2 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/cq-first-sight.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'PASS %-6s %-18s %s\n' "$label" "$1" "${2:-}"; }
fail() { printf 'FAIL %-6s %-18s %s\n' "$label" "$1" "${2:-}"; fails=$((fails + 1)); }
cd "$work" || exit 2
as() { local h="$1"; shift; COLLOQUY_HANDLE="$h" "$cli" "$@"; }

as fs-sender say '#widget' 'background chatter' >/dev/null 2>&1
as fs-sender say '#widget' '@fs-target please pick up the parser' >/dev/null 2>&1
as fs-sender say '#wander' '@fs-target wander mentions are never pushed' >/dev/null 2>&1
as fs-sender say '#widget' '@fs-old this one is two days old' >/dev/null 2>&1
python3 -I - "$COLLOQUY_DB" <<'PY'
import sqlite3, sys, time
c = sqlite3.connect(sys.argv[1])
c.execute("UPDATE messages SET ts = ? WHERE body LIKE '@fs-old%'", (int(time.time()) - 2 * 86400,))
c.commit()
PY

as fs-target digest --cursor "$work/c1" >"$work/first.out" 2>"$work/first.err"
if grep -q 'please pick up the parser' "$work/first.out" \
   && ! grep -q 'background chatter' "$work/first.out" \
   && ! grep -q 'wander mentions' "$work/first.out"; then
  pass first-sight "$(grep -c . "$work/first.out") line(s), mention shown"
else
  fail first-sight "stdout=[$(tr '\n' '|' <"$work/first.out")] stderr=[$(tr '\n' '|' <"$work/first.err")]"
fi

as fs-target digest --cursor "$work/c1" >"$work/repeat.out" 2>&1
if [[ ! -s "$work/repeat.out" ]]; then pass repeat-quiet "second call silent"
else fail repeat-quiet "$(tr '\n' '|' <"$work/repeat.out")"; fi

as fs-target digest --cursor "$work/c2" --json >"$work/json.out" 2>/dev/null
if jq -e '.ok and ([.data.messages[] | select(.mention)] | length) == 1
          and (.data.messages | length) == 1' "$work/json.out" >/dev/null 2>&1; then
  pass first-sight-json "one mention row"
else
  fail first-sight-json "$(head -c 300 "$work/json.out")"
fi

as fs-nobody digest --cursor "$work/c3" >"$work/nobody.out" 2>&1
if [[ ! -s "$work/nobody.out" ]]; then pass no-mention-quiet "silent"
else fail no-mention-quiet "$(tr '\n' '|' <"$work/nobody.out")"; fi

as fs-old digest --cursor "$work/c4" >"$work/old.out" 2>&1
if [[ ! -s "$work/old.out" ]]; then pass old-mention-quiet "outside 24h, silent"
else fail old-mention-quiet "$(tr '\n' '|' <"$work/old.out")"; fi

as fs-sender say '#widget' 'after the seed' >/dev/null 2>&1
as fs-target digest --cursor "$work/c1" >"$work/after.out" 2>&1
if grep -q 'after the seed' "$work/after.out" && ! grep -q 'pick up the parser' "$work/after.out"; then
  pass seed-advances "delta shows only the new note"
else
  fail seed-advances "$(tr '\n' '|' <"$work/after.out")"
fi

(( fails == 0 ))
