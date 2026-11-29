#!/usr/bin/env bash
set -u
unset COLLOQUY_HTTP COLLOQUY_HTTP_READS COLLOQUY_DB COLLOQUY_HOME

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib-loopback.sh
source "$ROOT/scripts/lib-loopback.sh"
cq_require_loopback probe-error-messages
CLI="$ROOT/bin/colloquy"
DAEMON="$ROOT/bin/colloquyd"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cq-errprobe.XXXXXX")"
export XDG_CONFIG_HOME="$TMP/config" XDG_DATA_HOME="$TMP/data"
export COLLOQUY_HOME="$TMP/store" COLLOQUY_DB="$TMP/store/messages.db"
export COLLOQUY_HANDLE=probe-errors COLLOQUY_QUIET_ANON=1
mkdir -p "$XDG_CONFIG_HOME" "$COLLOQUY_HOME"

PIDS=()
cleanup() {
  local p
  for p in "${PIDS[@]+"${PIDS[@]}"}"; do kill "$p" 2>/dev/null; done
  chmod -R u+rwx "$TMP" 2>/dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT

FAILS=0
ok()  { printf '  ok   %s\n' "$*"; }
bad() { printf '  FAIL %s\n' "$*"; FAILS=$((FAILS + 1)); }

# Run with a hard wall-clock bound (no GNU timeout on stock macOS).
bounded() { local secs="$1"; shift; perl -e 'alarm shift; exec @ARGV' "$secs" "$@"; }

OUT="$TMP/out" ERR="$TMP/err"
run() { "$@" >"$OUT" 2>"$ERR"; RC=$?; }

show() { sed 's/^/       | /' "$ERR" | head -8; }

assert_house_form() { # <label> <want-rc>
  local label="$1" want="$2"
  if grep -q 'Traceback' "$ERR"; then
    bad "$label: printed a Python traceback (rc=$RC)"; show; return
  fi
  local next_pattern='^  try: '
  case "$label" in
    colloquyd*) next_pattern='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z pid=[0-9]+   try: ' ;;
  esac
  if ! grep -qE "$next_pattern" "$ERR"; then
    bad "$label: no 'try:' next-command line (rc=$RC)"; show; return
  fi
  if [[ "$RC" != "$want" ]]; then
    bad "$label: exit $RC, want $want"; show; return
  fi
  ok "$label: exit $RC, names a next step"
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

start_daemon() { # <db> <port>
  env COLLOQUY_DB="$1" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$2" \
    python3 "$DAEMON" >"$TMP/daemon-$2.log" 2>&1 &
  PIDS+=("$!")
  local _
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    curl -fsS "http://127.0.0.1:$2/health" >/dev/null 2>&1 && return 0
    sleep 0.1
  done
  echo "probe-error-messages: fixture daemon on $2 never came up" >&2
  cat "$TMP/daemon-$2.log" >&2
  exit 1
}

PORT=$(free_port)
start_daemon "$TMP/http.db" "$PORT"
BASE="http://127.0.0.1:$PORT"

echo "== 1. unwritable database directory =="
mkdir -p "$TMP/ro"; chmod 500 "$TMP/ro"
COLLOQUY_DB="$TMP/ro/sub/messages.db" run "$CLI" say '#t' 'hello'
assert_house_form "say, unwritable COLLOQUY_DB dir" 1
grep -q "$TMP/ro/sub" "$ERR" || bad "unwritable: message does not name the directory"

echo "== 2. corrupt database =="
head -c 9000 /dev/urandom >"$TMP/corrupt.db"
COLLOQUY_DB="$TMP/corrupt.db" run "$CLI" say '#t' 'hello'
assert_house_form "say, corrupt database" 1
COLLOQUY_DB="$TMP/corrupt.db" run "$CLI" peek --all
assert_house_form "peek, corrupt database" 1

echo "== 3. malformed COLLOQUY_HTTP on a write =="
COLLOQUY_HTTP='not a url' run "$CLI" say '#t' 'hello'
assert_house_form "say, COLLOQUY_HTTP='not a url'" 2
grep -q "not a url" "$ERR" || bad "bad URL: message does not echo the value"
COLLOQUY_HTTP='http://127.0.0.1:notaport' run "$CLI" say '#t' 'hello'
assert_house_form "say, COLLOQUY_HTTP with a non-numeric port" 2

echo "== 4. daemon port already in use =="
run bounded 10 env COLLOQUY_DB="$TMP/second.db" COLLOQUY_HTTP_HOST=127.0.0.1 \
  COLLOQUY_HTTP_PORT="$PORT" python3 "$DAEMON"
assert_house_form "colloquyd on a port in use" 1
grep -q "$PORT" "$ERR" || bad "port in use: message does not name the port"
if grep -qiE 'already running|probably another colloquyd' "$ERR"; then
  bad "port in use: hint vouches for whatever holds the port"
fi
grep -q 'lsof -nP' "$ERR" || bad "port in use: hint does not say how to identify the listener"

echo "== 5. daemon bad port =="
run bounded 10 env COLLOQUY_DB="$TMP/third.db" COLLOQUY_HTTP_HOST=127.0.0.1 \
  COLLOQUY_HTTP_PORT=seven python3 "$DAEMON"
assert_house_form "colloquyd COLLOQUY_HTTP_PORT=seven" 2
run bounded 10 env COLLOQUY_DB="$TMP/third.db" COLLOQUY_HTTP_HOST=127.0.0.1 \
  COLLOQUY_HTTP_PORT=99999 python3 "$DAEMON"
assert_house_form "colloquyd COLLOQUY_HTTP_PORT=99999" 2

echo "== 6. oversized body: one limit, stated, same on both transports =="
big=$(python3 -c 'print("x"*70000, end="")')
run "$CLI" say '#big' "$big"
d_rc=$RC; cp "$ERR" "$TMP/big-direct.err"
assert_house_form "say 70 KB, direct" 2
COLLOQUY_HTTP="$BASE" run "$CLI" say '#big' "$big"
h_rc=$RC; cp "$ERR" "$TMP/big-http.err"
assert_house_form "say 70 KB, HTTP" 2
if grep -q 'colloquy doctor' "$ERR"; then
  bad "say 70 KB, HTTP: still sends the operator to doctor for a size refusal"
fi
grep -qE 'limit [0-9]+ bytes' "$ERR" || bad "say 70 KB: error does not state the limit"
if [[ "$d_rc" == "$h_rc" ]] && cmp -s "$TMP/big-direct.err" "$TMP/big-http.err"; then
  ok "70 KB: identical exit code and stderr on direct and HTTP"
else
  bad "70 KB: transports disagree (direct rc=$d_rc, http rc=$h_rc)"
  diff "$TMP/big-direct.err" "$TMP/big-http.err" | sed 's/^/       | /'
fi
code=$(python3 - "$BASE" <<'PY'
import json, sys, urllib.request, urllib.error
req = urllib.request.Request(sys.argv[1] + "/say",
    data=json.dumps({"room": "#big", "sender": "raw", "body": "x" * 40000}).encode(),
    headers={"Content-Type": "application/json"})
try:
    urllib.request.urlopen(req, timeout=5)
    print("201|")
except urllib.error.HTTPError as e:
    print("%d|%s" % (e.code, e.read().decode().strip()))
PY
)
case "$code" in
  400\|*"limit"*) ok "raw POST /say over the limit → 400 naming the limit" ;;
  *) bad "raw POST /say over the limit → $code" ;;
