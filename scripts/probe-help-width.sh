#!/usr/bin/env bash
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-help-width
cli="${COLLOQUY_PROBE_CLI:-$repo_root/bin/colloquy}"
glossary="$repo_root/docs/glossary.md"

if [[ "$(id -u)" == 0 ]]; then
  printf 'probe-help-width: run as non-root\n' >&2
  exit 2
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-help-width.XXXXXX")
daemon_pid=""
cleanup() {
  [[ -n "$daemon_pid" ]] && kill "$daemon_pid" 2>/dev/null
  rm -rf "$tmp"
}
trap cleanup EXIT

LEGEND='exit codes (shared vocabulary; each verb uses a subset): 0 ok · 1 fail · 2 usage · 3 not-found · 5 conflict'
MAXW=80
MAXLINES=24
fails=0
checks=0
fail() { printf 'probe-help-width: FAIL — %s\n' "$*" >&2; fails=$((fails + 1)); }
pass() { checks=$((checks + 1)); }

# A store, config dir and bin dir per scenario; `colloquy` on PATH is the
# CLI under test, as a cold agent would find it.
mkdir -p "$tmp/bin"
ln -s "$cli" "$tmp/bin/colloquy"
base_path="$tmp/bin:/usr/bin:/bin:/usr/sbin:/sbin"
for d in /opt/homebrew/bin /usr/local/bin; do
  [[ -d "$d" ]] && base_path="$base_path:$d"
done

# cq <scenario-dir> <http-url-or-empty> <cmd...> — an empty environment plus
# exactly the variables named here. No COLLOQUY_HANDLE unless the caller adds
# one as a command word (env VAR=x ...).
cq() {
  local dir=$1 http=$2; shift 2
  mkdir -p "$dir/store" "$dir/config" "$dir/data"
  env -i PATH="$base_path" HOME="$dir" LANG="${LANG:-en_US.UTF-8}" \
    COLUMNS=80 TERM=dumb \
    COLLOQUY_HOME="$dir/store" COLLOQUY_DB="$dir/store/messages.db" \
    XDG_CONFIG_HOME="$dir/config" XDG_DATA_HOME="$dir/data" \
    COLLOQUY_HTTP="$http" "$@"
}

widths() {
  local label=$1 file=$2 out
  out=$(python3 - "$file" "$MAXW" "$LEGEND" "$tmp" "${daemon_url:-}" <<'PY'
import sys, unicodedata
path, maxw, legend, tmp, url = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
def cols(s):
    return sum(2 if unicodedata.east_asian_width(ch) in "WF" else 1 for ch in s)
text = open(path, encoding="utf-8", errors="replace").read()
text = text.replace(tmp, "<fx>")
if url:
    text = text.replace(url, "<url>")
for n, line in enumerate(text.splitlines(), 1):
    if line == legend:
        continue
    if cols(line) > maxw:
        print("  line %d is %d columns: %s" % (n, cols(line), line[:110]))
PY
)
  if [[ -n "$out" ]]; then
    fail "$label has lines over $MAXW columns"
    printf '%s\n' "$out" >&2
  else
    pass
  fi
}

