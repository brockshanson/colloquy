#!/usr/bin/env bash
# probe-identity-goldens.sh <direct|http|mixed> — identity-spine goldens.
#
# Drives every identity verb (init, join, claim, whoami, resolve, iam, coin)
# through the REAL bin/colloquy entry point in one transport mode and prints a
# normalized transcript — stdout, stderr, and exit code per invocation — to
# stdout. The three transcripts were captured as a baseline
# (scripts/identity-goldens-{direct,http,mixed}.expected), and the CLI
# must reproduce each byte-for-byte; regression-digest.sh owns the diff.
#
# Modes (the three-transport rule, CLAUDE.md):
#   direct   no COLLOQUY_HTTP            — reads and writes on local SQLite
#   http     COLLOQUY_HTTP set           — reads and writes via colloquyd
#   mixed    COLLOQUY_HTTP_READS=0       — writes via HTTP, reads local
#
# Isolation: owns a fresh COLLOQUY_HOME/XDG_CONFIG_HOME and (http/mixed) an
# ephemeral-port daemon on the SAME database file; never touches the live
# database or port 7777. Every env var rides inline on the one command that
# uses it.
#
# Normalization (the only volatile bytes): fixture paths, the daemon URL,
# anon-<pid> handles, minted agent_uids (first-appearance UID1/UID2/...), the
# store's minted trust domain (WS_DOMAIN), and message ts values in --json
# rows. Everything else is asserted strict.
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback probe-identity-goldens
cli="${COLLOQUY_IDENTITY_CLI:-$repo_root/bin/colloquy}"
daemon="${COLLOQUY_IDENTITY_DAEMON:-$repo_root/bin/colloquyd}"
cli_core_env=()
if [[ -n "${COLLOQUY_IDENTITY_CORE_LIB:-}" ]]; then
  cli_core_env=(CQ_CORE_LIB="$COLLOQUY_IDENTITY_CORE_LIB")
fi

mode="${1:-}"
case "$mode" in
  direct|http|mixed) ;;
  *) printf 'usage: probe-identity-goldens.sh <direct|http|mixed>\n' >&2; exit 2 ;;
esac

tmp=$(mktemp -d "${TMPDIR:-/tmp}/cq-identity-goldens.XXXXXX")
home="$tmp/home"
config="$tmp/config"
db="$home/messages.db"
mkdir -p "$home" "$config"
daemon_pid=""

