#!/usr/bin/env python3
"""probe-doc-links.py — every relative link in the shipped docs resolves

THE DEFECT THIS HOLDS SHUT
  make install put README, AUDIT and the rest flat into share/doc/colloquy/,
  so AUDIT's evidence links (../scripts/..., ../bin/...) and README's links
  into docs/, deploy/ and hooks/ pointed at nothing on the installed machine:
  37 of AUDIT's 39 on v0.16.0. Separately, README and CONTRIBUTING cited
  docs the tarball never carried (docs/STATUS.md,
  docs/agent-identity-design.md, CLAUDE.md). Both were found by review
  rather than by any check.

WHAT IT CHECKS
  The doc set install places (README.md, CONTRIBUTING.md, SECURITY.md,
  CHANGELOG.md, docs/install.md, docs/AUDIT.md, docs/mcp-stpa.md), each at
  its artifact-relative path under ROOT:
    - every inline or reference-style Markdown link whose target has no URL
      scheme resolves, relative to the citing file, to a file or directory
      under ROOT (a #fragment is stripped; a bare #anchor is skipped);
    - every backticked citation of a Markdown file (`docs/STATUS.md`,
      `CLAUDE.md`) resolves relative to ROOT, the way prose cites it.
  A doc of the set that is absent is itself a failure, so a layout change
  cannot pass by moving the files out of view.

  ROOT is the extracted tarball root (--tree DIR, or --tarball FILE, which
  extracts to a temporary directory) or an installed doc directory
  (--installed PREFIX checks PREFIX/share/doc/colloquy).

  --list-targets DIR prints the doc set plus every file it references,
  artifact-relative, one per line; make install places exactly those under
  share/doc/colloquy/, so the docs and the links' targets cannot drift apart.

  --self-test plants one dead link and one dead backtick citation in a
  scratch tree and requires both to be reported, so a parser that matches
  nothing cannot pass vacuously.

Exit 0 clean, 1 dead links (each printed as FILE:LINE: target), 2 usage.
"""

import os
import re
import sys
import tarfile
import tempfile

DOC_SET = (
    "README.md",
    "CONTRIBUTING.md",
    "SECURITY.md",
    "CHANGELOG.md",
    "docs/install.md",
    "docs/AUDIT.md",
    "docs/mcp-stpa.md",
)

INLINE = re.compile(r"\]\(\s*<?([^)\s>]+)>?(?:\s+\"[^\"]*\")?\s*\)")
REFDEF = re.compile(r"^\s{0,3}\[[^\]]+\]:\s*<?(\S+?)>?(?:\s|$)")
BACKTICK = re.compile(r"`([A-Za-z0-9_./-]+\.md)`")
SCHEME = re.compile(r"^[A-Za-z][A-Za-z0-9+.-]*:")
FENCE = re.compile(r"^\s*(```|~~~)")


def targets(text):
    """Yield (line_number, kind, target) for every candidate reference."""
    in_fence = False
    for number, line in enumerate(text.splitlines(), 1):
        if FENCE.match(line):
            in_fence = not in_fence
            continue
        if in_fence:
            continue
        for match in INLINE.finditer(line):
            yield number, "link", match.group(1)
        match = REFDEF.match(line)
        if match:
            yield number, "link", match.group(1)
        for match in BACKTICK.finditer(line):
            yield number, "cite", match.group(1)


# Backticked names that are not paths in this project: README tells the
# reader what to paste into THEIR OWN agent instruction files. Named pairs
# with a reason, never a pattern, so a real citation is never hidden.
CITE_EXEMPT = {
    ("README.md", "AGENTS.md"): "the reader's own agent file, not a repo path",
    ("README.md", "GEMINI.md"): "the reader's own agent file, not a repo path",
}


def references(root, rel, path):
    """Yield (line, target, resolved) for each relative reference in a doc."""
    with open(path, encoding="utf-8") as handle:
        text = handle.read()
    base = os.path.dirname(path)
    for number, kind, target in targets(text):
        if kind == "link":
            if SCHEME.match(target) or target.startswith("#"):
                continue
            target = target.split("#", 1)[0]
            if not target:
                continue
            resolved = os.path.normpath(os.path.join(base, target))
        else:
            if (rel, target) in CITE_EXEMPT:
                continue
            resolved = os.path.normpath(os.path.join(root, target))
        yield number, target, resolved


def inside(root, resolved):
    real_root = os.path.realpath(root)
    return os.path.commonpath([real_root, os.path.realpath(resolved)]) == real_root


