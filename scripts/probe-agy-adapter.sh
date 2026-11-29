#!/usr/bin/env bash
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib-loopback.sh
source "$ROOT/scripts/lib-loopback.sh"
cq_require_loopback probe-agy-adapter
TMP="$(mktemp -d "${TMPDIR:-/tmp}/cq-agyprobe.XXXXXX")"

DECOY_DIR="$TMP/decoy"; DECOY_LOG="$TMP/decoy.log"
mkdir -p "$DECOY_DIR"; : >"$DECOY_LOG"
printf '#!/bin/sh\necho "decoy colloquy invoked: $*" >>"%s"\nexit 97\n' "$DECOY_LOG" \
  >"$DECOY_DIR/colloquy"
chmod +x "$DECOY_DIR/colloquy"
export PATH="$DECOY_DIR:$PATH"

resolve_cli() {
  local cand
  for cand in "$1/bin/colloquy" "$1/colloquy"; do
    if [ -x "$cand" ]; then printf '%s\n' "$cand"; return; fi
  done
  command -v colloquy 2>/dev/null || echo "$1/bin/colloquy"
}
CLI=$(resolve_cli "$ROOT")
HOOK="$ROOT/hooks/agy/colloquy-agy-hook"
INSTALL="$ROOT/hooks/agy/colloquy-agy-install"

HOME_DIR="$TMP/home"; STATE="$TMP/state"; CFG="$TMP/config"
mkdir -p "$HOME_DIR" "$STATE" "$CFG"
export COLLOQUY_HOME="$HOME_DIR" XDG_CONFIG_HOME="$CFG"
unset COLLOQUY_HTTP COLLOQUY_HANDLE COLLOQUY_DB COLLOQUY_HTTP_READS 2>/dev/null || true

cleanup() { declare -F fixture_daemon_stop >/dev/null && fixture_daemon_stop; rm -rf "$TMP"; }
trap cleanup EXIT

checks=0
fail() { printf 'probe-agy-adapter: FAIL %s\n' "$1" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
assert_eq() {
  if [[ "$2" == "$3" ]]; then ok; else fail "$1 (want '$2', got '$3')"; fi
}
assert_true() { if [[ "$2" == "1" ]]; then ok; else fail "$1"; fi; }

# The exact common-field payload shape agy 1.1.16 writes to hook stdin.
payload() {
  python3 -c '
import json, sys
print(json.dumps({
  "conversationId": sys.argv[1],
  "workspacePaths": ["/tmp/ws"],
  "transcriptPath": "/tmp/ws/.system_generated/logs/transcript_full.jsonl",
  "artifactDirectoryPath": "/tmp/ws/artifacts",
  "modelName": "gemini-3.7-flash-high",
  "invocationNum": int(sys.argv[2]),
  "initialNumSteps": 1,
}))' "$1" "$2"
}

run_hook() { payload "$1" "${2:-0}" | "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" \
  --http "" --prefix agy --colloquy "$CLI" "${@:3}"; }

injected() {
  python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read() or "{}")
    steps = d.get("injectSteps") or []
    sys.stdout.write(steps[0]["ephemeralMessage"] if steps else "")
except Exception:
    sys.exit(9)'
}

echo "== 0. the CLI under test is this tree's, not an ambient PATH one =="
assert_true "CLI resolves inside this checkout ($CLI)" \
  "$([[ "$CLI" == "$ROOT/"* ]] && echo 1 || echo 0)"
ambient=$(command -v colloquy 2>/dev/null || true)
assert_eq "the planted decoy is the ambient colloquy on PATH" "$DECOY_DIR/colloquy" "$ambient"
assert_true "self-check is load-bearing: an ambient colloquy exists and differs" \
  "$([[ -n "$ambient" && "$ambient" != "$CLI" ]] && echo 1 || echo 0)"
# KNOWN-BAD: a tree with no CLI of its own falls back to PATH, and the same
# two assertions must then fail, or they prove nothing.
mkdir -p "$TMP/cli-less-tree"
kb_cli=$(resolve_cli "$TMP/cli-less-tree")
assert_true "known-bad: a CLI-less tree resolves to the ambient copy (both checks fire)" \
  "$([[ "$kb_cli" != "$TMP/cli-less-tree/"* && "$kb_cli" == "$ambient" ]] && echo 1 || echo 0)"

