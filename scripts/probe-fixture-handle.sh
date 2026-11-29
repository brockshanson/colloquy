#!/usr/bin/env bash
set -u

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-fixture-handle
fixture="${1:-$repo_root/scripts/with-fixture.sh}"
cli="$repo_root/bin/colloquy"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-probe-fixture-handle.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# with-fixture resolves bin/colloquyd relative to itself; a known-bad copy
# from git show needs to sit in a scripts/ dir next to the real bin/.
if [[ "$(cd "$(dirname "$fixture")/.." && pwd)" != "$repo_root" ]]; then
  mkdir -p "$tmp/tree/scripts"
  ln -s "$repo_root/bin" "$tmp/tree/bin"
  ln -s "$repo_root/lib" "$tmp/tree/lib"
  cp "$fixture" "$tmp/tree/scripts/with-fixture.sh"
  fixture="$tmp/tree/scripts/with-fixture.sh"
fi

sentinel="real-name-fixture-isolation-$$"
fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fail=1; }

run() { # <mode-flags...> -- <command...>
  env -u COLLOQUY_HTTP -u COLLOQUY_DB -u COLLOQUY_HOME -u TMUX -u TMUX_PANE \
    COLLOQUY_HANDLE="$sentinel" COLLOQUY_SESSION="sess-$sentinel" \
    bash "$fixture" "$@" 2>/dev/null
}

for mode in direct daemon; do
  flags=()
  [[ "$mode" == daemon ]] && flags=(--daemon)

  got=$(run ${flags[@]+"${flags[@]}"} -- "$cli" whoami)
  if [[ "$got" == *"$sentinel"* ]]; then
    bad "$mode: caller's COLLOQUY_HANDLE reached the fixture (whoami=$got)"
  elif [[ -z "$got" ]]; then
    bad "$mode: whoami printed nothing (fixture did not run?)"
  else
    ok "$mode: caller's COLLOQUY_HANDLE withheld (whoami=$got)"
  fi

  got=$(run ${flags[@]+"${flags[@]}"} -- bash -c 'printf "%s" "${COLLOQUY_SESSION-<unset>}"')
  [[ "$got" == "<unset>" ]] \
    && ok "$mode: caller's COLLOQUY_SESSION withheld" \
    || bad "$mode: caller's COLLOQUY_SESSION reached the fixture ($got)"

  got=$(run ${flags[@]+"${flags[@]}"} -- env COLLOQUY_HANDLE=fixture-probe "$cli" whoami)
  [[ "$got" == "fixture-probe" ]] \
    && ok "$mode: an inner env COLLOQUY_HANDLE still names the fixture identity" \
    || bad "$mode: inner env COLLOQUY_HANDLE did not take effect (whoami=$got)"

  got=$(run ${flags[@]+"${flags[@]}"} --keep-handle -- "$cli" whoami)
  [[ "$got" == "$sentinel" ]] \
    && ok "$mode: --keep-handle passes the caller's handle through on request" \
    || bad "$mode: --keep-handle did not pass the caller's handle (whoami=$got)"
done

if (( fail )); then
  echo 'probe-fixture-handle: FAIL'
  exit 1
fi
echo 'probe-fixture-handle: OK'
