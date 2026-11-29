#!/usr/bin/env bash
set -uo pipefail

require=0
tarball=
usage() { echo "usage: scripts/lint-secrets.sh [--require] [--tarball PATH]" >&2; exit 2; }
while (( $# )); do
  case "$1" in
    --require) require=1 ;;
    --tarball) [[ $# -ge 2 && -n "$2" ]] || usage; tarball=$2; shift ;;
    *) usage ;;
  esac
  shift
done

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

if ! command -v gitleaks >/dev/null 2>&1; then
  if (( require )); then
    echo "lint-secrets: FAIL gitleaks is not installed (--require); see .github/workflows/gates.yml for the pinned version" >&2
    exit 1
  fi
  echo "lint-secrets: SKIP gitleaks is not installed — nothing was scanned (install gitleaks 8.x, or let CI run it)"
  exit 0
fi

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-lint-secrets.XXXXXX")
config="$repo_root/.gitleaks.toml"
[[ -f "$config" ]] || { echo "lint-secrets: FAIL missing $config" >&2; exit 1; }
trap 'rm -rf "$tmp"' EXIT

fails=0
scan() {
  local label=$1 dir=$2 report="$tmp/$1.json" rc
  gitleaks dir --redact --no-banner --log-level error --config "$config" \
    --report-format json --report-path "$report" --exit-code 3 "$dir" >/dev/null 2>"$tmp/$label.err"
  rc=$?
  case "$rc" in
    0) return 0 ;;
    3) return 3 ;;
    *) echo "lint-secrets: gitleaks failed on $label (exit $rc):" >&2
       sed 's/^/  /' "$tmp/$label.err" >&2
       return 1 ;;
  esac
}
findings() {
  python3 -c '
import json, sys
import os
# TMPDIR may end in "/", and gitleaks reports a normalised path.
prefix = os.path.realpath(sys.argv[2]) + os.sep
for f in json.load(open(sys.argv[1])):
    path = os.path.realpath(f.get("File", ""))
    if path.startswith(prefix):
        path = path[len(prefix):]
    print("  %s  %s:%s" % (f.get("RuleID", "?"), path, f.get("StartLine", "?")))
' "$tmp/$1.json" "$2"
}

mkdir -p "$tmp/control"
python3 -c '
import secrets, string
alnum = string.ascii_letters + string.digits
print("token = \"ghp_" + "".join(secrets.choice(alnum) for _ in range(36)) + "\"")
' >"$tmp/control/planted.py"
scan control "$tmp/control"
case $? in
  3) echo "lint-secrets: ok   known-bad: a planted GitHub-token-shaped string is found" ;;
  0) echo "lint-secrets: FAIL known-bad: gitleaks did not find the planted token; a clean scan below would mean nothing" >&2
     exit 1 ;;
  *) exit 1 ;;
esac

fixture="$repo_root/claude-plugin/tests/secret-fixtures.js"
if [[ -f "$fixture" ]]; then
  mkdir -p "$tmp/fixture-known/claude-plugin/tests" "$tmp/fixture-elsewhere"
  python3 - "$fixture" "$tmp/fixture-known/claude-plugin/tests/secret-fixtures.js" <<'PYFIX'
import json,pathlib,sys
s=pathlib.Path(sys.argv[1]).read_text()
d=json.loads(s.split('export const fixtures = ',1)[1].split(';\n',1)[0])
pathlib.Path(sys.argv[2]).write_text(d['openai-api-key'][-1])
PYFIX
  scan fixture-known "$tmp/fixture-known"
  [[ $? == 0 ]] || { echo 'lint-secrets: FAIL exact vendor fixture not recognized' >&2; exit 1; }
  cp "$tmp/fixture-known/claude-plugin/tests/secret-fixtures.js" "$tmp/fixture-elsewhere/note.js"
  scan fixture-elsewhere "$tmp/fixture-elsewhere"
  [[ $? == 3 ]] || { echo 'lint-secrets: FAIL fixture exception escaped its path' >&2; exit 1; }
  cp "$tmp/control/planted.py" "$tmp/fixture-known/claude-plugin/tests/secret-fixtures.js"
  scan fixture-new "$tmp/fixture-known"
  [[ $? == 3 ]] || { echo 'lint-secrets: FAIL new token hidden in fixture path' >&2; exit 1; }
  echo 'lint-secrets: ok   fixture exception is exact-value AND exact-path (two detection controls)'
fi

mkdir -p "$tmp/tree"
( cd "$repo_root" && git ls-files -z --cached ) \
  | ( cd "$repo_root" && xargs -0 tar -cf - 2>/dev/null ) \
  | tar -xf - -C "$tmp/tree"
ntree=$(find "$tmp/tree" -type f | wc -l | tr -d ' ')
scan tree "$tmp/tree"
case $? in
  0) echo "lint-secrets: ok   tree: no findings ($ntree tracked files)" ;;
  3) echo "lint-secrets: FAIL tree: gitleaks findings (redacted):" >&2
     findings tree "$tmp/tree" >&2; fails=$((fails + 1)) ;;
  *) fails=$((fails + 1)) ;;
esac

if [[ -n "$tarball" ]]; then
  [[ -f "$tarball" ]] || { echo "lint-secrets: FAIL tarball: $tarball does not exist" >&2; exit 1; }
else
  version=$(cat "$repo_root/VERSION")
  tarball="$repo_root/dist/colloquy-$version.tar.gz"
fi
if [[ -f "$tarball" ]]; then
  mkdir -p "$tmp/tarball"
  tar -xzf "$tarball" -C "$tmp/tarball"
  ntar=$(find "$tmp/tarball" -type f | wc -l | tr -d ' ')
  scan tarball "$tmp/tarball"
  case $? in
    0) echo "lint-secrets: ok   tarball: no findings (${tarball##*/}, $ntar files)" ;;
    3) echo "lint-secrets: FAIL tarball: gitleaks findings (redacted):" >&2
       findings tarball "$tmp/tarball" >&2; fails=$((fails + 1)) ;;
    *) fails=$((fails + 1)) ;;
  esac
elif (( require )); then
  echo "lint-secrets: FAIL tarball: ${tarball#"$repo_root"/} not built (--require; make lint-secrets builds it)" >&2
  fails=$((fails + 1))
else
  echo "lint-secrets: SKIP tarball: ${tarball#"$repo_root"/} not built (make lint-secrets builds it)"
fi

if (( fails > 0 )); then
  echo "lint-secrets: FAIL ($(gitleaks version 2>/dev/null))" >&2
  exit 1
fi
echo "lint-secrets: OK ($(gitleaks version 2>/dev/null))"