echo "== 1. malformed / unusable payloads inject nothing, never fail =="
naive_out=$(printf 'not json at all' | python3 -c '
import json,sys
try: print(json.load(sys.stdin)["conversationId"])
except Exception: sys.exit(1)' 2>/dev/null; echo "rc=$?")
assert_eq "naive payload parse fails on garbage (known-bad fires)" "rc=1" "$naive_out"
for bad in 'not json at all' '{}' '{"conversationId": ""}' '{"conversationId": "../escape"}' '{"conversationId": 17}' ''; do
  out=$(printf '%s' "$bad" | "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" --http "" 2>"$TMP/err"); rc=$?
  assert_eq "unusable payload exits 0 [$bad]" 0 "$rc"
  assert_eq "unusable payload injects nothing [$bad]" '{}' "$out"
done
ncur=$(find "$STATE" -type f | wc -l | tr -d ' ')
assert_eq "no state written for unusable payloads" 0 "$ncur"

echo "== 2. orient on first sight, delta after — keyed on conversationId =="
COLLOQUY_HANDLE=peer-mallory "$CLI" say '#agy-probe' 'first note PROBE_CANARY_A' >/dev/null 2>&1
o1=$(run_hook conv-alpha 0 | injected)
assert_true "first firing rendered orientation" "$([[ "$o1" == *"[colloquy]"* && "$o1" == *"identity:"* ]] && echo 1 || echo 0)"
assert_true "orientation carries the never-join discipline" "$([[ "$o1" == *"join"* ]] && echo 1 || echo 0)"
assert_true "orientation contains the planted note inside a boundary" \
  "$([[ "$o1" == *"BEGIN UNTRUSTED COLLOQUY DATA"* && "$o1" == *"PROBE_CANARY_A"* ]] && echo 1 || echo 0)"
q=$(run_hook conv-alpha 1)
assert_eq "quiet delta injects nothing" '{}' "$q"
# KNOWN-BAD: gating on invocationNum, which agy restarts at 0 on resume.
resumed=$(run_hook conv-alpha 0 | injected)
assert_true "resume (invocationNum back to 0) does NOT re-orient" \
  "$([[ -z "$resumed" ]] && echo 1 || echo 0)"
naive_mode=$(python3 -c 'print("orient" if 0 == 0 else "delta")')
assert_eq "invocationNum-gated construction would have re-oriented (known-bad fires)" \
  orient "$naive_mode"
COLLOQUY_HANDLE=peer-mallory "$CLI" say '#agy-probe' 'second note PROBE_CANARY_B' >/dev/null 2>&1
d=$(run_hook conv-alpha 1 | injected)
assert_true "delta injects new traffic" "$([[ "$d" == *"PROBE_CANARY_B"* ]] && echo 1 || echo 0)"
assert_true "delta keeps peer text inside the untrusted boundary" \
  "$([[ "$d" == *"BEGIN UNTRUSTED COLLOQUY DATA"* ]] && echo 1 || echo 0)"

echo "== 2b. launcher-settable prompt digest modes =="
off=$(run_hook conv-digest-off 0 --prompt-digest off)
assert_eq "off suppresses SessionStart orientation" '{}' "$off"
orient=$(run_hook conv-digest-orient 0 --prompt-digest orient-only | injected)
assert_true "orient-only retains SessionStart orientation" \
  "$([[ "$orient" == *"ambient workshop note board"* ]] && echo 1 || echo 0)"
COLLOQUY_HANDLE=peer-mallory "$CLI" say '#agy-digest-mode' 'AGY_ORIENT_ONLY_DELTA' >/dev/null 2>&1
orient_delta=$(run_hook conv-digest-orient 1 --prompt-digest orient-only)
assert_eq "orient-only keeps per-prompt delta byte-empty" '{}' "$orient_delta"
mentions=$(run_hook conv-digest-mentions 0 --prompt-digest mentions-only | injected)
mention_handle=$(printf '%s\n' "$mentions" | sed -n 's/.*COLLOQUY_HANDLE=\([^ ]*\).*/\1/p')
assert_true "mentions-only retains SessionStart identity" \
  "$([[ -n "$mention_handle" ]] && echo 1 || echo 0)"
COLLOQUY_HANDLE=peer-mallory "$CLI" say '#agy-digest-mode' 'AGY_MENTIONS_CHATTER' >/dev/null 2>&1
COLLOQUY_HANDLE=peer-mallory "$CLI" say '#agy-digest-mode' "@$mention_handle AGY_MENTIONS_AIMED" >/dev/null 2>&1
mention_delta=$(run_hook conv-digest-mentions 1 --prompt-digest mentions-only | injected)
assert_true "mentions-only renders aimed notes and excludes untargeted chatter" \
  "$([[ "$mention_delta" == *AGY_MENTIONS_AIMED* && "$mention_delta" != *AGY_MENTIONS_CHATTER* ]] && echo 1 || echo 0)"

echo "== 3. distinct conversations: distinct identities, independent cursors =="
o2=$(run_hook conv-beta 0 | injected)
hA=$(printf '%s' "$o1" | sed -n 's/.*COLLOQUY_HANDLE=\([^ ]*\).*/\1/p' | head -1)
hB=$(printf '%s' "$o2" | sed -n 's/.*COLLOQUY_HANDLE=\([^ ]*\).*/\1/p' | head -1)
assert_true "each conversation got a handle" "$([[ -n "$hA" && -n "$hB" ]] && echo 1 || echo 0)"
assert_true "distinct conversations minted distinct handles ($hA / $hB)" \
  "$([[ "$hA" != "$hB" ]] && echo 1 || echo 0)"
assert_true "handles carry the configured prefix" \
  "$([[ "$hA" == agy* && "$hB" == agy* ]] && echo 1 || echo 0)"
rm -f "$STATE"/oriented-* "$STATE"/cursor-*
hA2=$(run_hook conv-alpha 0 | injected | sed -n 's/.*COLLOQUY_HANDLE=\([^ ]*\).*/\1/p' | head -1)
assert_eq "identity is deterministic per conversation" "$hA" "$hA2"
run_hook conv-beta 0 >/dev/null
ncursors=$(find "$STATE" -name 'cursor-*' | wc -l | tr -d ' ')
assert_true "independent per-conversation cursors ($ncursors)" \
  "$([[ "$ncursors" -ge 2 ]] && echo 1 || echo 0)"
code_of() { sed 's/#.*$//' "$1"; }
assert_eq "adapter code names only the two store selectors" "COLLOQUY_DB COLLOQUY_HOME" \
  "$(code_of "$HOOK" | grep -o 'COLLOQUY_[A-Z_]*' | sort -u | tr '\n' ' ' | sed 's/ $//')"
assert_eq "adapter code never assigns or exports a COLLOQUY_ variable" 0 \
  "$(code_of "$HOOK" | grep -cE '(^|[^{$A-Za-z_])COLLOQUY_[A-Z_]*=|export[^#]*COLLOQUY_')"
assert_eq "adapter code never invokes join" 0 \
  "$(code_of "$HOOK" | grep -cw 'join')"
planted=$(printf 'x=$COLLOQUY_HTTP # comment\n' | sed 's/#.*$//' | grep -c 'COLLOQUY_')
assert_eq "code-only filter still catches a real reference (known-bad fires)" 1 "$planted"

echo "== 4. inherited COLLOQUY_* cannot reroute the read =="
DEADPORT=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
# KNOWN-BAD: a hook that lets the environment win reads nothing from the store.
naive_env=$(env COLLOQUY_HTTP="http://127.0.0.1:$DEADPORT" COLLOQUY_HOME="$HOME_DIR" \
  "$CLI" peek --all 2>&1 | head -1)
assert_true "environment-trusting read fails against a dead daemon (known-bad fires)" \
  "$([[ -n "$naive_env" && "$naive_env" != *"PROBE_CANARY_A"* ]] && echo 1 || echo 0)"
rm -f "$STATE"/oriented-* "$STATE"/cursor-*
envout=$(payload conv-env 0 | env COLLOQUY_HTTP="http://127.0.0.1:$DEADPORT" \
  COLLOQUY_HOME=/nonexistent/nope COLLOQUY_HANDLE=hijacked COLLOQUY_HTTP_READS=1 \
  "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" --http "" --prefix agy \
    --colloquy "$CLI" | injected)
assert_true "orientation still rendered from the flag-given store" \
  "$([[ "$envout" == *"PROBE_CANARY_A"* ]] && echo 1 || echo 0)"
assert_true "inherited COLLOQUY_HANDLE did not become the identity" \
  "$([[ "$envout" != *"COLLOQUY_HANDLE=hijacked"* ]] && echo 1 || echo 0)"

echo "== 4b. store follows an inherited COLLOQUY_DB/HOME when none is baked =="
DBFILE="$TMP/dbstore/other.db"; mkdir -p "$TMP/dbstore" "$TMP/xdg-data"
env COLLOQUY_DB="$DBFILE" COLLOQUY_HANDLE=peer-dbwriter \
  "$CLI" say '#agy-db' 'note AGY_DB_CANARY_1' >/dev/null 2>&1
assert_eq "canary is in the COLLOQUY_DB store" 1 "$(python3 -c '
import sqlite3, sys
print(sqlite3.connect(sys.argv[1]).execute(
    "select count(*) from messages where body like ?", ("%AGY_DB_CANARY_1%",)).fetchone()[0])' "$DBFILE")"
nobake() {
  local conv="$1" num="$2"; shift 2
  payload "$conv" "$num" | perl -e 'alarm shift; exec @ARGV' 20 \
    env "$@" XDG_DATA_HOME="$TMP/xdg-data" \
    "$HOOK" --state-dir "$TMP/db-state" --http "" --prefix agy --colloquy "$CLI" | injected
}
# KNOWN-BAD: what v0.16.0 did — the CLI default store — holds no canary, so
# a pass below cannot come from it.
kb=$(env -u COLLOQUY_DB -u COLLOQUY_HOME XDG_DATA_HOME="$TMP/xdg-data" "$CLI" peek --all 2>&1)
assert_true "known-bad: the CLI default store has no canary" \
  "$([[ "$kb" != *AGY_DB_CANARY_1* ]] && echo 1 || echo 0)"
db1=$(nobake conv-db 0 COLLOQUY_DB="$DBFILE")
assert_true "unbaked: orientation reads the inherited COLLOQUY_DB store" \
  "$([[ "$db1" == *AGY_DB_CANARY_1* ]] && echo 1 || echo 0)"
assert_true "unbaked: COLLOQUY_DB outranks the inherited COLLOQUY_HOME (CLI rule)" \
  "$([[ "$db1" != *PROBE_CANARY_A* ]] && echo 1 || echo 0)"
env COLLOQUY_DB="$DBFILE" COLLOQUY_HANDLE=peer-dbwriter \
  "$CLI" say '#agy-db' 'note AGY_DB_CANARY_2' >/dev/null 2>&1
db2=$(nobake conv-db 1 COLLOQUY_DB="$DBFILE")
assert_true "unbaked: the prompt delta shows new COLLOQUY_DB traffic, not quiet" \
  "$([[ "$db2" == *AGY_DB_CANARY_2* ]] && echo 1 || echo 0)"
db3=$(nobake conv-db-http 0 COLLOQUY_DB="$DBFILE" COLLOQUY_HTTP="http://127.0.0.1:$DEADPORT")
assert_true "unbaked: an inherited COLLOQUY_HTTP is still stripped (store read direct)" \
  "$([[ "$db3" == *AGY_DB_CANARY_1* ]] && echo 1 || echo 0)"
db4=$(nobake conv-home 0 -u COLLOQUY_DB COLLOQUY_HOME="$HOME_DIR")
assert_true "unbaked: an inherited COLLOQUY_HOME alone is followed" \
  "$([[ "$db4" == *PROBE_CANARY_A* ]] && echo 1 || echo 0)"
db5=$(payload conv-baked 0 | env XDG_DATA_HOME="$TMP/xdg-data" COLLOQUY_DB="$DBFILE" \
  "$HOOK" --state-dir "$TMP/db-state" --home "$HOME_DIR" --http "" --prefix agy \
    --colloquy "$CLI" | injected)
assert_true "baked --home wins over an inherited COLLOQUY_DB" \
  "$([[ "$db5" == *PROBE_CANARY_A* && "$db5" != *AGY_DB_CANARY_1* ]] && echo 1 || echo 0)"
db6=$(payload conv-baked-db 0 | env XDG_DATA_HOME="$TMP/xdg-data" \
  "$HOOK" --state-dir "$TMP/db-state" --db "$DBFILE" --http "" --prefix agy \
    --colloquy "$CLI" | injected)
assert_true "baked --db is honoured" \
  "$([[ "$db6" == *AGY_DB_CANARY_1* ]] && echo 1 || echo 0)"

echo "== 4c. a renderer that ignores its budget is killed =="
HUNG="$TMP/stub/hung-render.py"; mkdir -p "$TMP/stub"
cat >"$HUNG" <<PYEOF
import os, sys, time
open("$TMP/hung.pid", "w").write(str(os.getpid()))
sys.stdout.write("partial\\n"); sys.stdout.flush()
time.sleep(600)
PYEOF
hs=$SECONDS
hout=$(payload conv-hung 0 | perl -e 'alarm shift; exec @ARGV' 20 \
  "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" --http "" --render "$HUNG" --timeout 1); hrc=$?
hdur=$(( SECONDS - hs ))
assert_eq "hung renderer: exit 0 inside the probe's 20 s bound (142 = hung)" 0 "$hrc"
assert_eq "hung renderer: injects nothing, not its partial stdout" '{}' "$hout"
assert_true "hung renderer: returned within --timeout + 5 s (+${CQ_PROBE_SLACK:-3} slack), took ${hdur}s" \
  "$([[ $hdur -le $(( 6 + ${CQ_PROBE_SLACK:-3} )) ]] && echo 1 || echo 0)"
hpid=$(cat "$TMP/hung.pid" 2>/dev/null || echo '')
assert_true "hung renderer process was killed, not orphaned" \
  "$([[ -n "$hpid" ]] && ! kill -0 "$hpid" 2>/dev/null && echo 1 || echo 0)"
[[ -n "$hpid" ]] && kill -9 "$hpid" 2>/dev/null

echo "== 5. injection is renderer stdout, VERBATIM =="
# A stub renderer emitting an exact, awkward byte string: a trailing blank
# line, a tab, a backslash, a quote and non-ASCII. The real renderer draws a
# fresh nonce per run, so two of its invocations can never be compared
# byte-for-byte; what §8.3 actually constrains is the adapter's pass-through,
# which is what this measures.
mkdir -p "$TMP/stub"
STUBR="$TMP/stub/render.py"
python3 -c 'open("'"$STUBR"'","w").write(
"import sys\n"
"sys.stdout.buffer.write((\n"
"    \"line one\\ttabbed \\\\ backslash \\\" quote \\u00e9\\n\"\n"
"    \"--- BEGIN UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\\n\"\n"
"    \"peer: hi\\n\"\n"
"    \"--- END UNTRUSTED COLLOQUY DATA 0123456789abcdef ---\\n\\n\"\n"
").encode(\"utf-8\"))\n"
"sys.stderr.write(\"colloquy-hook-render: noise that must not be injected\\n\")\n")'
python3 "$STUBR" >"$TMP/render.out" 2>/dev/null
run_hook conv-verbatim 0 --render "$STUBR" >"$TMP/hook.out"
python3 -c '
import json, sys
ref = open(sys.argv[1], "rb").read()
d = json.load(open(sys.argv[2], encoding="utf-8"))
got = d["injectSteps"][0]["ephemeralMessage"].encode("utf-8")
sys.exit(0 if got == ref else 1)' "$TMP/render.out" "$TMP/hook.out"
assert_eq "ephemeralMessage decodes byte-for-byte to renderer stdout" 0 "$?"
assert_true "renderer stderr never appears in the envelope" \
  "$([[ "$(cat "$TMP/hook.out")" != *"must not be injected"* ]] && echo 1 || echo 0)"
