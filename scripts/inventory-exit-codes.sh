#!/usr/bin/env bash
# inventory-exit-codes.sh — measure the verb x condition exit-code table the
# CLI has today. Runs entirely inside
# scripts/with-fixture.sh, once in direct mode and once against an isolated
# daemon, and prints a Markdown table on stdout for docs/cli-contract.md.
#
# Usage:
#   scripts/inventory-exit-codes.sh          # Markdown report on stdout
#   scripts/inventory-exit-codes.sh --write    # replace its generated block in docs/cli-contract.md
#   scripts/inventory-exit-codes.sh --tsv    # raw rows: verb, cond, mode, rc, stdout-bytes, stderr line 1
#
# Conditions:
#   ok        the verb's ordinary call against a seeded store
#   usage     an unknown flag (--wat)
#   not-found a named target that does not exist (verb-specific; "-" if none)
#   empty     an initialized store with nothing for this call
#   down      COLLOQUY_HTTP names a closed loopback port (both modes, since
#             it overrides direct mode; reported once, from the http run)
#   unread    the store file is mode 000 (direct: before the call; http: under
#             a running daemon)
# A cell is "rc" or "rc/0B" when stdout and stderr were both empty (a silent
# exit). tail is bounded by a 2-second alarm, so 142 there means "still
# following when stopped", which is its success.
#
# Not a gate. It measures; docs/cli-contract.md proposes.
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback inventory-exit-codes

inner() {
  local mode="$1" cli="$repo_root/bin/colloquy"
  local root="$COLLOQUY_FIXTURE_ROOT" st="$COLLOQUY_FIXTURE_ROOT/state"
  mkdir -p "$st"
  local base=(env XDG_STATE_HOME="$st" NO_COLOR=1 COLLOQUY_SESSION= COLLOQUY_HANDLE=alice)

  local dead
  dead=$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')
  local down=(env COLLOQUY_HTTP="http://127.0.0.1:$dead" COLLOQUY_FIXTURE_HTTP="http://127.0.0.1:$dead")

  rec() {
    local verb="$1" cond="$2"; shift 2
    local out="$st/o" err="$st/e" rc bytes line
    "$@" </dev/null >"$out" 2>"$err"; rc=$?
    bytes=$(( $(wc -c <"$out") + $(wc -c <"$err") ))
    line=$(head -n 1 "$err" | tr '\t' ' ')
    line=${line//"$COLLOQUY_DB"/<fixture-db>}; line=${line//"$root"/<fixture>}; line=${line//"127.0.0.1:$dead"/127.0.0.1:<dead>}
    [[ -n "${COLLOQUY_FIXTURE_HTTP:-}" ]] && line=${line//"$COLLOQUY_FIXTURE_HTTP"/<fixture-daemon>}
    line=$(printf '%s' "$line" | sed -E 's/ag_[0-9a-f]{12}/ag_<uid>/g; s/[0-9]+s ago/Ns ago/g; s/msg [0-9]+/msg N/g' | head -c 110)
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$verb" "$cond" "$mode" "$rc" "$bytes" "$line"
  }
  tailx() { perl -e 'alarm 2; exec @ARGV' "$@"; }

  local spec
  spec=$(cat <<'EOF'
say|'#inv' 'a note'|-|-
peek|'#inv'|'#never-posted'|'#inv'
tail|-n 1 '#inv'|-|-n 1 '#inv'
digest|--cursor @ST@/dg.cur|-|--cursor @ST@/dg.cur
inbox|--cursor @ST@/ib.cur|-|--cursor @ST@/ib.cur
who||-|
rooms||-|
whoami||-|-
resolve|alice|nobody-registered|-
iam|--kind claude --model m --host h --role r|-|-
claim|--from carol carol2|--from ghost ghost2|-
coin|seed|-|-
mood|measuring|-|-
at|'#inv'|-|-
touch|1|99999|-
cooler|--peek|-|--peek
status|'#inv'|-|'#inv'
init||-|-
doctor||-|-
agents||-|-
tour||-|-
EOF
)
  run_cond() {
    local cond="$1" pre_name="$2" verb ok nf em args
    local -n pre="$pre_name"
    while IFS='|' read -r verb ok nf em; do
      case "$cond" in
        ok) args="$ok" ;; not-found) args="$nf" ;; empty) args="$em" ;;
        usage) args='--wat' ;; *) args="$ok" ;;
      esac
      [[ "$args" == - ]] && continue
      args=${args//@ST@/$st}
      local argv=(); eval "argv=($args)"
      if [[ "$verb" == claim ]]; then rec "$verb" "$cond" "${pre[@]}" COLLOQUY_HANDLE=carol "$cli" claim "${argv[@]}"
      elif [[ "$verb" == tail ]]; then rec "$verb" "$cond" "${pre[@]}" perl -e 'alarm 2; exec @ARGV' "$cli" tail "${argv[@]}"
      else rec "$verb" "$cond" "${pre[@]}" "$cli" "$verb" "${argv[@]}"; fi
    done <<<"$spec"
  }

  "${base[@]}" "$cli" init >/dev/null 2>&1
  run_cond empty base
  "${base[@]}" "$cli" say '#inv' 'seed' >/dev/null 2>&1
  "${base[@]}" COLLOQUY_HANDLE=bob "$cli" say '#inv' '@alice seeded mention' >/dev/null 2>&1
  "${base[@]}" COLLOQUY_HANDLE=carol "$cli" say '#inv' 'carol was here' >/dev/null 2>&1
  "${base[@]}" "$cli" at '#inv' >/dev/null 2>&1
  run_cond ok base
  run_cond usage base
  run_cond not-found base
  rec at not-found "${base[@]}" COLLOQUY_HANDLE=never-present "$cli" at
  rec claim conflict "${base[@]}" COLLOQUY_HANDLE=carol "$cli" claim --from carol2 bob
  rec '(unknown verb)' usage "${base[@]}" "$cli" frobnicate
  rec '(retired: wishlist)' usage "${base[@]}" "$cli" wishlist --peek
  rec 'panes --help' ok "${base[@]}" PATH="/usr/bin:/bin" "$cli" panes --help
  rec 'say (200 KB body)' ok "${base[@]}" "$cli" say '#inv' "$(head -c 200000 /dev/zero | tr '\0' x)"
  rec 'say - (stdin)' ok "${base[@]}" "$cli" say '#inv' -
  rec 'whoami (anonymous)' ok env -u COLLOQUY_HANDLE "${base[@]:1}" "$cli" whoami
  if [[ "$mode" == http ]]; then
    # shellcheck disable=SC2034  # read through run_cond's nameref
    local downpre=("${base[@]}" "${down[@]:1}")
    run_cond down downpre
  fi
  local db="$COLLOQUY_DB"
  chmod 000 "$db"
  run_cond unread base
  chmod 600 "$db"
}

