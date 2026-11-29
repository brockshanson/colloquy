#!/usr/bin/env bash
set -euo pipefail

for _scan_tool in grep awk sed; do
  command -v "$_scan_tool" >/dev/null 2>&1 \
    || { echo "${0##*/}: missing required tool: $_scan_tool" >&2; exit 2; }
done

scan() {
  local rc=0
  grep "$@" || rc=$?
  if (( rc >= 2 )); then
    echo "${0##*/}: FATAL scan error (grep exit $rc): $*" >&2
    exit 1
  fi
  return "$rc"
}


ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
LAUNCHER="$ROOT/scripts/run-field-exercise.sh"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cq-field-exercise-probe.XXXXXX")
cleanup() { rm -rf "$TMP"; }
trap cleanup EXIT
checks=0

fail() { printf 'probe-field-exercise-launcher: FAIL — %s\n' "$1" >&2; exit 1; }
ok() { checks=$((checks + 1)); }
assert_eq() {
  local label="$1" expected="$2" actual="$3"
  [[ "$actual" == "$expected" ]] || fail "$label (expected $expected, got $actual)"
  ok
}
assert_true() {
  local label="$1"
  shift
  "$@" || fail "$label"
  ok
}

# This is the exact bad construction that let the launcher pass silently:
# the log command, not the missing executable, becomes the group status.
set +e
( fixture_missing_client; printf 'legacy trailing log\n' ) >"$TMP/legacy.out" 2>"$TMP/legacy.err"
legacy_status=$?
set -e
assert_eq 'known-bad masked-status construction exits 0' 0 "$legacy_status"
assert_true 'known-bad construction actually attempted the missing client' \
  scan -q 'fixture_missing_client' "$TMP/legacy.err"

python3 - "$TMP/missing.json" "$ROOT/scripts/probe-field-exercise-launcher.sh" "$TMP/no-client.log" <<'PY'
import json
import sys

path, valid_client, log = sys.argv[1:]
with open(path, "w", encoding="utf-8") as out:
    json.dump({
        "clients": [
            {"name": "missing-agy", "argv": ["fixture_missing_client"]},
            {"name": "would-run", "argv": [valid_client, "--fixture-client"],
             "env": {"FIELD_EXERCISE_LOG": log, "FIELD_EXERCISE_CLIENT": "would-run"}},
        ],
        "observer": {"name": "observer", "argv": [valid_client, "--fixture-observer"],
                     "env": {"FIELD_EXERCISE_LOG": log}},
    }, out)
PY

if [[ "${1:-}" == "--fixture-client" ]]; then
  printf 'client:%s:start\n' "$FIELD_EXERCISE_CLIENT" >>"$FIELD_EXERCISE_LOG"
  sleep "${FIELD_EXERCISE_DELAY:-0}"
  printf 'client:%s:end\n' "$FIELD_EXERCISE_CLIENT" >>"$FIELD_EXERCISE_LOG"
  exit 0
fi
if [[ "${1:-}" == "--fixture-fail" ]]; then
  printf 'client:failure:start\n' >>"$FIELD_EXERCISE_LOG"
  exit 23
fi
if [[ "${1:-}" == "--fixture-observer" ]]; then
  grep -qx 'client:a:end' "$FIELD_EXERCISE_LOG"
  grep -qx 'client:b:end' "$FIELD_EXERCISE_LOG"
  curl -fsS "$COLLOQUY_HTTP/health" >/dev/null
  printf 'observer:audit\n' >>"$FIELD_EXERCISE_LOG"
  exit 0
fi
if [[ "${1:-}" == "--fixture-audit-only" ]]; then
  curl -fsS "$COLLOQUY_HTTP/health" >/dev/null
  printf 'observer:failure-audit\n' >>"$FIELD_EXERCISE_LOG"
  exit 0
fi

