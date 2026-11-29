#!/usr/bin/env bash
set -uo pipefail

for _t in jq python3 curl awk grep; do
  command -v "$_t" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_t" >&2; exit 2; }
done
if [[ "$(id -u)" == 0 ]]; then
  echo "${0##*/}: run as a non-root user (root can read through the permission cells)" >&2
  exit 2
fi

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-doctor-matrix
cli="${COLLOQUY_DOCTOR_CLI:-$repo_root/bin/colloquy}"
daemon="$repo_root/bin/colloquyd"
root=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-doctor-matrix.XXXXXX")
daemon_pid=''
listener_pid=''
false_cells=0
cells=0
extra_fail=0

cleanup() {
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null; wait "$daemon_pid" 2>/dev/null
  fi
  [[ -n "$listener_pid" ]] && kill "$listener_pid" 2>/dev/null
  chmod -R u+rwx "$root" 2>/dev/null
  if [[ "${COLLOQUY_MATRIX_KEEP:-0}" == 1 ]]; then
    printf 'probe-doctor-matrix: preserved fixture at %s\n' "$root" >&2
  else
    rm -rf "$root"
  fi
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

farm() { # <dir> <hidden name or ''>
  local dir="$1" hide="$2" d f b
  mkdir -p "$dir"
  local dirs=()
  IFS=: read -r -a dirs <<<"$PATH"
  dirs+=( /opt/homebrew/bin /usr/local/bin /usr/bin /bin /usr/sbin /sbin )
  for d in "${dirs[@]}"; do
    [[ -d "$d" ]] || continue
    for f in "$d"/*; do
      [[ -x "$f" && -f "$f" ]] || continue
      b="${f##*/}"
      [[ -n "$hide" && "$b" == "$hide" ]] && continue
      [[ "$hide" == python3 && "$b" == python3.* ]] && continue
      [[ -e "$dir/$b" || -L "$dir/$b" ]] && continue
      ln -s "$f" "$dir/$b" 2>/dev/null
    done
  done
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

base_env=(
  HOME="$root/home" XDG_DATA_HOME="$root/xdg-data" XDG_CONFIG_HOME="$root/config"
  NO_COLOR=1 COLLOQUY_DB= COLLOQUY_HTTP_READS= COLLOQUY_QUIET_ANON=
)
mkdir -p "$root/home" "$root/config"

port=$(free_port)
url="http://127.0.0.1:$port"
env "${base_env[@]}" COLLOQUY_HOME="$root/daemon-store" COLLOQUY_HTTP= \
  COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
  python3 "$daemon" >"$root/daemon.log" 2>&1 &
daemon_pid=$!
up=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  curl -fsS --max-time 1 "$url/health" >/dev/null 2>&1 && { up=1; break; }
  sleep 0.1
done
[[ "$up" == 1 ]] || { echo "${0##*/}: isolated daemon did not start: $(head -c 400 "$root/daemon.log")" >&2; exit 2; }

# --- fixture fence ------------
# In direct mode doctor courtesy-probes 127.0.0.1:7777 to detect a local
# daemon. Inside a with-fixture.sh fixture (COLLOQUY_FIXTURE_ROOT set) that
# probe would reach the LIVE daemon, so doctor must skip it and say
# "not probed: fixture". A logging curl stub stands in for the network and
# answers nothing (exit 7). Positive control first: without the fixture
# root the stub must see the 7777 probe, or a zero below proves nothing.
# This runs before any other cell, and a failure stops the matrix: every
# later cell runs inside the fixture root and relies on the fence.
fxdir="$root/cell-fixture-fence"; mkdir -p "$fxdir/stub"
cat >"$fxdir/stub/curl" <<EOF
#!/bin/sh
printf '%s\n' "\$*" >>"$fxdir/curl.log"
exit 7
EOF
chmod +x "$fxdir/stub/curl"
fx_env=( "${base_env[@]}" PATH="$fxdir/stub:$PATH" COLLOQUY_HOME="$fxdir/store"
         XDG_STATE_HOME="$fxdir/state" COLLOQUY_HTTP= COLLOQUY_HANDLE=probe-matrix )
: >"$fxdir/curl.log"
env "${fx_env[@]}" "$cli" doctor >"$fxdir/control.out" 2>&1
fx_control=$(grep -c ':7777' "$fxdir/curl.log")
: >"$fxdir/curl.log"
env "${fx_env[@]}" COLLOQUY_FIXTURE_ROOT="$root" COLLOQUY_FIXTURE_HTTP= "$cli" doctor >"$fxdir/doctor.out" 2>&1
fx_hits=$(grep -c ':7777' "$fxdir/curl.log")
if (( fx_control == 0 )); then
  echo "${0##*/}: fixture-fence control: the curl stub never saw doctor's 7777 probe; the fence cell proves nothing" >&2
  exit 2
elif (( fx_hits == 0 )) && grep -q 'not probed: fixture' "$fxdir/doctor.out"; then
  echo "TRUE   fixture-fence           control saw $fx_control 7777 probe(s); inside the fixture 0, 'not probed: fixture'"
else
  echo "FALSE  fixture-fence           inside the fixture doctor probed 7777 $fx_hits time(s): $(grep -m1 'http daemon' "$fxdir/doctor.out")"
  echo "${0##*/}: stopping: the cells below run inside the fixture root and rely on this fence" >&2
  exit 1
fi

cq() {
  local farmdir="$1" cdir="$2" http="$3" handle="$4"; shift 4
  local python=${COLLOQUY_PYTHON:-}
  [[ "${farmdir##*/}" != farm-python3 ]] || python=
  env "${base_env[@]}" PATH="$farmdir" COLLOQUY_PYTHON="$python" COLLOQUY_HOME="$cdir/store" \
    XDG_STATE_HOME="$cdir/state" COLLOQUY_HTTP="$http" COLLOQUY_HANDLE="$handle" \
    COLLOQUY_FIXTURE_ROOT="$root" COLLOQUY_FIXTURE_HTTP="$http" \
    "$cli" "$@"
}

verbs=( "say|say #probe-matrix matrix-cell" "peek|peek #probe-matrix" "digest|digest --cursor @CDIR@/digest.cursor"
        "who|who" "rooms|rooms" "mood|mood" "whoami|whoami --json"
        "cooler-recent|cooler --recent" )
declare -A base_rc=()

run_cell() {
  local label="$1" hide="$2" mode="$3" control="${4:-0}"
  local cdir="$root/cell-$label" farmdir="$root/farm-${hide:-none}" http=''
  mkdir -p "$cdir"
  [[ -d "$farmdir" ]] || farm "$farmdir" "$hide"
  case "$mode" in
    http)      http="$url" ;;
    dead)      http="http://127.0.0.1:$(free_port)" ;;
    malformed) http='http://127.0.0.1:notaport' ;;
  esac
  # Seed a direct store with the full toolset so "fresh store" never leaks
  # into a dependency cell (it has its own cell below).
  if [[ "$mode" == direct ]]; then
    cq "$root/farm-none" "$cdir" '' probe-matrix say '#seed' seed >/dev/null 2>&1
  fi

  local entry name args rc broken=() silent=() why=()
  for entry in "${verbs[@]}"; do
    name="${entry%%|*}"; args="${entry#*|}"; args="${args//@CDIR@/$cdir}"
    # shellcheck disable=SC2086 # args: fixed words; cdir is mktemp-made, space-free
    cq "$farmdir" "$cdir" "$http" probe-matrix $args >"$cdir/$name.out" 2>"$cdir/$name.err"
    rc=$?
    if (( control )); then base_rc[$name]=$rc; continue; fi
    if [[ "$rc" != "${base_rc[$name]}" ]]; then
      broken+=("$name")
      [[ -s "$cdir/$name.err" ]] || silent+=("$name(rc=$rc)")
    fi
  done

  cq "$farmdir" "$cdir" "$http" '' doctor >"$cdir/doctor.out" 2>"$cdir/doctor.err"
  local d_rc=$?
  cq "$farmdir" "$cdir" "$http" probe-matrix doctor --agent --json >"$cdir/agent.json" 2>"$cdir/agent.err"
  local a_rc=$?

  if (( control )); then
    (( d_rc == 0 && a_rc == 0 )) || why+=("control doctor rc=$d_rc agent rc=$a_rc on a healthy host")
    grep -q 'UNREACHABLE\|MISSING\|UNSUPPORTED' "$cdir/doctor.out" && why+=("control doctor reports a fault on a healthy host")
  else
    local core_broken=0; (( ${#broken[@]} )) && core_broken=1
    if (( core_broken )) && (( d_rc == 0 )); then why+=("exit: doctor rc 0 but broken: ${broken[*]}"); fi
    if (( ! core_broken )) && (( d_rc != 0 )); then why+=("exit: doctor rc $d_rc but every core verb works"); fi
    if (( core_broken )) && (( a_rc == 0 )); then why+=("exit: doctor --agent rc 0 but broken: ${broken[*]}"); fi
    if (( ! core_broken )) && (( a_rc != 0 )); then why+=("exit: doctor --agent rc $a_rc but every core verb works"); fi
    if [[ -n "$hide" ]]; then
      local dline; dline=$(grep "dep $hide:" "$cdir/doctor.out")
      if (( ! core_broken )) && grep -q 'MISSING\|UNSUPPORTED' <<<"$dline"; then
        why+=("needed: '$(sed 's/^ *//' <<<"$dline")' but every core verb works")
      fi
      if (( core_broken )) && ! grep -q 'MISSING\|UNSUPPORTED' <<<"$dline"; then
        why+=("needed: $hide line does not say MISSING though ${broken[*]} broke")
      fi
      grep -q '; every verb available' "$cdir/doctor.out" \
        && why+=("available: 'every verb available' printed while $hide is absent")
    fi
    if (( core_broken )) && grep -q 'agent-safe here\|; every verb available\|core verbs available' "$cdir/doctor.out"; then
      why+=("available: doctor lists verbs as available though ${broken[*]} broke")
    fi
    if [[ "$mode" == http ]] && grep -q 'UNREACHABLE' "$cdir/doctor.out"; then
      why+=("reach: UNREACHABLE but the daemon is up")
    fi
    if [[ "$mode" == dead ]] && ! grep -q 'UNREACHABLE' "$cdir/doctor.out"; then
      why+=("reach: dead endpoint not reported UNREACHABLE")
    fi
    # A URL the verbs refuse (wire.check_base) is named as unusable, not
    # probed and called unreachable, and exits 2 like them.
    if [[ "$mode" == malformed ]] && { ! grep -q 'not a usable daemon URL' "$cdir/doctor.out" || (( d_rc != 2 )); }; then
      why+=("reach: malformed COLLOQUY_HTTP not named unusable with exit 2 (rc=$d_rc)")
    fi
    (( ${#silent[@]} )) && why+=("silent: ${silent[*]} failed with no stderr")
    local tstat tsum
    tstat=$(jq -r '.data.checks[]|select(.name=="transport")|.status' "$cdir/agent.json" 2>/dev/null)
    tsum=$(jq -r '.data.checks[]|select(.name=="transport")|.summary' "$cdir/agent.json" 2>/dev/null)
    if [[ -z "$tstat" ]]; then
      why+=("agent: doctor --agent --json is not parseable")
    elif [[ "$mode" == direct || "$mode" == http ]] && [[ "$tstat" == FAIL ]]; then
      why+=("agent: transport FAIL ('$tsum') though the ${mode} store/daemon is healthy")
    fi
  fi
  grep -q 'posting as' "$cdir/doctor.err" && why+=("nag: anon-handle nag on doctor stderr")

  local verdict=TRUE
  (( ${#why[@]} )) && verdict=FALSE
  if (( control )); then
    printf '%-6s %-22s rc=%s agent_rc=%s (control)\n' "$verdict" "$label" "$d_rc" "$a_rc"
    [[ "$verdict" == TRUE ]] || { extra_fail=$((extra_fail + 1)); printf '         - %s\n' "${why[@]}"; }
    return 0
  fi
  cells=$((cells + 1))
  printf '%-6s %-22s rc=%s agent_rc=%s broken=[%s]\n' "$verdict" "$label" "$d_rc" "$a_rc" "${broken[*]}"
  if [[ "$verdict" == FALSE ]]; then
    false_cells=$((false_cells + 1))
    printf '         - %s\n' "${why[@]}"
    if [[ -s "$cdir/agent.err" ]]; then
      printf '         agent stderr: '
      head -c 1000 "$cdir/agent.err"
      printf '\n'
    fi
  fi
  return 0
}

echo "== controls (nothing hidden) =="
run_cell control-direct '' direct 1
run_cell control-http   '' http   1
echo "== matrix =="
for dep in jq python3 sqlite3 curl tmux fzf; do
  if ! command -v "$dep" >/dev/null 2>&1; then
    echo "SKIP   $dep: not installed on this host, nothing to hide"; continue
  fi
  run_cell "no-$dep-direct" "$dep" direct
  run_cell "no-$dep-http"   "$dep" http
done
run_cell dead-daemon      '' dead
run_cell malformed-http   '' malformed

echo "== extra acceptance =="
fdir="$root/cell-fresh"; mkdir -p "$fdir"
cq "$root/farm-none" "$fdir" '' probe-matrix doctor --agent --json >"$fdir/agent.json" 2>/dev/null
f_rc=$?
f_t=$(jq -r '.data.checks[]|select(.name=="transport")|"\(.status)|\(.summary) \(.next)"' "$fdir/agent.json" 2>/dev/null)
if [[ "$f_rc" == 0 && "$f_t" == WARN\|* && "$f_t" == *'post once to create it'* && ! -e "$fdir/store/messages.db" ]]; then
  echo "TRUE   fresh-store-agent       WARN, exit 0, store left uncreated"
else
  echo "FALSE  fresh-store-agent       rc=$f_rc transport='$f_t' created=$([[ -e "$fdir/store/messages.db" ]] && echo yes || echo no)"
  extra_fail=$((extra_fail + 1))
fi

pdir="$root/cell-perms"; mkdir -p "$pdir"
cq "$root/farm-none" "$pdir" '' probe-matrix say '#seed' seed >/dev/null 2>&1
chmod 755 "$pdir/store"; chmod 644 "$pdir/store/messages.db"
# The exact command names only the sidecars that exist when doctor looks;
# a clean close removes them, so build the expectation after each run.
want_now() {
  local side="" x
  for x in -wal -shm; do [[ -e "$pdir/store/messages.db$x" ]] && side="$side $(printf '%q' "$pdir/store/messages.db$x")"; done
  printf 'chmod 700 %s && chmod 600 %s%s' "$(printf '%q' "$pdir/store")" "$(printf '%q' "$pdir/store/messages.db")" "$side"
}
cq "$root/farm-none" "$pdir" '' probe-matrix doctor >"$pdir/doctor.out" 2>&1
p_rc=$?
want=$(want_now)
cq "$root/farm-none" "$pdir" '' probe-matrix doctor --agent --json >"$pdir/agent.json" 2>/dev/null
want_agent=$(want_now)
pa_next=$(jq -r '.data.checks[]|select(.name=="transport")|.next' "$pdir/agent.json" 2>/dev/null)
mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }  # GNU first: BSD -f means another thing on GNU
modes="$(mode "$pdir/store")/$(mode "$pdir/store/messages.db")"
if grep -q 'WARN' "$pdir/doctor.out" && grep -qF -- "$want" "$pdir/doctor.out" \
   && [[ "$pa_next" == "$want_agent" && "$p_rc" == 0 && "$modes" == 755/644 ]]; then
  echo "TRUE   loose-perms-warn        WARN + exact chmod in doctor and --agent; modes untouched ($modes)"
else
  echo "FALSE  loose-perms-warn        rc=$p_rc modes=$modes agent_next='$pa_next'"
  echo "         want: $want"
  echo "         want (--agent): $want_agent"
  extra_fail=$((extra_fail + 1))
fi

tdir="$root/cell-typo"; mkdir -p "$tdir"
env "${base_env[@]}" PATH="$root/farm-none" COLLOQUY_HOME="$tdir/store" \
  COLLOQUY_DB="$tdir/no-such-dir/mesages.db" XDG_STATE_HOME="$tdir/state" \
  COLLOQUY_HTTP= COLLOQUY_HANDLE=probe-matrix \
  COLLOQUY_FIXTURE_ROOT="$root" COLLOQUY_FIXTURE_HTTP= "$cli" doctor >"$tdir/doctor.out" 2>&1
t_rc=$?
t_line=$(grep -A1 '^  db:' "$tdir/doctor.out" | tr '\n' ' ')
if [[ "$t_rc" == 0 && "$t_line" == *' missing — '* && ! -e "$tdir/no-such-dir" ]]; then
  echo "TRUE   typo-store-doctor       reported missing, nothing created"
else
  echo "FALSE  typo-store-doctor       rc=$t_rc created=$([[ -e "$tdir/no-such-dir" ]] && echo yes || echo no) line='${t_line# }'"
  extra_fail=$((extra_fail + 1))
fi
odir="$root/cell-old-schema"; mkdir -p "$odir"
cq "$root/farm-none" "$odir" '' probe-matrix say '#seed' seed >/dev/null 2>&1
old_ver=$(python3 - "$odir/store/messages.db" <<'PY2'
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
v = c.execute("PRAGMA user_version").fetchone()[0] - 1
c.execute("PRAGMA user_version = %d" % v); c.commit(); print(v)
PY2
)
cq "$root/farm-none" "$odir" '' probe-matrix doctor >"$odir/doctor.out" 2>&1
o_rc=$?
o_after=$(python3 -c 'import sqlite3,sys; print(sqlite3.connect(sys.argv[1]).execute("PRAGMA user_version").fetchone()[0])' "$odir/store/messages.db")
o_line=$(grep -A1 '^  db:' "$odir/doctor.out" | tr '\n' ' ')
if [[ "$o_rc" == 0 && "$o_line" == *'will migrate'* && "$o_after" == "$old_ver" ]]; then
  echo "TRUE   old-schema-doctor       reported will migrate, user_version left at $old_ver"
else
  echo "FALSE  old-schema-doctor       rc=$o_rc user_version $old_ver -> $o_after line='${o_line# }'"
  extra_fail=$((extra_fail + 1))
fi

ro_cell() { # <label> <file-mode> <dir-mode> <keep-sidecars:0|1>
  local label="$1" fmode="$2" dmode="$3" keep="$4" rdir="$root/cell-$1" s_rc d_rc a_rc t_line a_t
  mkdir -p "$rdir"
  cq "$root/farm-none" "$rdir" '' probe-matrix say '#seed' seed >/dev/null 2>&1
  if [[ "$keep" == 1 ]]; then
    touch "$rdir/store/messages.db-wal" "$rdir/store/messages.db-shm"
  else
    python3 -c 'import sqlite3,sys; sqlite3.connect(sys.argv[1]).execute("PRAGMA wal_checkpoint(TRUNCATE)")' \
      "$rdir/store/messages.db"
    rm -f "$rdir/store/messages.db-wal" "$rdir/store/messages.db-shm"
  fi
  chmod "$fmode" "$rdir/store/messages.db"; chmod "$dmode" "$rdir/store"
  cq "$root/farm-none" "$rdir" '' probe-matrix say '#seed' again >/dev/null 2>&1; s_rc=$?
  cq "$root/farm-none" "$rdir" '' probe-matrix doctor >"$rdir/doctor.out" 2>&1; d_rc=$?
  cq "$root/farm-none" "$rdir" '' probe-matrix doctor --agent --json >"$rdir/agent.json" 2>/dev/null; a_rc=$?
  chmod 700 "$rdir/store"; chmod 600 "$rdir/store/messages.db"
  t_line=$(grep -A2 '^  db:' "$rdir/doctor.out" | tr '\n' ' ')
  a_t=$(jq -r '.data.checks[]|select(.name=="transport")|"\(.status)|\(.next)"' "$rdir/agent.json" 2>/dev/null)
  if [[ "$keep" == 1 ]]; then
    if [[ "$s_rc" == 0 && "$t_line" != *READ-ONLY* && "$a_t" != FAIL\|* ]]; then
      printf 'TRUE   %-22s say works; doctor does not call it read-only\n' "$label"
    else
      printf 'FALSE  %-22s say rc=%s; doctor rc=%s transport=%s: %s\n' "$label" "$s_rc" "$d_rc" "$a_t" "$t_line"
      extra_fail=$((extra_fail + 1))
    fi
  elif [[ "$s_rc" != 1 ]]; then
    echo "FALSE  $label   ground truth: say rc=$s_rc on the read-only store (want 1)"
    extra_fail=$((extra_fail + 1))
  elif [[ "$d_rc" == 1 && "$t_line" == *READ-ONLY*'ls -ld'* && "$a_rc" == 1 && "$a_t" == FAIL\|*'ls -ld'* ]]; then
    printf 'TRUE   %-22s say fails; doctor rc=1 READ-ONLY + ls -ld; --agent transport FAIL\n' "$label"
  else
    printf 'FALSE  %-22s say rc=%s; doctor rc=%s agent rc=%s transport=%s\n' "$label" "$s_rc" "$d_rc" "$a_rc" "$a_t"
    printf '         %s\n' "$t_line"
    extra_fail=$((extra_fail + 1))
  fi
}
ro_cell readonly-store          444 555 0
ro_cell readonly-store-dir      600 555 0
ro_cell readonly-dir-sidecars   600 555 1

ldir="$root/listener"; mkdir -p "$ldir"; echo ssh >"$ldir/mode"
python3 "$repo_root/scripts/fake-listener.py" "$ldir" 2>"$ldir/err" &
listener_pid=$!
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do [[ -s "$ldir/url" ]] && break; sleep 0.1; done
read -r lurl <"$ldir/url" 2>/dev/null || lurl=''
listener_cell() {
  local label="$1" lmode="$2" lu="$3" word="${4:-UNREACHABLE}" want_rc="${5:-1}"
  local cdir="$root/cell-$1" t0 t1 d_rc a_rc tstat
  mkdir -p "$cdir"; echo "$lmode" >"$ldir/mode"
  t0=$(date +%s)
  cq "$root/farm-none" "$cdir" "$lu" probe-matrix doctor >"$cdir/doctor.out" 2>&1; d_rc=$?
  cq "$root/farm-none" "$cdir" "$lu" probe-matrix doctor --agent --json >"$cdir/agent.json" 2>/dev/null; a_rc=$?
  t1=$(date +%s)
  tstat=$(jq -r '.data.checks[]|select(.name=="transport")|.status' "$cdir/agent.json" 2>/dev/null)
  if [[ "$d_rc" == "$want_rc" && "$a_rc" == 1 && "$tstat" == FAIL ]] \
     && grep -q -- "$word" "$cdir/doctor.out" && (( t1 - t0 <= 30 + 5 * ${CQ_PROBE_SLACK:-3} )); then
    printf 'TRUE   %-22s doctor rc=%s "%s", --agent transport FAIL (%ss)\n' "$label" "$d_rc" "$word" "$((t1 - t0))"
  else
    printf 'FALSE  %-22s doctor rc=%s agent rc=%s transport=%s (%ss)\n' "$label" "$d_rc" "$a_rc" "$tstat" "$((t1 - t0))"
    grep -E 'http daemon|transport' "$cdir/doctor.out" | sed 's/^/         /'
    extra_fail=$((extra_fail + 1))
  fi
}
if [[ -z "$lurl" ]]; then
  echo "FALSE  listener-identity       fake listener never came up: $(head -c 300 "$ldir/err")"
  extra_fail=$((extra_fail + 1))
else
  listener_cell listener-ssh       ssh       "$lurl"
  listener_cell listener-truncated truncated "$lurl"
  listener_cell listener-stall     stall     "$lurl"
  listener_cell listener-html      html      "$lurl" 'not as colloquyd'
fi
listener_cell schemeless-live    html      "${url#http://}" 'not a usable daemon URL' 2
kill "$listener_pid" 2>/dev/null; wait "$listener_pid" 2>/dev/null

echo "probe-doctor-matrix: $false_cells of $cells matrix cell(s) false; $extra_fail extra/control failure(s)"
(( false_cells == 0 && extra_fail == 0 ))
