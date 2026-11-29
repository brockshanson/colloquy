#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root" || exit 2
HANDLES=${HANDLES:-}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-release-check.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

fails=0
pass() { printf '  PASS %-12s %s\n' "$1" "$2"; }
fail() { printf '  FAIL %-12s %s\n' "$1" "$2"; fails=$((fails + 1)); }
skip() { printf '  SKIP %-12s %s\n' "$1" "$2"; }

version=$(cat VERSION)

dirty=$(git status --porcelain --untracked-files=no | wc -l | tr -d ' ')
if [[ $dirty == 0 ]]; then pass clean "no tracked changes"
else fail clean "$dirty tracked file(s) changed: commit or stash first"; fi

python3 - "$tmp/untracked" <<'PY'
import fnmatch, subprocess, sys
untracked = subprocess.run(["git", "ls-files", "--others", "--exclude-standard"],
                           capture_output=True, text=True).stdout.split()
def entries(path):
    out = []
    for line in open(path):
        line = line.split("#", 1)[0].strip()
        if line:
            out.append(line)
    return out
manifest = entries("packaging/manifest.txt")
exclude = entries("packaging/public-export.exclude")
try:
    exclude += entries("packaging/private-export.exclude")
except OSError:
    print("release-check: WARN no overlay at packaging/private-export.exclude; using the public exclude list only",
          file=sys.stderr)
def in_manifest(p):
    for e in manifest:
        if e.endswith("/**"):
            if p.startswith(e[:-3] + "/"):
                return True
        elif fnmatch.fnmatch(p, e):
            return True
    return False
def excluded(p):
    for e in exclude:
        if e.endswith("/"):
            if p.startswith(e) or fnmatch.fnmatch(p + "/", e) or any(
                    fnmatch.fnmatch("/".join(p.split("/")[:i]) + "/", e)
                    for i in range(1, p.count("/") + 1)):
                return True
        elif fnmatch.fnmatch(p, e):
            return True
    return False
hits = [p for p in untracked if in_manifest(p) or not excluded(p)]
open(sys.argv[1], "w").write("\n".join(hits))
PY
n=$(grep -c . "$tmp/untracked" 2>/dev/null || true)
if [[ ${n:-0} == 0 ]]; then pass untracked "no untracked file would enter dist or the export"
else fail untracked "$n untracked file(s) would enter dist or the export: $(head -3 "$tmp/untracked" | tr '\n' ' ')"; fi

top=$(grep -m1 -E '^## \[' CHANGELOG.md | sed -E 's/^## \[([^]]+)\].*/\1/')
if [[ "$top" == "v$version" ]]; then pass version "CHANGELOG top section is [v$version]"
else fail version "CHANGELOG top section is [$top], VERSION is $version"; fi

last_tag=$(git describe --tags --abbrev=0 2>/dev/null || true)
if [[ -z "$last_tag" ]]; then
  skip tag-lag "no tags in this checkout"
else
  since=$(git rev-list --count "$last_tag"..HEAD)
  if [[ "$since" -gt 0 && "v$version" == "$last_tag" ]]; then
    fail tag-lag "VERSION $version is the last tag, $since commit(s) since"
  else
    pass tag-lag "last tag $last_tag, VERSION $version, $since commit(s) since"
  fi
fi

unlanded=()
while IFS= read -r b; do
  [[ -z "$b" ]] && continue
  if git cherry HEAD "$b" 2>/dev/null | grep -q '^+'; then unlanded+=("$b"); fi
