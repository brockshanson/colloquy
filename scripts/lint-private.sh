#!/usr/bin/env bash
# lint-private.sh — keep private state and owner identifiers out of the public
# export and the release tarball.
#
# The public repo is a history-free export of this repo's tip: every tracked
# path minus packaging/public-export.exclude. This lint is the gate on that
# export. It is NOT a fifth per-commit gate: run it at export and release
# checkpoints.
#
# Usage:
#   scripts/lint-private.sh --worktree          # tracked files (working copy) minus the exclude list
#   scripts/lint-private.sh --rev REV           # `git archive REV` minus the exclude list
#   scripts/lint-private.sh --tree DIR          # a candidate export tree, scanned as-is
#   scripts/lint-private.sh --tarball FILE      # a `make dist` tarball (top-level dir stripped)
#   scripts/lint-private.sh --self-test         # positive control: prove each planted hit is caught
#   [--exclude FILE] [--require-owner]          # use owner inputs for maintainer approval
#   [--handles FILE]                            # also fail on a live handle named in FILE (alone: --worktree)
#   [--report]                                  # print dangling references, do not fail on them
#
# Three checks, one pass, plus a tracker-ref check (full, short, eval and
# bare forms; see "tracker refs" below) that lists every shipped file naming a
# private tracker ID and fails the scan, in every mode. --tree skips .git/:
#   owner     generic home paths (any macOS or Linux home) plus the owner's
#             private terms, in file contents and in path names. The terms
#             come from packaging/private-terms.txt through
#             scripts/private-terms.sh; that file is never shipped or
#             exported, and without it this prints "SKIP private-terms: <path>
#             absent" and checks the generic patterns only. lint-packaging
#             uses the same set and the same exemption list.
#   dangling  (--worktree, --rev, --tree) exported text that names an
#             excluded path: a literal path, or a markdown link that resolves
#             into an exclude entry. Only entries that hold tracked content
#             count: a reference to one resolves here and not in the export.
#             --report prints these without failing; it is the transition
#             mode while the files that cite excluded paths are rewritten.
#             (--tarball leaves this to lint-packaging's own dangling check.)
#   handles   (--handles FILE) a whole-word live handle from FILE in exported
#             text. FILE is built at export time from the owner's database
#             and never committed; the fixture names allowlisted below are
#             skipped.
#
# In --worktree/--rev the exclude list is a FILTER (those paths are private by
# design). In --tree/--tarball an excluded path that is PRESENT is itself a
# violation: it should never have been exported.
#
# Exit: 0 clean (allowlisted hits only), 1 violations, 2 usage or missing tool.
#
# Portable grep(1) only: ripgrep is not a colloquy dependency, and a missing
# scanner must never produce a pass. Every tool is asserted
# present before any scan, and a scan of zero files is a failure, not a pass.

set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
exclude_file="$repo_root/packaging/public-export.exclude"

usage() {
  sed -n '/^# Usage:/,/^# Three checks/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//' >&2
  exit 2
}

# shellcheck source=private-terms.sh
. "$repo_root/scripts/private-terms.sh" \
  || { echo "lint-private: missing loader: $repo_root/scripts/private-terms.sh" >&2; exit 2; }

dangling_allow_reason() {
  case $1 in
    packaging/public-export.exclude) echo "it is the exclude list" ;;
    scripts/lint-private.sh) echo "reads the exclude list and documents its entries" ;;
    scripts/lint-packaging.sh) echo "the tarball half of the same boundary: names what must never ship" ;;
    scripts/lint-doc-status.sh) echo "documents which doc trees carry status lines, excluded ones included" ;;
    scripts/private-terms.sh) echo "the loader: names the private terms file it reads" ;;
    .gitignore) echo "ignores runtime directories the exclude list also names" ;;
    .dockerignore) echo "keeps the same private paths out of the docker build context" ;;
    packaging/manifest.txt) echo "the ship allowlist: names what it leaves out" ;;
    *) return 1 ;;
  esac
}

handle_allow_reason() {
  case $1 in
    alice|bob|carol|dave|eve) echo "conventional fixture name" ;;
    mallory|peer-mallory) echo "conventional adversary fixture (hostile and hook probes)" ;;
    peer-alice|peer-asker|peer-noise) echo "hook-probe fixture peers" ;;
    claude|codex|gemini|agy) echo "agent product name, and a hooks/ directory name" ;;
    codex-probe|test-poster|golden-probe) echo "test fixture identity; it is in a real database only because old fixtures leaked there (catalogued in CLAUDE.md history), not a person's agent" ;;
    *) return 1 ;;
  esac
}

excludes=()
overlay_names=()
overlay_file=""
scan_grep() {
  local rc=0
  grep "$@" || rc=$?
  if (( rc > 1 )); then
    printf 'lint-private: grep failed (exit %d)\n' "$rc" >&2
    exit 2
  fi
  return "$rc"
}

grep_lines() {
  scan_grep "$@" || [[ $? == 1 ]]
}

