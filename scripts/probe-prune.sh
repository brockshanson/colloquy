#!/usr/bin/env bash
set -uo pipefail

for _t in python3 jq; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_t" >&2; exit 2; }
done

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="${CQ_PROBE_CLI:-$repo_root/bin/colloquy}"
lib="${CQ_PROBE_LIB:-$repo_root/lib}"
root=$(mktemp -d "${TMPDIR:-/tmp}/cqprune.XXXXXX")
trap 'rm -rf "$root"' EXIT
fails=0
cell() {
  printf '%-4s %s\n' "$1" "$2"
  [[ "$1" == FAIL ]] && fails=$((fails + 1))
  return 0
}

db="$root/store/messages.db"
base_env=(
  HOME="$root/home" XDG_DATA_HOME="$root/xdg" XDG_CONFIG_HOME="$root/config"
  XDG_STATE_HOME="$root/state" COLLOQUY_HOME= COLLOQUY_DB="$db"
  COLLOQUY_HTTP= COLLOQUY_HTTP_READS= COLLOQUY_HANDLE=prune-probe
  COLLOQUY_FIXTURE_ROOT= COLLOQUY_FIXTURE_HTTP=
)
mkdir -p "$root/home" "$root/config"
cq() { env "${base_env[@]}" "$cli" "$@"; }
sql() {
  PYTHONPATH="$lib" python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
for row in c.execute(sys.argv[2]).fetchall():
    print("|".join("" if v is None else str(v) for v in row))
c.commit()' "$db" "$1"
}

for n in 1 2 3 4; do cq say '#old' "old $n" >/dev/null 2>&1; done
cq say '#keep' 'old but another room' >/dev/null 2>&1
cq say '#old' 'fresh' >/dev/null 2>&1
sql "UPDATE messages SET ts = ts - 3*86400 WHERE body LIKE 'old%'" >/dev/null
cq touch 2 >/dev/null 2>&1
before_ids=$(sql "SELECT group_concat(id) FROM messages")

dry=$(cq prune --before 1d --room '#old' --json 2>&1)
if [[ "$(jq -r '.data.count' <<<"$dry" 2>/dev/null)" == 4 \
   && "$(jq -r '.data.dry_run' <<<"$dry")" == true \
   && "$(sql "SELECT group_concat(id) FROM messages")" == "$before_ids" ]]; then
  cell PASS "without --yes: reports 4 notes in #old and removes nothing"
else
  cell FAIL "dry run: $dry"
fi

out=$(cq prune --before 1d --room '#old' --yes --json 2>&1)
left=$(sql "SELECT group_concat(body, ',') FROM messages ORDER BY id")
if [[ "$(jq -r '.data.count' <<<"$out" 2>/dev/null)" == 4 && "$left" == 'old but another room,fresh' ]]; then
  cell PASS "--yes removes the 4 old #old notes; the other room and the fresh note stay"
else
  cell FAIL "prune --yes: $out; left: $left"
fi
if [[ "$(sql "SELECT COUNT(*) FROM touches WHERE message_id = 2")" == 0 ]]; then
  cell PASS "touches of a removed note go with it"
else
  cell FAIL "a touch of a removed note was left behind"
fi
rec=$(sql "SELECT operator_uid, room, id_min, id_max, count FROM prunes")
if [[ "$rec" == "$(id -u)|#old|1|4|4" ]]; then
  cell PASS "a removal record names the account, room, id range and count"
else
  cell FAIL "removal record is '$rec'"
fi
if sql "SELECT * FROM prunes" | grep -q 'old [0-9]'; then
  cell FAIL "the removal record carries a note body"
else
  cell PASS "the removal record carries no note body"
fi

