#!/usr/bin/env bash
set -u

ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
RUNNER="$ROOT/scripts/field-exercise-runner.py"
SPEC=""
KEEP=0

usage() {
  cat <<'EOF'
usage: scripts/run-field-exercise.sh --spec path/to/launch-plan.json [--keep-fixture]

Preflights every requested client executable before starting the fixture or any
client. The plan contains clients [{name, argv, env?}] and one observer
{name, argv, env?}. Client argv is executed directly, never through a shell.
EOF
}

while (( $# > 0 )); do
  case "$1" in
    --spec)
      [[ $# -ge 2 ]] || { usage >&2; exit 2; }
      SPEC="$2"
      shift 2
      ;;
    --keep-fixture) KEEP=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

[[ -n "$SPEC" ]] || { usage >&2; exit 2; }
[[ -f "$SPEC" ]] || { printf 'run-field-exercise: plan not found: %s\n' "$SPEC" >&2; exit 2; }

RESOLVED_PLAN=$(mktemp "${TMPDIR:-/tmp}/cq-field-exercise.XXXXXX.json")
cleanup_plan() { rm -f "$RESOLVED_PLAN"; }
trap cleanup_plan EXIT

python3 "$RUNNER" --preflight --spec "$SPEC" --write-plan "$RESOLVED_PLAN"
preflight_status=$?
if (( preflight_status != 0 )); then
  exit "$preflight_status"
fi

fixture_args=(--daemon)
if (( KEEP == 1 )); then
  fixture_args+=(--keep)
fi
"$ROOT/scripts/with-fixture.sh" "${fixture_args[@]}" -- \
  python3 "$RUNNER" --execute --plan "$RESOLVED_PLAN"
exit $?
