# shellcheck shell=bash

cq_loopback_reason() {
  if [[ "${CQ_SIMULATE_NO_LOOPBACK:-}" == 1 ]]; then
    printf 'simulated by CQ_SIMULATE_NO_LOOPBACK=1'
    return 1
  fi
  python3 - <<'PY' 2>/dev/null
import socket, sys
try:
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    s.listen(1)
    s.close()
except OSError as e:
    sys.stdout.write(e.strerror or str(e))
    sys.exit(1)
PY
}

cq_require_loopback() {
  local gate="$1" reason
  if reason=$(cq_loopback_reason); then
    return 0
  fi
  reason="${reason:-python3 could not run the bind probe}"
  if [[ "${CQ_REQUIRE_LOOPBACK:-}" == 1 ]]; then
    printf 'FAIL %s: cannot bind a loopback port (%s) and CQ_REQUIRE_LOOPBACK=1\n' "$gate" "$reason" >&2
    exit 1
  fi
  printf 'SKIP %s: cannot bind a loopback port here (%s); this gate starts local daemons\n' "$gate" "$reason"
  exit 0
}
