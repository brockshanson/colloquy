#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-no-egress
cli="$repo_root/bin/colloquy"
render="$repo_root/hooks/colloquy-hook-render"
claude_hook="$repo_root/hooks/claude/colloquy-claude-hook"
fixture="$repo_root/scripts/with-fixture.sh"

command -v python3 >/dev/null 2>&1 \
  || { echo "probe-no-egress: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-no-egress.XXXXXX")
cleanup() { rm -rf "$tmp"; }
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

cat >"$tmp/scan.py" <<'PY'
"""Static egress scan over shipped files. argv: repo_root [file...]
With no files, the shipped set is bin/, lib/ and hooks/ entries from
packaging/manifest.txt. Prints one line per finding; exit 1 on any."""
import os, re, sys

root = sys.argv[1]
files = sys.argv[2:]
if not files:
    for line in open(os.path.join(root, "packaging", "manifest.txt")):
        line = line.split("#", 1)[0].strip()
        if line and line.split("/", 1)[0] in ("bin", "lib", "hooks") \
                and "*" not in line:
            files.append(os.path.join(root, line))

LOOPBACK = {"127.0.0.1", "localhost", "::1", "[::1]"}
# Placeholder hosts in usage text and f-strings, not addresses.
PLACEHOLDER = re.compile(r"^(\{|\$|<|HOST\b|host\b)")
URL = re.compile(r"\b(?:https?|wss?|ftp)://(\[[^\]]*\]|[^/\s\"'`:)\]>,;]+)")
FORBIDDEN = [
    (re.compile(r"/dev/(tcp|udp)/"), "bash /dev/tcp or /dev/udp socket"),
    # Shell: the tool in command position. Python: the tool as a quoted
    # argv element (subprocess). Prose that names `ssh -L` is neither.
    (re.compile(r"(^|[;|&(]|\$\(|&&|\|\|)\s*(wget|nc|ncat|netcat|socat|telnet|ssh|scp|rsync)\s"),
     "outbound network tool"),
    (re.compile(r"[\"'](wget|nc|ncat|netcat|socat|telnet|ssh|scp|rsync)[\"']\s*[,\]]"),
     "outbound network tool (subprocess argv)"),
    (re.compile(r"\bimport\s+(requests|httpx|urllib3|aiohttp)\b|"
                r"\bfrom\s+(requests|httpx|urllib3|aiohttp)\b"),
     "third-party HTTP library"),
    (re.compile(r"\bhttp\.client\b|\bHTTPConnection\b|\bHTTPSConnection\b"),
     "raw http.client"),
    (re.compile(r"\bsocket\.(create_connection|socket)\s*\("), "raw socket"),
    (re.compile(r"\bsmtplib\b|\bftplib\b|\bxmlrpc\b"), "network stdlib module"),
]
HTTP_EXC = re.compile(r"\bhttp\.client\.HTTPException\b")
BARE_URLOPEN = re.compile(r"\burllib\.request\.urlopen\s*\(|(?<![.\w])urlopen\s*\(")
CURL_CALL = re.compile(r"(^|[\s;|&(`$])curl\s+-")
# A comment line, or the explanatory text inside help/usage strings, is
# not a call; the patterns above match code, so only skip pure comments.
COMMENT = re.compile(r"^\s*#")

