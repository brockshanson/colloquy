#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-garbled-listener
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"

command -v jq >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
  || { echo "probe-garbled-listener: missing required tool: jq or python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-garbled.XXXXXX")
srv_pid=''
cleanup() {
  [[ -n "$srv_pid" ]] && kill "$srv_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

cat >"$tmp/listener.py" <<'PY'
import os, socket, sys, threading
tmp = sys.argv[1]

def serve(conn):
    with conn:
        mode = open(tmp + "/mode").read().strip()
        if mode == "ssh":
            conn.sendall(b"SSH-2.0-OpenSSH_9.6\r\n")
            conn.settimeout(1)
            try:
                conn.recv(65536)
            except OSError:
                pass
            return
        conn.settimeout(2)
        data = b""
        try:
            while b"\r\n\r\n" not in data:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                data += chunk
        except OSError:
            pass
        conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n"
                     b"Content-Length: 100\r\nConnection: close\r\n\r\n"
                     b"[[1,\"2026-")

s = socket.socket()
s.bind(("127.0.0.1", 0))
s.listen(16)
with open(tmp + "/url.tmp", "w") as f:
    f.write("http://127.0.0.1:%d\n" % s.getsockname()[1])
os.rename(tmp + "/url.tmp", tmp + "/url")
while True:
    c, _ = s.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
PY

echo ssh >"$tmp/mode"
python3 "$tmp/listener.py" "$tmp" 2>"$tmp/listener.err" &
srv_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -s "$tmp/url" ]] && break; sleep 0.1; done
if [[ ! -s "$tmp/url" ]]; then
  echo "probe-garbled-listener: listener never came up:" >&2
  cat "$tmp/listener.err" >&2
  exit 1
fi
read -r url <"$tmp/url"
echo "== garbled listener at $url =="

banner=$(python3 -c '
import socket, sys, urllib.parse
u = urllib.parse.urlsplit(sys.argv[1])
s = socket.create_connection((u.hostname, u.port), timeout=5)
print(s.recv(64).decode().strip())' "$url" 2>&1)
if [[ "$banner" == SSH-2.0-* ]]; then
  ok "known-bad setup: the listener answers with an SSH banner"
else
  bad "the listener did not send its banner ($banner) — the checks below would prove nothing"
fi

check() {
  local want_json=''
  if [[ "$1" == --json ]]; then want_json=1; shift; fi
  local label=$1; shift
  local mode rc lines leaked='' passed=''
  for mode in ssh truncated; do
    echo "$mode" >"$tmp/mode"
    "$fixture" -- env COLLOQUY_HTTP="$url" COLLOQUY_FIXTURE_HTTP="$url" \
      COLLOQUY_HANDLE=garbled-probe "$@" >"$tmp/out" 2>"$tmp/err" </dev/null
    rc=$?
    lines=$(grep -c '^colloquy:' "$tmp/err")
    if [[ "$rc" -ne 1 ]]; then
      leaked+=" $mode(exit $rc)"
    elif grep -q 'Traceback' "$tmp/out" "$tmp/err"; then
      leaked+=" $mode(traceback)"
    elif [[ -n "$want_json" ]]; then
      if ! cat "$tmp/out" "$tmp/err" | grep -v '^with-fixture' \
           | jq -se 'length == 2 and .[0].ok == false and .[0].error == .[1] and (.[1].error | type) == "string" and (.[1].message | type) == "string"' >/dev/null 2>&1; then
        leaked+=" $mode(not one --json error envelope: $(grep -v '^with-fixture' "$tmp/out" "$tmp/err" | head -c 120))"
      else
        passed+=" $mode"
      fi
    elif [[ "$lines" -ne 1 ]]; then
      leaked+=" $mode($lines colloquy: lines)"
    else
      passed+=" $mode"
    fi
  done
  if [[ -z "$leaked" ]]; then
    ok "$label: one-line failure for$passed"
  else
    bad "$label:$leaked"
  fi
}

wire_call='import sys; sys.path.insert(0, sys.argv[1])
from colloquy import wire
try:
    if sys.argv[2] == "get":
        wire.get("/peek?room=%23g&n=1")
    else:
        wire.post("/say", {"room": "#g", "sender": "garbled-probe", "body": "x"})
except wire.WireError as e:
    print("colloquy: " + wire.fail_msg("x", sys.argv[2], e), file=sys.stderr)
    sys.exit(1)'
check "wire.get (GET /peek)"  python3 -c "$wire_call" "$repo_root/lib" get
check "wire.post (POST /say)" python3 -c "$wire_call" "$repo_root/lib" post
check "cli say"               "$cli" say '#g' 'garbled probe'
check --json "cli say --json" "$cli" say --json '#g' 'garbled probe'
check "cli peek"              "$cli" peek '#g' -n 1
check --json "cli peek --json" "$cli" peek --json '#g' -n 1
check "cli who"               "$cli" who
check "cli rooms"             "$cli" rooms
check "cli mood (read)"       "$cli" mood
check "cli claim"             "$cli" claim --from garbled-a garbled-b
check "cli iam"               "$cli" iam --role probe

if (( fails > 0 )); then
  printf 'probe-garbled-listener: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-garbled-listener: OK (%d checks; SSH banner and truncated reply both refused in one line)\n' "$checks"