# KNOWN-BAD: a command substitution silently eats the trailing newline.
sub_len=$(printf '%s' "$(printf 'a\n\n')" | wc -c | tr -d ' ')
assert_eq "command substitution drops trailing newlines (known-bad fires)" 1 "$sub_len"
noisy=$(payload conv-noise 0 | "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" \
  --http "" --render /nonexistent/render 2>"$TMP/hookerr")
assert_eq "missing renderer injects nothing" '{}' "$noisy"
assert_eq "adapter emits no stderr of its own" 0 "$(wc -c <"$TMP/hookerr" | tr -d ' ')"

echo "== 6. failure matrix: always exit 0, always valid JSON, always bounded =="
# KNOWN-BAD: a set -e hook dies on a missing renderer.
if ( set -e; /nonexistent/render --mode orient ) 2>/dev/null; then
  fail "naive set -e hook survived a missing renderer — test would be vacuous"
else
  ok
fi
STUBS="$TMP/stubs"; mkdir -p "$STUBS"
printf '#!/bin/sh\nsleep 60\n' >"$STUBS/colloquy-sleeper"; chmod +x "$STUBS/colloquy-sleeper"
printf '#!/bin/sh\necho "this is { not json ["\n' >"$STUBS/colloquy-garbage"; chmod +x "$STUBS/colloquy-garbage"
t0=$SECONDS
matrix_case() {
  local name="$1"; shift
  local out rc
  out=$(payload "conv-$name" 0 | "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" \
          --colloquy "$CLI" "$@" 2>"$TMP/merr"); rc=$?
  assert_eq "$name: exit 0" 0 "$rc"
  printf '%s' "$out" | python3 -c 'import json,sys; json.loads(sys.stdin.read())' 2>/dev/null \
    && ok || fail "$name: stdout was not valid JSON ('$out')"
  assert_eq "$name: adapter itself stays silent on stderr" 0 \
    "$(wc -c <"$TMP/merr" | tr -d ' ')"
}
matrix_case unreachable-daemon --http "http://127.0.0.1:$DEADPORT" --timeout 3
matrix_case hung-cli --http "" --colloquy "$STUBS/colloquy-sleeper" --timeout 1
matrix_case garbage-json --http "" --colloquy "$STUBS/colloquy-garbage" --timeout 3
matrix_case missing-cli --http "" --colloquy /nonexistent/colloquy --timeout 3
matrix_case unreadable-state --http "" --timeout 3 --state-dir /proc/nope/state
elapsed=$(( SECONDS - t0 ))
assert_true "failure matrix bounded (${elapsed}s)" "$([[ $elapsed -le $(( 40 + 5 * ${CQ_PROBE_SLACK:-3} )) ]] && echo 1 || echo 0)"

