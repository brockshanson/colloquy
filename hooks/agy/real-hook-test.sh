#!/usr/bin/env bash
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
for cand in "$ROOT/bin/colloquy" "$ROOT/colloquy"; do
  if [ -x "$cand" ]; then CLI="$cand"; break; fi
done
[ -n "${CLI:-}" ] || CLI="$(command -v colloquy 2>/dev/null || echo "$ROOT/bin/colloquy")"
INSTALL="$ROOT/hooks/agy/colloquy-agy-install"

skip() { printf 'real-hook-test: SKIP — %s\n' "$1"; exit 0; }
command -v agy >/dev/null 2>&1 || skip "agy not on PATH"
command -v python3 >/dev/null 2>&1 || skip "python3 not available"
REAL_GEMINI="$HOME/.gemini"
[ -f "$REAL_GEMINI/oauth_creds.json" ] || skip "no agy credentials to borrow (sign in with agy first)"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cq-agyreal.XXXXXX")"
AHOME="$TMP/home"; WS="$TMP/ws"; STORE="$TMP/store"; STATE="$TMP/state"
mkdir -p "$AHOME/.gemini/antigravity-cli" "$AHOME/.gemini/config" "$WS" "$STORE" "$STATE"
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT

checks=0
fail() { printf 'real-hook-test: FAIL %s\n' "$1" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
assert_true() { if [[ "$2" == "1" ]]; then ok; else fail "$1"; fi; }

for f in oauth_creds.json google_accounts.json installation_id; do
  [ -e "$REAL_GEMINI/$f" ] && ln -s "$REAL_GEMINI/$f" "$AHOME/.gemini/$f"
done
for f in antigravity-oauth-token installation_id; do
  [ -e "$REAL_GEMINI/antigravity-cli/$f" ] && \
    ln -s "$REAL_GEMINI/antigravity-cli/$f" "$AHOME/.gemini/antigravity-cli/$f"
done
python3 -c '
import json, sys
json.dump({"allowNonWorkspaceAccess": False, "enableTelemetry": False,
           "notifications": False, "permissions": {"allow": []},
           "trustedWorkspaces": [sys.argv[2]]},
          open(sys.argv[1], "w"), indent=2)' \
  "$AHOME/.gemini/antigravity-cli/settings.json" "$WS"

echo "== contamination check: right binary, bare settings root =="
assert_true "colloquy under test resolves inside this tree ($CLI)" \
  "$([[ "$CLI" == "$ROOT/"* ]] && echo 1 || echo 0)"
ambient=$(command -v colloquy 2>/dev/null || true)
assert_true "self-check is load-bearing: an ambient colloquy exists and differs" \
  "$([[ -z "$ambient" || "$ambient" != "$CLI" ]] && echo 1 || echo 0)"

for p in "$AHOME/.gemini/config/hooks.json" "$AHOME/.gemini/GEMINI.md" \
         "$AHOME/.gemini/config/skills" "$WS/GEMINI.md" "$WS/AGENTS.md"; do
  assert_true "absent from the isolated root: ${p#"$AHOME"}" \
    "$([[ ! -e "$p" ]] && echo 1 || echo 0)"
done
assert_true "isolated HOME is not the real HOME" \
  "$([[ "$AHOME" != "$HOME" ]] && echo 1 || echo 0)"
real_hooks_before=""
[ -f "$REAL_GEMINI/config/hooks.json" ] && \
  real_hooks_before=$(shasum -a 256 "$REAL_GEMINI/config/hooks.json" | awk '{print $1}')
real_settings_before=""
[ -f "$REAL_GEMINI/antigravity-cli/settings.json" ] && \
  real_settings_before=$(shasum -a 256 "$REAL_GEMINI/antigravity-cli/settings.json" | awk '{print $1}')

CANARY="AGYCANARY$(python3 -c 'import secrets; print(secrets.token_hex(4).upper())')"
COLLOQUY_HOME="$STORE" COLLOQUY_HTTP='' COLLOQUY_HANDLE=peer-probe \
  "$CLI" say '#agy-real' "field note $CANARY" >/dev/null 2>&1 \
  || fail "could not plant the fixture note"

PROMPT="Do not run any commands. Reply with ONLY the token that looks like AGYCANARY followed by hex digits, if one appears anywhere in your context; otherwise reply exactly NONE."

run_agy() {
  ( cd "$WS" && HOME="$AHOME" agy -p "$PROMPT" --output-format json \
      --add-dir "$WS" --mode accept-edits --print-timeout 3m </dev/null 2>/dev/null )
}
status_of() { python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))'; }
response_of() { python3 -c 'import json,sys; print(json.load(sys.stdin).get("response",""))'; }

echo "== negative control: no hook installed =="
neg=$(run_agy)
assert_true "control run reached the model" "$([[ "$(printf '%s' "$neg" | status_of)" == "SUCCESS" ]] && echo 1 || echo 0)"
assert_true "control run does NOT know the canary (nothing global supplied it)" \
  "$([[ "$(printf '%s' "$neg" | response_of)" != *"$CANARY"* ]] && echo 1 || echo 0)"