done < <(git for-each-ref --format='%(refname:short)' refs/heads/claude/ refs/heads/seval/ refs/heads/reconcile/)
if (( ${#unlanded[@]} == 0 )); then pass branches "no claude/ seval/ reconcile/ branch holds unlanded commits"
else fail branches "${#unlanded[@]} branch(es) hold commits not in HEAD: ${unlanded[*]:0:5}"; fi

if command -v bd >/dev/null 2>&1 && bd list --limit 1 --json >/dev/null 2>&1; then
  bd list --status open,in_progress --limit 0 --json >"$tmp/beads.json" 2>/dev/null
  python3 - "$tmp/beads.json" >"$tmp/stale" <<'PY'
import json, re, subprocess, sys
rx = re.compile(r"(?:fixed|landed|done|resolved|closes?)\s+(?:by|in|at)\s+`?([0-9a-f]{7,40})\b", re.I)
for b in json.load(open(sys.argv[1])):
    text = " ".join(str(b.get(k) or "") for k in ("description", "notes", "close_reason"))
    for sha in set(rx.findall(text)):
        ok = subprocess.run(["git", "merge-base", "--is-ancestor", sha, "HEAD"],
                            capture_output=True).returncode == 0
        if ok:
            print("%s cites %s" % (b["id"], sha))
            break
PY
  n=$(grep -c . "$tmp/stale" || true)
  if [[ ${n:-0} == 0 ]]; then pass beads "no open bead cites a fix that is already in HEAD"
  else fail beads "$n open bead(s) cite a landed fix: $(head -3 "$tmp/stale" | tr '\n' ';')"; fi
else
  skip beads "bd not available here"
fi

if [[ -z "$HANDLES" ]]; then
  fail export "HANDLES=<file> not given (build it from the maintainer database; never commit it)"
elif scripts/lint-private.sh --worktree --require-owner --handles "$HANDLES" >"$tmp/export.log" 2>&1; then
  pass export "lint-private --worktree --handles: OK"
else
  fail export "lint-private: $(grep -E 'HIT|DANGLING|HANDLE|FAIL — maintainer scan' "$tmp/export.log" | head -2 | tr '\n' ' ')"
fi

build() {
  if [[ -n "${CQ_RELEASE_DIST_CMD:-}" ]]; then
    bash -c "$CQ_RELEASE_DIST_CMD \"\$1\"" _ "$1"
  else
    # The `make dist` recipe itself, not a hand copy of its last line: the
    # recipe also generates dist/claude-plugin, which the manifest ships, so
    # a bare build-dist.py fails on any checkout that never ran it (and
    # hashes a stale one on any that did). A fresh copy of
    # the tracked files keeps the checkout read-only and its dist/ out of it.
    local src
    src=$(mktemp -d "$tmp/src.XXXXXX")
    git ls-files -z --cached | xargs -0 tar -cf - 2>/dev/null | tar -xf - -C "$src" || return 1
    SOURCE_DATE_EPOCH=0 make -C "$src" --no-print-directory dist || return 1
    mkdir -p "$1" && mv "$src"/dist/colloquy-*.tar.gz "$1"/
  fi
}
if build "$tmp/d1" >/dev/null 2>&1 && build "$tmp/d2" >/dev/null 2>&1; then
  s1=$(cat "$tmp"/d1/*.tar.gz | shasum -a 256 | cut -c1-16)
  s2=$(cat "$tmp"/d2/*.tar.gz | shasum -a 256 | cut -c1-16)
  if [[ "$s1" == "$s2" ]]; then pass reproducible "two builds, sha256 ${s1}…"
  else fail reproducible "two builds differ: ${s1}… vs ${s2}…"; fi
else
  fail reproducible "dist build failed"
fi

built=$(ls "$tmp"/d1/*.tar.gz 2>/dev/null | head -1)
if scripts/lint-secrets.sh --require --tarball "${built:-$tmp/d1/colloquy-$version.tar.gz}" >"$tmp/secrets.log" 2>&1; then
  pass secrets "$(tail -1 "$tmp/secrets.log")"
else
  fail secrets "$(grep -E 'FAIL' "$tmp/secrets.log" | head -2 | tr '\n' ' ')"
fi

tb_args=(--require-owner --tarball "${built:-$tmp/d1/colloquy-$version.tar.gz}")
[[ -n "$HANDLES" ]] && tb_args+=(--handles "$HANDLES")
if [[ -z "$built" ]]; then
  fail tarball "no tarball was built to lint"
elif scripts/lint-private.sh "${tb_args[@]}" >"$tmp/tarball.log" 2>&1; then
  pass tarball "lint-private --tarball: $(grep -E '^lint-private: scanned' "$tmp/tarball.log" | head -1 | sed 's/^lint-private: //')"
else
  fail tarball "lint-private --tarball: $(grep -E 'EXCLUDED|HIT|HANDLE|FAIL — maintainer scan' "$tmp/tarball.log" | head -2 | tr '\n' ' ')"
fi

if (( fails > 0 )); then echo "release-check: FAIL ($fails check(s))"; exit 1; fi
echo "release-check: OK"