load_excludes() {
  [[ -f $exclude_file ]] || { echo "lint-private: missing exclude list: $exclude_file" >&2; exit 2; }
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%%#*}
    line=$(printf '%s' "$line" | tr -d '[:space:]')
    [[ -n $line ]] && excludes+=("$line")
  done < "$exclude_file" || exit 2
  (( ${#excludes[@]} )) || { echo "lint-private: exclude list is empty: $exclude_file" >&2; exit 2; }
  local overlay=${exclude_file%/*}/private-export.exclude name
  if [[ -e $overlay || -L $overlay ]]; then
    [[ -f $overlay && -r $overlay ]] || exit 2
    overlay_file=$overlay
    while IFS= read -r line || [[ -n $line ]]; do
      line=${line%%#*}
      line=$(printf '%s' "$line" | tr -d '[:space:]')
      [[ -n $line ]] || continue
      excludes+=("$line")
      name=${line##*/}
      name=${name#\*}
      name=${name%\*}
      name=${name%.*}
      [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || {
        echo 'lint-private: invalid private overlay name' >&2
        exit 2
      }
      overlay_names+=("$name")
    done < "$overlay" || exit 2
    [[ -n ${overlay_names[0]:-} ]] || exit 2
  else
    echo "lint-private: WARN no overlay at ${overlay#"$repo_root"/}; using the public exclude list only" >&2
  fi
}

entry_matches() {
  local entry=${1,,} path=${2,,}
  if [[ $entry == */ ]]; then
    [[ $path == "$entry"* ]]
  else
    # shellcheck disable=SC2053 # the entry is a glob on purpose
    [[ $path == $entry ]]
  fi
}

TARBALL_PAYLOAD=(dist/claude-plugin/)

is_tarball_payload() {
  local p
  for p in "${TARBALL_PAYLOAD[@]}"; do
    [[ $1 == "$p"* || ( $1 == */ && $p == "$1"* ) ]] && return 0
  done
  return 1
}

is_excluded() {
  local entry
  if [[ ${SCAN_MODE:-} == tarball ]] && is_tarball_payload "$1"; then
    return 1
  fi
  for entry in "${excludes[@]}"; do
    if entry_matches "$entry" "$1" || { [[ $1 == */ ]] && entry_matches "$entry" "${1%/}"; }; then
      return 0
    fi
  done
  return 1
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null 2>&1 \
      || { echo "lint-private: missing required tool: $tool" >&2; exit 2; }
  done
}

# entry_ere ENTRY -> an ERE that finds ENTRY written as a path in text. A
# top-level dot entry (.codex/, .claude/...) may not follow a '/' or '~': there
# it is the user's home configuration ($HOME/.codex), not this repository's.
entry_ere() {
  local e=${1%/} out="" c i
  for (( i = 0; i < ${#e}; i++ )); do
    c=${e:i:1}
    case $c in
      '*') out+='[A-Za-z0-9_./-]*' ;;
      '?') out+='[A-Za-z0-9_./-]' ;;
      '.'|'['|']'|'('|')'|'+'|'{'|'}'|'|'|'^'|'$'|'\') out+="\\$c" ;;
      *) out+=$c ;;
    esac
  done
  if [[ $e == .* ]]; then
    printf '(^|[^A-Za-z0-9_./~-])%s([^A-Za-z0-9_-]|$)' "$out"
  else
    printf '(^|[^A-Za-z0-9_.-])%s([^A-Za-z0-9_-]|$)' "$out"
  fi
}

expected_absent_reason() {
  case $1 in
    packaging/private-terms.txt) echo "guards name it to SKIP loudly when it is absent" ;;
    packaging/private-export.exclude) echo "the exclude readers name it to warn when it is absent" ;;
    *) return 1 ;;
  esac
}

dangling_ere=""
dangling_from() {
  local entry p found
  dangling_ere=""
  for entry in "${excludes[@]}"; do
    expected_absent_reason "$entry" >/dev/null && continue
    found=0
    while IFS= read -r p; do
      if entry_matches "$entry" "$p"; then found=1; break; fi
    done < "$1"
    (( found )) && dangling_ere+="${dangling_ere:+|}$(entry_ere "$entry")"
  done
  return 0
}
build_dangling() {
  git -C "$repo_root" ls-files > "$tmp/tracked" 2>/dev/null \
    || { echo "lint-private: the dangling check needs this checkout's git index" >&2; exit 2; }
  dangling_from "$tmp/tracked"
}

normpath() {
  local IFS=/ part out=()
  set -f
  # shellcheck disable=SC2086 # split on '/' on purpose
  set -- $1
  set +f
  for part in "$@"; do
    case $part in
      ''|.) ;;
      ..) (( ${#out[@]} )) || { printf '\n'; return 0; }; unset 'out[${#out[@]}-1]' ;;
      *) out+=("$part") ;;
    esac
  done
  printf '%s\n' "${out[*]-}"
}

dangling_hits() {
  local root=$1 path=$2 line rest target dir resolved matches
  if [[ -n $dangling_ere ]]; then
    matches=$(grep_lines -noIE -- "$dangling_ere" "$root/$path") || return 2
    if [[ -n $matches ]]; then
      sed -E "s|^([0-9]+):[^A-Za-z0-9_./-]?|$path:\\1: |" <<<"$matches" || return 2
    fi
  fi
  [[ $path == *.md ]] || return 0
  matches=$(grep_lines -noE '\]\([^)[:space:]]+' "$root/$path") || return 2
  [[ -n $matches ]] || return 0
  dir=$(dirname -- "$path") || return 2
  [[ $dir == . ]] && dir=""
  while IFS= read -r line; do
    rest=${line#*:}; line=${line%%:*}
    target=${rest#](}; target=${target%%#*}; target=${target#<}; target=${target%>}
    case $target in ''|/*|*://*|mailto:*) continue ;; esac
    resolved=$(normpath "${dir:+$dir/}$target")
    [[ -n $resolved ]] || continue
    if is_excluded "$resolved" || is_excluded "$resolved/"; then
      printf '%s:%s: link %s -> %s\n' "$path" "$line" "$target" "$resolved"
    fi
  done <<<"$matches"
}

handles_ere=""
load_handles() {
  local file=$1 h n=0 allowed=0 alt=""
  [[ -f $file ]] || { echo "lint-private: missing handles file: $file" >&2; exit 2; }
  while IFS= read -r h || [[ -n $h ]]; do
    h=${h%%#*}; h=$(printf '%s' "$h" | tr -d '[:space:]')
    [[ -n $h ]] || continue
    [[ $h =~ ^[A-Za-z0-9._-]+$ ]] || { echo "lint-private: not a handle in $file: $h" >&2; exit 2; }
    if handle_allow_reason "$h" >/dev/null; then
      allowed=$((allowed + 1)); continue
    fi
    alt+="${alt:+|}${h//./\\.}"
    n=$((n + 1))
  done < "$file"
  (( n )) || { echo "lint-private: handles file names no checkable handle: $file" >&2; exit 2; }
  handles_ere="(^|[^A-Za-z0-9_.-])($alt)([^A-Za-z0-9_-]|$)"
  echo "lint-private: handles: $n checked, $allowed allowlisted fixture name(s) skipped"
}

scan_private_names() {
  python3 -I - "$1" "$2" "$overlay_file" "$handles_ere" "${overlay_names[@]}" <<'PYOVERLAY'
import os
import re
from pathlib import Path
import sys

root, listing, overlay = map(Path, sys.argv[1:4])
names = [os.fsencode(term).lower() for term in sys.argv[5:]]
handles = os.fsencode(sys.argv[4])
try:
    handle_pattern = re.compile(handles) if handles else None
    allowed = {}
    allowance = overlay.with_suffix(".allow") if names and overlay.is_file() else None
    if allowance and (allowance.exists() or allowance.is_symlink()):
        for record in allowance.read_bytes().splitlines():
            scoped_path, word = record.split(b"\t")
            if not re.fullmatch(rb"[A-Za-z0-9_]+", word) or not any(term in word.lower() for term in names):
                raise ValueError("invalid exact-word allowance")
            pattern = rb"(?<![A-Za-z0-9_-])" + re.escape(word) + rb"(?![A-Za-z0-9_-])"
            allowed.setdefault(scoped_path, {})[word] = re.compile(pattern)
    found = False
    handle_hits = 0
    for raw in listing.read_bytes().split(b"\0"):
        if not raw:
            continue
        path = os.fsdecode(raw)
        if any(term in raw.lower() for term in names):
            print(f"lint-private: HIT: {path} (private overlay name in path)")
            found = True
        if raw.endswith(b"/"):
            continue
        file = root / path
        symlink = file.is_symlink()
        data = os.fsencode(os.readlink(file)) if symlink else file.read_bytes()
        lines = data.split(b"\n")
        if handle_pattern and not symlink and b"\0" not in data:
            locations = [number for number, line in enumerate(lines, 1) if handle_pattern.search(line)]
            if locations:
                handle_hits += 1
                print(f"lint-private: HANDLE: {path}")
                print("  lines: " + ", ".join(map(str, locations[:3])))
        if not symlink:
            for pattern in allowed.get(raw, {}).values():
                data = pattern.sub(b" ", data, count=1)
        for number, line in enumerate(data.split(b"\n"), 1):
            if any(term in line.lower() for term in names):
                print(f"lint-private: HIT: {path}:{number} (private overlay name)")
                found = True
    if handle_pattern:
        print(f"lint-private: handles: {handle_hits} file(s) name a live handle")
except (OSError, ValueError, re.error):
    print("lint-private: private name scanner or exact-word allowance failed", file=sys.stderr)
    sys.exit(2)
sys.exit(1 if found or handle_hits else 0)
PYOVERLAY
}

DANGLING=0; REPORT=0
scan() {
  local root=$1 mode=$2 list=$3
  local path reason scanned=0 skipped=0 violations=0 allowed=0 hits dhits
  local dangling=0 dangling_allowed=0 deny terms_only matches rc=0
  : > "$tmp/overlay.list" || exit 2
  deny=$(owner_ere) || exit 2
  terms_only=${PRIVATE_TERMS_ERE:-}
  while IFS= read -r -d '' path; do
    if is_excluded "$path"; then
      if [[ $mode == strict ]]; then
        printf 'lint-private: EXCLUDED PATH PRESENT: %s\n' "$path"
        violations=$((violations + 1))
      else
        skipped=$((skipped + 1))
      fi
      continue
    fi
    if [[ $path != */ ]]; then
      [[ -f $root/$path || -L $root/$path ]] || continue
      scanned=$((scanned + 1))
    fi
    printf '%s\0' "$path" >> "$tmp/overlay.list" || exit 2
    hits=""
    if scan_grep -qiE -- "$deny" <<<"$path"; then
      hits="  (path name)"
    fi
    if [[ -f $root/$path ]]; then
      if reason=$(owner_exempt_reason "$path"); then
        # Exempt from the generic patterns only; the private terms still apply.
        if [[ -n $terms_only ]] && scan_grep -qIiE -- "$terms_only" "$root/$path"; then
          matches=$(grep_lines -nIiE -- "$terms_only" "$root/$path") || exit 2
          hits+="${hits:+$'\n'}$matches"
        elif [[ -z $hits ]] && scan_grep -qIiE -- "$deny" "$root/$path"; then
          printf 'lint-private: allowed: %s — %s\n' "$path" "$reason"
          allowed=$((allowed + 1))
        fi
      elif scan_grep -qIiE -- "$deny" "$root/$path"; then
        matches=$(grep_lines -nIiE -- "$deny" "$root/$path") || exit 2
        hits+="${hits:+$'\n'}$matches"
      fi
    fi
    if [[ -n $hits ]]; then
      printf 'lint-private: HIT: %s\n' "$path"
      sed -n '1,3p' <<<"$hits" | cut -c1-160 || exit 2
      violations=$((violations + 1))
    fi

    if (( DANGLING )) && [[ -f $root/$path ]] && scan_grep -qI . "$root/$path"; then
      dhits=$(dangling_hits "$root" "$path") || exit 2
      if [[ -n $dhits ]]; then
        if dangling_allow_reason "$path" >/dev/null; then
          dangling_allowed=$((dangling_allowed + 1))
        else
          printf '%s\n' "$dhits" | sed 's/^/lint-private: DANGLING: /' || exit 2
          while IFS= read -r matches; do dangling=$((dangling + 1)); done <<<"$dhits"
        fi
      fi
    fi
  done < "$list"

  if [[ -n ${overlay_names[0]:-} || -n $handles_ere ]]; then
    scan_private_names "$root" "$tmp/overlay.list" || rc=$?
    (( rc <= 1 )) || exit 2
    violations=$((violations + rc))
  fi
  if (( scanned == 0 )); then
    echo "lint-private: FAIL — scanned 0 files; refusing to certify an empty scan" >&2
    return 1
  fi
  printf 'lint-private: scanned %d file(s), %d excluded by list, %d allowlisted, %d violation(s)\n' \
    "$scanned" "$skipped" "$allowed" "$violations"
  if (( DANGLING )); then
    printf 'lint-private: dangling: %d reference(s) into excluded paths, %d allowlisted file(s)%s\n' \
      "$dangling" "$dangling_allowed" "$(if (( REPORT )); then echo ' (REPORT ONLY: not failing)'; fi)"
    (( REPORT )) || violations=$((violations + dangling))
  fi
  (( violations == 0 ))
}

TRACKER_ROOTS=""
tracker_roots_init() {
  local file=${COLLOQUY_TRACKER_IDS:-$repo_root/.beads/issues.jsonl}
  if [[ -e $file || -n ${COLLOQUY_TRACKER_IDS:-} ]]; then
    TRACKER_ROOTS=$(python3 -I - "$file" <<'PYIDS'
import json
import re
import sys

roots = set()
try:
    with open(sys.argv[1], encoding="utf-8") as index:
        for line in index:
            if line.strip():
                issue = json.loads(line)
                key = re.fullmatch(r"colloquy-([a-z0-9]{3})(?:\.[0-9]+)*",
                                   issue["id"], re.IGNORECASE)
                if key:
                    roots.add(key[1].lower())
    if not roots:
        raise ValueError("no tracker IDs")
except (OSError, ValueError, TypeError, KeyError) as exc:
    print(f"lint-private: invalid tracker index ({type(exc).__name__})", file=sys.stderr)
    sys.exit(2)
print(" ".join(sorted(roots)))
PYIDS
    ) || exit 2
    echo "lint-private: loaded tracker index"
  else
    TRACKER_ROOTS=""
    echo "lint-private: SKIP tracker-roots: index absent; matches are candidates"
  fi
}

tracker_count() { # tracker_count FILE DISPLAY-PATH -> "full short eval bare" on stdout
  LC_ALL=C TRACKER_PATH="$2" awk -v roots="$TRACKER_ROOTS" '
    BEGIN {
      nr = split(roots, r, " ")
      for (j = 1; j <= nr; j++) root[r[j]] = 1
      count(ENVIRON["TRACKER_PATH"])
    }
    function idc(c) { return c ~ /[a-z0-9]/ }
    function tail(c) { return c ~ /[A-Za-z0-9_-]/ }
    function head(s, st) { return st > 1 && substr(s, st - 1, 1) ~ /[A-Za-z0-9_.-]/ }
    # end of the longest .N run from e that is followed by a boundary, or 0
    function dots(s, e, joined,   k, ends) {
      ends[0] = e; k = 0
      while (substr(s, e, 1) == "." && substr(s, e + 1, 1) ~ /[0-9]/) {
        e += 2; while (substr(s, e, 1) ~ /[0-9]/) e++
        ends[++k] = e
      }
      while (k >= 0 && (joined ? idc(substr(s, ends[k], 1)) : tail(substr(s, ends[k], 1)))) k--
      return k < 0 ? 0 : (k == 0 ? -ends[0] : ends[k])
    }
    function count(line,   s, i, p, st, e, t, tok, prev, nx) {
      s = tolower(line); i = 1
      while ((p = index(substr(s, i), "colloquy-")) > 0) {
        st = i + p - 1; i = st + 9
        if (!nr && head(s, st)) continue
        if (!(idc(substr(s, i, 1)) && idc(substr(s, i + 1, 1)) && idc(substr(s, i + 2, 1)))) continue
        # With the root list, only real roots: colloquy-ish is a word.
        if (nr && !(substr(s, i, 3) in root)) continue
        e = dots(s, i + 3)
        if (e != 0) { full++; i = (e < 0 ? -e : e) }
        else if (nr && substr(s, i + 3, 1) ~ /[-_]/) full++
      }
      i = 1
      while (match(substr(s, i), /[a-z0-9]+/)) {
        st = i + RSTART - 1
        i = st + RLENGTH
        if (RLENGTH != 3) continue
        tok = substr(s, st, 3)
        e = dots(s, i)
        if (e > 0 && !head(s, st) && tok ~ /[a-z]/) {
          short++; i = e; continue
        }
        if (!nr || !(tok in root)) continue
        e = dots(s, i, 1)
        if (st > 9 && substr(s, st - 9, 9) == "colloquy-") {
          if (e > 0) i = e
          continue
        }
        prev = st > 1 ? substr(s, st - 1, 1) : ""
        nx = substr(s, i, 2)
        if (e > 0 && (prev ~ /[-_]/ || substr(s, e, 1) ~ /[-_]/)) {
          short++; i = e
        } else if (prev ~ /[-_]/ || nx ~ /^[-_]/) {
          bare++
        } else if (!head(s, st) && tok ~ /[a-z]/ && (nx ~ /^[:),]/ || nx == " +")) {
          bare++
        }
      }
      # eval: review and evaluation codes
      t = line; ev += gsub(/(seval|surface-eval) [A-Z][A-Z]?[A-Z]?[0-9]+/, "", t)
      t = " " line; ev += gsub(/[^A-Za-z0-9_-]L[0-9][a-z]?-[0-9][0-9][0-9]/, "", t)
      t = line; ev += gsub(/MUST-FIX #[0-9]+/, "", t)
    }
    { count($0) }
    END { printf "%d %d %d %d\n", full, short, ev, bare }
  ' "$1"
}

tracker_report() {
  local root=$1 list=$2 path counts f s e b n refs=0 files=0 shipped=0 rows=""
  local tf=0 ts=0 te=0 tb=0 unit=file
  [[ ${SCAN_MODE:-} != tarball ]] || unit=member
  while IFS= read -r -d '' path; do
    is_excluded "$path" && continue
    [[ $path == */ || -f $root/$path ]] || continue
    shipped=$((shipped + 1))
    local content=/dev/null
    if [[ $path != */ ]] && scan_grep -qI . "$root/$path"; then content="$root/$path"; fi
    counts=$(tracker_count "$content" "$path") || exit 2
    read -r f s e b <<<"$counts" || exit 2
    for n in "$f" "$s" "$e" "$b"; do [[ $n =~ ^[0-9]+$ ]] || exit 2; done
    n=$((f + s + e + b))
    (( n )) || continue
    tf=$((tf + f)); ts=$((ts + s)); te=$((te + e)); tb=$((tb + b))
    refs=$((refs + n)); files=$((files + 1))
    rows+=$(printf '%6d  %s' "$n" "$path")$'\n'
  done < "$list"
  if [[ -n $rows ]]; then
    printf '%s' "$rows" | sort -k1,1nr -k2,2 | sed 's/^/lint-private: tracker-ids: /'
  fi
  printf 'lint-private: tracker-ids: %d ref(s) in %d of %d shipped %s(s): full %d, short %d, eval %d, bare %s\n' \
    "$refs" "$files" "$shipped" "$unit" "$tf" "$ts" "$te" "$(if [[ -n $TRACKER_ROOTS ]]; then echo "$tb"; else echo 'not counted'; fi)"
  if (( refs == 0 )); then
    [[ -n $TRACKER_ROOTS ]] && echo "lint-private: tracker-ids: CLEAN — no tracker ref in any shipped file"
    return 0
  fi
  if [[ -z $TRACKER_ROOTS ]]; then
    echo "lint-private: tracker-ids: shape-only candidates"
    return 0
  fi
  echo "lint-private: tracker-ids: FAIL — say what the code does instead of naming the ticket" >&2
  return 1
}

list_tree() { # list_tree ROOT > NUL-separated relative paths
  (cd "$1" && find . -name .git -prune -o \( -type f -o -type l \) -print0 | while IFS= read -r -d '' p; do printf '%s\0' "${p#./}"; done)
}

read_tarball() {
  python3 -I - "$1" "$2" <<'PYARCHIVE'
import os
from pathlib import Path
import shutil
import sys
import tarfile

source, destination = map(Path, sys.argv[1:])
vcs = {".git", ".hg", ".svn", ".bzr"}
try:
    with tarfile.open(source, "r:gz") as archive:
        directories = set()
        seen = set()
        paths = []
        top = None
        for member in archive:
            parts = member.name.split("/")
            if any(part in {"", ".", ".."} for part in parts):
                raise ValueError("unsafe member path")
            if any(part.casefold() in vcs for part in parts):
                raise ValueError("VCS metadata in archive")
            if parts[0].startswith(".") or (top is not None and parts[0] != top):
                raise ValueError("expected one visible top-level release directory")
            top = parts[0]
            key = member.name.casefold()
            if key in seen:
                raise ValueError("duplicate member path")
            seen.add(key)
            if (member.offset_data != member.offset + 512 or member.pax_headers or
                    member.linkname or member.uname or member.gname):
                raise ValueError("unexpected member metadata")
            if member.isdir() and member.size == 0:
                directories.add(member.name)
                paths.append(("/".join(parts[1:]) or top) + "/")
            elif member.type in (tarfile.REGTYPE, tarfile.AREGTYPE) and len(parts) > 1:
                path = "/".join(parts[1:])
                target = destination / path
                target.parent.mkdir(parents=True, exist_ok=True)
                with archive.extractfile(member) as src, target.open("xb") as dst:
                    shutil.copyfileobj(src, dst)
                paths.append(path)
            else:
                raise ValueError("unsupported archive member type")
        if not top or top not in directories:
            raise ValueError("missing top-level release directory entry")
        archive.fileobj.seek(archive.offset)
        padding = 0
        while True:
            block = archive.fileobj.read(65536)
            if not block:
                break
            if block.strip(b"\0"):
                raise ValueError("unexpected data after final tar member")
            padding += len(block)
        if padding < 1024 or padding % 512:
            raise ValueError("invalid tar end marker")
        sys.stdout.buffer.write(b"".join(os.fsencode(p) + b"\0" for p in paths))
except ValueError as exc:
    print(f"lint-private: invalid tar inventory: {exc}", file=sys.stderr)
    sys.exit(1)
except (OSError, EOFError, tarfile.TarError):
    print("lint-private: could not read complete tar inventory", file=sys.stderr)
    sys.exit(2)
PYARCHIVE
}

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-lint-private.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

mode=""; arg=""; handles_file=""; require_owner=0
while (( $# )); do
  case $1 in
    --worktree|--self-test) mode=$1; shift ;;
    --rev|--tree|--tarball) [[ $# -ge 2 ]] || usage; mode=$1; arg=$2; shift 2 ;;
    --exclude) [[ $# -ge 2 ]] || usage; exclude_file=$2; shift 2 ;;
    --handles) [[ $# -ge 2 ]] || usage; handles_file=$2; shift 2 ;;
    --report) REPORT=1; shift ;;
    --require-owner) require_owner=1; shift ;;
    -h|--help) usage ;;
    *) usage ;;
  esac
done
if [[ -z $mode && -n $handles_file ]]; then mode=--worktree; fi
[[ -n $mode ]] || usage
need grep find sed tr cut mktemp dirname python3 awk sort
load_excludes
if [[ $mode != --self-test ]]; then
  private_terms_init "$repo_root" lint-private || exit 2
  tracker_roots_init
  if (( require_owner )) && [[ -z $overlay_file || -z $PRIVATE_TERMS_ERE || -z $TRACKER_ROOTS ]]; then
    echo "lint-private: FAIL — maintainer scan requires the private overlay, owner patterns, and tracker index" >&2
    exit 1
  fi
  if [[ -n $handles_file ]]; then load_handles "$handles_file"; fi
  case $mode in --worktree|--rev|--tree) need git; DANGLING=1; build_dangling ;; esac
fi

case $mode in
  --worktree)
    need git
    git -C "$repo_root" ls-files -z > "$tmp/list" || exit 2
    echo "lint-private: --worktree $repo_root (exclude list: ${exclude_file#"$repo_root"/})"
    st=0; scan "$repo_root" filter "$tmp/list" || st=$?
    tracker_report "$repo_root" "$tmp/list" || { err=$?; (( err < 2 )) || exit 2; (( st != 0 )) || st=$err; }
    (( st == 0 )) || { echo "lint-private: FAIL" >&2; exit "$st"; }
    ;;
  --rev)
    need git tar
    mkdir "$tmp/rev"
    git -C "$repo_root" archive --format=tar "$arg" | tar -x -C "$tmp/rev" \
      || { echo "lint-private: cannot archive $arg" >&2; exit 2; }
    list_tree "$tmp/rev" > "$tmp/list" || exit 2
    echo "lint-private: --rev $arg (exclude list: ${exclude_file#"$repo_root"/})"
    st=0; scan "$tmp/rev" filter "$tmp/list" || st=$?
    tracker_report "$tmp/rev" "$tmp/list" || { err=$?; (( err < 2 )) || exit 2; (( st != 0 )) || st=$err; }
    (( st == 0 )) || { echo "lint-private: FAIL" >&2; exit "$st"; }
    ;;
  --tree)
    [[ -d $arg ]] || { echo "lint-private: not a directory: $arg" >&2; exit 2; }
    list_tree "$arg" > "$tmp/list" || exit 2
    echo "lint-private: --tree $arg"
    st=0; scan "$arg" strict "$tmp/list" || st=$?
    tracker_report "$arg" "$tmp/list" || { err=$?; (( err < 2 )) || exit 2; (( st != 0 )) || st=$err; }
    (( st == 0 )) || { echo "lint-private: FAIL" >&2; exit "$st"; }
    ;;
  --tarball)
    [[ -f $arg ]] || { echo "lint-private: missing tarball: $arg" >&2; exit 2; }
    mkdir "$tmp/tb"
    read_tarball "$arg" "$tmp/tb" > "$tmp/list" || exit $?
    echo "lint-private: --tarball $arg"
    st=0; SCAN_MODE=tarball scan "$tmp/tb" strict "$tmp/list" || st=$?
    SCAN_MODE=tarball tracker_report "$tmp/tb" "$tmp/list" || { err=$?; (( err < 2 )) || exit 2; (( st != 0 )) || st=$err; }
    (( st == 0 )) || { echo "lint-private: FAIL" >&2; exit "$st"; }
    ;;
  --self-test)
    overlay_names=()
    term="planted-term-q7z"
    printf '# self-test\n%s\n' "$term" > "$tmp/terms.txt"
    COLLOQUY_PRIVATE_TERMS="$tmp/terms.txt" private_terms_init "$tmp" >/dev/null || exit 2
    excludes=(".beads/" "docs/internal/" "docs/*-review.md" "packaging/private-terms.txt" "dist/")
    printf '%s\n' .beads/issues.jsonl docs/internal/memo.md docs/panel-review.md \
      packaging/private-terms.txt > "$tmp/tracked.st"
    dangling_from "$tmp/tracked.st"
    printf 'live-handle-z9\nalice\n' > "$tmp/handles.txt"
    load_handles "$tmp/handles.txt" >/dev/null
    bad="$tmp/bad"; good="$tmp/good"
    mkdir -p "$bad/docs" "$bad/.beads" "$good/docs" "$good/scripts"
    printf 'see %s for the notes\n' "Planted-Term-Q7Z" > "$bad/docs/term.md"
    printf 'see /%s/%s/Projects\n' "home" "someone" > "$bad/docs/home.md"
    printf 'x\n' > "$bad/.beads/issues.jsonl"
    printf 'x\n' > "$bad/docs/$term-notes.md"
    printf 'read docs/panel-review.md first\n' > "$bad/docs/literal.txt"
    printf 'Read [the memo](internal/memo.md) first.\n' > "$bad/docs/link.md"
    printf 'ask live-handle-z9 about it\n' > "$bad/docs/handle.md"
    printf 'terms: packaging/private-terms.txt (SKIP when absent)\nsee docs/internal/memo.md\n' \
      > "$bad/docs/guard.sh"
    printf 'clean, and alice is a fixture\n' > "$bad/README.md"
    printf 'clean; see [install](docs/install.md) and docs/interna for nothing\n' > "$good/README.md"
    printf 'install notes\n' > "$good/docs/install.md"
    printf 'out| db at FIXTURE/%s/messages.db\n' "home" > "$good/scripts/identity-goldens-direct.expected"
    list_tree "$bad" > "$tmp/bad.list"
    list_tree "$good" > "$tmp/good.list"
    pass=1
    DANGLING=1
    st=0; scan "$bad" strict "$tmp/bad.list" > "$tmp/bad.out" 2>&1 || st=$?
    [[ $st == 1 ]] || { echo "self-test: known-bad tree exited $st, want 1" >&2; pass=0; }
    for want in 'HIT: docs/term.md' 'HIT: docs/home.md' "HIT: docs/$term-notes.md" \
        'EXCLUDED PATH PRESENT: .beads/issues.jsonl' \
        'DANGLING: docs/literal.txt:1: docs/panel-review.md' \
        'DANGLING: docs/link.md:1: link internal/memo.md -> docs/internal/memo.md' \
        'HANDLE: docs/handle.md' 'DANGLING: docs/guard.sh:2: docs/internal/'; do
      grep -qF -- "$want" "$tmp/bad.out" || { echo "self-test: missing '$want'" >&2; pass=0; }
    done
    if grep -qF 'DANGLING: docs/guard.sh:1:' "$tmp/bad.out"; then
      echo "self-test: a reference to the expected-absent terms file was flagged" >&2; pass=0
    fi
    if grep -qF 'HANDLE: README.md' "$tmp/bad.out"; then
      echo "self-test: an allowlisted fixture handle was flagged" >&2; pass=0
    fi
    if ! scan "$good" strict "$tmp/good.list" > "$tmp/good.out" 2>&1; then
      echo "self-test: clean tree with an exempt fixture failed" >&2; cat "$tmp/good.out" >&2; pass=0
    fi
    grep -qF 'allowed: scripts/identity-goldens-direct.expected' "$tmp/good.out" \
      || { echo "self-test: exempt fixture not reported as allowed" >&2; pass=0; }
    mkdir "$tmp/inventory"
    python3 -I - "$tmp" <<'PYCONTROLS'
