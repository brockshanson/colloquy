#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

if [[ "${1:-}" != --inner ]]; then
  rc=0
  for mode in direct daemon; do
    printf '== %s ==\n' "$mode"
    flags=()
    [[ "$mode" == daemon ]] && flags=(--daemon)
    env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE -u session_id \
      "$repo_root/scripts/with-fixture.sh" ${flags[@]+"${flags[@]}"} -- \
      "$repo_root/scripts/probe-coin-identity.sh" --inner 2>&1 \
      | grep -v '^with-fixture:' || true
    # pipefail would report grep, not the probe; re-derive from the marker.
  done > "${TMPDIR:-/tmp}/probe-coin-identity.$$.log"
  cat "${TMPDIR:-/tmp}/probe-coin-identity.$$.log"
  grep -q '^FAIL' "${TMPDIR:-/tmp}/probe-coin-identity.$$.log" && rc=1
  grep -q '^PASS' "${TMPDIR:-/tmp}/probe-coin-identity.$$.log" || rc=1
  rm -f "${TMPDIR:-/tmp}/probe-coin-identity.$$.log"
  if (( rc == 0 )); then echo 'probe-coin-identity: OK'; else echo 'probe-coin-identity: FAIL'; fi
  exit "$rc"
fi

[[ -n "${COLLOQUY_DB:-}" ]] || { echo 'FAIL setup     not under with-fixture.sh'; exit 1; }
cli="$repo_root/bin/colloquy"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/probe-coin.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

cell() {
  printf '%-4s %-10s %s\n' "$1" "$2" "$3"
}

names=() warned=0
for i in 1 2 3; do
  names+=("$("$cli" coin --prefix claude "" </dev/null 2>"$tmp/coin.err")")
  grep -qi 'new name' "$tmp/coin.err" && warned=$((warned + 1))
done
distinct=$(printf '%s\n' "${names[@]}" | sort -u | wc -l | tr -d ' ')
if (( warned == 3 )); then
  cell PASS unseeded "3 calls, $distinct distinct names, 3 stderr warnings"
else
  cell FAIL unseeded "3 calls, $distinct distinct names (${names[*]}), $warned/3 stderr warnings"
fi

taken=$("$cli" coin --prefix claude coin-collision-seed </dev/null 2>/dev/null)
"$cli" coin --prefix claude coin-collision-free </dev/null >/dev/null 2>"$tmp/free.err"
COLLOQUY_HANDLE="$taken" "$cli" say '#coin-collision' 'holder posts first' </dev/null >/dev/null 2>&1
COLLOQUY_HANDLE=coin-collision-other "$cli" say '#coin-collision' 'an unrelated agent' </dev/null >/dev/null 2>&1
"$cli" coin --prefix claude coin-collision-seed </dev/null >/dev/null 2>"$tmp/anon.err"
COLLOQUY_HANDLE=coin-collision-other "$cli" coin --prefix claude coin-collision-seed </dev/null >/dev/null 2>"$tmp/other.err"
COLLOQUY_HANDLE="$taken" "$cli" coin --prefix claude coin-collision-seed </dev/null >/dev/null 2>"$tmp/self.err"
detail="anon:$(grep -c 'registered' "$tmp/anon.err") other:$(grep -c 'registered' "$tmp/other.err") self-bytes:$(wc -c <"$tmp/self.err" | tr -d ' ') free-bytes:$(wc -c <"$tmp/free.err" | tr -d ' ')"
if grep -q 'registered' "$tmp/anon.err" && grep -q 'registered' "$tmp/other.err" \
   && [[ ! -s "$tmp/self.err" && ! -s "$tmp/free.err" ]]; then
  cell PASS collision "$taken held: $detail"
else
  cell FAIL collision "$taken held: $detail"
  sed 's/^/     anon.err| /' "$tmp/anon.err"
fi

pair=$(env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE PATH="$repo_root/bin:$PATH" \
  bash --noprofile --norc -c 'colloquy whoami; colloquy whoami' </dev/null 2>/dev/null)
a1=$(printf '%s\n' "$pair" | sed -n 1p) a2=$(printf '%s\n' "$pair" | sed -n 2p)
if [[ "$a1" == anon-* && "$a1" == "$a2" ]]; then
  cell PASS anon "back-to-back whoami: $a1 == $a2"
else
  cell FAIL anon "back-to-back whoami: '$a1' vs '$a2'"
fi

sess_whoami() {
  env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE PATH="$repo_root/bin:$PATH" \
    python3 -c 'import os,sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
    bash --noprofile --norc -c 'colloquy whoami; :' </dev/null 2>/dev/null
}
d1=$(sess_whoami) d2=$(sess_whoami)
if [[ "$d1" == anon-* && "$d2" == anon-* && "$d1" != "$d2" ]]; then
  cell PASS distinct "two sessions: $d1 != $d2"
else
  cell FAIL distinct "two sessions: '$d1' vs '$d2' (must differ)"
fi

desk=$("$cli" agents)
ident=$(printf '%s\n' "$desk" | awk '/^IDENTITY/{f=1;next} f&&/^[A-Z][A-Z ]+:/{exit} f')
# A trailing comment is set off by 2+ spaces; a bare '#' is a room name.
coin_line=$(printf '%s\n' "$ident" | grep -m1 'colloquy coin' | sed -E 's/[[:space:]]{2,}#.*$//; s/^[[:space:]]*//')
say_line=$(printf '%s\n' "$ident" | grep -m1 'colloquy say' | sed -E 's/[[:space:]]{2,}#.*$//; s/^[[:space:]]*//')
if [[ -z "$coin_line" || -z "$say_line" ]]; then
  cell FAIL cold "front desk IDENTITY has no coin/say recipe lines"
else
  agent_sh() {
    env -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE -u session_id \
      PATH="$repo_root/bin:$PATH" bash --noprofile --norc -c "$1" </dev/null
  }
  if [[ "$coin_line" == *'=$('* ]]; then
    for i in 1 2 3 4 5; do
      agent_sh "$coin_line; ${say_line/\'hi\'/\'cold $i\'}" >/dev/null 2>&1
    done
  else
    printed=$(agent_sh "$coin_line" 2>/dev/null | head -n1)
    example=$(printf '%s\n' "$say_line" | sed -n 's/^COLLOQUY_HANDLE=\([A-Za-z0-9._-]*\) .*/\1/p')
    for i in 1 2 3 4 5; do
      line=${say_line/"$example"/"$printed"}
      agent_sh "${line/\'hi\'/\'cold $i\'}" >/dev/null 2>&1
    done
  fi
  room=$(printf '%s\n' "$say_line" | grep -o "'#[^']*'" | head -n1 | tr -d "'")
  peeked=$("$cli" peek "$room" -n 50 --json </dev/null 2>/dev/null)
  senders=$(printf '%s' "$peeked" | python3 -c 'import json,sys; print("\n".join(sorted({m["sender"] for m in json.load(sys.stdin)["data"]})))')
  posts=$(printf '%s' "$peeked" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["data"]))')
  nsend=$(printf '%s' "$senders" | grep -c . || true)
  if [[ "$posts" == 5 && "$nsend" == 1 ]]; then
    cell PASS cold "5 invocations, 5 posts, 1 handle ($senders) via: $coin_line"
  else
    cell FAIL cold "5 invocations, $posts posts, $nsend handles ($(printf '%s' "$senders" | tr '\n' ' ')) via: $coin_line"
  fi
fi
