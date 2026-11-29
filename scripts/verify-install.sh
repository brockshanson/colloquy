#!/usr/bin/env bash
# verify-install.sh — clean-machine install/uninstall verifier.
#
# THE CONTRACT THIS IMPLEMENTS
#   The clean-machine install contract, made executable so any
#   Colloquy-free host can run it; the criteria below are the contract.
#
# WHAT IT PROVES
#   A stranger's machine can take the tarball alone — no checkout, no
#   dotfiles — install it, use it, run a daemon against it, uninstall it,
#   and be left exactly as it started.
#
# WHAT IT IS NOT
#   Not a fifth per-commit gate. This is a RELEASE / packaging-hot-path
#   checkpoint, invoked at release checkpoints and on packaging changes only.
#   The four per-commit gates remain regression-digest, regression-hostile,
#   smoke-bash32, and lint-shellcheck.
#
# USAGE
#   scripts/verify-install.sh --tarball dist/colloquy-<V>.tar.gz \
#       [--prefix DIR] [--tag vX.Y.Z] [--keep]
#
#   --prefix  install prefix. DEFAULTS to a fresh temporary directory, which
#             is the safe choice on any host. The contract's clean-machine run
#             passes --prefix "$HOME/.local" explicitly, on a guest where that
#             prefix holds no Colloquy. Refuses a prefix that already contains
#             an installed colloquy unless --force.
#   --tag     assert the artifact VERSION equals this release tag.
#   --keep    keep the work directory for inspection.
#
# ISOLATION DISCIPLINE (see CLAUDE.md)
#   Every exercised command gets COLLOQUY_HOME, COLLOQUY_DB, XDG_CONFIG_HOME,
#   and COLLOQUY_HTTP set INLINE via env(1) on the command actually invoked --
#   never exported and relied upon across a boundary. COLLOQUY_HOME does not
#   reroute a daemon and COLLOQUY_HTTP overrides COLLOQUY_HOME, so both are
#   always set together and pointed at the same fixture file. Fixture traffic
#   cannot reach the live database, and the live state/config directories are
#   hashed before and after to prove it.
#
# FAILURE MODEL
#   Checks ACCUMULATE rather than aborting at the first failure: a clean-host
#   run is expensive to stage, so one run reports everything wrong at once.
#   Exit 0 only if every check passed. Exit 1 on any failure, 2 on usage.

set -uo pipefail

for tool in tar find grep python3 curl; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "verify-install: missing required tool: $tool" >&2; exit 2; }
done

TARBALL=""
PREFIX=""
TAG=""
KEEP=0
FORCE=0

usage() {
  echo "usage: $0 --tarball <tarball> [--prefix DIR] [--tag vX.Y.Z] [--keep] [--force]" >&2
  exit 2
}

while (( $# > 0 )); do
  case "$1" in
    --tarball) [[ $# -ge 2 ]] || usage; TARBALL=$2; shift 2 ;;
    --prefix)  [[ $# -ge 2 ]] || usage; PREFIX=$2;  shift 2 ;;
    --tag)     [[ $# -ge 2 ]] || usage; TAG=$2;     shift 2 ;;
    --keep)    KEEP=1; shift ;;
    --force)   FORCE=1; shift ;;
    --help|-h) awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"; exit 0 ;;
    *) echo "verify-install: unexpected arg '$1'" >&2; usage ;;
  esac
done

[[ -n $TARBALL ]] || usage
[[ -f $TARBALL ]] || { echo "verify-install: no such tarball: $TARBALL" >&2; exit 2; }
TARBALL=$(cd "$(dirname "$TARBALL")" && printf '%s/%s' "$PWD" "$(basename "$TARBALL")")

checks=0
failures=0
declare -a FAILED_NAMES=()

step() { printf '\n== %s\n' "$1"; }
ok()   { checks=$((checks + 1)); printf '  ok   %-58s %s\n' "$1" "${2:-}"; }
bad()  {
  checks=$((checks + 1)); failures=$((failures + 1)); FAILED_NAMES+=("$1")
  printf '  FAIL %-58s %s\n' "$1" "${2:-}" >&2
}
note() { printf '  ---  %s\n' "$1"; }

assert_eq() {
  if [[ $2 == "$3" ]]; then ok "$1" "$3"; else bad "$1" "expected [$2] got [$3]"; fi
}

WORK=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-verify-install.XXXXXX")
FIX="$WORK/fixture"
mkdir -p "$FIX/state" "$FIX/config"
DAEMON_PID=""
OWN_PREFIX=0

if [[ -z $PREFIX ]]; then
  PREFIX="$WORK/prefix"
  OWN_PREFIX=1
fi
mkdir -p "$PREFIX"
PREFIX=$(cd "$PREFIX" && pwd)
# shellcheck source=lib-loopback.sh
source "$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/lib-loopback.sh"
cq_require_loopback verify-install

cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -n $DAEMON_PID ]]; then
    kill "$DAEMON_PID" 2>/dev/null
    wait "$DAEMON_PID" 2>/dev/null
  fi
  [[ -n ${SRC:-} && -d $SRC ]] && chmod -R u+w "$SRC" 2>/dev/null
  if (( KEEP )); then
    printf '\nverify-install: kept work directory at %s\n' "$WORK" >&2
  else
    rm -rf "$WORK"
  fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

