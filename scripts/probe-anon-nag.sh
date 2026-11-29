#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

if [[ "${1:-}" != --inner ]]; then
  log="${TMPDIR:-/tmp}/probe-anon-nag.$$.log" rc=0
  for mode in direct daemon; do
    printf '== %s ==\n' "$mode"
    flags=()
    [[ "$mode" == daemon ]] && flags=(--daemon)
    env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE -u session_id \
      "$repo_root/scripts/with-fixture.sh" ${flags[@]+"${flags[@]}"} -- \
      "$repo_root/scripts/probe-anon-nag.sh" --inner 2>&1 \
      | grep -v '^with-fixture:' || true
  done > "$log"
  cat "$log"
  grep -q '^FAIL' "$log" && rc=1
  grep -q '^PASS' "$log" || rc=1
  rm -f "$log"
  if (( rc == 0 )); then echo 'probe-anon-nag: OK'; else echo 'probe-anon-nag: FAIL'; fi
  exit "$rc"
fi

[[ -n "${COLLOQUY_DB:-}" ]] || { echo 'FAIL setup     not under with-fixture.sh'; exit 1; }
tmp=$(mktemp -d "${TMPDIR:-/tmp}/probe-anon-nag.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

cell() { printf '%-4s %-16s %s\n' "$1" "$2" "$3"; }

# Every call is one non-login shell with no tty: the agent tool-call shape.
# perl's alarm bounds the long-running verbs (tail, --listen) portably.
run() { # label timeout-seconds args...
  local label=$1 t=$2; shift 2
  # The outer 2>/dev/null only swallows the shell's "Alarm clock" report.
  { env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE PATH="$repo_root/bin:$PATH" \
    perl -e 'alarm shift; exec @ARGV' "$t" colloquy "$@" \
    </dev/null >"$tmp/$label.out" 2>"$tmp/$label.err"; } 2>/dev/null
}
count() { grep -c "$1" "$tmp/$2.err" || true; }

env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE PATH="$repo_root/bin:$PATH" \
  bash --noprofile --norc -c \
  "colloquy say '#p18' one; colloquy say '#p18' two; colloquy say '#p18' three" \
  </dev/null >/dev/null 2>&1
senders=$("$repo_root/bin/colloquy" peek '#p18' -n 10 --json </dev/null 2>/dev/null \
  | python3 -c 'import json,sys; print(" ".join(sorted({m["sender"] for m in json.load(sys.stdin)["data"]})))')
if [[ "$senders" == anon-* && "$senders" != *' '* ]]; then
  cell PASS p18 "three calls, one sender: $senders"
else
  cell FAIL p18 "three calls, senders: '$senders'"
fi

run seed 10 say '#nag' seed
reads=(
  "tail|3|tail #nag -n 1"
  "peek|10|peek #nag"
  "digest|10|digest"
  "inbox|10|inbox"
  "who|10|who"
  "sky|10|sky"
  "mood|10|mood"
  "cooler-check|10|cooler --check #cooler/nag"
)
for spec in "${reads[@]}"; do
  IFS='|' read -r label t argv <<<"$spec"
  read -ra a <<<"$argv"
  run "$label" "$t" "${a[@]}"
  n=$(count 'posting as' "$label")
  if [[ "$n" == 0 ]]; then
    cell PASS "read:$label" "no 'posting as' ($(count 'reading as' "$label") reading-as)"
  else
    cell FAIL "read:$label" "printed 'posting as' $n time(s): $(head -c 160 "$tmp/$label.err")"
  fi
done

run say 10 say '#nag' hello
n=$(count 'posting as' say)
if [[ "$n" == 1 ]]; then cell PASS say "posting-as nag once"
else cell FAIL say "posting-as nag $n time(s), want 1"; fi

coolers=(
  "start|10|cooler nag probe topic"
  "check|10|cooler --check"
  "listen|3|cooler --listen"
  "rename|10|cooler --rename renamed topic"
  "leave|10|cooler --leave"
)
for spec in "${coolers[@]}"; do
  IFS='|' read -r label t argv <<<"$spec"
  read -ra a <<<"$argv"
  run "cooler-$label" "$t" "${a[@]}"
  n=$(grep -c 'colloquy: \(posting\|reading\) as' "$tmp/cooler-$label.err" || true)
  if (( n <= 1 )); then
    cell PASS "cooler:$label" "anon nag $n time(s)"
  else
    cell FAIL "cooler:$label" "anon nag $n time(s), want <= 1"
  fi
done
