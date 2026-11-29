#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
work=$(mktemp -d "${TMPDIR:-/tmp}/cq-help-all.XXXXXX")
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'PASS %-10s %s\n' "$1" "${2:-}"; }
fail() { printf 'FAIL %-10s %s\n' "$1" "${2:-}"; fails=$((fails + 1)); }

run() { env -u COLLOQUY_HTTP -u COLLOQUY_DB COLLOQUY_HOME="$work/store" \
          XDG_CONFIG_HOME="$work/config" NO_COLOR=1 "$cli" "$@"; }

run help --all >"$work/all" 2>&1 || { fail help-all "exit $?"; exit 1; }
sed -n '/^environment$/,/^$/p' "$work/all" >"$work/env"

verbs=$(sed -n 's/^    \([a-z][a-z]*\))  *cmd_.*/\1/p' "$cli" | sort -u)
missing=""
for v in $verbs; do
  grep -Eq "(colloquy $v( |$)|alias: $v\))" "$work/all" || missing="$missing $v"
done
if [[ -z "$missing" ]]; then pass verbs "$(wc -w <<<"$verbs" | tr -d ' ') dispatched verbs named"
else fail verbs "missing:$missing"; fi

{
  cat "$repo_root/README.md" "$repo_root/docs/install.md"
  for v in $verbs; do run "$v" --help 2>&1; done
  "$repo_root/hooks/colloquy-python" --exec "$repo_root/bin/colloquyd" --help 2>&1
} >"$work/docs"
named=$(grep -Eo 'COLLOQUY_[A-Z_]*[A-Z]|NO_COLOR' "$work/docs" | sort -u)
missing=""
for e in $named; do
  grep -Eq "^  $e( |$)" "$work/env" || missing="$missing $e"
done
if [[ -n "$named" && -z "$missing" ]]; then pass env "$(wc -w <<<"$named" | tr -d ' ') documented variables listed"
else fail env "not in help --all's environment section:$missing"; fi

if grep -qi 'every verb, flag' "$work/all" || grep -qi 'every verb, flag' <(run help 2>&1); then
  fail no-flag-claim "help still claims to list every flag"
else
  pass no-flag-claim
fi

(( fails == 0 )) && echo "probe-help-all: all cells PASS" || echo "probe-help-all: FAIL"
(( fails == 0 ))