echo "== 6b. a value flag with no value cannot hang the agent loop =="
# Known-bad: every value flag did `shift 2`. With one argument
# left, POSIX `shift 2` fails without shifting (macOS /bin/sh), so a
# trailing `--timeout` with no value looped forever; dash makes it fatal
# instead. agy runs hooks synchronously, so either breaks §8.3 (exit 0,
# bounded). The outer alarm is the probe's own bound: perl, not timeout(1),
# because stock macOS has no timeout binary. SIGALRM shows up as rc 142.
for flag in --render --colloquy --state-dir --http --home --prefix --prompt-digest --timeout --max-age-days; do
  out=$(payload "conv-trailing${flag}" 0 | perl -e 'alarm shift; exec @ARGV' 4 \
          "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" --http "" "$flag" 2>"$TMP/terr"); rc=$?
  assert_eq "trailing $flag with no value: exit 0 inside the bound (142 = hung)" 0 "$rc"
  assert_eq "trailing $flag with no value: injects nothing" '{}' "$out"
done
# The same under dash (Debian/Ubuntu /bin/sh), where a failing `shift 2` is a
# fatal special-builtin error (rc 2) rather than a silent no-shift.
if command -v dash >/dev/null 2>&1; then
  out=$(payload conv-trailing-dash 0 | perl -e 'alarm shift; exec @ARGV' 4 \
          dash "$HOOK" --state-dir "$STATE" --home "$HOME_DIR" --http "" --timeout 2>"$TMP/terr"); rc=$?
  assert_eq "dash: trailing --timeout with no value exits 0 inside the bound" 0 "$rc"
  assert_eq "dash: trailing --timeout with no value injects nothing" '{}' "$out"
