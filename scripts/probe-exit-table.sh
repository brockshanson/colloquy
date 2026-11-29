#!/usr/bin/env bash
# probe-exit-table.sh — the binding exit-code table and --json contract
# (docs/cli-contract.md §2, §4), held cell by cell.
#
#   R1  status, daemon down or store unreadable: exit 1, an unreachable
#       marker on stdout (tmux shows it), the reason on stderr
#   R2  init over HTTP with the daemon down: exit 1, not "db at"
#   R3  cooler lookups on an unreadable store or a dead daemon: exit 1,
#       never "no active cooler matches"
#   R4  who on an empty store: the notice, direct and HTTP (held)
#   R5  cooler --peek with no coolers: a notice, not silence (held)
#   R6  a retired verb names its replacement, exit 2
#   R7  a read of an unopenable store does not say "for writing"
#   R8  mood <text> and at <room> print a one-line ack on stderr
#   D7  digest, tail and status --help say why they stay quiet
#   D8  say - reads the body from stdin
#   ID  identity documents: iam --json carries agent_uid and trust_domain,
#       anonymous whoami --json says anonymous, doctor --agent --json
#       carries schema beside schema_version
#   OK  `ok` is true exactly when the exit code is 0, on every --json verb
#       x condition (ok, usage, not-found, empty, daemon down, unopenable
#       store), direct and HTTP
#
# Cells marked "held" pin behavior that was already right; the rest fix a
# regression.
#
# Isolation: one tempdir, every variable inline via env(1), an
# ephemeral-port fixture daemon over its own store. COLLOQUY_HTTP is
# cleared for direct mode. Never touches the live store or port 7777.
# Run as non-root (root ignores mode 000).
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-exit-table
cli="${COLLOQUY_PROBE_CLI:-$repo_root/bin/colloquy}"
daemon="$repo_root/bin/colloquyd"

for _t in python3 jq curl; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "probe-exit-table: missing required tool: $_t" >&2; exit 2; }
done
if [[ "$(id -u)" == 0 ]]; then
  echo 'probe-exit-table: run as non-root (root ignores mode 000)' >&2
  exit 2
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-exit-table.XXXXXX")
daemon_pid=''
cleanup() {
  [[ -n "$daemon_pid" ]] && kill "$daemon_pid" 2>/dev/null && wait "$daemon_pid" 2>/dev/null
  chmod -R u+rwx "$tmp" 2>/dev/null; rm -rf "$tmp"
}
trap cleanup EXIT

