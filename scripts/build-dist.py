#!/usr/bin/env python3
"""build-dist.py — deterministic tarball builder.

Builds dist/colloquy-<VERSION>.tar.gz + .sha256 from the EXPLICIT allowlist
in packaging/manifest.txt. Stdlib only; no third-party deps.

Determinism contract (two runs from the same clean tree are byte-identical):
  - entries sorted by archive path; parent directories emitted explicitly
  - mtime fixed to $SOURCE_DATE_EPOCH (default 0), uid/gid 0, uname/gname ""
  - modes normalized: 0755 if owner-executable on disk, else 0644; dirs 0755
  - gzip with mtime=0 and no embedded filename

The archive extracts to exactly one top-level colloquy-<VERSION>/ directory.
VERSION (the file) is the single source of truth: the version is read from
it and the file itself ships; nothing is stamped into source.
"""

import argparse
import fnmatch
import gzip
import hashlib
import io
import os
import posixpath
import sys
import tarfile


def fail(msg):
    print("build-dist: %s" % msg, file=sys.stderr)
    sys.exit(1)


def parse_manifest(path):
    """Return the ordered entry list: (path, is_tree). Validates the grammar."""
    entries = []
    seen = set()
    try:
        with open(path, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError as e:
        fail("cannot read manifest %s: %s" % (path, e))
    for lineno, raw in enumerate(lines, 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        is_tree = line.endswith("/**")
        rel = line[:-3] if is_tree else line
        rel = rel.rstrip("/")
        if not rel:
            fail("%s:%d: empty path" % (path, lineno))
        if posixpath.isabs(rel) or rel.startswith("~"):
            fail("%s:%d: absolute paths are forbidden: %r" % (path, lineno, line))
        parts = rel.split("/")
        if ".." in parts or "." in parts:
            fail("%s:%d: '.'/'..' segments are forbidden: %r" % (path, lineno, line))
        if rel in seen:
            fail("%s:%d: duplicate entry: %r" % (path, lineno, rel))
        seen.add(rel)
        entries.append((rel, is_tree))
    if not entries:
        fail("%s lists no entries" % path)
    return entries


def expand(root, entries):
    """Expand manifest entries to a sorted list of repo-relative file paths."""
    files = []
    for rel, is_tree in entries:
        src = os.path.join(root, rel)
        if is_tree:
            if not os.path.isdir(src):
                fail("required directory missing: %s/** (%s)" % (rel, src))
            found = []
            for dirpath, dirnames, filenames in os.walk(src):
                dirnames[:] = sorted(d for d in dirnames if d != "__pycache__")
                for f in sorted(filenames):
                    if f.endswith(".pyc"):
                        continue
                    full = os.path.join(dirpath, f)
                    found.append(os.path.relpath(full, root).replace(os.sep, "/"))
            if not found:
                fail("required directory is empty: %s/**" % rel)
            files.extend(found)
        else:
            if not os.path.isfile(src):
                fail("required file missing from tree: %s" % rel)
            files.append(rel)
    dupes = {f for f in files if files.count(f) > 1}
    if dupes:
        fail("entries overlap: %s" % ", ".join(sorted(dupes)))
    return sorted(files)


def build(root, files, version, out_dir, epoch):
    name = "colloquy-%s" % version
    os.makedirs(out_dir, exist_ok=True)

    def norm(ti):
        ti.uid = 0
        ti.gid = 0
        ti.uname = ""
        ti.gname = ""
        ti.mtime = epoch
        return ti

    # Explicit, sorted directory entries for a well-formed archive.
    dirs = set()
    for f in files:
        d = posixpath.dirname(f)
        while d:
            dirs.add(d)
            d = posixpath.dirname(d)

    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.PAX_FORMAT) as tar:
        top = norm(tarfile.TarInfo(name + "/"))
        top.type = tarfile.DIRTYPE
        top.mode = 0o755
        tar.addfile(top)
        for d in sorted(dirs):
            ti = norm(tarfile.TarInfo("%s/%s/" % (name, d)))
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            tar.addfile(ti)
        for f in files:
            src = os.path.join(root, f)
            st = os.stat(src)
            ti = norm(tarfile.TarInfo("%s/%s" % (name, f)))
            ti.size = st.st_size
            ti.mode = 0o755 if (st.st_mode & 0o100) else 0o644
            with open(src, "rb") as fh:
                tar.addfile(ti, fh)

    tgz_name = name + ".tar.gz"
    tgz_path = os.path.join(out_dir, tgz_name)
    with open(tgz_path, "wb") as out:
        with gzip.GzipFile(filename="", fileobj=out, mode="wb",
                           compresslevel=9, mtime=0) as gz:
            gz.write(buf.getvalue())

    digest = hashlib.sha256()
    with open(tgz_path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1 << 16), b""):
            digest.update(chunk)
    sha_path = tgz_path + ".sha256"
    with open(sha_path, "w", encoding="utf-8") as fh:
        fh.write("%s  %s\n" % (digest.hexdigest(), tgz_name))
    return tgz_path, sha_path, digest.hexdigest()


def check_excluded(root, files, lists):
    """Fail when a file bound for the tarball is on an export exclude list.

    The tarball is built from the manifest allowlist, so this is a second
    lock on the same door: a withheld path added to the manifest by mistake
    stops the build instead of shipping. dist/claude-plugin/ is a build
    product the manifest ships on purpose, so the dist/ entry skips it.
    """
    entries = []
    for rel in lists:
        path = os.path.join(root, rel)
        try:
            with open(path, encoding="utf-8") as fh:
                for line in fh:
                    line = line.split("#", 1)[0].strip()
                    if line:
                        entries.append(line)
        except FileNotFoundError:
            print("build-dist: WARN no exclude list at %s; continuing without it" % rel, file=sys.stderr)
    hits = []
    for f in files:
        if f.startswith("dist/claude-plugin/"):
            continue
        for e in entries:
            if (f.startswith(e) if e.endswith("/") else fnmatch.fnmatchcase(f, e)):
                hits.append("%s (%s)" % (f, e))
                break
    if hits:
        fail("manifest ships excluded path(s): " + ", ".join(hits))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--manifest", default="packaging/manifest.txt")
    ap.add_argument("--version-file", default="VERSION")
    ap.add_argument("--out", default="dist")
    ap.add_argument("--root", default=".", help="repo root (default: cwd)")
    ap.add_argument("--exclude", action="append", default=[],
                    help="export exclude list; a manifest file it names fails the build (repeatable)")
    args = ap.parse_args()

    root = os.path.abspath(args.root)
    try:
        with open(os.path.join(root, args.version_file), encoding="utf-8") as fh:
            version = fh.read().strip()
    except OSError as e:
        fail("cannot read version file: %s" % e)
    if not version or any(c in version for c in "/ \t\n"):
        fail("version file yields an unusable version: %r" % version)

    entries = parse_manifest(os.path.join(root, args.manifest))
    files = expand(root, entries)
    check_excluded(root, files, args.exclude)
    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    tgz, sha, hexd = build(root, files, version, args.out, epoch)
    print("build-dist: %d files -> %s" % (len(files), tgz))
    print("build-dist: sha256 %s (%s)" % (hexd, sha))


if __name__ == "__main__":
    main()
