#!/usr/bin/env bash
set -euo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
if ! command -v claude >/dev/null 2>&1; then
  echo '*** SKIP lint-mod: Claude Code >=2.1.287 is missing; REQUIRED on the acceptance host ***' >&2
  [[ "${REQUIRE_CLAUDE_MODS:-0}" != 1 ]]; exit "$?"
fi
report=$(mktemp)
trap 'rm -f "$report"' EXIT
claude plugin validate --strict --json "${1:-$root/claude-plugin}" >"$report"
python3 - "$report" "${1:-$root/claude-plugin}/hooks/lens.js" <<'PYLINT'
import json,re,sys
r=json.load(open(sys.argv[1]))
# Spec allowlist, plus pane drawing (ui.resolve picks a surface's elements)
# and ui.open, which the owner allowed for the /colloquy pane only (2026-10-21).
allowed=set('process.run process.spawn ui.status ui.log ui.toast ui.invalidate clock.every clock.after store.get store.set command.register ui.resolve ui.open'.split())
seen=set(); reports=0
assert r['success']
for c in r.get('contents',[]):
    for note in c.get('notes',[]):
        if ' calls:' in note:
            reports+=1
            seen.update(re.findall(r'\$\.([a-z]+\.[A-Za-z]+)',note))
        if 'env writes:' in note and not note.endswith('nothing'):
            raise SystemExit('lint-mod: forbidden environment write: '+note)
if reports == 0: raise SystemExit('lint-mod: host supplied no calls inventory')
bad=seen-allowed
if bad: raise SystemExit('lint-mod: forbidden capabilities: '+', '.join(sorted(bad)))
# The host inventory lists only calls reachable from a hook; a forbidden call
# in code no hook reaches yet passed it (negative control, 2026-10-22). Scan
# every shipped module's source as well, so dead code cannot hold one either.
import glob,os
plugin=os.path.dirname(os.path.dirname(sys.argv[2]))
mods=[m for m in glob.glob(plugin+'/**/*.js',recursive=True) if '/tests/' not in m]
forbidden=re.compile(r'\$\s*\.\s*(?:http|model|prompt\s*\.\s*submit|session\s*\.\s*send|tool\s*\.\s*register|env\s*\.\s*set|fs\s*\.\s*write)\b')
hits=[os.path.relpath(m,plugin) for m in mods if forbidden.search(open(m).read())]
if hits: raise SystemExit('lint-mod: forbidden capability in source: '+', '.join(sorted(hits)))
# ui.open is allowed for one pane id, opened from one place.
src=open(sys.argv[2]).read()
opens=re.findall(r'\$\.ui\.open\(\{id: *([A-Za-z_]+)',src)
if len(re.findall(r'\$\.ui\.open\(',src))!=1 or opens!=['PANE'] or not re.search(r"const PANE = 'colloquy';",src):
    raise SystemExit('lint-mod: ui.open is allowed only as $.ui.open({id: PANE}) with PANE = colloquy')
print('lint-mod: PASS; calls: '+', '.join(sorted(seen)))
PYLINT