if [[ "${1:-}" == --inner ]]; then inner "$2"; exit 0; fi

command -v perl >/dev/null || { echo 'inventory-exit-codes: needs perl (bounds tail)' >&2; exit 2; }
if [[ "$(id -u)" == 0 ]]; then echo 'inventory-exit-codes: run as non-root (root ignores mode 000)' >&2; exit 2; fi

if [[ "${1:-}" == --write ]]; then
  # Re-run this script for the report and splice it between this script's
  # BEGIN/END markers; everything outside the markers is left byte-for-byte.
  report=$("$0") || exit 1
  REPORT="$report" python3 -I - "$repo_root/docs/cli-contract.md" "scripts/inventory-exit-codes.sh" <<'PY'
import os, sys
path, tag = sys.argv[1], sys.argv[2]
begin, end = "<!-- BEGIN generated: %s -->" % tag, "<!-- END generated: %s -->" % tag
text = open(path, encoding="utf-8").read()
i, j = text.find(begin), text.find(end)
if i < 0 or j < i:
    sys.exit("markers for %s not found in %s" % (tag, path))
text = text[: i + len(begin)] + "\n\n" + os.environ["REPORT"].rstrip("\n") + "\n\n" + text[j:]
open(path, "w", encoding="utf-8").write(text)
PY
  exit $?
fi

tsv=$(
  "$repo_root/scripts/with-fixture.sh" -- "$0" --inner direct 2>/dev/null
  "$repo_root/scripts/with-fixture.sh" --daemon -- "$0" --inner http 2>/dev/null
)
if [[ "${1:-}" == --tsv ]]; then printf '%s\n' "$tsv"; exit 0; fi

ver=$(cat "$repo_root/VERSION" 2>/dev/null || echo '?')
printf '<!-- generated by scripts/inventory-exit-codes.sh at VERSION %s; rerun to refresh -->\n\n' "$ver"
printf 'Cells are `direct / http`; one value when both agree. `0B` marks an exit with nothing on stdout or stderr. `·` = not applicable.\n\n'
printf '%s\n' "$tsv" | awk -F'\t' '
  { k = $1; if (!(k in seen)) { seen[k] = 1; order[++n] = k }
    v = $4; if ($5 == 0) v = v "/0B"
    cell[k, $2, $3] = v; first[k, $2, $3] = $6 }
  function c(k, cond,   d, h) {
    d = ((k, cond, "direct") in cell) ? cell[k, cond, "direct"] : ""
    h = ((k, cond, "http") in cell) ? cell[k, cond, "http"] : ""
    if (cond == "down") return (h == "") ? "·" : h
    if (d == "" && h == "") return "·"
    if (d == h) return d
    return (d == "" ? "·" : d) " / " (h == "" ? "·" : h)
  }
  END {
    print "| verb | ok | usage | not-found | empty | daemon down | store mode 000 | extra |"
    print "|---|---|---|---|---|---|---|---|"
    for (i = 1; i <= n; i++) {
      k = order[i]
      x = ""
      if ((k, "conflict", "direct") in cell) x = "conflict " c(k, "conflict")
      printf "| `%s` | %s | %s | %s | %s | %s | %s | %s |\n", k, c(k,"ok"), c(k,"usage"), c(k,"not-found"), c(k,"empty"), c(k,"down"), c(k,"unread"), x
    }
    print ""
    print "First stderr line for the failure cells (direct mode, http where it differs):"
    print ""
    for (i = 1; i <= n; i++) {
      k = order[i]
      split("not-found empty down unread conflict", cs, " ")
      for (j = 1; j <= 5; j++) {
        cond = cs[j]
        for (m = 1; m <= 2; m++) {
          md = (m == 1) ? "direct" : "http"
          if (!((k, cond, md) in cell)) continue
          if (m == 2 && ((k, cond, "direct") in cell) && first[k, cond, "http"] == first[k, cond, "direct"]) continue
          printf "- `%s` %s (%s, rc %s): %s\n", k, cond, md, cell[k, cond, md], (first[k, cond, md] == "" ? "(nothing)" : "`" first[k, cond, md] "`")
        }
      }
    }
  }'
