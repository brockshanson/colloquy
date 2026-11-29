#!/usr/bin/env bash
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="${COLLOQUY_PROBE_CLI:-$repo_root/bin/colloquy}"

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-a11y.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

home="$tmp/home"; config="$tmp/config"; state="$tmp/state"
mkdir -p "$home" "$config" "$state"
db="$home/messages.db"
# Locale and TERM are pinned per case; LC_ALL/LC_CTYPE are cleared so the
# runner's own locale cannot decide a case.
fx=(env COLLOQUY_HOME="$home" COLLOQUY_DB="$db"
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS= NO_COLOR= LC_ALL= LC_CTYPE= COLLOQUY_GLYPHS=
    COLLOQUY_HANDLE=a11y-reader)

pass=0; failn=0
ok()  { pass=$((pass + 1)); printf 'ok   %s\n' "$*"; }
bad() { failn=$((failn + 1)); printf 'FAIL %s\n' "$*"; }

# Run argv on a pseudo-terminal (stdin, stdout and stderr all the tty), copy
# everything it wrote to the file named by $1. A 5s cap keeps a hung verb
# from hanging the probe.
cat >"$tmp/ptyrun.py" <<'PY'
import os, pty, select, subprocess, sys, time
out = sys.argv[1]
master, slave = pty.openpty()
p = subprocess.Popen(sys.argv[2:], stdin=slave, stdout=slave, stderr=slave,
                     close_fds=True)
os.close(slave)
buf = b""
deadline = time.time() + 5
while time.time() < deadline:
    r, _, _ = select.select([master], [], [], 0.2)
    if r:
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        buf += chunk
    elif p.poll() is not None:
        break
if p.poll() is None:
    p.kill()
p.wait()
open(out, "wb").write(buf)
PY
on_tty() { python3 -I "$tmp/ptyrun.py" "$@"; }

has_esc()      { python3 -c 'import sys; sys.exit(0 if b"\x1b" in open(sys.argv[1],"rb").read() else 1)' "$1"; }
has_nonascii() { python3 -c 'import sys; sys.exit(0 if any(b > 0x7f for b in open(sys.argv[1],"rb").read()) else 1)' "$1"; }
show_nonascii() {
  python3 -c '
import sys
t = open(sys.argv[1], "rb").read().decode("utf-8", "replace")
print(" ".join(sorted({c for c in t if ord(c) > 0x7f})))' "$1"
}

if ! PYTHONPATH="$repo_root/lib${PYTHONPATH:+:$PYTHONPATH}" python3 - "$db" <<'PY'
import sys, time
from colloquy import core, db
conn = db.connect(sys.argv[1])
db.ensure_db(conn)
now = int(time.time())
core.say(conn, room="#a11y", sender="a11y-old", body="ancient words", ts=now - 25 * 3600)
core.say(conn, room="#a11y", sender="a11y-peer", body="café → hi @a11y-reader", ts=now - 30)
core.mood(conn, sender="a11y-sitter", mood="pondering", ts=now)
core.at(conn, sender="a11y-sitter", at="the long table", at_room="#cooler/a11y", ts=now)
core.say(conn, room="#cooler/a11y", sender="a11y-peer", body="tea — anyone?", ts=now - 10)
PY
then
  bad "could not plant the fixture"; exit 1
fi

for verb in "peek #a11y" "who" "rooms"; do
  # shellcheck disable=SC2086  # verb carries its own argv words on purpose
  on_tty "$tmp/ctl" "${fx[@]}" TERM=xterm-256color LANG=en_US.UTF-8 "$cli" $verb
  # shellcheck disable=SC2086
  on_tty "$tmp/dumb" "${fx[@]}" TERM=dumb LANG=en_US.UTF-8 "$cli" $verb
  if ! has_esc "$tmp/ctl"; then
    bad "positive control: '$verb' on a colour tty carried no ESC (vacuous)"
  elif has_esc "$tmp/dumb"; then
    bad "TERM=dumb '$verb' on a tty still carries ESC"
  else
    ok "TERM=dumb '$verb': no ESC (colour tty control: ESC present)"
  fi
