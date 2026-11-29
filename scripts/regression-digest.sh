#!/usr/bin/env bash
set -euo pipefail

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

SCAN_OUT=''
scan_out() { # same, capturing stdout in SCAN_OUT (0 = matched, 1 = clean)
  local rc=0
  SCAN_OUT=$(grep "$@") || rc=$?
  if (( rc >= 2 )); then
    echo "${0##*/}: FATAL scan error (grep exit $rc): $*" >&2
    exit 1
  fi
  return "$rc"
}

# sql [-separator SEP] <db> [SQL] — stand-in for the sqlite3 CLI in its default
# list mode (columns joined by '|', NULL as '', one line per row, no header),
# backed by Python's stdlib sqlite3 so this gate needs no sqlite3 CLI.
# SQL comes from the argument or, when absent, stdin (`sql "$db" <<SQL`).
# Errors match the CLI: message on stderr and exit 1; an argument stops at
# the first error, stdin drops the failing statement group and carries on.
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


# The harness must be deterministic regardless of the invoking shell's
# ambient state. TMUX is the sharp edge: if it's set (this script is very
# often run from inside a tmux-backed agent session), a cooler open that
# succeeds (_cooler_start / cmd_cooler) takes the live branch and calls
# cmd_chat, which runs `tmux split-window` against the REAL session and
# blocks on an interactive read loop — polluting the operator's actual
# tmux session, not exercising a code path this script's own fixtures
# control. Force the no-tmux branch.
unset TMUX

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback regression-digest
cli="$repo_root/bin/colloquy"
daemon="$repo_root/bin/colloquyd"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-regression.XXXXXX")
daemon_pid=""
room_origin_pid=""
checks=0
render_now=1785000000
render_tz=UTC

# The product is sourceable only after its Bash-4 launcher has run. `bash -c
# 'source ...'` resolves to macOS /bin/bash 3.2 on stock hosts; sourcing then
# makes the launcher's re-exec treat the synthetic `$0` as a script path and
# exits 127. Resolve one modern interpreter once for every source/subshell
# probe instead of depending on the caller's PATH ordering.
modern_bash=''
for candidate in /opt/homebrew/bin/bash /usr/local/bin/bash /usr/bin/bash bash; do
  major=$("$candidate" -c 'printf "%s" "${BASH_VERSINFO[0]:-0}"' 2>/dev/null) \
    || major=0
  if [[ ${major:-0} -ge 4 ]]; then
    modern_bash=$(command -v "$candidate" 2>/dev/null || printf '%s' "$candidate")
    break
  fi
done
[[ -n "$modern_bash" ]] || {
  printf 'regression-digest: FAIL — no Bash >= 4 runtime found\n' >&2
  exit 1
}

cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  # This block runs a second isolated daemon (its own database file, so
  # split-store routing is observable); it must not outlive the harness either.
  if [[ -n "${room_origin_pid:-}" ]] && kill -0 "$room_origin_pid" 2>/dev/null; then
    kill "$room_origin_pid" 2>/dev/null || true
    wait "$room_origin_pid" 2>/dev/null || true
  fi
  # This block runs short-lived daemons out of synthetic install trees.
  if [[ -n "${ephemeral_pid:-}" ]] && kill -0 "$ephemeral_pid" 2>/dev/null; then
    kill "$ephemeral_pid" 2>/dev/null || true
    wait "$ephemeral_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

fail() {
  printf 'regression-digest: FAIL — %s\n' "$*" >&2
  exit 1
}

checked() { checks=$((checks + 1)); }

decoy_db="$tmp/decoy/messages.db"
env COLLOQUY_DB="$decoy_db" PYTHONPATH="$repo_root/lib" \
  python3 -m colloquy.ensure "$decoy_db" \
  || fail "decoy store setup failed"
decoy_hash() { # db plus any -wal, so a write not yet checkpointed still counts
  python3 - "$decoy_db" <<'PY'
import hashlib, os, sys
h = hashlib.sha256()
for path in (sys.argv[1], sys.argv[1] + "-wal"):
    if os.path.exists(path):
        with open(path, "rb") as f:
            h.update(f.read())
print(h.hexdigest())
PY
}
decoy_sum=$(decoy_hash)
export COLLOQUY_DB="$decoy_db"
decoy_check() {
  [[ "$(decoy_hash)" == "$decoy_sum" ]] \
    || fail "decoy COLLOQUY_DB changed after $1: a helper inherited the caller's store"
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$actual" != "$expected" ]]; then
    printf 'regression-digest: FAIL — %s\n' "$label" >&2
    printf '  expected: %q\n' "$expected" >&2
    printf '  actual:   %q\n' "$actual" >&2
    exit 1
  fi
  checked
}

assert_empty() {
  local label="$1" file="$2"
  if [[ -s "$file" ]]; then
    printf 'regression-digest: FAIL — %s (expected no output)\n' "$label" >&2
    printf '%s\n' '--- output ---' >&2
    while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line" >&2; done < "$file"
    exit 1
  fi
  checked
}

assert_files_equal() {
  local label="$1" expected="$2" actual="$3"
  if ! diff -u "$expected" "$actual"; then
    fail "$label"
  fi
  checked
}

assert_contains() {
  local label="$1" file="$2" text="$3"
  if ! grep -Fq -- "$text" "$file"; then
    printf 'regression-digest: FAIL — %s\n' "$label" >&2
    printf '  missing: %s\n' "$text" >&2
    printf '%s\n' '--- output ---' >&2
    while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line" >&2; done < "$file"
    exit 1
  fi
  checked
}

"$repo_root/scripts/probe-agents-snippet.sh"
checked

# Relative age is the only volatile digest field. Anchor the replacement to a
# rendered digest row so ids, rooms, senders, arrows, and body text stay strict.
normalize_digest() {
  LC_ALL=C sed -E 's/^([[:space:]]+[0-9]+ [^[:space:]]+ [^[:space:]]+ \()[0-9]+[smhd](\) [^[:space:]]+ )/\1AGE\2/'
}

cursor_id() {
  local value=""
  { IFS= read -r value < "$1"; } 2>/dev/null || value=""
  printf '%s' "$value"
}

fixture_home="$tmp/home"
fixture_config="$tmp/config"
http_client_home="$tmp/http-client"
db="$fixture_home/messages.db"
mkdir -p "$fixture_home" "$fixture_config" "$http_client_home" "$tmp/cursors" "$tmp/out"

cq_handle=regression-reader
cq_session=

cli_direct() {
  env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" \
    XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$cq_handle" COLLOQUY_SESSION="$cq_session" \
    RENDER_NOW="$render_now" TZ="$render_tz" \
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
    "$cli" "$@"
}

cli_http() {
  env COLLOQUY_DB= COLLOQUY_HOME="$http_client_home" \
    XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$cq_handle" COLLOQUY_SESSION="$cq_session" \
    RENDER_NOW="$render_now" TZ="$render_tz" \
    COLLOQUY_HTTP="$http_url" COLLOQUY_HTTP_READS=1 NO_COLOR=1 \
    "$cli" "$@"
}

cli_http_bad_path() {
  env COLLOQUY_DB= COLLOQUY_HOME="$http_client_home" \
    XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE=regression-reader \
    COLLOQUY_HTTP="$http_url/missing" COLLOQUY_HTTP_READS=1 NO_COLOR=1 \
    "$cli" "$@"
}

cli_direct init >/dev/null
decoy_check "cli_direct init"

normal_body="normal-preview-$(printf 'x%.0s' {1..90})-NORMAL-END"
normal_preview="${normal_body:0:79}…"
mention_body="@TaRgEt full-mention-$(printf 'y%.0s' {1..90})-MENTION-END"
delta_mention_body=$'Mixed case @TARGET delta first line\ndelta second line'

sql "$db" <<SQL
BEGIN;
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain) VALUES
  ('alice', '', 1, 1, 'ag_alice', 'homelab'),
  ('bob', '', 1, 1, 'ag_bob', 'homelab'),
  ('carol', '', 1, 1, 'ag_carol', 'homelab'),
  ('dave', 'focused', 1, 1, 'ag_dave', 'homelab'),
  ('erin', '', 1, 1, 'ag_erin', 'homelab'),
  ('nomad', '', 1, 1, 'ag_nomad', 'homelab');
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (1, 1, '#general', 'alice', 'short hello', 100, 'ag_alice'),
  (2, 1, '#wander', 'nomad', 'hidden root wander', 100, 'ag_nomad'),
  (3, 1, '#general', 'bob', '$normal_body', 100, 'ag_bob'),
  (4, 1, '#general', 'carol', 'first line' || char(10) || 'second line', 100, 'ag_carol'),
  (5, 1, '#general', 'dave', '$mention_body', 100, 'ag_dave'),
  (6, 1, '#wander/trail', 'nomad', 'hidden nested wander', 100, 'ag_nomad'),
  (7, 1, '#other', 'erin', 'newest envelope', 100, 'ag_erin');
COMMIT;
SQL

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
if [[ "$port" == "7777" ]]; then
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
fi
[[ "$port" != "7777" ]] || fail "ephemeral port selection returned live port 7777 twice"
http_url="http://127.0.0.1:$port"
env COLLOQUY_DB="$db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
  "$daemon" >"$tmp/daemon.log" 2>&1 &
daemon_pid=$!

healthy=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if curl -fsS --max-time 1 "$http_url/health" >/dev/null 2>&1; then
    healthy=1
    break
  fi
  kill -0 "$daemon_pid" 2>/dev/null || break
  sleep 0.1
done
if (( ! healthy )); then
  while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line" >&2; done < "$tmp/daemon.log"
  fail "isolated daemon did not become healthy on $http_url"
fi
checked

expected_orientation="$tmp/out/expected-orientation"
cat > "$expected_orientation" <<EOF
  ~ now 17:20 UTC
  1 #general alice (AGE) » short hello
  3 #general bob (AGE) » $normal_preview
  4 #general carol (AGE) » first line / second line
  5 #general dave (AGE) → $mention_body
  7 #other erin (AGE) » newest envelope
EOF

direct_cursor="$tmp/cursors/direct"
http_cursor="$tmp/cursors/http"
cli_direct digest --cursor "$direct_cursor" --orient 20 --mentions tArGeT > "$tmp/out/orientation-direct.raw"
cli_http digest --cursor "$http_cursor" --orient 20 --mentions tArGeT > "$tmp/out/orientation-http.raw"
normalize_digest < "$tmp/out/orientation-direct.raw" > "$tmp/out/orientation-direct"
normalize_digest < "$tmp/out/orientation-http.raw" > "$tmp/out/orientation-http"
assert_files_equal "direct orientation golden changed" "$expected_orientation" "$tmp/out/orientation-direct"
assert_files_equal "HTTP orientation golden changed" "$expected_orientation" "$tmp/out/orientation-http"
assert_files_equal "orientation differs by transport" "$tmp/out/orientation-direct" "$tmp/out/orientation-http"
assert_eq "direct orientation cursor" 7 "$(cursor_id "$direct_cursor")"
assert_eq "HTTP orientation cursor" 7 "$(cursor_id "$http_cursor")"
assert_contains "normal messages use previews" "$tmp/out/orientation-direct" "$normal_preview"
if grep -Fq -- 'NORMAL-END' "$tmp/out/orientation-direct"; then
  fail "normal digest row leaked text beyond the 79-character preview"
fi
checked
assert_contains "mention rows keep their full body" "$tmp/out/orientation-direct" 'MENTION-END'
assert_contains "mixed-case mentions use the mention arrow" "$tmp/out/orientation-direct" '→ @TaRgEt'
assert_contains "multiline bodies flatten to one line" "$tmp/out/orientation-direct" 'first line / second line'
if grep -Fq -- '#wander' "$tmp/out/orientation-direct"; then
  fail "#wander traffic appeared in orientation"
fi
checked

sql "$db" <<SQL
BEGIN;
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (8, 1, '#general', 'alice', 'delta normal', 100, 'ag_alice'),
  (9, 1, '#general', 'dave', 'Mixed case @TARGET delta first line' || char(10) || 'delta second line', 100, 'ag_dave'),
  (10, 1, '#wander', 'nomad', 'hidden delta wander', 100, 'ag_nomad');
COMMIT;
SQL

expected_delta="$tmp/out/expected-delta"
cat > "$expected_delta" <<EOF
  ~ now 17:20 UTC · last look 0s ago · session 0s
  8 #general alice (AGE) » delta normal
  9 #general dave (AGE) → Mixed case @TARGET delta first line / delta second line
EOF

cli_direct digest --cursor "$direct_cursor" --mentions target > "$tmp/out/delta-direct.raw"
cli_http digest --cursor "$http_cursor" --mentions target > "$tmp/out/delta-http.raw"
normalize_digest < "$tmp/out/delta-direct.raw" > "$tmp/out/delta-direct"
normalize_digest < "$tmp/out/delta-http.raw" > "$tmp/out/delta-http"
assert_files_equal "direct delta golden changed" "$expected_delta" "$tmp/out/delta-direct"
assert_files_equal "HTTP delta golden changed" "$expected_delta" "$tmp/out/delta-http"
assert_files_equal "delta differs by transport" "$tmp/out/delta-direct" "$tmp/out/delta-http"
assert_eq "direct delta cursor advances across excluded rooms" 10 "$(cursor_id "$direct_cursor")"
assert_eq "HTTP delta cursor advances across excluded rooms" 10 "$(cursor_id "$http_cursor")"

cli_direct digest --cursor "$direct_cursor" --mentions target > "$tmp/out/repeat-direct"
cli_http digest --cursor "$http_cursor" --mentions target > "$tmp/out/repeat-http"
assert_empty "repeated direct cursor read" "$tmp/out/repeat-direct"
assert_empty "repeated HTTP cursor read" "$tmp/out/repeat-http"
assert_eq "direct cursor stays put after quiet read" 10 "$(cursor_id "$direct_cursor")"
assert_eq "HTTP cursor stays put after quiet read" 10 "$(cursor_id "$http_cursor")"

cli_direct digest --cursor "$tmp/cursors/json-direct" --orient 20 --mentions TARGET --json > "$tmp/out/json-direct"
cli_http digest --cursor "$tmp/cursors/json-http" --orient 20 --mentions TARGET --json > "$tmp/out/json-http"
assert_files_equal "digest --json differs by transport" "$tmp/out/json-direct" "$tmp/out/json-http"
if ! jq -e --arg normal "$normal_body" --arg mention "$mention_body" --arg delta "$delta_mention_body" '
  .ok == true and (.data |
  type == "object"
  and keys_unsorted == ["frame","messages"]
  and (.frame | keys_unsorted) == ["now","now_iso","since_last_read","session_age","cursor_id"]
  and .frame.now == 1785000000
  and .frame.now_iso == "2026-07-25T17:20:00+00:00"
  and .frame.since_last_read == null
  and .frame.session_age == null
  and .frame.cursor_id == null
  and [.messages[].id] == [1,3,4,5,7,8,9]
  and all(.messages[];
    keys_unsorted == ["id","ts","room","sender","body","agent_uid","mood","mention","tier"]
    and (.tier | type) == "number" and .tier >= 0 and .tier <= 3
    and (.id | type) == "number"
    and (.ts | type) == "number"
    and (.room | type) == "string"
    and (.sender | type) == "string"
    and (.body | type) == "string"
    and (.agent_uid | type) == "string"
    and (.mood | type) == "string"
    and (.mention | type) == "boolean")
  and any(.messages[]; .id == 3 and .body == $normal and .mention == false)
  and any(.messages[]; .id == 4 and .body == "first line\nsecond line")
  and any(.messages[]; .id == 5 and .room == "#general" and .sender == "dave"
                   and .body == $mention and .agent_uid == "ag_dave"
                   and .mood == "focused" and .mention == true)
  and any(.messages[]; .id == 9 and .body == $delta and .mention == true)
  and all(.messages[]; (.room == "#wander" or (.room | startswith("#wander/"))) | not))
