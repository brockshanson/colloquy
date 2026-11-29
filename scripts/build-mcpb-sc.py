#!/usr/bin/env python3
"""Build the self-contained Claude Desktop extension.

  python3 scripts/build-mcpb-sc.py [--out DIR]   -> DIR/colloquy-<VERSION>.mcpb

Standard library only. The zip holds manifest.json (server.type python,
@VERSION@ and @TOOLS@ filled in), README.md, and under server/: the entry
colloquy_mcp.py, VERSION, lib/colloquy/*.py and hooks/colloquy-hook-render,
laid out so mcp.py's own relative lookups (../../hooks, ../../VERSION) find
them. Desktop runs `python3 -I ${__dirname}/server/colloquy_mcp.py --handle H`
with a system Python; the entry selects the core engine, so nothing in the
bundle needs bash, jq or a subprocess. Sorted entries, fixed timestamps and
modes: one tree builds one sha256. Unsigned; not in the release tarball.
"""
import argparse
import hashlib
import json
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "packaging", "mcpb-sc")
FIXED = (1980, 1, 1, 0, 0, 0)


def entries():
    sys.path.insert(0, os.path.join(ROOT, "lib"))
    from colloquy import mcp
    version = open(os.path.join(ROOT, "VERSION")).read().strip()
    m = json.load(open(os.path.join(SRC, "manifest.json")))
    if m.get("version") != "@VERSION@" or m.get("tools") != "@TOOLS@":
        sys.exit("build-mcpb-sc: manifest template lost its @VERSION@/@TOOLS@ slots")
    m["version"] = version
    m["tools"] = [{"name": t["name"], "description": t["description"]} for t in mcp.TOOLS]
    files = {
        "manifest.json": (json.dumps(m, indent=2, ensure_ascii=False) + "\n").encode("utf-8"),
        "README.md": open(os.path.join(SRC, "README.md"), "rb").read(),
        "server/colloquy_mcp.py": open(os.path.join(SRC, "colloquy_mcp.py"), "rb").read(),
        "server/VERSION": (version + "\n").encode("utf-8"),
        "server/hooks/colloquy-hook-render":
            open(os.path.join(ROOT, "hooks", "colloquy-hook-render"), "rb").read(),
    }
    libdir = os.path.join(ROOT, "lib", "colloquy")
    for name in sorted(os.listdir(libdir)):
        if name.endswith(".py"):
            files["server/lib/colloquy/" + name] = open(os.path.join(libdir, name), "rb").read()
    return version, files


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(ROOT, "dist"))
    a = ap.parse_args()
    version, files = entries()
    os.makedirs(a.out, exist_ok=True)
    path = os.path.join(a.out, "colloquy-%s.mcpb" % version)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name in sorted(files):
            info = zipfile.ZipInfo(name, FIXED)
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, files[name])
    print("build-mcpb-sc: %s" % path)
    print("build-mcpb-sc: sha256 %s" % hashlib.sha256(open(path, "rb").read()).hexdigest())


if __name__ == "__main__":
    main()