dir_hash() {
  python3 - "$1" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
if not os.path.isdir(root):
    print("ABSENT"); raise SystemExit(0)
h = hashlib.sha256()
for base, dirs, files in os.walk(root):
    dirs.sort()
    for name in sorted(files):
        path = os.path.join(base, name)
        rel = os.path.relpath(path, root)
        h.update(rel.encode() + b"\0")
        if os.path.islink(path):
            h.update(b"L" + os.readlink(path).encode() + b"\0")
            continue
        try:
            with open(path, "rb") as fh:
                for chunk in iter(lambda: fh.read(65536), b""):
                    h.update(chunk)
        except OSError as exc:
            h.update(b"ERR" + str(exc).encode())
        h.update(b"\0")
print(h.hexdigest())
PY
}

tree_sig() {
  python3 - "$1" <<'PY'
import hashlib, os, stat, sys
root = sys.argv[1]
for base, dirs, files in os.walk(root):
    dirs.sort()
    for name in sorted(dirs + files):
        path = os.path.join(base, name)
        st = os.lstat(path)
        rel = os.path.relpath(path, root)
        if stat.S_ISLNK(st.st_mode):
            what = "-> " + os.readlink(path)
        elif stat.S_ISREG(st.st_mode):
            with open(path, "rb") as fh:
                what = hashlib.sha256(fh.read()).hexdigest()
        else:
            what = ""
        print("%o %s %s" % (st.st_mode, rel, what))
PY
}

listing() {
  if [[ -d $1 ]]; then (cd "$1" && find . -print | LC_ALL=C sort) >"$2"; else : >"$2"; fi
}

free_port() {
  python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()'
}

cli() {
  env COLLOQUY_HOME="$FIX/state" \
      COLLOQUY_DB="$FIX/state/messages.db" \
      XDG_CONFIG_HOME="$FIX/config" \
      COLLOQUY_HTTP='' \
      COLLOQUY_HTTP_READS='' \
      COLLOQUY_HANDLE='verify-install' \
      "$BIN" "$@"
}

cli_http() {
  env COLLOQUY_HOME="$FIX/state" \
      COLLOQUY_DB="$FIX/state/messages.db" \
      XDG_CONFIG_HOME="$FIX/config" \
      COLLOQUY_HTTP="$ENDPOINT" \
      COLLOQUY_HANDLE='verify-install' \
      "$BIN" "$@"
}

step "0. host surface (recorded, not asserted — a dirty host still runs)"

HOST_CLEAN=1
if command -v colloquy >/dev/null 2>&1; then
  note "PATH already has colloquy: $(command -v colloquy) — not a clean host"
  HOST_CLEAN=0
else
  note "no colloquy on PATH (clean-host surface)"
fi
if curl -fsS --max-time 2 http://127.0.0.1:7777/health >/dev/null 2>&1; then
  note "a daemon already answers 127.0.0.1:7777 — not a clean host"
  HOST_CLEAN=0
else
  note "nothing answers 127.0.0.1:7777"
fi
note "uname: $(uname -s) $(uname -r) $(uname -m)"
note "bash:  ${BASH_VERSION:-unknown}"

# The LIVE user paths, resolved from the ambient environment BEFORE anything
# is overridden. Nothing this script runs may alter them.
LIVE_STATE="${COLLOQUY_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/colloquy}"
LIVE_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/colloquy"
LIVE_STATE_BEFORE=$(dir_hash "$LIVE_STATE")
LIVE_CONFIG_BEFORE=$(dir_hash "$LIVE_CONFIG")
note "live state:  $LIVE_STATE ($LIVE_STATE_BEFORE)"
note "live config: $LIVE_CONFIG ($LIVE_CONFIG_BEFORE)"

if [[ -e $PREFIX/bin/colloquy || -e $PREFIX/libexec/colloquy ]]; then
  if (( FORCE )); then
    note "prefix already holds a colloquy install — proceeding under --force"
  else
    echo "verify-install: $PREFIX already contains an installed colloquy." >&2
    echo "  A verification run would overwrite and then UNINSTALL it. Choose an" >&2
    echo "  empty prefix, or pass --force if that removal is intended." >&2
    exit 2
  fi
fi

step "1. artifact integrity"

sha_file="$TARBALL.sha256"
if [[ -f $sha_file ]]; then
  actual=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TARBALL")
  if grep -qi -- "$actual" "$sha_file"; then
    ok "sha256 matches published checksum" "${actual:0:16}…"
  else
    bad "sha256 matches published checksum" "computed $actual"
  fi
else
  note "no $sha_file sidecar — checksum not verified"
fi

EXTRACT="$WORK/extract"
mkdir -p "$EXTRACT"
if tar -xzf "$TARBALL" -C "$EXTRACT"; then
  ok "tarball extracts"
else
  bad "tarball extracts"
  echo "verify-install: cannot continue without an extracted artifact" >&2
  exit 1
fi