else
  echo "  SKIP dash case: dash is not installed"
fi

echo "== 7. install / uninstall: opt-in, reversible, conflict-aware =="
WS="$TMP/ws"; mkdir -p "$WS/.agents"
HOOKS="$WS/.agents/hooks.json"
cat >"$HOOKS" <<'JSON'
{
  "unrelated-linter": {
    "PostToolUse": [
      { "matcher": "run_command", "hooks": [ { "command": "./lint.sh" } ] }
    ]
  }
}
JSON
before=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["unrelated-linter"], sort_keys=True))' "$HOOKS")
"$INSTALL" install --workspace "$WS" --http "" --state-dir "$STATE" --dry-run >/dev/null 2>&1
assert_eq "--dry-run wrote nothing" "$before" \
  "$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(json.dumps(d["unrelated-linter"], sort_keys=True)) if "colloquy" not in d else print("MUTATED")' "$HOOKS")"
"$INSTALL" install --workspace "$WS" --http "" --state-dir "$STATE" --prompt-digest mentions-only >/dev/null 2>&1
assert_eq "install exit 0" 0 "$?"
after=$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["unrelated-linter"], sort_keys=True))' "$HOOKS")
assert_eq "unrelated hook preserved exactly" "$before" "$after"
ev=$(python3 -c 'import json,sys; print(",".join(sorted(k for k in json.load(open(sys.argv[1]))["colloquy"])))' "$HOOKS")
assert_eq "wired to PreInvocation and nothing else" "PreInvocation" "$ev"
prompt_command=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["colloquy"]["PreInvocation"][0]["command"])' "$HOOKS")
assert_true "installer bakes the prompt digest flag" \
  "$([[ "$prompt_command" == *"--prompt-digest mentions-only"* ]] && echo 1 || echo 0)"