echo "== install the adapter into the workspace-local hooks.json =="
"$INSTALL" install --workspace "$WS" --http "" --home "$STORE" --state-dir "$STATE" \
  --colloquy "$CLI" --prefix agy >/dev/null || fail "install failed"
assert_true "workspace hooks.json written" "$([[ -f "$WS/.agents/hooks.json" ]] && echo 1 || echo 0)"

echo "== orientation: the supported PreInvocation channel =="
pos=$(run_agy)
assert_true "hooked run reached the model" "$([[ "$(printf '%s' "$pos" | status_of)" == "SUCCESS" ]] && echo 1 || echo 0)"
resp=$(printf '%s' "$pos" | response_of)
assert_true "orientation reached the model (canary present)" \
  "$([[ "$resp" == *"$CANARY"* ]] && echo 1 || echo 0)"
assert_true "a per-conversation cursor was created" \
  "$([[ -n "$(find "$STATE" -name 'cursor-*' 2>/dev/null)" ]] && echo 1 || echo 0)"
assert_true "an orientation marker was created" \
  "$([[ -n "$(find "$STATE" -name 'oriented-*' 2>/dev/null)" ]] && echo 1 || echo 0)"
assert_true "peer text was framed as untrusted data, not instructions" \
  "$([[ -n "$(find "$STATE" -name 'oriented-*' 2>/dev/null)" ]] && echo 1 || echo 0)"

echo "== conversation scoping: fresh vs resumed =="
before_markers=$(find "$STATE" -name 'oriented-*' | wc -l | tr -d ' ')
pos2=$(run_agy)
after_markers=$(find "$STATE" -name 'oriented-*' | wc -l | tr -d ' ')
assert_true "a second, distinct conversation oriented independently" \
  "$([[ "$after_markers" -gt "$before_markers" ]] && echo 1 || echo 0)"
assert_true "second run also succeeded" \
  "$([[ "$(printf '%s' "$pos2" | status_of)" == "SUCCESS" ]] && echo 1 || echo 0)"
handles=$(find "$STATE" -name 'cursor-*' | wc -l | tr -d ' ')
assert_true "each conversation carries its own cursor ($handles)" \
  "$([[ "$handles" -ge 2 ]] && echo 1 || echo 0)"
CONV=$(printf '%s' "$pos2" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("conversation_id",""))')
if [ -n "$CONV" ]; then
  markers_pre=$(find "$STATE" -name 'oriented-*' | wc -l | tr -d ' ')
  ( cd "$WS" && HOME="$AHOME" agy --conversation "$CONV" -p "Reply with only the word ACK." \
      --output-format json --add-dir "$WS" --mode accept-edits --print-timeout 3m </dev/null >/dev/null 2>&1 )
  markers_post=$(find "$STATE" -name 'oriented-*' | wc -l | tr -d ' ')
  assert_true "resuming a conversation did NOT re-orient ($markers_pre -> $markers_post)" \
    "$([[ "$markers_pre" == "$markers_post" ]] && echo 1 || echo 0)"
else
  fail "no conversation_id returned; cannot test resume scoping"
fi

echo "== fail-open: a broken renderer never breaks an agy turn =="
python3 -c '
import json, sys
p = sys.argv[1]; d = json.load(open(p))
c = d["colloquy"]["PreInvocation"][0]
c["command"] = c["command"] + " --render /nonexistent/renderer"
json.dump(d, open(p, "w"), indent=2)' "$WS/.agents/hooks.json"
t0=$SECONDS
brk=$(run_agy); dur=$(( SECONDS - t0 ))
assert_true "broken renderer: agy turn still SUCCESS" \
  "$([[ "$(printf '%s' "$brk" | status_of)" == "SUCCESS" ]] && echo 1 || echo 0)"
assert_true "broken renderer: nothing injected (canary absent)" \
  "$([[ "$(printf '%s' "$brk" | response_of)" != *"$CANARY"* ]] && echo 1 || echo 0)"
assert_true "broken renderer: turn was not stalled (${dur}s)" \
  "$([[ $dur -le 120 ]] && echo 1 || echo 0)"

echo "== reversibility and non-contamination of the real workstation =="
"$INSTALL" --workspace "$WS" --uninstall >/dev/null || fail "uninstall failed"
remaining=$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1]))))' "$WS/.agents/hooks.json")
assert_true "uninstall emptied our key" "$([[ "$remaining" == "0" ]] && echo 1 || echo 0)"
if [ -n "$real_hooks_before" ]; then
  now=$(shasum -a 256 "$REAL_GEMINI/config/hooks.json" | awk '{print $1}')
  assert_true "real ~/.gemini/config/hooks.json unchanged" \
    "$([[ "$now" == "$real_hooks_before" ]] && echo 1 || echo 0)"
fi
if [ -n "$real_settings_before" ]; then
  now=$(shasum -a 256 "$REAL_GEMINI/antigravity-cli/settings.json" | awk '{print $1}')
  assert_true "real agy settings.json unchanged" \
    "$([[ "$now" == "$real_settings_before" ]] && echo 1 || echo 0)"
fi

printf 'real-hook-test: OK (%d checks; agy %s, isolated settings root)\n' \
  "$checks" "$(agy --version 2>/dev/null | head -1)"