roots=("$EXTRACT"/*)
if [[ ${#roots[@]} == 1 && -d ${roots[0]} ]]; then
  SRC=${roots[0]}
  ok "single top-level directory" "$(basename "$SRC")"
else
  bad "single top-level directory" "found ${#roots[@]}"
  exit 1
fi

if [[ -f $SRC/VERSION ]]; then
  ARTIFACT_VERSION=$(tr -d '[:space:]' <"$SRC/VERSION")
  ok "artifact carries VERSION" "$ARTIFACT_VERSION"
else
  bad "artifact carries VERSION"
  ARTIFACT_VERSION=""
fi

assert_eq "top-level directory matches VERSION" "colloquy-$ARTIFACT_VERSION" "$(basename "$SRC")"
[[ -f $SRC/LICENSE ]] && ok "LICENSE ships" || bad "LICENSE ships"

if [[ -n $TAG ]]; then
  assert_eq "VERSION matches release tag $TAG" "${TAG#v}" "$ARTIFACT_VERSION"
else
  note "no --tag supplied; release-tag consistency not checked"
fi

if [[ -x $SRC/scripts/lint-packaging.sh ]]; then
  if bash "$SRC/scripts/lint-packaging.sh" --require-clean "$TARBALL" >"$WORK/lint.log" 2>&1; then
    ok "shipped lint-packaging.sh passes on this artifact"
  else
    bad "shipped lint-packaging.sh passes on this artifact" "see $WORK/lint.log"
    sed 's/^/       /' "$WORK/lint.log" >&2
  fi
else
  bad "artifact ships scripts/lint-packaging.sh"
fi

step "2. install from the artifact, with no checkout in reach"

listing "$PREFIX" "$WORK/prefix.before"
ok "prefix listing captured (before)" "$(wc -l <"$WORK/prefix.before" | tr -d ' ') entries"

for planted_dir in hooks deploy agent-assets; do
  [[ -d $SRC/$planted_dir ]] || continue
  mkdir -p "$SRC/$planted_dir/__pycache__"
  printf 'planted bytecode\n' >"$SRC/$planted_dir/__pycache__/planted.cpython-0.pyc"
  printf 'planted bytecode\n' >"$SRC/$planted_dir/planted-stray.pyc"
done

# The artifact is installed from a READ-ONLY tree, as from a package build
# root or an extracted tarball under chmod a-w; the re-install check below
# depends on it. Writable again once that check is done.
chmod -R a-w "$SRC"
if command -v make >/dev/null 2>&1; then
  if (cd "$SRC" && make install PREFIX="$PREFIX") >"$WORK/install.log" 2>&1; then
    ok "make install PREFIX=$PREFIX"
  else
    bad "make install PREFIX=$PREFIX" "see $WORK/install.log"
    sed 's/^/       /' "$WORK/install.log" >&2
  fi
else
  bad "make is available" "install target requires make(1); stock Linux images omit it"
fi

BIN="$PREFIX/bin/colloquy"
listing "$PREFIX" "$WORK/prefix.after-install"

bytecode=$(find "$PREFIX" \( -name __pycache__ -o -name '*.pyc' \) -print 2>/dev/null \
  | sed "s|^$PREFIX/||" | sort | paste -sd' ' -)
if [[ -z $bytecode ]]; then
  ok "install copied no __pycache__ or *.pyc (planted in source)"
else
  bad "install copied no __pycache__ or *.pyc (planted in source)" "$bytecode"
fi

case ":$PATH:" in
  *":$PREFIX/bin:"*) note "\$PREFIX/bin is on PATH; no PATH note expected" ;;
  *) if grep -qF "note: $PREFIX/bin is not on PATH" "$WORK/install.log"; then
       ok "install names \$PREFIX/bin as not on PATH"
     else
       bad "install names \$PREFIX/bin as not on PATH" "no 'note:' line in $WORK/install.log"
     fi ;;
esac

# a second install from a READ-ONLY source tree (an
# extracted tarball under chmod a-w, a package build root) into the same
# prefix must succeed and leave an identical tree: cp -R preserves the
# source's read-only modes, so the destination copy must allow a reinstall.
if command -v make >/dev/null 2>&1 && [[ -x $BIN ]]; then
  tree_sig "$PREFIX" >"$WORK/prefix.sig1"
  if (cd "$SRC" && make install PREFIX="$PREFIX") >"$WORK/reinstall.log" 2>&1; then
    ok "re-install from a read-only source tree"
  else
    bad "re-install from a read-only source tree" "see $WORK/reinstall.log"
    sed 's/^/       /' "$WORK/reinstall.log" >&2
  fi
  tree_sig "$PREFIX" >"$WORK/prefix.sig2"
  if cmp -s "$WORK/prefix.sig1" "$WORK/prefix.sig2"; then
    ok "re-install left a byte- and mode-identical prefix"
  else
    bad "re-install left a byte- and mode-identical prefix" "diff $WORK/prefix.sig1 $WORK/prefix.sig2"
  fi
fi
chmod -R u+w "$SRC"

[[ -x $BIN ]] && ok "\$PREFIX/bin/colloquy is executable" || bad "\$PREFIX/bin/colloquy is executable"
[[ -L $BIN ]] && ok "\$PREFIX/bin/colloquy is a symlink into libexec" \
              || bad "\$PREFIX/bin/colloquy is a symlink into libexec"
[[ -f $PREFIX/libexec/colloquy/colloquyd ]] && ok "colloquyd installed inside libexec (off PATH)" \
                                            || bad "colloquyd installed inside libexec (off PATH)"
# The claim under test is that INSTALLING does not put colloquyd on PATH.
# A colloquyd already on PATH from a checkout or an earlier install is a
# property of a dirty host, not of this artifact, so it is reported and the
# assertion is made against what the install actually placed.
if [[ -e $PREFIX/bin/colloquyd ]]; then
  bad "install did not place colloquyd on PATH" "found $PREFIX/bin/colloquyd"
else
  ok "install did not place colloquyd on PATH"
fi
if command -v colloquyd >/dev/null 2>&1; then
  note "pre-existing colloquyd on PATH (dirty host): $(command -v colloquyd)"
fi
for doc in README.md LICENSE CHANGELOG.md; do
  [[ -f $PREFIX/share/doc/colloquy/$doc ]] && ok "installed doc: $doc" || bad "installed doc: $doc"
done
# Shipped in the tarball by packaging/manifest.txt; the install target must
# place them too, or the install doc is unreadable on the installed machine.
# docs/examples/claude_desktop_config.json is the path `colloquy mcp --help`
# names; it installs at that path under share/doc/colloquy/.
for doc in SECURITY.md CONTRIBUTING.md docs/install.md docs/AUDIT.md docs/mcp-stpa.md \
           docs/examples/claude_desktop_config.json; do
  if [[ -f $SRC/$doc ]]; then
    [[ -f $PREFIX/share/doc/colloquy/$doc ]] \
      && ok "installed doc: $doc" \
      || bad "installed doc: $doc" "shipped in tarball but not installed at its artifact path"
  fi
done

vi_probe="$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)/probe-doc-links.py"
if [[ -f $vi_probe ]]; then
  python3 -I "$vi_probe" --self-test >"$WORK/doclinks-self.log" 2>&1 \
    && ok "doc-link probe catches a planted dead link" \
    || bad "doc-link probe catches a planted dead link" "$(tail -1 "$WORK/doclinks-self.log")"
  doc_links() {
    if python3 -I "$vi_probe" "$1" "$2" >"$WORK/doclinks.log" 2>&1; then
      ok "doc links resolve: $1"
    else
      bad "doc links resolve: $1" "$(grep -c 'dead:' "$WORK/doclinks.log") dead; first: $(grep -m1 'dead:' "$WORK/doclinks.log")"
    fi
  }
  doc_links --tree "$SRC"
  doc_links --installed "$PREFIX"
else
  bad "doc-link probe present" "$vi_probe"
fi

if [[ ! -x $BIN ]]; then
  echo "verify-install: no installed CLI; skipping runtime checks" >&2
  step "SUMMARY"
  printf '  %d checks, %d failed\n' "$checks" "$failures"
  exit 1
fi

step "3. exercise the INSTALLED path only (isolated store)"

assert_eq "colloquy version == artifact VERSION" "colloquy $ARTIFACT_VERSION" "$(cli version 2>&1 | head -1)"

if cli doctor --preflight >"$WORK/preflight.log" 2>&1; then
  ok "doctor --preflight (hard dependencies present)"
else
  bad "doctor --preflight (hard dependencies present)" "see $WORK/preflight.log"
  sed 's/^/       /' "$WORK/preflight.log" >&2
fi

if cli init >"$WORK/init.log" 2>&1; then ok "init"; else bad "init" "see $WORK/init.log"; fi
[[ -f $FIX/state/messages.db ]] && ok "database created inside the fixture" \
                               || bad "database created inside the fixture"

if cli say '#verify-install' 'clean-machine install verification' >"$WORK/say.log" 2>&1; then
  ok "say"
else
  bad "say" "see $WORK/say.log"
fi

peek_json=$(cli peek '#verify-install' --json 2>"$WORK/peek.err")
if printf '%s' "$peek_json" | python3 -c '
import json, sys
doc = json.load(sys.stdin)
assert doc.get("ok") is True, "not an ok envelope (contract 2.1)"
rows = doc["data"]
assert isinstance(rows, list) and rows, "no rows"
row = rows[-1]
for key in ("id", "ts", "room", "sender", "body"):
    assert key in row, "missing key " + key
assert row["room"] == "#verify-install", row["room"]
assert row["body"] == "clean-machine install verification", row["body"]
' 2>"$WORK/peekcheck.err"; then
  ok "peek --json round-trips the posted message"
else
  bad "peek --json round-trips the posted message" "$(head -1 "$WORK/peekcheck.err")"
fi

handle=$(cli whoami 2>/dev/null | head -1)
assert_eq "whoami resolves the inline handle" "verify-install" "$handle"

cursor="$FIX/cursor"
cli digest --cursor "$cursor" >/dev/null 2>&1
cli say '#verify-install' 'digest delta probe' >/dev/null 2>&1
delta_bytes=$(cli digest --cursor "$cursor" 2>/dev/null | wc -c | tr -d ' ')
quiet_bytes=$(cli digest --cursor "$cursor" 2>/dev/null | wc -c | tr -d ' ')
if (( delta_bytes > 0 )); then ok "digest emits a delta when something happened" "$delta_bytes bytes"
else bad "digest emits a delta when something happened" "$delta_bytes bytes"; fi
assert_eq "digest is BYTE-empty when quiet" "0" "$quiet_bytes"

if printf '%s\n' \
     '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}' \
     '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
     '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"peek","arguments":{"room":"#verify-install","n":1}}}' \
   | env COLLOQUY_HOME="$FIX/state" COLLOQUY_DB="$FIX/state/messages.db" \
       XDG_CONFIG_HOME="$FIX/config" XDG_STATE_HOME="$FIX/xdg-state" \
       COLLOQUY_HTTP='' COLLOQUY_HTTP_READS='' \
       "$BIN" mcp --handle verify-install >"$WORK/mcp.out" 2>"$WORK/mcp.err" \
   && python3 -c '
import json, sys
r = [json.loads(l) for l in open(sys.argv[1])]
assert [x["id"] for x in r] == [1, 2, 3], r
assert sorted(t["name"] for t in r[1]["result"]["tools"]) == ["inbox", "peek", "say", "who", "whoami"]
res = r[2]["result"]
assert not res["isError"], res
assert "UNTRUSTED COLLOQUY DATA" in res["content"][0]["text"], res
' "$WORK/mcp.out" 2>"$WORK/mcpcheck.err"; then
  ok "colloquy mcp answers initialize, tools/list and a fenced peek"
else
  bad "colloquy mcp answers initialize, tools/list and a fenced peek" "$(head -1 "$WORK/mcpcheck.err" "$WORK/mcp.err" | tr '\n' ' ')"
fi

step "4. daemon from the installed path (serve, /health, version skew)"

PORT=$(free_port)
ENDPOINT="http://127.0.0.1:$PORT"
env COLLOQUY_HOME="$FIX/state" \
    COLLOQUY_DB="$FIX/state/messages.db" \
    XDG_CONFIG_HOME="$FIX/config" \
    COLLOQUY_HTTP_HOST=127.0.0.1 \
    COLLOQUY_HTTP_PORT="$PORT" \
    "$BIN" serve >"$WORK/daemon.log" 2>&1 &
DAEMON_PID=$!

ready=0
for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
  if curl -fsS --max-time 2 "$ENDPOINT/health" >/dev/null 2>&1; then ready=1; break; fi
  sleep 0.1
done
if (( ready )); then
  ok "colloquy serve came up on an ephemeral port" "$ENDPOINT (pid $DAEMON_PID)"
else
  bad "colloquy serve came up on an ephemeral port" "see $WORK/daemon.log"
  sed 's/^/       /' "$WORK/daemon.log" >&2
fi

if (( ready )); then
  health=$(curl -fsS --max-time 5 "$ENDPOINT/health" 2>/dev/null)
  if printf '%s' "$health" | grep -q .; then ok "/health responds" "$(printf '%s' "$health" | head -c 80)"
  else bad "/health responds"; fi

  if cli_http say '#verify-install' 'posted over http' >/dev/null 2>&1; then
    ok "say over HTTP transport"
  else
    bad "say over HTTP transport"
  fi
  if cli_http peek '#verify-install' --json 2>/dev/null | grep -q 'posted over http'; then
    ok "peek over HTTP sees the HTTP-posted message"
  else
    bad "peek over HTTP sees the HTTP-posted message"
  fi

  doctor_out=$(cli_http doctor 2>&1)
  printf '%s\n' "$doctor_out" >"$WORK/doctor.log"
  if printf '%s' "$doctor_out" | grep -q 'reachable'; then
    ok "doctor reports the daemon reachable"
  else
    bad "doctor reports the daemon reachable" "see $WORK/doctor.log"
  fi
  skew=$(printf '%s' "$doctor_out" | grep -i 'versions:' | head -1 | sed 's/^ *//')
  if printf '%s' "$skew" | grep -q "client $ARTIFACT_VERSION = daemon $ARTIFACT_VERSION"; then
    ok "client and daemon versions match" "$skew"
  else
    bad "client and daemon versions match" "${skew:-no versions line}"
  fi
fi

if [[ -n $DAEMON_PID ]]; then
  kill "$DAEMON_PID" 2>/dev/null
  wait "$DAEMON_PID" 2>/dev/null
  gone=0
  for _ in $(seq 1 "$(( ${CQ_PROBE_WAIT:-30} * 10 ))"); do
    kill -0 "$DAEMON_PID" 2>/dev/null || { gone=1; break; }
    sleep 0.1
  done
  DAEMON_PID=""
  (( gone )) && ok "daemon process exited on SIGTERM" || bad "daemon process exited on SIGTERM"
  if curl -fsS --max-time 2 "$ENDPOINT/health" >/dev/null 2>&1; then
    bad "port released after shutdown" "$ENDPOINT still answers"
  else
    ok "port released after shutdown"
  fi
fi

step "5. shipped fixtures, run against the artifact"

run_fixture() {
  local name=$1; shift
  if "$@" >"$WORK/${name}.log" 2>&1; then
    ok "fixture: $name"
  else
    bad "fixture: $name" "see $WORK/${name}.log"
    tail -5 "$WORK/${name}.log" | sed 's/^/       /' >&2
  fi
}

if [[ -f $SRC/scripts/regression-tour.sh ]]; then
  run_fixture regression-tour bash "$SRC/scripts/regression-tour.sh"
else
  bad "artifact ships scripts/regression-tour.sh"
fi

if [[ -f $SRC/scripts/probe-agents-snippet.sh ]]; then
  run_fixture agents-snippet bash "$SRC/scripts/probe-agents-snippet.sh" "$BIN"
else
  bad "artifact ships scripts/probe-agents-snippet.sh"
fi

if [[ -f $SRC/scripts/probe-agent-readiness.sh ]]; then
  run_fixture agent-readiness env COLLOQUY_AGENT_CLI="$BIN" bash "$SRC/scripts/probe-agent-readiness.sh"
else
  bad "artifact ships scripts/probe-agent-readiness.sh"
fi

if [[ -f $SRC/scripts/regression-hostile.sh ]]; then
  run_fixture regression-hostile bash "$SRC/scripts/regression-hostile.sh"
else
  bad "artifact ships scripts/regression-hostile.sh"
fi

step "6. agent adoption assets (AC9/AC10/AC11)"

if [[ -d $SRC/agent-assets ]]; then
  ok "artifact ships agent-assets/"
  [[ -f $SRC/agent-assets/skills/colloquy/SKILL.md ]] \
    && ok "canonical portable skill present" \
    || bad "canonical portable skill present"
else
  bad "artifact ships agent-assets/" "absent"
fi

for adapter in codex claude agy; do
  if [[ -d $SRC/hooks/$adapter ]] \
     && find "$SRC/hooks/$adapter" -type f -print -quit | grep -q .; then
    ok "opt-in adapter present: $adapter" "hooks/$adapter/"
  else
    bad "opt-in adapter present: $adapter" "expected hooks/$adapter/"
  fi
done

for plugin_file in .claude-plugin/marketplace.json colloquy/.claude-plugin/plugin.json \
  colloquy/hooks/hooks.json colloquy/hooks/lens.js \
  colloquy/runtime/hooks/claude/colloquy-claude-hook colloquy/runtime/hooks/colloquy-hook-render \
  colloquy/runtime/hooks/colloquy-hook-adapter; do
  [[ -f "$SRC/dist/claude-plugin/$plugin_file" ]] \
    && ok "plugin ships: $plugin_file" || bad "plugin ships: $plugin_file"
  [[ -f "$PREFIX/share/colloquy-agent-assets/claude-plugin/$plugin_file" ]] \
    && ok "plugin installed: $plugin_file" || bad "plugin installed: $plugin_file"
done

if [[ -d $SRC/hooks ]]; then
  vi_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
  if [[ -f $vi_root/scripts/private-terms.sh ]]; then
    # shellcheck source=private-terms.sh
    . "$vi_root/scripts/private-terms.sh"
    private_terms_control "$WORK/pt-control" \
      && ok "private-terms control: planted term, home path and port are caught" \
      || bad "private-terms control: planted term, home path and port are caught"
    private_terms_init "$vi_root" verify-install || bad "private-terms file usable" "$PRIVATE_TERMS_FILE"
    pt_st=0
    owner_scan -r --exclude=conformance.sh -- "$SRC/hooks" \
      >"$WORK/hooks-owner.log" 2>&1 || pt_st=$?
    if [[ $pt_st == 0 ]]; then
      ok "adapter tree free of owner paths and fleet topology"
    else
      bad "adapter tree free of owner paths and fleet topology" \
          "scan status $pt_st: $(tr '\n' ' ' <"$WORK/hooks-owner.log" | cut -c1-300)"
    fi
  else
    bad "adapter tree free of owner paths and fleet topology" \
        "loader absent: $vi_root/scripts/private-terms.sh"
  fi
fi

if [[ -d $SRC/agent-assets ]]; then
  [[ -f $PREFIX/share/colloquy-agent-assets/skills/colloquy/SKILL.md ]] \
    && ok "skill installed under \$PREFIX/share/colloquy-agent-assets/" \
    || bad "skill installed under \$PREFIX/share/colloquy-agent-assets/"
fi
if grep -qx './share/colloquy' "$WORK/prefix.after-install"; then
  bad "install did not create \$PREFIX/share/colloquy (the default state dir)" "it exists"
else
  ok "install did not create \$PREFIX/share/colloquy (the default state dir)"
fi

if [[ -d $SRC/hooks ]]; then
  ok "artifact ships hooks/ (shared adapter renderer)"
  [[ -f $SRC/hooks/conformance.sh ]] \
    && run_fixture hook-conformance bash "$SRC/hooks/conformance.sh" \
    || bad "hooks/conformance.sh present"
else
  bad "artifact ships hooks/ (shared adapter renderer)"
fi

HOOKS_DIR="$PREFIX/libexec/colloquy/hooks"
HH="$WORK/hook-home"
mkdir -p "$HH"
hook_paths() {
  python3 - "$1" <<'PY'
import json, re, shlex, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
if path.endswith(".toml"):
    m = re.search(r'command = ("(?:[^"\\]|\\.)*")', text)
    cmds = [json.loads(m.group(1))] if m else []
else:
    d = json.loads(text)
    if "hooks" in d:
        cmds = [e["hooks"][0]["command"] for e in d["hooks"]["SessionStart"]]
    else:
        cmds = [d["colloquy"]["PreInvocation"][0]["command"]]
argv = shlex.split(cmds[0], comments=True) if cmds else []
print(argv[argv.index("--colloquy") + 1] if "--colloquy" in argv else "")
print(argv[0].removeprefix("COLLOQUY_PYTHON=") if argv and argv[0].startswith("COLLOQUY_PYTHON=") else "")
PY
}
HOOK_PYTHON=$("$PREFIX/bin/colloquy" --resolve-python)
hook_env() {
  env -i PATH="$PREFIX/bin:/usr/bin:/bin" HOME="$HH" TMPDIR="$WORK" \
    COLLOQUY_PYTHON="$HOOK_PYTHON" "$@"
}
for host in claude codex agy; do
  case $host in
    claude) target="$HH/claude/settings.json"
            hook_env "$HOOKS_DIR/claude/install.sh" install --settings "$target" \
              --home "$FIX/state" --state-dir "$HH/claude-state" ;;
    codex)  target="$HH/codex/config.toml"
            hook_env "$HOOKS_DIR/codex/colloquy-codex-install" install --codex-home "$HH/codex" \
              --home "$FIX/state" ;;
    agy)    target="$HH/agy/.agents/hooks.json"
            hook_env "$HOOKS_DIR/agy/colloquy-agy-install" install --workspace "$HH/agy" \
              --home "$FIX/state" ;;
  esac >"$WORK/hook-install-$host.log" 2>&1
  baked=""
  pinned=""
  if [[ -f $target ]]; then
    { IFS= read -r baked; IFS= read -r pinned; } < <(hook_paths "$target" 2>/dev/null)
  fi
  case $baked in
    /*) [[ -x $baked ]] && ok "$host installer bakes an absolute colloquy path" "$baked" \
          || bad "$host installer bakes an absolute colloquy path" "$baked is not executable" ;;
    *)  bad "$host installer bakes an absolute colloquy path" "got '${baked:-no --colloquy}' (see $WORK/hook-install-$host.log)" ;;
  esac
  if [[ $pinned == /* && $pinned == "$HOOK_PYTHON" ]]; then
    ok "$host installer pins the selected interpreter"
  else
    bad "$host installer pins the selected interpreter" "got '$pinned'"
  fi
done
claude_cmd=""
[[ -f $HH/claude/settings.json ]] && claude_cmd=$(python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(d["hooks"]["SessionStart"][0]["hooks"][0]["command"])' "$HH/claude/settings.json" 2>/dev/null)
claude_out=$(printf '{"hook_event_name":"SessionStart","session_id":"verify-install","cwd":"/","transcript_path":""}' \
  | env -i PATH=/usr/bin:/bin HOME="$HH" TMPDIR="$WORK" sh -c "$claude_cmd" 2>"$WORK/hook-claude.err")
claude_context=$(printf '%s' "$claude_out" | python3 -c 'import json,sys; d=json.load(sys.stdin)["hookSpecificOutput"]; assert d["hookEventName"]=="SessionStart"; sys.stdout.write(d["additionalContext"])' 2>/dev/null || true)
if [[ -n $claude_cmd ]] && grep -q '^\[colloquy\]' <<<"$claude_context" && ! grep -qi 'unavailable' <<<"$claude_context"; then
  ok "installed Claude hook orients under PATH=/usr/bin:/bin"
else
  bad "installed Claude hook orients under PATH=/usr/bin:/bin" "$(head -2 <<<"$claude_out" | tr '\n' ' ')"
fi
if "$HOOKS_DIR/claude/install.sh" --help | grep -qE '^[[:space:]]*set -[a-z]'; then
  bad "claude install.sh --help ends in help text, not shell code" "$("$HOOKS_DIR/claude/install.sh" --help | grep -E '^[[:space:]]*set -' | head -1)"
else
  ok "claude install.sh --help ends in help text, not shell code"
fi
hook_env "$HOOKS_DIR/claude/install.sh" uninstall --settings "$HH/claude/settings.json" >/dev/null 2>&1
hook_env "$HOOKS_DIR/codex/colloquy-codex-install" --codex-home "$HH/codex" --uninstall >/dev/null 2>&1
hook_env "$HOOKS_DIR/agy/colloquy-agy-install" --workspace "$HH/agy" --uninstall >/dev/null 2>&1
leftover=$(cd "$HH" && find . -type f -name '*.json' -o -type f -name '*.toml' | LC_ALL=C sort | tr '\n' ' ')
if [[ -z $leftover ]]; then
  ok "hook uninstall deletes the config files its install created"
else
  bad "hook uninstall deletes the config files its install created" "left: $leftover"
fi

step "7. uninstall leaves the machine as it was"

if command -v make >/dev/null 2>&1; then
  if (cd "$SRC" && make uninstall PREFIX="$PREFIX") >"$WORK/uninstall.log" 2>&1; then
    ok "make uninstall PREFIX=$PREFIX"
  else
    bad "make uninstall PREFIX=$PREFIX" "see $WORK/uninstall.log"
  fi
fi

listing "$PREFIX" "$WORK/prefix.after-uninstall"

if diff -u "$WORK/prefix.before" "$WORK/prefix.after-uninstall" >"$WORK/prefix.diff" 2>&1; then
  ok "prefix listing is byte-identical to before install"
else
  bad "prefix listing is byte-identical to before install" "see $WORK/prefix.diff"
  sed 's/^/       /' "$WORK/prefix.diff" >&2
fi

for leftover in bin/colloquy libexec/colloquy share/doc/colloquy; do
  if [[ -e $PREFIX/$leftover ]]; then
    bad "uninstall removed $leftover" "still present"
  else
    ok "uninstall removed $leftover"
  fi
done

LIVE_STATE_AFTER=$(dir_hash "$LIVE_STATE")
LIVE_CONFIG_AFTER=$(dir_hash "$LIVE_CONFIG")
if [[ -f $LIVE_STATE/messages.db ]]; then
  leak=$(python3 - "$LIVE_STATE/messages.db" <<'LEAKPY'
import sqlite3, sys
try:
    con = sqlite3.connect("file:%s?mode=ro" % sys.argv[1], uri=True)
    n = con.execute(
        "SELECT count(*) FROM messages WHERE sender = ? OR room LIKE ?",
        ("verify-install", "%verify-install%"),
    ).fetchone()[0]
    n += con.execute(
        "SELECT count(*) FROM agents WHERE handle = ?", ("verify-install",)
    ).fetchone()[0]
    print(n)
except Exception as exc:  # an unreadable live store is not a leak
    print("UNREADABLE: %s" % exc)
LEAKPY
)
  case $leak in
    0)  ok "no fixture traffic reached the live store" ;;
    UNREADABLE*) note "live store not readable for the leak check ($leak)" ;;
    *)  bad "no fixture traffic reached the live store" "$leak fixture row(s) FOUND" ;;
  esac
else
  ok "no fixture traffic reached the live store" "live store absent"
fi

if (( HOST_CLEAN )); then
  assert_eq "live state directory byte-identical" "$LIVE_STATE_BEFORE" "$LIVE_STATE_AFTER"
  assert_eq "live config directory byte-identical" "$LIVE_CONFIG_BEFORE" "$LIVE_CONFIG_AFTER"
else
  if [[ $LIVE_STATE_BEFORE == "$LIVE_STATE_AFTER" ]]; then
    note "live state hash unchanged (host not clean; recorded, not asserted)"
  else
    note "live state hash MOVED under ambient traffic — expected on a live host;"
    note "  the leak assertion above is what proves this run was not the cause"
  fi
  if [[ $LIVE_CONFIG_BEFORE == "$LIVE_CONFIG_AFTER" ]]; then
    note "live config hash unchanged (host not clean; recorded, not asserted)"
  else
    note "live config hash moved (host not clean; recorded, not asserted)"
  fi
fi

if [[ -f $FIX/state/messages.db ]]; then
  ok "uninstall did NOT delete the store (deletion stays a separate action)"
else
  bad "uninstall did NOT delete the store (deletion stays a separate action)"
fi

if [[ -f $SRC/docs/install.md ]] \
   && grep -qi 'separate' "$SRC/docs/install.md" \
   && grep -q 'rm -rf' "$SRC/docs/install.md"; then
  ok "docs name state deletion as a separate deliberate action"
else
  bad "docs name state deletion as a separate deliberate action"
fi

step "8. uninstall keeps state at the DEFAULT prefix and DEFAULT state path"

# Every check above points COLLOQUY_DB at a fixture, which never exercises
# the default prefix: with PREFIX=$HOME/.local, $PREFIX/share/colloquy IS
# the default state directory, so an `rm -rf` of it would delete the real
# database. This probe runs that case for real — throwaway HOME under
# $TMPDIR, no COLLOQUY_DB / COLLOQUY_HOME / XDG_* override, the artifact's
# own Makefile — and holds db, -wal, -shm and config to sha256 identity
# across install + uninstall.
if ! command -v make >/dev/null 2>&1; then
  bad "default-prefix uninstall keeps state" "make not available"
elif [[ ! -f $SRC/scripts/probe-uninstall-state.sh ]]; then
  bad "artifact ships scripts/probe-uninstall-state.sh"
elif bash "$SRC/scripts/probe-uninstall-state.sh" --src "$SRC" >"$WORK/uninstall-state.log" 2>&1; then
  ok "default-prefix uninstall keeps state" "$(tail -1 "$WORK/uninstall-state.log")"
else
  bad "default-prefix uninstall keeps state" "see below"
  sed 's/^/       /' "$WORK/uninstall-state.log" >&2
fi

step "SUMMARY"

printf '  artifact:   %s (%s)\n' "$(basename "$TARBALL")" "$ARTIFACT_VERSION"
printf '  prefix:     %s%s\n' "$PREFIX" "$( ((OWN_PREFIX)) && printf ' (temporary)' )"
printf '  host:       %s %s\n' "$(uname -s)" "$(uname -m)"
printf '  checks:     %d\n' "$checks"
printf '  failed:     %d\n' "$failures"

if (( failures )); then
  printf '\n  NOT MET:\n'
  for name in "${FAILED_NAMES[@]}"; do printf '    - %s\n' "$name"; done
  printf '\nverify-install: FAIL (%d of %d checks)\n' "$failures" "$checks" >&2
  exit 1
fi

printf '\nverify-install: OK — clean install, use, serve, and uninstall verified (%d checks)\n' "$checks"