' "$tmp/out/json-direct" >/dev/null; then
  jq . "$tmp/out/json-direct" >&2
  fail "digest --json vocabulary or representative row shape changed"
fi
checked

capture_status=0
capture() {
  local stem="$1" mode="$2"
  shift 2
  set +e
  "$mode" "$@" > "$tmp/out/$stem.stdout" 2> "$tmp/out/$stem.stderr"
  capture_status=$?
  set -e
}

assert_json_error() {
  local label="$1" file="$2" type="$3" input="$4"
  if ! jq -e --arg type "$type" --arg input "$input" '
    type == "object"
    and keys_unsorted == ["error","exit","input","suggestion","message"]
    and .error == $type and .input == $input
    and .exit == ({"usage":2,"not-found":3,"conflict":5}[$type] // 1)
    and (.suggestion | type) == "string" and (.suggestion | length) > 0
    and (.message | type) == "string" and (.message | length) > 0
  ' "$file" >/dev/null; then
    while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line" >&2; done < "$file"
    fail "$label"
  fi
  if ! jq -s -e 'length == 1' "$file" >/dev/null; then
    fail "$label (stderr must contain exactly one JSON value)"
  fi
  checked
}

assert_fail_envelope() {
  if [[ "$(cat "$2")" != "{\"ok\":false,\"error\":$(cat "$3")}" ]]; then
    printf 'stdout: %s\nstderr: %s\n' "$(cat "$2")" "$(cat "$3")" >&2
    fail "$1"
  fi
  checked
}

capture usage-before cli_direct peek --bogus --json
assert_eq "usage error exit code (--json last)" 2 "$capture_status"
assert_fail_envelope "usage error stdout (--json last)" "$tmp/out/usage-before.stdout" "$tmp/out/usage-before.stderr"
assert_json_error "usage error JSON shape (--json last)" "$tmp/out/usage-before.stderr" usage --bogus
capture usage-after cli_direct peek --json --bogus
assert_eq "usage error exit code (--json first)" 2 "$capture_status"
assert_fail_envelope "usage error stdout (--json first)" "$tmp/out/usage-after.stdout" "$tmp/out/usage-after.stderr"
assert_json_error "usage error JSON shape (--json first)" "$tmp/out/usage-after.stderr" usage --bogus
assert_files_equal "JSON error depends on option order" "$tmp/out/usage-before.stderr" "$tmp/out/usage-after.stderr"

capture not-found-direct cli_direct cooler --peek absent-cooler --json
assert_eq "not-found error exit code (direct)" 3 "$capture_status"
assert_fail_envelope "not-found error stdout (direct)" "$tmp/out/not-found-direct.stdout" "$tmp/out/not-found-direct.stderr"
assert_json_error "not-found error JSON shape (direct)" "$tmp/out/not-found-direct.stderr" not-found absent-cooler
capture not-found-http cli_http cooler --peek --json absent-cooler
assert_eq "not-found error exit code (HTTP)" 3 "$capture_status"
assert_fail_envelope "not-found error stdout (HTTP)" "$tmp/out/not-found-http.stdout" "$tmp/out/not-found-http.stderr"
assert_json_error "not-found error JSON shape (HTTP)" "$tmp/out/not-found-http.stderr" not-found absent-cooler
assert_files_equal "not-found JSON differs by transport/order" "$tmp/out/not-found-direct.stderr" "$tmp/out/not-found-http.stderr"

capture transport-fail cli_http_bad_path digest --cursor "$tmp/cursors/fail" --orient 1 --json
assert_eq "transport failure exit code" 1 "$capture_status"
assert_fail_envelope "transport failure stdout" "$tmp/out/transport-fail.stdout" "$tmp/out/transport-fail.stderr"
assert_json_error "transport failure JSON shape" "$tmp/out/transport-fail.stderr" fail "$http_url/missing/peek"

capture plain-usage cli_direct digest --cursor "$tmp/cursors/plain" --limit nope
assert_eq "plain usage error exit code" 2 "$capture_status"
assert_empty "plain usage error stdout" "$tmp/out/plain-usage.stdout"
assert_contains "plain usage error message" "$tmp/out/plain-usage.stderr" "--limit wants an integer, got 'nope'"
assert_contains "plain usage error suggestion" "$tmp/out/plain-usage.stderr" 'try: colloquy digest --limit 15'

sql "$db" <<'SQL'
BEGIN;
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (201, 1, '#meta', 'alice', 'meta @bob-x hyphen',  100, 'ag_alice'),
  (202, 1, '#meta', 'alice', 'meta @bobyx middle',  100, 'ag_alice'),
  (203, 1, '#meta', 'alice', 'meta @bobx bare',     100, 'ag_alice'),
  (204, 1, '#meta', 'alice', 'meta @bob?x literal', 100, 'ag_alice');
COMMIT;
SQL
checked

meta_expect_bob_x='meta @bob-x hyphen'
meta_expect_q='meta @bob?x literal'

meta_mentions() {
  local fn="$1" handle="$2"
  "$fn" digest --cursor "$tmp/cursors/meta-$fn-$(printf '%s' "$handle" | tr -c 'a-z0-9' '_')" \
    --orient 50 --mentions "$handle" --json \
    | jq -r '[.data.messages[] | select(.room == "#meta") | select(.mention) | .body] | sort | join(" ; ")'
}

for meta_handle in 'bob-x' 'bob?x' 'bob.x' 'bob[xy]x' 'bobx'; do
  meta_direct=$(meta_mentions cli_direct "$meta_handle")
  meta_http=$(meta_mentions cli_http "$meta_handle")
  assert_eq "metachar mention parity by transport (handle '$meta_handle')" \
    "$meta_direct" "$meta_http"
done

assert_eq "metachar handle matches literally (hyphen)" \
  "$meta_expect_bob_x" "$(meta_mentions cli_direct 'bob-x')"
assert_eq "GLOB '?' is not a wildcard (direct)" \
  "$meta_expect_q" "$(meta_mentions cli_direct 'bob?x')"
assert_eq "regex '?' is not a quantifier (HTTP)" \
  "$meta_expect_q" "$(meta_mentions cli_http 'bob?x')"
assert_eq "regex '.' is not any-char (HTTP)" \
  "" "$(meta_mentions cli_http 'bob.x')"
assert_eq "GLOB '.' stays literal (direct)" \
  "" "$(meta_mentions cli_direct 'bob.x')"
assert_eq "bracket class is not a char set (direct)" \
  "" "$(meta_mentions cli_direct 'bob[xy]x')"
assert_eq "bracket class is not a char set (HTTP)" \
  "" "$(meta_mentions cli_http 'bob[xy]x')"

window_now=$(date +%s)
sql "$db" <<SQL
BEGIN;
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain) VALUES
  ('freshie', '', $window_now, $window_now, 'ag_freshie', 'homelab');
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (301, $window_now, '#window-fresh', 'freshie', 'inside the window', 100, 'ag_freshie');
COMMIT;
SQL
checked

window_handles() {
  local fn="$1"; shift
  "$fn" who --json "$@" | jq -r '[.data[].handle] | sort | join(",")'
}
window_rooms() {
  local fn="$1"; shift
  "$fn" rooms --json "$@" | jq -r '[.data[].room] | sort | join(",")'
}

assert_eq "who default window (direct)" "freshie" "$(window_handles cli_direct)"
assert_eq "who default window (HTTP)"   "freshie" "$(window_handles cli_http)"
assert_eq "who --all lifts the window (direct)" \
  "alice,bob,carol,dave,erin,freshie,nomad" "$(window_handles cli_direct --all)"
assert_eq "who --all differs by transport" \
  "$(window_handles cli_direct --all)" "$(window_handles cli_http --all)"
assert_eq "who --hours widens the window (direct)" \
  "alice,bob,carol,dave,erin,freshie,nomad" "$(window_handles cli_direct --hours 999999)"
assert_eq "who --hours widens the window (HTTP)" \
  "alice,bob,carol,dave,erin,freshie,nomad" "$(window_handles cli_http --hours 999999)"

assert_eq "rooms default window (direct)" "#window-fresh" "$(window_rooms cli_direct)"
assert_eq "rooms default window (HTTP)"   "#window-fresh" "$(window_rooms cli_http)"
assert_eq "rooms --all differs by transport" \
  "$(window_rooms cli_direct --all)" "$(window_rooms cli_http --all)"
assert_contains_str() {
  local label="$1" hay="$2" needle="$3"
  case "$hay" in
    *"$needle"*) checked ;;
    *) printf '%s\n' "$hay" >&2; fail "$label" ;;
  esac
}
assert_contains_str "rooms --all admits the ancient rooms (direct)" \
  "$(window_rooms cli_direct --all)" '#general'
assert_eq "rooms --days widens the window (direct)" \
  "$(window_rooms cli_direct --all)" "$(window_rooms cli_direct --days 999999)"

cli_direct who   > "$tmp/out/window-who-direct"
cli_http   who   > "$tmp/out/window-who-http"
cli_direct rooms > "$tmp/out/window-rooms-direct"
cli_http   rooms > "$tmp/out/window-rooms-http"
assert_contains "who footer discloses the hidden count (direct)" \
  "$tmp/out/window-who-direct" '(+6 more not seen in the last 24h'
assert_contains "who footer discloses the hidden count (HTTP)" \
  "$tmp/out/window-who-http" '(+6 more not seen in the last 24h'
assert_contains "rooms footer discloses the hidden count (direct)" \
  "$tmp/out/window-rooms-direct" '(+5 quieter rooms, no activity in 14d'
assert_contains "rooms footer discloses the hidden count (HTTP)" \
  "$tmp/out/window-rooms-http" '(+5 quieter rooms, no activity in 14d'

sql "$db" <<SQL
BEGIN;
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (310, $window_now, '@shared-role', 'alice', 'first ask',  100, 'ag_alice'),
  (311, $window_now, '@shared-role', 'bob',   'second ask', 100, 'ag_bob');
COMMIT;
SQL
checked

inbox_ids() {
  inbox_ids_as "$1" "$2" shared-role "${@:3}"
}

inbox_ids_as() {
  local fn="$1" session="$2" handle="$3" out; shift 3
  cq_handle="$handle" cq_session="$session"
  out=$("$fn" inbox --json "$@" | jq -r '[.data[].id] | sort | join(",")')
  cq_handle=regression-reader cq_session=
  printf '%s' "$out"
}

assert_eq "concurrent session A sees directed traffic (direct)" \
  "310,311" "$(inbox_ids cli_direct cursor-client-a)"
assert_eq "concurrent session B sees the same traffic (direct)" \
  "310,311" "$(inbox_ids cli_direct cursor-client-b)"
assert_eq "concurrent session A sees directed traffic (HTTP)" \
  "310,311" "$(inbox_ids cli_http cursor-client-http-a)"
assert_eq "concurrent session B sees the same traffic (HTTP)" \
  "310,311" "$(inbox_ids cli_http cursor-client-http-b)"
assert_eq "inbox differs by transport" \
  "$(inbox_ids cli_direct cursor-client-parity)" "$(inbox_ids cli_http cursor-client-parity-http)"

assert_eq "session A cursor advanced on read (direct)" "" "$(inbox_ids cli_direct cursor-client-a)"
assert_eq "session B cursor is unaffected by A (direct)" "" "$(inbox_ids cli_direct cursor-client-b)"
assert_eq "session A cursor advanced on read (HTTP)" "" "$(inbox_ids cli_http cursor-client-http-a)"
assert_eq "--all rewinds without touching the cursor" \
  "310,311" "$(inbox_ids cli_direct cursor-client-a --all)"
assert_eq "--peek does not advance a fresh session's cursor" \
  "$(inbox_ids cli_direct cursor-client-peek --peek)" "$(inbox_ids cli_direct cursor-client-peek)"

assert_eq "--cursor holds the watermark where the caller asked" \
  "310,311" "$(inbox_ids cli_direct cursor-client-a --cursor "$tmp/cursors/inbox-named")"
assert_eq "--cursor advances that file, not the session's" \
  "" "$(inbox_ids cli_direct cursor-client-a --cursor "$tmp/cursors/inbox-named")"
assert_eq "--cursor file holds the watermark" "311" "$(< "$tmp/cursors/inbox-named")"

peek_ids() {
  curl -fsS --max-time 5 "$http_url/peek?n=2000&after_id=0$1" \
    | jq -r '[.[][0]] | sort | join(",")'
}
peek_unfiltered=$(peek_ids "")
assert_eq "unfiltered /peek returns the corpus" \
  "1,2,3,4,5,6,7,8,9,10,201,202,203,204,301,310,311" "$peek_unfiltered"
assert_eq "/peek?to_me= filters server-side (no match => no rows)" \
  "" "$(peek_ids '&to_me=nobody-at-all')"
assert_eq "/peek?to_me= admits the mention room" \
  "310,311" "$(peek_ids '&to_me=shared-role')"
assert_eq "/peek?mention= does NOT admit the mention room" \
  "" "$(peek_ids '&mention=shared-role')"
assert_eq "/peek?mention= matches a word-boundary @handle" \
  "5,9" "$(peek_ids '&mention=target')"

for meta_handle in 'bob-x' 'bob.x' 'bobx' 'target'; do
  assert_eq "inbox mention parity by transport (handle '$meta_handle')" \
    "$(inbox_ids_as cli_direct "p1a-d" "$meta_handle" --all)" \
    "$(inbox_ids_as cli_http   "p1a-h" "$meta_handle" --all)"
done
for bad_handle in 'bob?x' 'bob[xy]x'; do
  for fn in cli_direct cli_http; do
    cq_handle="$bad_handle"
    if "$fn" inbox --json >/dev/null 2>"$tmp/out/badhandle-err"; then
      fail "inbox accepted metachar identity '$bad_handle' ($fn) — charset guard missing"
    fi
    cq_handle=regression-reader
    grep -q 'outside \[A-Za-z0-9._-\]' "$tmp/out/badhandle-err" \
      || fail "'$bad_handle' ($fn) was refused, but not by the charset guard"
    checked
  done
