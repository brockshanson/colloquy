#!/usr/bin/env bash
set -uo pipefail

for _t in python3 curl jq; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_t" >&2; exit 2; }
done

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="${CQ_PROBE_CLI:-$repo_root/bin/colloquy}"
daemon="${CQ_PROBE_DAEMON:-$repo_root/bin/colloquyd}"
root=$(mktemp -d "${TMPDIR:-/tmp}/cqsock.XXXXXX")
chmod 700 "$root"
pids=()
fails=0

cleanup() {
  local p
  for p in "${pids[@]+"${pids[@]}"}"; do
    kill "$p" 2>/dev/null && wait "$p" 2>/dev/null
  done
  rm -rf "$root"
}
trap cleanup EXIT

cell() {
  printf '%-4s %s\n' "$1" "$2"
  [[ "$1" == FAIL ]] && fails=$((fails + 1))
  return 0
}
mode() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null || echo missing
}

base_env=(
  HOME="$root/home" XDG_DATA_HOME="$root/xdg" XDG_CONFIG_HOME="$root/config"
  XDG_STATE_HOME="$root/state" XDG_RUNTIME_DIR= COLLOQUY_HOME=
  COLLOQUY_DB="$root/store/messages.db" COLLOQUY_HTTP_READS=
  COLLOQUY_TRUST_DOMAIN= COLLOQUY_FIXTURE_ROOT= COLLOQUY_FIXTURE_HTTP=
)
mkdir -p "$root/home" "$root/config"

start_daemon() {
  local log=$1; shift
  env "${base_env[@]}" COLLOQUY_HTTP= "$@" python3 "$daemon" >"$log" 2>&1 &
  pids+=("$!")
  last_pid=$!
}
start_wait=${CQ_PROBE_START_WAIT:-30}
wait_for() {
  local deadline=$((SECONDS + start_wait))
  while (( SECONDS < deadline )); do
    eval "$1" && return 0
    kill -0 "$last_pid" 2>/dev/null || return 1
    sleep 0.1
  done
  eval "$1"
}
why_not_started() {
  local log=$1 state rc
  if kill -0 "$last_pid" 2>/dev/null; then
    state="still running after ${start_wait}s (CQ_PROBE_START_WAIT)"
  else
    wait "$last_pid" 2>/dev/null; rc=$?
    state="exited with status $rc"
  fi
  printf 'daemon %s; its log:\n' "$state"
  sed 's/^/    | /' "$log" 2>/dev/null | tail -20
}
cq() {
  local http=$1; shift
  env "${base_env[@]}" COLLOQUY_HTTP="$http" COLLOQUY_HANDLE=sock-probe "$cli" "$@"
}

sock="$root/run/colloquyd.sock"
start_daemon "$root/d1.log" COLLOQUY_SOCKET="$sock"
d1=$last_pid
if wait_for '[[ -S "$sock" ]]'; then
  cell PASS "COLLOQUY_SOCKET: the daemon listens on a socket file"
else
  cell FAIL "COLLOQUY_SOCKET: no socket at $sock"
  why_not_started "$root/d1.log"
fi
[[ "$(mode "$sock")" == 600 ]] && cell PASS "socket is 0600" \
  || cell FAIL "socket mode is $(mode "$sock"), want 600"
[[ "$(mode "$root/run")" == 700 ]] && cell PASS "socket directory is created 0700" \
  || cell FAIL "socket directory mode is $(mode "$root/run"), want 700"

U="unix:$sock"
if cq "$U" say '#sock' 'over the socket' >/dev/null 2>"$root/say.err"; then
  cell PASS "python client: say over unix:"
else
  cell FAIL "python client: say over unix: failed ($(head -2 "$root/say.err"))"
fi
if [[ "$(cq "$U" peek '#sock' --json 2>/dev/null | jq -r '.data[0].body')" == 'over the socket' ]]; then
  cell PASS "python client: peek over unix: reads it back"
else
  cell FAIL "python client: peek over unix: did not return the note"
fi
doctor_out=$(cq "$U" doctor 2>&1)
if grep -q 'http daemon:  reachable' <<<"$doctor_out"; then
  cell PASS "bash client: doctor reaches the daemon over the socket (curl --unix-socket)"
else
  cell FAIL "bash client: doctor did not reach the daemon over the socket"
fi
if env "${base_env[@]}" COLLOQUY_HTTP="unix:relative.sock" COLLOQUY_HANDLE=sock-probe "$cli" peek >/dev/null 2>&1; then
  cell FAIL "a relative unix: URL was accepted"
else
  cell PASS "a relative unix: URL is refused"
fi

start_daemon "$root/tcp.log" COLLOQUY_HTTP_PORT=0
tcp_pid=$last_pid
if wait_for 'grep -q "listening on 127.0.0.1:" "$root/tcp.log"'; then
  port=$(sed -n 's/.*listening on 127\.0\.0\.1:\([0-9]*\).*/\1/p' "$root/tcp.log" | head -1)
  T="http://127.0.0.1:$port"
  cq "$T" say '#sock' 'over tcp' >/dev/null 2>&1
  same=1
  for args in "peek --json" "peek #sock --json -n 5" "rooms --json" "who --json" "resolve sock-probe --json"; do
    # shellcheck disable=SC2086
    a=$(cq "$U" $args 2>&1); b=$(cq "$T" $args 2>&1)
    if [[ "$a" != "$b" || -z "$a" ]]; then
      same=0; cell FAIL "parity: '$args' differs between unix: and TCP"
    fi
  done
  (( same )) && cell PASS "parity: peek, rooms, who, resolve are byte-identical over unix: and TCP"
  kill "$tcp_pid" 2>/dev/null; wait "$tcp_pid" 2>/dev/null
