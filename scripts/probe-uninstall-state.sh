#!/usr/bin/env bash
# probe-uninstall-state.sh — `make uninstall` must never delete state.
#
# THE DEFECT THIS HOLDS SHUT
#   With the default PREFIX ($HOME/.local), $PREFIX/share/colloquy/ IS the
#   default state directory ($HOME/.local/share/colloquy, the CLI's and
#   colloquyd's database rule with no overrides), so an uninstall that
#   `rm -rf`d share/colloquy would delete the user's message database while
#   saying "state and config untouched". Install puts the agent assets in
#   $PREFIX/share/colloquy-agent-assets/ and never creates share/colloquy.
#
# WHAT IT DOES
#   Builds a throwaway HOME under $TMPDIR and runs, with XDG_DATA_HOME,
#   XDG_CONFIG_HOME, COLLOQUY_DB, COLLOQUY_HOME, COLLOQUY_HTTP, PREFIX and
#   DESTDIR all removed from the environment of every command:
#     case A (state present): the source CLI writes its database by the
#       DEFAULT rule (no override of any kind), -wal/-shm and a config file
#       are made to exist, everything is hashed, then
#       `make install PREFIX=$H/.local && make uninstall PREFIX=$H/.local`.
#       Asserts: assets installed at share/colloquy-agent-assets and NOT
#       under share/colloquy, db/-wal/-shm/config byte-identical, assets
#       gone, share/colloquy kept, and the uninstall output names the kept
#       state rather than claiming anything unchecked.
#     case B (no state): same install/uninstall on a fresh HOME. Asserts
#       install never creates share/colloquy, nothing is left under the
#       prefix, and the output prints no state line at all.
#
# SAFETY
#   Refuses to run as root, refuses unless the throwaway HOME is a fresh
#   directory under $TMPDIR that is neither the real home (from the password
#   database) nor the ambient $HOME. These are checked BEFORE any `make`.
#
# USAGE
#   scripts/probe-uninstall-state.sh [--src DIR] [--keep]
#     --src   tree holding the Makefile to test (default: this checkout).
#             verify-install.sh passes the extracted release artifact.
#   Exit 0 all checks pass, 1 any check failed, 2 refusal/usage.

set -uo pipefail

SRC=""
KEEP=0
while (( $# > 0 )); do
  case "$1" in
    --src)  [[ $# -ge 2 ]] || { echo "usage: $0 [--src DIR] [--keep]" >&2; exit 2; }
            SRC=$2; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -h|--help) awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"; exit 0 ;;
    *) echo "usage: $0 [--src DIR] [--keep]" >&2; exit 2 ;;
  esac
done
[[ -n $SRC ]] || SRC="$(cd "$(dirname "$0")/.." && pwd)"
SRC=$(cd "$SRC" && pwd) || exit 2
[[ -f $SRC/Makefile && -x $SRC/bin/colloquy ]] \
  || { echo "probe-uninstall-state: $SRC has no Makefile + bin/colloquy" >&2; exit 2; }
for tool in make python3; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "probe-uninstall-state: missing required tool: $tool" >&2; exit 2; }
done

if [[ $(id -u) == 0 ]]; then
  echo "probe-uninstall-state: refusing to run as root" >&2; exit 2
fi
REAL_HOME=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
AMBIENT_HOME=${HOME:-}
TMPROOT=$(cd "${TMPDIR:-/tmp}" && pwd -P)
WORK=$(mktemp -d "$TMPROOT/colloquy-uninstall-probe.XXXXXX") || exit 2
WORK=$(cd "$WORK" && pwd -P)
cleanup() { if (( KEEP )); then echo "kept: $WORK" >&2; else rm -rf "$WORK"; fi; }
trap cleanup EXIT