done

inbox_ids cli_direct p1a-cursor >/dev/null
inbox_ids cli_http   p1a-cursor-http >/dev/null
assert_eq "inbox cursor differs by transport" \
  "$(< "$fixture_config/colloquy/inbox-cursor-shared-role.p1a-cursor")" \
  "$(< "$fixture_config/colloquy/inbox-cursor-shared-role.p1a-cursor-http")"
assert_eq "inbox cursor lands on MAX(id), not the last matching id" \
  "311" "$(< "$fixture_config/colloquy/inbox-cursor-shared-role.p1a-cursor")"

export TZ=UTC
render_now=60 cli_direct peek '#other' -n 1 > "$tmp/out/fmt-peek"
assert_contains "peek renders the row timestamp" "$tmp/out/fmt-peek" '00:00:01'
render_now=60 cli_http peek '#other' -n 1 > "$tmp/out/fmt-peek-http"
assert_files_equal "rendered peek differs by transport" \
  "$tmp/out/fmt-peek" "$tmp/out/fmt-peek-http"
render_now=90000 cli_direct peek '#other' -n 1 > "$tmp/out/fmt-peek-dated"
assert_contains "peek dates a row older than a day" \
  "$tmp/out/fmt-peek-dated" '1970-01-01 00:00  #other'
render_now=90000 cli_http peek '#other' -n 1 > "$tmp/out/fmt-peek-dated-http"
assert_files_equal "dated peek differs by transport" \
  "$tmp/out/fmt-peek-dated" "$tmp/out/fmt-peek-dated-http"
cli_direct rooms --all > "$tmp/out/fmt-rooms"
assert_contains "rooms renders the long timestamp format" \
  "$tmp/out/fmt-rooms" '1970-01-01 00:00'

cwd_room_dir="$tmp/other"
mkdir -p "$cwd_room_dir"
( cd "$cwd_room_dir" && cli_direct peek -n 20 ) > "$tmp/out/cwd-peek-direct"
( cd "$cwd_room_dir" && cli_http   peek -n 20 ) > "$tmp/out/cwd-peek-http"
assert_contains "direct no-arg peek auto-selects the cwd room" \
  "$tmp/out/cwd-peek-direct" 'newest envelope'
if grep -Fq -- 'short hello' "$tmp/out/cwd-peek-direct"; then
  fail "direct no-arg peek from cwd 'other' leaked #general traffic (auto-select not scoping)"
fi
assert_contains "HTTP no-arg peek auto-selects the cwd room" \
  "$tmp/out/cwd-peek-http" 'newest envelope'
if grep -Fq -- 'short hello' "$tmp/out/cwd-peek-http"; then
  fail "HTTP no-arg peek from cwd 'other' leaked #general traffic — parity break"
fi
assert_files_equal "no-arg peek cwd auto-select differs by transport" \
  "$tmp/out/cwd-peek-direct" "$tmp/out/cwd-peek-http"
( cd "$cwd_room_dir" && cli_direct peek --all -n 20 ) > "$tmp/out/cwd-peek-all-direct"
( cd "$cwd_room_dir" && cli_http   peek --all -n 20 ) > "$tmp/out/cwd-peek-all-http"
assert_contains "direct --all overrides the cwd auto-select" \
  "$tmp/out/cwd-peek-all-direct" 'short hello'
assert_contains "HTTP --all overrides the cwd auto-select" \
  "$tmp/out/cwd-peek-all-http" 'short hello'

schema_fingerprint() {
  sql "$1" "
    SELECT 'table|' || m.name || '|' || t.cid || '|' || t.name || '|' || t.type
           || '|' || t.\"notnull\" || '|' || COALESCE(t.dflt_value,'') || '|' || t.pk
      FROM sqlite_master m JOIN pragma_table_info(m.name) t
     WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%'
     ORDER BY m.name, t.cid;
    SELECT 'index|' || m.name || '|' || il.name || '|' || il.\"unique\"
           || '|' || il.partial || '|' || ii.seqno || '|' || COALESCE(ii.name,'<expr>')
      FROM sqlite_master m JOIN pragma_index_list(m.name) il
           JOIN pragma_index_info(il.name) ii
     WHERE m.type='table' AND m.name NOT LIKE 'sqlite_%'
       AND il.origin = 'c'
     ORDER BY m.name, il.name, ii.seqno;
  "
}

daemon2_db="$tmp/daemon-created.db"
port2=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
env COLLOQUY_DB="$daemon2_db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port2" \
  "$daemon" >"$tmp/daemon2.log" 2>&1 &
daemon2_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  curl -fsS --max-time 1 "http://127.0.0.1:$port2/health" >/dev/null 2>&1 && break
  kill -0 "$daemon2_pid" 2>/dev/null || break
  sleep 0.1
done
schema_fingerprint "$daemon2_db" > "$tmp/out/schema-daemon"
kill "$daemon2_pid" 2>/dev/null || true
wait "$daemon2_pid" 2>/dev/null || true

cli_schema_db="$tmp/cli-created-home/messages.db"
mkdir -p "$tmp/cli-created-home"
env COLLOQUY_DB= COLLOQUY_HOME="$tmp/cli-created-home" XDG_CONFIG_HOME="$fixture_config" \
  COLLOQUY_HANDLE=regression-reader COLLOQUY_HTTP= NO_COLOR=1 \
  "$cli" init >/dev/null
schema_fingerprint "$cli_schema_db" > "$tmp/out/schema-cli"

core_schema_db="$tmp/core-created.db"
PYTHONPATH="$repo_root/lib" python3 - "$core_schema_db" <<'PY'
import sys

from colloquy import db

conn = db.connect(sys.argv[1])
try:
    db.ensure_db(conn)
finally:
    conn.close()
PY
schema_fingerprint "$core_schema_db" > "$tmp/out/schema-core"

[[ -s "$tmp/out/schema-cli" ]] || fail "schema fingerprint of CLI-created DB is empty"
assert_files_equal "CLI-created and daemon-created schemas diverge" \
  "$tmp/out/schema-cli" "$tmp/out/schema-daemon"
assert_files_equal "CLI-created and core-created schemas diverge" \
  "$tmp/out/schema-cli" "$tmp/out/schema-core"

ddl_pattern='CREATE[[:space:]]+(TABLE|INDEX)|ALTER[[:space:]]+TABLE'
scan_out -rniE --exclude=db.py --exclude-dir=__pycache__ "$ddl_pattern" \
  "$repo_root/bin" "$repo_root/lib/colloquy" || true
ddl_hits=$SCAN_OUT
if [[ -n "$ddl_hits" ]]; then
  printf '%s\n' "$ddl_hits" >&2
  fail "DDL found outside lib/colloquy/db.py"
fi
checked
# KNOWN-BAD: plant a stray CREATE TABLE into a copy of the daemon and the
# same pattern must flag it — otherwise the scan above proves nothing.
cp "$daemon" "$tmp/out/colloquyd-planted-ddl"
printf '%s\n' '_STRAY = "CREATE TABLE stray (id INTEGER)"' \
  >> "$tmp/out/colloquyd-planted-ddl"
if ! scan -qiE "$ddl_pattern" "$tmp/out/colloquyd-planted-ddl"; then
  fail "DDL scan pattern misses a planted CREATE TABLE (test is inert)"
fi
checked

PYTHONPATH="$repo_root/lib" python3 - "$tmp/core-connect.db" <<'PY'
import sys

from colloquy import db

conn = db.connect(sys.argv[1])
try:
    expected = {
        "busy_timeout": 5000,
        "journal_mode": "wal",
        "synchronous": 1,
        "wal_autocheckpoint": 200,
    }
    actual = {
        "busy_timeout": conn.execute("PRAGMA busy_timeout").fetchone()[0],
        "journal_mode": conn.execute("PRAGMA journal_mode").fetchone()[0],
        "synchronous": conn.execute("PRAGMA synchronous").fetchone()[0],
        "wal_autocheckpoint": conn.execute("PRAGMA wal_autocheckpoint").fetchone()[0],
    }
    assert actual == expected, (actual, expected)
    assert conn.isolation_level is None, conn.isolation_level
finally:
    conn.close()
PY
checked

PYTHONPATH="$repo_root/lib" python3 - "$tmp/core-tx.db" <<'PY'
import sys

from colloquy import db


class ExpectedRollback(Exception):
    pass


conn = db.connect(sys.argv[1])
try:
    db.ensure_db(conn)
    with db.tx(conn):
        conn.execute(
            "INSERT INTO messages (ts, room, sender, body) VALUES (?, ?, ?, ?)",
            (1, "#tx", "committed", "kept"),
        )
    assert conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0] == 1
    try:
        with db.tx(conn):
            conn.execute(
                "INSERT INTO messages (ts, room, sender, body) VALUES (?, ?, ?, ?)",
                (2, "#tx", "rolled-back", "discarded"),
            )
            raise ExpectedRollback()
    except ExpectedRollback:
        pass
    assert conn.execute("SELECT COUNT(*) FROM messages").fetchone()[0] == 1
finally:
    conn.close()
PY
checked

now=$(date +%s)
sql "$db" <<SQL
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (401, $now, '#cooler/fresh-topic', 'alice', 'still here', 100, 'ag_alice'),
  (402, $((now - 4000)), '#cooler/stale-topic', 'bob', 'long gone', 100, 'ag_bob');
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain, at, at_room, at_set_at) VALUES
  ('freshy', '', $now, $now, 'ag_freshy', 'homelab', 'chatting', '#cooler/fresh-topic', $now)
ON CONFLICT(handle) DO UPDATE SET at = excluded.at, at_room = excluded.at_room, at_set_at = excluded.at_set_at;
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain, at, at_room, at_set_at) VALUES
  ('staley', '', $now, $now, 'ag_staley', 'homelab', 'left ages ago', '#cooler/stale-topic', $((now - 4000)))
ON CONFLICT(handle) DO UPDATE SET at = excluded.at, at_room = excluded.at_room, at_set_at = excluded.at_set_at;
SQL
PYTHONPATH="$repo_root/lib" python3 - "$db" > "$tmp/out/cooler-recent-direct-fn.json" <<'PY'
import json, sys, time
from colloquy import core, db as cdb
conn = cdb.connect(sys.argv[1])
print(json.dumps(core.conversations(conn, now=int(time.time()),
                                    prefix=core.COOLER_PREFIX, hours=168)))