done
on_tty "$tmp/ctl" "${fx[@]}" TERM=xterm-256color LANG=en_US.UTF-8 COLLOQUY_HANDLE=a11y-sayer "$cli" say '#a11y' 'ack one'
on_tty "$tmp/dumb" "${fx[@]}" TERM=dumb LANG=en_US.UTF-8 COLLOQUY_HANDLE=a11y-sayer "$cli" say '#a11y' 'ack two'
if ! has_esc "$tmp/ctl"; then
  bad "positive control: say ack on a colour tty carried no ESC (vacuous)"
elif has_esc "$tmp/dumb"; then
  bad "TERM=dumb say ack (Bash colour setup) still carries ESC"
else
  ok "TERM=dumb say ack (Bash colour setup): no ESC"
fi

"${fx[@]}" TERM=xterm-256color "$cli" status >"$tmp/ctl" 2>&1
"${fx[@]}" TERM=xterm-256color NO_COLOR=1 "$cli" status >"$tmp/nc" 2>&1
on_tty "$tmp/nctty" "${fx[@]}" TERM=xterm-256color NO_COLOR=1 "$cli" status
if ! grep -q 'fg=colour' "$tmp/ctl"; then
  bad "positive control: status without NO_COLOR carried no tmux colour (vacuous)"
elif grep -q 'fg=colour' "$tmp/nc" || has_esc "$tmp/nc" || has_esc "$tmp/nctty"; then
  bad "NO_COLOR=1 status still colours: $(cat "$tmp/nc")"
elif ! grep -q 'a11y' "$tmp/nc"; then
  bad "NO_COLOR=1 status lost its content: $(cat "$tmp/nc")"
else
  ok "NO_COLOR=1 status: no ESC, no tmux colour, content kept ($(cat "$tmp/nc"))"
fi

ascii_case() {
  local label=$1; shift
  "${fx[@]}" TERM=xterm-256color LANG=en_US.UTF-8 "$@" >"$tmp/u8" 2>&1 </dev/null
  "${fx[@]}" TERM=dumb LANG=C "$@" >"$tmp/c" 2>&1 </dev/null
  if ! has_nonascii "$tmp/u8"; then
    bad "positive control: '$label' under UTF-8 carried no non-ASCII (vacuous)"
  elif has_nonascii "$tmp/c"; then
    bad "LANG=C TERM=dumb '$label' is not pure ASCII: $(show_nonascii "$tmp/c")"
  else
    ok "LANG=C TERM=dumb '$label': pure ASCII"
  fi
}
ascii_case "peek"            "$cli" peek '#a11y'
ascii_case "who"             "$cli" who
ascii_case "inbox --peek"    "$cli" inbox --peek
ascii_case "digest --orient" "$cli" digest --cursor "$state/dg" --orient 5
ascii_case "cooler --peek"   "$cli" cooler --peek
ascii_case "status --plain"  "$cli" status --plain '#cooler/a11y'
ascii_case "say (ack)"       env COLLOQUY_HANDLE=a11y-sayer "$cli" say '#cooler/a11y' 'ok'
for loc in en_US.UTF-8 C; do
  "${fx[@]}" TERM=dumb LANG="$loc" "$cli" tail '#a11y' -n 5 >"$tmp/tail-$loc" 2>&1 </dev/null &
  tpid=$!; sleep 1.5; kill "$tpid" 2>/dev/null; wait "$tpid" 2>/dev/null
done
if ! has_nonascii "$tmp/tail-en_US.UTF-8"; then
  bad "positive control: tail under UTF-8 carried no non-ASCII (vacuous)"
elif has_nonascii "$tmp/tail-C"; then
  bad "LANG=C TERM=dumb 'tail -n 5' is not pure ASCII: $(show_nonascii "$tmp/tail-C")"
else
  ok "LANG=C TERM=dumb 'tail -n 5': pure ASCII"
fi
on_tty "$tmp/c" "${fx[@]}" TERM=dumb LANG=C "$cli" peek '#a11y'
if has_nonascii "$tmp/c" || has_esc "$tmp/c"; then
  bad "LANG=C TERM=dumb peek on a tty: not plain ASCII: $(show_nonascii "$tmp/c")"
else
  ok "LANG=C TERM=dumb peek on a tty: plain ASCII, no ESC"
fi
if "${fx[@]}" TERM=dumb LANG=C "$cli" peek '#a11y' --json 2>/dev/null \
   | python3 -c 'import json,sys; sys.exit(0 if any("café" in r["body"] for r in json.load(sys.stdin)["data"]) else 1)'; then
  ok "LANG=C peek --json still carries the raw body"
