#!/usr/bin/env python3
"""Comment ratchet for the files that ship in the public export.

Counts non-functional comment lines per shipped file and holds each count to
packaging/comment-baseline.tsv. The gate fails when a file has more comment
lines than its baseline, or when a file with no baseline entry has any. The
baseline only goes down: --update-baseline rewrites it from the current tree
and refuses if any count would rise.

  scripts/lint-comments.py                    check the tree against the baseline
  scripts/lint-comments.py --update-baseline  lower the baseline to the tree
  scripts/lint-comments.py --init-baseline    create the baseline (only when none exists)
  scripts/lint-comments.py --inventory        TSV of every comment: file, line, kind, text
  scripts/lint-comments.py --root DIR         scan DIR (an extracted export) instead

Functional comments are never counted: shebangs, ShellCheck and Hadolint
directives, SPDX headers, encoding and editor lines, lint and type pragmas. Prose
(Markdown) and golden files are out of scope. Heredoc bodies are data, not
comments, and are skipped.

Exit codes: 0 clean, 1 a count rose or a new file has comments, 2 usage.
"""

import argparse
import fnmatch
import io
import os
import re
import subprocess
import sys
import tokenize

BASELINE = "packaging/comment-baseline.tsv"
EXCLUDE = "packaging/public-export.exclude"
OVERLAY = "packaging/private-export.exclude"

FUNCTIONAL = re.compile(
    r"^("
    r"#\s*(shellcheck\s|hadolint\s+ignore=)|"
    r"(?:#|//|/\*)\s*SPDX-License-Identifier:\s*\S|"
    r"#\s*(vim?|ex):|"
    r"#\s*(noqa|type:|pylint:|pragma:|fmt:|mypy:|ruff:|syntax=)|"
    r"//\s*@ts-|/[/*]\s*eslint|///\s*<reference|//\s*prettier-ignore)",
    re.I,
)
PYTHON_ENCODING = re.compile(r"^#.*?coding[:=][ \t]*[-\w.]+", re.ASCII)

HASH_EXT = {".sh", ".yml", ".yaml", ".toml", ".mk"}
FULLLINE_NAMES = {".gitignore", ".dockerignore"}
FULLLINE_EXT = {".exclude", ".service", ".gitignore", ".dockerignore", ".txt", ".tsv"}
SLASH_EXT = {".js", ".ts", ".mjs", ".cjs"}
XML_EXT = {".plist", ".xml"}
SKIP_EXT = {".md", ".json", ".expected", ".jsonl"}


def language(path, head):
    name = os.path.basename(path)
    base = name[:-3] if name.endswith(".in") else name
    ext = os.path.splitext(base)[1]
    if ext in SKIP_EXT or name in ("LICENSE", "VERSION") or name.endswith("LICENSE"):
        return None
    if ext == ".py":
        return "python"
    if ext in SLASH_EXT:
        return "slash"
    if ext in XML_EXT:
        return "xml"
    if name in FULLLINE_NAMES or ext in FULLLINE_EXT:
        return "fullline"
    if name == "Dockerfile" or ext in (".yml", ".yaml", ".toml"):
        return "hash1"
    if name == "Makefile" or ext in HASH_EXT:
        return "shell"
    if head.startswith("#!"):
        return "python" if "python" in head.split("\n", 1)[0] else "shell"
    return None


def scan_python(text):
    out = []
    try:
        for tok in tokenize.generate_tokens(io.StringIO(text).readline):
            if tok.type == tokenize.COMMENT:
                out.append((tok.start[0], tok.string))
    except (tokenize.TokenError, IndentationError, SyntaxError):
        return scan_shell(text)
    return out