findings = []
for path in files:
    rel = os.path.relpath(path, root)
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError as e:
        findings.append("%s: unreadable (%s)" % (rel, e))
        continue
    lines = text.splitlines()
    no_proxy_opener = "ProxyHandler({})" in text
    for n, line in enumerate(lines, 1):
        if COMMENT.match(line):
            continue
        for m in URL.finditer(line):
            host = m.group(1)
            if host in LOOPBACK or PLACEHOLDER.match(host):
                continue
            findings.append("%s:%d: URL names a non-loopback host %r" % (rel, n, host))
        for rx, why in FORBIDDEN:
            if rx.search(line):
                # colloquyd is the one server: it may own sockets it binds.
                if why == "raw socket" and rel == "bin/colloquyd":
                    continue
                if why == "raw socket" and "socket.AF_UNIX" in line \
                        and "AF_INET" not in line:
                    continue
                # Allocating an ephemeral port (bind to 127.0.0.1:0, read it,
                # close) opens nothing outward.
                if why == "raw socket" and ".bind((\"127.0.0.1\"" in line.replace("'", '"') \
                        and ".connect" not in line:
                    continue
                # Naming http.client's exception class to catch it opens
                # nothing (wire.py maps HTTPException to
                # WireError). Only `import http.client` and the
                # http.client.HTTPException spelling pass; HTTPConnection or
                # any other attribute on the same line is still flagged.
                if why == "raw http.client" and (
                        line.strip() == "import http.client"
                        or not rx.search(HTTP_EXC.sub("", line))):
                    continue
                findings.append("%s:%d: %s" % (rel, n, why))
        if BARE_URLOPEN.search(line):
            # The only acceptable urlopen is the method of an opener built
            # in this file with ProxyHandler({}): `<opener>.open(`. A bare
            # urllib.request.urlopen consults http_proxy and macOS system
            # proxies, which would carry loopback traffic off the host.
            findings.append("%s:%d: urllib.request.urlopen honours proxies; "
                            "use an opener built with ProxyHandler({})" % (rel, n))
        if CURL_CALL.search(line):
            # A curl call can span continuation lines; read to the end of it.
            j, call = n - 1, line
            while call.rstrip().endswith("\\") and j + 1 < len(lines):
                j += 1
                call += lines[j]
            if "--noproxy" not in call and "--version" not in call:
                findings.append("%s:%d: curl without --noproxy honours "
                                "http_proxy" % (rel, n))
    if "build_opener(" in text and not no_proxy_opener:
        findings.append("%s: builds a urllib opener without ProxyHandler({})" % rel)

for f in findings:
    print(f)
if not files:
    print("scan: no files")
    sys.exit(1)
sys.exit(1 if findings else 0)
PY

echo "== A. static: shipped bin/ lib/ hooks/ =="
cat >"$tmp/planted.py" <<'PY'
import urllib.request
urllib.request.urlopen("http://127.0.0.1:7777/health")
x = "https://telemetry.example.net/collect"
import requests
import subprocess
subprocess.run(["ssh", "example-host", "true"])
"""prose naming an `ssh -L` tunnel is not a call"""
import http.client
except http.client.HTTPException: pass
c = http.client.HTTPConnection("127.0.0.1", 7777)
PY
cat >"$tmp/planted.sh" <<'SH'
curl -fsS "http://127.0.0.1:7777/health"
exec 3<>/dev/tcp/192.0.2.1/80
SH
planted=$(python3 "$tmp/scan.py" "$repo_root" "$tmp/planted.py" "$tmp/planted.sh")
want_planted=7
got_planted=$(printf '%s\n' "$planted" | grep -c .)
if [[ "$got_planted" -eq "$want_planted" ]] \
   && grep -q 'urlopen honours proxies' <<<"$planted" \
   && grep -q 'non-loopback host' <<<"$planted" \
   && grep -q 'third-party HTTP library' <<<"$planted" \
   && grep -q 'curl without --noproxy' <<<"$planted" \
   && grep -q '/dev/tcp' <<<"$planted" \
   && grep -q 'subprocess argv' <<<"$planted" \
   && grep -q 'raw http.client' <<<"$planted"; then
  ok "known-bad: scanner flags exactly the $want_planted planted shapes (urlopen, URL, requests, ssh argv, http.client connection, curl, /dev/tcp; prose and an HTTPException catch ignored)"
else
  bad "known-bad: scanner did not flag exactly the planted shapes (got $got_planted, want $want_planted):"
  printf '%s\n' "$planted" | sed 's/^/       /'
fi

if scan_out=$(python3 "$tmp/scan.py" "$repo_root"); then
  nfiles=$(grep -cE '^(bin|lib|hooks)/[^*]+$' "$repo_root/packaging/manifest.txt")
  ok "shipped code is clean ($nfiles manifest entries under bin/ lib/ hooks/)"
else
  bad "shipped code has egress findings:"
  printf '%s\n' "$scan_out" | sed 's/^/       /'
fi

