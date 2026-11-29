#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
cli="$repo_root/bin/colloquy"
fixture="$repo_root/scripts/with-fixture.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-tail-reap.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

cat >"$tmp/inner.sh" <<'SH'
#!/usr/bin/env bash
cli=$1
export COLLOQUY_HANDLE=tail-reap-probe
"$cli" say '#tail-reap' hello >/dev/null 2>&1
"$cli" tail '#tail-reap' -n 1 >/dev/null 2>&1 </dev/null & p=$!
sleep 1.5
kill "$p" 2>/dev/null; sleep 1
# Pollers for THIS fixture only: match its root in the process environment.
mine() {
  pgrep -f 'colloquy.cli tail --room #tail-reap' | while read -r q; do
    ps eww -o command= -p "$q" 2>/dev/null | grep -qF "$COLLOQUY_FIXTURE_ROOT" && echo "$q"
  done
}
n=$(mine | wc -l | tr -d ' ')
for q in $(mine); do kill "$q" 2>/dev/null; done
echo "$n"
SH
chmod +x "$tmp/inner.sh"

fails=0
for mode in direct http; do
  flag=(); [[ $mode == http ]] && flag=(--daemon)
  n=$(env -u COLLOQUY_HTTP -u COLLOQUY_DB -u COLLOQUY_HOME -u COLLOQUY_HANDLE \
        "$fixture" "${flag[@]}" -- "$tmp/inner.sh" "$cli" 2>/dev/null | tail -1)
  if [[ "$n" == 0 ]]; then
    echo "  ok   $mode: kill \$! stops the tail poller (0 survivors)"
  else
    echo "  FAIL $mode: ${n:-?} tail poller(s) survived kill \$!"; fails=$((fails + 1))
  fi
done
(( fails == 0 )) && echo "probe-tail-reap: OK" || { echo "probe-tail-reap: FAIL"; exit 1; }
