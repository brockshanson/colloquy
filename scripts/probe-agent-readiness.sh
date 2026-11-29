#!/usr/bin/env bash
set -euo pipefail

# ripgrep was an UNDECLARED dependency of this shipped test surface: absent
# from stock Ubuntu 24.04, absent from colloquy's own preflight, and invoked
# here anyway. Worse than the missing dependency was the SHAPE it was invoked
# in — `if rg pat file; then bad; else ok; fi` emits its ok when the scan
# COMMAND fails, not only when the scan finds nothing, so a missing binary
# certifies the property without ever looking. Two defences, deliberately
# redundant because the second cannot reach inside a command substitution:
#   1. the tools are asserted present up front, so absence is fail-closed
#      everywhere, including subshells;
#   2. scan() treats grep's exit >= 2 (a real error, as distinct from exit 1
#      "no match") as FATAL, so a passing branch is reachable only via a
#      scan that actually ran.
# grep is used rather than rg for the same reason lint-packaging.sh was
# converted: it is POSIX and present everywhere. Every pattern here is ERE.
for _scan_tool in grep awk sed; do
  command -v "$_scan_tool" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_scan_tool" >&2; exit 2; }
done

scan() { # grep, but a scan ERROR aborts instead of reading as "clean"
  local rc=0
  grep "$@" || rc=$?
  if (( rc >= 2 )); then
    echo "${0##*/}: FATAL scan error (grep exit $rc): $*" >&2
    exit 1
  fi
  return "$rc"
}


repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-agent-readiness
cli="${COLLOQUY_AGENT_CLI:-$repo_root/bin/colloquy}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-agent-ready.XXXXXX")
daemon_pid=''
partial_pid=''
checks=0

cleanup() {
  local status=$?
  trap - EXIT
  for pid in "$daemon_pid" "$partial_pid"; do
    if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  chmod 0700 "$tmp/readonly-cursor" 2>/dev/null || true
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

fail() { printf 'probe-agent-readiness: FAIL — %s\n' "$*" >&2; exit 1; }
checked() { checks=$((checks + 1)); }
free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}
wait_health() {
  local url="$1" pid="$2"
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    curl -fsS --max-time 1 "$url/health" >/dev/null 2>&1 && return 0
    kill -0 "$pid" 2>/dev/null || return 1
    sleep 0.1
  done
  return 1
}
assert_json() { jq -e . "$1" >/dev/null || fail "$2 is not valid JSON"; checked; }
assert_jq() { local file="$1" expr="$2" label="$3"; jq -e "$expr" "$file" >/dev/null || fail "$label"; checked; }

home="$tmp/home"
config="$tmp/config"
state="$tmp/state"
data="$tmp/data"
cursor="$state/colloquy/digest"
mkdir -p "$home" "$config/vendor" "$cursor"
printf 'do-not-read-or-change\n' >"$config/vendor/tool.json"
printf 'cursor-sentinel\n' >"$cursor/sentinel"