assert_throwaway_home() {
  local h=$1 rh ah
  rh=$(cd "$REAL_HOME" 2>/dev/null && pwd -P || printf '%s' "$REAL_HOME")
  ah=$(cd "$AMBIENT_HOME" 2>/dev/null && pwd -P || printf '%s' "$AMBIENT_HOME")
  [[ $h == "$WORK"/* ]] || { echo "probe-uninstall-state: REFUSING: $h not under $WORK" >&2; exit 2; }
  [[ $h != "$rh" && $h != "$ah" ]] \
    || { echo "probe-uninstall-state: REFUSING: $h is the real home" >&2; exit 2; }
  [[ $rh != "$h"/* && $ah != "$h"/* ]] \
    || { echo "probe-uninstall-state: REFUSING: real home lies under $h" >&2; exit 2; }
}

in_home() {
  local h=$1; shift
  env -u XDG_DATA_HOME -u XDG_CONFIG_HOME -u COLLOQUY_DB -u COLLOQUY_HOME \
      -u COLLOQUY_HTTP -u COLLOQUY_HTTP_READS -u PREFIX -u DESTDIR \
      -u MAKEFLAGS -u MFLAGS HOME="$h" "$@"
}

checks=0; failures=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$1"; }
bad() { checks=$((checks + 1)); failures=$((failures + 1)); printf '  FAIL %s%s\n' "$1" "${2:+ — $2}" >&2; }

sha() {
  [[ -f $1 ]] || { echo ABSENT; return; }
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

install_uninstall() {
  local h=$1 log=$2 had_state=0
  [[ -e $h/.local/share/colloquy ]] && had_state=1
  if (cd "$SRC" && in_home "$h" make install PREFIX="$h/.local") >"$log.install" 2>&1; then
    ok "make install PREFIX=\$H/.local"
  else
    bad "make install PREFIX=\$H/.local" "see $log.install"; sed 's/^/       /' "$log.install" >&2
  fi
  if [[ -d $SRC/agent-assets ]]; then
    [[ -f $h/.local/share/colloquy-agent-assets/skills/colloquy/SKILL.md ]] \
      && ok "install placed agent-assets at share/colloquy-agent-assets" \
      || bad "install placed agent-assets at share/colloquy-agent-assets"
  fi
  [[ -e $h/.local/share/colloquy/agent-assets ]] \
    && bad "install wrote nothing under share/colloquy (the state dir)" "share/colloquy/agent-assets exists" \
    || ok "install wrote nothing under share/colloquy (the state dir)"
  if (( ! had_state )); then
    [[ -e $h/.local/share/colloquy ]] \
      && bad "install did not create share/colloquy" "it exists after install" \
      || ok "install did not create share/colloquy"
  fi
  if (cd "$SRC" && in_home "$h" make uninstall PREFIX="$h/.local") >"$log.uninstall" 2>&1; then
    ok "make uninstall PREFIX=\$H/.local"
  else
    bad "make uninstall PREFIX=\$H/.local" "see $log.uninstall"; sed 's/^/       /' "$log.uninstall" >&2
  fi
  sed 's/^/       | /' "$log.uninstall"
}

echo "== A. state present at the default location (\$HOME/.local/share/colloquy)"
HA="$WORK/home-a"; mkdir -p "$HA"; HA=$(cd "$HA" && pwd -P)
assert_throwaway_home "$HA"
STATE="$HA/.local/share/colloquy"
CONF="$HA/.config/colloquy"

in_home "$HA" env COLLOQUY_HANDLE=uninstall-probe \
  "$SRC/bin/colloquy" say '#uninstall-probe' 'state that must survive' >"$WORK/say.log" 2>&1
if [[ -f $STATE/messages.db ]]; then
  ok "default-rule CLI wrote its db at \$PREFIX/share/colloquy/messages.db"
else
  bad "default-rule CLI wrote its db at \$PREFIX/share/colloquy/messages.db" \
      "$(tr '\n' ' ' <"$WORK/say.log")"
  mkdir -p "$STATE"; printf 'planted-db\n' >"$STATE/messages.db"
fi
# SQLite removes -wal/-shm when the last connection closes cleanly; a live
# daemon keeps them. Make them exist so all three are held to byte identity.
for f in messages.db-wal messages.db-shm; do
  [[ -f $STATE/$f ]] || printf 'planted %s %s\n' "$f" "$RANDOM$RANDOM" >"$STATE/$f"
done
mkdir -p "$CONF"; printf 'probe config %s\n' "$RANDOM$RANDOM" >"$CONF/probe.conf"

declare -A BEFORE=()
for f in "$STATE/messages.db" "$STATE/messages.db-wal" "$STATE/messages.db-shm" "$CONF/probe.conf"; do
  BEFORE[$f]=$(sha "$f")
done

install_uninstall "$HA" "$WORK/a"

for f in "$STATE/messages.db" "$STATE/messages.db-wal" "$STATE/messages.db-shm" "$CONF/probe.conf"; do
  after=$(sha "$f")
  rel=${f#"$HA"/}
  if [[ $after == "${BEFORE[$f]}" ]]; then
    ok "byte-identical after uninstall: ~/$rel"
  else
    bad "byte-identical after uninstall: ~/$rel" "before ${BEFORE[$f]:0:16} after ${after:0:16}"
  fi
done
[[ -e $HA/.local/share/colloquy-agent-assets || -e $STATE/agent-assets ]] \
  && bad "agent-assets removed" "still present" || ok "agent-assets removed"
[[ -d $STATE ]] && ok "share/colloquy kept (not empty)" || bad "share/colloquy kept (not empty)" "directory gone"
if grep -qF "kept state: $STATE" "$WORK/a.uninstall"; then
  ok "uninstall output names the kept state directory"
else
  bad "uninstall output names the kept state directory"
fi
if grep -qi 'untouched' "$WORK/a.uninstall"; then
  bad "uninstall output makes no blanket 'untouched' claim"
else
  ok "uninstall output makes no blanket 'untouched' claim"
fi

echo "== B. no state: share/colloquy never appears, no state line"
HB="$WORK/home-b"; mkdir -p "$HB"; HB=$(cd "$HB" && pwd -P)
assert_throwaway_home "$HB"
install_uninstall "$HB" "$WORK/b"
if grep -q '^kept ' "$WORK/b.uninstall"; then
  bad "no state line printed when no state exists" "$(grep '^kept ' "$WORK/b.uninstall" | head -1)"
else
  ok "no state line printed when no state exists"
fi
# The prefix root itself ($H/.local) is created by install and was never
# uninstall's to remove; everything beneath it must be gone.
leftover=$(cd "$HB" && find . -mindepth 1 ! -path ./.local -print 2>/dev/null | sort | tr '\n' ' ')
[[ -z $leftover ]] && ok "nothing left under the prefix" || bad "nothing left under the prefix" "$leftover"


echo
if (( failures )); then
  echo "probe-uninstall-state: FAIL ($failures of $checks checks)" >&2
  exit 1
fi
echo "probe-uninstall-state: OK ($checks checks)"