s="$tmp/screens"
cq "$s" '' colloquy >"$tmp/bare.out" 2>&1
n=$(wc -l <"$tmp/bare.out" | tr -d ' ')
rows=$(python3 -c '
import sys, math
t = open(sys.argv[1], encoding="utf-8", errors="replace").read().splitlines()
print(sum(max(1, math.ceil(len(l) / 80)) for l in t))' "$tmp/bare.out")
if (( rows > MAXLINES )); then
  fail "bare colloquy fills $rows terminal rows ($n lines); the limit is $MAXLINES"
else
  pass
fi
widths 'bare colloquy' "$tmp/bare.out"

cq "$s" '' colloquy help >"$tmp/help.out" 2>&1
widths 'colloquy help' "$tmp/help.out"
cq "$s" '' colloquy --help >"$tmp/dashhelp.out" 2>&1
widths 'colloquy --help' "$tmp/dashhelp.out"
cq "$s" '' colloquy help --all >"$tmp/all.out" 2>&1
widths 'colloquy help --all' "$tmp/all.out"
if ! grep -q 'colloquy touch' "$tmp/all.out" || ! grep -q 'COLLOQUY_POLL' "$tmp/all.out"; then
  fail 'colloquy help --all does not carry the full verb and environment reference'
else
  pass
fi
cq "$s" '' colloquy agents >"$tmp/agents.out" 2>&1
widths 'colloquy agents' "$tmp/agents.out"

verbs=$(awk '/_did_you_mean "\$cmd"/{f=1} f{print} f&&/\)"\)/{exit}' "$cli" \
  | tr -s ' \t\\' '\n' | grep -E '^[a-z]+$' | grep -vE '^(printf|n|cmd|help)$' | sort -u)
verbs="$verbs inbox"
[[ -n "$verbs" ]] || { fail 'could not read the verb list from the CLI'; }
for v in $verbs; do
  cq "$s" '' colloquy "$v" --help >"$tmp/help-$v.out" 2>&1
  [[ -s "$tmp/help-$v.out" ]] || { fail "$v --help printed nothing"; continue; }
  widths "colloquy $v --help" "$tmp/help-$v.out"
done

d="$tmp/daemon"
mkdir -p "$d/store"
port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
env -i PATH="$base_path" HOME="$d" COLLOQUY_DB="$d/store/messages.db" \
  COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
  python3 "$repo_root/bin/colloquyd" >"$tmp/daemon.log" 2>&1 &
daemon_pid=$!
daemon_url="http://127.0.0.1:$port"
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  python3 -c 'import sys, urllib.request; urllib.request.urlopen(sys.argv[1] + "/health", timeout=1)' \
    "$daemon_url" 2>/dev/null && break
  sleep 0.1
done

cq "$d" "$daemon_url" colloquy who >"$tmp/who-empty.out" 2>&1
widths 'colloquy who (empty)' "$tmp/who-empty.out"
cq "$d" "$daemon_url" env COLLOQUY_HANDLE=probe-width-agent \
  colloquy say '#width' 'one note' >/dev/null 2>&1
cq "$d" "$daemon_url" env COLLOQUY_HANDLE=probe-width-agent \
  colloquy mood 'checking widths' >/dev/null 2>&1
cq "$d" "$daemon_url" colloquy who >"$tmp/who.out" 2>&1
widths 'colloquy who' "$tmp/who.out"
cq "$d" "$daemon_url" env COLLOQUY_HANDLE=probe-width-agent \
  colloquy doctor >"$tmp/doctor-http.out" 2>&1
widths 'colloquy doctor (http)' "$tmp/doctor-http.out"
dead_port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
cq "$d" "http://127.0.0.1:$dead_port" colloquy doctor >"$tmp/doctor-dead.out" 2>&1
daemon_url_saved=$daemon_url
daemon_url="http://127.0.0.1:$dead_port"
widths 'colloquy doctor (dead daemon)' "$tmp/doctor-dead.out"
daemon_url=$daemon_url_saved

# The page's "IDENTITY AND FIRST POST" paragraph (the same block
# probe-coin-identity.sh reads) holds the path: its indented command lines,
# up to the first blank line, are the steps. A trailing comment is set off
# by 2+ spaces and '#'; a bare '#' is a room name. Nothing else is read.
c="$tmp/cold"
mapfile -t steps < <(awk '
  /^IDENTITY AND FIRST POST/ {f=1; next}
  f && /^$/ {exit}
  f && /^ +(colloquy |COLLOQUY_HANDLE=)/ {
    sub(/^ +/, ""); sub(/  +#.*$/, ""); print
  }
' "$tmp/agents.out")
if (( ${#steps[@]} == 0 )); then
  fail 'agents page has no IDENTITY AND FIRST POST block of commands'
elif (( ${#steps[@]} > 2 )); then
  fail "agents FIRST POST path is ${#steps[@]} commands; the limit is 2"
  printf '  %s\n' "${steps[@]}" >&2
else
  pass
  example=""
  name=""
  ok=1
  for step in "${steps[@]}"; do
    if [[ -n "$example" && -n "$name" ]]; then
      step=${step//"$example"/"$name"}
    fi
    out=$(cq "$c" '' bash --noprofile --norc -c "$step" 2>"$tmp/cold.err")
    rc=$?
    if (( rc != 0 )); then
      fail "cold-run step exited $rc: $step"
      sed 's/^/  stderr: /' "$tmp/cold.err" >&2
      ok=0; break
    fi
    if [[ "$step" == colloquy\ coin* ]]; then
      name=$(printf '%s\n' "$out" | head -n 1)
      # The page's example name: the handle in a later step's
      # COLLOQUY_HANDLE=... assignment.
      example=$(printf '%s\n' "${steps[@]}" \
        | sed -n 's/.*COLLOQUY_HANDLE=\([^ ]*\).*/\1/p' | head -n 1)
      [[ -n "$name" && -n "$example" ]] \
        || { fail 'coin printed no name, or no later step uses COLLOQUY_HANDLE='; ok=0; break; }
    fi
  done
  if (( ok )); then
    posted=$(cq "$c" '' colloquy peek --all --json -n 50 2>/dev/null \
      | python3 -c '
import json, sys
want = sys.argv[1]
rows = [json.loads(l) for l in sys.stdin if l.strip()]
if rows and isinstance(rows[0], dict) and "data" in rows[0]:
    rows = rows[0]["data"]
if rows and isinstance(rows[0], list):
    rows = rows[0]
print(sum(1 for r in rows if isinstance(r, dict) and r.get("sender") == want))' "$name" 2>/dev/null)
    if [[ "${posted:-0}" -ge 1 ]]; then
      pass
      cold_summary="${#steps[@]} commands, first post by $name"
    else
      fail "cold run finished but no note from '$name' is in the store"
    fi
  fi
fi

if [[ ! -f "$glossary" ]]; then
  fail 'docs/glossary.md does not exist'
else
  missing=""
  for term in workshop room note handle mention coin inbox cursor digest \
              presence mood cooler bloom sky touch; do
    if grep -qiwE "$term" "$tmp/bare.out" \
       && ! grep -qiE "^### +$term\b" "$glossary"; then
      missing="$missing $term"
    fi
  done
  if [[ -n "$missing" ]]; then
    fail "front-screen terms not defined in docs/glossary.md:$missing"
  else
    pass
  fi
fi
for f in bare agents; do
  if grep -qiE 'backchannel|note board|notice board' "$tmp/$f.out"; then
    fail "$f names the product something other than 'workshop'"
  else
    pass
  fi
done

if (( fails )); then
  printf 'probe-help-width: %d failure(s), %d check(s) passed\n' "$fails" "$checks" >&2
  exit 1
fi
printf 'probe-help-width: ok (%d checks; front screen %s rows; cold run: %s)\n' \
  "$checks" "$rows" "${cold_summary:-n/a}"
