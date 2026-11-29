#!/usr/bin/env bash
set -euo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)

if ! command -v shellcheck >/dev/null 2>&1; then
  echo "lint-shellcheck: SKIP — shellcheck not installed (brew install shellcheck)" >&2
  exit 0
fi

# Sourced shell libraries carry no shebang, so discovery cannot see them.
sourced=(
  scripts/lib-fixture-daemon.sh
  scripts/private-terms.sh
)

excluded_re='^('
#   An internal toolchain, excluded whole from the public export and the
#   release tarball. Paths below are spelled as regexes, never literally:
#   this file ships, and lint-private fails a shipped file that names an
#   export-excluded path.
excluded_re+='lib/event-emitter[.]sh|scripts/[^/]*-consult[.]sh|scripts/panel-[^/]*[.]sh|scripts/rotation[.]sh'
#   The issue tracker's git hooks: generated and rewritten by `bd`, not
#   colloquy code, so a bd upgrade must not be able to break this floor.
excluded_re+='|[.]beads/hooks/.*'
excluded_re+='|scripts/test-mod\.sh'
excluded_re+=')$'

# Tracked files plus untracked-but-not-ignored ones, so a script being
# written is linted before its first commit. Outside a git checkout (an
# unpacked tarball) fall back to walking the tree.
list_files() {
  if git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git -C "$repo_root" ls-files -z --cached --others --exclude-standard
  else
    (cd "$repo_root" && find . -type f -not -path './.git/*' -print0)
  fi
}

shebang_re='^#![[:space:]]*([^[:space:]]*/)?(env[[:space:]]+(-[^[:space:]]+[[:space:]]+)*)?(ba|da|k)?sh([[:space:]]|$)'

targets=()
excluded=()
while IFS= read -r -d '' rel; do
  rel="${rel#./}"
  f="$repo_root/$rel"
  [[ -f "$f" && ! -L "$f" ]] || continue
  IFS= read -r first <"$f" || [[ -n "${first:-}" ]] || continue
  [[ "$first" =~ $shebang_re ]] || continue
  if [[ "$rel" =~ $excluded_re ]]; then
    excluded+=("$rel")
    continue
  fi
  targets+=("$f")
done < <(list_files)
for rel in "${sourced[@]}"; do
  [[ -f "$repo_root/$rel" ]] && targets+=("$repo_root/$rel")
done

if [[ "${1:-}" == --list ]]; then
  printf 'lint %s\n' "${targets[@]#"$repo_root"/}"
  printf 'skip %s\n' ${excluded[@]+"${excluded[@]}"}
  exit 0
fi

if (( ${#targets[@]} == 0 )); then
  echo "lint-shellcheck: FAIL — discovered no shell files under $repo_root (discovery is broken, not clean)" >&2
  exit 1
fi

if ! shellcheck -S warning "${targets[@]}"; then
  echo "lint-shellcheck: FAILURES" >&2
  exit 1
fi

# --- undeclared-scanner guard --------------------------------
# ripgrep is NOT a colloquy dependency: it is absent from stock Ubuntu and
# from `colloquy doctor --preflight`. It was invoked at 20 sites across
# seven scripts here, and one of those - regression-hostile.sh's tmux
# shell-splice assertion - emitted `ok` when the scanner was missing,
# certifying a security sink closed without looking. The sites are now
# portable grep, so a future one added will not silently pass elsewhere.
# The literal above is split so this file does not match its own assertion.
scanner_pat='(^|[^A-Za-z0-9_.-])''r''g[[:space:]]'
scanner_hits=$(grep -nE "$scanner_pat" "${targets[@]}" 2>/dev/null | grep -vE ':[[:space:]]*#' || true)
if [[ -n $scanner_hits ]]; then
  printf '%s\n' "$scanner_hits" >&2
  echo "lint-shellcheck: FAIL — undeclared scanner invoked in a shipped script" >&2
  echo "  Use portable grep. A missing scanner must never" >&2
  echo "  be able to produce a passing assertion." >&2
  exit 1
fi

echo "lint-shellcheck: OK (${#targets[@]} files, ${#excluded[@]} excluded by reason, -S warning, 0 findings, no undeclared scanner)"
