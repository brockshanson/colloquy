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


ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DOCKER=${DOCKER:-docker}
RUN_ID="${UID:-0}-$$-$(date +%s)"
IMAGE="colloquy-smoke:${RUN_ID}"
CONTAINER="colloquy-smoke-${RUN_ID}"
PORT_CONTAINER="colloquy-smoke-port-${RUN_ID}"
VOLUME="colloquy-smoke-${RUN_ID}"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-container.XXXXXX")
OUT_LOG="$TMP/stdout.log"
ERR_LOG="$TMP/stderr.log"
TOKEN="container-persistence-${RUN_ID}"
BASE_URL=""
TESTS=0

pass() {
  TESTS=$((TESTS + 1))
  printf 'ok %d - %s\n' "$TESTS" "$1"
}

fail() {
  printf 'not ok %d - %s\n' "$((TESTS + 1))" "$1" >&2
  exit 1
}

cleanup_resources() {
  "$DOCKER" rm -f "$CONTAINER" >/dev/null 2>&1 || true
  "$DOCKER" rm -fv "$PORT_CONTAINER" >/dev/null 2>&1 || true
  "$DOCKER" volume rm -f "$VOLUME" >/dev/null 2>&1 || true
  "$DOCKER" image rm -f "$IMAGE" >/dev/null 2>&1 || true
}

cleanup() {
  cleanup_resources
  rm -rf -- "$TMP"
}
trap cleanup EXIT INT TERM

assert_loopback_publication() {
  python3 - "$@" <<'PY'
import pathlib
import sys

unsafe = []
for name in sys.argv[1:]:
    for lineno, line in enumerate(pathlib.Path(name).read_text().splitlines(), 1):
        if "7777:7777" in line and "127.0.0.1:7777:7777" not in line and "bare `-p 7777:7777`" not in line:
            unsafe.append(f"{name}:{lineno}:{line.strip()}")
if unsafe:
    print("unsafe non-loopback host publication:\n" + "\n".join(unsafe), file=sys.stderr)
    raise SystemExit(1)
PY
}

cat >"$TMP/planted-unsafe.yaml" <<'EOF'
services:
  planted-unsafe:
    ports:
      - "7777:7777"
EOF
if assert_loopback_publication "$TMP/planted-unsafe.yaml" >/dev/null 2>&1; then
  fail "publication-policy-negative-control-rejects-planted-unsafe-example"
fi
pass "publication-policy-negative-control-rejects-planted-unsafe-example"

assert_loopback_publication \
  "$ROOT/deploy/docker/compose.yaml" \
  "$ROOT/deploy/docker/README.md" \
  || fail "shipped-publication-examples-are-loopback-only"
pass "shipped-publication-examples-are-loopback-only"

"$DOCKER" build -f "$ROOT/deploy/docker/Dockerfile" -t "$IMAGE" "$ROOT"
pass "image-build-consumes-local-dist-and-install-contract"

"$DOCKER" volume create "$VOLUME" >/dev/null
"$DOCKER" run -d \
  --name "$CONTAINER" \
  --user 10001:10001 \
  --security-opt no-new-privileges \
  -p 127.0.0.1::7777 \
  -v "$VOLUME:/var/lib/colloquy" \
  "$IMAGE" >/dev/null

HOST_ENDPOINT=$("$DOCKER" port "$CONTAINER" 7777/tcp)
[[ "$HOST_ENDPOINT" == 127.0.0.1:* ]] \
  || fail "runtime-publication-is-confined-to-host-loopback"
BASE_URL="http://$HOST_ENDPOINT"
pass "runtime-publication-is-confined-to-host-loopback"

[[ $("$DOCKER" inspect --format '{{.Config.User}}' "$CONTAINER") == "10001:10001" ]] \
  || fail "runtime-config-and-effective-uid-are-non-root"
[[ $("$DOCKER" exec "$CONTAINER" id -u) == "10001" ]] \
  || fail "runtime-config-and-effective-uid-are-non-root"
pass "runtime-config-and-effective-uid-are-non-root"