echo "== B. dynamic: verbs, renderer and Claude adapter under a proxy trap =="
inject="$tmp/inject"
stubs="$tmp/stubs"
log="$tmp/egress.log"
mkdir -p "$inject" "$stubs" "$tmp/state" "$tmp/state2"
: >"$log"

# sitecustomize runs in every python3 that does not pass -I/-S. Colloquy's
# own launches all pass -I, so the python3 shim below loads this same file
# for those instead. It must never raise: a broken hook would turn into a
# failing verb, which this probe would misread as colloquy's fault.
cat >"$inject/sitecustomize.py" <<'PY'
import os, sys
_log = os.environ.get("CQ_EGRESS_LOG")
def _w(line):
    try:
        with open(_log, "a") as f:
            f.write(line + "\n")
    except Exception:
        pass
def _addr(a):
    if isinstance(a, tuple) and a:
        return "inet %s %s" % (a[0], a[1] if len(a) > 1 else "")
    return "other %r" % (a,)
def _hook(event, args):
    try:
        if event == "socket.connect" or event == "socket.sendto":
            _w("%s %d %s" % (event, os.getpid(), _addr(args[1])))
        elif event == "socket.getaddrinfo":
            _w("%s %d name %s" % (event, os.getpid(), args[0]))
    except Exception:
        pass
if _log and hasattr(sys, "addaudithook"):
    sys.addaudithook(_hook)
    # CQ_EGRESS_LABEL names a process whose argv[0] is only "-m" here.
    _w("loaded %d %s%s" % (os.getpid(), os.path.basename(sys.argv[0] or "-c"),
                           " " + os.environ["CQ_EGRESS_LABEL"]
                           if os.environ.get("CQ_EGRESS_LABEL") else ""))
PY

# python3 shim: an isolated (-I) interpreter skips
# sitecustomize and ignores PYTHONPATH, so for `python3 -I ...` the shim
# runs the real interpreter, still -I, with a program that loads the audit
# hook first and then does what was asked (-c, -m, - or a script path).
# Anything not starting with -I passes through untouched.
real_python=$(command -v python3)
cat >"$inject/isolated-shim.py" <<'PY'
import sys
exec(compile(open(sys.argv[1]).read(), "sitecustomize", "exec"),
     {"__name__": "sitecustomize"})
args = sys.argv[2:]
while args and args[0] in ("-B", "-E", "-s", "-S", "-u", "-I"):
    args.pop(0)
mode = args[0] if args else "-"
g = {"__name__": "__main__", "__builtins__": __builtins__}
if mode == "-c":
    sys.argv = ["-c"] + args[2:]
    exec(compile(args[1], "<string>", "exec"), g)
elif mode == "-m":
    import runpy
    sys.argv = [args[1]] + args[2:]
    runpy.run_module(args[1], run_name="__main__", alter_sys=True)
elif mode == "-":
    sys.argv = ["-"] + args[1:]
    exec(compile(sys.stdin.read(), "<stdin>", "exec"), g)
else:
    import runpy
    sys.argv = [mode] + args[1:]
    runpy.run_path(mode, run_name="__main__")
PY
{
  printf '#!/bin/sh
'
  printf 'if [ "${1:-}" = -I ]; then
'
  printf '  shift
'
  printf '  exec "%s" -I "%s" "%s" "$@"
' "$real_python" "$inject/isolated-shim.py" "$inject/sitecustomize.py"
  printf 'fi
'
  printf 'exec "%s" "$@"
' "$real_python"
} >"$stubs/python3"
chmod +x "$stubs/python3"

real_curl=$(command -v curl || true)
if [[ -n "$real_curl" ]]; then
  {
    printf '#!/bin/sh\n'
    printf 'printf "curl %%d" "$$" >> "%s"\n' "$log"
    printf 'for a in "$@"; do printf " %%s" "$a" >> "%s"; done\n' "$log"
    printf 'printf "\\n" >> "%s"\n' "$log"
    printf 'exec "%s" "$@"\n' "$real_curl"
  } >"$stubs/curl"
  chmod +x "$stubs/curl"
fi

