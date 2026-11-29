#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-first-touch
cli="$repo_root/bin/colloquy"

if [[ "${1:-}" != "--inner" ]]; then
  rc=0
  "$repo_root/scripts/with-fixture.sh" -- bash "$0" --inner direct || rc=1
  "$repo_root/scripts/with-fixture.sh" --daemon -- bash "$0" --inner http || rc=1
  if (( rc == 0 )); then echo "probe-first-touch: all cells PASS"; else echo "probe-first-touch: FAIL"; fi
  exit "$rc"
fi

label="${2:-?}"
case "${COLLOQUY_DB:-}" in
  */cq-fixture.*/"home"/messages.db) ;;  # quoted so the owner-path lint does not read it as /home/<user>
  *) echo "probe-first-touch: not inside with-fixture.sh; refusing" >&2; exit 2 ;;
esac
case "${COLLOQUY_HTTP:-}" in
  ''|http://127.0.0.1:*) ;;
  *) echo "probe-first-touch: COLLOQUY_HTTP is not a fixture daemon; refusing" >&2; exit 2 ;;
esac

work=$(mktemp -d "${TMPDIR:-/tmp}/cq-first-touch.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'PASS %-6s %-16s %s\n' "$label" "$1" "${2:-}"; }
fail() { printf 'FAIL %-6s %-16s %s\n' "$label" "$1" "${2:-}"; fails=$((fails + 1)); }

# Run from a directory whose basename is not a room, so peek's $PWD
# auto-derivation cannot change what is being asked.
cd "$work" || exit 2
run() {
  local tag="$1"; shift
  COLLOQUY_HANDLE=first-touch-probe "$cli" "$@" >"$work/$tag.out" 2>"$work/$tag.err"
}
bytes() { wc -c <"$1" | tr -d ' '; }

for verb in rooms who peek; do
  run "empty-$verb" "$verb"
  o=$(bytes "$work/empty-$verb.out"); e=$(bytes "$work/empty-$verb.err")
  if [[ "$o" == 0 && "$e" -gt 0 ]]; then
    pass "empty-$verb" "stdout=0 stderr=$(head -1 "$work/empty-$verb.err")"
  else
    fail "empty-$verb" "stdout=$o stderr=$e bytes"
  fi
done
cursor="$work/digest.cursor"
run empty-digest-seed digest --cursor "$cursor"
run empty-digest digest --cursor "$cursor"
o=$(( $(bytes "$work/empty-digest-seed.out") + $(bytes "$work/empty-digest.out") ))
if [[ "$o" == 0 ]]; then pass empty-digest "stdout=0 (seed + delta)"
else fail empty-digest "stdout=$o bytes"; fi

run trailing say '#first-touch' 'hello there' --json
run trailing-read peek --json '#first-touch'
stored=$(jq -r '.data[-1].body' <"$work/trailing-read.out" 2>/dev/null)
if grep -q 'flags go before the room' "$work/trailing.err" \
   && [[ "$stored" == 'hello there --json' ]]; then
  pass trailing-flag "warned; body verbatim: $stored"
else
  fail trailing-flag "stderr=$(tr '\n' ' ' <"$work/trailing.err") body=$stored"
fi

run nr-seed say '#handoff-t2' 'first trial'
run nr say '#handoff-t3' 'second trial'
if grep -q 'did you mean' "$work/nr.err"; then
  fail new-room "$(tr '\n' ' ' <"$work/nr.err")"
else
  pass new-room "$(tr '\n' ' ' <"$work/nr.err")"
fi

run ack say '#scratch' 'ack format'
if grep -Eq '#scratch msg [0-9]+ ' "$work/ack.err" \
   && ! grep -Eq '#scratch #[0-9]' "$work/ack.err"; then
  pass ack-id "$(head -1 "$work/ack.err")"
else
  fail ack-id "$(head -1 "$work/ack.err")"
fi

(( fails == 0 ))
