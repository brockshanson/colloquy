#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"

command -v python3 >/dev/null 2>&1 \
  || { echo "probe-no-redirects: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-no-redirects.XXXXXX")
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

# One process, two listeners. A (the fake daemon) reads the status to answer
# from $tmp/status on every request, so one server serves every case. B (the
# redirect target) appends "METHOD PATH" to $tmp/hits and answers 200 with a
# body that parses for both a read and a write.
cat >"$tmp/listeners.py" <<'PY'
import http.server, socket, sys, threading
import socket; socket.getfqdn = lambda name="": name or "localhost"
tmp = sys.argv[1]

def bind_b():
    for host in ("127.0.0.2", "127.0.0.1"):
        try:
            return http.server.ThreadingHTTPServer((host, 0), B)
        except OSError:
            continue
    raise SystemExit("cannot bind a redirect target")

class Quiet(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

class B(Quiet):
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        with open(tmp + "/hits", "a") as f:
            f.write("%s %s\n" % (self.command, self.path))
        body = b"[]" if self.path.startswith("/peek") else \
            b'{"id":1,"room":"#redir","ts":0}'
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = do_POST = do_HEAD = handle_any

class A(Quiet):
    def handle_any(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        code = int(open(tmp + "/status").read().strip())
        body = b"moved"
        self.send_response(code)
        self.send_header("Location", B_URL + self.path)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    do_GET = do_POST = do_HEAD = handle_any

b = bind_b()
B_URL = "http://%s:%d" % b.server_address[:2]
a = http.server.ThreadingHTTPServer(("127.0.0.1", 0), A)
for s in (a, b):
    threading.Thread(target=s.serve_forever, daemon=True).start()
with open(tmp + "/urls.tmp", "w") as f:
    f.write("http://127.0.0.1:%d %s\n" % (a.server_address[1], B_URL))
import os
os.rename(tmp + "/urls.tmp", tmp + "/urls")
threading.Event().wait()
PY

echo 302 >"$tmp/status"
python3 "$tmp/listeners.py" "$tmp" 2>"$tmp/listeners.err" &
srv_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -s "$tmp/urls" ]] && break; sleep 0.1; done
if [[ ! -s "$tmp/urls" ]]; then
  echo "probe-no-redirects: listeners never came up:" >&2
  cat "$tmp/listeners.err" >&2
  exit 1
fi
read -r url_a url_b <"$tmp/urls"
case "$url_b" in
  http://127.0.0.2:*) echo "== redirect target on a second loopback host ($url_b) ==" ;;
  *) echo "== redirect target on a second port ($url_b; 127.0.0.2 is not bindable here) ==" ;;
esac

hits() { wc -l <"$tmp/hits" | tr -d ' '; }

: >"$tmp/hits"
python3 -c '
import sys, urllib.request
o = urllib.request.build_opener(urllib.request.ProxyHandler({}))
print(o.open(sys.argv[1] + "/peek?room=%23redir", timeout=5).read().decode())' \
  "$url_a" >/dev/null 2>&1
if [[ "$(hits)" -gt 0 ]]; then
  ok "known-bad: a default urllib opener follows the 302 to $url_b ($(hits) hit)"
else
  bad "known-bad: a default urllib opener did not reach $url_b — the setup cannot show a redirect"
fi

check() {
  local label=$1; shift
  local code rc leaked='' passed=''
  for code in 301 302 303 307 308; do
    echo "$code" >"$tmp/status"
    : >"$tmp/hits"
    "$fixture" -- env COLLOQUY_HTTP="$url_a" COLLOQUY_FIXTURE_HTTP="$url_a" \
      COLLOQUY_HANDLE=redirect-probe "$@" >"$tmp/out" 2>&1
    rc=$?
    if [[ "$(hits)" -ne 0 ]]; then
      leaked+=" $code(hits=$(hits): $(tr '\n' ';' <"$tmp/hits"))"
    elif [[ "$rc" -eq 0 ]]; then
      leaked+=" $code(exit 0: $(tail -n 1 "$tmp/out"))"
    else
      passed+=" $code"
    fi
  done
  if [[ -z "$leaked" ]]; then
    ok "$label: 0 hits on the redirect target, nonzero exit, for$passed"
  else
    bad "$label: followed or reported success for:$leaked"
  fi
}

wire_get='import sys; sys.path.insert(0, sys.argv[1])
from colloquy import wire
print(wire.get("/peek?room=%23redir&n=1"))'
wire_post='import sys; sys.path.insert(0, sys.argv[1])
from colloquy import wire
print(wire.post("/say", {"room": "#redir", "sender": "redirect-probe", "body": "x"}))'
check "wire.get (GET /peek)"        python3 -c "$wire_get"  "$repo_root/lib"
check "wire.post (POST /say)"       python3 -c "$wire_post" "$repo_root/lib"
check "cli peek (GET)"              "$cli" peek '#redir' -n 1
check "cli say (POST)"              "$cli" say '#redir' 'redirect probe'

bash_get='source "$1"; http_get "/peek?room=%23redir&n=1"'
if command -v curl >/dev/null 2>&1; then
  check "http_get (GET, Bash curl)"   "$BASH" -c "$bash_get"  _ "$cli"
else
  echo "  SKIP http_get: curl is not installed"
fi
doctor_curl='source "$1"; _doctor_fetch "$2/health"'
doctor_py='source "$1"; _cq_dep_present() { [[ "$1" != curl ]] && command -v "$1" >/dev/null 2>&1; }
_doctor_fetch "$2/health"'
if command -v curl >/dev/null 2>&1; then
  check "doctor fetch (curl branch)" "$BASH" -c "$doctor_curl" _ "$cli" "$url_a"
else
  echo "  SKIP doctor fetch (curl branch): curl is not installed"
fi
check "doctor fetch (python fallback)" "$BASH" -c "$doctor_py" _ "$cli" "$url_a"

if (( fails > 0 )); then
  printf 'probe-no-redirects: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-no-redirects: OK (%d checks; 301/302/303/307/308 never followed)\n' "$checks"