else
  cell FAIL "parity: the TCP control daemon did not start"
  why_not_started "$root/tcp.log"
fi

mkdir -p "$root/slowdns"
printf '%s\n' 'import socket, time' \
  'socket.getfqdn = lambda *a, **k: time.sleep(120)' >"$root/slowdns/sitecustomize.py"
start_daemon "$root/slowdns.log" COLLOQUY_HTTP_PORT=0 PYTHONPATH="$root/slowdns"
slow_pid=$last_pid
saved_wait=$start_wait; start_wait=10
if wait_for 'grep -q "listening on 127.0.0.1:" "$root/slowdns.log"'; then
  cell PASS "TCP bind does not wait on reverse DNS (getfqdn stalled 120 s; listening within 10 s)"
else
  cell FAIL "TCP bind waited on reverse DNS: no listening line within 10 s while getfqdn stalls"
  why_not_started "$root/slowdns.log"
fi
start_wait=$saved_wait
kill "$slow_pid" 2>/dev/null; wait "$slow_pid" 2>/dev/null

start_daemon "$root/d2.log" COLLOQUY_SOCKET="$sock"
wait "$last_pid"; rc=$?
if (( rc == 1 )) && grep -q 'already listening' "$root/d2.log"; then
  cell PASS "a live socket is refused (exit 1), not stolen"
else
  cell FAIL "a second daemon on a live socket exited $rc ($(head -1 "$root/d2.log"))"
fi

kill -9 "$d1" 2>/dev/null; wait "$d1" 2>/dev/null
if [[ -S "$sock" ]]; then
  start_daemon "$root/d3.log" COLLOQUY_SOCKET="$sock"
  d3=$last_pid
  if wait_for 'cq "$U" peek --json >/dev/null 2>&1'; then
    cell PASS "a stale socket (daemon killed -9) is replaced on the next start"
  else
    cell FAIL "a stale socket was not replaced"
    why_not_started "$root/d3.log"
  fi
  kill "$d3" 2>/dev/null; wait "$d3" 2>/dev/null
  [[ -e "$sock" ]] && cell FAIL "a clean stop left the socket behind" \
    || cell PASS "a clean stop removes its socket"
else
  cell FAIL "kill -9 left no socket, so the stale case did not run"
fi

refuse() {
  local label=$1 want=$2 path=$3 rc
  start_daemon "$root/refuse.log" COLLOQUY_SOCKET="$path"
  wait "$last_pid"; rc=$?
  if (( rc == want )); then cell PASS "$label is refused (exit $want)"
  else cell FAIL "$label: exit $rc, want $want ($(head -1 "$root/refuse.log"))"; fi
}
mkdir -m 700 "$root/sym"; ln -s "$root/elsewhere.sock" "$root/sym/d.sock"
refuse "a symlinked socket path" 2 "$root/sym/d.sock"
mkdir -m 755 "$root/loose"
refuse "a socket directory open to others (0755)" 2 "$root/loose/d.sock"
mkdir -m 700 "$root/file"; : >"$root/file/d.sock"
refuse "a regular file at the socket path" 2 "$root/file/d.sock"
refuse "a relative socket path" 2 "rel.sock"

if sudo -n true 2>/dev/null && id nobody >/dev/null 2>&1; then
  shared=$(mktemp -d /tmp/cqsock2.XXXXXX)
  chmod 711 "$shared"
  other() { { sudo -n -u nobody curl -sS --max-time 2 --unix-socket "$1" http://localhost/health >/dev/null; } 2>&1; }
  mkdir -m 755 "$shared/open"
  python3 -c '
import os, socket, sys, time
s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); os.chmod(sys.argv[1], 0o666); s.listen(1)
c, _ = s.accept(); time.sleep(0.2); c.close()' "$shared/open/ctl.sock" &
  ctl=$!
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -S "$shared/open/ctl.sock" ]] && break; sleep 0.1; done
  ctl_err=$(other "$shared/open/ctl.sock"); ctl_rc=$?
  kill "$ctl" 2>/dev/null; wait "$ctl" 2>/dev/null
  if (( ctl_rc != 7 )) && [[ "$ctl_err" != *sudo* ]] && ! grep -qi 'not found\|command' <<<"$ctl_err"; then
    cell PASS "2nd-uid control: another account can connect to an open socket (curl exit $ctl_rc, not 7)"
    usock="$shared/run/d.sock"
    start_daemon "$root/d4.log" COLLOQUY_SOCKET="$usock"
    d4=$last_pid
    wait_for '[[ -S "$usock" ]]'
    err=$(other "$usock"); rc=$?
    if (( rc == 7 )) && kill -0 "$d4" 2>/dev/null; then
      cell PASS "2nd-uid: another account is refused at connect (curl exit 7) while the daemon is up"
    else
      cell FAIL "2nd-uid: expected a permission-denied connect failure, got curl exit $rc: $err"
    fi
    kill "$d4" 2>/dev/null; wait "$d4" 2>/dev/null
  else
    cell FAIL "2nd-uid control: another account could not reach even an open socket ($ctl_err), so the refusal below would prove nothing"
  fi
  rm -rf "$shared"
else
  cell SKIP "2nd-uid  no passwordless sudo; run by hand: sudo -u nobody curl --unix-socket <sock> http://localhost/health  (expect: curl exit 7, could not connect to server)"
fi
cell SKIP "ssh-forward  needs an sshd; documented in README Multiple hosts: ssh -N -L /local.sock:/remote.sock host"

if (( fails )); then
  echo "probe-unix-socket: FAIL ($fails)"
  exit 1
fi
echo "probe-unix-socket: OK (0600 socket in a 0700 dir; say/peek/doctor over unix:; TCP parity; live, stale, symlink, loose-dir, non-socket, relative cases)"