direct=(env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$data" COLLOQUY_HANDLE=codex-readiness COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 NO_COLOR=1)
"${direct[@]}" "$cli" init >/dev/null
"${direct[@]}" "$cli" iam --kind codex --role readiness >/dev/null

db="$data/messages.db"
# init/iam use the normal WAL-mode connection policy.  They have exited before
# this point, so remove their fixture-owned sidecars before establishing the
# passive-doctor baseline below.
rm -f "$db-wal" "$db-shm"
db_before=$(cksum "$db")
vendor_before=$(cksum "$config/vendor/tool.json")
cursor_before=$(cksum "$cursor/sentinel")
[[ ! -e "$db-wal" && ! -e "$db-shm" ]] || fail 'fixture unexpectedly has SQLite sidecars before passive probe'

"${direct[@]}" "$cli" doctor --agent --json >"$tmp/direct.json"
assert_json "$tmp/direct.json" 'healthy direct result'
assert_jq "$tmp/direct.json" '.data | .schema_version == "agent-readiness.v1" and .overall == "PASS" and (.checks | length) == 6 and all(.checks[]; .status == "PASS")' 'healthy direct readiness was not all PASS'
[[ "$(cksum "$db")" == "$db_before" ]] || fail 'passive direct check changed the database'
[[ "$(cksum "$config/vendor/tool.json")" == "$vendor_before" ]] || fail 'passive check changed vendor configuration'
[[ "$(cksum "$cursor/sentinel")" == "$cursor_before" ]] || fail 'passive check changed cursor state'
[[ ! -e "$db-wal" && ! -e "$db-shm" ]] || fail 'passive direct check created SQLite sidecars'
checked

assert_jq "$tmp/direct.json" '.data.checks[] | select(.name == "identity") | .details.registration_checked and .details.registered' 'healthy direct registration was not verified'
wal_db="$tmp/open-wal.db"
cp "$db" "$wal_db"
python3 - "$wal_db" "$tmp" <<'PY' &
from pathlib import Path
import sqlite3, sys, time
db = sqlite3.connect(sys.argv[1])
gate = Path(sys.argv[2])
db.execute("PRAGMA journal_mode=WAL")
db.execute("PRAGMA wal_autocheckpoint=0")
db.execute("UPDATE agents SET handle=? WHERE handle=?", ("wal-only-handle", "codex-readiness"))
db.commit()
(gate / "wal-open").touch()
deadline = time.monotonic() + 20
while not (gate / "wal-done").exists() and time.monotonic() < deadline:
    time.sleep(0.05)
db.close()
PY
wal_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 20 ))"); do [[ -e "$tmp/wal-open" ]] && break; sleep 0.05; done
[[ -s "$wal_db-wal" && -s "$wal_db-shm" ]] || fail 'open WAL fixture did not publish sidecars'
"${direct[@]}" COLLOQUY_DB="$wal_db" "$cli" resolve --json wal-only-handle >"$tmp/wal-resolve.json"
assert_jq "$tmp/wal-resolve.json" '.data.registered == true' 'normal read did not see WAL-only registration'
wal_before=$(cksum "$wal_db" "$wal_db-wal" "$wal_db-shm")
"${direct[@]}" COLLOQUY_DB="$wal_db" "$cli" doctor --agent --handle wal-only-handle --json >"$tmp/wal.json"
assert_jq "$tmp/wal.json" '.data.checks[] | select(.name == "identity") | .status == "WARN" and .details.registration_checked == false and (.summary | contains("WAL"))' 'passive doctor made a definitive registration claim while the WAL was open'
[[ "$(cksum "$wal_db" "$wal_db-wal" "$wal_db-shm")" == "$wal_before" ]] || fail 'passive doctor changed the open database or its sidecars'
touch "$tmp/wal-done"
wait "$wal_pid"
checked

"${direct[@]}" "$cli" doctor --agent >"$tmp/direct.human"
for heading in 'PASS' 'WARN' 'FAIL' 'LIMITATIONS'; do
  scan -Fx "$heading" "$tmp/direct.human" >/dev/null || fail "human output omitted $heading group"
done
checked

port=$(free_port)
url="http://127.0.0.1:$port"
env COLLOQUY_DB="$db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
  "$cli" serve >"$tmp/daemon.log" 2>&1 &
