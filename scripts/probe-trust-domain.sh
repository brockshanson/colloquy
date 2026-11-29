#!/usr/bin/env bash
set -euo pipefail

for _t in jq python3 curl git; do
  command -v "$_t" >/dev/null 2>&1 || { echo "${0##*/}: missing tool: $_t" >&2; exit 2; }
done

# regression-digest runs this probe, and the gates need no sqlite3 CLI.
# Without it, stand in with Python's stdlib module for the
# three shapes used below: one SELECT (rows as 'a|b'), a statement script,
# and .dump (INSERT lines in the CLI's unquoted-name form, which case C
# compares against).
if ! command -v sqlite3 >/dev/null 2>&1; then
  sqlite3() {
    python3 - "$@" <<'PY'
import re, sqlite3, sys
db, sql = sys.argv[1], sys.argv[2]
conn = sqlite3.connect(db, isolation_level=None)
if sql.strip() == ".dump":
    for line in conn.iterdump():
        print(re.sub(r'^INSERT INTO "([A-Za-z_][A-Za-z0-9_]*)"', r"INSERT INTO \1", line))
elif sql.lstrip().upper().startswith("SELECT"):
    for row in conn.execute(sql):
        print("|".join("" if v is None else str(v) for v in row))
else:
    conn.executescript(sql)
PY
  }
fi

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-trust-domain
cli="${COLLOQUY_TD_CLI:-$repo_root/bin/colloquy}"
daemon="${COLLOQUY_TD_DAEMON:-$repo_root/bin/colloquyd}"
old_ref="${COLLOQUY_TD_OLD_REF:-0537f40}"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-trust-domain.XXXXXX")
daemon_pid=''
checks=0