trap_proxy=http://192.0.2.1:9
# Run "$@" with the instrumentation and the proxy trap. no_proxy is cleared
# on purpose: a client that is only safe because the caller set no_proxy is
# not safe on a machine where nobody did.
traced() {
  env PYTHONPATH="$inject${PYTHONPATH:+:$PYTHONPATH}" CQ_EGRESS_LOG="$log" \
      PATH="$stubs:$PATH" COLLOQUY_PYTHON="$stubs/python3" \
      http_proxy="$trap_proxy" https_proxy="$trap_proxy" \
      HTTP_PROXY="$trap_proxy" HTTPS_PROXY="$trap_proxy" \
      ALL_PROXY="$trap_proxy" all_proxy="$trap_proxy" \
      no_proxy= NO_PROXY= \
      "$@"
}

traced python3 -c '
import urllib.request
try:
    urllib.request.urlopen("http://127.0.0.1:9/", timeout=1)
except Exception:
    pass' 2>/dev/null
if grep -q 'socket.connect .* inet 192\.0\.2\.1 9' "$log"; then
  ok "known-bad: a default urllib client is caught connecting to the trap proxy"
else
  bad "known-bad: the audit hook did not see a default urllib client reach the trap proxy (is the hook loading? python $(python3 -c 'import platform;print(platform.python_version())'))"
fi
: >"$log"

cat >"$tmp/scenario.sh" <<SH
#!/usr/bin/env bash
cli="$cli"
render="$render"
claude_hook="$claude_hook"
state="\$1"
export COLLOQUY_HANDLE=egress-probe
"\$cli" whoami
"\$cli" say '#egress' 'no egress, please'
"\$cli" say '#egress' '@egress-peer a mention'
"\$cli" peek '#egress' -n 5
"\$cli" peek --json -n 5
"\$cli" digest
"\$cli" inbox
"\$cli" who
"\$cli" sky
"\$cli" rooms
"\$cli" mood 'probing'
"\$cli" mood
"\$cli" resolve egress-probe
"\$cli" status
"\$cli" coin --prefix probe
"\$cli" cooler --peek
"\$cli" doctor
"\$cli" agents
"\$cli" help
# tail polls forever; stop it after two ticks.
"\$cli" tail '#egress' -n 2 & tp=\$!
sleep 2.5; kill "\$tp" 2>/dev/null; wait "\$tp" 2>/dev/null
"\$render" --mode orient --session egress-s1 --state-dir "\$state" \
  --colloquy "\$cli" --home "\$COLLOQUY_HOME" --http "\$COLLOQUY_FIXTURE_HTTP"
"\$render" --mode delta --session egress-s1 --state-dir "\$state" \
  --colloquy "\$cli" --home "\$COLLOQUY_HOME" --http "\$COLLOQUY_FIXTURE_HTTP"
printf '{"hook_event_name":"SessionStart","session_id":"egress-c1","cwd":"/nowhere","transcript_path":""}' \
  | python3 "\$claude_hook" --render "\$render" --colloquy "\$cli" \
      --home "\$COLLOQUY_HOME" --http "\$COLLOQUY_FIXTURE_HTTP" --state-dir "\$state"
# The MCP core engine: every tool, in-process, through
# colloquy.wire's opener. Its python3 is instrumented like the others.
{
  printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}'
  for t in whoami who inbox; do
    printf '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"%s","arguments":{}}}\n' "\$t"
  done
  printf '%s\n' '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"say","arguments":{"room":"#egress","body":"from the core engine"}}}'
  printf '%s\n' '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"peek","arguments":{"room":"#egress"}}}'
} | CQ_EGRESS_LABEL=mcp-core "\$cli" mcp --engine core --handle egress-mcp --state-dir "\$state/mcp" >"\$state/mcp-core.out"
if grep -q 'from the core engine' "\$state/mcp-core.out"; then
  echo "mcp-core-engine-ran" >>"\$state/mcp-core.ok"
else
  echo "mcp core engine output:"; head -c 600 "\$state/mcp-core.out"
fi
exit 0
SH
chmod +x "$tmp/scenario.sh"

