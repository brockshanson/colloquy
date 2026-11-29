#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-doc-status.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

check() {
  python3 - "$@" <<'PY'
import re, sys
bad = 0
for path in sys.argv[1:]:
    head = open(path, encoding="utf-8", errors="replace").read().split("\n")[:12]
    word = None
    for line in head:
        m = re.search(r"\*\*Status:\*\*\s*\**\s*([A-Za-z]+)", line)
        if m:
            word = m.group(1).lower()
            break
    if word is None:
        print("%s: no **Status:** line in the first 12 lines" % path)
        bad += 1
    elif word not in ("binding", "proposed", "superseded"):
        print("%s: status %r is not binding, proposed or superseded" % (path, word))
        bad += 1
sys.exit(1 if bad else 0)
PY
}

printf '# A\n\nno status here\n' >"$tmp/none.md"
printf '# B\n\n**Status:** draft for owner review\n' >"$tmp/draft.md"
printf '# C\n\n**Bead:** x · **Status:** binding\n' >"$tmp/ok.md"
control=$(check "$tmp/none.md" "$tmp/draft.md" "$tmp/ok.md")
if [[ $(printf '%s\n' "$control" | grep -c .) -ne 2 ]] \
   || ! grep -q 'none.md: no' <<<"$control" || ! grep -q "draft.md: status 'draft'" <<<"$control"; then
  echo "lint-doc-status: FAIL known-bad control did not flag exactly the two planted docs:" >&2
  printf '%s\n' "$control" | sed 's/^/  /' >&2
  exit 1
fi

shopt -s nullglob
docs=("$repo_root"/docs/*.md "$repo_root"/docs/internal/*.md)
if out=$(check "${docs[@]}"); then
  echo "lint-doc-status: OK (${#docs[@]} docs; control flagged 2 of 2 planted)"
else
  printf '%s\n' "$out" | sed "s#$repo_root/##; s/^/lint-doc-status: /" >&2
  echo "lint-doc-status: FAIL ($(printf '%s\n' "$out" | grep -c .) of ${#docs[@]} docs)" >&2
  exit 1
fi