esac

echo "== 7. COLLOQUY_HANDLE charset =="
COLLOQUY_HANDLE='bad handle!' run "$CLI" say '#t' 'hello'
assert_house_form "say with COLLOQUY_HANDLE='bad handle!'" 2
grep -q "bad handle!" "$ERR" || bad "handle charset: message does not echo the value"

echo "== 8. tail -n1 =="
"$CLI" say '#tailn' 'the one scrollback row' >/dev/null 2>&1
run bounded 3 "$CLI" tail '#tailn' -n1
if grep -q 'unknown tail flag' "$ERR" || [[ "$RC" == 2 ]]; then
  bad "tail -n1: refused (rc=$RC)"; show
elif grep -q 'the one scrollback row' "$OUT"; then
  ok "tail -n1: accepted, printed one scrollback row"
else
  bad "tail -n1: neither refused nor showed the row (rc=$RC)"; show
fi

echo "== 9. iam with a positional value =="
run "$CLI" iam probe
assert_house_form "iam probe" 2
if grep -q "unknown flag 'probe'" "$ERR"; then
  bad "iam probe: still calls a positional value an unknown flag"
fi

echo "== 10. at with no presence set =="
COLLOQUY_HANDLE=probe-nowhere run "$CLI" at
assert_house_form "at (unset presence)" 3
grep -q '^colloquy: ' "$ERR" || bad "at unset: no 'colloquy:' prefix"
[[ -s "$OUT" ]] && bad "at unset: wrote to stdout"

echo "== 11. peek with a malformed COLLOQUY_HTTP =="
COLLOQUY_HTTP='not a url' run "$CLI" peek --all
assert_house_form "peek, COLLOQUY_HTTP='not a url'" 2

echo
if (( FAILS )); then
  echo "probe-error-messages: FAIL ($FAILS)"
  exit 1
fi
echo "probe-error-messages: PASS"