daemon_pid=$!
wait_health "$url" "$daemon_pid" || fail 'isolated daemon did not become healthy'
http=(env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$tmp/http-client" COLLOQUY_HANDLE=codex-readiness COLLOQUY_HTTP="$url" COLLOQUY_HTTP_READS=1 NO_COLOR=1)
"${http[@]}" "$cli" doctor --agent --json >"$tmp/http.json"
assert_jq "$tmp/http.json" '.data | .overall == "PASS" and (.checks[] | select(.name == "transport") | .details.mode == "http" and .status == "PASS") and (.checks[] | select(.name == "identity") | .status == "PASS")' 'healthy HTTP readiness did not match direct semantics'

split=(env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$data" COLLOQUY_HANDLE=codex-readiness COLLOQUY_HTTP="$url" COLLOQUY_HTTP_READS=0 NO_COLOR=1)
"${split[@]}" "$cli" doctor --agent --json >"$tmp/split.json"
assert_jq "$tmp/split.json" '.data | .overall == "PASS" and (.checks[] | select(.name == "transport") | .details.mode == "split" and .details.direct_reachable and .details.http_reachable) and (.limitations | any(contains("same store")))' 'split readiness did not prove and qualify both endpoints'

partial_port=$(free_port)
python3 -c '
import http.server,sys
import socket; socket.getfqdn = lambda name="": name or "localhost"
class H(http.server.BaseHTTPRequestHandler):
 def do_GET(self):
  code=200 if self.path=="/health" else 500
  self.send_response(code); self.end_headers(); self.wfile.write(b"ok\n")
 def log_message(self,*args): pass
http.server.HTTPServer(("127.0.0.1",int(sys.argv[1])),H).serve_forever()
' "$partial_port" >"$tmp/partial.log" 2>&1 &
partial_pid=$!
partial_url="http://127.0.0.1:$partial_port"
wait_health "$partial_url" "$partial_pid" || fail 'partial fixture did not start'
set +e
env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$tmp/partial-client" COLLOQUY_HANDLE=codex-readiness COLLOQUY_HTTP="$partial_url" "$cli" doctor --agent --json >"$tmp/partial.json"
partial_rc=$?
set -e
[[ "$partial_rc" == 1 ]] || fail "partial HTTP check returned $partial_rc instead of 1"
assert_jq "$tmp/partial.json" '.data | .overall == "FAIL" and (.checks[] | select(.name == "transport") | .status == "FAIL" and (.summary | contains("DB read failed")))' 'partial HTTP failure was not distinguished'

dead_port=$(free_port)
set +e
env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$tmp/dead-client" COLLOQUY_HANDLE=codex-readiness COLLOQUY_HTTP="http://127.0.0.1:$dead_port" "$cli" doctor --agent --json >"$tmp/dead.json"
dead_rc=$?
set -e
[[ "$dead_rc" == 1 ]] || fail "unreachable HTTP check returned $dead_rc instead of 1"
assert_jq "$tmp/dead.json" '.data | .overall == "FAIL" and (.checks[] | select(.name == "transport") | .status == "FAIL" and (.summary | contains("unreachable")))' 'unreachable HTTP failure was not distinguished'

mkdir -p "$tmp/readonly-cursor"
chmod 0500 "$tmp/readonly-cursor"
# Root (a CI container's default user) writes through a 0500
# directory, so the "read-only" fixture is not read-only and the case would
# fail for the environment, not the product. Probe the capability itself:
# SKIP with the reason only when a write into the 0500 directory succeeds;
# everywhere it is refused, the case runs. CQ_SIMULATE_ROOT=1 forces the
# SKIP branch so it can be shown firing without root.
readonly_why=''
if [[ -n "${CQ_SIMULATE_ROOT:-}" ]]; then
  readonly_why='simulated by CQ_SIMULATE_ROOT'
elif ( : >"$tmp/readonly-cursor/.write-probe" ) 2>/dev/null; then
  rm -f "$tmp/readonly-cursor/.write-probe"
  readonly_why="a 0500 directory is writable here (uid $(id -u); root ignores mode bits)"
fi
if [[ -n "$readonly_why" ]]; then
  echo "probe-agent-readiness: SKIP read-only cursor case: $readonly_why"
else
  set +e
  "${direct[@]}" "$cli" doctor --agent --json --cursor-dir "$tmp/readonly-cursor" >"$tmp/readonly.json"
  readonly_rc=$?
  set -e
  [[ "$readonly_rc" == 1 ]] || fail 'read-only cursor directory did not fail readiness'
  assert_jq "$tmp/readonly.json" '.data | .overall == "FAIL" and (.checks[] | select(.name == "cursor") | .status == "FAIL")' 'read-only cursor failure was not categorized'
fi

"${direct[@]}" "$cli" doctor --agent --json --artifact "$tmp/absent-optional" >"$tmp/optional.json"
assert_jq "$tmp/optional.json" '.data | .overall == "WARN" and (.checks[] | select(.name == "integration") | .status == "WARN" and (.details.missing | length) == 1)' 'missing optional artifact did not warn with exit 0'

canary="$tmp/COMMAND-MUST-NOT-RUN"
hostile_handle="bad\$(touch $canary)"
hostile_cursor="$tmp/cursor-\$(touch $canary)"
hostile_artifact="$tmp/a"$'\a'";touch $canary"
set +e
"${direct[@]}" "$cli" doctor --agent --json --handle "$hostile_handle" --cursor-dir "$hostile_cursor" --artifact "$hostile_artifact" >"$tmp/hostile.json"
hostile_rc=$?
set -e
[[ "$hostile_rc" == 1 ]] || fail 'hostile handle did not produce documented failure'
assert_json "$tmp/hostile.json" 'hostile-input result'
assert_jq "$tmp/hostile.json" '.data | .overall == "FAIL" and (.checks[] | select(.name == "identity") | .status == "FAIL" and .details.valid == false)' 'hostile identity was not rejected'
[[ ! -e "$canary" ]] || fail 'hostile input executed a shell payload'
[[ ! -e "$hostile_cursor" ]] || fail 'hostile cursor path was created'
checked

stub="$tmp/minimal-path"
mkdir -p "$stub"
for tool in bash realpath dirname tr; do
  tool_path=$(command -v "$tool")
  ln -s "$tool_path" "$stub/$tool"
done
set +e
env -i PATH="$stub" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$tmp/missing-deps" "$cli" doctor --agent --json --handle codex-readiness --cursor-dir "$cursor" >"$tmp/missing.json" 2>"$tmp/missing.err"
missing_rc=$?
set -e
[[ "$missing_rc" == 1 ]] || fail "missing required runtimes returned $missing_rc instead of 1"
assert_json "$tmp/missing.json" 'missing-runtime result'
assert_jq "$tmp/missing.json" '.data | (.checks[] | select(.name == "cli") | .status == "FAIL" and (.details.missing_required | sort) == ["jq","python3"])' 'required runtime failure was not reported in readiness vocabulary'
[[ ! -s "$tmp/missing.err" ]] || fail 'JSON mode emitted missing-runtime diagnostics outside the JSON document'

# Known-bad proof: an ordinary direct read initializes a store (first touch).
# The new mode must leave an equivalent fresh store absent. (Plain
# `doctor` used to also initialize the store; it must now leave one
# absent too.)
known_port=$(free_port)
legacy_data="$tmp/legacy-known-bad"
agent_data="$tmp/agent-readonly"
plain_data="$tmp/plain-doctor"
env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$legacy_data" COLLOQUY_HTTP="http://127.0.0.1:$known_port" COLLOQUY_HTTP_READS=0 COLLOQUY_HANDLE=codex-readiness NO_COLOR=1 "$cli" peek '#readiness' >/dev/null 2>&1 || true
[[ -e "$legacy_data/messages.db" ]] || fail 'known-bad direct read no longer demonstrates its initializing read'
env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HOME="$plain_data" COLLOQUY_HTTP="http://127.0.0.1:$known_port" COLLOQUY_HTTP_READS=0 COLLOQUY_HANDLE=codex-readiness NO_COLOR=1 "$cli" doctor >/dev/null 2>&1 || true
[[ ! -e "$plain_data" ]] || fail 'plain doctor created a store directory (it must only observe)'
set +e
env -i PATH="$PATH" HOME="$home" XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$tmp/agent-state" COLLOQUY_HOME="$agent_data" COLLOQUY_HTTP="http://127.0.0.1:$known_port" COLLOQUY_HTTP_READS=0 COLLOQUY_HANDLE=codex-readiness NO_COLOR=1 "$cli" doctor --agent --json >"$tmp/known-good.json"
known_rc=$?
set -e
[[ "$known_rc" == 1 ]] || fail 'fresh read-only known-good fixture should fail unavailable transport'
[[ ! -e "$agent_data/messages.db" && ! -e "$tmp/agent-state/colloquy/digest" ]] || fail 'agent readiness mutated a fresh DB or cursor tree'
checked

printf 'probe-agent-readiness: OK (%d checks; direct/http/split/partial/unreachable/hostile/read-only)%s\n' "$checks" \
  "${readonly_why:+ — read-only cursor case SKIPPED: $readonly_why}"
