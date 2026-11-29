#!/usr/bin/env bash
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-exit-honesty
cli="${COLLOQUY_PROBE_CLI:-$repo_root/bin/colloquy}"

if [[ "$(id -u)" == 0 ]]; then
  printf 'probe-exit-honesty: run as non-root (root ignores directory modes)\n' >&2
  exit 2
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-exit-honesty.XXXXXX")
cleanup() { chmod -R u+rwx "$tmp" 2>/dev/null; rm -rf "$tmp"; }
trap cleanup EXIT

home="$tmp/home"; config="$tmp/config"; state="$tmp/state"
mkdir -p "$home" "$config" "$state"
fx=(env COLLOQUY_HOME="$home" COLLOQUY_DB="$home/messages.db"
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1)

pass=0; failn=0
ok()  { pass=$((pass + 1)); printf 'ok   %s\n' "$*"; }
bad() { failn=$((failn + 1)); printf 'FAIL %s\n' "$*"; }

run() {
  "$@" >"$tmp/out" 2>"$tmp/err"; rc=$?
  out=$(cat "$tmp/out"); err=$(cat "$tmp/err")
  out_bytes=$(wc -c <"$tmp/out" | tr -d ' ')
}
expect() {
  local label="$1" want="$2" reasons
  reasons=$(grep -c '^colloquy: ' "$tmp/err")
  if [[ "$rc" == "$want" && "$reasons" == 1 ]]; then
    ok "$label (exit $rc, reason: $(grep '^colloquy: ' "$tmp/err"))"
  else
    bad "$label: rc=$rc (want $want), stderr reason lines=$reasons (want 1): ${err:-<empty>}"
  fi
}

"${fx[@]}" "$cli" init >/dev/null 2>&1
"${fx[@]}" "$cli" say '#probe' 'first' >/dev/null 2>&1
"${fx[@]}" "$cli" say '#probe' 'second' >/dev/null 2>&1

q="$state/quiet-cursor"
"${fx[@]}" "$cli" digest --cursor "$q" >/dev/null 2>&1
run "${fx[@]}" "$cli" digest --cursor "$q"
if [[ "$rc" == 0 && "$out_bytes" == 0 && -z "$err" ]]; then
  ok "quiet digest delta: exit 0, 0 bytes stdout, 0 bytes stderr"
else
  bad "quiet digest delta: rc=$rc stdout=$out_bytes bytes stderr='$err'"
fi

ro="$tmp/ro"; mkdir -p "$ro"; chmod 0500 "$ro"
run "${fx[@]}" "$cli" digest --cursor "$ro/cursor"
expect "digest delta, cursor dir read-only (first sight cannot seed)" 1
[[ "$out_bytes" == 0 ]] && ok "  ...stdout stays 0 bytes" \
  || bad "  ...stdout not empty ($out_bytes bytes)"
run "${fx[@]}" "$cli" digest --cursor "$ro/cursor"
expect "digest delta, read-only, second call (still loud, not 0 forever)" 1
run "${fx[@]}" "$cli" digest --cursor "$ro/cursor" --orient 5
expect "digest --orient, read-only cursor dir" 1
grep -q 'second' "$tmp/out" && ok "  ...orient still delivered its rows on stdout" \
  || bad "  ...orient rows missing from stdout"
run "${fx[@]}" "$cli" digest --cursor "$ro/cursor" --orient 5 --json
if [[ "$rc" == 1 ]] && jq -e '.ok == false and (.data.messages | length == 2) and .error.error == "fail"' "$tmp/out" >/dev/null 2>&1 \
   && jq -e '.error == "fail"' "$tmp/err" >/dev/null 2>&1; then
  ok "digest --orient --json, read-only: ok:false envelope carrying the notes and the error (D9), JSON error on stderr, exit 1"
else
  bad "digest --orient --json, read-only: rc=$rc stdout='$out' stderr='$err'"
fi
chmod 0700 "$ro"

g="$state/garbage-cursor"
printf 'not-a-cursor\n' >"$g"
run "${fx[@]}" "$cli" digest --cursor "$g"
expect "digest delta, garbage cursor (WARN + reseed)" 0
grep -qi 'warn' "$tmp/err" && ok "  ...stderr names it a warning" \
  || bad "  ...stderr does not say warning: ${err:-<empty>}"
[[ "$out_bytes" == 0 ]] && ok "  ...stdout stays 0 bytes" \
  || bad "  ...stdout not empty ($out_bytes bytes)"
[[ "$(head -n1 "$g")" == 2 ]] && ok "  ...cursor reseeded to the newest id (2)" \
  || bad "  ...cursor not reseeded: '$(head -n1 "$g")'"
