#!/usr/bin/env bash
# hooks/claude/install.sh — opt-in, reversible installer for the Claude
# lifecycle adapter.
#
# Nothing here runs unless a human runs it. It edits exactly one file — the
# Claude settings JSON you point it at — and inside that file it touches only
# the three hook arrays it owns (SessionStart, UserPromptSubmit, SessionEnd),
# identified by the `colloquy-claude-hook` token in the command string. Only
# the top-level "hooks" value is rewritten; every other key keeps its exact
# bytes. A symlinked settings file is edited at its target (the link stays a
# link) and keeps its mode. Before any change the prior file is copied to
# <settings>.colloquy-bak-<timestamp>. `uninstall` removes only entries
# carrying that token, so the file returns to its prior meaning. A settings
# file that install created and uninstall leaves as `{}` is deleted; one that
# existed before is left as `{}`, and uninstall says so.
#
#   ./install.sh install   [options] [--dry-run]
#   ./install.sh uninstall [--config-root DIR | --settings FILE] [--dry-run]
#   ./install.sh status    [--config-root DIR | --settings FILE]
#   ./install.sh print     [options]        # show the command, change nothing
#
# Options (all optional; each is baked into the hook command line so the hook
# never depends on an inherited COLLOQUY_HTTP at run time — contract §8.2):
#   --config-root DIR   Claude config root  (default: ${CLAUDE_CONFIG_DIR:-~/.claude})
#   --settings FILE     settings file       (default: <config-root>/settings.json)
#   --hook PATH         adapter path        (default: this script's sibling)
#   --render PATH       renderer path       (default: adapter's default)
#   --colloquy PATH     colloquy CLI        (default: `colloquy` on PATH, else
#                       the CLI this installer shipped with; always baked
#                       in as an absolute path, so the hook works under a
#                       host whose PATH lacks colloquy)
#   --state-dir DIR     cursor/env state    (default: adapter's XDG default)
#   --http URL          COLLOQUY_HTTP       (default: '' = direct SQLite)
#   --home DIR          COLLOQUY_HOME       (default: see "Store" below)
#   --db FILE           COLLOQUY_DB         (outranks --home, as in the CLI)
#   --prefix P          coin prefix         (default: claude)
#   --timeout N         renderer budget     (default: 5); --prompt-digest MODE: all|off|orient-only|mentions-only
#   --env-file          also write a session-scoped env file (opt-in)
#   --force             proceed past a foreign colloquy hook conflict
#   --dry-run           print the diff install/uninstall would make; write nothing
#
# Store: with neither --db nor --home baked in, the hook follows the
# COLLOQUY_DB / COLLOQUY_HOME that Claude Code hands it, by the CLI's rule.

set -euo pipefail

self_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)

action=${1:-}
case "$action" in
  install|uninstall|status|print) shift ;;
  -h|--help|'') awk 'NR>1 && /^#/{sub(/^# ?/,""); print; next} NR>1{exit}' "$0"; exit 0 ;;
  *) printf 'install.sh: unknown action %s (install|uninstall|status|print)\n' \
       "$action" >&2; exit 2 ;;
esac

config_root=${CLAUDE_CONFIG_DIR:-$HOME/.claude}
settings=''
hook_path="$self_dir/colloquy-claude-hook"
render_path=''
colloquy_path=''
state_dir=''
http_url=''
home_dir=''
db_path=''
prefix='claude'
prompt_digest='all'
timeout='5'
env_file='0'
force='0'
dry_run='0'

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config-root) config_root=$2; shift 2 ;;
    --settings)    settings=$2;    shift 2 ;;
    --hook)        hook_path=$2;   shift 2 ;;
    --render)      render_path=$2; shift 2 ;;
    --colloquy)    colloquy_path=$2; shift 2 ;;
    --state-dir)   state_dir=$2;   shift 2 ;;
    --http)        http_url=$2;    shift 2 ;;
    --home)        home_dir=$2;    shift 2 ;;
    --db)          db_path=$2;     shift 2 ;;
    --dry-run)     dry_run='1';    shift ;;
    --prefix)      prefix=$2;      shift 2 ;;
    --prompt-digest) prompt_digest=$2; shift 2 ;;
    --timeout)     timeout=$2;     shift 2 ;;
    --env-file)    env_file='1';   shift ;;
    --force)       force='1';      shift ;;
    *) printf 'install.sh: unknown option %s\n' "$1" >&2; exit 2 ;;
  esac
done

case "$prompt_digest" in
  all|off|orient-only|mentions-only) ;;
  *) printf 'install.sh: --prompt-digest must be all, off, orient-only or mentions-only\n' >&2; exit 2 ;;