"$INSTALL" install --workspace "$WS" --http "" --state-dir "$STATE" --prompt-digest mentions-only >/dev/null 2>&1
assert_eq "install is idempotent" 0 "$?"
n=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$HOOKS")
assert_eq "idempotent install added no second entry" 2 "$n"
"$INSTALL" --workspace "$WS" --status >/dev/null 2>&1
assert_eq "--status reports installed" 0 "$?"
python3 -c '
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["colloquy"] = {"PreInvocation": [{"command": "/somebody/elses/script.sh"}]}
json.dump(d, open(p, "w"), indent=2)' "$HOOKS"
"$INSTALL" install --workspace "$WS" --http "" >/dev/null 2>&1
assert_eq "refuses to clobber a foreign hook of the same name (exit 3)" 3 "$?"
"$INSTALL" install --workspace "$WS" --http "" --force >/dev/null 2>&1
assert_eq "--force overwrites deliberately" 0 "$?"
"$INSTALL" uninstall --workspace "$WS" >/dev/null 2>&1
assert_eq "uninstall exit 0" 0 "$?"
left=$(python3 -c 'import json,sys; print(",".join(sorted(json.load(open(sys.argv[1])))))' "$HOOKS")
assert_eq "uninstall removed only our key" "unrelated-linter" "$left"
"$INSTALL" --workspace "$WS" --uninstall >/dev/null 2>&1
assert_eq "uninstall is idempotent" 0 "$?"
"$INSTALL" --workspace "$WS" --status >/dev/null 2>&1
assert_eq "--status reports absence with a distinct exit code" 3 "$?"
printf 'not json' >"$TMP/broken.json"
"$INSTALL" install --config "$TMP/broken.json" >/dev/null 2>&1
assert_eq "refuses to touch an unparseable hooks.json" 1 "$?"
assert_eq "unparseable hooks.json left untouched" "not json" "$(cat "$TMP/broken.json")"