def check(root, flat_fallback=False):
    dead = []
    for rel in DOC_SET:
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            flat = os.path.join(root, os.path.basename(rel))
            if flat_fallback and flat != path and os.path.isfile(flat):
                # An install that flattened the doc tree: say so, and still
                # check the flat copy, so the count shows every link it broke.
                dead.append(f"{rel}: installed flat as {os.path.basename(rel)}, not at its artifact path")
                path = flat
            else:
                dead.append(f"{rel}: doc of the installed set is absent")
                continue
        for number, target, resolved in references(root, rel, path):
            if not inside(root, resolved) or not os.path.exists(resolved):
                dead.append(f"{rel}:{number}: {target}")
    return dead


def list_targets(root):
    """The doc set plus every file it links to or cites, artifact-relative.

    make install reads this list to place the docs and their evidence under
    share/doc/colloquy/ at the same relative paths, so the links keep working.
    """
    found = set()
    real_root = os.path.realpath(root)
    for rel in DOC_SET:
        path = os.path.join(root, rel)
        if not os.path.isfile(path):
            continue
        found.add(rel)
        for _number, _target, resolved in references(root, rel, path):
            if not inside(root, resolved):
                continue
            if os.path.isfile(resolved):
                found.add(os.path.relpath(os.path.realpath(resolved), real_root))
            elif os.path.isdir(resolved):
                # A directory cited as evidence (claude-plugin/tests/) goes
                # whole, minus bytecode, the same rule as the tarball.
                for base, dirs, files in os.walk(resolved):
                    dirs[:] = sorted(d for d in dirs if d != "__pycache__")
                    for name in sorted(files):
                        if not name.endswith(".pyc"):
                            found.add(os.path.relpath(
                                os.path.realpath(os.path.join(base, name)), real_root))
    return sorted(found)


PLANTED = "scripts/" + "planted-missing.sh"


def self_test():
    with tempfile.TemporaryDirectory() as tmp:
        for rel in DOC_SET:
            os.makedirs(os.path.dirname(os.path.join(tmp, rel)) or tmp, exist_ok=True)
            with open(os.path.join(tmp, rel), "w", encoding="utf-8") as handle:
                handle.write("# ok\n[self](#ok) [web](https://example.invalid/x)\n")
        with open(os.path.join(tmp, "docs", "AUDIT.md"), "a", encoding="utf-8") as handle:
            # The literal is split so lint-packaging's dangling-reference
            # scan does not read this planted path as a shipped citation.
            handle.write("[gone](../" + PLANTED + ")\n")
            handle.write("```\n[fenced](../not-checked.sh)\n```\n")
        with open(os.path.join(tmp, "README.md"), "a", encoding="utf-8") as handle:
            handle.write("see `docs/PLANTED-MISSING.md`\n")
        dead = check(tmp)
        want = {"docs/AUDIT.md:3: ../" + PLANTED,
                "README.md:3: docs/PLANTED-MISSING.md"}
        if set(dead) != want:
            print(f"probe-doc-links: self-test FAILED: got {dead}", file=sys.stderr)
            return 1
    print("probe-doc-links: self-test OK (planted dead link and citation both caught; fenced skipped)")
    return 0


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    if len(argv) == 2 and argv[0] == "--list-targets":
        for rel in list_targets(argv[1]):
            print(rel)
        return 0
    if len(argv) != 2 or argv[0] not in ("--tree", "--tarball", "--installed"):
        print("usage: probe-doc-links.py --tree DIR | --tarball FILE | --installed PREFIX"
              " | --list-targets DIR | --self-test",
              file=sys.stderr)
        return 2
    mode, value = argv
    with tempfile.TemporaryDirectory() as tmp:
        if mode == "--tarball":
            with tarfile.open(value) as archive:
                archive.extractall(tmp)  # our own build artifact
            roots = [os.path.join(tmp, name) for name in os.listdir(tmp)]
            if len(roots) != 1 or not os.path.isdir(roots[0]):
                print("probe-doc-links: expected one top-level directory", file=sys.stderr)
                return 1
            root = roots[0]
        elif mode == "--installed":
            root = os.path.join(value, "share", "doc", "colloquy")
        else:
            root = value
        if not os.path.isdir(root):
            print(f"probe-doc-links: no such directory: {root}", file=sys.stderr)
            return 2
        dead = check(root, flat_fallback=(mode == "--installed"))
    for line in dead:
        print(f"probe-doc-links: dead: {line}", file=sys.stderr)
    if dead:
        print(f"probe-doc-links: FAIL ({len(dead)} dead reference(s) under {mode} {value})", file=sys.stderr)
        return 1
    print(f"probe-doc-links: OK (every relative link and doc citation resolves under {mode} {value})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