reuse_after_top_prune() {
  local store=$1 top next
  env "${base_env[@]}" COLLOQUY_DB="$store" "$cli" say '#top' 'highest' >/dev/null 2>&1
  top=$(COLLOQUY_PROBE_DB="$store" python3 -c '
import os, sqlite3
c = sqlite3.connect(os.environ["COLLOQUY_PROBE_DB"])
c.execute("UPDATE messages SET ts = ts - 3*86400 WHERE id = (SELECT MAX(id) FROM messages)")
c.commit(); print(c.execute("SELECT MAX(id) FROM messages").fetchone()[0])')
  env "${base_env[@]}" COLLOQUY_DB="$store" "$cli" prune --before 1d --room '#top' --yes >/dev/null 2>&1
  env "${base_env[@]}" COLLOQUY_DB="$store" "$cli" say '#top' 'after the top was pruned' >/dev/null 2>&1
  next=$(COLLOQUY_PROBE_DB="$store" python3 -c '
import os, sqlite3
print(sqlite3.connect(os.environ["COLLOQUY_PROBE_DB"]).execute("SELECT MAX(id) FROM messages").fetchone()[0])')
  printf '%s %s' "$top" "$next"
}
read -r top next <<<"$(reuse_after_top_prune "$db")"
gone=$(sql "SELECT COUNT(*) FROM messages WHERE body = 'highest'")
if [[ "$top" =~ ^[0-9]+$ && "$next" =~ ^[0-9]+$ && "$gone" == 0 ]] && (( next > top )); then
  cell PASS "removing the highest id (#$top) does not let it be reissued (next id $next)"
else
  cell FAIL "after removing the highest id #$top the next id was $next"
fi
plain="$root/plain/messages.db"
mkdir -p "$root/plain"
python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("CREATE TABLE messages (id INTEGER PRIMARY KEY, ts INTEGER NOT NULL, room TEXT NOT NULL, sender TEXT NOT NULL, body TEXT NOT NULL, bloom INTEGER NOT NULL DEFAULT 100)")
c.commit()' "$plain"
read -r ptop pnext <<<"$(reuse_after_top_prune "$plain")"
pgone=$(COLLOQUY_PROBE_DB="$plain" python3 -c '
import os, sqlite3
print(sqlite3.connect(os.environ["COLLOQUY_PROBE_DB"]).execute("SELECT body FROM messages WHERE id = (SELECT MAX(id) FROM messages)").fetchone()[0])')
if [[ "$ptop" =~ ^[0-9]+$ && "$pnext" == "$ptop" && "$pgone" == 'after the top was pruned' ]]; then
  cell PASS "known-bad: without AUTOINCREMENT the same steps reissue #$ptop, so the check above can fail"
else
  cell FAIL "known-bad control did not reissue the id (top $ptop, next $pnext); the non-reuse check proves nothing"
fi
new_id=$next
after=$(cq peek --all --after-id 4 --json 2>/dev/null | jq -r '[.data[].id] | join(",")')
if [[ "$new_id" =~ ^[0-9]+$ ]] && [[ ",$after," == *",$new_id,"* ]]; then
  cell PASS "a cursor at a pruned id still reads every newer note"
else
  cell FAIL "peek --after-id 4 returned '$after'"
fi
if [[ "$(sql "SELECT COUNT(*) FROM agents WHERE handle = 'prune-probe'")" == 1 ]]; then
  cell PASS "the handle's identity row survives"
else
  cell FAIL "the agents row was removed"
fi

if env "${base_env[@]}" COLLOQUY_HTTP=http://127.0.0.1:9 "$cli" prune --before 1d --yes >/dev/null 2>"$root/http.err"; then
  cell FAIL "prune ran with COLLOQUY_HTTP set"
elif grep -q 'operator-only and local' "$root/http.err"; then
  cell PASS "prune refuses whenever COLLOQUY_HTTP is set"
else
  cell FAIL "prune with COLLOQUY_HTTP failed for another reason: $(head -1 "$root/http.err")"
fi
envelope() {
  local label=$1 want=$2 type=$3; shift 3
  local out rc
  out=$(env "${base_env[@]}" "$@" 2>/dev/null); rc=$?
  if (( rc == want )) && [[ "$(jq -r '.ok' <<<"$out" 2>/dev/null)" == "$([[ $want == 0 ]] && echo true || echo false)" ]] \
     && { [[ $want == 0 ]] || [[ "$(jq -r '.error.error' <<<"$out")" == "$type" ]]; }; then
    cell PASS "--json $label: exit $want and one envelope on stdout"
  else
    cell FAIL "--json $label: exit $rc, stdout '$out'"
  fi
}
envelope "missing store" 3 not-found COLLOQUY_DB="$root/absent/messages.db" "$cli" prune --before 1d --json
envelope "unknown flag (flag after --json)" 2 usage "$cli" prune --json --bogus
envelope "unknown flag (flag before --json)" 2 usage "$cli" prune --bogus --json
envelope "COLLOQUY_HTTP set" 1 fail COLLOQUY_HTTP=http://127.0.0.1:9 "$cli" prune --before 1d --json
envelope "dry run" 0 - "$cli" prune --before 1d --json
bad_before=0
for bad in 30x -5d ''; do
  cq prune --before "$bad" >/dev/null 2>&1; rc=$?
  (( rc == 2 )) || { cell FAIL "--before '$bad' exited $rc, want 2"; bad_before=1; }
done
(( bad_before )) || cell PASS "a malformed --before is a usage error (exit 2)"

if grep -Eq 'prune|DELETE FROM messages' "$repo_root/bin/colloquyd" "$lib/colloquy/mcp.py" "$lib/colloquy/core.py" "$lib/colloquy/cli.py"; then
  cell FAIL "the daemon, MCP server, core or cli module names prune or deletes messages"
else
  cell PASS "no daemon route, MCP tool, core or cli verb can reach prune"
fi

if (( fails )); then
  echo "probe-prune: FAIL ($fails)"
  exit 1
fi
echo "probe-prune: OK (dry run, room scope, touches, removal record, no reuse, cursor, identity kept, HTTP refused, unreachable from daemon and MCP)"
