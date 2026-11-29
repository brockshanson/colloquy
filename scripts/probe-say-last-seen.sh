#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-last-seen.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
checks=0
fail() { echo "probe-say-last-seen: FAIL: $*" >&2; exit 1; }
ok() { checks=$((checks + 1)); }

cat >"$tmp/scenario.sh" <<'SCENARIO'
#!/usr/bin/env bash
set -euo pipefail
out="$1"; cli="$2"
mkdir -p "$out"
COLLOQUY_HANDLE=kestrel "$cli" say -q '#ls' 'kestrel was here'
COLLOQUY_HANDLE=finch   "$cli" say -q '#ls' 'finch was here'
now=$(python3 -c 'import time; print(int(time.time()))')
python3 - "$COLLOQUY_DB" "$((now - 10800))" "$((now - 300))" <<'PY'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
c.execute("UPDATE agents SET last_seen = ? WHERE handle = 'kestrel'", (int(sys.argv[2]),))
c.execute("UPDATE agents SET last_seen = ? WHERE handle = 'finch'", (int(sys.argv[3]),))
c.commit()
PY
printf '%s %s\n' "$((now - 10800))" "$((now - 300))" >"$out/planted"
COLLOQUY_HANDLE=poster "$cli" say '#ls' '@kestrel @finch are you around?' 2>"$out/a.err"
COLLOQUY_HANDLE=poster "$cli" say '@kestrel' 'ping' 2>"$out/b.err"
COLLOQUY_HANDLE=poster "$cli" say '#ls' 'no one in particular' 2>"$out/c.err"
COLLOQUY_HANDLE=poster "$cli" say --json '#ls' 'hey @finch and @kestrel' >"$out/d.json"
COLLOQUY_HANDLE=poster "$cli" say --json '#ls' 'plain' >"$out/d0.json"
SCENARIO
chmod +x "$tmp/scenario.sh"

for mode in direct http; do
  flags=()
  [[ "$mode" == http ]] && flags=(--daemon)
  "$repo_root/scripts/with-fixture.sh" "${flags[@]}" -- \
    "$tmp/scenario.sh" "$tmp/$mode" "$repo_root/bin/colloquy" 2>"$tmp/$mode.fixture.log" \
    || { cat "$tmp/$mode.fixture.log" >&2; fail "$mode: scenario failed"; }
  d="$tmp/$mode"
  read -r k_ts f_ts <"$d/planted"
  a=$(cat "$d/a.err")
  [[ "$a" == *"@kestrel last seen 3h ago"* ]] || fail "$mode A: no kestrel clause in [$a]"; ok
  [[ "$a" != *"@finch last seen"* ]] || fail "$mode A: recent finch got a clause in [$a]"; ok
  b=$(cat "$d/b.err")
  [[ "$b" == *"@kestrel last seen 3h ago"* ]] || fail "$mode B: mention room gave no clause in [$b]"; ok
  c=$(cat "$d/c.err")
  [[ "$c" != *"last seen"* ]] || fail "$mode C: unmentioned post got a clause in [$c]"; ok
  got=$(jq -c '.data.addressees' "$d/d.json")
  want="[{\"handle\":\"finch\",\"last_seen_ts\":$f_ts},{\"handle\":\"kestrel\",\"last_seen_ts\":$k_ts}]"
  [[ "$got" == "$want" ]] || fail "$mode D: addressees [$got], want [$want]"; ok
  got0=$(jq -c '.data.addressees' "$d/d0.json")
  [[ "$got0" == "[]" ]] || fail "$mode D: unmentioned addressees [$got0], want []"; ok
done

secs() { sed -E 's/ [0-9]+s ago/ Ns ago/g' "$1"; }
for f in a.err b.err c.err; do
  [[ "$(secs "$tmp/direct/$f")" == "$(secs "$tmp/http/$f")" ]] \
    || fail "E: $f differs: direct [$(cat "$tmp/direct/$f")] http [$(cat "$tmp/http/$f")]"; ok
done
for f in d.json d0.json; do
  dj=$(jq -cS '.data | del(.ts) | .addressees |= map(del(.last_seen_ts))' "$tmp/direct/$f")
  hj=$(jq -cS '.data | del(.ts) | .addressees |= map(del(.last_seen_ts))' "$tmp/http/$f")
  [[ "$dj" == "$hj" ]] || fail "E: $f differs: direct $dj http $hj"; ok
done

counts=$(PYTHONPATH="$repo_root/lib" python3 -I -c '
import sys, tempfile, os
sys.path.insert(0, sys.argv[1])
from colloquy import db, core
d = tempfile.mkdtemp()
c = db.connect(os.path.join(d, "m.db")); db.ensure_db(c)
core.say(c, room="#f", sender="kestrel", body="seed", ts=1000)
def n(body, room="#f"):
    seen = []
    c.set_trace_callback(seen.append)
    core.say(c, room=room, sender="poster", body=body, ts=2000)
    c.set_trace_callback(None)
    return len(seen)
print(n("no mention here"), n("hi @kestrel"), n("x", room="@kestrel"))
' "$repo_root/lib")
read -r plain mention mroom <<<"$counts"
[[ "$plain" == 7 ]] || fail "F: a post with no mention ran $plain statements, want 7"; ok
[[ "$mention" == 8 ]] || fail "F: a body mention ran $mention statements, want 8"; ok
[[ "$mroom" == 8 ]] || fail "F: a mention room ran $mroom statements, want 8"; ok

echo "probe-say-last-seen: ok ($checks checks)"