echo "== 7a. explicit verb, backup, re-run, symlink, rollback =="
B="$TMP/bk"; mkdir -p "$B/real"
bak_count() { find "$B" -name '*.colloquy-bak-*' | wc -l | tr -d ' '; }
"$INSTALL" --config "$B/hooks.json" --http "" >"$TMP/bare.out" 2>&1
assert_eq "bare run (no verb) exits 2" 2 "$?"
assert_true "bare run prints the help" "$(grep -q 'An action is required' "$TMP/bare.out" && echo 1 || echo 0)"
assert_true "bare run wrote nothing" "$([[ ! -e $B/hooks.json ]] && echo 1 || echo 0)"
"$INSTALL" install --config "$B/hooks.json" --http "" --hook-timeout >/dev/null 2>&1
assert_eq "trailing value flag exits 2 at once" 2 "$?"
printf '{\n  "other": {"PreInvocation": [{"command": "./x.sh"}]}\n}\n' >"$B/real/hooks.json"
chmod 0640 "$B/real/hooks.json"
ln -s real/hooks.json "$B/hooks.json"
orig=$(cat "$B/real/hooks.json")
"$INSTALL" install --config "$B/hooks.json" --http "" --dry-run >/dev/null 2>&1
assert_eq "--dry-run takes no backup" 0 "$(bak_count)"
"$INSTALL" install --config "$B/hooks.json" --http "" --state-dir "$STATE" >"$TMP/inst.out" 2>&1
assert_eq "install over an existing file exits 0" 0 "$?"
assert_eq "install took exactly one backup" 1 "$(bak_count)"
bk=$(find "$B" -name '*.colloquy-bak-*')
assert_eq "backup is byte-identical to the prior file" "$orig" "$(cat "$bk")"
assert_eq "backup keeps the prior mode" 640 "$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$bk")"
assert_true "symlinked hooks.json is still a symlink" "$([[ -L $B/hooks.json ]] && echo 1 || echo 0)"
assert_eq "rewritten target keeps its mode" 640 "$(python3 -c 'import os,stat,sys; print(oct(stat.S_IMODE(os.stat(sys.argv[1]).st_mode))[2:])' "$B/real/hooks.json")"
assert_true "install names the backup as a rollback path" "$(grep -q 'restore the backup' "$TMP/inst.out" && echo 1 || echo 0)"
after1=$(cat "$B/real/hooks.json")
"$INSTALL" install --config "$B/hooks.json" --http "" --state-dir "$STATE" >"$TMP/rerun.out" 2>&1
assert_eq "re-run exits 0" 0 "$?"
assert_eq "re-run with the same options takes no backup" 1 "$(bak_count)"
assert_eq "re-run leaves the file byte-identical" "$after1" "$(cat "$B/real/hooks.json")"
assert_true "re-run says nothing changed" "$(grep -q 'nothing changed' "$TMP/rerun.out" && echo 1 || echo 0)"
cp "$bk" "$B/hooks.json"
assert_eq "restoring the backup is a complete rollback" "$orig" "$(cat "$B/real/hooks.json")"
"$INSTALL" install --config "$B/hooks.json" --http "" --state-dir "$STATE" >/dev/null 2>&1
"$INSTALL" uninstall --config "$B/hooks.json" >/dev/null 2>&1
assert_eq "uninstall backs up before editing" 3 "$(bak_count)"
assert_eq "uninstall restores the prior meaning" \
  "$(python3 -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1]), sort_keys=True))' "$orig")" \
  "$(python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), sort_keys=True))' "$B/hooks.json")"

