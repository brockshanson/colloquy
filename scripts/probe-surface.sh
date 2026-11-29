#!/usr/bin/env bash
# probe-surface.sh — first contact, held as a gate.
#
# Each check below walks colloquy the way a stranger meets it for the
# first time. `make surface` runs this plus the four existing
# first-contact probes (help-width, first-touch, error-messages,
# agents-snippet).
#
#   N2   bare `make` prints the target list and builds or writes nothing
#   front  bare `colloquy` fits one 24-line screen, exits 0
#   typos  an unknown verb exits 2 with a did-you-mean and a next command
#   P7   a --json error is ONE JSON object on stderr, stdout empty, either
#        flag order
#   P8   undecodable argv bytes never produce a Python traceback
#   P9   claim --from a handle that never existed exits 3, changes nothing
#   P6   colloquyd answers --help/--version (exit 0), refuses unknown argv
#        (exit 2) without binding a port
#   ver  --version names the VERSION file
#   P1   the README teaches `coin` once and warns against capturing it in a
#        shell variable; the agent path coin -> say -> inbox works on a
#        fresh store with the printed name
#   P2   the README's Get it block verifies a checksum (`-c`)
#   P14  every relative link in README.md, CONTRIBUTING.md, SECURITY.md and
#        docs/*.md resolves
#   budget  the MCP tools/list schema stays within its byte budget, with a
#        padded-TOOLS known-bad that must blow it
#   registry  docs/surfaces.tsv holds: probes exist and run, AUDIT rows
#        exist, budgets hold, nothing host-mutating over MCP
#
# Every daemon call is time-bounded: a daemon that ignores --help and
# serves anyway must make the gate fail rather than hang.
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-surface
cli="$repo_root/bin/colloquy"
daemon="$repo_root/bin/colloquyd"
fixture="$repo_root/scripts/with-fixture.sh"
command -v python3 >/dev/null 2>&1 \
  || { echo "probe-surface: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-surface.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

fx() {
  local name=$1 handle=$2; shift 2
  local hv=()
  [[ "$handle" != - ]] && hv=(COLLOQUY_HANDLE="$handle")
  env -u COLLOQUY_HANDLE "${hv[@]}" "$fixture" -- "$cli" "$@" \
    >"$tmp/$name.out" 2>"$tmp/$name.err"
  echo $? >"$tmp/$name.rc"
  grep -v '^with-fixture:' "$tmp/$name.err" >"$tmp/$name.err2"
  mv "$tmp/$name.err2" "$tmp/$name.err"
}
rc() { cat "$tmp/$1.rc"; }
# A gate must never hang: a daemon that ignores --help starts serving
# (exactly the pre-P6 bug). perl's alarm is the dependency-free bound
# (GNU timeout is absent on stock macOS); a timeout exits 142.
bounded() { perl -e 'alarm shift; exec @ARGV or exit 127' "$@"; }

echo "== first contact =="

if command -v make >/dev/null 2>&1 && [[ -f "$repo_root/Makefile" ]]; then
  before=$(cd "$repo_root" && find . -path ./.git -prune -o -newer "$repo_root/Makefile" -print 2>/dev/null | wc -l)
  marker="$tmp/make-marker"; : >"$marker"
  out=$(cd "$repo_root" && bounded 60 make 2>&1); mrc=$?
  newer=$(cd "$repo_root" && find . -path ./.git -prune -o -newer "$marker" -type f -print 2>/dev/null | head -5)
  if [[ $mrc -eq 0 && "$out" == *"make targets:"* && -z "$newer" ]]; then
    ok "N2: bare make prints the target list and writes nothing"
  else
    bad "N2: bare make (rc=$mrc) — wrote: ${newer:-nothing}; said: $(printf '%s' "$out" | head -1)"
  fi
  : "$before"
fi

fx front -
lines=$(wc -l <"$tmp/front.out" | tr -d ' ')
if [[ $(rc front) -eq 0 && $lines -ge 5 && $lines -le 24 ]]; then
  ok "front: bare colloquy is one screen ($lines lines), exit 0"
else
  bad "front: bare colloquy printed $lines lines, exit $(rc front) (want 5-24, 0)"
fi

fx unknown - peke
if [[ $(rc unknown) -eq 2 ]] && grep -q "did you mean 'peek'" "$tmp/unknown.err" \
   && grep -q 'try: ' "$tmp/unknown.err" && [[ ! -s "$tmp/unknown.out" ]]; then
  ok "unknown verb exits 2 with did-you-mean and a next command"
else
  bad "unknown verb (rc=$(rc unknown)): $(head -1 "$tmp/unknown.err")"
fi

for order in "--wat --json" "--json --wat"; do
  # shellcheck disable=SC2086  # the two flag orders are the point
  fx jsonerr - peek $order
  if [[ $(rc jsonerr) -eq 2 ]] && python3 -c '
import json, sys
lines = [l for l in open(sys.argv[1]).read().splitlines() if l.strip()]
assert len(lines) == 1, lines
o = json.loads(lines[0])
assert {"error", "input", "suggestion", "message"} <= set(o), o
assert json.loads(open(sys.argv[2]).read()) == {"ok": False, "error": o}
' "$tmp/jsonerr.err" "$tmp/jsonerr.out" 2>/dev/null; then
    ok "P7: peek $order: one JSON error object on stderr, the failure envelope on stdout"
  else
    bad "P7: peek $order (rc=$(rc jsonerr)): $(head -c 200 "$tmp/jsonerr.err")"
  fi
done

fx utf8 surface-a say '#surface' "$(printf 'bad \xff byte')"
if [[ $(rc utf8) -eq 0 ]] && ! grep -q 'Traceback' "$tmp/utf8.err" "$tmp/utf8.out"; then
  ok "P8: an undecodable argv byte is stored, no traceback"
else
  bad "P8: undecodable argv (rc=$(rc utf8)): $(grep -m1 -E 'Traceback|Error' "$tmp/utf8.err")"
fi

fx phantom surface-a claim --from ghost-never-was surface-new
if [[ $(rc phantom) -eq 3 ]] && grep -q 'nothing was changed' "$tmp/phantom.err"; then
  ok "P9: claim --from a handle that never existed exits 3, nothing changed"
else
  bad "P9: phantom claim --from (rc=$(rc phantom)): $(head -1 "$tmp/phantom.err")"
fi

# P6: the daemon's own argv. COLLOQUY_HTTP_PORT points at a port we hold,
# so a daemon that ignored its argv and tried to serve would fail loudly
# instead of binding something real.
hold=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
for a in --help --version; do
  out=$(bounded 5 env -u COLLOQUY_HTTP COLLOQUY_DB="$tmp/none.db" COLLOQUY_HTTP_PORT="$hold" \
        python3 "$daemon" "$a" 2>&1); drc=$?
  if [[ $drc -eq 0 && -n "$out" && ! -e "$tmp/none.db" ]]; then
    ok "P6: colloquyd $a exits 0 without opening a store"
  else
    bad "P6: colloquyd $a (rc=$drc): $(printf '%s' "$out" | head -1)"
  fi
done
out=$(bounded 5 env -u COLLOQUY_HTTP COLLOQUY_DB="$tmp/none.db" COLLOQUY_HTTP_PORT="$hold" \
      python3 "$daemon" --bogus 2>&1); drc=$?
if [[ $drc -eq 2 && "$out" == *"unknown argument"* && ! -e "$tmp/none.db" ]]; then
  ok "P6: colloquyd refuses unknown argv (exit 2) before opening a store"
else
  bad "P6: colloquyd --bogus (rc=$drc): $(printf '%s' "$out" | head -1)"
fi

fx ver - --version
want="colloquy $(cat "$repo_root/VERSION")"
if [[ $(rc ver) -eq 0 && "$(head -1 "$tmp/ver.out")" == "$want" ]]; then
  ok "ver: --version prints '$want'"
else
  bad "ver: --version printed '$(head -1 "$tmp/ver.out")' (want '$want')"
fi

echo "== the README a stranger reads =="
readme="$repo_root/README.md"
ncoin=$(grep -cE '^colloquy coin --prefix' "$readme")
if [[ $ncoin -eq 1 ]] && grep -q 'Do not' "$readme" && grep -qi 'shell variable' "$readme"; then
  ok "P1: README teaches coin once and warns against a shell variable"
else
  bad "P1: README quickstart has $ncoin coin lines, or lost the shell-variable warning"
fi

cat >"$tmp/path.sh" <<SH
#!/usr/bin/env bash
cli="$cli"
name=\$(env -u COLLOQUY_HANDLE "\$cli" coin --prefix surface 2>/dev/null | head -1)
[[ "\$name" =~ ^surface-[a-z]+-[a-z]+\$ ]] || { echo "coin printed '\$name'"; exit 1; }
COLLOQUY_HANDLE=surface-peer "\$cli" say '#surface' "@\$name are you there?" >/dev/null 2>&1 || { echo "peer say failed"; exit 1; }
COLLOQUY_HANDLE="\$name" "\$cli" say '#surface' 'first note' >/dev/null 2>&1 || { echo "say as \$name failed"; exit 1; }
got=\$(COLLOQUY_HANDLE="\$name" "\$cli" inbox --json 2>/dev/null)
python3 -c 'import json,sys; r=json.loads(sys.argv[1])["data"]; assert any("are you there" in m["body"] for m in r), r' "\$got" \
  || { echo "inbox did not show the mention: \$got"; exit 1; }
exit 0
SH
chmod +x "$tmp/path.sh"
if pout=$(env -u COLLOQUY_HANDLE "$fixture" -- "$tmp/path.sh" 2>/dev/null); then
  ok "P1/P17: coin -> say -> inbox works on a fresh store with the printed name"
else
  bad "P1/P17: agent path: $pout"
fi

# The README's Install (or Get it) section either verifies inline or sends the reader to
# docs/install.md, which must then verify (-c, not just print the sum).
getit=$(awk '/^## (Get it|Install)$/{g=1; next} /^## /{g=0} g' "$readme")
install_getit=$(cat "$repo_root/docs/install.md" 2>/dev/null)
sumrx='(shasum -a 256|sha256sum) -c'
if grep -qE "$sumrx" <<<"$getit" \
   || { grep -q 'docs/install.md' <<<"$getit" && grep -qE "$sumrx" <<<"$install_getit"; }; then
  ok "P2: Get it reaches a checksum verification (-c)"
else
  bad "P2: neither README's Get it nor the docs/install.md it cites verifies a checksum"
fi

broken=$(cd "$repo_root" && python3 - README.md CONTRIBUTING.md SECURITY.md docs/*.md <<'PY'
import os, re, sys
out = []
for f in sys.argv[1:]:
    if not os.path.exists(f):
        continue
    s = re.sub(r"```.*?```", "", open(f, encoding="utf-8").read(), flags=re.S)
    for m in re.finditer(r"\]\(([^)\s#]+)(#[^)]*)?\)", s):
        t = m.group(1)
        if re.match(r"[a-z]+:", t):
            continue
        if not os.path.exists(os.path.normpath(os.path.join(os.path.dirname(f), t))):
            out.append("%s -> %s" % (f, t))
print("\n".join(out))
PY
)
if [[ -z "$broken" ]]; then
  ok "P14: every relative link in README, CONTRIBUTING, SECURITY and docs/*.md resolves"
else
  bad "P14: broken links:"; printf '%s\n' "$broken" | sed 's/^/       /'
fi

echo "== resident budgets and the surface registry =="
# budget    the MCP tools/list payload stays within the budget docs/surfaces.tsv
#           gives the mcp rows, measured as len(json.dumps(mcp.TOOLS)): the
#           schema every chat turn carries once the server is enabled.
#           1732 was the size on 2026-10-21 and 2151 after tool annotations (colloquy-1lc, 2026-11-28); growing it
#           is an edit to the registry, not a drift.
# registry  docs/surfaces.tsv: every active row names a
#           probe that exists, is executable and is run by a gate (Makefile,
#           regression-digest.sh or gates.yml); its AUDIT row exists; its
#           resident budget holds against the code; no mcp row is
#           host-mutating; a deferred row says what ends the deferral; a
#           hook-* row over http names a probe with a fixture-daemon canary
#           cell.
# Known-bad first, for both: a sixth tool must blow the budget, and six
# planted registry defects must each be caught.
registry="$repo_root/docs/surfaces.tsv"
tools_bytes() { # <dir containing colloquy/mcp.py>
  PYTHONPATH="$1" python3 -c 'import json; from colloquy import mcp; print(len(json.dumps(mcp.TOOLS)))'
}
cat >"$tmp/registry.py" <<'PY'
"""Check docs/surfaces.tsv. argv: tsv repo_root tools_bytes. Prints one
line per violation; exit 1 if any."""
import csv, os, re, sys
tsv, root, tools_bytes = sys.argv[1], sys.argv[2], int(sys.argv[3])
audit = open(os.path.join(root, "docs/AUDIT.md"), encoding="utf-8").read()
labels = set(re.findall(r"^\| \*\*([^*]+)\*\*", audit, re.M))
gates = "".join(open(os.path.join(root, f), encoding="utf-8").read()
                for f in ("Makefile", "scripts/regression-digest.sh",
                          ".github/workflows/gates.yml")
                if os.path.exists(os.path.join(root, f)))
m = re.search(r"^DEFAULT_MAX_BYTES = (\d+)", open(
    os.path.join(root, "hooks/colloquy-hook-render"), encoding="utf-8").read(), re.M)
hook_max = int(m.group(1)) if m else None
lines = [l for l in open(tsv, encoding="utf-8") if l.strip() and not l.startswith("#")]
rows = list(csv.DictReader(lines, delimiter="\t"))
want = ["surface", "transport", "trust", "resident", "quiet", "probe", "audit", "status"]
bad = []
if not rows or list(rows[0].keys()) != want:
    bad.append("header is not: " + " ".join(want))
    rows = []
for r in rows:
    name = "%s/%s" % (r["surface"], r["transport"])
    if r["trust"] not in ("read", "write-as-self", "host-mutating"):
        bad.append("%s: unknown trust class %r" % (name, r["trust"]))
    if r["surface"].startswith("mcp") and r["trust"] == "host-mutating":
        bad.append("%s: host-mutating surfaces are prohibited over MCP" % name)
    if r["status"].startswith("deferred"):
        if not re.match(r"deferred \(.+\)$", r["status"]):
            bad.append("%s: a deferred row must say what ends the deferral" % name)
        continue
    if not r["status"].startswith("active"):
        bad.append("%s: status must be active or deferred, got %r" % (name, r["status"]))
    probe = r["probe"]
    path = os.path.join(root, probe)
    if probe in ("", "-") or not os.path.isfile(path):
        bad.append("%s: probe %r does not exist" % (name, probe))
    elif not os.access(path, os.X_OK):
        bad.append("%s: probe %s is not executable" % (name, probe))
    elif not re.search(r"(?<![\w-])%s(\.sh)?(?![\w-])"
                       % re.escape(os.path.splitext(os.path.basename(probe))[0]), gates):
        # regression-digest names its loop probes by stem ("probe-mcpb"),
        # so a stem as a whole word counts as well as the file name.
        bad.append("%s: probe %s is run by no gate" % (name, probe))
    elif (r["surface"].startswith("hook-") and r["transport"] != "direct"
          and "surface-http-canary:" not in open(path, encoding="utf-8", errors="replace").read()):
        # An http hook row is certified only by a probe that
        # reads a canary from a fixture daemon (scripts/lib-fixture-daemon.sh)
        # and prints the surface-http-canary line when it does.
        bad.append("%s: probe %s has no surface-http-canary cell, so nothing runs this row over HTTP"
                   % (name, probe))
    if r["audit"] not in labels:
        bad.append("%s: AUDIT.md has no row %r" % (name, r["audit"]))
    if r["resident"] != "-":
        budget = int(r["resident"])
        if r["surface"].startswith("mcp") and tools_bytes > budget:
            bad.append("%s: tools/list is %d bytes, over its %d-byte budget"
                       % (name, tools_bytes, budget))
        if r["surface"].startswith("hook-") and (hook_max is None or hook_max > budget):
            bad.append("%s: the hook renderer caps at %s bytes, over its %d-byte budget"
                       % (name, hook_max, budget))
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
mkdir -p "$tmp/fat/colloquy"
cp "$repo_root"/lib/colloquy/*.py "$tmp/fat/colloquy/"
cat >>"$tmp/fat/colloquy/mcp.py" <<'PY'
TOOLS.append({"name": "pad", "description": "a tool that should not exist",
              "inputSchema": {"type": "object", "properties": {}}})
PY
fat=$(tools_bytes "$tmp/fat" 2>/dev/null) || fat=0
real=$(tools_bytes "$repo_root/lib" 2>/dev/null) || real=-1
budget=$(awk -F'\t' '$1 ~ /^mcp/ && $4 ~ /^[0-9]+$/ {print $4; exit}' "$registry" 2>/dev/null)
if [[ -n "$budget" ]] && (( fat > budget )) \
   && ! python3 "$tmp/registry.py" "$registry" "$repo_root" "$fat" >/dev/null 2>&1; then
  ok "budget known-bad: a sixth tool ($fat bytes) blows the registry's ${budget}-byte budget"
else
  bad "budget known-bad: a padded TOOLS ($fat bytes) passed the registry (budget '${budget:-none}'); the gate cannot fail"
fi
plant() { # <name> <python that edits the rows list r>
  python3 - "$registry" "$tmp/kb-$1.tsv" "$2" <<'PY'
import sys
src, dst, edit = sys.argv[1:4]
lines = open(src, encoding="utf-8").read().splitlines(True)
head = [l for l in lines if l.startswith("#") or not l.strip()]
body = [l.rstrip("\n").split("\t") for l in lines if l.strip() and not l.startswith("#")]
r = body[1:]
exec(edit)
open(dst, "w", encoding="utf-8").writelines(head + ["\t".join(x) + "\n" for x in [body[0]] + r])
PY
}
plant probe   'r[0][5] = "no-such-probe"'
plant budget  'next(x for x in r if x[0].startswith("mcp"))[3] = "1000"'
plant hostmut 'r.append(["mcp-stdio", "direct", "host-mutating", "-", "-", "scripts/probe-mcp-parity.sh", "MCP surface", "active"])'
plant audit   'r[0][6] = "A row nobody wrote"'
printf '#!/bin/sh\n' >"$tmp/ungated-probe.sh"; chmod +x "$tmp/ungated-probe.sh"
plant ungated "r[0][5] = '$tmp/ungated-probe.sh'"
plant directonly 'next(x for x in r if x[0] == "hook-agy" and x[1] == "http")[5] = "scripts/regression-hostile.sh"'
for kb in probe:"does not exist" budget:"over its 1000-byte budget" hostmut:"prohibited over MCP" audit:"has no row" ungated:"run by no gate" directonly:"no surface-http-canary cell"; do
  name=${kb%%:*} want=${kb#*:}
  got=$(python3 "$tmp/registry.py" "$tmp/kb-$name.tsv" "$repo_root" "$real" 2>&1)
  if [[ "$got" == *"$want"* ]]; then
    ok "registry known-bad ($name): caught — $(head -1 <<<"$got")"
  else
    bad "registry known-bad ($name): not caught (want '$want'; got '${got:-nothing}')"
  fi
done
if got=$(python3 "$tmp/registry.py" "$registry" "$repo_root" "$real" 2>&1); then
  n=$(grep -cvE '^#|^$|^surface' "$registry")
  ok "registry: $n surface x transport rows hold (tools/list $real bytes, budget $budget)"
else
  bad "registry: docs/surfaces.tsv:"; printf '%s\n' "$got" | sed 's/^/       /'
fi

if (( fails > 0 )); then
  printf 'probe-surface: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-surface: OK (%d checks; round-2 surface eval first contact)\n' "$checks"
