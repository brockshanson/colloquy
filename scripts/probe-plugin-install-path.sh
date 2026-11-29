#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/cq-plugin-path.XXXXXX")
trap 'chmod -R u+w "$work" 2>/dev/null; rm -rf "$work"' EXIT
fails=0
pass() { printf 'PASS %-7s %s\n' "$1" "${2:-}"; }
fail() { printf 'FAIL %-7s %s\n' "$1" "${2:-}"; fails=$((fails + 1)); }

mkdir -p "$work/src"
(cd "$repo_root" && tar --exclude=./.git --exclude=./dist --exclude=./.beads \
   --exclude=./scratch --exclude=./.context -cf - .) | (cd "$work/src" && tar -xf -)
prefix="$work/prefix"
(cd "$work/src" && env -u COLLOQUY_HTTP -u COLLOQUY_DB HOME="$work/home" \
   make install PREFIX="$prefix") >"$work/install.log" 2>&1
rc=$?
market="$prefix/share/colloquy-agent-assets/claude-plugin"
if (( rc == 0 )) && [[ -f "$market/.claude-plugin/marketplace.json" \
      && -f "$market/colloquy/.claude-plugin/plugin.json" ]]; then
  pass built "marketplace installed under PREFIX/share"
else
  fail built "rc=$rc; $(ls "$market" 2>&1 | head -2 | tr '\n' ' ')"
fi

if grep -Fq "claude plugin marketplace add \"$market\"" "$work/install.log"; then
  pass told "install names the installed marketplace path"
else
  fail told "no 'claude plugin marketplace add \"$market\"' in install output"
fi

readme="$repo_root/README.md"
if grep -Fq 'colloquy-agent-assets/claude-plugin' "$readme" \
   && ! grep -Fq '$PWD/dist/claude-plugin' "$readme"; then
  pass readme "README adds the marketplace from the installed copy"
else
  fail readme "README still points at \$PWD/dist/claude-plugin"
fi

(( fails == 0 )) && echo "probe-plugin-install-path: all cells PASS" || echo "probe-plugin-install-path: FAIL"
(( fails == 0 ))
