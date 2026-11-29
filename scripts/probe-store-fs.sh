#!/usr/bin/env bash
set -uo pipefail

command -v python3 >/dev/null 2>&1 \
  || { echo "${0##*/}: missing required tool: python3" >&2; exit 2; }

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixture="$repo_root/scripts/with-fixture.sh"
tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-store-fs.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fails=0
cell() {
  printf '%-4s %s\n' "$1" "$2"
  [[ "$1" == FAIL ]] && fails=$((fails + 1))
  return 0
}

if out=$(PYTHONPATH="$repo_root/lib" python3 - <<'PY' 2>&1
from colloquy import db
cases = [
    ("36 25 0:32 / /mnt/c rw,noatime - 9p drvfs rw,aname=drvfs\n"
     "24 1 8:32 / / rw,relatime - ext4 /dev/sdc rw\n",
     "/mnt/c/data/messages.db", "9p"),
    ("24 1 8:32 / / rw - ext4 /dev/sdc rw\n"
     "50 24 0:40 / /srv/my\\040dir rw - nfs4 srv:/x rw\n",
     "/srv/my dir/colloquy/messages.db", "nfs4"),
    ("/dev/disk3s1s1 on / (apfs, sealed, local)\n"
     "//u@srv/share on /Volumes/share (smbfs, nodev)\n",
     "/Volumes/share/c/messages.db", "smbfs"),
    ("srv:/x on /mnt/nfs type nfs4 (rw)\n/dev/sda1 on / type ext4 (rw)\n",
     "/mnt/nfs/messages.db", "nfs4"),
    ("24 1 8:32 / / rw - ext4 /dev/sdc rw\n"
     "36 25 0:32 / /mnt/c rw - 9p drvfs rw\n",
     "/mnt/cc/messages.db", "ext4"),
]
bad = []
for table, path, want in cases:
    got = db._fs_for(path, db._mount_rows(table))
    if got != want:
        bad.append("%s: got %r, want %r" % (path, got, want))
for t in ("9p", "drvfs", "nfs", "nfs4", "cifs", "smbfs"):
    if t not in db.WAL_UNSAFE_FS:
        bad.append("%s missing from WAL_UNSAFE_FS" % t)
for t in ("apfs", "ext4", "xfs", "btrfs", "tmpfs", "zfs"):
    if t in db.WAL_UNSAFE_FS:
        bad.append("%s wrongly in WAL_UNSAFE_FS" % t)
print("\n".join(bad))
raise SystemExit(1 if bad else 0)
PY
); then
  cell PASS "parser: mountinfo, BSD and Linux mount shapes, escaped space, prefix boundary"
else
  cell FAIL "parser: $out"
fi

host_fs=$(PYTHONPATH="$repo_root/lib" python3 -c \
  'import sys; from colloquy import db; print(db.store_fs_type(sys.argv[1]) or "")' "$tmp/x.db")
if [[ -n "$host_fs" ]]; then
  cell PASS "positive control: this host's mount table reads ($tmp is on $host_fs)"
else
  cell FAIL "positive control: no filesystem type found for $tmp, so a null below proves nothing"
fi

outside=$(env -u COLLOQUY_FIXTURE_ROOT CQ_MOUNTINFO=/nonexistent-planted \
  PYTHONPATH="$repo_root/lib" python3 -c \
  'import sys; from colloquy import db; print(db.store_fs_type(sys.argv[1]) or "")' "$tmp/x.db")
if [[ "$outside" == "$host_fs" ]]; then
  cell PASS "CQ_MOUNTINFO is ignored outside a fixture"
else
  cell FAIL "CQ_MOUNTINFO outside a fixture changed the answer: $outside vs $host_fs"
fi

cat >"$tmp/case.sh" <<'SH'
set -u
fs=$1 out=$2
dir=$(python3 -c 'import os,sys; print(os.path.realpath(os.path.dirname(sys.argv[1])))' "$COLLOQUY_DB")
printf '24 1 8:32 / / rw - ext4 /dev/sdc rw\n36 25 0:32 / %s rw - %s src rw\n' \
  "$(printf '%s' "$dir" | sed 's/ /\\040/g')" "$fs" >"$out/mounts"
export CQ_MOUNTINFO="$out/mounts"
COLLOQUY_HANDLE=fs-probe "$CQ_CLI" say '#fs-probe' 'first open' >"$out/say.out" 2>"$out/say.err"
echo "say=$?" >"$out/rc"
"$CQ_CLI" doctor >"$out/doctor.out" 2>&1
echo "doctor=$?" >>"$out/rc"
SH

run_case() {
  mkdir -p "$2"
  env CQ_CLI="$repo_root/bin/colloquy" "$fixture" -- bash "$tmp/case.sh" "$1" "$2" >/dev/null 2>&1
}

run_case 9p "$tmp/bad"
if grep -q 'is on 9p, where SQLite WAL is not' "$tmp/bad/say.err" 2>/dev/null; then
  cell PASS "planted 9p: the first open warns on stderr"
else
  cell FAIL "planted 9p: no first-open warning ($(cat "$tmp/bad/say.err" 2>/dev/null | head -2))"
fi
if grep -q 'store fs:     WARN — .* is on 9p' "$tmp/bad/doctor.out" 2>/dev/null; then
  cell PASS "planted 9p: doctor prints store fs WARN naming 9p"
else
  cell FAIL "planted 9p: doctor has no store fs WARN"
fi
if grep -q '^say=0' "$tmp/bad/rc" 2>/dev/null; then
  cell PASS "planted 9p: the warning does not fail the write"
else
  cell FAIL "planted 9p: say did not exit 0 ($(cat "$tmp/bad/rc" 2>/dev/null))"
fi

run_case ext4 "$tmp/good"
if [[ -f "$tmp/good/say.err" ]] && ! grep -q 'WAL is not' "$tmp/good/say.err" \
   && ! grep -q 'store fs:' "$tmp/good/doctor.out"; then
  cell PASS "planted ext4: no warning from the first open or doctor"
else
  cell FAIL "planted ext4: a warning fired, or the case did not run"
fi

if (( fails )); then
  echo "probe-store-fs: FAIL ($fails)"
  exit 1
fi
echo "probe-store-fs: OK (parser, host control, fixture gate, planted 9p red, planted ext4 quiet)"
