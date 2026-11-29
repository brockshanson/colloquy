#!/usr/bin/env bash
set -u

ALLOWED=(LABEL BINDIR LOGDIR PATH USER PYTHON)

die() { printf 'render.sh: %s\n' "$1" >&2; exit 2; }

usage() {
  cat <<'EOF'
usage: deploy/render.sh TEMPLATE [--label X] [--bindir X] [--logdir X]
                                 [--path X] [--user X]

Renders a colloquy service template to stdout, substituting only the
allowlisted tokens @LABEL@ @BINDIR@ @LOGDIR@ @PATH@ @USER@ @PYTHON@. Values may
also come from RENDER_LABEL/RENDER_BINDIR/RENDER_LOGDIR/RENDER_PATH/
RENDER_USER (a flag wins). Defaults: LABEL=sh.colloquy.colloquyd,
PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin. Unknown tokens,
missing values, unused explicit values, and values containing newlines,
control characters, or any of < > & " @ are refused (exit 2). For a
systemd unit (*.service, *.service.in) whitespace and any of % $ \ ' ;
are refused too, and --bindir must be an absolute path. The interpreter is
selected in the rendering shell, including its COLLOQUY_PYTHON override.
EOF
  exit "${1:-2}"
}

is_allowed() {
  local t
  for t in "${ALLOWED[@]}"; do [[ "$1" == "$t" ]] && return 0; done
  return 1
}

assert_value_safe() {
  local name="$1" val="$2"
  [[ -n "$val" ]] || die "value for @$name@ is empty"
  case "$val" in
    *$'\n'*) die "value for @$name@ contains a newline" ;;
    *$'\r'*) die "value for @$name@ contains a carriage return" ;;
    *[\<\>\&\"@]*) die "value for @$name@ contains a forbidden character (one of < > & \" @)" ;;
  esac
  if [[ "$val" == *[$'\x01'-$'\x1f\x7f']* ]]; then
    die "value for @$name@ contains a control character"
  fi
  if [[ $name == PYTHON && $val != /* ]]; then
    die "value for @PYTHON@ must be an absolute path"
  fi
  if [[ $target != launchd ]]; then
    case "$val" in
      *[[:space:]]*) die "value for @$name@ contains whitespace, which systemd splits into separate words" ;;
      *%*) die "value for @$name@ contains '%', a systemd specifier (write the expanded path)" ;;
      *[\$\\\'\;]*) die "value for @$name@ contains one of \$ \\ ' ; which systemd expands or splits on" ;;
    esac
    if [[ $name == BINDIR && $val != /* ]]; then
      die "value for @BINDIR@ must be an absolute path for a systemd unit (got '$val')"
    fi
  fi
}

template=""
declare -A VALUES=()
declare -A EXPLICIT=()  # token -> 1 when the value came from a flag or env

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help) usage 0 ;;
    --label)  [[ $# -ge 2 ]] || die "--label needs a value";  VALUES[LABEL]=$2;  EXPLICIT[LABEL]=1;  shift 2 ;;
    --bindir) [[ $# -ge 2 ]] || die "--bindir needs a value"; VALUES[BINDIR]=$2; EXPLICIT[BINDIR]=1; shift 2 ;;
    --logdir) [[ $# -ge 2 ]] || die "--logdir needs a value"; VALUES[LOGDIR]=$2; EXPLICIT[LOGDIR]=1; shift 2 ;;
    --path)   [[ $# -ge 2 ]] || die "--path needs a value";   VALUES[PATH]=$2;   EXPLICIT[PATH]=1;   shift 2 ;;
    --user)   [[ $# -ge 2 ]] || die "--user needs a value";   VALUES[USER]=$2;   EXPLICIT[USER]=1;   shift 2 ;;
    --*) die "unknown flag: $1" ;;
    *)
      [[ -z "$template" ]] || die "only one template argument allowed (got '$template' and '$1')"
      template=$1; shift ;;
  esac
done

[[ -n "$template" ]] || usage 2
[[ -f "$template" ]] || die "template not found: $template"

case "$template" in
  *.service|*.service.in) target=systemd ;;
  *.plist|*.plist.in)     target=launchd ;;
  *)                      target=both ;;
esac

for tok in "${ALLOWED[@]}"; do
  if [[ $tok != PYTHON && -z "${VALUES[$tok]+x}" ]]; then
    envvar="RENDER_$tok"
    if [[ -n "${!envvar+x}" ]]; then VALUES[$tok]=${!envvar}; EXPLICIT[$tok]=1; fi
  fi
done
[[ -n "${VALUES[LABEL]+x}" ]] || VALUES[LABEL]="sh.colloquy.colloquyd"
[[ -n "${VALUES[PATH]+x}" ]]  || VALUES[PATH]="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

content=$(<"$template")

tokens=()
while IFS= read -r t; do
  [[ -n "$t" ]] && tokens+=("$t")
done < <(printf '%s' "$content" | grep -oE '@[A-Z_]+@' | tr -d '@' | sort -u)

[[ ${#tokens[@]} -gt 0 ]] || die "template contains no @TOKEN@ placeholders: $template"

for tok in "${tokens[@]}"; do
  is_allowed "$tok" || die "unknown token in template: @$tok@"
  if [[ $tok == PYTHON ]]; then
    selector="$(dirname -- "${BASH_SOURCE[0]}")/../hooks/colloquy-python"
    VALUES[PYTHON]=$("$selector") || exit $?
  fi
  [[ -n "${VALUES[$tok]+x}" ]] || die "missing value for @$tok@ (pass --$(printf '%s' "$tok" | tr '[:upper:]' '[:lower:]') or set RENDER_$tok)"
done

for tok in "${!EXPLICIT[@]}"; do
  case " ${tokens[*]} " in
    *" $tok "*) : ;;
    *) die "value given for @$tok@ but this template does not use it" ;;
  esac
done

out=$content
for tok in "${tokens[@]}"; do
  assert_value_safe "$tok" "${VALUES[$tok]}"
  out=${out//"@$tok@"/${VALUES[$tok]}}
done

if printf '%s' "$out" | grep -qE '@[A-Z_]+@'; then
  die "internal error: unsubstituted token survived rendering"
fi

printf '%s\n' "$out"