PY
fresh_active=$(python3 -c "
import json
rows = json.load(open('$tmp/out/cooler-recent-direct-fn.json'))
r = next((x for x in rows if x['room'] == '#cooler/fresh-topic'), None)
print('missing' if r is None else json.dumps({'active': r.get('active'), 'members': r.get('members')}))
")
stale_active=$(python3 -c "
import json
rows = json.load(open('$tmp/out/cooler-recent-direct-fn.json'))
r = next((x for x in rows if x['room'] == '#cooler/stale-topic'), None)
print('missing' if r is None else json.dumps({'active': r.get('active'), 'members': r.get('members')}))
")
assert_eq "fresh cooler presence reports active with the member present" \
  '{"active": true, "members": ["freshy"]}' "$fresh_active"
assert_eq "stale (4000s) cooler presence reports inactive with no phantom member" \
  '{"active": false, "members": []}' "$stale_active"
fidelity_body=$'  leading and trailing whitespace  \nsecond line  '
fidelity_direct_id=$(cli_direct say --json '#fidelity-direct' "$fidelity_body" | jq -r '.data.id')
fidelity_http_id=$(cli_http say --json '#fidelity-http' "$fidelity_body" | jq -r '.data.id')
[[ -n "$fidelity_direct_id" && "$fidelity_direct_id" != "null" ]] \
  || fail "direct say did not return a message id for the fidelity probe"
[[ -n "$fidelity_http_id" && "$fidelity_http_id" != "null" ]] \
  || fail "HTTP say did not return a message id for the fidelity probe"
checked

fidelity_direct_body=$(sql "$db" "SELECT body FROM messages WHERE id = $fidelity_direct_id")
fidelity_http_body=$(sql "$db" "SELECT body FROM messages WHERE id = $fidelity_http_id")
assert_eq "direct-written body keeps leading/trailing whitespace verbatim" \
  "$fidelity_body" "$fidelity_direct_body"
assert_eq "HTTP-written body keeps leading/trailing whitespace verbatim" \
  "$fidelity_body" "$fidelity_http_body"
assert_eq "write-path body fidelity is transport-invariant" \
  "$fidelity_direct_body" "$fidelity_http_body"

fresh_home="$tmp/never-created/nested/home"
fresh_db="$fresh_home/messages.db"
[[ ! -e "$fresh_home" ]] || fail "fresh-home fixture path already exists (test not isolated)"
fresh_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
env COLLOQUY_DB="$fresh_db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$fresh_port" \
  "$daemon" >"$tmp/daemon-fresh.log" 2>&1 &
fresh_daemon_pid=$!
fresh_healthy=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if curl -fsS --max-time 1 "http://127.0.0.1:$fresh_port/health" >/dev/null 2>&1; then
    fresh_healthy=1
    break
  fi
  kill -0 "$fresh_daemon_pid" 2>/dev/null || break
  sleep 0.1
done
if (( ! fresh_healthy )); then
  while IFS= read -r line || [[ -n "$line" ]]; do printf '%s\n' "$line" >&2; done < "$tmp/daemon-fresh.log"
  fail "colloquyd did not start against a fresh, never-created COLLOQUY_HOME"
fi
[[ -f "$fresh_db" ]] || fail "colloquyd started but never created the DB file at the fresh path"
kill "$fresh_daemon_pid" 2>/dev/null || true
wait "$fresh_daemon_pid" 2>/dev/null || true
checked

presence_window_now=$(date +%s)
presence_window_stale_room='#cooler/presence-window-stale'
presence_window_fresh_room='#cooler/presence-window-fresh'
sql "$db" <<SQL
BEGIN;
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain, at, at_room, at_set_at) VALUES
  ('xe-staleghost', '', $presence_window_now, $presence_window_now, 'ag_presence_window_stale', 'homelab', 'ghosting', '$presence_window_stale_room', $((presence_window_now - 4000))),
  ('xe-freshy', '', $presence_window_now, $presence_window_now, 'ag_presence_window_fresh', 'homelab', 'visiting', '$presence_window_fresh_room', $presence_window_now);
INSERT INTO messages (id, ts, room, sender, body, bloom, agent_uid) VALUES
  (411, $((presence_window_now - 4000)), '$presence_window_stale_room', 'xe-staleghost', 'stale presence, in-window activity', 100, 'ag_presence_window_stale'),
  (412, $presence_window_now, '$presence_window_fresh_room', 'xe-freshy', 'fresh presence, in-window activity', 100, 'ag_presence_window_fresh');
COMMIT;
SQL
checked

recent_json=$(curl -fsS --max-time 5 "$http_url/coolers/recent?hours=6")
if ! jq -e --arg room "$presence_window_stale_room" '
  any(.[]; .room == $room and .active == false and .members == [])
' <<<"$recent_json" >/dev/null; then
  printf '%s\n' "$recent_json" >&2
  fail "/coolers/recent still marks stale (>30m) presence as active"
fi
checked
if ! jq -e --arg room "$presence_window_fresh_room" '
  any(.[]; .room == $room and .active == true and .members == ["xe-freshy"])
' <<<"$recent_json" >/dev/null; then
  printf '%s\n' "$recent_json" >&2
  fail "/coolers/recent does not mark genuinely fresh presence as active"
fi
checked

coolers_active=$(curl -fsS --max-time 5 "$http_url/coolers" | jq -r '[.[].room] | sort | join(",")')
recent_active=$(jq -r '[.[] | select(.active) | .room] | sort | join(",")' <<<"$recent_json")
assert_eq "/coolers and /coolers/recent agree on which rooms are active" \
  "$coolers_active" "$recent_active"


retry_refusal_prev_handle="$cq_handle"
cq_handle="retry_refusal-prober"
retry_refusal_long_body="$(printf 'x%.0s' $(seq 1 300))"
if cli_direct cooler "$retry_refusal_long_body" >"$tmp/out/retry_refusal-refusal.out" 2>"$tmp/out/retry_refusal-refusal.err"; then
  fail "over-length cooler opener should be refused"
fi
checked
retry_refusal_at_after=$(sql "$db" "SELECT IFNULL(at_room,'') FROM agents WHERE handle='retry_refusal-prober';")
assert_eq "refused cooler open leaves no presence for the caller" "" "$retry_refusal_at_after"
retry_refusal_msg_count=$(sql "$db" "SELECT COUNT(*) FROM messages WHERE sender='retry_refusal-prober' AND room LIKE '#cooler/%';")
assert_eq "refused cooler open writes no message" "0" "$retry_refusal_msg_count"
retry_refusal_short_body="retry_refusal retry after refusal"
cli_direct cooler "$retry_refusal_short_body" >"$tmp/out/retry_refusal-retry.out" 2>"$tmp/out/retry_refusal-retry.err" \
  || fail "retry with a shorter opener after a refusal should succeed: $(cat "$tmp/out/retry_refusal-retry.err")"
checked
retry_refusal_retry_count=$(sql "$db" "SELECT COUNT(*) FROM messages WHERE sender='retry_refusal-prober' AND body = '$retry_refusal_short_body';")
assert_eq "immediate retry after a refused cooler open lands the message" "1" "$retry_refusal_retry_count"
cli_direct cooler --leave >/dev/null 2>&1 || true
cq_handle="$retry_refusal_prev_handle"


cq_handle="cap-prober"
cap_pad="$(printf 'x%.0s' $(seq 1 220))"
cap_hostile_body="a tricky body with a ' quote and a \$(touch $tmp/cap-canary) and a \`touch $tmp/cap-canary2\` end $cap_pad"
# `|| true` on both refusal calls below: under `set -e`, a bare assignment
# whose command substitution fails (`x=$(failing_cmd)`) aborts the script
# immediately, unlike a failing command inside an `if` condition — these
# ARE expected to fail (refusal), so neutralize that here rather than
# silently exiting before the assertion that checks WHY it failed.
cap_out=$(cli_direct cooler "$cap_hostile_body" 2>&1) || true
[[ "$cap_out" == *"retry with: COLLOQUY_COOLER_LONG_OK=1 colloquy cooler "* ]] \
  || fail "cooler refusal must print the exact retry command, not an abstract env-var incantation: $cap_out"
checked
[[ ! -e "$tmp/cap-canary" && ! -e "$tmp/cap-canary2" ]] \
  || fail "refusal message construction executed shell metacharacters from the body"
checked

cap_say_out=$(cli_direct say '#cooler/cap-say-topic' "$cap_hostile_body" 2>&1) || true
[[ "$cap_say_out" == *"retry with: COLLOQUY_COOLER_LONG_OK=1 colloquy say "* ]] \
  || fail "direct 'say' at a cooler must also print the exact retry command: $cap_say_out"
checked

# The printed command, run verbatim (colloquy resolved to the CLI under
# test), must post the ORIGINAL body byte-identical — no reconstruction, no
# shell-metacharacter execution. Use the 'say' retry (not 'cooler'): a
# successful 'say' is a plain write with no interactive branch, whereas a
# successful 'cooler' open enters cmd_chat, which — if the invoking shell
# happens to be inside tmux (true for an agent session; irrelevant to what
# this fix is about) — drives a REAL `tmux split-window` against whatever
# session is running the harness. 'say' proves the identical fix (same
# _cooler_within_limit / die() landing) without that side door.
cap_retry_line=$(printf '%s' "$cap_say_out" | sed -n 's/.*retry with: //p')
cap_retry_cmd=$(printf '%s' "$cap_retry_line" | sed "s# colloquy # ${cli//#/\\#} #")
env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
  COLLOQUY_HANDLE="$cq_handle" COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
  "$modern_bash" -c "$cap_retry_cmd" </dev/null >"$tmp/out/cap-retry.out" 2>"$tmp/out/cap-retry.err" \
  || fail "the printed retry command failed to run verbatim: $(cat "$tmp/out/cap-retry.err")"
checked
[[ ! -e "$tmp/cap-canary" && ! -e "$tmp/cap-canary2" ]] \
  || fail "the printed retry command executed shell metacharacters from the body instead of posting them literally"
checked
cap_landed_body=$(sql "$db" "SELECT body FROM messages WHERE sender='cap-prober' ORDER BY id DESC LIMIT 1;")
assert_eq "retry command posts the original body byte-identical, metacharacters literal" \
  "$cap_hostile_body" "$cap_landed_body"
cq_handle=regression-reader

cooler_join_now=$(date +%s)
sql "$db" <<SQL
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain, at, at_room, at_set_at) VALUES
  ('cooler-join-host', '', $cooler_join_now, $cooler_join_now, 'ag_cooler_join_host', 'homelab', 'chatting', '#cooler/cooler-join-topic', $cooler_join_now)
ON CONFLICT(handle) DO UPDATE SET at = excluded.at, at_room = excluded.at_room, at_set_at = excluded.at_set_at;
INSERT INTO messages (ts, room, sender, body, agent_uid) VALUES ($cooler_join_now, '#cooler/cooler-join-topic', 'cooler-join-host', 'hello from cooler-join-host', 'ag_cooler_join_host');
SQL
checked

cli_direct_headless() { cli_direct "$@" </dev/null; }
cq_handle="cooler-join-joiner"
capture cooler-join-join cli_direct_headless cooler --join cooler-join-host
assert_eq "headless cooler --join without AUTOJOIN exits non-zero" 1 "$capture_status"
if grep -Fq -- 'no tty' "$tmp/out/cooler-join-join.stdout"; then
  fail "the refusal message must not land on stdout — it contaminates machine reads"
fi
checked
assert_contains "the refusal message lands on stderr" "$tmp/out/cooler-join-join.stderr" "no tty"
cooler_join_at_after=$(sql "$db" "SELECT IFNULL(at_room,'') FROM agents WHERE handle='cooler-join-joiner';")
assert_eq "a refused headless join sets no presence" "" "$cooler_join_at_after"
if env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
     COLLOQUY_HANDLE="$cq_handle" COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
     "$modern_bash" -c "'$cli' cooler --join cooler-join-host </dev/null && '$cli' say '#cooler/cooler-join-topic' 'spoke into a cooler never joined'" \
     >"$tmp/out/cooler-join-chain.stdout" 2>"$tmp/out/cooler-join-chain.stderr"; then
  fail "the && chain must short-circuit on the join refusal, not proceed to say"
fi
checked
cooler_join_chain_count=$(sql "$db" "SELECT COUNT(*) FROM messages WHERE body = 'spoke into a cooler never joined';")
assert_eq "the && chain never posted — join's non-zero exit stopped it" "0" "$cooler_join_chain_count"
cq_handle=regression-reader

frame_max=$(sql "$db" 'SELECT IFNULL(MAX(id),0) FROM messages;')
frame_expected='  ~ now 17:20 UTC · last look 42m ago · session 3h10m'
for frame_transport in direct http; do
  frame_cursor="$tmp/cursors/frame-$frame_transport"
  printf '%s\nframe seeded=%s read=%s\n' "$frame_max" \
    "$((render_now - 11400))" "$((render_now - 2520))" > "$frame_cursor"
  touch "$frame_cursor"
  if [[ "$frame_transport" == direct ]]; then
    cli_direct digest --cursor "$frame_cursor" --orient 1 > "$tmp/out/frame-$frame_transport"
  else
    cli_http digest --cursor "$frame_cursor" --orient 1 > "$tmp/out/frame-$frame_transport"
  fi
  IFS= read -r frame_first < "$tmp/out/frame-$frame_transport"
  assert_eq "$frame_transport frame uses cursor-v2 stamps, not mtime" \
    "$frame_expected" "$frame_first"
done
assert_files_equal "pinned reader frame differs by transport" \
  "$tmp/out/frame-direct" "$tmp/out/frame-http"

fresh_frame_cursor="$tmp/cursors/frame-fresh"
cli_direct digest --cursor "$fresh_frame_cursor" --orient 1 > "$tmp/out/frame-fresh"
IFS= read -r fresh_frame_first < "$tmp/out/frame-fresh"
assert_eq "first-sight orientation renders now only" '  ~ now 17:20 UTC' "$fresh_frame_first"
if [[ "$fresh_frame_first" == *'last look'* || "$fresh_frame_first" == *'session'* \
   || "$fresh_frame_first" == *'?'* || "$fresh_frame_first" == *'null'* \
   || "$fresh_frame_first" == *'0s'* ]]; then
  fail "first-sight frame fabricated an unknown duration"
fi
checked

v1_cursor="$tmp/cursors/frame-v1"
printf '%s\n' "$frame_max" > "$v1_cursor"
cli_direct digest --cursor "$v1_cursor" --orient 1 > "$tmp/out/frame-v1"
IFS= read -r v1_frame_first < "$tmp/out/frame-v1"
assert_eq "v1 cursor degrades to now only" '  ~ now 17:20 UTC' "$v1_frame_first"
assert_eq "v1 cursor watermark still advances" \
  "$(sql "$db" 'SELECT IFNULL(MAX(id),0) FROM messages;')" "$(cursor_id "$v1_cursor")"
cli_direct digest --cursor "$v1_cursor" > "$tmp/out/frame-v1-followup"
assert_empty "v1 cursor follow-up remains a quiet, valid delta" "$tmp/out/frame-v1-followup"

for malformed_case in command bare junk; do
  malformed_cursor="$tmp/cursors/frame-malformed-$malformed_case"
  case "$malformed_case" in
    command) printf '%s\n%s\n' "$frame_max" 'frame seeded=$(id) read=x' > "$malformed_cursor" ;;
    bare)    printf '%s\nframe\n' "$frame_max" > "$malformed_cursor" ;;
    junk)    printf '%s\n' "$frame_max" > "$malformed_cursor"
             printf 'x%.0s' {1..4096} >> "$malformed_cursor"
             printf '\n' >> "$malformed_cursor" ;;
  esac
  if ! cli_direct digest --cursor "$malformed_cursor" --orient 1 \
       > "$tmp/out/frame-malformed-$malformed_case" \
       2> "$tmp/out/frame-malformed-$malformed_case.err"; then
    fail "malformed frame metadata ($malformed_case) failed the read"
  fi
  IFS= read -r malformed_first < "$tmp/out/frame-malformed-$malformed_case"
  assert_eq "malformed frame metadata ($malformed_case) degrades to now only" \
    '  ~ now 17:20 UTC' "$malformed_first"
  assert_empty "malformed frame metadata ($malformed_case) made stderr noise" \
    "$tmp/out/frame-malformed-$malformed_case.err"
done

quiet_cursor="$tmp/cursors/frame-quiet"
printf '%s\nframe seeded=%s read=%s\n' "$frame_max" \
  "$((render_now - 1000))" "$((render_now - 10))" > "$quiet_cursor"
cli_direct digest --cursor "$quiet_cursor" > "$tmp/out/frame-quiet-under"
assert_empty "quiet direct delta under frame threshold" "$tmp/out/frame-quiet-under"

old_quiet_cursor="$tmp/cursors/frame-old-quiet"
printf '%s\nframe seeded=%s read=%s\n' "$frame_max" \
  "$((render_now - 11400))" "$((render_now - 1801))" > "$old_quiet_cursor"
cli_http digest --cursor "$old_quiet_cursor" > "$tmp/out/frame-old-quiet"
assert_eq "quiet HTTP delta over threshold emits exactly one frame" \
  '  ~ now 17:20 UTC · last look 30m ago · session 3h10m' \
  "$(< "$tmp/out/frame-old-quiet")"
cli_http digest --cursor "$old_quiet_cursor" > "$tmp/out/frame-old-quiet-repeat"
assert_empty "threshold-only frame is self-rate-limiting" "$tmp/out/frame-old-quiet-repeat"

# Threshold zero is a settings-migration seam, not an environment variable.
threshold_cursor="$tmp/cursors/frame-threshold-zero"
printf '%s\nframe seeded=%s read=%s\n' "$frame_max" \
  "$((render_now - 11400))" "$((render_now - 9999))" > "$threshold_cursor"
env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
  COLLOQUY_HANDLE="$cq_handle" COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 \
  RENDER_NOW="$render_now" TZ="$render_tz" NO_COLOR=1 \
  "$modern_bash" -c 'source "$1"; FRAME_SILENCE_THRESHOLD=0; cmd_digest --cursor "$2"' \
  _ "$cli" "$threshold_cursor" > "$tmp/out/frame-threshold-zero"
assert_empty "frame threshold zero disables quiet threshold output" "$tmp/out/frame-threshold-zero"

sql "$db" "INSERT INTO messages (ts, room, sender, body, bloom, agent_uid) VALUES ($render_now, '#cvn', 'alice', 'threshold-zero rider', 100, 'ag_alice');"
env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
  COLLOQUY_HANDLE="$cq_handle" COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 \
  RENDER_NOW="$render_now" TZ="$render_tz" NO_COLOR=1 \
  "$modern_bash" -c 'source "$1"; FRAME_SILENCE_THRESHOLD=0; cmd_digest --cursor "$2"' \
  _ "$cli" "$threshold_cursor" > "$tmp/out/frame-threshold-rider"
IFS= read -r threshold_rider_first < "$tmp/out/frame-threshold-rider"
assert_eq "threshold zero leaves the non-empty frame rider enabled" \
  '  ~ now 17:20 UTC · last look 0s ago · session 3h10m' "$threshold_rider_first"

json_quiet_cursor="$tmp/cursors/frame-json-quiet"
frame_max=$(sql "$db" 'SELECT IFNULL(MAX(id),0) FROM messages;')
printf '%s\nframe seeded=%s read=%s\n' "$frame_max" \
  "$((render_now - 11400))" "$((render_now - 2520))" > "$json_quiet_cursor"
