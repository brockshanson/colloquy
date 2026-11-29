#!/usr/bin/env bash
set -euo pipefail

for _scan_tool in grep awk sed; do
  command -v "$_scan_tool" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_scan_tool" >&2; exit 2; }
done

scan() {
  local rc=0
  grep "$@" || rc=$?
  if (( rc >= 2 )); then
    echo "${0##*/}: FATAL scan error (grep exit $rc): $*" >&2
    exit 1
  fi
  return "$rc"
}


root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$root/bin/colloquy"
expected="$root/scripts/tour-json.expected"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-tour-regression.XXXXXX")
checks=0

cleanup() {
  local rc=$?
  trap - EXIT
  rm -rf -- "$tmp"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

ok() {
  checks=$((checks + 1))
  printf '  ok %d - %s\n' "$checks" "$1"
}

bad() {
  printf 'regression-tour: FAIL — %s\n' "$1" >&2
  exit 1
}

sql() {
  local sep='|'
  if [[ "${1:-}" == -separator ]]; then sep=$2; shift 2; fi
  python3 -c '
import sqlite3, sys
sep, db = sys.argv[1].encode(), sys.argv[2]
conn = sqlite3.connect(db, isolation_level=None)
conn.text_factory = bytes
out, rc = sys.stdout.buffer, 0
def cell(v):
    if v is None:
        return b""
    if isinstance(v, bytes):
        return v
    if isinstance(v, float):  # the CLI renders REAL as %!.15g, -0.0 as 0.0
        return b"0.0" if v == 0 else conn.execute("SELECT printf(?, ?)", ("%!.15g", v)).fetchone()[0]
    return str(v).encode()
def run(chunk):  # each statement in order; stops at the first error
    global rc
    stmt, parts = "", chunk.split(";")
    try:
        for piece in parts[:-1]:
            stmt += piece + ";"
            if sqlite3.complete_statement(stmt):
                for row in conn.execute(stmt):
                    out.write(sep.join(cell(v) for v in row) + b"\n")
                stmt = ""
        if (stmt + parts[-1]).strip():
            for row in conn.execute(stmt + parts[-1]):
                out.write(sep.join(cell(v) for v in row) + b"\n")
    except Exception as e:
        out.flush()
        print("Error: %s" % e, file=sys.stderr)
        rc = 1
if len(sys.argv) > 3:
    run(sys.argv[3])
else:
    buf = ""
    for line in sys.stdin.buffer.read().decode("utf-8", "surrogateescape").splitlines(True):
        buf += line
        if sqlite3.complete_statement(buf):
            run(buf)
            buf = ""
    run(buf)
out.flush()
sys.exit(rc)
' "$sep" "$@"
}

store_hash() {
  python3 - "$1" <<'PY'
import hashlib
import os
import sys

root = os.path.abspath(sys.argv[1])
digest = hashlib.sha256()
for base, dirs, files in os.walk(root):
    dirs.sort()
    files.sort()
    for name in files:
        path = os.path.join(base, name)
        rel = os.path.relpath(path, root).encode("utf-8")
        digest.update(rel + b"\0")
        with open(path, "rb") as fh:
            digest.update(fh.read())
        digest.update(b"\0")
print(digest.hexdigest())
PY
}

assert_no_tour_dirs() {
  local parent=$1 label=$2
  local -a leftovers=("$parent"/colloquy-tour.*)
  if (( ${#leftovers[@]} == 0 )); then
    ok "$label removes its temporary directory"
  else
    bad "$label left temporary state: ${leftovers[*]}"
  fi
}

shopt -s nullglob

printf '== tour known-bad and live-store isolation ==\n'
known_bad="$tmp/known-bad"
mkdir -p "$known_bad"
COLLOQUY_HOME="$known_bad" XDG_CONFIG_HOME="$tmp/known-bad-config" \
  COLLOQUY_HTTP='' COLLOQUY_HANDLE=known-bad "$cli" init >/dev/null
known_before=$(store_hash "$known_bad")
COLLOQUY_HOME="$known_bad" XDG_CONFIG_HOME="$tmp/known-bad-config" \
  COLLOQUY_HTTP='' COLLOQUY_HANDLE=known-bad \
  "$cli" say --quiet '#known-bad' 'an unisolated nested call mutates the configured store'
known_after=$(store_hash "$known_bad")
[[ "$known_before" != "$known_after" ]] \
  && ok 'known-bad unisolated public call changes the configured-store hash' \
  || bad 'known-bad isolation witness was not load-bearing'

live_root="$tmp/live-root"
live="$live_root/store"
live_config="$live_root/config"
mkdir -p "$live" "$live_config"
COLLOQUY_HOME="$live" XDG_CONFIG_HOME="$live_config" COLLOQUY_HTTP='' \
  COLLOQUY_HANDLE=live-canary "$cli" init >/dev/null
COLLOQUY_HOME="$live" XDG_CONFIG_HOME="$live_config" COLLOQUY_HTTP='' \
  COLLOQUY_HANDLE=live-canary \
  "$cli" say --quiet '#live-canary' 'planted live-store message'
live_before=$(store_hash "$live_root")

run_root="$tmp/success-run"
mkdir -p "$run_root"
TMPDIR="$run_root" COLLOQUY_HOME="$live" XDG_CONFIG_HOME="$live_config" \
  COLLOQUY_DB="$live/messages.db" COLLOQUY_HTTP='http://127.0.0.1:9' \
  COLLOQUY_HTTP_READS=1 COLLOQUY_HANDLE=inherited-live-handle \
  "$cli" tour --json > "$tmp/tour.json" 2> "$tmp/tour.err"
live_after=$(store_hash "$live_root")
[[ "$live_before" == "$live_after" ]] \
  && ok 'planted configured store is byte-identical before and after tour' \
  || bad 'tour changed the configured/live database'
live_rows=$(sql "$live/messages.db" \
  "SELECT COUNT(*) || '|' || SUM(body='planted live-store message') FROM messages;")
[[ "$live_rows" == '1|1' ]] \
  && ok 'planted message remains the only live-store message' \
  || bad "tour content leaked into live store: $live_rows"
diff -u "$expected" "$tmp/tour.json" >/dev/null \
  && ok '--json event sequence is byte-deterministic' \
  || bad '--json transcript differs from the checked fixture'
jq -e '
  .ok == true and (.data |
  .isolated == true
  and .participants == ["tour-alice", "tour-bob"]
  and [.events[].event] == ["isolation", "front_desk", "intent_cast", "directed_note",
    "recipient_read", "public_reply", "observer_read", "digest_delta",
    "digest_quiet", "cleanup"]
  and .events[1].entrypoint == "colloquy agents"
  and .events[3].public == true
  and .events[5].blocking == false
  and .events[8].stdout_bytes == 0
  and .events[9].temporary_store == "removed")
' "$tmp/tour.json" >/dev/null \
  && ok 'machine transcript proves public routing, no blocking, cursor quiet, and cleanup' \
  || bad 'machine transcript lost a binding semantic'
assert_no_tour_dirs "$run_root" 'successful tour'

printf '== tour human narration and help ==\n'
human_root="$tmp/human-run"
mkdir -p "$human_root"
TMPDIR="$human_root" "$cli" tour > "$tmp/tour-human.out" 2> "$tmp/tour-human.err"
[[ ! -s "$tmp/tour-human.err" ]] \
  && ok 'human success emits no diagnostic noise' \
  || bad 'human success wrote unexpected stderr'
for phrase in \
  'public routing, not a private DM' \
  'no blocking wait was introduced' \
  'quiet follow-up wrote 0 stdout bytes' \
  'examples, not a prescribed taxonomy' \
  'cast intent, proceed with work, and report completion'; do
  scan -F -- "$phrase" "$tmp/tour-human.out" >/dev/null \
    || bad "human narration omitted: $phrase"
done
ok 'human narration states visibility, non-blocking, quiet, and anti-taxonomy boundaries'
help_out=$($cli tour --help)
[[ "$help_out" == *'colloquy.tour.v1'* && "$help_out" == *'PUBLIC routing conventions'* ]] \
  && ok 'tour help documents schema and trust boundary' \
  || bad 'tour help is incomplete'
top_help=$($cli help --all)
[[ "$top_help" == *'colloquy tour [--json]'* ]] \
  && ok 'top-level runtime help discovers tour' \
  || bad 'top-level help does not list tour'
assert_no_tour_dirs "$human_root" 'human tour'

printf '== tour failure and cleanup recovery ==\n'
setup_root="$tmp/setup-failure-run"
mkdir -p "$setup_root"

known_bad_setup=$(mktemp -d "$setup_root/colloquy-tour.XXXXXX")
: > "$known_bad_setup/home"
set +e
mkdir -p "$known_bad_setup/home" "$known_bad_setup/tmp" \
  > "$tmp/setup-known-bad.out" 2> "$tmp/setup-known-bad.err"
known_bad_setup_rc=$?
set -e
[[ "$known_bad_setup_rc" -ne 0 && -d "$known_bad_setup" ]] \
  && ok 'known-bad untrapped setup failure leaves residue (test is load-bearing)' \
  || bad 'known-bad setup witness did not reproduce the residue bug'
rm -rf -- "$known_bad_setup"

set +e
TMPDIR="$setup_root" COLLOQUY_TOUR_TEST_SETUP_FAIL=1 \
  "$cli" tour --json > "$tmp/setup-failure.out" 2> "$tmp/setup-failure.err"
setup_fail_rc=$?
set -e
[[ "$setup_fail_rc" -ne 0 ]] \
  && ok 'injected setup failure exits nonzero' \
  || bad 'injected setup failure reported success'
[[ "$(cat "$tmp/setup-failure.out")" == "{\"ok\":false,\"error\":$(cat "$tmp/setup-failure.err")}" ]] \
  || bad 'setup-failed JSON tour stdout is not the one failure envelope'
setup_error_lines=$(wc -l < "$tmp/setup-failure.err" | tr -d ' ')
[[ "$setup_error_lines" == "1" ]] \
  || bad "setup failure wrote $setup_error_lines stderr lines, expected one JSON object"
jq -e '.error == "fail" and .input == "tour"
  and .suggestion == "colloquy tour --help"
  and .message == "tour could not prepare its isolated temporary directory"' \
  "$tmp/setup-failure.err" >/dev/null \
  && ok 'setup failure emits exactly one stable JSON diagnostic' \
  || bad 'setup failure violated the stable machine-error contract'
assert_no_tour_dirs "$setup_root" 'setup failure'

setup_human_root="$tmp/setup-failure-human-run"
mkdir -p "$setup_human_root"
set +e
TMPDIR="$setup_human_root" COLLOQUY_TOUR_TEST_SETUP_FAIL=1 \
  "$cli" tour > "$tmp/setup-failure-human.out" 2> "$tmp/setup-failure-human.err"
setup_human_rc=$?
set -e
[[ "$setup_human_rc" -ne 0 && ! -s "$tmp/setup-failure-human.out" ]] \
  || bad 'human setup failure did not exit nonzero with empty stdout'
printf '%s\n' \
  'colloquy: tour could not prepare its isolated temporary directory' \
  '  try: colloquy tour --help' > "$tmp/setup-failure-human.expected"
diff -u "$tmp/setup-failure-human.expected" "$tmp/setup-failure-human.err" >/dev/null \
  && ok 'setup failure emits the stable human diagnostic' \
  || bad 'setup failure violated the stable human-error contract'
assert_no_tour_dirs "$setup_human_root" 'human setup failure'

fail_root="$tmp/failure-run"
mkdir -p "$fail_root"
set +e
TMPDIR="$fail_root" COLLOQUY_TOUR_TEST_FAIL_AFTER=directed_note \
  "$cli" tour --json > "$tmp/failure.out" 2> "$tmp/failure.err"
fail_rc=$?
set -e
[[ "$fail_rc" -ne 0 ]] \
  && ok 'injected mid-tour failure exits nonzero' \
  || bad 'injected mid-tour failure reported success'
[[ "$(cat "$tmp/failure.out")" == "{\"ok\":false,\"error\":$(cat "$tmp/failure.err")}" ]] \
  || bad 'failed JSON tour stdout is not the one failure envelope'
jq -e '.error == "fail" and .input == "tour"
  and .suggestion == "colloquy tour --help"
  and (.message | contains("injected failure after directed_note"))' \
  "$tmp/failure.err" >/dev/null \
  && ok 'injected JSON failure is one machine-parseable diagnostic' \
  || bad 'injected JSON failure violated the machine-error contract'
assert_no_tour_dirs "$fail_root" 'injected failure'

retry_root="$tmp/cleanup-retry-run"
mkdir -p "$retry_root"
TMPDIR="$retry_root" COLLOQUY_TOUR_TEST_CLEANUP_FAIL_ONCE=1 \
  "$cli" tour --json > "$tmp/cleanup-retry.json" 2> "$tmp/cleanup-retry.err"
diff -u "$expected" "$tmp/cleanup-retry.json" >/dev/null \
  && ok 'cleanup retry preserves successful deterministic output' \
  || bad 'cleanup retry changed the successful transcript'
assert_no_tour_dirs "$retry_root" 'recoverable first cleanup failure'

run_signal_case() { # <signal> <expected-rc>
  local sig=$1 expected_rc=$2
  local sig_root="$tmp/signal-$sig" marker='' pid='' launcher='' rc=''
  mkdir -p "$sig_root"
  python3 - "$sig_root/pid" "$sig_root" "$cli" \
      > "$sig_root/stdout" 2> "$sig_root/stderr" <<'PY' &
import os
import signal
import subprocess
import sys

pid_file, tmpdir, cli = sys.argv[1:]
env = os.environ.copy()
env["TMPDIR"] = tmpdir
env["COLLOQUY_TOUR_TEST_PAUSE_AFTER"] = "intent_cast"

def reset_signals():
    signal.signal(signal.SIGINT, signal.SIG_DFL)
    signal.signal(signal.SIGTERM, signal.SIG_DFL)

proc = subprocess.Popen([cli, "tour"], env=env, preexec_fn=reset_signals)
with open(pid_file, "w") as fh:
    fh.write(str(proc.pid))
code = proc.wait()
raise SystemExit(128 + (-code) if code < 0 else code)
PY
  launcher=$!
  for _ in {1..200}; do
    [[ -f "$sig_root/pid" ]] && pid=$(< "$sig_root/pid")
    marker=''
    local d
    for d in "$sig_root"/colloquy-tour.*; do
      [[ -e "$d/test-paused" ]] && marker="$d/test-paused"
    done
    [[ -n "$marker" ]] && break
    sleep 0.02
  done
  if [[ -z "$marker" || -z "$pid" ]]; then
    [[ -n "$pid" ]] && kill -TERM "$pid" 2>/dev/null || true
    [[ -n "$pid" ]] && kill -CONT "$pid" 2>/dev/null || true
    wait "$launcher" 2>/dev/null || true
    bad "$sig fixture never reached its stopped checkpoint"
  fi
  kill -"$sig" "$pid"
  kill -CONT "$pid"
  set +e
  wait "$launcher"
  rc=$?
  set -e
  [[ "$rc" == "$expected_rc" ]] \
    && ok "$sig exits with $expected_rc" \
    || bad "$sig exited $rc, expected $expected_rc"
  kill -0 "$pid" 2>/dev/null \
    && bad "$sig left the tour process running" \
    || ok "$sig leaves no tour process"
  assert_no_tour_dirs "$sig_root" "$sig"
}

printf '== tour signal cleanup ==\n'
run_signal_case INT 130
run_signal_case TERM 143

printf '== clean installed-artifact proof ==\n'
make -C "$root" dist >/dev/null
archive="$root/dist/colloquy-$(< "$root/VERSION").tar.gz"
artifact_root="$tmp/artifact"
stage="$tmp/stage"
outside="$tmp/outside"
mkdir -p "$artifact_root" "$stage" "$outside"
tar -xzf "$archive" -C "$artifact_root"
artifact_dir="$artifact_root/colloquy-$(< "$root/VERSION")"
make -C "$artifact_dir" install DESTDIR="$stage" PREFIX=/usr >/dev/null
installed="$stage/usr/bin/colloquy"
[[ -L "$installed" && -x "$installed" ]] \
  && ok 'distribution artifact installs the public executable' \
  || bad 'clean artifact did not install colloquy'
installed_root="$tmp/installed-run"
mkdir -p "$installed_root"
(cd "$outside" && TMPDIR="$installed_root" PYTHONPATH=/definitely/not/the/checkout \
  "$installed" tour --json) > "$tmp/installed.json" 2> "$tmp/installed.err"
diff -u "$expected" "$tmp/installed.json" >/dev/null \
  && ok 'installed tour runs outside the checkout with exact JSON' \
  || bad 'installed-path tour differs or depended on checkout state'
assert_no_tour_dirs "$installed_root" 'installed tour'

printf 'regression-tour: OK (%d checks)\n' "$checks"
