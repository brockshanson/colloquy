#!/usr/bin/env bash
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RENDER="$ROOT/deploy/render.sh"
PLIST_TPL="$ROOT/deploy/launchd/colloquyd.plist.in"
UNIT_TPL="$ROOT/deploy/systemd/colloquyd-system.service.in"
USER_UNIT="$ROOT/deploy/systemd/colloquyd.service"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/cq-render.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

fail=0
python3 "$ROOT/scripts/probe-daemon-logs.py" || fail=1
ok()  { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1"; fail=1; }

echo "== 1. clean renders succeed =="
if "$RENDER" "$PLIST_TPL" --bindir /opt/colloquy/bin --logdir /var/log/colloquy \
    > "$TMP/agent.plist" 2>"$TMP/err"; then
  ok "launchd template renders with clean values"
else
  bad "launchd clean render failed: $(cat "$TMP/err")"
fi
if command -v plutil >/dev/null 2>&1; then
  if plutil -lint -s "$TMP/agent.plist" >/dev/null 2>&1; then
    ok "rendered plist passes plutil -lint"
  else
    bad "rendered plist fails plutil -lint"
  fi
else
  ok "plutil absent (non-macOS) — lint skipped"
fi
if "$RENDER" "$PLIST_TPL" --bindir "/opt/a--b/bin" --logdir "/opt/a--b/Logs" \
    > "$TMP/dash.plist" 2>"$TMP/err" && python3 - "$TMP/dash.plist" <<'PYPLIST'
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
err = d["StandardErrorPath"]; log = d["EnvironmentVariables"]["COLLOQUY_LOG_FILE"]
assert err == "/opt/a--b/Logs/colloquyd.stderr.log", err
assert log == "/opt/a--b/Logs/colloquyd.log" and err != log, (err, log)
assert d["StandardOutPath"] == "/dev/null"
PYPLIST
then
  ok "a--b paths render; stderr file is separate from the rotated log"
else
  bad "double-hyphen render or stderr placement wrong: $(cat "$TMP/err")"
fi
if command -v plutil >/dev/null 2>&1; then
  if plutil -lint -s "$TMP/dash.plist" >/dev/null 2>&1; then
    ok "double-hyphen plist passes plutil -lint"
  else
    bad "double-hyphen plist fails plutil -lint"
  fi
fi
if "$RENDER" "$UNIT_TPL" --user colloquy --bindir /usr/local/bin \
    > "$TMP/system.service" 2>"$TMP/err"; then
  ok "systemd system template renders with clean values"
else
  bad "systemd clean render failed: $(cat "$TMP/err")"
fi
for f in agent.plist system.service; do
  if grep -qE '@[A-Z_]+@' "$TMP/$f"; then
    bad "$f: unsubstituted token survived"
  else
    ok "$f: no tokens survive rendering"
  fi
done
if grep -q 'sh.colloquy.colloquyd' "$TMP/agent.plist"; then
  ok "default label sh.colloquy.colloquyd applied"
else
  bad "default label missing from rendered plist"
fi

echo "== 2. known-bad: an unvalidated substitution DOES admit both payloads =="
# systemd payload: a newline smuggles a whole extra directive into the unit.
UNIT_EVIL=$'/usr/local/bin\nExecStartPre=/usr/bin/touch /tmp/pwned'
# launchd payload: XML metacharacters close the <string> and splice a new
# ProgramArguments element.
PLIST_EVIL='/opt/bin</string><string>--evil'

naive_render() {
  local tpl val out
  tpl=$(<"$1"); val=$3
  out=${tpl//"@$2@"/$val}
  out=${out//@USER@/colloquy}
  out=${out//@LABEL@/sh.colloquy.colloquyd}
  out=${out//@LOGDIR@/\/var\/log}
  out=${out//@PATH@/\/usr\/bin:\/bin}
  out=${out//@BINDIR@/\/usr\/local\/bin}
  printf '%s\n' "$out"
}

naive_render "$UNIT_TPL" BINDIR "$UNIT_EVIL" > "$TMP/naive.service"
if grep -q '^ExecStartPre=/usr/bin/touch /tmp/pwned' "$TMP/naive.service"; then
  ok "known-bad unit render admits injected ExecStartPre= directive (test is load-bearing)"
else
  bad "known-bad unit render did NOT admit the payload — test would be vacuous"
fi

naive_render "$PLIST_TPL" BINDIR "$PLIST_EVIL" > "$TMP/naive.plist"
if grep -q '<string>--evil/colloquy</string>' "$TMP/naive.plist"; then
  ok "known-bad plist render admits spliced <string> element (test is load-bearing)"
else
  bad "known-bad plist render did NOT admit the payload — test would be vacuous"
fi

naive_render "$UNIT_TPL" BINDIR '/opt/my apps/bin' > "$TMP/naive-space.service"
if grep -qx 'ExecStart=/opt/my apps/bin/colloquy serve' "$TMP/naive-space.service"; then
  ok "known-bad: a space in @BINDIR@ lands in ExecStart=, which systemd splits at it (test is load-bearing)"
else
  bad "known-bad space render did NOT produce the split ExecStart= — test would be vacuous"
fi
naive_render "$UNIT_TPL" BINDIR '%h/.local/bin' > "$TMP/naive-pct.service"
if grep -qx 'ExecStart=%h/.local/bin/colloquy serve' "$TMP/naive-pct.service"; then
  ok "known-bad: %h in @BINDIR@ lands in a SYSTEM unit's ExecStart= unescaped (test is load-bearing)"
else
  bad "known-bad %h render did NOT land — test would be vacuous"
fi

echo "== 3. safe renderer refuses the same payloads (exit 2, no output) =="
hostile_case() {
  local desc=$1; shift
  local out rc
  out=$("$RENDER" "$@" 2>/dev/null); rc=$?
  if [[ $rc -eq 2 && -z "$out" ]]; then
    ok "$desc (exit 2, empty stdout)"
  else
    bad "$desc — expected exit 2 + no output, got rc=$rc, ${#out} bytes"
  fi
}
hostile_case "newline in --bindir rejected (systemd)" \
  "$UNIT_TPL" --user colloquy --bindir "$UNIT_EVIL"
hostile_case "XML splice in --bindir rejected (launchd)" \
  "$PLIST_TPL" --bindir "$PLIST_EVIL" --logdir /var/log
hostile_case "carriage return in --logdir rejected" \
  "$PLIST_TPL" --bindir /opt/bin --logdir $'/var/log\r'
hostile_case "'@' in --label rejected (token splice)" \
  "$PLIST_TPL" --bindir /opt/bin --logdir /var/log --label 'a@BINDIR@b'
hostile_case "double-quote in --user rejected" \
  "$UNIT_TPL" --bindir /usr/local/bin --user 'collo"quy'
hostile_case "empty value rejected" \
  "$UNIT_TPL" --user '' --bindir /usr/local/bin
hostile_case "space in --bindir rejected (systemd splits ExecStart=)" \
  "$UNIT_TPL" --user colloquy --bindir '/opt/my apps/bin'
hostile_case "tab in --user rejected (systemd)" \
  "$UNIT_TPL" --user $'collo\tquy' --bindir /usr/local/bin
hostile_case "'%h' in --bindir rejected (systemd specifier)" \
  "$UNIT_TPL" --user colloquy --bindir '%h/.local/bin'
hostile_case "'%' in --user rejected (systemd specifier)" \
  "$UNIT_TPL" --user 'colloquy%n' --bindir /usr/local/bin
hostile_case "'\$VAR' in --bindir rejected (systemd expands it)" \
  "$UNIT_TPL" --user colloquy --bindir '/opt/$HOME/bin'
hostile_case "backslash in --bindir rejected (systemd escape)" \
  "$UNIT_TPL" --user colloquy --bindir '/opt/a\x20b'
hostile_case "single quote in --bindir rejected (systemd quoting)" \
  "$UNIT_TPL" --user colloquy --bindir "/opt/it's/bin"
hostile_case "';' in --bindir rejected (command separator)" \
  "$UNIT_TPL" --user colloquy --bindir '/opt/a;/bin'
hostile_case "relative --bindir rejected (systemd needs an absolute ExecStart=)" \
  "$UNIT_TPL" --user colloquy --bindir 'opt/bin'
if "$RENDER" "$PLIST_TPL" --bindir '/opt/my apps/bin' --logdir '/var/log/my logs' \
    > "$TMP/space.plist" 2>"$TMP/err" && python3 - "$TMP/space.plist" <<'PYSPACE'
import plistlib, sys
d = plistlib.load(open(sys.argv[1], "rb"))
assert d["ProgramArguments"][0] == "/opt/my apps/bin/colloquy", d["ProgramArguments"]
PYSPACE
then
  ok "launchd: a path with a space renders as one ProgramArguments string"
else
  bad "launchd: space path refused or mis-rendered: $(cat "$TMP/err")"
fi

echo "== 4. missing/unknown token validation =="
hostile_case "missing --bindir (launchd) rejected" \
  "$PLIST_TPL" --logdir /var/log
hostile_case "missing --user (system unit) rejected" \
  "$UNIT_TPL" --bindir /usr/local/bin
hostile_case "explicit value for token the template lacks rejected" \
  "$UNIT_TPL" --user colloquy --bindir /usr/local/bin --logdir /var/log
printf '[Unit]\nDescription=@EVIL_TOKEN@\n' > "$TMP/unknown.in"
hostile_case "template with non-allowlisted token rejected" "$TMP/unknown.in"
printf '[Unit]\nDescription=x\n' > "$TMP/notokens.in"
hostile_case "template with no tokens at all rejected" "$TMP/notokens.in"

echo "== 5. shipped deploy set carries no owner topology, only colloquy serve =="
PT_LIB="$ROOT/scripts/private-terms.sh"
if [[ -f $PT_LIB ]]; then
  # shellcheck source=../scripts/private-terms.sh
  . "$PT_LIB"
  if private_terms_control "$TMP/pt-control"; then
    ok "private-terms control: planted term, home path and port are caught"
  else
    bad "private-terms control: a planted term, home path or port went uncaught"
  fi
  private_terms_init "$ROOT" test-render || bad "private-terms file unusable"
  pt_st=0
  owner_scan -r --exclude=test-render.sh -- \
    "$ROOT/deploy" "$TMP/agent.plist" "$TMP/system.service" >"$TMP/owner-hits" 2>&1 || pt_st=$?
  if [[ $pt_st == 0 ]]; then
    ok "no owner home path, owner term, or non-default loopback port in deploy/ or rendered output"
  else
    sed 's/^/       /' "$TMP/owner-hits"
    bad "owner topology found in deploy/ or rendered output (scan status $pt_st)"
  fi
else
  bad "owner-topology scan: loader $PT_LIB absent"
fi
for f in "$USER_UNIT" "$TMP/system.service" "$TMP/agent.plist"; do
  # A direct daemon invocation would appear as a path segment '/colloquyd'
  # ending a word — in ExecStart= or a ProgramArguments <string>. Mentions
  # like colloquyd.log, colloquyd.service, colloquyd.plist.in don't match.
  if grep -qE '/colloquyd(</string>|[[:space:]]|$)' "$f"; then
    bad "$(basename "$f"): invokes colloquyd directly"
  elif grep -qE 'colloquy( serve|</string>)' "$f"; then
    ok "$(basename "$f"): invokes only 'colloquy serve'"
  else
    bad "$(basename "$f"): no 'colloquy serve' invocation found"
  fi
done
if grep -q 'StandardOutPath' "$USER_UNIT" "$ROOT/deploy/systemd/colloquyd-system.service.in"; then
  bad "systemd unit carries StandardOutPath"
else
  ok "systemd units journal-log (no StandardOutPath)"
fi
if "$RENDER" "$USER_UNIT" --bindir /opt/colloquy/bin > "$TMP/user.service" &&
    grep -Fx 'ExecStart=/opt/colloquy/bin/colloquy serve' "$TMP/user.service" &&
    grep -Fx "Environment=COLLOQUY_PYTHON=$("$ROOT/bin/colloquy" --resolve-python)" "$TMP/user.service"; then
  ok "user unit records the install prefix and selected interpreter"
else
  bad "user unit missing its rendered ExecStart or Python path"
fi

echo "== 6. both units carry the sandbox; rendered units verify (P19) =="
# The directive list is a security floor: a unit that drops one of these
# silently widens what a compromised daemon can touch.
for f in "$USER_UNIT" "$TMP/system.service"; do
  missing=""
  for d in 'ProtectSystem=strict' 'ReadWritePaths=' 'PrivateTmp=yes' \
           'NoNewPrivileges=yes' 'IPAddressDeny=any' 'IPAddressAllow=localhost' \
           'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX'; do
    grep -q "^$d" "$f" || missing="$missing $d"
  done
  if [[ -z "$missing" ]]; then
    ok "$(basename "$f"): hardening directives present"
  else
    bad "$(basename "$f"): missing hardening:$missing"
  fi
done
if grep -q '^ProtectHome=read-only' "$TMP/system.service"; then
  ok "system.service: ProtectHome=read-only"
else
  bad "system.service: ProtectHome=read-only missing"
fi
if grep -q '^ProtectHome=' "$USER_UNIT"; then
  bad "user unit sets ProtectHome= but its database lives under %h"
else
  ok "user unit leaves ProtectHome unset (database under %h)"
fi
# systemd-analyze verify checks the ExecStart binary exists, so point the
# rendered system unit at a stub bindir; skipped where systemd is absent.
if command -v systemd-analyze >/dev/null 2>&1; then
  mkdir -p "$TMP/bin"; printf '#!/bin/sh\n' > "$TMP/bin/colloquy"; chmod +x "$TMP/bin/colloquy"
  "$RENDER" "$UNIT_TPL" --user root --bindir "$TMP/bin" > "$TMP/colloquyd-verify.service"
  if out=$(systemd-analyze verify "$TMP/colloquyd-verify.service" 2>&1) && [[ -z "$out" ]]; then
    ok "systemd-analyze verify: rendered system unit is clean"
  else
    bad "systemd-analyze verify: $out"
  fi
else
  ok "systemd-analyze absent — verify skipped"
fi

echo
if [[ $fail -eq 0 ]]; then echo "ALL RENDER CHECKS PASSED"; else echo "RENDER CHECKS FAILED"; exit 1; fi
