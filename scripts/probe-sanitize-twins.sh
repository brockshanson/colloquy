#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/probe-sanitize-twins.XXXXXX")
trap '[[ -n "${KEEP:-}" ]] || rm -rf "$tmp"' EXIT
[[ -n "${KEEP:-}" ]] && echo "probe-sanitize-twins: keeping $tmp"
fails=0 checks=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$1"; }

# ---- corpus: one hex string per line (no NUL: a Bash string cannot hold one)
python3 - "$tmp/corpus" <<'PY'
import random, sys
cases = [
    "plain", "tab\there", "cr\rlf\nnel\u0085ls ps end", "a\r\nb",
    "\x1b]52;c;Q0FOQVJZ\x07osc\x1b[2Jcsi", "c1\u009b31m\u009d0;T\u009c\u0080\u009f keep",
    "café → » ☕ 日本 😀", "del\x7f \x01\x1f",
    "x‪a‫b‬c‭d‮e⁦f⁧g⁨h⁩i",
    "‎‏؜ marks stay",
]
raw = [c.encode() for c in cases]
raw += [b"\x80", b"\xc2", b"\xc2A", b"\xff", b"\xfe\xff", b"a\x80b\xc2c\xff",
        b"\xe2\x82A", b"\xc0\x80", b"\xed\xa0\x80", b"\xf4\x90\x80\x80",
        b"\xf5\x80", b"\xe0\x80\x80", b"\xf0\x80\x80\x80", b"\xc2\x85\x80",
        b"\xe2\x80", b"\xe2\x80\xae\xe2", b"tail\xf0\x9f\x98"]
for n in (19, 20, 21, 25):
    raw.append("\n".join("l%d" % i for i in range(n)).encode())
raw.append("\r\n".join("w%d" % i for i in range(25)).encode())
raw.append("a\rb\nc\r\nd\u0085e f g\n\n\n\n\n\n\n\n\n\n\n\n\n\n\n\nz".encode())
raw.append("\n".join(str(i) for i in range(10000)).encode())
# Seeded fuzz: 220 strings drawn from bytes that matter to the twins.
rng = random.Random(1037)
alphabet = (list(range(1, 32)) + [0x7f] + list(range(0x80, 0x100))
            + [ord(c) for c in "ab /\\"]) * 1
pieces = [b"\xc2\x85", b"\xe2\x80\xa8", b"\xe2\x80\xa9", b"\r\n", b"\xe2\x80\xae",
          b"\xe2\x81\xa6", b"\xc2\x9b", b"\xef\xbf\xbd", "é".encode(), "😀".encode()]
for _ in range(220):
    out = bytearray()
    for _ in range(rng.randint(1, 40)):
        if rng.random() < 0.3:
            out += rng.choice(pieces)
        else:
            out.append(rng.choice(alphabet))
    raw.append(bytes(out))
with open(sys.argv[1], "w") as f:
    for r in raw:
        assert b"\x00" not in r
        f.write(r.hex() + "\n")
PY

python_twin() {
  PYTHONPATH="$repo_root/lib" python3 -c '
import sys
from colloquy import render
for line in open(sys.argv[1]):
    s = bytes.fromhex(line.strip()).decode("utf-8", "surrogateescape")
    print(render.sanitize_render(s).encode("utf-8", "surrogateescape").hex())
' "$1"
}