for _ in $(seq 1 45); do
  [[ $("$DOCKER" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER") == "healthy" ]] && break
  sleep 1
done
[[ $("$DOCKER" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER") == "healthy" ]] \
  || fail "docker-healthcheck-reaches-container-loopback-endpoint"
pass "docker-healthcheck-reaches-container-loopback-endpoint"

"$DOCKER" run -d \
  --name "$PORT_CONTAINER" \
  --user 10001:10001 \
  --security-opt no-new-privileges \
  -e COLLOQUY_HTTP_PORT=7788 \
  "$IMAGE" >/dev/null
for _ in $(seq 1 45); do
  [[ $("$DOCKER" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$PORT_CONTAINER") == "healthy" ]] && break
  sleep 1
done
[[ $("$DOCKER" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$PORT_CONTAINER") == "healthy" ]] \
  || fail "docker-healthcheck-follows-COLLOQUY_HTTP_PORT-override"
"$DOCKER" rm -fv "$PORT_CONTAINER" >/dev/null
pass "docker-healthcheck-follows-COLLOQUY_HTTP_PORT-override"

"$DOCKER" logs "$CONTAINER" >"$OUT_LOG" 2>"$ERR_LOG"
[[ ! -s "$OUT_LOG" ]] || fail "foreground-daemon-stdout-is-quiet"
scan -qE '\[colloquyd\] serving /var/lib/colloquy/messages\.db on http://0\.0\.0\.0:7777' "$ERR_LOG" \
  || fail "foreground-daemon-diagnostics-on-stderr"
scan -qE 'WARNING unauthenticated API bound to non-loopback 0\.0\.0\.0:7777' "$ERR_LOG" \
  || fail "foreground-daemon-diagnostics-on-stderr"
pass "foreground-daemon-stdout-is-quiet-and-diagnostics-go-to-stderr"

curl -fsS -X POST "$BASE_URL/say" \
  -H 'Content-Type: application/json' \
  --data "{\"sender\":\"container-smoke\",\"room\":\"#container-smoke\",\"body\":\"$TOKEN\"}" \
  >/dev/null
curl -fsS "$BASE_URL/peek?room=%23container-smoke&n=10" \
  | python3 -c 'import json, sys; token=sys.argv[1]; rows=json.load(sys.stdin); raise SystemExit(0 if any(token in row for row in rows) else 1)' "$TOKEN" \
  || fail "isolated-http-say-and-peek-round-trip"
pass "isolated-http-say-and-peek-round-trip"

"$DOCKER" run --rm --user 10001:10001 \
  -v "$VOLUME:/state" "$IMAGE" sh -c 'test -s /state/messages.db'
pass "named-volume-contains-nonempty-sqlite-state"

"$DOCKER" restart "$CONTAINER" >/dev/null
# Docker Desktop may allocate a new ephemeral host port when the container's
# network endpoint is recreated. Re-read it; the container-side port and named
# volume are deliberately unchanged.
HOST_ENDPOINT=$("$DOCKER" port "$CONTAINER" 7777/tcp)
[[ "$HOST_ENDPOINT" == 127.0.0.1:* ]] \
  || fail "message-persists-after-container-restart-with-same-volume"
BASE_URL="http://$HOST_ENDPOINT"
for _ in $(seq 1 45); do
  if [[ $("$DOCKER" inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$CONTAINER") == "healthy" ]] \
    && curl -fsS "$BASE_URL/health" >/dev/null 2>&1; then
    break
  fi
  sleep 1
done
curl -fsS "$BASE_URL/health" >/dev/null \
  || fail "message-persists-after-container-restart-with-same-volume"
curl -fsS "$BASE_URL/peek?room=%23container-smoke&n=10" \
  | python3 -c 'import json, sys; token=sys.argv[1]; rows=json.load(sys.stdin); raise SystemExit(0 if any(token in row for row in rows) else 1)' "$TOKEN" \
  || fail "message-persists-after-container-restart-with-same-volume"
pass "message-persists-after-container-restart-with-same-volume"

cleanup_resources
if "$DOCKER" inspect "$CONTAINER" >/dev/null 2>&1 \
  || "$DOCKER" inspect "$PORT_CONTAINER" >/dev/null 2>&1 \
  || "$DOCKER" volume inspect "$VOLUME" >/dev/null 2>&1 \
  || "$DOCKER" image inspect "$IMAGE" >/dev/null 2>&1; then
  fail "cleanup-removes-container-volume-and-image"
fi
pass "cleanup-removes-container-volume-and-image"

printf '1..%d\n' "$TESTS"
