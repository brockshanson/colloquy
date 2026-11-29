#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"

command -v python3 >/dev/null 2>&1 \
  || { echo "probe-foreign-200: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-foreign-200.XXXXXX")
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
import http.server, os, sys, threading
import socket; socket.getfqdn = lambda name="": name or "localhost"
tmp = sys.argv[1]
BODIES = {
    "html": ("text/html", b"<html>hi</html>"),
    "json": ("application/json", b'{"status":"ok"}'),
    "empty": ("text/plain", b""),
}

class Foreign(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        ctype, body = BODIES[open(tmp + "/mode").read().strip()]
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = do_POST = handle_any

s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Foreign)
threading.Thread(target=s.serve_forever, daemon=True).start()
with open(tmp + "/url.tmp", "w") as f:
    f.write("http://127.0.0.1:%d\n" % s.server_address[1])
os.rename(tmp + "/url.tmp", tmp + "/url")
threading.Event().wait()
PY

echo html >"$tmp/mode"
python3 "$tmp/listener.py" "$tmp" 2>"$tmp/listener.err" &
srv_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -s "$tmp/url" ]] && break; sleep 0.1; done
if [[ ! -s "$tmp/url" ]]; then
  echo "probe-foreign-200: listener never came up:" >&2
  cat "$tmp/listener.err" >&2
  exit 1
fi
read -r url <"$tmp/url"
echo "== foreign listener at $url =="

status=$(python3 -c '
import sys, urllib.request
o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
print(o.open(sys.argv[1] + "/peek?room=%23g", timeout=5).status)' "$url" 2>&1)
if [[ "$status" == 200 ]]; then
  ok "known-bad setup: a plain urllib GET of the listener gets 200"
else
  bad "the listener did not answer 200 ($status) — nonzero exits below would prove nothing"
fi

check() {
  local label=$1; shift
  local mode rc leaked='' passed=''
  for mode in html json empty; do
    echo "$mode" >"$tmp/mode"
    "$fixture" -- env COLLOQUY_HTTP="$url" COLLOQUY_FIXTURE_HTTP="$url" \
      COLLOQUY_HANDLE=foreign-probe "$@" >"$tmp/out" 2>&1 </dev/null
    rc=$?
    if [[ "$rc" -eq 0 ]]; then
      leaked+=" $mode(exit 0: $(grep -v '^with-fixture' "$tmp/out" | tail -n 1))"
    elif grep -q 'posted' "$tmp/out"; then
      leaked+=" $mode(exit $rc but said posted)"
    else
      passed+=" $mode"
    fi
  done
  if [[ -z "$leaked" ]]; then
    ok "$label: refused for$passed"
  else
    bad "$label: treated a foreign 200 as success for:$leaked"
  fi
}

wire_get='import sys; sys.path.insert(0, sys.argv[1])
from colloquy import wire
print(wire.get("/peek?room=%23g&n=1"))'
wire_post='import sys; sys.path.insert(0, sys.argv[1])
from colloquy import wire
print(wire.post("/say", {"room": "#g", "sender": "foreign-probe", "body": "x"}))'
check "wire.get (GET /peek)"    python3 -c "$wire_get"  "$repo_root/lib"
check "wire.post (POST /say)"   python3 -c "$wire_post" "$repo_root/lib"
check "cli say"                 "$cli" say '#g' 'foreign probe'
check "cli say --json"          "$cli" say --json '#g' 'foreign probe'
check "cli claim"               "$cli" claim --from foreign-a foreign-b
check "cli mood (write)"        "$cli" mood 'probing'
check "cli at"                  "$cli" at '#g'
check "cli iam"                 "$cli" iam --role probe
check "cli peek"                "$cli" peek '#g' -n 1
check "cli who"                 "$cli" who
check "cli rooms"               "$cli" rooms
check "cli mood (read)"         "$cli" mood

bash_get='source "$1"; http_get "/peek?room=%23g&n=1"'
if command -v curl >/dev/null 2>&1; then
  check "http_get (GET, Bash curl)"   "$BASH" -c "$bash_get"  _ "$cli"
  # jq 1.6 exits 0 on empty input under -e (1.7+ exits 4), so
  # on the host jq the empty cell above can pass by luck. A shim that keeps
  # 1.6's empty-input behaviour puts every host in the known-bad state.
  real_jq=$(command -v jq)
  mkdir -p "$tmp/jq16"
  cat >"$tmp/jq16/jq" <<SHIM
#!/usr/bin/env bash
in=\$(cat; printf x); in=\${in%x}
[[ -z "\$in" ]] && exit 0
printf '%s' "\$in" | "$real_jq" "\$@"
SHIM
  chmod +x "$tmp/jq16/jq"
  if printf '' | "$tmp/jq16/jq" -e 'type == "object"' >/dev/null 2>&1; then
    ok "known-bad setup: the jq-1.6 shim exits 0 on empty input"
    check "http_get under a jq-1.6 shim" env PATH="$tmp/jq16:$PATH" "$BASH" -c "$bash_get" _ "$cli"
  else
    bad "the jq-1.6 shim did not exit 0 on empty input — the cell below would prove nothing"
  fi
else
  echo "  SKIP http_get: curl is not installed"
fi

if (( fails > 0 )); then
  printf 'probe-foreign-200: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-foreign-200: OK (%d checks; html, foreign JSON and empty 200s all refused)\n' "$checks"
