# shellcheck shell=bash

# shellcheck disable=SC2034 # the PRIVATE_TERMS_* globals are read by callers
PRIVATE_TERMS_GENERIC_ERE='/Users/|/home/[A-Za-z0-9._-]+'
PRIVATE_TERMS_LOOPBACK_ERE='(127\.0\.0\.1|localhost|\[::1\]):[0-9]+'

private_terms_init() {
  local root=$1 label=${2:-} line ere="" n=0
  PRIVATE_TERMS_FILE=${COLLOQUY_PRIVATE_TERMS:-$root/packaging/private-terms.txt}
  PRIVATE_TERMS_ERE=""
  if [[ ! -f $PRIVATE_TERMS_FILE ]]; then
    PRIVATE_TERMS_STATE=absent
    printf '%sSKIP private-terms: %s absent\n' "${label:+$label: }" "$PRIVATE_TERMS_FILE"
    return 0
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    # Comments are whole lines only: '#' is a legal character in a pattern.
    [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
    ere+="${ere:+|}($line)"
    n=$((n + 1))
  done < "$PRIVATE_TERMS_FILE"
  if (( n == 0 )); then
    PRIVATE_TERMS_STATE=invalid
    printf '%sFAIL private-terms: %s has no patterns\n' "${label:+$label: }" "$PRIVATE_TERMS_FILE" >&2
    return 2
  fi
  # grep exits 2 on a malformed expression; 1 (no match on empty input) is fine.
  local st=0
  grep -iE -- "$ere" </dev/null >/dev/null 2>&1 || st=$?
  if (( st > 1 )); then
    PRIVATE_TERMS_STATE=invalid
    printf '%sFAIL private-terms: %s holds an invalid ERE\n' "${label:+$label: }" "$PRIVATE_TERMS_FILE" >&2
    return 2
  fi
  PRIVATE_TERMS_ERE=$ere
  PRIVATE_TERMS_STATE=loaded
  # Evidence, not a verdict: say how much was loaded, so a truncated file is
  # visible in the log. Only labelled (guard) calls print; the control is quiet.
  [[ -z $label ]] || printf '%s: private-terms: %d pattern(s) from %s\n' "$label" "$n" "$PRIVATE_TERMS_FILE"
  return 0
}

owner_ere() {
  printf '%s%s\n' "$PRIVATE_TERMS_GENERIC_ERE" "${PRIVATE_TERMS_ERE:+|$PRIVATE_TERMS_ERE}"
}

_pt_split() {
  _pt_opts=(); _pt_paths=()
  while (( $# )) && [[ $1 != -- ]]; do _pt_opts+=("$1"); shift; done
  (( $# )) && shift
  _pt_paths=("$@")
  (( ${#_pt_paths[@]} )) || { echo "private-terms: no paths given (use OPTS -- PATH...)" >&2; return 2; }
}

owner_grep() {
  _pt_split "$@" || return 2
  grep -nIiE ${_pt_opts[@]+"${_pt_opts[@]}"} -e "$(owner_ere)" -- "${_pt_paths[@]}"
}

loopback_grep() {
  local out st=0
  _pt_split "$@" || return 2
  out=$(grep -oHnIE ${_pt_opts[@]+"${_pt_opts[@]}"} -e "$PRIVATE_TERMS_LOOPBACK_ERE" -- "${_pt_paths[@]}") || st=$?
  (( st > 1 )) && return "$st"
  out=$(printf '%s\n' "$out" | grep -vE ':7777$' | grep .) || return 1
  printf '%s\n' "$out"
}

owner_scan() {
  local loop=1 st=0 st2=1
  if [[ ${1:-} == --no-loopback ]]; then loop=0; shift; fi
  owner_grep "$@" || st=$?
  (( st > 1 )) && return 2
  if (( loop )); then
    st2=0
    loopback_grep "$@" || st2=$?
    (( st2 > 1 )) && return 2
  fi
  if (( st == 0 || st2 == 0 )); then return 1; fi
  return 0
}

private_terms_control() {
  local dir=$1 pass=1 st
  local s_file=${PRIVATE_TERMS_FILE:-} s_ere=${PRIVATE_TERMS_ERE:-} s_state=${PRIVATE_TERMS_STATE:-}
  mkdir -p "$dir" || return 2
  printf '# control terms\nplanted-term-q7z\n' >"$dir/terms.txt"
  printf 'clean line\nmentions Planted-Term-Q7Z here\n' >"$dir/term.txt"
  printf 'see /home/someone/notes\n' >"$dir/generic.txt"
  printf 'http://127.0.0.1:7777/ is fine\nhttp://127.0.0.1:8123/ is not\n' >"$dir/loop.txt"
  printf 'nothing to see\nhttp://127.0.0.1:7777/health\n' >"$dir/clean.txt"
  COLLOQUY_PRIVATE_TERMS="$dir/terms.txt" private_terms_init "$dir" >/dev/null || pass=0
  [[ ${PRIVATE_TERMS_STATE:-} == loaded ]] || pass=0
  for f in term generic loop; do
    st=0; owner_scan -- "$dir/$f.txt" >/dev/null 2>&1 || st=$?
    (( st == 1 )) || pass=0
  done
  st=0; owner_scan -- "$dir/clean.txt" >/dev/null 2>&1 || st=$?
  (( st == 0 )) || pass=0
  st=0; owner_scan -- "$dir/does-not-exist" >/dev/null 2>&1 || st=$?
  (( st == 2 )) || pass=0
  PRIVATE_TERMS_FILE=$s_file PRIVATE_TERMS_ERE=$s_ere PRIVATE_TERMS_STATE=$s_state
  (( pass ))
}

owner_exempt_reason() {
  case $1 in
    scripts/private-terms.sh)
      echo "defines the generic patterns and plants them in its own positive control" ;;
    scripts/identity-goldens-direct.expected|scripts/identity-goldens-http.expected|scripts/identity-goldens-mixed.expected)
      echo "golden output: the fixture store is FIXTURE/home/messages.db" ;;
    scripts/probe-agent-skill.sh)
      echo "plants a home-directory path as its known-bad skill artifact" ;;
    *) return 1 ;;
  esac
}
