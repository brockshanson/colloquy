#!/usr/bin/env bash
# inventory-json.sh — measure every `--json` shape the CLI emits today.
# Read-only with respect to the repo and every real store: it runs entirely
# inside scripts/with-fixture.sh, once in direct mode and once against an
# isolated daemon, and prints a Markdown inventory on stdout for
# docs/cli-contract.md.
#
# Usage:
#   scripts/inventory-json.sh            # Markdown report on stdout
#   scripts/inventory-json.sh --write    # replace its generated block in docs/cli-contract.md
#   scripts/inventory-json.sh --tsv      # raw rows: case, mode, rc, stream, shape
#
# A "shape" replaces every scalar with its type, so two runs on different
# days produce the same report. Strings are "str", except the empty string,
# which is "''" — an empty string and a JSON null must stay visibly
# distinct. Arrays show each distinct element shape once. JSONL output
# (tail) is shown as "jsonl:" plus the shape of each line.
#
# Not a gate. It measures; docs/cli-contract.md interprets.
set -u

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
# shellcheck source=lib-loopback.sh
source "$repo_root/scripts/lib-loopback.sh"
cq_require_loopback inventory-json

inner() {
  local mode="$1" cli="$repo_root/bin/colloquy"
  local st="$COLLOQUY_FIXTURE_ROOT/state"
  mkdir -p "$st"
  local base=(env XDG_STATE_HOME="$st" NO_COLOR=1 COLLOQUY_SESSION=)

  shape_of() { # stdin: one JSON document, or JSONL when $1 == jsonl
    local jq_shape='
      def sh: if type == "object" then with_entries(.value |= sh)
              elif type == "array" then (map(sh) | unique)
              elif type == "string" then (if . == "" then "'"''"'" else "str" end)
              else type end;'
    if [[ "${1:-}" == jsonl ]]; then
      jq -cs "$jq_shape"' "jsonl:" + (map(sh) | unique | tojson)' 2>/dev/null | jq -r . 2>/dev/null
    else
      jq -c "$jq_shape"' sh' 2>/dev/null
    fi
  }

  row() {
    local id="$1" kind="$2"; shift 2
    local out err rc so se
    out=$(mktemp "$st/out.XXXXXX"); err=$(mktemp "$st/err.XXXXXX")
    "$@" >"$out" 2>"$err"; rc=$?
    if [[ -s "$out" ]]; then
      so=$(shape_of "$kind" <"$out"); [[ -n "$so" ]] || so="NOT-JSON: $(head -c 80 "$out" | tr '\t\n' '  ')"
    else so='(empty)'; fi
    if [[ -s "$err" ]]; then
      se=$(head -n 1 "$err" | shape_of json); [[ -n "$se" ]] || se="text: $(head -n 1 "$err" | head -c 80 | tr '\t' ' ')"
    else se='(empty)'; fi
    printf '%s\t%s\t%s\tstdout\t%s\n' "$id" "$mode" "$rc" "$so"
    printf '%s\t%s\t%s\tstderr\t%s\n' "$id" "$mode" "$rc" "$se"
    rm -f "$out" "$err"
  }

  local A=("${base[@]}" COLLOQUY_HANDLE=alice) B=("${base[@]}" COLLOQUY_HANDLE=bob)
  local ANON=(env -u COLLOQUY_HANDLE "${base[@]:1}")

  "${A[@]}" "$cli" iam --kind claude --model test-model --host fixture --role inv >/dev/null 2>&1
  "${A[@]}" "$cli" say '#inv' 'first note' >/dev/null 2>&1
  "${B[@]}" "$cli" say '#inv' '@alice a question for you' >/dev/null 2>&1
  "${B[@]}" "$cli" mood 'measuring' >/dev/null 2>&1
  "${B[@]}" "$cli" say '#cooler/inv' 'cooler chatter' >/dev/null 2>&1

  row say            json  "${A[@]}" "$cli" say --json '#inv' 'json ack'
  row say-mention    json  "${A[@]}" "$cli" say --json '#inv' '@bob addressed'
  row peek           json  "${A[@]}" "$cli" peek --json '#inv'
  row peek-empty     json  "${A[@]}" "$cli" peek --json '#nobody-here'
  row peek-all       json  "${A[@]}" "$cli" peek --json --all
  # tail follows forever: --count gives scrollback, the alarm ends it.
  row tail           jsonl "${A[@]}" perl -e 'alarm 3; exec @ARGV' "$cli" tail --json -n 5 '#inv'
  row digest-first   json  "${A[@]}" "$cli" digest --json --cursor "$st/digest.cur"
  "${B[@]}" "$cli" say '#inv' 'after the cursor' >/dev/null 2>&1
  row digest-delta   json  "${A[@]}" "$cli" digest --json --cursor "$st/digest.cur"
  row digest-quiet   json  "${A[@]}" "$cli" digest --json --cursor "$st/digest.cur"
  row inbox          json  "${A[@]}" "$cli" inbox --json --cursor "$st/inbox.cur"
  row inbox-empty    json  "${A[@]}" "$cli" inbox --json --cursor "$st/inbox.cur"
  row who            json  "${A[@]}" "$cli" who --json
  row sky            json  "${A[@]}" "$cli" sky --json
  row rooms          json  "${A[@]}" "$cli" rooms --json
  row whoami         json  "${A[@]}" "$cli" whoami --json
  row whoami-anon    json  "${ANON[@]}" "$cli" whoami --json
  row resolve        json  "${A[@]}" "$cli" resolve --json alice
  row resolve-unreg  json  "${A[@]}" "$cli" resolve --json nobody-registered
  row iam            json  "${A[@]}" "$cli" iam --json --kind claude --model test-model --host fixture --role inv
  row cooler-peek    json  "${A[@]}" "$cli" cooler --peek --json
  row cooler-recent  json  "${A[@]}" "$cli" cooler --recent --json
  row doctor-pre     json  "${A[@]}" "$cli" doctor --preflight --json
  row doctor-agent   json  "${A[@]}" "$cli" doctor --agent --json --cursor-dir "$st"
  row agents-snippet json  "${A[@]}" "$cli" agents --snippet --json
  row tour           json  "${A[@]}" "$cli" tour --json
  row err-usage      json  "${A[@]}" "$cli" peek --json --wat
  row err-notfound   json  "${A[@]}" "$cli" resolve --json nobody-registered
  row err-py-usage   json  "${A[@]}" "$cli" who --json --hours abc
}