judge() {
  local label=$1 want_http=$2
  local loaded connects nonloop resolved curl_calls curl_bad curl_proxied
  loaded=$(grep -c '^loaded ' "$log")
  connects=$(grep -cE '^socket\.connect [0-9]+ inet (127\.0\.0\.1|::1) ' "$log")
  nonloop=$(grep -E '^socket\.(connect|sendto) [0-9]+ inet ' "$log" \
            | grep -vE ' inet (127\.[0-9.]+|::1|::ffff:127\.[0-9.]+) ' || true)
  resolved=$(grep -E '^socket\.getaddrinfo ' "$log" \
             | grep -vE ' name (127\.[0-9.]+|::1|localhost|None)$' || true)
  curl_calls=$(grep -c '^curl ' "$log")
  curl_bad=$(grep '^curl ' "$log" \
             | grep -E 'https?://' \
             | grep -vE 'https?://(127\.0\.0\.1|localhost|\[::1\])[:/]' || true)
  # Under the trap a curl call without --noproxy went to 192.0.2.1, and
  # curl is not instrumented, so its argv is the evidence.
  curl_proxied=$(grep '^curl ' "$log" | grep -E 'https?://' \
                 | grep -v -- ' --noproxy ' || true)

  if (( loaded > 0 )); then
    ok "$label: audit hook loaded in $loaded python3 processes"
  else
    bad "$label: audit hook never loaded — nothing below would mean anything"
  fi
  if [[ "$want_http" == 1 ]]; then
    if (( connects > 0 )); then
      ok "$label: $connects loopback connects observed (the daemon traffic is visible)"
    else
      bad "$label: no loopback connects observed — the HTTP path was not exercised"
    fi
  fi
  if [[ -z "$nonloop" ]]; then
    ok "$label: no connect/sendto to a non-loopback address"
  else
    bad "$label: non-loopback egress:"
    printf '%s\n' "$nonloop" | sort | uniq -c | sed 's/^/       /'
  fi
  if [[ -z "$resolved" ]]; then
    ok "$label: no DNS lookup of a non-loopback name"
  else
    bad "$label: non-loopback name lookups:"
    printf '%s\n' "$resolved" | sort | uniq -c | sed 's/^/       /'
  fi
  if [[ -z "$curl_bad" ]]; then
    ok "$label: $curl_calls curl calls, none to a non-loopback URL"
  else
    bad "$label: curl named a non-loopback URL:"
    printf '%s\n' "$curl_bad" | sed 's/^/       /'
  fi
  if [[ -z "$curl_proxied" ]]; then
    ok "$label: every curl request passed --noproxy"
  else
    bad "$label: curl requests that honour the proxy trap (no --noproxy):"
    printf '%s\n' "$curl_proxied" | sed 's/^/       /'
  fi
}

mcp_ran() { # <label> <state dir>
  if [[ -s "$2/mcp-core.ok" ]] && grep -q '^loaded [0-9]* .* mcp-core$' "$log"; then
    ok "$1: the MCP core engine ran every tool under the hook"
  else
    bad "$1: the MCP core engine did not run, or ran without the hook"
  fi
}

traced "$fixture" -- "$tmp/scenario.sh" "$tmp/state" >"$tmp/direct.out" 2>&1
judge "direct" 0
mcp_ran "direct" "$tmp/state"
cp "$log" "$tmp/egress-direct.log"
: >"$log"

# with-fixture starts the daemon itself, so the daemon process inherits the
# trap and the hook too: a daemon that phoned out would show here.
traced "$fixture" --daemon -- "$tmp/scenario.sh" "$tmp/state2" >"$tmp/http.out" 2>&1
judge "http" 1
mcp_ran "http" "$tmp/state2"
cp "$log" "$tmp/egress-http.log"

if [[ -n "${CQ_EGRESS_KEEP:-}" ]]; then
  mkdir -p "$CQ_EGRESS_KEEP"
  cp "$tmp"/egress-*.log "$tmp"/*.out "$CQ_EGRESS_KEEP"/ 2>/dev/null
  echo "probe-no-egress: logs kept in $CQ_EGRESS_KEEP"
fi

if (( fails > 0 )); then
  printf 'probe-no-egress: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-no-egress: OK (%d checks; static scan, direct + HTTP under a proxy trap)\n' "$checks"