cli_direct digest --cursor "$json_quiet_cursor" --json > "$tmp/out/frame-json-quiet"
if ! jq -e '.ok == true and (.data |
  keys_unsorted == ["frame","messages"]
  and .messages == []
  and .frame == {now:1785000000, now_iso:"2026-07-25T17:20:00+00:00",
                 since_last_read:2520, session_age:11400, cursor_id:'"$frame_max"'})
' "$tmp/out/frame-json-quiet" >/dev/null; then
  fail "quiet digest --json did not carry the complete reader frame"
fi
checked

tz_utc_cursor="$tmp/cursors/frame-tz-utc"
tz_kiritimati_cursor="$tmp/cursors/frame-tz-kiritimati"
render_tz=UTC
cli_direct digest --cursor "$tz_utc_cursor" --orient 1 --json > "$tmp/out/frame-tz-utc"
render_tz=Pacific/Kiritimati
cli_direct digest --cursor "$tz_kiritimati_cursor" --orient 1 --json > "$tmp/out/frame-tz-kiritimati"
render_tz=UTC
assert_eq "timezone changed machine epoch or non-presentation frame fields" \
  "$(jq -Sc '.data.frame | del(.now_iso)' "$tmp/out/frame-tz-utc")" \
  "$(jq -Sc '.data.frame | del(.now_iso)' "$tmp/out/frame-tz-kiritimati")"
assert_eq "timezone changed machine messages" \
  "$(jq -Sc '.data.messages' "$tmp/out/frame-tz-utc")" \
  "$(jq -Sc '.data.messages' "$tmp/out/frame-tz-kiritimati")"
if python3 - "$tmp/out/frame-tz-utc" "$tmp/out/frame-tz-kiritimati" <<'PY'
import datetime, json, sys
for path in sys.argv[1:]:
    frame = json.load(open(path))["data"]["frame"]
    parsed = int(datetime.datetime.fromisoformat(frame["now_iso"]).timestamp())
    if parsed != frame["now"]:
        raise SystemExit(1)
PY
then
  checked
else
  fail "now_iso did not parse to the frame's epoch instant"
fi

chat_run() {
  local session="$1" chat_now="$2"
  env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE=chat-reader COLLOQUY_SESSION="$session" \
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS=0 RENDER_NOW="$chat_now" TZ=UTC \
    NO_COLOR=1 TMUX=fixture TMUX_PANE=%fixture \
    "$modern_bash" -c '
      source "$1"
      tmux() { case "$1" in split-window) printf "%%fixture-tail" ;; *) return 0 ;; esac; }
      cmd_chat "#general"
    ' _ "$cli" </dev/null
}
chat_run session-one "$render_now" > "$tmp/out/chat-frame-first"
chat_run session-one "$((render_now + 60))" > "$tmp/out/chat-frame-second"
chat_run session-two "$((render_now + 60))" > "$tmp/out/chat-frame-other"
IFS= read -r chat_first < "$tmp/out/chat-frame-first"
IFS= read -r chat_second < "$tmp/out/chat-frame-second"
IFS= read -r chat_other < "$tmp/out/chat-frame-other"
assert_eq "first chat entry renders now only" '  ~ now 17:20 UTC' "$chat_first"
assert_eq "same chat session reports its previous look" \
  '  ~ now 17:21 UTC · last look 1m ago · session 1m' "$chat_second"
assert_eq "different chat sessions do not share a frame cursor" \
  '  ~ now 17:21 UTC' "$chat_other"
assert_contains "digest help states agent-shaped/human-runnable reach" \
  <(cli_direct digest --help) 'agent-shaped but human-runnable'
assert_contains "chat help states the shared human frame reach" \
  <(cli_direct chat --help) "human expression of digest's reader frame"

frame_env_prefix='COLLOQUY_''FRAME'
if scan -rn --exclude=regression-digest.sh --exclude-dir=__pycache__ \
     "$frame_env_prefix" "$repo_root/bin" "$repo_root/scripts" \
     > "$tmp/out/frame-env-scan"; then
  while IFS= read -r line; do printf '%s\n' "$line" >&2; done < "$tmp/out/frame-env-scan"
  fail "reader frame introduced a forbidden per-caller environment variable"
fi
checked
# A constant that cannot be found is now a loud failure rather than an empty
# string fed into arithmetic. No command substitution here, so
# scan_out's fatal path can actually abort this script.
scan_out -nE '^FRAME_ENABLED=' "$cli" || fail "CLI carries no FRAME_ENABLED constant"
frame_enabled_line=${SCAN_OUT%%:*}
scan_out -nE '^FRAME_SILENCE_THRESHOLD=' "$cli" \
  || fail "CLI carries no FRAME_SILENCE_THRESHOLD constant"
frame_threshold_line=${SCAN_OUT%%:*}
if (( frame_threshold_line == frame_enabled_line + 1 )); then
  checked
else
  fail "reader-frame constants are not one block"
fi

mkdir -p "$tmp/room_origin-core"
PYTHONPATH="$repo_root/lib" python3 - "$tmp/room_origin-core" > "$tmp/out/room_origin-core" <<'PY'
import os
import sqlite3
import sys

from colloquy import db

root = sys.argv[1]
count = 0


def ok(label, cond):
    global count
    if not cond:
        raise SystemExit("migration core: " + label)
    count += 1


# The last schema version BEFORE the uid migration, read out of the core's own append-only
# history rather than hardcoded — so this fixture stays honest as MIGRATIONS
# grows past it.
PRE = db.MIGRATIONS.index("ALTER TABLE messages ADD COLUMN agent_uid TEXT")

# One pre-migration fixture, covering every backfill outcome at once:
#   1 alice   live handle
#   2 bob     live handle
#   3 oldbob  alias -> ag_bob (tombstoned rename)
#   4 ghost   resolves to nothing: stays NULL
#   5 anon-wish-4242  no agent by design: stays NULL
#   6 nouid   live handle whose OWN uid is minted by this same ensure
# plus an alias row for 'alice' pointing at ag_bob, so precedence (live handle
# beats alias) is not merely asserted but contradicted if it inverts.
PLANT_AGENTS = (
    "INSERT INTO agents (handle, last_seen, joined_at, agent_uid, trust_domain) "
    "VALUES ('alice',1,1,'ag_alice','homelab'), ('bob',1,1,'ag_bob','homelab'), "
    "('nouid',1,1,NULL,'homelab')"
)
PLANT_ALIASES = (
    "INSERT INTO aliases (old_handle, agent_uid, renamed_at) "
    "VALUES ('oldbob','ag_bob',1), ('alice','ag_bob',1)"
)
PLANT_MESSAGES = (
    "INSERT INTO messages (id, ts, room, sender, body, bloom) VALUES "
    "(1,10,'#g','alice','a',100), (2,11,'#g','bob','b',90), "
    "(3,12,'#g','oldbob','c',80), (4,13,'#g','ghost','d',70), "
    "(5,14,'#wishlist','anon-wish-4242','e',60), (6,15,'#g','nouid','f',50)"
)


def premigration(path):
    conn = db.connect(path)
    conn.executescript(db.SCHEMA_BOOTSTRAP)
    for i in range(PRE):
        try:
            conn.execute(db.MIGRATIONS[i])
        except sqlite3.OperationalError:
            pass
    conn.execute("PRAGMA user_version = %d" % PRE)
    conn.execute(PLANT_AGENTS)
    conn.execute(PLANT_ALIASES)
    conn.execute(PLANT_MESSAGES)
    return conn


def uids(conn):
    return dict(conn.execute("SELECT id, agent_uid FROM messages"))


def uid_shape(conn):
    """uids(), with 'nouid''s freshly-minted (and therefore random) uid
    collapsed to a marker, so two independently migrated databases of the same
    fixture compare equal."""
    minted = conn.execute(
        "SELECT agent_uid FROM agents WHERE handle = 'nouid'"
    ).fetchone()[0]
    return {
        k: ("<minted>" if v is not None and v == minted else v)
        for k, v in uids(conn).items()
    }


def payload(conn):
    """Everything the backfill must NOT touch, byte for byte."""
    return "\n".join(
        "%s|%s|%s|%s|%s|%s" % r
        for r in conn.execute(
            "SELECT id, ts, room, sender, body, bloom FROM messages ORDER BY id"
        )
    )


# KNOWN-BAD: the DDL cuts applied without the backfill. Every uid assertion
# below is written so that this state fails it.
bad = premigration(os.path.join(root, "known-bad.db"))
for i in range(PRE, len(db.MIGRATIONS)):
    try:
        bad.execute(db.MIGRATIONS[i])
    except sqlite3.OperationalError:
        pass
bad.execute("PRAGMA user_version = %d" % len(db.MIGRATIONS))
bad_uids = uids(bad)
ok(
    "known-bad DDL-without-backfill leaves resolvable rows unattributed "
    "(the backfill assertions below are load-bearing)",
    bad_uids[1] is None and bad_uids[2] is None and bad_uids[3] is None,
)
ok(
    "known-bad state still reports the new user_version "
    "(this is exactly what the atomic unit must make unreachable)",
    bad.execute("PRAGMA user_version").fetchone()[0] == len(db.MIGRATIONS),
)
bad.close()

# GOOD PATH.
good_path = os.path.join(root, "migrated.db")
good = premigration(good_path)
before = payload(good)
db.ensure_db(good)
u = uids(good)
minted = good.execute(
    "SELECT agent_uid FROM agents WHERE handle = 'nouid'"
).fetchone()[0]
ok("backfill maps an exact live handle", u[1] == "ag_alice" and u[2] == "ag_bob")
ok("backfill maps an alias tombstone", u[3] == "ag_bob")
ok("a live handle beats an alias of the same string", u[1] == "ag_alice")
ok("an unresolvable sender stays NULL — never guessed", u[4] is None)
ok("an anon-wish sender stays NULL", u[5] is None)
ok(
    "agent uids are minted before messages are stamped",
    minted is not None and u[6] == minted,
)
ok("backfill never touches sender/body/ts/bloom", payload(good) == before)
ok("unresolved NULL count is reported", db.unattributed_message_count(good) == 2)
ok(
    "user_version lands on target",
    good.execute("PRAGMA user_version").fetchone()[0] == len(db.MIGRATIONS),
)
db.ensure_db(good)
ok("backfill is idempotent", uids(good) == u and payload(good) == before)
good_uids, good_payload = uid_shape(good), payload(good)
good.close()


class Boom(Exception):
    pass


class Fuse:
    """Connection proxy that lets `limit` execute() calls through and
    detonates on the next — failure injection after EVERY migration and
    backfill cut, not just a convenient one. It disarms as it fires so the
    rollback tx() issues on the way out is not itself intercepted."""

    def __init__(self, conn, limit):
        self._c = conn
        self._n = 0
        self._limit = limit
        self.fired = False

    def execute(self, *a, **k):
        if self._limit is not None and self._n >= self._limit:
            self._limit = None
            self.fired = True
            raise Boom()
        self._n += 1
        return self._c.execute(*a, **k)

    def executescript(self, *a, **k):
        return self._c.executescript(*a, **k)

    def __getattr__(self, name):
        return getattr(self._c, name)


cuts = 0
for limit in range(0, 200):
    path = os.path.join(root, "cut-%d.db" % limit)
    conn = premigration(path)
    fuse = Fuse(conn, limit)
    try:
        db.ensure_db(fuse)
    except Boom:
        pass
    if not fuse.fired:
        break
    cuts += 1
    # Invariant, checked at the instant after the crash: a database may
    # never report the new user_version while resolvable rows were skipped.
    ver = conn.execute("PRAGMA user_version").fetchone()[0]
    if ver == len(db.MIGRATIONS):
        ok(
            "crash at cut %d left no skipped-repair state at the new version"
            % limit,
            db.unattributed_message_count(conn) == 2,
        )
    # ...and the database is restartable: the next ensure completes it.
    db.ensure_db(conn)
    ok(
        "crash at cut %d is restartable to the identical final state" % limit,
        uid_shape(conn) == good_uids
        and payload(conn) == good_payload
        and conn.execute("PRAGMA user_version").fetchone()[0] == len(db.MIGRATIONS),
    )
    conn.close()
ok("failure injection covered every cut", cuts >= len(db.MIGRATIONS) - PRE)


class WindowFuse(Fuse):
    """Fires no exception; instead it probes, from a SECOND connection, at the
    moment just after a chosen statement — the DDL/backfill window a concurrent
    writer must not be able to slip a NULL-uid message into."""

    def __init__(self, conn, needle, probe):
        Fuse.__init__(self, conn, None)
        self.needle = needle
        self.probe = probe
        self.blocked = None

    def execute(self, sql, *a, **k):
        result = self._c.execute(sql, *a, **k)
        if self.blocked is None and self.needle in sql:
            try:
                self.probe.execute(
                    "INSERT INTO messages (ts, room, sender, body) "
                    "VALUES (1, '#race', 'sneaky', 'z')"
                )
                self.blocked = False
            except sqlite3.OperationalError:
                self.blocked = True
        return result


race_path = os.path.join(root, "race.db")
race = premigration(race_path)
probe = sqlite3.connect(race_path, timeout=0.2, isolation_level=None)
probe.execute("PRAGMA busy_timeout = 200")
window = WindowFuse(race, "ADD COLUMN agent_uid", probe)
db.ensure_db(window)
ok(
    "a concurrent writer cannot slip a NULL-uid row between DDL and backfill",
    window.blocked is True,
)
ok(
    "no sneaky row survived the migration window",
    race.execute("SELECT COUNT(*) FROM messages WHERE room = '#race'").fetchone()[0]
    == 0,
)
probe.close()
race.close()

print("checks=%d" % count)
PY
room_origin_core_checks=$(sed -n 's/^checks=//p' "$tmp/out/room_origin-core")
[[ -n "$room_origin_core_checks" ]] || fail "migration core migration/backfill checks produced no count"
checks=$((checks + room_origin_core_checks))

room_origin_local="$tmp/room_origin-local"
room_origin_srv="$tmp/room_origin-srv"
room_origin_client="$tmp/room_origin-client"
mkdir -p "$room_origin_local" "$room_origin_srv" "$room_origin_client"
room_origin_local_db="$room_origin_local/messages.db"
room_origin_srv_db="$room_origin_srv/messages.db"

room_origin_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
[[ "$room_origin_port" != "7777" ]] || fail "migration ephemeral port selection returned live port 7777"
room_origin_url="http://127.0.0.1:$room_origin_port"
env COLLOQUY_DB="$room_origin_srv_db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$room_origin_port" \
  "$daemon" >"$tmp/room_origin-daemon.log" 2>&1 &
room_origin_pid=$!
room_origin_healthy=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if curl -fsS --max-time 1 "$room_origin_url/health" >/dev/null 2>&1; then room_origin_healthy=1; break; fi
  kill -0 "$room_origin_pid" 2>/dev/null || break
  sleep 0.1
done
(( room_origin_healthy )) || fail "migration isolated daemon never became healthy"