bash_twin() {
  LC_ALL=$2 "$BASH" --noprofile --norc -c '
source "$1"
while IFS= read -r hex; do
  esc=""
  for (( j = 0; j < ${#hex}; j += 2 )); do esc+="\\x${hex:j:2}"; done
  printf -v raw "%b" "$esc"
  sanitize_render "$raw"; printf "\n"
done <"$2"' _ "$cli" "$1" | python3 -c '
import sys
for line in sys.stdin.buffer:
    print(line.rstrip(b"\n").hex())'
}

echo "== twins =="
python_twin "$tmp/corpus" >"$tmp/py" || bad "Python twin crashed"
utf8_loc=$(locale -a 2>/dev/null | grep -i -m1 -E '^(C|en_US)\.utf-?8$' || true)
for loc in C POSIX ${utf8_loc:+"$utf8_loc"}; do
  bash_twin "$tmp/corpus" "$loc" >"$tmp/bash.$loc"
  diffs=$(paste -d' ' "$tmp/py" "$tmp/bash.$loc" | awk '$1 != $2 {n++} END {print n+0}')
  total=$(wc -l <"$tmp/corpus" | tr -d ' ')
  if [[ "$diffs" == 0 && -s "$tmp/bash.$loc" ]]; then
    ok "twin:$loc Bash == Python on all $total cases"
  else
    bad "twin:$loc Bash and Python differ on $diffs of $total cases"
  fi
done
[[ -n "$utf8_loc" ]] || echo "  SKIP twin:UTF-8 — no UTF-8 locale installed"

py_one()   { PYTHONPATH="$repo_root/lib" python3 -c '
import sys
from colloquy import render
sys.stdout.write(render.sanitize_render(bytes.fromhex(sys.argv[1]).decode("utf-8", "surrogateescape")).encode("utf-8", "surrogateescape").hex())' "$1"; }
bash_one() { printf '%s\n' "$1" >"$tmp/one"; bash_twin "$tmp/one" C; }

echo "== rules =="
fffd=efbfbd
for spec in "80:bare 0x80" "c2:0xC2 with no continuation" "ff:0xFF"; do
  hex=${spec%%:*} label=${spec#*:}
  p=$(py_one "61${hex}62") b=$(bash_one "61${hex}62")
  if [[ "$p" == "61${fffd}62" && "$b" == "61${fffd}62" ]]; then
    ok "invalid: $label becomes one U+FFFD in both twins"
  else
    bad "invalid: $label — python=$p bash=$b (want 61${fffd}62)"
  fi
done

bidi_hex=$(python3 -c 'print("".join("x%sy" % chr(c) for c in list(range(0x202a, 0x202f)) + list(range(0x2066, 0x206a))).encode().hex())')
p=$(py_one "$bidi_hex") b=$(bash_one "$bidi_hex")
want=$(python3 -c 'print(("xy" * 9).encode().hex())')
if [[ "$p" == "$want" && "$b" == "$want" ]]; then
  ok "bidi: all nine embedding/override/isolate controls stripped in both twins"
else
  bad "bidi: python=$p bash=$b (want $want)"
fi

cap_hex=$(python3 -c 'print("\n".join(str(i) for i in range(10000)).encode().hex())')
for twin in py bash; do
  out=$("${twin}_one" "$cap_hex" | python3 -c 'import sys; print(bytes.fromhex(sys.stdin.read().strip()).decode())')
  segs=$(printf '%s' "$out" | awk -F' / ' '{print NF}')
  if [[ "$segs" == 21 && "$out" == *' / 19 / [... 9980 more lines]' ]]; then
    ok "cap: $twin renders 10,000 lines as 20 plus one marker"
  else
    bad "cap: $twin rendered $segs segment(s), tail '${out: -40}'"
  fi
done

echo "== end to end =="
# The payload: bidi overrides and 10,000 lines. No invalid bytes: a stored
# row that is not UTF-8 fails the read before any renderer sees it (filed
# separately), so lone invalid bytes are held at the twin level above.
printf 'evil\xe2\x80\xae)txt.exe(gnp\xe2\x81\xa6x\xe2\x81\xa9 raw\n' >"$tmp/payloads"
seq 1 9999 | sed 's/^/line/' >>"$tmp/payloads"
e2e="$tmp/e2e.sh"
cat >"$e2e" <<'SH'
#!/usr/bin/env bash
# Runs inside with-fixture: plants the payload, then reads it back.
cli=$1 payload=$2 out=$3
# Prime digest's cursor first: a fresh cursor starts at "now".
COLLOQUY_HANDLE=reader "$cli" digest --cursor "$out/cur" </dev/null >/dev/null 2>&1
PYTHONPATH="$(dirname "$cli")/../lib" python3 - "$COLLOQUY_DB" "$payload" <<'PY'
import sys, time
from colloquy import core, db
conn = db.connect(sys.argv[1]); db.ensure_db(conn)
body = open(sys.argv[2], encoding="utf-8").read().rstrip("\n") + " @reader"
core.say(conn, room="#unm", ts=int(time.time()) - 5, body=body, sender="planter")
conn.execute("UPDATE agents SET mood = ? WHERE handle = 'planter'", ("mood\u202e\u2066x",))
conn.commit()
PY
export COLLOQUY_HANDLE=reader NO_COLOR=1
"$cli" peek '#unm' -n 5           </dev/null >"$out/peek"   2>&1
perl -e 'alarm 3; exec @ARGV' "$cli" tail '#unm' -n 5 </dev/null >"$out/tail" 2>&1
"$cli" digest --cursor "$out/cur" </dev/null >"$out/digest" 2>&1
"$cli" inbox                      </dev/null >"$out/inbox"  2>&1
"$cli" who                        </dev/null >"$out/who"    2>&1
"$cli" sky                        </dev/null >"$out/sky"    2>&1
"$cli" peek '#unm' -n 5 --json    </dev/null >"$out/json"   2>/dev/null
exit 0
SH
chmod +x "$e2e"
for mode in direct daemon; do
  mkdir -p "$tmp/out.$mode"
  flags=(); [[ "$mode" == daemon ]] && flags=(--daemon)
  env -u COLLOQUY_HANDLE "$repo_root/scripts/with-fixture.sh" ${flags[@]+"${flags[@]}"} -- \
    "$e2e" "$cli" "$tmp/payloads" "$tmp/out.$mode" >/dev/null 2>&1
  for verb in peek tail digest inbox who sky; do
    f="$tmp/out.$mode/$verb"
    verdict=$(python3 - "$f" "$verb" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
verb = sys.argv[2]
probs = []
for cp in list(range(0x202a, 0x202f)) + list(range(0x2066, 0x206a)):
    if chr(cp).encode() in data:
        probs.append("U+%04X" % cp)
try:
    data.decode("utf-8")
except UnicodeDecodeError as e:
    probs.append("invalid UTF-8 at %d" % e.start)
if data.count(b"line") > 60:
    probs.append("%d body lines" % data.count(b"line"))
# Positive control: the verb must actually show the planted row or agent.
needle = b"planter" if verb in ("who", "sky") else b"evil"
if needle not in data:
    probs.append("planted %s not shown" % needle.decode())
print("; ".join(probs) or "clean")
PY
)
    if [[ "$verdict" == clean ]]; then
      ok "e2e:$mode $verb neutralised (shows the planted text, no bidi, valid UTF-8, capped)"
    else
      bad "e2e:$mode $verb: $verdict"
    fi
  done
  if python3 -c '
import json, sys
rows = json.load(open(sys.argv[1]))["data"]
b = [r["body"] for r in rows if r["sender"] == "planter"][0]
assert "‮" in b and b.count("\n") == 9999, (b.count("\n"))' "$tmp/out.$mode/json" 2>/dev/null; then
    ok "e2e:$mode peek --json carries the raw body (bidi and all 10,000 lines)"
  else
    bad "e2e:$mode peek --json lost raw body content (the sanitizer must be render-only)"
  fi
done

if (( fails > 0 )); then
  printf 'probe-sanitize-twins: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-sanitize-twins: OK (%d checks)\n' "$checks"