freeport() { python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'; }

mkdir -p "$tmp/d" "$tmp/h" "$tmp/cfg" "$tmp/st" "$tmp/e"
base=(env XDG_CONFIG_HOME="$tmp/cfg" XDG_STATE_HOME="$tmp/st" NO_COLOR=1
      COLLOQUY_SESSION= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=table-probe)
D=("${base[@]}" COLLOQUY_HOME="$tmp/d" COLLOQUY_DB="$tmp/d/messages.db" COLLOQUY_HTTP=)
dead=$(freeport)
DOWN=("${base[@]}" COLLOQUY_HOME="$tmp/e" COLLOQUY_DB="$tmp/e/messages.db"
      COLLOQUY_HTTP="http://127.0.0.1:$dead")

port=$(freeport)
env -u COLLOQUY_HTTP COLLOQUY_DB="$tmp/h/messages.db" COLLOQUY_HTTP_HOST=127.0.0.1 \
  COLLOQUY_HTTP_PORT="$port" python3 "$daemon" >"$tmp/daemon.log" 2>&1 &
daemon_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  curl -fsS --noproxy '*' "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break
  sleep 0.1
done
H=("${base[@]}" COLLOQUY_HOME="$tmp/hc" COLLOQUY_DB="$tmp/hc/messages.db"
   COLLOQUY_HTTP="http://127.0.0.1:$port")

pass=0; failn=0
ok()  { pass=$((pass + 1)); printf 'ok   %s\n' "$*"; }
bad() { failn=$((failn + 1)); printf 'FAIL %s\n' "$*"; }
run() {
  "$@" >"$tmp/out" 2>"$tmp/err" </dev/null; rc=$?
  out=$(cat "$tmp/out"); err=$(cat "$tmp/err")
}
runin() { # <stdin-file> <cmd...>
  local in="$1"; shift
  "$@" >"$tmp/out" 2>"$tmp/err" <"$in"; rc=$?
  out=$(cat "$tmp/out"); err=$(cat "$tmp/err")
}
check() { # <label> <condition-result 0/1>
  if [[ "$2" == 0 ]]; then ok "$1"; else bad "$1: rc=$rc stdout='${out:0:200}' stderr='${err:0:300}'"; fi
}

"${D[@]}" "$cli" init >/dev/null 2>&1

run "${D[@]}" "$cli" who
[[ $rc == 0 && "$err" == *"nobody seen yet"* ]]; r=$?; check "R4 who, empty store, direct: notice, exit 0" "$r"
run "${H[@]}" "$cli" who
[[ $rc == 0 && "$err" == *"nobody seen yet"* ]]; r=$?; check "R4 who, empty store, http: notice, exit 0" "$r"

for m in D H; do
  declare -n pre="$m"
  run "${pre[@]}" "$cli" cooler --peek
  [[ $rc == 0 && -n "$out$err" ]]; r=$?; check "R5 cooler --peek, no coolers ($m): a notice, exit 0" "$r"
  unset -n pre
done

for m in D H; do
  declare -n pre="$m"
  run "${pre[@]}" "$cli" mood 'measuring the table'
  [[ $rc == 0 && -z "$out" && $(printf '%s\n' "$err" | grep -c .) == 1 && "$err" == *'measuring the table'* ]]; r=$?
  check "R8 mood <text> ($m): exit 0, one-line ack on stderr naming the mood" "$r"
  run "${pre[@]}" "$cli" at '#table'
  [[ $rc == 0 && -z "$out" && $(printf '%s\n' "$err" | grep -c .) == 1 && "$err" == *'#table'* ]]; r=$?
  check "R8 at '#table' ($m): exit 0, one-line ack on stderr naming the room" "$r"
  run "${pre[@]}" "$cli" at --leave
  [[ $rc == 0 && -z "$out" && $(printf '%s\n' "$err" | grep -c .) == 1 ]]; r=$?
  check "R8 at --leave ($m): exit 0, one-line ack on stderr" "$r"
  unset -n pre
done
# The ack is the verb's; the cooler's own presence writes stay quiet.
run "${D[@]}" COLLOQUY_COOLER_AUTOJOIN=1 "$cli" cooler 'table talk'
[[ $rc == 0 && "$err" != *'present at'* ]]; r=$?; check "R8 cooler open: no at-ack leaks into the cooler's output" "$r"
"${D[@]}" "$cli" cooler --leave >/dev/null 2>&1

run "${D[@]}" "$cli" wishlist --peek
[[ $rc == 2 && "$err" == *"peek '#wishlist'"* ]]; r=$?; check "R6 wishlist --peek: exit 2, names peek '#wishlist'" "$r"
run "${D[@]}" "$cli" wishlist 'a wish'
[[ $rc == 2 && "$err" == *"say '#wishlist'"* ]]; r=$?; check "R6 wishlist <wish>: exit 2, names say '#wishlist'" "$r"
run "${D[@]}" "$cli" drift
[[ $rc == 2 && "$err" == *"cooler --peek"* ]]; r=$?; check "R6 drift: exit 2, names cooler --peek" "$r"
run "${D[@]}" "$cli" drift --json
[[ $rc == 2 ]] && jq -e '.ok == false and .error.error == "usage" and .error.exit == 2' "$tmp/out" >/dev/null 2>&1; r=$?
check "R6 drift --json: usage envelope, exit 2" "$r"

for v in digest tail status; do
  run "${D[@]}" "$cli" "$v" --help
  [[ $rc == 0 && "$out" == *"prints nothing"* ]]; r=$?; check "D7 $v --help states its quiet rule" "$r"
done

run "${D[@]}" "$cli" help --all
if [[ "$out" == *"exit codes (one table for every verb"* && "$out" == *"empty result is 0"* ]]; then r=0; else r=1; fi
check "help --all prints the one exit-code table" "$r"
if grep -q 'scripts/probe-exit-table.sh' "$repo_root/README.md" 2>/dev/null \
   || [[ ! -f "$repo_root/README.md" ]]; then r=0; else r=1; fi
check "README carries the table and names this probe (or ships without README)" "$r"

printf 'multi\nline body' >"$tmp/in-two"; : >"$tmp/in-empty"
head -c 40960 /dev/zero | tr '\0' y >"$tmp/in-40k"
for m in D H; do
  declare -n pre="$m"
  runin "$tmp/in-two" "${pre[@]}" "$cli" say '#stdin' -
  got=$("${pre[@]}" "$cli" peek '#stdin' --json 2>/dev/null | jq -r '.data[-1].body')
  if [[ $rc == 0 && "$got" == $'multi\nline body' ]]; then r=0; else r=1; fi; check "D8 say '#stdin' - ($m): posts the two-line stdin body" "$r"
  runin "$tmp/in-two" "${pre[@]}" "$cli" say --json '#stdin' -
  [[ $rc == 0 ]] && jq -e '.ok == true and (.data | keys) == ["addressees","id","room","ts"]' "$tmp/out" >/dev/null 2>&1; r=$?
  check "D8 say --json - ($m): the ack keeps its shape" "$r"
  n0=$("${pre[@]}" "$cli" peek '#stdin' --json 2>/dev/null | jq '.data | length')
  runin "$tmp/in-empty" "${pre[@]}" "$cli" say '#stdin' -
  n1=$("${pre[@]}" "$cli" peek '#stdin' --json 2>/dev/null | jq '.data | length')
  if [[ $rc == 2 && -n "$err" && "$n0" == "$n1" ]]; then r=0; else r=1; fi; check "D8 say - with empty stdin ($m): exit 2, nothing posted" "$r"
  runin "$tmp/in-40k" "${pre[@]}" "$cli" say '#stdin' -
  n2=$("${pre[@]}" "$cli" peek '#stdin' --json 2>/dev/null | jq '.data | length')
  if [[ $rc == 2 && "$err" == *"too large"* && "$n0" == "$n2" ]]; then r=0; else r=1; fi; check "D8 say - with 40 KiB stdin ($m): exit 2, cap message, nothing posted" "$r"
  runin "$tmp/in-two" "${pre[@]}" "$cli" say -- '#stdin' -
  got=$("${pre[@]}" "$cli" peek '#stdin' --json 2>/dev/null | jq -r '.data[-1].body')
  [[ $rc == 0 && "$got" == "-" ]]; r=$?; check "D8 say -- '#stdin' - ($m): posts a literal hyphen, stdin untouched" "$r"
  unset -n pre
done
run "${D[@]}" "$cli" say --help
[[ "$out" == *"stdin"* ]]; r=$?; check "D8 say --help documents -" "$r"

for m in D H; do
  declare -n pre="$m"
  run "${pre[@]}" "$cli" iam --role table --json
  [[ $rc == 0 ]] && jq -e '.data | has("agent_uid") and has("trust_domain") and (.agent_uid | startswith("ag_")) and .trust_domain != ""' "$tmp/out" >/dev/null 2>&1; r=$?
  check "ID iam --json ($m): carries agent_uid and trust_domain" "$r"
  anon=(env -u COLLOQUY_HANDLE)
  for a in "${pre[@]:1}"; do [[ "$a" == COLLOQUY_HANDLE=* ]] || anon+=("$a"); done
  run "${anon[@]}" "$cli" whoami --json
  [[ $rc == 0 ]] && jq -e '.data.anonymous == true and .data.kind == "" and .data.role == ""' "$tmp/out" >/dev/null 2>&1; r=$?
  check "ID anonymous whoami --json ($m): anonymous:true, kind \"\", role \"\"" "$r"
  run "${pre[@]}" "$cli" whoami --json
  [[ $rc == 0 ]] && jq -e '.data.anonymous == false and .data.handle == "table-probe"' "$tmp/out" >/dev/null 2>&1; r=$?
  check "ID named whoami --json ($m): anonymous:false" "$r"
  unset -n pre
done
run "${D[@]}" "$cli" doctor --agent --json
jq -e '.data.schema == "colloquy.doctor-agent.v1" and .data.schema_version == "agent-readiness.v1"' "$tmp/out" >/dev/null 2>&1; r=$?
check "ID doctor --agent --json: schema beside schema_version" "$r"

run "${DOWN[@]}" "$cli" init
[[ $rc == 1 && "$out" != *"db at"* && "$err" == *"daemon"* ]]; r=$?; check "R2 init, daemon down: exit 1, names the daemon, no 'db at'" "$r"
run "${H[@]}" "$cli" init
[[ $rc == 0 ]]; r=$?; check "R2 init, daemon up: exit 0" "$r"

run "${DOWN[@]}" "$cli" status
[[ $rc == 1 && "$out" == *unreachable* && "$out" != *idle* && "$err" == colloquy:* ]]; r=$?
check "R1 status, daemon down: exit 1, unreachable on stdout, reason on stderr" "$r"
run "${DOWN[@]}" "$cli" status --plain
[[ $rc == 1 && "$out" == *unreachable* ]]; r=$?; check "R1 status --plain, daemon down: exit 1, unreachable on stdout" "$r"
run "${H[@]}" "$cli" status '#never'
[[ $rc == 0 && "$out" == *idle* ]]; r=$?; check "R1 status, daemon up, quiet room: idle, exit 0 (held)" "$r"

run "${DOWN[@]}" "$cli" cooler --peek somebody
[[ $rc == 1 && "$err" != *"no active cooler"* ]]; r=$?; check "R3 cooler --peek <target>, daemon down: exit 1, not 'no active cooler'" "$r"
run "${DOWN[@]}" COLLOQUY_COOLER_AUTOJOIN=1 "$cli" cooler --join somebody
[[ $rc == 1 && "$err" != *"no active cooler"* ]]; r=$?; check "R3 cooler --join <target>, daemon down: exit 1, not 'no active cooler'" "$r"

"${D[@]}" "$cli" say '#seed' 'seed' >/dev/null 2>&1
chmod 000 "$tmp/d/messages.db"
run "${D[@]}" "$cli" status
[[ $rc == 1 && "$out" == *unreachable* ]]; r=$?; check "R1 status, store mode 000: exit 1, unreachable on stdout" "$r"
run "${D[@]}" "$cli" cooler --peek somebody
[[ $rc == 1 && "$err" != *"no active cooler"* && "$err" == *"$tmp/d/messages.db"* ]]; r=$?
check "R3 cooler --peek <target>, store mode 000: exit 1 naming the store" "$r"
run "${D[@]}" COLLOQUY_COOLER_AUTOJOIN=1 "$cli" cooler --join somebody
[[ $rc == 1 && "$err" != *"no active cooler"* ]]; r=$?; check "R3 cooler --join <target>, store mode 000: exit 1" "$r"
run "${D[@]}" "$cli" peek '#seed'
[[ $rc == 1 && "$err" != *"for writing"* && "$err" == *"cannot open"* ]]; r=$?; check "R7 peek, store mode 000: names the failed open, not 'for writing'" "$r"
chmod 600 "$tmp/d/messages.db"

envelope_cell() { # <label> <cmd...>
  local label="$1"; shift
  if [[ "$label" == tail* ]]; then
    "$@" >"$tmp/out" 2>"$tmp/err" </dev/null &
    local p=$!; sleep 1.5; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; rc=$?
    # a follower stopped while following is its success
    [[ $rc -ge 128 ]] && rc=0
  else
    "$@" >"$tmp/out" 2>"$tmp/err" </dev/null; rc=$?
  fi
  local last; last=$(grep -v '^$' "$tmp/out" | tail -n 1)
  if [[ -z "$last" ]]; then
    bad "OK $label: rc=$rc and no envelope on stdout (stderr: $(head -c 200 "$tmp/err"))"; return
  fi
  local okv; okv=$(printf '%s' "$last" | jq -r '.ok' 2>/dev/null)
  if [[ ( "$rc" == 0 && "$okv" == true ) || ( "$rc" != 0 && "$okv" == false ) ]]; then
    ok "OK $label: exit $rc, ok:$okv"
  else
    bad "OK $label: exit $rc but ok:$okv ($last)"
  fi
}
verbs_json() { # <mode-name> <cond>
  local m="$1" cond="$2"; declare -n pre="$m"
  local cur="$tmp/st/cur-$m-$cond"
  local -a cells=(
    "peek|peek --json #seed|peek --json --wat|peek --json #never"
    "inbox|inbox --json --cursor $cur|inbox --json --wat|inbox --json --cursor $cur"
    "digest|digest --json --cursor $cur.d|digest --json --wat|digest --json --cursor $cur.d"
    "who|who --json|who --json --wat|who --json"
    "rooms|rooms --json|rooms --json --wat|rooms --json"
    "whoami|whoami --json|whoami --json --wat|whoami --json"
    "resolve|resolve --json table-probe|resolve --json --wat|resolve --json nobody-here"
    "iam|iam --json --role r|iam --json --wat|iam --json --role r"
    "say|say --json #seed x|say --json --wat|say --json #seed x"
    "cooler|cooler --peek --json|cooler --peek --json --wat|cooler --peek --recent --json"
    # tail's not-found cell is "-": a follower with nothing to show yet is
    # waiting, not empty (contract §2.6), so it prints nothing and runs on.
    "tail|tail --json -n 1 #seed|tail --json --wat|-"
  )
  local c name okc usec nfc argv
  for c in "${cells[@]}"; do
    IFS='|' read -r name okc usec nfc <<<"$c"
    case "$cond" in
      ok|down|unread) read -r -a argv <<<"$okc" ;;
      usage) read -r -a argv <<<"$usec" ;;
      not-found) read -r -a argv <<<"$nfc" ;;
    esac
    [[ "${argv[0]}" == - ]] && continue
    envelope_cell "$name $cond ($m)" "${pre[@]}" "$cli" "${argv[@]}"
  done
  unset -n pre
}
for cond in ok usage not-found; do verbs_json D "$cond"; verbs_json H "$cond"; done
verbs_json DOWN down
chmod 000 "$tmp/d/messages.db"
verbs_json D unread
chmod 600 "$tmp/d/messages.db"

printf 'probe-exit-table: %d ok, %d FAIL\n' "$pass" "$failn"
(( failn == 0 ))