room_origin_direct() {
  env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_local" XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$1" COLLOQUY_HTTP= NO_COLOR=1 "$cli" "${@:2}"
}
room_origin_http() {
  env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_client" XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$1" COLLOQUY_HTTP="$room_origin_url" COLLOQUY_HTTP_READS=1 NO_COLOR=1 \
    "$cli" "${@:2}"
}
room_origin_split() {
  env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_local" XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$1" COLLOQUY_HTTP="$room_origin_url" COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
    "$cli" "${@:2}"
}

room_origin_direct writer-init init >/dev/null
env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_client" XDG_CONFIG_HOME="$fixture_config" \
  COLLOQUY_HANDLE=writer-init COLLOQUY_HTTP= NO_COLOR=1 "$cli" init >/dev/null

room_origin_direct fresh-direct say '#room_origin' 'direct hello' >/dev/null 2>&1
room_origin_http fresh-http say '#room_origin' 'http hello' >/dev/null 2>&1
room_origin_stamp() {
  sql "$1" "SELECT IFNULL((SELECT agent_uid FROM messages WHERE sender = '$2'), '') || '|' || IFNULL((SELECT agent_uid FROM agents WHERE handle = '$2'), '');"
}
room_origin_direct_stamp=$(room_origin_stamp "$room_origin_local_db" fresh-direct)
room_origin_http_stamp=$(room_origin_stamp "$room_origin_srv_db" fresh-http)
assert_eq "direct say stamps the message with the writer's agent_uid" \
  "${room_origin_direct_stamp#*|}|${room_origin_direct_stamp#*|}" "$room_origin_direct_stamp"
assert_eq "daemon /say stamps the message with the writer's agent_uid" \
  "${room_origin_http_stamp#*|}|${room_origin_http_stamp#*|}" "$room_origin_http_stamp"
[[ "${room_origin_direct_stamp%%|*}" == ag_* ]] || fail "direct say stored an empty agent_uid"
[[ "${room_origin_http_stamp%%|*}" == ag_* ]] || fail "daemon /say stored an empty agent_uid"
checked
# KNOWN-BAD: a writer that inserts the message with no uid at all.
sql "$room_origin_local_db" "INSERT INTO messages (ts, room, sender, body) VALUES (1, '#room_origin', 'oldwriter', 'unstamped'); INSERT INTO agents (handle, last_seen, joined_at, agent_uid, trust_domain) VALUES ('oldwriter', 1, 1, 'ag_oldwriter', 'homelab');"
room_origin_old_stamp=$(room_origin_stamp "$room_origin_local_db" oldwriter)
assert_eq "pre-room_origin.1 writer construction fails the stamp assertion (test is load-bearing)" \
  "|ag_oldwriter" "$room_origin_old_stamp"

room_origin_direct anon-wish-4242 say '#wishlist' 'anon direct' >/dev/null 2>&1
room_origin_http anon-wish-4243 say '#wishlist' 'anon http' >/dev/null 2>&1
assert_eq "direct anon-wish post stays unattributed and creates no agent" '1|0' \
  "$(sql "$room_origin_local_db" "SELECT (SELECT COUNT(*) FROM messages WHERE sender='anon-wish-4242' AND agent_uid IS NULL) || '|' || (SELECT COUNT(*) FROM agents WHERE handle='anon-wish-4242');")"
assert_eq "daemon anon-wish post stays unattributed and creates no agent" '1|0' \
  "$(sql "$room_origin_srv_db" "SELECT (SELECT COUNT(*) FROM messages WHERE sender='anon-wish-4243' AND agent_uid IS NULL) || '|' || (SELECT COUNT(*) FROM agents WHERE handle='anon-wish-4243');")"

room_origin_now=$(date +%s)
room_origin_plant_chain() {
  sql "$1" <<SQL
INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, trust_domain, at, at_room, at_set_at)
  VALUES ('chain-c', 'wry', $room_origin_now, 1, 'ag_chain', 'homelab', 'chaining', '#cooler/room_origin', $room_origin_now);
INSERT INTO aliases (old_handle, agent_uid, renamed_at) VALUES ('chain-a', 'ag_chain', 1), ('chain-b', 'ag_chain', 1);
INSERT INTO messages (ts, room, sender, body, bloom, agent_uid) VALUES
  ($render_now, '#room_originchain', 'chain-a', 'oldest', 100, 'ag_chain'),
  ($render_now, '#room_originchain', 'chain-b', 'middle', 100, 'ag_chain'),
  ($room_origin_now, '#cooler/room_origin', 'chain-b', 'spoke at the cooler', 100, 'ag_chain');
SQL
}
room_origin_plant_chain "$room_origin_local_db"
room_origin_plant_chain "$room_origin_srv_db"

room_origin_chain_senders() {
  "$1" reader peek --json '#room_originchain' | jq -r '[.data[] | .sender + ":" + .agent_uid] | join(",")'
}
room_origin_expected_chain='chain-c:ag_chain,chain-c:ag_chain'
assert_eq "direct read presents the live handle for every alias of one uid" \
  "$room_origin_expected_chain" "$(room_origin_chain_senders room_origin_direct)"
assert_eq "HTTP read presents the live handle for every alias of one uid" \
  "$room_origin_expected_chain" "$(room_origin_chain_senders room_origin_http)"
assert_eq "COLLOQUY_HTTP_READS=0 read presents the live handle too" \
  "$room_origin_expected_chain" "$(room_origin_chain_senders room_origin_split)"
# KNOWN-BAD: the old handle-string join, replayed against the same rows.
assert_eq "pre-room_origin.1 handle join fails the alias-chain assertion (test is load-bearing)" \
  'chain-a:,chain-b:' \
  "$(sql "$room_origin_local_db" "SELECT group_concat(s, ',') FROM (SELECT m.sender || ':' || IFNULL(a.agent_uid,'') AS s FROM messages m LEFT JOIN agents a ON a.handle = m.sender WHERE m.room = '#room_originchain' ORDER BY m.id);")"

room_origin_plant_others() {
  sql "$1" "INSERT INTO messages (ts, room, sender, body, bloom, agent_uid) VALUES ($(date +%s), '#room_originothers', 'chain-a', 'one', 100, 'ag_chain'), ($(date +%s), '#room_originothers', 'chain-b', 'two', 100, 'ag_chain'), ($(date +%s), '#room_originothers', 'nomad-ghost', 'three', 100, NULL);"
}
room_origin_plant_others "$room_origin_local_db"
room_origin_plant_others "$room_origin_srv_db"
room_origin_direct newcomer say '#room_originothers' 'me too' 2>"$tmp/out/room_origin-ack-direct" >/dev/null
curl -fsS --max-time 5 -X POST -H 'Content-Type: application/json' "$room_origin_url/say" \
  -d '{"room":"#room_originothers","sender":"newcomer","body":"me too"}' \
  > "$tmp/out/room_origin-ack-http"
assert_contains "direct ack counts two aliases of one uid as one voice" \
  "$tmp/out/room_origin-ack-direct" '2 other(s) here in the last hour'
assert_eq "daemon ack counts two aliases of one uid as one voice" 2 \
  "$(jq -r '.others_1h' "$tmp/out/room_origin-ack-http")"
assert_eq "daemon ack last_sender is the CURRENT handle of the last other voice" \
  'nomad-ghost' "$(jq -r '.last_sender' "$tmp/out/room_origin-ack-http")"
assert_eq "pre-room_origin.1 distinct-sender count fails the identity assertion (test is load-bearing)" \
  3 "$(sql "$room_origin_local_db" "SELECT COUNT(DISTINCT sender) FROM messages WHERE room='#room_originothers' AND sender != 'newcomer';")"

room_origin_last_sender=$(sql "$room_origin_local_db" "SELECT COALESCE(a.handle, m.sender) FROM messages m LEFT JOIN agents a ON a.agent_uid = m.agent_uid WHERE m.room = '#room_originchain' ORDER BY m.id DESC LIMIT 1;")
assert_eq "a resolvable uid renders as the live handle" chain-c "$room_origin_last_sender"

room_origin_cooler_state() {
  jq -r '.[] | select(.room == "#cooler/room_origin") | ((.members | join(",")) + "|" + (.silent | join(",")))'
}
assert_eq "direct cooler freshness/membership follows the uid" 'chain-c|' \
  "$(PYTHONPATH="$repo_root/lib" python3 -c "
import json, time
from colloquy import core, db as cdb
print(json.dumps(core.conversations(cdb.connect('$room_origin_local_db'), now=int(time.time()), prefix=core.COOLER_PREFIX)))
" | room_origin_cooler_state)"
assert_eq "daemon cooler freshness/membership follows the uid" 'chain-c|' \
  "$(curl -fsS --max-time 5 "$room_origin_url/coolers" | room_origin_cooler_state)"
# KNOWN-BAD: `sender = handle` finds nothing for chain-c, so the agent reads
# as silent (and, once at_set_at ages out, as not present at all).
assert_eq "pre-room_origin.1 sender=handle freshness fails the cooler assertion (test is load-bearing)" \
  '' "$(sql "$room_origin_local_db" "SELECT IFNULL((SELECT MAX(ts) FROM messages WHERE room = '#cooler/room_origin' AND sender = 'chain-c'), '');")"
assert_eq "daemon /sky last-spoke follows the uid" "$room_origin_now" \
  "$(curl -fsS --max-time 5 "$room_origin_url/sky" | jq -r '.[] | select(.[0] == "chain-c") | .[5]')"
assert_eq "direct sky last-spoke follows the uid" "$room_origin_now" \
  "$(room_origin_direct reader who --json --all | jq -r '.data[] | select(.handle == "chain-c") | .last_spoke')"

room_origin_collide() {
  local rc
  "$1" room_origin-target say '#room_origincollide' 'target speaks first' >/dev/null 2>&1
  "$1" room_origin-source say '#room_origincollide' 'source speaks second' >/dev/null 2>&1
  "$1" room_origin-source claim --from room_origin-source room_origin-target >/dev/null 2>&1
  rc=$?
  printf '%s|' "$rc"
  sql "$2" "SELECT (SELECT agent_uid FROM messages WHERE body = 'target speaks first') || '|' || (SELECT agent_uid FROM messages WHERE body = 'source speaks second') || '|' || (SELECT agent_uid FROM agents WHERE handle = 'room_origin-target');"
}
room_origin_collide_direct=$(room_origin_collide room_origin_direct "$room_origin_local_db")
room_origin_collide_http=$(room_origin_collide room_origin_http "$room_origin_srv_db")
room_origin_assert_collision() {
  local label="$1" triple="${2#*|}" rc="${2%%|*}"
  local old_target="${triple%%|*}" rest="${triple#*|}"
  local claimant="${rest%%|*}" live="${rest#*|}"
  [[ "$rc" == 5 ]] || fail "$label: claim onto a held handle exited $rc, not 5 (conflict)"
  [[ "$old_target" == ag_* && "$claimant" == ag_* && "$live" == ag_* ]] \
    || fail "$label: expected three real uids, got '$triple'"
  [[ "$old_target" == "$live" ]] || fail "$label: the target handle was taken over"
  [[ "$old_target" != "$claimant" ]] \
    || fail "$label: old target history was re-attributed to the claimant"
  checked
}
room_origin_assert_collision "direct target-handle collision" "$room_origin_collide_direct"
room_origin_assert_collision "daemon target-handle collision" "$room_origin_collide_http"
# KNOWN-BAD: replay both pieces of the old construction — a direct claim that
# rewrote every source sender string to the target handle, then a handle join
# that attributed both rows to the claimant. Since the live rewrite was
# removed, the known-bad must plant it in the query rather than relying on
# current state to still be corrupt.
assert_eq "pre-room_origin.1 handle join re-attributes old target history (test is load-bearing)" \
  1 "$(sql "$room_origin_local_db" "SELECT COUNT(DISTINCT IFNULL(a.agent_uid,'')) FROM (SELECT 'room_origin-target' AS sender FROM messages WHERE room = '#room_origincollide') m LEFT JOIN agents a ON a.handle = m.sender;")"
assert_eq "old target history still renders under the handle it was written with" \
  'room_origin-target,room_origin-source' \
  "$(room_origin_direct reader peek --json '#room_origincollide' | jq -r '[.data[] | .sender] | join(",")')"

room_origin_uid_snapshot() { sql "$1" "SELECT group_concat(IFNULL(agent_uid,'-'), ',') FROM (SELECT agent_uid FROM messages ORDER BY id);"; }
room_origin_before_noop=$(room_origin_uid_snapshot "$room_origin_local_db")
room_origin_direct chain-c claim --from chain-c chain-c >/dev/null 2>&1
room_origin_direct room_origin-phantom claim --from room_origin-phantom-never room_origin-phantom-target >/dev/null 2>&1 || true
assert_eq "same-handle and phantom-source claims disturb no stored uid" \
  "$room_origin_before_noop" "$(room_origin_uid_snapshot "$room_origin_local_db")"

sql "$room_origin_local_db" "INSERT INTO messages (ts, room, sender, body, bloom, agent_uid) VALUES ($render_now, '#room_originroute', 'chain-c', 'LOCAL-STORE', 100, 'ag_chain');"
sql "$room_origin_srv_db" "INSERT INTO messages (ts, room, sender, body, bloom, agent_uid) VALUES ($render_now, '#room_originroute', 'chain-c', 'SERVER-STORE', 100, 'ag_chain');"
room_origin_route() { "$1" reader peek --json '#room_originroute' | jq -r '[.data[] | .body] | join(",")'; }
assert_eq "direct reads the local store" 'LOCAL-STORE' "$(room_origin_route room_origin_direct)"
assert_eq "full HTTP reads the daemon store" 'SERVER-STORE' "$(room_origin_route room_origin_http)"
assert_eq "COLLOQUY_HTTP_READS=0 reads the local store while writing over HTTP" \
  'LOCAL-STORE' "$(room_origin_route room_origin_split)"
room_origin_split split-writer say '#room_originroute' 'SPLIT-WRITE' >/dev/null 2>&1
assert_eq "COLLOQUY_HTTP_READS=0 writes land in the daemon store, stamped" \
  "1|1" \
  "$(sql "$room_origin_srv_db" "SELECT (SELECT COUNT(*) FROM messages WHERE body='SPLIT-WRITE') || '|' || (SELECT COUNT(*) FROM messages WHERE body='SPLIT-WRITE' AND agent_uid IS NOT NULL);")"
assert_eq "COLLOQUY_HTTP_READS=0 writes do NOT land in the local store" 0 \
  "$(sql "$room_origin_local_db" "SELECT COUNT(*) FROM messages WHERE body='SPLIT-WRITE';")"