run "${fx[@]}" "$cli" digest --cursor "$g"
[[ "$rc" == 0 && -z "$err" && "$out_bytes" == 0 ]] \
  && ok "  ...next call is quiet again (warned once, not forever)" \
  || bad "  ...next call: rc=$rc stderr='$err'"

run "${fx[@]}" "$cli" peek '#probe' -n
expect "peek -n with no value" 2
run "${fx[@]}" "$cli" peek '#probe' --count
expect "peek --count with no value" 2
run "${fx[@]}" "$cli" peek '#probe' --after-id
expect "peek --after-id with no value" 2

run "${fx[@]}" "$cli" resolve ghost-nobody
expect "resolve <unknown>" 3
run "${fx[@]}" "$cli" resolve ghost-nobody --json
if [[ "$rc" == 3 ]] && jq -e '.ok == false and .data.registered == false and .error.error == "not-found"' "$tmp/out" >/dev/null 2>&1 \
   && jq -e '.error == "not-found" and .input == "ghost-nobody"' "$tmp/err" >/dev/null 2>&1; then
  ok "resolve <unknown> --json: ok:false envelope with the derived identity, JSON not-found on stderr, exit 3"
else
  bad "resolve <unknown> --json: rc=$rc stdout='$out' stderr='$err'"
fi
run "${fx[@]}" "$cli" resolve exit-probe
[[ "$rc" == 0 && -z "$err" ]] && ok "resolve <registered>: exit 0, stderr silent" \
  || bad "resolve <registered>: rc=$rc stderr='$err'"