from io import BytesIO
from pathlib import Path
import sys
import tarfile

root = Path(sys.argv[1])
controls = {
    "clean": [("release/.hidden", tarfile.REGTYPE)],
    "hidden": [(".hidden", tarfile.REGTYPE)],
    "unsupported": [("release/link", tarfile.SYMTYPE)],
}
controls.update({vcs[1:]: [(f"release/nested/{vcs}/marker", tarfile.REGTYPE)]
                 for vcs in (".git", ".hg", ".svn", ".bzr")})
for name, members in controls.items():
    with tarfile.open(root / (name + ".tar.gz"), "w:gz") as archive:
        directory = tarfile.TarInfo("release/")
        directory.type = tarfile.DIRTYPE
        archive.addfile(directory)
        for path, kind in members:
            member = tarfile.TarInfo(path)
            member.type = kind
            if kind == tarfile.REGTYPE:
                member.size = 1
            archive.addfile(member, BytesIO(b"x"))
PYCONTROLS
    if ! read_tarball "$tmp/clean.tar.gz" "$tmp/inventory" > "$tmp/archive.list" ||
        ! tr '\0' '\n' < "$tmp/archive.list" | grep -qx '\.hidden'; then
      echo "self-test: a hidden file inside the release root was missed" >&2; pass=0
    fi
    for control in hidden git hg svn bzr unsupported; do
      mkdir "$tmp/inventory-$control"
      st=0
      read_tarball "$tmp/$control.tar.gz" "$tmp/inventory-$control" >/dev/null 2>&1 || st=$?
      [[ $st == 1 ]] || { echo "self-test: archive inventory did not reject $control" >&2; pass=0; }
    done
    # Tarball payload: dist/claude-plugin/ is shipped by the manifest, so a
    # tarball scan accepts it; the same tree scanned as an export does not,
    # a sibling dist/ artifact is still flagged, and payload content is still
    # scanned for private terms.
    tp="$tmp/tp"; mkdir -p "$tp/dist/claude-plugin"
    printf 'clean\n' > "$tp/README.md"
    printf '{"name":"colloquy"}\n' > "$tp/dist/claude-plugin/plugin.json"
    { printf '%s\0' 'dist/' 'dist/claude-plugin/'; list_tree "$tp"; } > "$tmp/tp.list"
    if ! SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1; then
      echo "self-test: tarball payload dist/claude-plugin/ was flagged" >&2; cat "$tmp/tp.out" >&2; pass=0
    fi
    if DANGLING=0 scan "$tp" strict "$tmp/tp.list" > /dev/null 2>&1; then
      echo "self-test: dist/claude-plugin/ passed an export-tree scan" >&2; pass=0
    fi
    printf 'x\n' > "$tp/dist/colloquy-9.9.9.tar.gz"; list_tree "$tp" > "$tmp/tp.list"
    if SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1 \
        || ! grep -qF 'EXCLUDED PATH PRESENT: dist/colloquy-9.9.9.tar.gz' "$tmp/tp.out"; then
      echo "self-test: a non-payload dist/ file passed a tarball scan" >&2; pass=0
    fi
    rm -f "$tp/dist/colloquy-9.9.9.tar.gz"
    save_overlay=$overlay_file
    overlay_file="$tmp/control.exclude"
    : > "$overlay_file"
    overlay_names=(overlay-marker-q7z)
    printf 'prefixOVERLAY-MARKER-Q7Zsuffix\n' > "$tp/dist/claude-plugin/bytes.txt"
    printf 'clean\n' > "$tp/prefixOVERLAY-MARKER-Q7Zsuffix.txt"
    list_tree "$tp" > "$tmp/tp.list"
    st=0
    SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1 || st=$?
    if [[ $st != 1 ]] ||
       ! grep -qF 'dist/claude-plugin/bytes.txt:1 (private overlay name)' "$tmp/tp.out" ||
       ! grep -qF 'prefixOVERLAY-MARKER-Q7Zsuffix.txt (private overlay name in path)' "$tmp/tp.out"; then
      echo "self-test: literal overlay control failed" >&2; pass=0
    fi
    rm -f "$tp/dist/claude-plugin/bytes.txt" "$tp/prefixOVERLAY-MARKER-Q7Zsuffix.txt"
    printf 'README.md\twordoverlay-marker-q7z\n' > "$tmp/control.allow"
    printf 'wordoverlay-marker-q7z\n' > "$tp/README.md"
    list_tree "$tp" > "$tmp/tp.list"
    if (SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list") > "$tmp/tp.out" 2>&1; then
      echo "self-test: malformed exact-word allowance passed" >&2; pass=0
    fi
    overlay_names=(markerq7z)
    printf 'README.md\twordmarkerq7z\n' > "$tmp/control.allow"
    printf 'wordmarkerq7z\n' > "$tp/README.md"
    SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1 \
      || { echo "self-test: exact-word allowance refused" >&2; pass=0; }
    printf '%s\n' wordmarkerq7zsuffix WORDMARKERQ7Z wordmarkerq7z-suffix \
      prefix-wordmarkerq7z wordmarkerq7z >> "$tp/README.md"
    printf 'wordmarkerq7z\n' > "$tp/dist/claude-plugin/plugin.json"
    st=0
    SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1 || st=$?
    [[ $st == 1 ]] || { echo "self-test: exact-word allowance controls passed" >&2; pass=0; }
    for location in README.md:{2..6} dist/claude-plugin/plugin.json:1; do
      grep -qF "$location (private overlay name)" "$tmp/tp.out" ||
        { echo "self-test: exact-word allowance leaked at $location" >&2; pass=0; }
    done
    printf 'clean\n' > "$tp/README.md"
    printf '{"name":"colloquy"}\n' > "$tp/dist/claude-plugin/plugin.json"
    overlay_file=$save_overlay
    overlay_names=()
    st=0; (scan_grep -qF x "$tmp/missing-scan-input") > /dev/null 2>&1 || st=$?
    [[ $st == 2 ]] || { echo "self-test: scanner failure did not exit 2" >&2; pass=0; }
    printf 'see %s\n' "$term" > "$tp/dist/claude-plugin/leak.md"; list_tree "$tp" > "$tmp/tp.list"
    if SCAN_MODE=tarball DANGLING=0 scan "$tp" strict "$tmp/tp.list" > "$tmp/tp.out" 2>&1 \
        || ! grep -qF 'HIT: dist/claude-plugin/leak.md' "$tmp/tp.out"; then
      echo "self-test: a private term in the tarball payload passed" >&2; pass=0
    fi
    printf 'and %s too\n' "$term" >> "$good/scripts/identity-goldens-direct.expected"
    if scan "$good" strict "$tmp/good.list" > /dev/null 2>&1; then
      echo "self-test: a private term in an exempt fixture passed" >&2; pass=0
    fi
    mkdir -p "$tmp/rep/docs"
    cp "$bad/docs/link.md" "$tmp/rep/docs/link.md"; list_tree "$tmp/rep" > "$tmp/rep.list"
    REPORT=1
    if ! scan "$tmp/rep" strict "$tmp/rep.list" > "$tmp/rep.out" 2>&1; then
      echo "self-test: --report failed on a dangling reference" >&2; cat "$tmp/rep.out" >&2; pass=0
    fi
    grep -qF 'DANGLING: docs/link.md' "$tmp/rep.out" || { echo "self-test: --report hid the reference" >&2; pass=0; }
    REPORT=0
    if scan "$tmp/rep" strict "$tmp/rep.list" > /dev/null 2>&1; then
      echo "self-test: a dangling reference passed without --report" >&2; pass=0
    fi
    # Absent terms file: SKIP is printed and the term is NOT caught (so the
    # SKIP is honest, not a pass in disguise); the generic path still is.
    COLLOQUY_PRIVATE_TERMS="$tmp/no-such-terms.txt" private_terms_init "$tmp" lint-private > "$tmp/skip.out"
    grep -qF "lint-private: SKIP private-terms: $tmp/no-such-terms.txt absent" "$tmp/skip.out" \
      || { echo "self-test: an absent terms file did not print SKIP" >&2; pass=0; }
    handles_ere=""; DANGLING=0
    scan "$bad" filter "$tmp/bad.list" > "$tmp/absent.out" 2>&1 || true
    grep -qF 'HIT: docs/home.md' "$tmp/absent.out" || { echo "self-test: generic pattern lost without terms" >&2; pass=0; }
    if grep -qF 'HIT: docs/term.md' "$tmp/absent.out"; then
      echo "self-test: a term was caught with no terms file loaded" >&2; pass=0
    fi
    empty="$tmp/empty"; mkdir "$empty"; list_tree "$empty" > "$tmp/empty.list"
    if scan "$empty" strict "$tmp/empty.list" > /dev/null 2>&1; then
      echo "self-test: an empty scan passed" >&2; pass=0
    fi
    tr="$tmp/tr"; mkdir -p "$tr/docs" "$tmp/trc"
    {
      printf 'see colloquy-zz1.11, colloquy-zz2 colloquy-zz3.\n'
      printf 'not ids: colloquy-agy-probe .colloquy-bak colloquy-zz2d colloquy-ab\n'
      printf 'colloquy-zz4.2.3x and colloquy-zz4.4 and prefix-COLLOQUY-ZZ4-smoke\n'
      printf 'short: %s.12, (%s.8) and %s.1.2; not: v0.16 1.2.3 x.1 zz2d.1 -%s.1\n' zz5 zz6 zz2 zz2
      printf 'eval: seval %s, surface-eval %s, review panel %s-%s, MUST-FIX #%s; not: L6-07 xL6-007\n' P9 B3 L6 007 3
      printf 'bare: zz7: a phantom (zz8) and zz7, x; not: zz7x zz83 302: zz2\n'
    } > "$tr/docs/ids.md"
    list_tree "$tr" > "$tmp/tr.list"
    TRACKER_ROOTS="zz7 zz8 zz1 zz2 zz3 zz4 302"
    if tracker_report "$tr" "$tmp/tr.list" > "$tmp/tr.out" 2>&1 \
        || ! grep -qF 'tracker-ids:     17  docs/ids.md' "$tmp/tr.out" \
        || ! grep -qF 'tracker-ids: 17 ref(s) in 1 of 1 shipped file(s): full 6, short 4, eval 4, bare 3' "$tmp/tr.out"; then
      echo "self-test: tracker-ref report miscounted" >&2; cat "$tmp/tr.out" >&2; pass=0
    fi
    TRACKER_ROOTS=""
    if ! tracker_report "$tr" "$tmp/tr.list" > "$tmp/tr.out" 2>&1 \
        || ! grep -qF ': full 5, short 3, eval 4, bare not counted' "$tmp/tr.out" \
        || ! grep -qF 'shape-only candidates' "$tmp/tr.out"; then
      echo "self-test: tracker-ref report without roots miscounted" >&2; cat "$tmp/tr.out" >&2; pass=0
    fi
    printf 'clean: v0.16 and 1.2.3 and Colloquy and a colloquy-agy-probe hook\n' > "$tmp/trc/clean.md"
    list_tree "$tmp/trc" > "$tmp/trc.list"
    TRACKER_ROOTS="zz7 zz8"
    st=$(tracker_count /dev/null "dist/prefix-colloquy-zz7-suffix") || exit 2
    [[ $st == '1 0 0 0' ]] || { echo "self-test: tracker ID in a compound path missed" >&2; pass=0; }
    st=$(tracker_count /dev/null "fixtures/prefix_ZZ7_suffix") || exit 2
    [[ $st == '0 0 0 1' ]] || { echo "self-test: known root in a compound path missed" >&2; pass=0; }
    printf 'version-plus-%s.9-plus-%s.2.1\n' zz7 zz8 > "$tmp/labels"
    st=$(tracker_count "$tmp/labels" "labels") || exit 2
    [[ $st == '0 2 0 0' ]] || { echo "self-test: child IDs in provenance labels missed" >&2; pass=0; }
    if ! tracker_report "$tmp/trc" "$tmp/trc.list" > "$tmp/trc.out" 2>&1 \
        || ! grep -qF 'tracker-ids: CLEAN' "$tmp/trc.out"; then
      echo "self-test: a clean tree was not reported CLEAN" >&2; cat "$tmp/trc.out" >&2; pass=0
    fi
    TRACKER_ROOTS=""
    mkdir -p "$tmp/gt/.git" "$tmp/gt/docs"
    printf 'ref: colloquy-zz1.11\n' > "$tmp/gt/.git/HEAD"
    printf 'clean\n' > "$tmp/gt/docs/a.md"
    list_tree "$tmp/gt" > "$tmp/gt.list"
    if tr '\0' '\n' < "$tmp/gt.list" | grep -q '^\.git/' \
        || ! tr '\0' '\n' < "$tmp/gt.list" | grep -qx 'docs/a.md'; then
      echo "self-test: --tree listed .git/ (or dropped a real file)" >&2; pass=0
    fi
    if (( pass )); then
      echo "lint-private: self-test OK (known-bad caught: private term in content and in a path name, generic home path, excluded path, literal and linked dangling reference (a guard naming the expected-absent terms file accepted, its other excluded reference still flagged), live handle; exempt fixture allowed but not for a term; --report prints without failing; absent terms file SKIPs; empty scan refused; archive inventory validated; tracker refs counted in all four forms and failing, lookalikes not, CLEAN passes; --tree skips .git/)"
    else
      cat "$tmp/bad.out" >&2
      echo "lint-private: self-test FAIL" >&2
      exit 1
    fi
    exit 0
    ;;
esac
echo "lint-private: OK"