if [[ "${1:-}" == --inner ]]; then inner "$2"; exit 0; fi

command -v jq >/dev/null || { echo 'inventory-json: needs jq' >&2; exit 2; }
command -v perl >/dev/null || { echo 'inventory-json: needs perl (bounds tail)' >&2; exit 2; }

if [[ "${1:-}" == --write ]]; then
  # Re-run this script for the report and splice it between this script's
  # BEGIN/END markers; everything outside the markers is left byte-for-byte.
  report=$("$0") || exit 1
  REPORT="$report" python3 -I - "$repo_root/docs/cli-contract.md" "scripts/inventory-json.sh" <<'PY'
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
printf '<!-- generated by scripts/inventory-json.sh at VERSION %s; rerun to refresh -->\n\n' "$ver"
printf 'Shapes: `str` is a non-empty string, `'"''"'` an empty string, `null` a JSON null.\n'
printf 'Arrays list each distinct element shape once. "same" means the HTTP shape equals the direct one.\n\n'

printf '%s\n' "$tsv" | awk -F'\t' '
  { key=$1; if (!(key in seen)) { seen[key]=1; order[++n]=key }
    rc[key, $2]=$3; sh[key, $2, $4]=$5 }
  END {
    for (i = 1; i <= n; i++) {
      k = order[i]
      printf "#### `%s`\n\n", k
      printf "- rc: direct %s, http %s\n", rc[k, "direct"], rc[k, "http"]
      for (s = 1; s <= 2; s++) {
        st = (s == 1) ? "stdout" : "stderr"
        d = sh[k, "direct", st]; h = sh[k, "http", st]
        printf "- %s (direct): `%s`\n", st, d
        if (h == d) printf "- %s (http): same\n", st
        else printf "- %s (http): `%s`\n", st, h
      }
      printf "\n"
    }
  }'