set +e
"$LAUNCHER" --spec "$TMP/missing.json" >"$TMP/missing.out" 2>"$TMP/missing.err"
missing_status=$?
set -e
assert_eq 'repaired preflight reports missing client non-zero' 127 "$missing_status"
assert_true 'missing client has an explicit unusable result' \
  jq -e -s 'any(.[]; .event == "client-result" and .client == "missing-agy" and .result == "unusable" and .exit_code == 127)' "$TMP/missing.out" >/dev/null
assert_true 'no client starts when any requested top-level client is unusable' \
  test ! -e "$TMP/no-client.log"

python3 - "$TMP/failing.json" "$ROOT/scripts/probe-field-exercise-launcher.sh" "$TMP/failure.log" <<'PY'
import json
import sys

path, executable, log = sys.argv[1:]
with open(path, "w", encoding="utf-8") as out:
    json.dump({
        "clients": [{"name": "fails", "argv": [executable, "--fixture-fail"],
                     "env": {"FIELD_EXERCISE_LOG": log}}],
        "observer": {"name": "observer", "argv": [executable, "--fixture-audit-only"],
                     "env": {"FIELD_EXERCISE_LOG": log}},
    }, out)
PY

set +e
"$LAUNCHER" --spec "$TMP/failing.json" >"$TMP/failing.out" 2>"$TMP/failing.err"
failing_status=$?
set -e
assert_eq 'runtime client failure propagates past fixture logging' 23 "$failing_status"
assert_true 'runtime client failure has an explicit non-zero result' \
  jq -e -s 'any(.[]; .event == "client-result" and .client == "fails" and .phase == "runtime" and .result == "failed" and .exit_code == 23)' "$TMP/failing.out" >/dev/null
assert_true 'observer audit still finishes while the failing client fixture is live' \
  test "$(tr '\n' ',' <"$TMP/failure.log")" = 'client:failure:start,observer:failure-audit,'

python3 - "$TMP/valid.json" "$ROOT/scripts/probe-field-exercise-launcher.sh" "$TMP/order.log" <<'PY'
import json
import sys

path, executable, log = sys.argv[1:]
client = lambda name, delay: {
    "name": name,
    "argv": [executable, "--fixture-client"],
    "env": {"FIELD_EXERCISE_LOG": log, "FIELD_EXERCISE_CLIENT": name,
            "FIELD_EXERCISE_DELAY": delay},
}
with open(path, "w", encoding="utf-8") as out:
    json.dump({
        "clients": [client("a", "0.1"), client("b", "0.2")],
        "observer": {"name": "observer", "argv": [executable, "--fixture-observer"],
                     "env": {"FIELD_EXERCISE_LOG": log}},
    }, out)
PY

"$LAUNCHER" --keep-fixture --spec "$TMP/valid.json" >"$TMP/valid.out" 2>"$TMP/valid.err"
assert_true 'both corrected clients report passed results' \
  jq -e -s '([.[] | select(.event == "client-result" and .phase == "runtime" and .result == "passed")] | length) == 2' "$TMP/valid.out" >/dev/null
assert_true 'observer audit runs after every client and sees the live fixture daemon' \
  bash -c '[[ "$(tail -n 1 "$1")" == "observer:audit" ]] && grep -qx "client:a:end" "$1" && grep -qx "client:b:end" "$1"' _ "$TMP/order.log"
assert_true 'observer audit reports passed rather than masking a failed client' \
  jq -e -s 'any(.[]; .event == "observer-audit" and .phase == "runtime" and .result == "passed")' "$TMP/valid.out" >/dev/null

fixture=$(sed -n 's/^with-fixture: kept fixture at //p' "$TMP/valid.err")
assert_true 'fixture is retained only after the runner and final audit finish' test -d "$fixture"
rm -rf "$fixture"

printf 'probe-field-exercise-launcher: OK (%d checks; masked-status known-bad, status propagation, shared fixture lifetime)\n' "$checks"
