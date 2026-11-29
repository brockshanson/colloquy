#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-dead-bash.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

scan() {
  python3 - "$@" <<'PY'
import os, re, sys
cli, extra = sys.argv[1], sys.argv[2:]

def code(text):
    return "\n".join(l for l in text.split("\n") if not l.lstrip().startswith("#"))

src = open(cli, encoding="utf-8", errors="replace").read()
defs = re.findall(r"^([A-Za-z_][A-Za-z0-9_]*)\(\) *\{", src, re.M)
body = code(src)
others = ""
for root in extra:
    for dp, _, fs in os.walk(root):
        for f in fs:
            try:
                others += code(open(os.path.join(dp, f), encoding="utf-8",
                                    errors="replace").read()) + "\n"
            except OSError:
                pass
dead = []
for d in defs:
    word = re.compile(r"(?<![\w-])%s(?![\w-])" % re.escape(d))
    if len(word.findall(body)) <= 1 and not word.search(others):
        dead.append(d)
for d in dead:
    print(d)
sys.exit(1 if dead else 0)
PY
}

cat >"$tmp/planted" <<'SH'
used() { :; }
orphan() { :; }
# only_in_comment is mentioned here and nowhere else
only_in_comment() { :; }
main() { used; }
main "$@"
SH
planted=$(scan "$tmp/planted")
if [[ "$planted" == $'orphan\nonly_in_comment' ]]; then
  echo "  ok   known-bad: flags exactly the planted orphan and the comment-only caller"
else
  echo "  FAIL known-bad: did not flag exactly the planted functions (got: ${planted//$'\n'/ })"
  exit 1
fi

if dead=$(scan "$repo_root/bin/colloquy" "$repo_root/scripts" "$repo_root/hooks"); then
  echo "lint-dead-bash: OK (every bin/colloquy function has a caller)"
else
  echo "lint-dead-bash: FAIL — functions in bin/colloquy with no caller:"
  printf '%s\n' "$dead" | sed 's/^/  /'
  exit 1
fi