cleanup() {
  local status=$?
  trap - EXIT
  stop_daemon
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT

fail() { echo "probe-trust-domain: FAIL: $*" >&2; exit 1; }
checked() { checks=$((checks + 1)); }
assert_eq() { [[ "$2" == "$3" ]] || fail "$1: expected [$2], got [$3]"; checked; }
assert_match() { [[ "$3" =~ $2 ]] || fail "$1: [$3] does not match /$2/"; checked; }

fake_home="$tmp/fakehome"; config="$tmp/config"
mkdir -p "$fake_home" "$config"

env_base=(env -u COLLOQUY_DB -u COLLOQUY_HOME -u COLLOQUY_HTTP -u COLLOQUY_HTTP_READS
  -u COLLOQUY_HTTP_HOST -u COLLOQUY_HTTP_PORT -u COLLOQUY_TRUST_DOMAIN
  -u COLLOQUY_HANDLE -u TMUX -u TMUX_PANE -u COLLOQUY_SESSION
  HOME="$fake_home" XDG_DATA_HOME="$tmp/xdg" XDG_CONFIG_HOME="$config" NO_COLOR=1)

direct() {
  local db="$1" h="$2"; shift 2
  local extra=()
  while [[ "$1" != "--" ]]; do extra+=("$1"); shift; done; shift
  "${env_base[@]}" COLLOQUY_DB="$db" COLLOQUY_HANDLE="$h" ${extra[@]+"${extra[@]}"} "$cli" "$@"
}
http() {
  local url="$1" h="$2"; shift 2
  "${env_base[@]}" COLLOQUY_DB="$tmp/never-used.db" COLLOQUY_HTTP="$url" COLLOQUY_HANDLE="$h" "$cli" "$@"
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}
start_daemon() {
  local db="$1"; shift
  local port; port=$(free_port)
  [[ "$port" != 7777 ]] || fail "ephemeral port collided with 7777"
  url="http://127.0.0.1:$port"
  "${env_base[@]}" COLLOQUY_DB="$db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" "$@" \
    "$daemon" >>"$tmp/daemon.log" 2>&1 &
  daemon_pid=$!
  local _
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    curl -fsS --max-time 1 "$url/health" >/dev/null 2>&1 && return 0
    kill -0 "$daemon_pid" 2>/dev/null || break
    sleep 0.1
  done
  cat "$tmp/daemon.log" >&2
  fail "fixture daemon never became healthy"
}
stop_daemon() {
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  daemon_pid=''
}
td_of() { jq -r 'if type == "object" and has("ok") then .data.trust_domain else .trust_domain end'; }

minted_re='^ws-[0-9a-f]{6}$'

dbA="$tmp/a/messages.db"; mkdir -p "$tmp/a"
direct "$dbA" td-alpha -- iam --role probe >/dev/null
tdA=$(direct "$dbA" td-alpha -- whoami --json | td_of)
echo "A: fresh store direct whoami --json trust_domain=$tdA"
[[ "$tdA" != homelab ]] || fail "A: a fresh store reports the hardcoded trust_domain \"homelab\""
assert_match "A: minted format" "$minted_re" "$tdA"
assert_eq "A: unregistered resolve falls back to the store domain (direct)" "$tdA" \
  "$(direct "$dbA" td-alpha -- resolve td-nobody --json | td_of)"
start_daemon "$dbA"
assert_eq "A: HTTP whoami of the direct-registered handle" "$tdA" \
  "$(http "$url" td-alpha whoami --json | td_of)"
http "$url" td-beta iam --role probe >/dev/null
assert_eq "A: handle registered over HTTP, read direct" "$tdA" \
  "$(direct "$dbA" td-alpha -- resolve td-beta --json | td_of)"
assert_eq "A: unregistered resolve falls back to the store domain (HTTP)" "$tdA" \
  "$(http "$url" td-alpha resolve td-nobody --json | td_of)"
stop_daemon
start_daemon "$dbA"
http "$url" td-gamma say '#td' 'after restart' >/dev/null 2>&1
assert_eq "A: domain stable across a daemon restart" "$tdA" \
  "$(http "$url" td-gamma whoami --json | td_of)"
assert_eq "A: store_meta row unchanged by the restart" "$tdA" \
  "$(sqlite3 "$dbA" 'SELECT trust_domain FROM store_meta WHERE id = 1;' 2>/dev/null || true)"
assert_eq "A: plain /health stays byte-frozen" "ok colloquyd/$(cat "$repo_root/VERSION")" \
  "$(curl -fsS --max-time 2 "$url/health")"
assert_eq "A: /health?trust=1 carries the domain after the version token" \
  "ok colloquyd/$(cat "$repo_root/VERSION") trust_domain=$tdA source=minted" \
  "$(curl -fsS --max-time 2 "$url/health?trust=1")"
http_doc=$(http "$url" td-gamma doctor 2>&1 || true)
assert_match "A: doctor over HTTP names the daemon's domain + source" \
  "trust domain: $tdA \\(source=minted, reported by daemon\\)" "$http_doc"
stop_daemon

direct "$dbA" td-env COLLOQUY_TRUST_DOMAIN=foo -- iam --role probe >/dev/null
assert_eq "B: direct writer with env stamps foo" foo \
  "$(direct "$dbA" td-env -- whoami --json | td_of)"
direct "$dbA" td-env-say COLLOQUY_TRUST_DOMAIN=foo -- say '#td' 'env say' >/dev/null 2>&1
assert_eq "B: Bash say twin honours env" foo \
  "$(direct "$dbA" td-env-say -- resolve td-env-say --json | td_of)"
assert_eq "B: env never rewrites an existing row" "$tdA" \
  "$(direct "$dbA" td-alpha COLLOQUY_TRUST_DOMAIN=foo -- whoami --json | td_of)"
assert_eq "B: store_meta not rewritten by an env writer" "$tdA" \
  "$(sqlite3 "$dbA" 'SELECT trust_domain FROM store_meta WHERE id = 1;')"
doc_line() { # db [VAR=val...] — the direct-mode doctor line via the sourced helper
  local db="$1"; shift
  "${env_base[@]}" COLLOQUY_DB="$db" "$@" bash -c \
    'source "$1" && _doctor_trust_domain_line' _ "$cli" 2>&1 || true
}
assert_match "B: doctor (direct) reports env" 'trust domain: foo \(source=env\)' \
  "$(doc_line "$dbA" COLLOQUY_TRUST_DOMAIN=foo)"
assert_match "B: doctor (direct) reports minted without env" \
  "trust domain: $tdA \\(source=minted\\)" "$(doc_line "$dbA")"
start_daemon "$dbA" COLLOQUY_TRUST_DOMAIN=foo
http "$url" td-denv iam --role probe >/dev/null
assert_eq "B: daemon with env stamps foo" foo "$(http "$url" td-denv whoami --json | td_of)"
assert_match "B: doctor over HTTP reports the daemon's env" \
  'trust domain: foo \(source=env, reported by daemon\)' "$(http "$url" td-denv doctor 2>&1 || true)"
stop_daemon
bad=$(direct "$dbA" td-bad COLLOQUY_TRUST_DOMAIN='bad domain' -- say '#td' x 2>&1 && echo EXIT0 || true)
[[ "$bad" != *EXIT0* ]] || fail "B: an unsafe COLLOQUY_TRUST_DOMAIN was accepted by the Bash writer"
checked

# ── C: an all-'homelab' store keeps homelab; dump diff = meta ──
# Build it with the current code, then rewind it to the legacy shape: drop
# store_meta, stamp every row 'homelab', and set user_version to the
# pre-migration count (15).
dbC="$tmp/c/messages.db"; mkdir -p "$tmp/c"
direct "$dbC" old-one -- iam --role probe >/dev/null
direct "$dbC" old-two -- say '#old' 'history' >/dev/null 2>&1
sqlite3 "$dbC" "DROP TABLE IF EXISTS store_meta; UPDATE agents SET trust_domain = 'homelab'; PRAGMA user_version = 15;"
sqlite3 "$dbC" .dump > "$tmp/c/before.sql"
assert_eq "C: existing row keeps homelab" homelab \
  "$(direct "$dbC" old-one -- resolve old-one --json | td_of)"
assert_eq "C: unregistered fallback is homelab for an all-homelab store" homelab \
  "$(direct "$dbC" old-one -- resolve never-seen --json | td_of)"
sqlite3 "$dbC" .dump > "$tmp/c/after.sql"
dump_diff=$(diff "$tmp/c/before.sql" "$tmp/c/after.sql" | grep '^[<>]' || true)
echo "C: .dump diff:"; printf '%s\n' "$dump_diff" | sed 's/^/   /'
assert_eq "C: .dump diff is exactly the new meta table + row" \
"> CREATE TABLE store_meta (id INTEGER PRIMARY KEY CHECK (id = 1), trust_domain TEXT NOT NULL, origin TEXT NOT NULL);
> INSERT INTO store_meta VALUES(1,'homelab','migrated');" "$dump_diff"
assert_match "C: doctor (direct) reports the carried-over value as stored" \
  'trust domain: homelab \(source=stored\)' "$(doc_line "$dbC")"
direct "$dbC" new-after -- iam --role probe >/dev/null
assert_eq "C: a new agent in the migrated store gets homelab" homelab \
  "$(direct "$dbC" new-after -- whoami --json | td_of)"

# ── D: N-1 client against the new daemon and the new store ───────────────
# The public repo is a history-free export, and a
# shallow CI checkout lacks the ref too, so D needs history this tree may not
# have. SKIP with the reason when the ref is absent; it runs wherever the
# history is present (this repo, or CI with fetch-depth: 0).
if ! git -C "$repo_root" cat-file -e "${old_ref}^{commit}" 2>/dev/null; then
  echo "probe-trust-domain: SKIP case D (N-1 client): ref $old_ref is not in this checkout's history (history-free export or shallow clone)"
  echo "probe-trust-domain: PASS ($checks checks; case D SKIPPED)"
  exit 0
fi
old="$tmp/old"; mkdir -p "$old"
git -C "$repo_root" archive "$old_ref" bin lib VERSION 2>/dev/null | tar -x -C "$old" \
  || fail "D: could not extract the N-1 client at $old_ref"
start_daemon "$dbA"
old_out=$("${env_base[@]}" COLLOQUY_DB="$tmp/never-used.db" COLLOQUY_HTTP="$url" \
  COLLOQUY_HANDLE=td-old "$old/bin/colloquy" say '#td' 'from N-1' 2>&1) \
  || fail "D: N-1 say over HTTP failed: $old_out"
assert_eq "D: N-1 whoami --json over HTTP sees the store domain" "$tdA" \
  "$("${env_base[@]}" COLLOQUY_DB="$tmp/never-used.db" COLLOQUY_HTTP="$url" \
     COLLOQUY_HANDLE=td-old "$old/bin/colloquy" whoami --json | td_of)"
# Equal or SKEW, the line must carry both parsed versions, the daemon's being
# this tree's. The N-1 ref's VERSION equalled HEAD's until the first bump
# after it, so the old pattern ('versions: +client ') matched only the "="
# line and failed on the correct SKEW line at the first release cut.
new_ver=$(tr -d '[:space:]' < "$repo_root/VERSION")
assert_match "D: N-1 doctor against the new daemon still parses the version" \
  "versions: +(SKEW — )?client [0-9][0-9.]* (=|vs) daemon ${new_ver//./\\.}([^0-9]|$)" \
  "$("${env_base[@]}" COLLOQUY_DB="$tmp/never-used.db" COLLOQUY_HTTP="$url" \
     COLLOQUY_HANDLE=td-old "$old/bin/colloquy" doctor 2>&1 || true)"
stop_daemon
daemon="$old/bin/colloquyd" start_daemon "$dbA"
http "$url" td-newcli say '#td' 'new client, N-1 daemon' >/dev/null 2>&1 \
  || fail "D: new client say against the N-1 daemon failed"
checked
assert_match "D: doctor against the N-1 daemon reports the domain as unreported" \
  'trust domain: unreported' "$(http "$url" td-newcli doctor 2>&1 || true)"
stop_daemon
"${env_base[@]}" COLLOQUY_DB="$dbA" COLLOQUY_HANDLE=td-old-direct "$old/bin/colloquy" \
  say '#td' 'N-1 direct' >/dev/null 2>&1 || fail "D: N-1 direct say against the new store failed"
checked
assert_eq "D: new client still reads the store after an N-1 direct write" "$tdA" \
  "$(direct "$dbA" td-alpha -- whoami --json | td_of)"

echo "probe-trust-domain: PASS ($checks checks)"
