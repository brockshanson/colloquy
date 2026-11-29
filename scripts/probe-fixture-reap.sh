#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
tools=(pgrep ps)
if [[ $(uname -s) == Linux ]]; then tools+=(python3); else tools+=(lsof); fi
for tool in "${tools[@]}"; do
  command -v "$tool" >/dev/null || {
    printf 'probe-fixture-reap: missing required tool: %s\n' "$tool" >&2
    exit 2
  }
done
cq_require_loopback probe-fixture-reap
daemon="$repo_root/bin/colloquyd"
leash="$repo_root/scripts/fixture-leash.py"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-fixture-reap.XXXXXX")
survivors=()
cleanup() {
  local p
  for p in "${survivors[@]+"${survivors[@]}"}"; do kill -9 "$p" 2>/dev/null; done
  rm -rf "$tmp"
}
trap cleanup EXIT
fails=0 checks=0
pass() { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
fail() { fails=$((fails + 1)); printf '  FAIL %s\n' "$*" >&2; }

denv=(env -u COLLOQUY_HTTP -u COLLOQUY_HOME -u COLLOQUY_HTTP_READS
      COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT=0 COLLOQUY_SOCKET= COLLOQUY_LOG_FILE=)

descendants() {
  local c
  for c in $(pgrep -P "$1"); do echo "$c"; descendants "$c"; done
}
is_listening() {
  if [[ $(uname -s) != Linux ]]; then
    lsof -a -nP -p "$1" -iTCP -sTCP:LISTEN >/dev/null 2>&1
    return
  fi
  python3 -I - "$1" <<'PYLISTEN'
import os
from pathlib import Path
import sys

proc = Path("/proc") / sys.argv[1]
try:
    with (proc / "net/tcp").open() as tcp:
        next(tcp)
        listeners = {f"socket:[{cols[9]}]" for cols in map(str.split, tcp) if cols[3] == "0A"}
    for fd in (proc / "fd").iterdir():
        try:
            if os.readlink(fd) in listeners:
                sys.exit(0)
        except FileNotFoundError:
            continue
except FileNotFoundError:
    pass
sys.exit(1)
PYLISTEN
}
daemon_pid() {
  # Found by walking the spawner's process tree for a colloquyd command line,
  # so the check does not depend on the leash being there to report it.
  local _ c
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 20 ))"); do
    for c in "$1" $(descendants "$1"); do
      if ps -o command= -p "$c" 2>/dev/null | grep -q 'bin/colloquyd$' \
        && is_listening "$c"; then
        echo "$c"; return 0
      fi
    done
    sleep 0.05
  done
  return 1
}
gone_within() {
  local _
  for _ in $(seq 1 $(($2 * 10))); do
    kill -0 "$1" 2>/dev/null || return 0
    sleep 0.1
  done
  return 1
}
spawner() {
  local dir="$tmp/$1" spid dpid
  mkdir -p "$dir"
  printf '%s\n' "$3" >"$dir/spawn.sh"
  bash "$dir/spawn.sh" "$dir" "$daemon" "$leash" "$repo_root" >"$dir/out" 2>&1 &
  spid=$!
  if ! dpid=$(daemon_pid "$spid"); then
    kill -9 "$spid" 2>/dev/null
    echo "no-daemon"; return
  fi
  kill -s "$2" "$spid" 2>/dev/null
  wait "$spid" 2>/dev/null
  echo "$dpid"
}