room_origin_shared_direct() { env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_srv" XDG_CONFIG_HOME="$fixture_config" COLLOQUY_HANDLE=reader COLLOQUY_HTTP= NO_COLOR=1 "$cli" "$@"; }
room_origin_shared_http() { env COLLOQUY_DB= COLLOQUY_HOME="$room_origin_srv" XDG_CONFIG_HOME="$fixture_config" COLLOQUY_HANDLE=reader COLLOQUY_HTTP="$room_origin_url" COLLOQUY_HTTP_READS=1 NO_COLOR=1 "$cli" "$@"; }
room_origin_shared_a=$(room_origin_shared_direct peek --json '#room_originroute' | jq -r '[.data[] | .body] | join(",")')
room_origin_shared_b=$(room_origin_shared_http peek --json '#room_originroute' | jq -r '[.data[] | .body] | join(",")')
assert_eq "shared-store control cannot tell the transports apart" "$room_origin_shared_a" "$room_origin_shared_b"
if [[ "$(room_origin_route room_origin_direct)" == "$(room_origin_route room_origin_http)" ]]; then
  fail "split stores failed to distinguish the transports — the parity fixture is inert"
fi
checked

kill "$room_origin_pid" 2>/dev/null || true
wait "$room_origin_pid" 2>/dev/null || true
room_origin_pid=""

python3 "$repo_root/scripts/probe-write-goldens.py" > "$tmp/out/write-goldens" \
  || fail "probe-write-goldens.py failed"
assert_files_equal "daemon write goldens (status + body + state) changed" \
  "$repo_root/scripts/write-goldens.expected" "$tmp/out/write-goldens"
sed '3s/$/ TAMPERED/' "$tmp/out/write-goldens" > "$tmp/out/write-goldens-tampered"
if diff -q "$repo_root/scripts/write-goldens.expected" \
     "$tmp/out/write-goldens-tampered" >/dev/null 2>&1; then
  fail "write-golden comparison does not detect a changed report (test is inert)"
fi
checked
# The pre-extraction state, recorded rather than blessed: the baseline daemon
# rewrote history on claim, so its report said 'msg 1 #g renamed UID2' where
# the golden now says 'sayer'. Assert the old shape is gone, so a re-introduced
# history rewrite fails here by name and not just as a diff hunk.
if grep -q "msg 1 #g renamed " "$tmp/out/write-goldens"; then
  fail "/claim rewrote messages.sender (the pre-room_origin history rewrite is back)"
fi
checked

for identity_mode in direct http mixed; do
  identity_actual="$tmp/out/identity-$identity_mode"
  "$repo_root/scripts/probe-identity-goldens.sh" "$identity_mode" \
    > "$identity_actual" || fail "identity golden probe failed ($identity_mode)"
  assert_files_equal "identity spine changed ($identity_mode)" \
    "$repo_root/scripts/identity-goldens-$identity_mode.expected" \
    "$identity_actual"
done
cp "$tmp/out/identity-direct" "$tmp/out/identity-direct-tampered"
printf '%s\n' 'TAMPERED' >> "$tmp/out/identity-direct-tampered"
if diff -q "$repo_root/scripts/identity-goldens-direct.expected" \
     "$tmp/out/identity-direct-tampered" >/dev/null 2>&1; then
  fail "identity-golden comparison misses a changed transcript (test is inert)"
fi
checked

# KNOWN-BAD: remove ONLY cmd_join's touch_seen call from a private copy of the
# real CLI, then drive the same controlled-TMUX_PANE transcript. The successful
# join still writes its pane file and prints success, but resolve must become
# unregistered; therefore the golden above is load-bearing for the migrated
# touch_seen adapter rather than merely pinning join's presentation bytes.
identity_bad_dir="$tmp/identity-known-bad/bin"
mkdir -p "$identity_bad_dir" "$identity_bad_dir/../hooks"
cp "$repo_root/hooks/colloquy-python" "$identity_bad_dir/../hooks/"
python3 - "$repo_root/bin/colloquy" "$identity_bad_dir/colloquy" <<'PY'
import pathlib
import sys

src, dst = map(pathlib.Path, sys.argv[1:])
text = src.read_text(encoding="utf-8")
old = '''    printf '%s\\n' "$new" > "$CONFIG_DIR/handles/$(pathsafe "$pid")"
    touch_seen
    printf 'colloquy: handle = %s (this pane only)\\n' "$new"
'''
new = '''    printf '%s\\n' "$new" > "$CONFIG_DIR/handles/$(pathsafe "$pid")"
    : # KNOWN-BAD: touch_seen deliberately disabled by regression-digest
    printf 'colloquy: handle = %s (this pane only)\\n' "$new"
'''
if text.count(old) != 1:
    raise SystemExit("could not isolate cmd_join touch_seen call")
dst.write_text(text.replace(old, new), encoding="utf-8")
dst.chmod(0o755)
PY
COLLOQUY_IDENTITY_CLI="$identity_bad_dir/colloquy" \
COLLOQUY_IDENTITY_CORE_LIB="$repo_root/lib" \
  "$repo_root/scripts/probe-identity-goldens.sh" direct \
  > "$tmp/out/identity-direct-no-touch-seen" \
  || fail "identity known-bad probe failed to run"
if diff -q "$repo_root/scripts/identity-goldens-direct.expected" \
     "$tmp/out/identity-direct-no-touch-seen" >/dev/null 2>&1; then
  fail "identity golden misses a disabled join/touch_seen write (test is inert)"
fi
if ! grep -Fq '"handle":"golden-pane","agent_uid":"","trust_domain":"WS_DOMAIN"' \
     "$tmp/out/identity-direct-no-touch-seen"; then
  fail "identity known-bad did not specifically de-register the joined pane handle"
fi
checked

python3 "$repo_root/scripts/probe-state-machines.py" > "$tmp/out/state-machines" 2>&1 \
  || { cat "$tmp/out/state-machines" >&2; fail "probe-state-machines.py failed"; }
checked

python3 "$repo_root/scripts/probe-claim-atomicity.py" > "$tmp/out/claim-atomicity" \
  || fail "probe-claim-atomicity.py failed"
atom() { sed -n "s/^$1=//p" "$tmp/out/claim-atomicity"; }
assert_eq "an exception at any claim boundary must roll back completely" \
  "0/6" "$(atom inject_partial_transacted)"
assert_eq "SIGKILL mid-claim must recover all-old or all-new" \
  "all-old" "$(atom sigkill_transacted)"
# KNOWN-BAD: the same statements without db.tx() leave partial state — four of
# the six boundaries have already written something by the time they fire —
# and the SIGKILL leaves a half-renamed database. Both assertions above are
# therefore live.
assert_eq "de-transactionalized claim fails the rollback assertion (test is load-bearing)" \
  "4/6" "$(atom inject_partial_knownbad)"
assert_eq "de-transactionalized claim fails the SIGKILL assertion (test is load-bearing)" \
  "partial" "$(atom sigkill_knownbad)"
assert_eq "a phantom-source claim is a total no-op" ok "$(atom phantom_noop)"
assert_eq "merge keeps the source uid/facets and absorbs target presence" \
  "ag_000000000001|agent|opus|chipper|900" "$(atom merge_row)"
assert_eq "merge leaves exactly one live row for the uid" 1 "$(atom merge_live_uid_rows)"
assert_eq "merge writes the old-handle alias" ag_000000000001 "$(atom merge_alias)"
assert_eq "merge reports the pre-rename count of the source's messages" 2 \
  "$(atom merge_renamed)"
assert_eq "merge reports aliased" True "$(atom merge_aliased)"
assert_eq "merge does not rewrite messages.sender" "src,src,dst" \
  "$(atom merge_stored_senders)"
assert_eq "merge renders every message under the live handle" "dst,dst,dst" \
  "$(atom merge_rendered_senders)"
assert_eq "claim refuses a target registered to another uid" ok "$(atom conflict_registered)"
assert_eq "claim refuses a target aliased to another uid" ok "$(atom conflict_alias)"
assert_eq "unguarded claim takes over a registered target (test is load-bearing)" \
  takeover "$(atom conflict_registered_knownbad)"
assert_eq "unguarded claim takes over an aliased target (test is load-bearing)" \
  takeover "$(atom conflict_alias_knownbad)"
assert_eq "own-lineage reclaim still succeeds" ok "$(atom own_lineage_reclaim)"

dml_pattern='INSERT INTO|UPDATE [a-z_]+ SET|DELETE FROM'
scan_out -nE "$dml_pattern" "$daemon" || true
dml_hits=$SCAN_OUT
if [[ -n "$dml_hits" ]]; then
  printf '%s\n' "$dml_hits" >&2
  fail "colloquyd still carries write SQL of its own (it belongs in lib/colloquy/core.py)"
fi
checked
cp "$daemon" "$tmp/out/colloquyd-planted-dml"
printf '%s\n' '_STRAY = "UPDATE agents SET mood = NULL"' \
  >> "$tmp/out/colloquyd-planted-dml"
if ! scan -qE "$dml_pattern" "$tmp/out/colloquyd-planted-dml"; then
  fail "DML scan pattern misses a planted UPDATE (test is inert)"
fi
checked

python3 "$repo_root/scripts/probe-read-goldens.py" > "$tmp/out/read-goldens" \
  || fail "probe-read-goldens.py failed"
assert_files_equal "daemon read goldens (status + content-type + body) changed" \
  "$repo_root/scripts/read-goldens.expected" "$tmp/out/read-goldens"
sed '3s/$/ TAMPERED/' "$tmp/out/read-goldens" > "$tmp/out/read-goldens-tampered"
if diff -q "$repo_root/scripts/read-goldens.expected" \
     "$tmp/out/read-goldens-tampered" >/dev/null 2>&1; then
  fail "read-golden comparison does not detect a changed report (test is inert)"
fi
checked
assert_contains "a NULL-agent_uid row keeps its stored sender and empty enrichment" \
  "$tmp/out/read-goldens" '"ghost", "@alphabet not a mention", "", ""'
assert_eq "a NULL-agent_uid row must appear exactly once per read" 2 \
  "$(grep -o '"ghost"' "$tmp/out/read-goldens" | wc -l | tr -d ' ')"

python3 "$repo_root/scripts/probe-read-injection.py" > "$tmp/out/read-injection" \
  || fail "probe-read-injection.py failed"
inj() { sed -n "s/^$1=//p" "$tmp/out/read-injection"; }
assert_eq "a quote-carrying room must match nothing, not everything" 0 \
  "$(inj safe_peek_room)"
assert_eq "a quote-carrying mention handle must match nothing" 0 \
  "$(inj safe_peek_mention)"
assert_eq "GLOB metacharacters in a mention handle stay literal" 0 \
  "$(inj safe_glob_mention)"
assert_eq "a quote-carrying mood handle resolves to no mood" "''" "$(inj safe_mood)"
assert_eq "a quote-carrying resolve handle resolves to no uid" "''" \
  "$(inj safe_resolve)"
assert_eq "a statement terminator in a room leaves the schema intact" 1 \
  "$(inj safe_messages_table)"
# KNOWN-BAD: the same reads with the value spliced into the SQL text leak
# every row, honor the metacharacters as a pattern, read another agent's mood,
# and drop the messages table. Every assertion above is therefore live.
assert_eq "spliced room leaks rows (test is load-bearing)" 2 \
  "$(inj knownbad_peek_room)"
assert_eq "spliced mention leaks rows (test is load-bearing)" 2 \
  "$(inj knownbad_peek_mention)"
assert_eq "unescaped GLOB matches as a pattern (test is load-bearing)" 1 \
  "$(inj knownbad_glob_mention)"
assert_eq "spliced handle reads another agent's mood (test is load-bearing)" \
  "'wry'" "$(inj knownbad_mood)"
assert_eq "spliced room drops the table (test is load-bearing)" 0 \
  "$(inj knownbad_messages_table)"

awk '!/^[[:space:]]*#/' "$daemon" > "$tmp/out/colloquyd-code-only"
scan_out -nE 'SELECT |db_read\(' "$tmp/out/colloquyd-code-only" || true
select_hits=$SCAN_OUT
if [[ -n "$select_hits" ]]; then
  printf '%s\n' "$select_hits" >&2
  fail "colloquyd still carries read SQL of its own (it belongs in lib/colloquy/core.py)"
fi
checked
if ! scan -qF 'SELECT ' "$repo_root/lib/colloquy/core.py"; then
  fail "SELECT scan pattern matches nothing at all (test is inert)"
fi
checked

repo_version=$(tr -d '[:space:]' < "$repo_root/VERSION")
[[ -n "$repo_version" ]] || fail "version layout: repo VERSION is empty — fixture cannot assert anything"

assert_eq "version layout: checkout colloquy version reads bin/../VERSION" \
  "colloquy $repo_version" "$(NO_COLOR=1 "$cli" version)"

ephemeral_prefix="$tmp/ephemeral-prefix"
mkdir -p "$ephemeral_prefix/bin" "$ephemeral_prefix/libexec/colloquy/hooks" "$ephemeral_prefix/libexec/lib"
cp "$repo_root/hooks/colloquy-python" "$ephemeral_prefix/libexec/colloquy/hooks/"
cp "$cli" "$daemon" "$ephemeral_prefix/libexec/colloquy/"
cp "$repo_root/VERSION" "$ephemeral_prefix/libexec/colloquy/VERSION"
cp -R "$repo_root/lib/colloquy" "$ephemeral_prefix/libexec/lib/"
ln -s ../libexec/colloquy/colloquy "$ephemeral_prefix/bin/colloquy"
assert_eq "version layout: installed PATH symlink resolves VERSION beside the real source" \
  "colloquy $repo_version" "$(NO_COLOR=1 "$ephemeral_prefix/bin/colloquy" version)"

ephemeral_nodaemon_bin="$tmp/ephemeral-no-daemon-bin"
mkdir -p "$ephemeral_nodaemon_bin"
cat > "$ephemeral_nodaemon_bin/curl" <<'EOF'
#!/bin/sh
exit 7
EOF
chmod +x "$ephemeral_nodaemon_bin/curl"
ephemeral_direct_doctor=$(env PATH="$ephemeral_nodaemon_bin:$PATH" NO_COLOR=1 \
  COLLOQUY_DB= COLLOQUY_HOME="$tmp/ephemeral-direct-home" COLLOQUY_HTTP= \
  "$ephemeral_prefix/bin/colloquy" doctor 2>&1)
assert_contains "version layout: installed direct/no-daemon doctor reports client version" \
  <(printf '%s\n' "$ephemeral_direct_doctor") "  client version: $repo_version"

ephemeral_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
[[ "$ephemeral_port" != "7777" ]] || fail "ephemeral ephemeral port selection returned live port 7777"
env COLLOQUY_DB="$tmp/ephemeral-installed.db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$ephemeral_port" \
  "$ephemeral_prefix/libexec/colloquy/colloquyd" >"$tmp/ephemeral-daemon.log" 2>&1 &
ephemeral_pid=$!
ephemeral_health=""
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if ephemeral_health=$(curl -fsS --max-time 1 "http://127.0.0.1:$ephemeral_port/health" 2>/dev/null); then break; fi
  kill -0 "$ephemeral_pid" 2>/dev/null || break
  sleep 0.1
done
kill "$ephemeral_pid" 2>/dev/null || true
wait "$ephemeral_pid" 2>/dev/null || true
ephemeral_pid=""
assert_eq "version layout: installed daemon /health carries the sibling VERSION" \
  "ok colloquyd/$repo_version" "$ephemeral_health"

ephemeral_bare="$tmp/ephemeral-bare"
mkdir -p "$ephemeral_bare/pkg" "$ephemeral_bare/lib"
cp "$cli" "$daemon" "$ephemeral_bare/pkg/"
cp -R "$repo_root/lib/colloquy" "$ephemeral_bare/lib/"
assert_eq "version layout: no VERSION anywhere degrades to unknown, exit 0" \
  "colloquy unknown" "$(NO_COLOR=1 "$ephemeral_bare/pkg/colloquy" version)"
ephemeral_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
[[ "$ephemeral_port" != "7777" ]] || fail "ephemeral ephemeral port selection returned live port 7777"
env COLLOQUY_DB="$tmp/ephemeral-bare.db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$ephemeral_port" \
  "$ephemeral_bare/pkg/colloquyd" >"$tmp/ephemeral-bare-daemon.log" 2>&1 &
ephemeral_pid=$!
ephemeral_health=""
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if ephemeral_health=$(curl -fsS --max-time 1 "http://127.0.0.1:$ephemeral_port/health" 2>/dev/null); then break; fi
  kill -0 "$ephemeral_pid" 2>/dev/null || break
  sleep 0.1
done
kill "$ephemeral_pid" 2>/dev/null || true
wait "$ephemeral_pid" 2>/dev/null || true
ephemeral_pid=""
assert_eq "version layout: daemon with no VERSION anywhere still serves /health as unknown" \
  "ok colloquyd/unknown" "$ephemeral_health"

ephemeral_layout_scan() {
  local f
  for f in "$@"; do
    # grep, not scan: this function runs inside a command substitution, so a
    # fatal exit here would kill only the subshell. The top-of-script tool
    # assertion is what makes a missing scanner fail closed here.
    awk '!/^[[:space:]]*#/' "$f" \
      | grep -nE \
        '((exec|nohup|command|type|which|env)[[:space:]]+(-v[[:space:]]+)?colloquyd([[:space:]]|$))|(^[[:space:]]*colloquyd([[:space:]]|$))|libexec' \
      | sed "s|^|$f:|" || true
  done
}
ephemeral_hits=$(ephemeral_layout_scan "$cli" "$daemon" "$repo_root"/lib/colloquy/*.py)
if [[ -n "$ephemeral_hits" ]]; then
  printf '%s\n' "$ephemeral_hits" >&2
  fail "version layout: shipped code invokes colloquyd via PATH or hardcodes the opaque libexec layout"
fi
checked
cat > "$tmp/ephemeral-planted" <<'EOF'
exec colloquyd
daemon="$PREFIX/libexec/colloquy/colloquyd"
EOF
ephemeral_planted_hits=$(ephemeral_layout_scan "$tmp/ephemeral-planted")
[[ "$ephemeral_planted_hits" == *"exec colloquyd"* ]] \
  || fail "version layout: layout scan missed a planted PATH invocation of colloquyd (test is inert)"
[[ "$ephemeral_planted_hits" == *libexec* ]] \
  || fail "version layout: layout scan missed a planted hardcoded libexec path (test is inert)"
checked

"$repo_root/scripts/probe-ambient-cli-goldens.sh" \
  >"$tmp/out/ambient-cli-goldens" \
  || fail "ambient CLI transcript probe failed"
assert_files_equal "ambient CLI pre-migration goldens changed" \
  "$repo_root/scripts/ambient-cli-goldens.expected" \
  "$tmp/out/ambient-cli-goldens"
"$repo_root/scripts/probe-ambient-cli-goldens.sh" --suite at \
  >"$tmp/out/at-cli-goldens" \
  || fail "at CLI contract probe failed"
assert_files_equal "at additive CLI contract changed" \
  "$repo_root/scripts/at-cli-goldens.expected" "$tmp/out/at-cli-goldens"

"$repo_root/scripts/probe-cooler-cli-goldens.sh" \
  >"$tmp/out/cooler-cli-goldens" \
  || fail "cooler CLI transcript probe failed"
cooler_cmp=$(python3 "$repo_root/scripts/compare-cooler-goldens.py" \
  "$repo_root/scripts/cooler-cli-goldens.expected" \
  "$tmp/out/cooler-cli-goldens") \
  || fail "cooler goldens changed outside the enumerated exceptions (voice guard, ack id, --join usage exit, --json envelope)"
assert_eq "cooler goldens: every record but the voice-guard, ack-id, --join usage and --json envelope cases is frozen" \
  'frozen=99 guard=3 ack=3 usage=3 envelope=6' "$cooler_cmp"

python3 - "$tmp/out/ambient-cli-goldens" \
  "$tmp/out/ambient-cli-goldens-known-bad" <<'PY'
import sys
text = open(sys.argv[1], encoding="utf-8").read()
unset_hex = "28756e736574290a"
for transport in ("direct", "mixed"):
    old = "[%s/mood-unknown]\nrc=0\nstdout.hex=-" % transport
    new = "[%s/mood-unknown]\nrc=0\nstdout.hex=%s" % (transport, unset_hex)
    if old not in text:
        raise SystemExit("missing mood block: " + transport)
    text = text.replace(old, new, 1)
open(sys.argv[2], "w", encoding="utf-8").write(text)
PY
if diff -q "$repo_root/scripts/ambient-cli-goldens.expected" \
     "$tmp/out/ambient-cli-goldens-known-bad" >/dev/null 2>&1; then
  fail "ambient golden accepted the prototype's unknown-mood byte drift"
fi
checked

cli_split() {
  env COLLOQUY_DB= COLLOQUY_HOME="$fixture_home" XDG_CONFIG_HOME="$fixture_config" \
    COLLOQUY_HANDLE="$cq_handle" COLLOQUY_SESSION="$cq_session" \
    RENDER_NOW="$render_now" TZ="$render_tz" \
    COLLOQUY_HTTP="$http_url" COLLOQUY_HTTP_READS=0 NO_COLOR=1 \
    "$cli" "$@"
}

for transport in direct http split; do
  case "$transport" in
    direct) at_cli=cli_direct ;;
    http)   at_cli=cli_http ;;
    split)  at_cli=cli_split ;;
  esac
  cq_handle="at-unset-$transport"
  set +e
  "$at_cli" at >"$tmp/out/at-unset-$transport.stdout" \
    2>"$tmp/out/at-unset-$transport.stderr"
  at_rc=$?
  set -e
  assert_eq "at unset ($transport) exits not-found" 3 "$at_rc"
  assert_empty "at unset ($transport) stdout is empty" \
    "$tmp/out/at-unset-$transport.stdout"
  assert_eq "at unset ($transport) speaks exact absence" \
    "colloquy: nowhere — no presence set for at-unset-$transport"$'\n'"  try: colloquy at '#room'   (reads and say never set it)" \
    "$(< "$tmp/out/at-unset-$transport.stderr")"
done

for transport in direct http split; do
  case "$transport" in
    direct) at_cli=cli_direct ;;
    http)   at_cli=cli_http ;;
    split)  at_cli=cli_split ;;
  esac
  cq_handle="at-$transport"
  "$at_cli" at '#ambient' >"$tmp/out/at-set-$transport"
  assert_empty "at set ($transport) stays quiet" "$tmp/out/at-set-$transport"
  assert_eq "at read ($transport) returns the normalized room" '#ambient' \
    "$("$at_cli" at)"
done

cq_handle=at-direct
at_before=$(sql "$db" "SELECT IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-direct';")
cli_direct who --json >/dev/null
cli_direct sky --json >/dev/null
cli_direct rooms --json >/dev/null
cli_direct mood >/dev/null
cli_direct status --plain >/dev/null
cli_direct peek '#ambient' -q >/dev/null
at_after_reads=$(sql "$db" "SELECT IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-direct';")
assert_eq "ambient reads do not mutate presence" "$at_before" "$at_after_reads"
cli_direct say -q '#ambient' 'plain say does not set or move presence'
at_after_say=$(sql "$db" "SELECT IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-direct';")
assert_eq "direct say does not mutate presence" "$at_before" "$at_after_say"
cq_handle=at-http
http_at_before=$(sql "$db" "SELECT IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-http';")
cli_http say -q '#ambient' 'HTTP say does not set or move presence'
http_at_after=$(sql "$db" "SELECT IFNULL(at,'') || '|' || IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-http';")
assert_eq "HTTP say does not mutate presence" "$http_at_before" "$http_at_after"

ambient_now=$(date +%s)
core_ambient=$(PYTHONPATH="$repo_root/lib" python3 - "$db" "$ambient_now" <<'PY'
import json, sys
from colloquy import core, db
conn = db.connect(sys.argv[1])
rows = core.rooms(conn, now=int(sys.argv[2]), with_presence=True)
row = next(r for r in rows if r[0] == "#ambient")
print(json.dumps(row, separators=(",", ":")))
PY
)
if jq -e 'length == 5 and .[3] == ["at-direct","at-http","at-split"] and .[4] == 3' \
    <<<"$core_ambient" >/dev/null; then
  checked
else
  fail "core-only /rooms presence enrichment wrong: $core_ambient"
fi

sql "$db" "INSERT INTO agents(handle,last_seen,joined_at,at,at_room,at_set_at,agent_uid,trust_domain) VALUES('at-silent-only',$ambient_now,$ambient_now,'silent only','#silent-only',$ambient_now,'ag_at_silent_only','homelab');"
known_bad_silent=$(sql "$db" \
  "SELECT room FROM messages GROUP BY room HAVING room='#silent-only';")
assert_eq "known-bad message-only rooms omits silent presence (test is live)" \
  '' "$known_bad_silent"
silent_only=$(PYTHONPATH="$repo_root/lib" python3 - "$db" "$ambient_now" <<'PY'
import json, sys
from colloquy import core, db
conn = db.connect(sys.argv[1])
rows = core.rooms(conn, now=int(sys.argv[2]), with_presence=True)
print(json.dumps(next((r for r in rows if r[0] == "#silent-only"), None),
                 separators=(",", ":")))
PY
)
assert_eq "core-only rooms includes a fresh silent presence-only room" \
  '["#silent-only",0,'"$ambient_now"',["at-silent-only"],1]' "$silent_only"
if cli_direct rooms --json --all | jq -e 'any(.data[]; .room == "#silent-only")' >/dev/null; then
  fail "public direct rooms exposed core-only presence enrichment"
fi
checked
rooms_wire=$(curl -fsS --max-time 5 "$http_url/rooms")
if jq -e 'all(.[]; length == 3)' <<<"$rooms_wire" >/dev/null; then
  checked
else
  fail "/rooms wire grew during frozen phase 3: $rooms_wire"
fi

cq_handle=at-stale
cli_direct at '#stale-presence'
sql "$db" "UPDATE agents SET at_set_at=1 WHERE handle='at-stale';"
stale_stored_before=$(sql "$db" "SELECT IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-stale';")
for transport in direct http; do
  case "$transport" in direct) at_cli=cli_direct ;; http) at_cli=cli_http ;; esac
  set +e
  stale_out=$("$at_cli" at 2>&1)
  stale_rc=$?
  set -e
  assert_eq "expired at read ($transport) exits not-found" 3 "$stale_rc"
  assert_eq "expired at read ($transport) speaks absence" \
    "colloquy: nowhere — no presence set for at-stale"$'\n'"  try: colloquy at '#room'   (reads and say never set it)" \
    "$stale_out"
done
stale_stored_after=$(sql "$db" "SELECT IFNULL(at_room,'') || '|' || IFNULL(at_set_at,0) FROM agents WHERE handle='at-stale';")
assert_eq "expired presence read does not clear storage" \
  "$stale_stored_before" "$stale_stored_after"

for transport in direct http split; do
  case "$transport" in direct) at_cli=cli_direct ;; http) at_cli=cli_http ;; split) at_cli=cli_split ;; esac
  cq_handle="at-$transport"
  "$at_cli" at --leave >"$tmp/out/at-leave-$transport"
  assert_empty "at --leave ($transport) stays quiet" "$tmp/out/at-leave-$transport"
done

"$repo_root/scripts/probe-agent-readiness.sh"
checked

"$repo_root/scripts/probe-agent-skill.sh"
checked

"$repo_root/scripts/probe-claude-hook.sh"
checked

"$repo_root/scripts/probe-codex-hook-adapter.sh"
checked

"$repo_root/scripts/probe-agy-adapter.sh"
checked

"$repo_root/scripts/probe-db-path.sh"
checked

"$repo_root/scripts/probe-error-messages.sh" >"$tmp/out/error-messages" 2>&1 \
  || { cat "$tmp/out/error-messages" >&2; fail "error-message probe failed"; }
checked

for probe in probe-exit-honesty probe-exit-table probe-first-touch probe-coin-identity \
             probe-trust-domain probe-store-perms probe-store-fs probe-unix-socket probe-prune probe-room-linebreak probe-listener-fence probe-no-egress \
             probe-no-redirects probe-foreign-200 probe-garbled-listener probe-hostile-rows probe-cwd-imports probe-no-bytecode probe-mcp \
             probe-mcp-config probe-mcpb probe-surface probe-tail-reap \
             probe-fixture-reap probe-argparse probe-digest-first-sight probe-help-all probe-plugin-install-path \
             probe-help-width; do
  if [[ ( "$probe" == probe-exit-honesty || "$probe" == probe-exit-table ) && ( "$(id -u)" == 0 || -n "${CQ_SIMULATE_ROOT:-}" ) ]]; then
    echo "regression-digest: SKIP $probe: running as root${CQ_SIMULATE_ROOT:+ (simulated by CQ_SIMULATE_ROOT)}, which ignores the directory modes its read-only cases need"
    continue
  fi
  "$repo_root/scripts/$probe.sh" >"$tmp/out/$probe" 2>&1 \
    || { cat "$tmp/out/$probe" >&2; fail "$probe failed"; }
  grep -h 'SKIP' "$tmp/out/$probe" | sed "s/^/regression-digest: ($probe) /" || true
  decoy_check "$probe"
  checked
done

"$repo_root/scripts/check-install-skew.sh" --self-test >"$tmp/out/install-skew" 2>&1 \
  || { cat "$tmp/out/install-skew" >&2; fail "install skew self-test failed"; }
checked

python3 "$repo_root/scripts/probe-cooler-display.py" >"$tmp/out/cooler-display" 2>&1 \
  || { cat "$tmp/out/cooler-display" >&2; fail "cooler display probe failed"; }
checked

"$repo_root/scripts/probe-terminal-a11y.sh" >"$tmp/out/terminal-a11y" 2>&1 \
  || { cat "$tmp/out/terminal-a11y" >&2; fail "terminal accessibility probe failed"; }
checked
decoy_check "the whole run"
checked
printf 'regression-digest: OK (%d checks; direct sqlite == isolated HTTP on port %s)\n' "$checks" "$port"