cleanup() {
  local status=$?
  trap - EXIT
  if [[ -n "$daemon_pid" ]] && kill -0 "$daemon_pid" 2>/dev/null; then
    kill "$daemon_pid" 2>/dev/null || true
    wait "$daemon_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

http_url=""
http_reads=""
if [[ "$mode" != "direct" ]]; then
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
  [[ "$port" != "7777" ]] || { printf 'probe-identity-goldens: ephemeral port collided with 7777\n' >&2; exit 1; }
  http_url="http://127.0.0.1:$port"
  env COLLOQUY_DB="$db" COLLOQUY_HTTP_HOST=127.0.0.1 COLLOQUY_HTTP_PORT="$port" \
    "$daemon" >"$tmp/daemon.log" 2>&1 &
  daemon_pid=$!
  healthy=0
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    if curl -fsS --max-time 1 "$http_url/health" >/dev/null 2>&1; then healthy=1; break; fi
    kill -0 "$daemon_pid" 2>/dev/null || break
    sleep 0.1
  done
  if (( ! healthy )); then
    cat "$tmp/daemon.log" >&2
    printf 'probe-identity-goldens: fixture daemon never became healthy\n' >&2
    exit 1
  fi
  [[ "$mode" == "mixed" ]] && http_reads=0 || http_reads=1
fi

raw="$tmp/transcript.raw"
: > "$raw"

run() { # <handle-or-'-'> <argv...>
  local handle="$1"; shift
  {
    printf '$ %s\n' "$*"
    local rc
    if [[ "$handle" == "-" ]]; then
      env -u TMUX -u TMUX_PANE -u COLLOQUY_HANDLE -u COLLOQUY_SESSION \
        COLLOQUY_DB= COLLOQUY_HOME="$home" XDG_CONFIG_HOME="$config" \
        COLLOQUY_HOST=goldenhost TZ=UTC NO_COLOR=1 \
        COLLOQUY_HTTP="$http_url" ${http_reads:+COLLOQUY_HTTP_READS="$http_reads"} \
        ${cli_core_env[@]+"${cli_core_env[@]}"} \
        "$cli" "$@" </dev/null > "$tmp/step.out" 2> "$tmp/step.err"
      rc=$?
    else
      env -u TMUX -u TMUX_PANE -u COLLOQUY_SESSION \
        COLLOQUY_DB= COLLOQUY_HOME="$home" XDG_CONFIG_HOME="$config" \
        COLLOQUY_HANDLE="$handle" \
        COLLOQUY_HOST=goldenhost TZ=UTC NO_COLOR=1 \
        COLLOQUY_HTTP="$http_url" ${http_reads:+COLLOQUY_HTTP_READS="$http_reads"} \
        ${cli_core_env[@]+"${cli_core_env[@]}"} \
        "$cli" "$@" </dev/null > "$tmp/step.out" 2> "$tmp/step.err"
      rc=$?
    fi
    sed 's/^/out| /' "$tmp/step.out"
    sed 's/^/err| /' "$tmp/step.err"
    printf 'exit| %s\n' "$rc"
  } >> "$raw"
}

run_pane() { # <tmux-pane> <argv...>
  local pane="$1"; shift
  {
    printf '$ %s\n' "$*"
    local rc
    env -u TMUX -u COLLOQUY_HANDLE -u COLLOQUY_SESSION \
      COLLOQUY_DB= COLLOQUY_HOME="$home" XDG_CONFIG_HOME="$config" \
      TMUX_PANE="$pane" \
      COLLOQUY_HOST=goldenhost TZ=UTC NO_COLOR=1 \
      COLLOQUY_HTTP="$http_url" ${http_reads:+COLLOQUY_HTTP_READS="$http_reads"} \
      ${cli_core_env[@]+"${cli_core_env[@]}"} \
      "$cli" "$@" </dev/null > "$tmp/step.out" 2> "$tmp/step.err"
    rc=$?
    sed 's/^/out| /' "$tmp/step.out"
    sed 's/^/err| /' "$tmp/step.err"
    printf 'exit| %s\n' "$rc"
  } >> "$raw"
}

p=golden-probe

run "$p" init
run "$p" coin --prefix claude identity-golden-507
run "$p" coin identity-golden-507
run "$p" coin --prefix gemini identity-golden-507
run "$p" coin --bogus

run -    whoami
run "$p" whoami
run "$p" whoami --json
run "$p" whoami --badflag

run "$p" iam --kind claude --model golden-model --role probe
run "$p" iam --bogus
run "$p" whoami --json

run "$p" resolve golden-probe
run "$p" resolve golden-probe --json
run "$p" resolve ghost-none
run "$p" resolve ghost-none --json
run "$p" resolve
run "$p" resolve --wat

run "$p" join
run -    join
run_pane %42 join golden-pane
run_pane %42 join
run "$p" resolve golden-pane --json
run "$p" join golden-newname
run "$p" join 'bad;name'

run "$p" say '#golden' 'hello from golden-probe'

run "$p" claim
run "$p" claim 'bad;h'
run "$p" claim golden-two
run "$p" claim --from golden-probe golden-two
run "$p" resolve golden-probe --json
run "$p" resolve golden-two --json
run "$p" peek '#golden' --json
run "$p" claim --from never-was golden-three
run "$p" claim --from golden-two golden-two

# claim conflicts — appended so every transcript line above
# is byte-unchanged. A target another uid holds is refused with exit 5 and
# nothing written: golden-other is registered by its own iam (on every
# transport — join's registration is direct-only, so golden-pane would not
# conflict over HTTP), and golden-probe is an alias of golden-two's uid so
# golden-other cannot take it. Then own-lineage reclaim: golden-two takes
# golden-probe back.
run golden-other iam --role other
run "$p" claim --from golden-two golden-other
run "$p" claim --from golden-other golden-probe
run "$p" resolve golden-other --json
run "$p" claim --from golden-two golden-probe
run "$p" resolve golden-probe --json

python3 - "$raw" "$tmp" "$http_url" <<'PY'
import re
import sys

path, tmp, url = sys.argv[1], sys.argv[2], sys.argv[3]
text = open(path, encoding="utf-8").read()
text = text.replace(tmp, "FIXTURE")
if url:
    text = text.replace(url, "DAEMON")
text = re.sub(r"anon-[0-9]+", "anon-PID", text)
text = re.sub(r'"ts":[0-9]+', '"ts":TS', text)
# A fresh store mints its own trust domain: ws-<6 hex>.
text = re.sub(r"\bws-[0-9a-f]{6}\b", "WS_DOMAIN", text)

uids = {}
def uid(m):
    if m.group(0) not in uids:
        uids[m.group(0)] = "UID%d" % (len(uids) + 1)
    return uids[m.group(0)]
text = re.sub(r"ag_[0-9a-f]{12}", uid, text)
sys.stdout.write(text)
PY