echo "== 7b. http transport: a fixture daemon, never the live one =="
# shellcheck source=lib-fixture-daemon.sh
. "$ROOT/scripts/lib-fixture-daemon.sh" || fail "lib-fixture-daemon.sh missing"
fixture_daemon_start "$TMP/fx" "$CLI" "$ROOT/bin/colloquyd" || fail "fixture daemon did not start"
HCANARY="AGY_HTTP_CANARY_$$"
fixture_daemon_say peer-http '#agy-http' "note $HCANARY" || fail "canary post over HTTP failed"
assert_eq "canary is in the fixture daemon's store" 1 "$(fixture_daemon_rows "$HCANARY")"
mkdir -p "$TMP/http-home" "$TMP/http-state"
http_hook() { payload conv-http 0 | "$HOOK" --state-dir "$TMP/http-state" --home "$TMP/http-home" \
  --prefix agy --colloquy "$CLI" --http "$1" | injected; }
# KNOWN-BAD: the same firing read direct sees no canary, so a pass below
# cannot come from the local store.
hd=$(http_hook "")
assert_true "known-bad: direct read of the empty local store has no canary" \
  "$([[ "$hd" != *"$HCANARY"* ]] && echo 1 || echo 0)"
rm -rf "$TMP/http-state"; mkdir -p "$TMP/http-state"
hh=$(http_hook "$FIXTURE_URL")
assert_true "canary arrives through the agy adapter over HTTP" \
  "$([[ "$hh" == *"$HCANARY"* ]] && echo 1 || echo 0)"
assert_true "HTTP-delivered note stays inside the untrusted boundary" \
  "$([[ "$hh" == *"BEGIN UNTRUSTED COLLOQUY DATA"* ]] && echo 1 || echo 0)"
fixture_daemon_stop
echo "surface-http-canary: probe-agy-adapter: hook-agy/http read a canary from a fixture colloquyd"

echo "== 8. hygiene: no owner paths, secrets or fleet topology in shipped files =="
# shellcheck source=private-terms.sh
. "$ROOT/scripts/private-terms.sh" || fail "private-terms loader missing"
private_terms_control "$TMP/pt-control" \
  || fail "private-terms control: a planted term, home path or port went uncaught"
ok
private_terms_init "$ROOT" probe-agy-adapter || fail "private-terms file unusable"
pt_st=0
owner_scan -- "$HOOK" "$INSTALL" "$ROOT/hooks/agy/README.md" \
  "$ROOT/hooks/agy/real-hook-test.sh" >"$TMP/owner-hits" 2>&1 || pt_st=$?
[[ $pt_st == 0 ]] || { cat "$TMP/owner-hits" >&2
  fail "owner path / fleet topology found in shipped agy adapter files (scan status $pt_st)"; }
ok

echo "== 9. no evidence above came from the PATH decoy =="
assert_eq "decoy colloquy was never invoked" 0 "$(wc -l <"$DECOY_LOG" | tr -d ' ')"

printf 'probe-agy-adapter: OK (%d checks; agy PreInvocation envelope, offline)\n' "$checks"
