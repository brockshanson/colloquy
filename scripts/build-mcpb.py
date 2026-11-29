#!/usr/bin/env python3
"""Build the unsigned, thin-launcher Claude Desktop extension.

  python3 scripts/build-mcpb.py [--out DIR]   -> DIR/colloquy-<VERSION>-unsigned.mcpb

Standard library only (no npm, no mcpb CLI). The bundle is a zip holding
packaging/mcpb/manifest.json (with @VERSION@ and @TOOLS@ filled in) and
packaging/mcpb/README.md, nothing else: mcp_config.command is the user's
installed colloquy, so Desktop runs no code from the bundle. @TOOLS@ comes
from lib/colloquy/mcp.py's TOOLS (name + description), so the declared
tools cannot drift from what the server lists. Entries are sorted with a
fixed timestamp and mode, so one tree builds one sha256.
"""
import argparse
import hashlib
import json
import os
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SRC = os.path.join(ROOT, "packaging", "mcpb")
FIXED = (1980, 1, 1, 0, 0, 0)


def manifest_text():
    sys.path.insert(0, os.path.join(ROOT, "lib"))
    from colloquy import mcp
    version = open(os.path.join(ROOT, "VERSION")).read().strip()
    m = json.load(open(os.path.join(SRC, "manifest.json")))
    if m.get("version") != "@VERSION@" or m.get("tools") != "@TOOLS@":
        sys.exit("build-mcpb: manifest template lost its @VERSION@/@TOOLS@ slots")
    m["version"] = version
    m["tools"] = [{"name": t["name"], "description": t["description"]} for t in mcp.TOOLS]
    return version, json.dumps(m, indent=2, ensure_ascii=False) + "\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(ROOT, "dist"))
    a = ap.parse_args()
    version, text = manifest_text()
    os.makedirs(a.out, exist_ok=True)
    path = os.path.join(a.out, "colloquy-%s-unsigned.mcpb" % version)
    entries = {"manifest.json": text.encode("utf-8"),
               "README.md": open(os.path.join(SRC, "README.md"), "rb").read()}
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for name in sorted(entries):
            info = zipfile.ZipInfo(name, FIXED)
            info.external_attr = 0o644 << 16
            info.compress_type = zipfile.ZIP_DEFLATED
            z.writestr(info, entries[name])
    digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    print("build-mcpb: %s" % path)
    print("build-mcpb: sha256 %s" % digest)


if __name__ == "__main__":
    main()
