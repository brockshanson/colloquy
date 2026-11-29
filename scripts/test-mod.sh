#!/usr/bin/env bash
set -euo pipefail
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
if ! command -v claude >/dev/null 2>&1; then
  echo '*** SKIP test-mod: Claude Code >=2.1.287 is missing; REQUIRED on the acceptance host ***' >&2
  [[ "${REQUIRE_CLAUDE_MODS:-0}" != 1 ]]; exit "$?"
fi
expected=$(COLLOQUY_HTTP= COLLOQUY_COIN_NO_CHECK=1 "$root/bin/colloquy" coin --prefix claude lens-test)
[[ "$expected" == claude-plush-awl ]] || { echo 'test-mod: seeded identity fixture drifted' >&2; exit 1; }
claude plugin test "$root/claude-plugin"
python3 "$root/scripts/probe-render-sanitize.py"