esac

[[ -n "$settings" ]] || settings="$config_root/settings.json"

abspath() { # <path> -> absolute, symlinks not resolved
  local d
  d=$(CDPATH='' cd -- "$(dirname -- "$1")" 2>/dev/null && pwd) || return 1
  printf '%s/%s\n' "$d" "$(basename -- "$1")"
}
resolve_colloquy() { # <value or ''> -> absolute executable path, or fail
  local c=$1 found
  if [[ -z "$c" ]]; then
    found=$(command -v colloquy 2>/dev/null || true)
    if [[ "$found" != */* ]]; then
      for found in "$self_dir/../../colloquy" "$self_dir/../../bin/colloquy" ''; do
        [[ -n "$found" && -f "$found" && -x "$found" ]] && break
      done
    fi
    [[ -n "$found" ]] || return 1
    c=$found
  elif [[ "$c" != */* && "$c" != '~'* ]]; then
    found=$(command -v -- "$c" 2>/dev/null || true)
    [[ "$found" == */* ]] || return 1
    c=$found
  fi
  [[ "$c" == '~'* ]] && c="$HOME${c#\~}"
  [[ -f "$c" && -x "$c" ]] || return 1
  abspath "$c"
}

if [[ "$action" == install || "$action" == print ]]; then
  if [[ ! -x "$hook_path" ]]; then
    printf 'install.sh: adapter not executable: %s\n' "$hook_path" >&2
    exit 1
  fi
  given_colloquy=$colloquy_path
  if ! colloquy_path=$(resolve_colloquy "$given_colloquy"); then
    if [[ -n "$given_colloquy" ]]; then
      printf 'install.sh: --colloquy %s is not an executable file or a command on PATH\n' \
        "$given_colloquy" >&2
    else
      printf 'install.sh: colloquy CLI not found on PATH or next to this installer;\n' >&2
      printf '           pass --colloquy /absolute/path/to/colloquy\n' >&2
    fi
    exit 1
  fi
  if [[ -n "${COLLOQUY_HTTP:-}" && -z "$http_url" ]]; then
    printf 'install.sh: NOTE — COLLOQUY_HTTP is set in this shell (%s) but the\n' \
      "$COLLOQUY_HTTP" >&2
    printf '           hook will NOT inherit it. Re-run with --http "$COLLOQUY_HTTP"\n' >&2
    printf '           if you want the hook to read through the daemon.\n' >&2
  fi
  for v in COLLOQUY_DB COLLOQUY_HOME; do
    [[ -n "${!v:-}" ]] || continue
    if [[ -z "$db_path" && -z "$home_dir" ]]; then
      printf 'install.sh: NOTE — %s is set in this shell (%s). The hook follows it\n' \
        "$v" "${!v}" >&2
      printf '           only if Claude Code inherits it too; to pin it, re-run with\n' >&2
    else
      printf 'install.sh: NOTE — %s is set in this shell (%s), but the hook is\n' \
        "$v" "${!v}" >&2
      printf '           pinned to the store you passed and will NOT read it; to match\n' >&2
      printf '           this shell, re-run with\n' >&2
    fi
    if [[ "$v" == COLLOQUY_DB ]]; then
      printf '           --db "$COLLOQUY_DB".\n' >&2
    else
      printf '           --home "$COLLOQUY_HOME".\n' >&2
    fi
  done
fi

selector="$(dirname -- "${BASH_SOURCE[0]}")/../colloquy-python"
python=$("$selector") || exit $?

if [[ "$action" == install && "$dry_run" == 0 ]]; then
  mkdir -p -- "$(dirname -- "$settings")"
fi

CQ_ACTION=$action CQ_SETTINGS=$settings CQ_HOOK=$hook_path CQ_PYTHON=$python \
CQ_RENDER=$render_path CQ_COLLOQUY=$colloquy_path CQ_STATE=$state_dir \
CQ_HTTP=$http_url CQ_HOME=$home_dir CQ_DB=$db_path CQ_PREFIX=$prefix \
CQ_PROMPT_DIGEST=$prompt_digest CQ_TIMEOUT=$timeout CQ_ENVFILE=$env_file CQ_FORCE=$force CQ_DRYRUN=$dry_run \
"$python" -I - <<'PY'
import difflib
import json
import os
import re
import shlex
import stat
import sys
import time

MARKER = "colloquy-claude-hook"
# Appended to our command lines only when install CREATED the settings file,
# so uninstall knows whether an emptied `{}` is its to delete. A trailing
# shell comment: Claude runs the command through a shell, which ignores it,
# and no second file is written beside the settings.
CREATED = "  # colloquy-claude-hook: install created this file"
EVENTS = ("SessionStart", "UserPromptSubmit", "SessionEnd")

action   = os.environ["CQ_ACTION"]
path     = os.environ["CQ_SETTINGS"]
force    = os.environ["CQ_FORCE"] == "1"
dry_run  = os.environ.get("CQ_DRYRUN") == "1"


def die(msg, code=1):
    sys.stderr.write("install.sh: %s\n" % msg)
    sys.exit(code)


def build_command():
    argv = [os.environ["CQ_PYTHON"], "-I",
            os.path.abspath(os.path.expanduser(os.environ["CQ_HOOK"]))]
    for flag, key in (("--render", "CQ_RENDER"), ("--colloquy", "CQ_COLLOQUY"),
                      ("--state-dir", "CQ_STATE"), ("--home", "CQ_HOME"),
                      ("--db", "CQ_DB")):
        value = os.environ.get(key, "")
        if not value:
            continue
        # Paths are pinned absolutely so the hook depends on neither
        # Claude's cwd nor its PATH (--colloquy arrives already resolved).
        if "/" in value or value.startswith("~"):
            value = os.path.abspath(os.path.expanduser(value))
        argv += [flag, value]
    # --http is ALWAYS emitted, empty included: explicit transport, never
    # inherited (contract §8.2).
    argv += ["--http", os.environ.get("CQ_HTTP", "")]
    argv += ["--prefix", os.environ.get("CQ_PREFIX", "claude")]
    argv += ["--prompt-digest", os.environ.get("CQ_PROMPT_DIGEST", "all")]
    argv += ["--timeout", os.environ.get("CQ_TIMEOUT", "5")]
    if os.environ.get("CQ_ENVFILE") == "1":
        argv.append("--env-file")
    return "COLLOQUY_PYTHON=" + shlex.quote(argv[0]) + " " + shlex.join(argv)


def load():
    """(data, text, existed). text is the file's exact contents, which the
    write path splices rather than re-serializes."""
    if not os.path.exists(path):
        return {}, "", False
    try:
        with open(path, "r", encoding="utf-8", newline="") as fh:
            text = fh.read()
    except (OSError, UnicodeDecodeError) as exc:
        die("cannot read %s: %s" % (path, exc))
    if not text.strip():
        return {}, text, True
    try:
        data = json.loads(text)
    except ValueError as exc:
        die("%s is not valid JSON (%s) — refusing to touch it" % (path, exc))
    if not isinstance(data, dict):
        die("%s does not contain a JSON object — refusing to touch it" % path)
    return data, text, True


def entries_of(data, event):
    hooks = data.get("hooks")
    if not isinstance(hooks, dict):
        return []
    got = hooks.get(event)
    return got if isinstance(got, list) else []


def is_ours(matcher_entry):
    for h in (matcher_entry.get("hooks") or []):
        if isinstance(h, dict) and MARKER in str(h.get("command", "")):
            return True
    return False


def we_created(data):
    for event in EVENTS:
        for e in entries_of(data, event):
            if isinstance(e, dict) and is_ours(e):
                for h in (e.get("hooks") or []):
                    if isinstance(h, dict) and str(h.get("command", "")).endswith(CREATED):
                        return True
    return False


def mentions_colloquy(matcher_entry):
    for h in (matcher_entry.get("hooks") or []):
        if isinstance(h, dict) and "colloquy" in str(h.get("command", "")):
            return True
    return False


def strip_ours(data):
    """Drop only our entries; leave every other entry and key untouched."""
    removed = 0
    hooks = data.get("hooks")
    if not isinstance(hooks, dict):
        return 0
    for event in EVENTS:
        got = hooks.get(event)
        if not isinstance(got, list):
            continue
        kept = [e for e in got if not (isinstance(e, dict) and is_ours(e))]
        removed += len(got) - len(kept)
        if kept:
            hooks[event] = kept
        else:
            # An array we emptied was ours alone; removing the now-empty key
            # is what restores the file's prior meaning.
            del hooks[event]
    if not hooks:
        del data["hooks"]
    return removed


# ---- byte-preserving edit of the top-level "hooks" member
# json.dump of the whole object reformatted every key a human (or a dotfiles
# manager) wrote. Instead, locate the top-level members by span and replace,
# insert, or delete only the "hooks" one; every other byte is kept.

_WS = re.compile(r"[ \t\n\r]*")


def _members(text):
    """(open_idx, close_idx, [(key, member_start, value_start, value_end)])."""
    dec = json.JSONDecoder()
    i = _WS.match(text, 0).end()
    if i >= len(text) or text[i] != "{":
        raise ValueError("no top-level object")
    open_idx = i
    i = _WS.match(text, i + 1).end()
    members = []
    if text[i] == "}":
        return open_idx, i, members
    while True:
        mstart = i
        key, i = dec.raw_decode(text, i)
        i = _WS.match(text, i).end()
        if text[i] != ":":
            raise ValueError("expected ':' at %d" % i)
        i = _WS.match(text, i + 1).end()
        vstart = i
        _, i = dec.raw_decode(text, i)
        members.append((key, mstart, vstart, i))
        i = _WS.match(text, i).end()
        if text[i] == ",":
            i = _WS.match(text, i + 1).end()
            continue
        if text[i] == "}":
            return open_idx, i, members
        raise ValueError("expected ',' or '}' at %d" % i)


def _line_indent(text, idx):
    """Whitespace from the line start to idx, or None if idx is not the first
    non-blank character on its line."""
    start = text.rfind("\n", 0, idx) + 1
    lead = text[start:idx]
    return lead if lead.strip() == "" else None


def _render(value, unit, base):
    return json.dumps(value, indent=unit, ensure_ascii=False).replace(
        "\n", "\n" + base)


def splice_hooks(text, hooks):
    """text with only its top-level "hooks" value set to `hooks` (None
    removes the member). Falls back to None when the text cannot be split
    safely; the caller then refuses rather than reformatting."""
    try:
        open_idx, close_idx, members = _members(text)
    except (ValueError, IndexError):
        return None
    keys = [m[0] for m in members]
    if keys.count("hooks") > 1:
        return None  # json.loads keeps the last; editing either is a guess
    unit = 2
    if members:
        lead = _line_indent(text, members[0][1])
        if lead:
            unit = len(lead.expandtabs(8))
    if "hooks" in keys:
        n = keys.index("hooks")
        _, mstart, vstart, vend = members[n]
        if hooks is not None:
            base = _line_indent(text, mstart) or ""
            return text[:vstart] + _render(hooks, unit, base) + text[vend:]
        if n > 0:
            return text[:members[n - 1][3]] + text[vend:]
        if len(members) > 1:
            return text[:mstart] + text[members[1][1]:]
        return text[:open_idx + 1] + text[close_idx:]
    if hooks is None:
        return text
    if members:
        last = members[-1]
        lead = _line_indent(text, last[1])
        sep = ("\n" + lead) if lead is not None else " "
        base = lead or ""
        member = '"hooks": ' + _render(hooks, unit, base)
        return text[:last[3]] + "," + sep + member + text[last[3]:]
    pad = " " * unit
    return (text[:open_idx + 1] + "\n" + pad + '"hooks": '
            + _render(hooks, unit, pad) + "\n" + text[close_idx:])


def new_text_for(data, old_text):
    if not old_text.strip():
        return json.dumps(data, indent=2) + "\n"
    out = splice_hooks(old_text, data.get("hooks"))
    if out is None:
        die("cannot isolate the top-level \"hooks\" key in %s (duplicate "
            "keys?) — refusing to reformat the whole file" % path)
    return out


def _backup(real, mode):
    """Copy the prior bytes beside the settings path, same mode, never
    overwriting an earlier backup."""
    stamp = time.strftime("%Y%m%dT%H%M%S")
    base = os.path.abspath(path) + ".colloquy-bak-" + stamp
    for n in range(100):
        bak = base if n == 0 else "%s-%d" % (base, n)
        try:
            fd = os.open(bak, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
        except FileExistsError:
            continue
        try:
            with open(real, "rb") as src:
                os.write(fd, src.read())
            os.fchmod(fd, mode)
        finally:
            os.close(fd)
        return bak
    die("could not choose a backup name beside %s" % path)


def write(new_text, old_text, existed):
    """Write only when something changed; follow a symlink to its target,
    keep the target's mode, back up the prior bytes first. --dry-run prints
    the diff instead and writes nothing."""
    if new_text == old_text:
        return False
    if dry_run:
        sys.stdout.writelines(difflib.unified_diff(
            old_text.splitlines(True), new_text.splitlines(True),
            fromfile=path, tofile="%s (after %s)" % (path, action)))
        if not new_text.endswith("\n"):
            sys.stdout.write("\n")
        return True
    # realpath: os.replace() onto a symlink replaces the LINK with a plain
    # file — the dotfiles-managed settings.json case. Edit the target.
    real = os.path.realpath(path)
    if existed:
        mode = stat.S_IMODE(os.stat(real).st_mode)
        bak = _backup(real, mode)
        print("%s: backed up %s to %s" % (action, path, bak))
    else:
        umask = os.umask(0)
        os.umask(umask)
        mode = 0o666 & ~umask
    tmp = real + ".colloquy-tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC
                 | getattr(os, "O_NOFOLLOW", 0), 0o600)
    try:
        os.write(fd, new_text.encode("utf-8"))
        os.fchmod(fd, mode)
        os.fsync(fd)
    finally:
        os.close(fd)
    os.replace(tmp, real)
    return True


if action == "status":
    data, _, _ = load()
    found = 0
    for event in EVENTS:
        for e in entries_of(data, event):
            if isinstance(e, dict) and is_ours(e):
                found += 1
                # The adapter's own hook, not the group's first one: a
                # shared matcher group can hold other tools' hooks before
                # ours.
                cmd = next((h.get("command") for h in (e.get("hooks") or [])
                            if isinstance(h, dict)
                            and MARKER in str(h.get("command", ""))), "?")
                print("installed: %s -> %s" % (event, cmd))
    if not found:
        print("not installed in %s" % path)
    sys.exit(0 if found else 1)

if action == "print":
    print(build_command())
    print("# SessionStart matcher: startup|resume|clear|compact")
    sys.exit(0)

if action == "uninstall":
    if not os.path.exists(path):
        print("uninstall: %s does not exist; nothing to do" % path)
        sys.exit(0)
    data, text, existed = load()
    created = we_created(data)
    removed = strip_ours(data)
    noun = "y" if removed == 1 else "ies"
    if not data and created:
        if dry_run:
            print("uninstall: would remove %d colloquy hook entr%s; %s was "
                  "created by install and would be deleted" % (removed, noun, path))
            sys.exit(0)
        os.unlink(path)
        print("uninstall: removed %d colloquy hook entr%s; %s was created by "
              "install and is now empty, so it was deleted" % (removed, noun, path))
        sys.exit(0)
    if removed:
        write(new_text_for(data, text), text, existed)
    verb = "would remove" if dry_run else "removed"
    if not data:
        print("uninstall: %s %d colloquy hook entr%s from %s; it is now {} "
              "and was kept because it existed before install"
              % (verb, removed, noun, path))
    else:
        print("uninstall: %s %d colloquy hook entr%s from %s "
              "(all other configuration untouched)" % (verb, removed, noun, path))
    sys.exit(0)

# ---- install -------------------------------------------------------------
data, text, existed = load()

# Conflict-aware: a colloquy-ish hook we do not own is a human decision.
conflicts = []
for event in EVENTS:
    for e in entries_of(data, event):
        if isinstance(e, dict) and mentions_colloquy(e) and not is_ours(e):
            conflicts.append(event)
if conflicts and not force:
    die("a non-adapter colloquy hook already exists on %s in %s; "
        "resolve it or re-run with --force"
        % (", ".join(sorted(set(conflicts))), path), 3)

command = build_command()
# Created now, or by an earlier install whose entries say so: either way the
# file is still install's to delete once it is empty again.
suffix = CREATED if (not existed or we_created(data)) else ""
strip_ours(data)  # idempotence: replace our entries rather than accumulate

hooks = data.setdefault("hooks", {})
if not isinstance(hooks, dict):
    die("%s has a non-object 'hooks' key — refusing to touch it" % path)


def add(event, entry):
    got = hooks.get(event)
    if not isinstance(got, list):
        got = []
    got.append(entry)
    hooks[event] = got


add("SessionStart", {
    "matcher": "startup|resume|clear|compact",
    "hooks": [{"type": "command", "command": command + " --event SessionStart" + suffix,
               "timeout": 15}],
})
add("UserPromptSubmit", {
    "hooks": [{"type": "command", "command": command + " --event UserPromptSubmit" + suffix,
               "timeout": 15}],
})
add("SessionEnd", {
    "hooks": [{"type": "command", "command": command + " --event SessionEnd" + suffix,
               "timeout": 10}],
})
changed = write(new_text_for(data, text), text, existed)
if dry_run:
    print("install: dry run — %s left unchanged%s"
          % (path, "" if changed else " (already installed as shown)"))
    sys.exit(0)
if changed:
    print("install: wrote 3 colloquy hook entries to %s" % path)
else:
    print("install: %s already has these 3 entries; nothing written" % path)
print("install: command = %s" % command)
print("install: reverse with `install.sh uninstall --settings %s`" % path)
PY