port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
dead=(env COLLOQUY_HOME="$home" COLLOQUY_DB="$home/messages.db"
      XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
      COLLOQUY_HTTP="http://127.0.0.1:$port" COLLOQUY_HTTP_READS=
      COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
for verb in who sky; do
  run "${dead[@]}" "$cli" "$verb"
  expect "$verb against a dead daemon" 1
done
run "${dead[@]}" "$cli" resolve exit-probe
expect "resolve <registered> against a dead daemon" 1
[[ "$err" == *'try: colloquy doctor'* ]] && ok "resolve against a dead daemon names doctor" \
  || bad "resolve against a dead daemon gives no doctor hint: ${err:-<empty>}"
for args in "resolve exit-probe --json" "whoami --json"; do
  # shellcheck disable=SC2086  # args is a fixed word list
  run "${dead[@]}" "$cli" $args
  if [[ "$rc" == 1 && "$out" == "{\"ok\":false,\"error\":$err}" ]] \
     && jq -e '.error == "unreachable" and .exit == 1 and .suggestion == "colloquy doctor"' "$tmp/err" >/dev/null 2>&1; then
    ok "$args against a dead daemon: exit 1, JSON unreachable naming doctor, envelope without data"
  else
    bad "$args against a dead daemon: rc=$rc stdout='$out' stderr='$err'"
  fi
done

vocab='exit codes (shared vocabulary; each verb uses a subset): 0 ok · 1 fail · 2 usage · 3 not-found · 5 conflict'
legend_bad=0
for verb in init join say tail peek digest inbox whoami iam coin version \
            serve doctor who sky rooms mood status cooler chat; do
  line=$("${fx[@]}" "$cli" "$verb" --help 2>/dev/null | grep '^exit codes' || true)
  [[ -z "$line" ]] && continue
  if [[ "$line" != "$vocab" ]]; then
    legend_bad=1; bad "$verb --help legend reads as a per-verb promise: $line"
  fi
done
(( legend_bad )) || ok "non-claim verbs print the shared-vocabulary legend"
line=$("${fx[@]}" "$cli" resolve --help 2>/dev/null | grep '^exit codes')
[[ "$line" != *conflict* ]] && ok "resolve legend lists only its reachable codes" \
  || bad "resolve legend still promises conflict: $line"
line=$("${fx[@]}" "$cli" claim --help 2>/dev/null | grep '^exit codes')
[[ "$line" == *'5 conflict'* ]] && ok "claim legend keeps its 5 conflict" \
  || bad "claim legend lost 5 conflict: $line"

shome="$tmp/store-home"; mkdir -p "$shome"
st=(env COLLOQUY_HOME="$shome" COLLOQUY_DB="$shome/messages.db"
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
"${st[@]}" "$cli" say '#store' 'seed' >/dev/null 2>&1
chmod 0444 "$shome/messages.db"; chmod 0555 "$shome"
run "${st[@]}" "$cli" say '#store' 'onto a read-only store'
expect "say, read-only store" 1
run "${st[@]}" "$cli" peek '#store'
[[ "$rc" == 0 && "$out" == *seed* ]] && ok "peek, read-only store: still reads (exit 0)" \
  || bad "peek, read-only store: rc=$rc stdout='$out' stderr='$err'"
chmod 0700 "$shome"; chmod 0600 "$shome/messages.db"
# The same store with NO -wal/-shm sidecars. macOS's system
# SQLite keeps the sidecars after the last close, so the case above passes
# there even when a read-only store cannot be read on Linux, where they are
# deleted at close. Removing them after a TRUNCATE checkpoint makes the
# Linux shape on every host: a WAL reader then needs a -shm the read-only
# directory cannot hold.
rohome="$tmp/store-ro-nosidecar"; mkdir -p "$rohome"
ro=(env COLLOQUY_HOME="$rohome" COLLOQUY_DB="$rohome/messages.db"
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
"${ro[@]}" "$cli" say '#store' 'seed' >/dev/null 2>&1
python3 -c 'import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("PRAGMA wal_checkpoint(TRUNCATE)")
c.close()' "$rohome/messages.db"
rm -f "$rohome/messages.db-wal" "$rohome/messages.db-shm"
chmod 0444 "$rohome/messages.db"; chmod 0555 "$rohome"
if [[ -e "$rohome/messages.db-shm" || -e "$rohome/messages.db-wal" ]]; then
  bad "no-sidecar store still has a sidecar (the case below would be masked)"
fi
run "${ro[@]}" "$cli" peek '#store'
[[ "$rc" == 0 && "$out" == *seed* ]] \
  && ok "peek, read-only store without -wal/-shm: still reads (exit 0)" \
  || bad "peek, read-only store without -wal/-shm: rc=$rc stdout='$out' stderr='$err'"
run "${ro[@]}" "$cli" say '#store' 'onto a read-only store'
expect "say, read-only store without -wal/-shm" 1
[[ ! -e "$rohome/messages.db-shm" ]] && ok "read-only open left no -shm behind" \
  || bad "read-only open created a -shm in a 0555 directory"
chmod 0700 "$rohome"
pwhome="$tmp/store-ro-pendingwal"; pwsrc="$tmp/store-pendingwal-src"
mkdir -p "$pwhome" "$pwsrc"
env COLLOQUY_HOME="$pwsrc" COLLOQUY_DB="$pwsrc/messages.db" \
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state" COLLOQUY_HTTP= \
    COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1 \
    "$cli" say '#store' 'seed' >/dev/null 2>&1
python3 - "$pwsrc/messages.db" "$pwhome" <<'PY'
import shutil, sqlite3, sys
src, dst = sys.argv[1], sys.argv[2]
c = sqlite3.connect(src, isolation_level=None)
c.execute("PRAGMA wal_autocheckpoint = 0")
c.execute("INSERT INTO messages (ts, room, sender, body) "
          "VALUES (strftime('%s','now'), '#store', 'exit-probe', 'pending')")
shutil.copyfile(src, dst + "/messages.db")
shutil.copyfile(src + "-wal", dst + "/messages.db-wal")
c.close()
PY
chmod 0444 "$pwhome/messages.db" "$pwhome/messages.db-wal"; chmod 0555 "$pwhome"
pw=(env COLLOQUY_HOME="$pwhome" COLLOQUY_DB="$pwhome/messages.db"
    XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
    COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
run "${pw[@]}" "$cli" peek '#store'
[[ "$rc" == 1 || "$out" == *pending* ]] \
  && ok "peek, read-only store with a pending WAL and no -shm: exit 1 or the pending row, never a stale room (rc=$rc)" \
  || bad "peek, pending WAL without -shm read stale: rc=$rc stdout='$out'"
chmod 0700 "$pwhome"
# Full: a file-size limit below one page makes the next write fail with
# EFBIG, which SQLite reports as a disk error. Python ignores SIGXFSZ; the
# capture files stay under the limit.
run bash -c 'ulimit -f 1; exec "$@"' _ "${st[@]}" "$cli" say '#store' \
  "$(printf '%03000d' 0)"
expect "say, full store (file-size limit)" 1

ldir="$tmp/listener"; mkdir -p "$ldir"; echo ssh >"$ldir/mode"
python3 "$repo_root/scripts/fake-listener.py" "$ldir" 2>"$ldir/err" &
lpid=$!
trap 'kill "$lpid" 2>/dev/null; cleanup' EXIT
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -s "$ldir/url" ]] && break; sleep 0.1; done
read -r lurl <"$ldir/url" 2>/dev/null || lurl=''
if [[ -z "$lurl" ]]; then
  bad "fake listener never came up: $(cat "$ldir/err")"
else
  lst=(env COLLOQUY_HOME="$home" COLLOQUY_DB="$home/messages.db"
       XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
       COLLOQUY_HTTP="$lurl" COLLOQUY_HTTP_READS=
       COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
  for mode in ssh html truncated; do
    echo "$mode" >"$ldir/mode"
    for verb in "say #probe x" "peek #probe" who; do
      # shellcheck disable=SC2086 # verb: fixed words
      run "${lst[@]}" "$cli" $verb
      expect "$verb against a $mode listener" 1
      grep -q 'Traceback' "$tmp/err" && bad "  ...$verb printed a Python traceback"
    done
  done
  # Stall: the read timeout (5s) bounds it; 8s is the ceiling this asserts.
  echo stall >"$ldir/mode"
  t0=$(date +%s)
  run "${lst[@]}" "$cli" peek '#probe'
  t1=$(date +%s)
  expect "peek against a listener that never answers" 1
  (( t1 - t0 <= 8 )) && ok "  ...gave up in $((t1 - t0))s (bounded)" \
    || bad "  ...took $((t1 - t0))s"
  run "${lst[@]}" "$cli" say '#probe' stalled --json
  if [[ "$rc" == 1 ]] && jq -e '.ok == false and .error.error == "outcome-unknown" and .error.exit == 1' "$tmp/out" >/dev/null 2>&1; then
    ok "say --json against a stalling listener: outcome-unknown, exit 1"
  else
    bad "say --json against a stalling listener: rc=$rc stdout='$out'"
  fi
  echo html >"$ldir/mode"
  noscheme="${lurl#http://}"
  for verb in "say #probe x" "peek #probe"; do
    # shellcheck disable=SC2086 # verb: fixed words
    run "${lst[@]}" COLLOQUY_HTTP="$noscheme" "$cli" $verb
    expect "$verb with a scheme-less COLLOQUY_HTTP" 2
  done
fi

unreach='.ok == false and .error.error == "unreachable" and .error.exit == 1
         and (.error | keys_unsorted) == ["error","exit","input","suggestion","message"]'
json_verbs=("who" "sky" "rooms" "peek #probe" "inbox" "say #probe x"
            "resolve exit-probe" "whoami" "iam --role probe" "cooler --peek"
            "tail #probe" "digest --cursor $tmp/missing-python-cursor")
for v in "${json_verbs[@]}"; do
  read -r -a vargv <<<"$v"
  jpos=1; [[ "${vargv[0]}" == cooler ]] && jpos=2
  run "${dead[@]}" "$cli" "${vargv[@]:0:jpos}" --json "${vargv[@]:jpos}"
  if [[ "$rc" == 1 && "$out" == "{\"ok\":false,\"error\":$err}" ]] \
     && jq -e "$unreach" "$tmp/out" >/dev/null 2>&1; then
    ok "$v --json, dead daemon: unreachable, exit 1"
  else
    bad "$v --json, dead daemon: rc=$rc stdout='$out'"
  fi
done
zhome="$tmp/store-000"; mkdir -p "$zhome"
z=(env COLLOQUY_HOME="$zhome" COLLOQUY_DB="$zhome/messages.db"
   XDG_CONFIG_HOME="$config" XDG_STATE_HOME="$state"
   COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=exit-probe NO_COLOR=1)
"${z[@]}" "$cli" say '#probe' seed >/dev/null 2>&1
chmod 000 "$zhome/messages.db"
for v in "${json_verbs[@]}"; do
  [[ "$v" == tail* ]] && continue
  read -r -a vargv <<<"$v"
  jpos=1; [[ "${vargv[0]}" == cooler ]] && jpos=2
  run "${z[@]}" "$cli" "${vargv[@]:0:jpos}" --json "${vargv[@]:jpos}"
  if [[ "$rc" == 1 ]] && jq -e "$unreach" "$tmp/out" >/dev/null 2>&1; then
    ok "$v --json, mode-000 store: unreachable, exit 1"
  else
    bad "$v --json, mode-000 store: rc=$rc stdout='$out'"
  fi
done
chmod 600 "$zhome/messages.db"
twin_bad=0
for t in usage not-found conflict unreachable outcome-unknown fail; do
  b=$(bash -c 'source "$1"; CQ_JSON=1; cq_err "$2" "in\"put" "try é" "msg
two"' _ "$cli" "$t" 2>&1; echo "rc=$?")
  p=$(PYTHONPATH="$repo_root/lib" python3 -c 'import sys
from colloquy import cli
rc = cli._cq_err_emit(True, sys.argv[1], "in\"put", "try \u00e9", "msg\ntwo")
sys.stdout.flush(); sys.stderr.flush(); print("rc=%d" % rc)' "$t" 2>&1)
  [[ "$b" == "$p" ]] || { twin_bad=1; bad "cq_err twins differ for $t: bash='$b' python='$p'"; }
done
(( twin_bad )) || ok "cq_err (Bash) and _cq_err_emit (Python) print the same bytes for all six types"

printf 'probe-exit-honesty: %d ok, %d FAIL\n' "$pass" "$failn"
(( failn == 0 ))
