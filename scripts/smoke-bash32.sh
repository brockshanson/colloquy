#!/bin/sh
set -eu

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"

if [ -x /bin/bash ]; then
  old_bash=/bin/bash
else
  echo "smoke-bash32: no /bin/bash on this host; skipping" >&2
  exit 0
fi

"$old_bash" -c 'echo "${BASH_VERSINFO[0]}"' | grep -q '^3$' || {
  echo "smoke-bash32: /bin/bash is not bash 3.x here; still running (re-exec must be a no-op or clean)" >&2
}

# whoami is read-only and exercises startup + handle resolution end to end.
out=$(COLLOQUY_HANDLE=smoke-bash32 "$old_bash" "$cli" whoami 2>&1) || {
  echo "smoke-bash32: FAIL — bin/colloquy did not start under $old_bash:" >&2
  printf '%s\n' "$out" >&2
  exit 1
}
printf '%s\n' "$out" | grep -q 'smoke-bash32' || {
  echo "smoke-bash32: FAIL — unexpected whoami output: $out" >&2
  exit 1
}
echo "smoke-bash32: OK ($old_bash starts the CLI; whoami resolves)"