HEREDOC = re.compile(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\2")


def scan_shell(text, multiline=True):
    out = []
    pending = []
    heredoc = None
    quote = None
    for n, line in enumerate(text.split("\n"), 1):
        if heredoc:
            term, strip = heredoc
            if (line.lstrip("\t") if strip else line) == term:
                heredoc = pending.pop(0) if pending else None
            continue
        if not multiline:
            quote = None
        i = 0
        while i < len(line):
            c = line[i]
            if quote == "'":
                if c == "'":
                    quote = None
            elif quote == '"':
                if c == "\\":
                    i += 1
                elif c == '"':
                    quote = None
            else:
                if c == "\\":
                    i += 1
                elif c in "'\"":
                    quote = c
                elif c == "#" and (i == 0 or line[i - 1] in " \t;&|"):
                    out.append((n, line[i:]))
                    break
                elif line.startswith("<<<", i):
                    i += 2
                elif line.startswith("<<", i):
                    m = HEREDOC.match(line, i)
                    if m:
                        pending.append((m.group(3), m.group(1) == "-"))
                        i = m.end() - 1
            i += 1
        if pending and heredoc is None:
            heredoc = pending.pop(0)
    return out


def scan_hash1(text):
    out = []
    triple = None
    for n, line in enumerate(text.split("\n"), 1):
        rest = line
        if triple:
            k = rest.find(triple)
            if k < 0:
                continue
            rest = " " * (k + 3) + rest[k + 3:]
            triple = None
        for delim in ('"""', "'''"):
            k = rest.find(delim)
            if k >= 0 and rest.find(delim, k + 3) < 0:
                head = scan_shell(rest[:k], multiline=False)
                out += [(n, body) for _, body in head]
                triple = delim
                break
        else:
            out += [(n, body) for _, body in scan_shell(rest, multiline=False)]
    return out


def scan_fullline(text):
    return [(n, l.strip()) for n, l in enumerate(text.split("\n"), 1)
            if l.lstrip().startswith(("#", ";"))]


def scan_slash(text):
    out = []
    i, n, line = 0, len(text), 1
    quote = None
    while i < n:
        c = text[i]
        if c == "\n":
            line += 1
        if quote:
            if c == "\\":
                i += 1
                if i < n and text[i] == "\n":
                    line += 1
            elif c == quote:
                quote = None
        elif c in "'\"`":
            quote = c
        elif text.startswith("//", i):
            j = text.find("\n", i)
            j = n if j < 0 else j
            out.append((line, text[i:j]))
            i = j
            continue
        elif text.startswith("/*", i):
            j = text.find("*/", i + 2)
            j = n if j < 0 else j + 2
            for k, part in enumerate(text[i:j].split("\n")):
                out.append((line + k, part.strip()))
            line += text[i:j].count("\n")
            i = j
            continue
        i += 1
    return out


def scan_xml(text):
    out = []
    for m in re.finditer(r"<!--.*?-->", text, re.S):
        start = text.count("\n", 0, m.start()) + 1
        for k, part in enumerate(m.group(0).split("\n")):
            out.append((start + k, part.strip()))
    return out


SCANNERS = {"python": scan_python, "shell": scan_shell, "hash1": scan_hash1,
            "fullline": scan_fullline, "slash": scan_slash, "xml": scan_xml}


HELP_IDIOM = re.compile(r"awk 'NR>1 && /\^#/|sed -n '/\^# Usage:/")


def help_header(text):
    """Lines 2.. of a leading comment block that the script prints as its
    own --help. Those comments are output, so they are functional."""
    if not HELP_IDIOM.search(text):
        return set()
    lines = text.split("\n")
    out = set()
    for n, l in enumerate(lines[1:], 2):
        if not l.startswith("#"):
            break
        out.add(n)
    return out


def comments(path):
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except (UnicodeDecodeError, OSError):
        return []
    lang = language(path, text[:200])
    if not lang:
        return []
    rows = []
    helprows = help_header(text) if lang == "shell" else set()
    first_two = text.split("\n", 2)[:2]
    for n, body in SCANNERS[lang](text):
        body = body.rstrip()
        encoding = (lang == "python" and n <= 2 and PYTHON_ENCODING.match(body)
                    and first_two[n - 1].lstrip().startswith("#")
                    and (n == 1 or first_two[0].lstrip().startswith("#") or not first_two[0].strip()))
        functional = (n == 1 and body.startswith("#!")) or n in helprows or FUNCTIONAL.match(body) or encoding
        kind = "functional" if functional else "comment"
        rows.append((n, kind, body))
    return rows


def help_missing(path):
    try:
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
    except (UnicodeDecodeError, OSError):
        return False
    return bool(HELP_IDIOM.search(text)) and language(path, text[:200]) == "shell" and not help_header(text)


def self_test():
    import tempfile
    ok = True
    with tempfile.TemporaryDirectory() as d:
        os.makedirs(os.path.join(d, "packaging"))
        def put(name, body):
            with open(os.path.join(d, name), "w", encoding="utf-8") as fh:
                fh.write(body)
        put("a.sh", "#!/usr/bin/env bash\n# shellcheck disable=SC2086\necho hi  # says hi\n# a note\ncat <<'EOF'\n# not a comment\nEOF\n")
        put("here.sh", "read -r word <<< source\n# still a comment\n")
        put("b.py", "#!/usr/bin/env python3\n# a note\nx = '# not a comment'  # trailing\n")
        put("coding.py", "#!/usr/bin/env python3\n# coding: utf-8\nx = 1\n# coding: a normal comment here\n")
        put("license.sh", "# SPDX-License-Identifier: MIT\n# mention SPDX-License-Identifier in prose\n")
        put("Dockerfile", "# hadolint ignore=DL3008\nFROM debian:stable-slim\n")
        put("c.toml", 'k = """\n# template, not a comment\n"""\n# real\n')
        put("help.sh", "#!/usr/bin/env bash\n# help.sh - usage text\nawk 'NR>1 && /^#/{print}' \"$0\"\n")
        put("nohelp.sh", "#!/usr/bin/env bash\nawk 'NR>1 && /^#/{print}' \"$0\"\n")
        want = {"a.sh": 2, "here.sh": 1, "b.py": 2, "coding.py": 1,
                "license.sh": 1, "Dockerfile": 0, "c.toml": 1, "help.sh": 0}
        observed = counts(d)
        got = {f: observed.get(f, 0) for f in want}
        if got != want:
            print(f"lint-comments: self-test FAIL counts {got} != {want}")
            ok = False
        if not help_missing(os.path.join(d, "nohelp.sh")) or help_missing(os.path.join(d, "help.sh")):
            print("lint-comments: self-test FAIL empty-help detection")
            ok = False
        write_baseline(d, {"a.sh": 1})
        if not [f for f, c in counts(d).items() if c > read_baseline(d).get(f, 0)]:
            print("lint-comments: self-test FAIL a count above baseline was not flagged")
            ok = False
    print("lint-comments: self-test " + ("OK (counts, heredoc, toml strings, help headers, ratchet)" if ok else "FAILED"))
    return 0 if ok else 1


def load_excludes(root):
    out = []
    for name in (EXCLUDE, OVERLAY):
        path = os.path.join(root, name)
        if not os.path.exists(path):
            if name == OVERLAY and os.path.exists(os.path.join(root, EXCLUDE)):
                print("lint-comments: WARN no overlay at %s; using the public exclude list only" % OVERLAY,
                      file=sys.stderr)
            continue
        with open(path, encoding="utf-8") as fh:
            out += [l.strip() for l in fh if l.strip() and not l.lstrip().startswith("#")]
    return out


def excluded(path, excludes):
    for e in excludes:
        if e.endswith("/"):
            if path.startswith(e):
                return True
        elif fnmatch.fnmatchcase(path, e):
            return True
    return False


def shipped(root):
    try:
        res = subprocess.run(["git", "-C", root, "ls-files", "-z"],
                             capture_output=True, text=True, check=True)
        files = [f for f in res.stdout.split("\0") if f]
    except (OSError, subprocess.CalledProcessError):
        files = []
        for d, dirs, names in os.walk(root):
            dirs[:] = [x for x in dirs if x != ".git"]
            for nm in names:
                files.append(os.path.relpath(os.path.join(d, nm), root))
    ex = load_excludes(root)
    return sorted(f for f in files if not excluded(f, ex)
                  and os.path.isfile(os.path.join(root, f)))


def counts(root):
    result = {}
    for f in shipped(root):
        c = sum(1 for _, kind, _ in comments(os.path.join(root, f)) if kind == "comment")
        if c:
            result[f] = c
    return result


def read_baseline(root):
    path = os.path.join(root, BASELINE)
    base = {}
    if os.path.exists(path):
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                if line.startswith("file\t") or not line.strip():
                    continue
                f, c = line.rstrip("\n").split("\t")
                base[f] = int(c)
    return base


def write_baseline(root, data):
    with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as fh:
        fh.write("file\tcomment_lines\n")
        for f in sorted(data):
            fh.write(f"{f}\t{data[f]}\n")


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--root", default=None)
    g = ap.add_mutually_exclusive_group()
    g.add_argument("--update-baseline", action="store_true")
    g.add_argument("--inventory", action="store_true")
    g.add_argument("--self-test", action="store_true")
    g.add_argument("--init-baseline", action="store_true")
    args = ap.parse_args()
    root = args.root or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

    if args.inventory:
        w = sys.stdout
        w.write("file\tline\tkind\ttext\n")
        for f in shipped(root):
            for n, kind, body in comments(os.path.join(root, f)):
                w.write(f"{f}\t{n}\t{kind}\t{body.replace(chr(9), ' ')}\n")
        return 0

    if args.self_test:
        return self_test()

    if args.init_baseline:
        if os.path.exists(os.path.join(root, BASELINE)):
            print(f"lint-comments: REFUSED {BASELINE} exists; use --update-baseline, which only lowers it", file=sys.stderr)
            return 1
        now = counts(root)
        write_baseline(root, now)
        print(f"lint-comments: baseline created: {sum(now.values())} comment line(s) in {len(now)} file(s)")
        return 0

    now = counts(root)
    base = read_baseline(root)
    helpless = [f for f in shipped(root) if help_missing(os.path.join(root, f))]
    for f in helpless:
        print(f"lint-comments: FAIL {f}: prints its header as --help, but the header is empty")
    rises = [(f, base.get(f, 0), c) for f, c in sorted(now.items()) if c > base.get(f, 0)]

    if args.update_baseline:
        if rises:
            for f, b, c in rises:
                print(f"lint-comments: REFUSED {f}: {c} comment line(s) > baseline {b}", file=sys.stderr)
            print("lint-comments: the baseline only goes down; delete the new comments instead", file=sys.stderr)
            return 1
        write_baseline(root, now)
        print(f"lint-comments: baseline lowered: {sum(base.values())} -> {sum(now.values())} "
              f"comment line(s) in {len(now)} file(s)")
        return 0

    for f, b, c in rises:
        what = "new commented file" if f not in base else f"baseline {b}"
        print(f"lint-comments: FAIL {f}: {c} comment line(s), {what}")
    lower = [f for f in base if now.get(f, 0) < base[f]]
    total = sum(now.values())
    if rises or helpless:
        print(f"lint-comments: {len(rises)} file(s) over baseline, {len(helpless)} empty help header(s); remove the comments "
              "(see .claude/skills/delete-comment/SKILL.md)")
        return 1
    note = f"; {len(lower)} file(s) below baseline, run --update-baseline to lock it in" if lower else ""
    print(f"lint-comments: PASS {total} comment line(s) in {len(now)} file(s), none over baseline{note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