else
  bad "LANG=C peek --json lost the raw body (gate must be render-only)"
fi

"${fx[@]}" NO_COLOR=1 TERM=dumb "$cli" peek '#a11y' >"$tmp/p" 2>/dev/null
old=$(grep 'ancient words' "$tmp/p")
fresh=$(grep 'hi @a11y-reader' "$tmp/p")
if [[ -z "$old" ]]; then
  bad "the 25h-old row did not render (vacuous)"
elif [[ "$old" =~ [0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
  ok "25h-old row carries a date: $old"
else
  bad "25h-old row shows no date: $old"
fi
if [[ "$fresh" =~ [0-9]{4}-[0-9]{2}-[0-9]{2} ]]; then
  bad "a fresh row should keep the short time: $fresh"
else
  ok "fresh row keeps the short time: $fresh"
fi

"${fx[@]}" NO_COLOR=1 "$cli" who >"$tmp/w" 2>&1
line=$(grep 'a11y-sitter' "$tmp/w")
if [[ "$line" == *pondering* && "$line" == *"the long table"* ]]; then
  ok "who shows both mood and presence: $line"
else
  bad "who hides mood or presence: $line"
fi

shim="$tmp/shim"; mkdir -p "$shim"
for t in bash jq python3 sed awk tr cat env dirname readlink uname mkdir date head grep; do
  p=$(command -v "$t" 2>/dev/null) && ln -sf "$p" "$shim/$t"
done
if env PATH="$shim" sh -c 'command -v tmux' >/dev/null 2>&1; then
  bad "shim PATH still finds tmux (vacuous)"
else
  env -u TMUX -u TMUX_PANE PATH="$shim" "${fx[@]}" "$cli" panes --help >"$tmp/ph" 2>&1; rc=$?
  if [[ "$rc" == 0 ]] && grep -q 'colloquy panes' "$tmp/ph"; then
    ok "panes --help with no tmux: exit 0, usage printed"
  else
    bad "panes --help with no tmux: rc=$rc: $(head -n 2 "$tmp/ph")"
  fi
fi

# cmd_chat needs a live tmux to run; assert on the prompt construction itself.
# Readline counts every prompt byte toward the line width unless non-printing
# runs are bracketed by \001 ... \002; unguarded colour codes misplace the
# cursor and wrap long input over the prompt.
prompts=$(grep -nE '^ *prompt=' "$cli")
if [[ -z "$prompts" ]]; then
  bad "no chat prompt construction found (vacuous)"
elif grep -nE '^ *prompt=' "$cli" | grep -vq '_cq_rl_prompt'; then
  bad "chat prompt built without readline guards: $prompts"
else
  ok "chat prompt is built through the readline-guarded helper"
fi
guarded=$(env NO_COLOR= bash -c 'source "$1"; C_SENDER=$'"'"'\e[33m'"'"' C_RST=$'"'"'\e[0m'"'"' G_PROMPT=">"; _cq_rl_prompt me' _ "$cli" 2>/dev/null | od -An -c | tr -s ' ')
if [[ "$guarded" == *'001 033'* && "$guarded" == *'002'* ]]; then
  ok "_cq_rl_prompt brackets colour codes with \\001/\\002"
else
  bad "_cq_rl_prompt output not guarded: $guarded"
fi

"${fx[@]}" NO_COLOR=1 LANG=en_US.UTF-8 "$cli" peek '#a11y' >"$tmp/s1" 2>&1
"${fx[@]}" NO_COLOR=1 LANG=en_US.UTF-8 "$cli" inbox --peek >"$tmp/s2" 2>&1
p_sep=$(grep 'hi @a11y-reader' "$tmp/s1" | grep -oE ' (»|→) ' | head -n 1)
i_sep=$(grep 'hi @a11y-reader' "$tmp/s2" | grep -oE ' (»|→) ' | head -n 1)
if [[ -n "$p_sep" && "$p_sep" == "$i_sep" ]]; then
  ok "peek and inbox share one separator ('$p_sep')"
else
  bad "separators differ: peek '$p_sep' vs inbox '$i_sep'"
fi

printf '\nprobe-terminal-a11y: %d ok, %d failed\n' "$pass" "$failn"
(( failn == 0 ))
