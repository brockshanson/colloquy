#!/usr/bin/env bash
set -euo pipefail

usage() { echo "usage: $0 --require-clean <tarball>" >&2; exit 2; }
[[ $# == 2 && $1 == --require-clean ]] || usage
archive=$2
[[ -f $archive ]] || { echo "lint-packaging: missing tarball: $archive" >&2; exit 2; }

for tool in tar find grep sed paste sort; do
  command -v "$tool" >/dev/null 2>&1 \
    || { echo "lint-packaging: missing required tool: $tool" >&2; exit 2; }
done

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-packaging.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
tar -xzf "$archive" -C "$tmp" || { echo "lint-packaging: cannot extract $archive" >&2; exit 1; }

roots=("$tmp"/*)
[[ ${#roots[@]} == 1 && -d ${roots[0]} ]] || { echo "lint-packaging: expected one top-level directory" >&2; exit 1; }
root=${roots[0]}
failures=0
fail() { printf 'lint-packaging: FAIL: %s\n' "$*" >&2; failures=$((failures + 1)); }

while IFS= read -r path; do
  case $path in
    */lib/colloquy|*/lib/colloquy/*|"$root"/bin/colloquy|"$root"/bin/colloquyd) ;;
    "$root"/claude-plugin/.claude-plugin/*|"$root"/dist/claude-plugin/.claude-plugin/*|"$root"/dist/claude-plugin/colloquy/.claude-plugin/*) ;;
    */.beads/*|*/.claude*/*|*/bench/*|*/config/*|*/docs/reviews/*|*/lib/*|*/__pycache__/*|*.pyc|"$root"/bin/*|*/scripts/*consult*|*/packaging/private-terms.txt)
      fail "excluded path: ${path#"$root"/}" ;;
  esac
done < <(find "$root" -mindepth 1 -print)

[[ -f $root/LICENSE ]] || fail "required artifact missing: LICENSE"
for required in bin/colloquy bin/colloquyd VERSION Makefile packaging/manifest.txt scripts/build-dist.py; do
  [[ -f $root/$required ]] || fail "required artifact missing: $required"
done
for required in deploy/render.sh deploy/test-render.sh deploy/launchd/colloquyd.plist.in \
  deploy/systemd/colloquyd.service deploy/systemd/colloquyd-system.service.in \
  deploy/docker/Dockerfile deploy/docker/README.md deploy/docker/compose.yaml; do
  [[ -f $root/$required ]] || fail "required deployment artifact missing: $required"
done

while IFS= read -r line || [[ -n $line ]]; do
  entry=${line%%#*}
  entry=$(printf '%s' "$entry" | tr -d '[:space:]')
  [[ -n $entry ]] || continue
  if [[ $entry == */** ]]; then
    directory=${entry%/**}
    [[ -d $root/$directory ]] || fail "manifest directory missing: $directory/**"
    find "$root/$directory" -type f -print -quit | grep -q . \
      || fail "manifest directory empty: $directory/**"
  else
    [[ -f $root/$entry ]] || fail "manifest artifact missing: $entry"
  fi
done < "$root/packaging/manifest.txt"

dangling_ref_exempt() {
  case $1 in
    scripts/bench-latency.sh) return 0 ;;
    scripts/build-public-export.sh) return 0 ;;
  esac
  return 1
}

dangling_refs=()
while IFS= read -r reference; do
  [[ -n $reference ]] || continue
  [[ -f $root/$reference ]] && continue
  dangling_ref_exempt "$reference" && continue
  dangling_refs+=("$reference")
done < <(grep -rhoIE --exclude=comment-baseline.tsv '(scripts|deploy|hooks)/[A-Za-z0-9._/-]+\.(sh|py)' "$root" | sort -u)
if (( ${#dangling_refs[@]} )); then
  for reference in "${dangling_refs[@]}"; do
    citing=$(grep -rlIF "$reference" "$root" | sed "s|^$root/||" | paste -sd' ' -)
    printf 'lint-packaging: dangling reference: %s (named by: %s)\n' "$reference" "$citing" >&2
  done
  fail "shipped asset names an artifact-relative path absent from the artifact"
fi

lp_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=private-terms.sh
. "$lp_root/scripts/private-terms.sh" \
  || { echo "lint-packaging: missing loader: $lp_root/scripts/private-terms.sh" >&2; exit 2; }
private_terms_control "$tmp/pt-control" \
  || fail "private-terms control: a planted term, home path or port went uncaught"
private_terms_init "$lp_root" lint-packaging || fail "private-terms file unusable"
owner_hits=()
while IFS= read -r path; do
  relative=${path#"$root"/}
  if owner_exempt_reason "$relative" >/dev/null; then
    [[ -n ${PRIVATE_TERMS_ERE:-} ]] && grep -qIiE -- "$PRIVATE_TERMS_ERE" "$path" \
      && owner_hits+=("$relative (private term in an exempt fixture)")
  else
    owner_hits+=("$relative")
  fi
done < <(grep -rlIiE -e "$(owner_ere)" -- "$root"; [[ $? -le 1 ]] || echo "$root/<grep failed>")
while IFS= read -r path; do
  owner_hits+=("${path#"$root"/} (path name)")
done < <(find "$root" -mindepth 1 -print | sed "s|^$root/||" | grep -iE -- "$(owner_ere)" | sed "s|^|$root/|")
if (( ${#owner_hits[@]} )); then
  printf 'lint-packaging: owner path or owner term: %s\n' "${owner_hits[@]}" >&2
  fail "owner path or owner term in release artifact"
fi

# This assertion deliberately remains deploy-scoped: direct colloquyd and
# libexec assumptions are deployment-configuration defects, not general
# artifact branding or portability defects. The fixture exemption above also
# applies here for the same named historical test file.
if [[ -d $root/deploy ]]; then
  if grep -rnIE '(^|[[:space:]])(exec|nohup|command|type|which|env)[[:space:]]+(-v[[:space:]]+)?colloquyd([[:space:]]|$)|^[[:space:]]*colloquyd([[:space:]]|$)|\$[^[:space:]]*/libexec|/libexec/' \
      "$root/deploy" --exclude=test-render.sh >&2; then
    fail "deploy asset invokes colloquyd directly or assumes libexec layout"
  fi
fi

if (( failures )); then
  printf 'lint-packaging: FAIL (%d violation(s))\n' "$failures" >&2
  exit 1
fi
echo "lint-packaging: OK (built artifact ${archive##*/} is clean)"
