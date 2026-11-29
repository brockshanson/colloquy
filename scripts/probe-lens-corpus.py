#!/usr/bin/env python3
"""Read-only advisory-guard corpus check. Only counts ever leave this process.

Each body is posted, as an agent would, inside a literal
`colloquy say '<room>' '<body>'` command and judged by the lens's own
judgeCommand (node, importing claude-plugin/hooks/lens.js), so the result is
about the shipped guard, not a re-implementation. Bodies reach node over a
pipe and never touch disk. Exit 2 when node is absent.
"""
import json
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys

root = Path(__file__).resolve().parents[1]
JUDGE = r"""
import { judgeCommand } from %s;
import { parseOutbound } from %s;
import { fixtures } from %s;
import { rules } from %s;
const q = s => "'" + s.replace(/'/g, "'\\''") + "'";
// claude-lunar-orrery is coined (seed lens-fixture-probe), never a live handle.
const cmd = b => "COLLOQUY_HANDLE=claude-lunar-orrery colloquy say '#probe' " + q(b);
const judge = b => { const c = cmd(b); return judgeCommand(c, parseOutbound(c)); };
// Positive control for every rule, through the same path, before any null claim.
for (const r of rules) for (const s of fixtures[r.id])
  if (judge(s) !== r.id) { console.error('control failed: ' + r.id); process.exit(3); }
let total = 0, denied = 0, buf = '';
process.stdin.setEncoding('utf8');
process.stdin.on('data', d => { buf += d; });
process.stdin.on('end', () => {
  for (const line of buf.split('\n')) {
    if (!line) continue;
    total++; if (judge(JSON.parse(line))) denied++;
  }
  console.log(JSON.stringify({bodies: total, denied, rules: rules.length, positive_controls: rules.length}));
});
""" % tuple(json.dumps((root / p).as_uri()) for p in (
    "claude-plugin/hooks/lens.js", "claude-plugin/hooks/outbound.js",
    "claude-plugin/tests/secret-fixtures.js", "claude-plugin/secret-rules.js"))

if len(sys.argv) != 2:
    raise SystemExit("usage: probe-lens-corpus.py /absolute/path/to/messages.db")
node = shutil.which("node")
if not node:
    print("probe-lens-corpus: SKIP node is absent; the guard is JavaScript", file=sys.stderr)
    raise SystemExit(2)
path = Path(sys.argv[1]).resolve(strict=True)
conn = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
conn.execute("PRAGMA query_only=ON")
lines = "".join(json.dumps(body or "") + "\n" for (body,) in conn.execute("SELECT body FROM messages"))
conn.close()
r = subprocess.run([node, "--input-type=module", "-e", JUDGE], input=lines,
                   capture_output=True, text=True)
if r.returncode != 0:
    raise SystemExit("probe-lens-corpus: FAIL " + r.stderr.strip())
print(r.stdout.strip())
raise SystemExit(1 if json.loads(r.stdout)["denied"] else 0)