echo "== 0. positive control: a bare backgrounded daemon survives SIGKILL of its spawner =="
d=$(spawner bare KILL '
dir=$1 daemon=$2
COLLOQUY_DB="$dir/s.db" COLLOQUY_LOG_FILE="$dir/d.log" '"${denv[*]}"' "$daemon" >/dev/null 2>&1 &
sleep 60')
if [[ "$d" == no-daemon ]]; then
  fail "positive control: the bare daemon never started"
elif gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then
  fail "positive control: the bare daemon died with its spawner, so this probe cannot see a survivor"
else
  survivors+=("$d"); pass "positive control: bare daemon $d survived its SIGKILLed spawner"
fi

lib_body='
dir=$1 root=$4
. "$root/scripts/lib-fixture-daemon.sh"
trap fixture_daemon_stop EXIT
trap "exit 130" INT TERM
fixture_daemon_start "$dir/fx" "$root/bin/colloquy" "$root/bin/colloquyd" || exit 1
sleep 60 & wait $!'
echo "== 1. lib-fixture-daemon.sh, spawner SIGKILLed =="
d=$(spawner lib-kill KILL "$lib_body")
if [[ "$d" == no-daemon ]]; then fail "case 1: daemon never started"
elif gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then pass "SIGKILL of the spawner took daemon $d with it"
else survivors+=("$d"); fail "daemon $d survived a SIGKILLed spawner"; fi

echo "== 2. lib-fixture-daemon.sh, spawner SIGTERMed (trap path) =="
d=$(spawner lib-term TERM "$lib_body")
if [[ "$d" == no-daemon ]]; then fail "case 2: daemon never started"
elif gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then pass "SIGTERM of the spawner stopped daemon $d"
else survivors+=("$d"); fail "daemon $d survived a SIGTERMed spawner"; fi

echo "== 3. \$! is the daemon itself: TERM and KILL of it stop it =="
# The pid a spawner holds must be the daemon itself, not a leash process
# standing in front of it — a leash implemented as a parent process would
# be the one SIGKILLed, orphaning the daemon it was supposed to protect.
for sig in TERM KILL; do
  mkdir -p "$tmp/bang-$sig"
  "${denv[@]}" COLLOQUY_DB="$tmp/bang-$sig/s.db" COLLOQUY_LOG_FILE="$tmp/bang-$sig/d.log" \
    python3 "$leash" -- "$daemon" >/dev/null 2>&1 &
  lp=$!
  if d=$(daemon_pid "$lp"); then
    [[ "$d" == "$lp" ]] && pass "SIG$sig case: \$! ($lp) is the listening daemon" \
      || fail "SIG$sig case: the listening daemon is $d, not \$! ($lp)"
    kill -s "$sig" "$lp"; wait "$lp" 2>/dev/null; rc=$?
    if gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then pass "kill -$sig \$! stopped daemon $d (rc $rc)"
    else survivors+=("$d"); fail "kill -$sig \$! left daemon $d running"; fi
    if [[ "$sig" == TERM ]]; then
      [[ "$rc" == 0 ]] && pass "rc is the daemon's own clean SIGTERM exit (0)" \
        || fail "rc after kill \$! was $rc, not the daemon's 0"
    fi
  else
    kill -9 "$lp" 2>/dev/null; fail "SIG$sig case: daemon never started"
  fi
done

py_body='
import os, subprocess, sys, time
dir, daemon, leash = sys.argv[1], sys.argv[2], sys.argv[3]
env = {k: v for k, v in os.environ.items() if not k.startswith("COLLOQUY_")}
env.update(COLLOQUY_DB=dir + "/s.db", COLLOQUY_LOG_FILE=dir + "/d.log",
           COLLOQUY_HTTP_HOST="127.0.0.1", COLLOQUY_HTTP_PORT="0")
p = subprocess.Popen([sys.executable, leash, "--", daemon], env=env,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    time.sleep(60)
finally:
    p.terminate()'
pyspawn() {
  local dir="$tmp/$1" spid dpid
  mkdir -p "$dir"
  printf '%s\n' "$py_body" >"$dir/spawn.py"
  python3 "$dir/spawn.py" "$dir" "$daemon" "$leash" >"$dir/out" 2>&1 &
  spid=$!
  if ! dpid=$(daemon_pid "$spid"); then kill -9 "$spid" 2>/dev/null; echo no-daemon; return; fi
  kill -s "$2" "$spid"; wait "$spid" 2>/dev/null
  echo "$dpid"
}
echo "== 4. python spawner through the leash, SIGKILLed =="
d=$(pyspawn py-kill KILL)
if [[ "$d" == no-daemon ]]; then fail "case 4: daemon never started"
elif gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then pass "SIGKILL of the python spawner took daemon $d with it"
else survivors+=("$d"); fail "daemon $d survived a SIGKILLed python spawner"; fi

echo "== 5. python spawner through the leash, SIGTERMed (no finally) =="
d=$(pyspawn py-term TERM)
if [[ "$d" == no-daemon ]]; then fail "case 5: daemon never started"
elif gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then pass "SIGTERM of the python spawner took daemon $d with it"
else survivors+=("$d"); fail "daemon $d survived a SIGTERMed python spawner"; fi

echo "== 6. no watcher outlives its daemon =="
sleep 1
w=$(pgrep -f "fixture-leash.py -- $daemon" | grep -v "^$$\$" || true)
for p in "${survivors[@]+"${survivors[@]}"}"; do kill -9 "$p" 2>/dev/null; done
[[ -z "$w" ]] && pass "no fixture-leash watcher left running" \
  || fail "watcher process(es) still running: $(echo $w)"

echo "== 7. manual fixture keeps the store path and does not open the ambient log =="
manual="$tmp/manual"
mkdir -p "$manual"
printf 'ambient log marker\n' >"$manual/expected-log"
cp -f "$manual/expected-log" "$manual/ambient-log"
manual_fixture="$repo_root/scripts/with-fixture.sh"
if "${denv[@]}" TMPDIR="$manual" COLLOQUY_SOCKET= COLLOQUY_LOG_FILE="$manual/ambient-log" \
    "$manual_fixture" --daemon -- bash -c '
      [[ "$COLLOQUY_DB" == "$COLLOQUY_HOME/messages.db" &&
         "$COLLOQUY_HTTP" == "$COLLOQUY_FIXTURE_HTTP" &&
         -f "$COLLOQUY_DB" ]]
    ' >"$manual/setup" 2>&1 &&
    cmp -s "$manual/expected-log" "$manual/ambient-log"; then
  pass "manual fixture retains its private store path and leaves the ambient log unchanged"
else
  fail "manual fixture changed the ambient daemon log or did not use its private store"
fi

echo "== 8. manual fixture overrides ambient Unix socket destination and reaps on SIGKILL =="
"${denv[@]}" TMPDIR="$manual" COLLOQUY_SOCKET="$manual/sock" COLLOQUY_LOG_FILE= \
  "$manual_fixture" --daemon -- bash -c '
    printf ready >"$1"
    parent=$PPID
    while kill -0 "$parent" 2>/dev/null; do sleep .05; done
  ' _ "$manual/ready" >"$manual/reap" 2>&1 &
mpid=$!
if d=$(daemon_pid "$mpid"); then
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 20 ))"); do
    [[ -s "$manual/ready" ]] && break
    sleep .05
  done
  if [[ -s "$manual/ready" && ! -S "$manual/sock" ]]; then
    pass "manual fixture listened over TCP and ignored the ambient Unix socket"
  else
    fail "manual fixture did not run its child with an isolated TCP listener"
  fi
  kill -KILL "$mpid" 2>/dev/null
  wait "$mpid" 2>/dev/null
  if gone_within "$d" "$(( 3 + ${CQ_PROBE_SLACK:-3} ))"; then
    pass "manual fixture daemon exited after the wrapper was SIGKILLed"
  else
    survivors+=("$d"); fail "manual fixture left its daemon running after SIGKILL"
  fi
else
  for child in $(descendants "$mpid"); do
    if ps -o command= -p "$child" 2>/dev/null | grep -q 'bin/colloquyd$'; then
      kill -TERM "$child" 2>/dev/null
    fi
  done
  kill -KILL "$mpid" 2>/dev/null
  wait "$mpid" 2>/dev/null
  fail "manual fixture never started its TCP daemon with an ambient Unix socket set"
fi


if ((fails)); then
  echo "probe-fixture-reap: FAIL — $fails failure(s), $checks passed" >&2
  exit 1
fi
echo "probe-fixture-reap: ok — $checks checks"
