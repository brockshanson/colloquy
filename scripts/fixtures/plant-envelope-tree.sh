#!/usr/bin/env bash
# plant-envelope-tree.sh <repo-root> <dest> — a copy of the tree whose CLI
# speaks the 0.17 --json contract to the MCP server.
#
# Both MCP engines read the CLI's --json output, by different roads, so the
# planted tree covers both:
#   <dest>/bin/colloquy           the real launcher, copied; start the MCP
#                                 server with it so the core engine imports
#                                 <dest>/lib, whose cli.call() is wrapped
#   <dest>/bin/colloquy-envelope  a CLI that runs <dest>/bin/colloquy and
#                                 rewrites its --json output; pass it as
#                                 `colloquy mcp --colloquy <it>` for the
#                                 CLI engine
# The rewrite is scripts/fixtures/cli-envelope-stub.py's transform(), one
# function for both. Only cli.call() is wrapped: it has no caller but the
# MCP core engine, so the copied CLI's own verbs still print v0.16 shapes
# and the stub sees exactly what a v0.16 CLI prints.
set -euo pipefail
repo_root=${1:?usage: plant-envelope-tree.sh <repo-root> <dest>}
dest=${2:?usage: plant-envelope-tree.sh <repo-root> <dest>}
stub="$repo_root/scripts/fixtures/cli-envelope-stub.py"

mkdir -p "$dest"
cp -R "$repo_root/bin" "$repo_root/lib" "$repo_root/hooks" "$repo_root/VERSION" "$dest/"

python3 -I - "$dest/lib/colloquy/cli.py" "$stub" <<'PY'
import sys
path, stub = sys.argv[1:3]
src = open(path).read()
anchor = '\nif __name__ == "__main__":'
assert anchor in src, "plant-envelope-tree: cli.py main guard moved"
wrap = '''
# -- planted by scripts/fixtures/plant-envelope-tree.sh ---
def _planted_envelope(orig):
    import importlib.util
    spec = importlib.util.spec_from_file_location("cli_envelope_stub", %r)
    stub = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(stub)
    def call(verb, args):
        rc, out, err = orig(verb, args)
        return stub.transform(bool(args.get("json")), rc, out, err)
    return call
call = _planted_envelope(call)
''' % stub
open(path, "w").write(src.replace(anchor, wrap + anchor, 1))
PY

cat >"$dest/bin/colloquy-envelope" <<SH
#!/usr/bin/env bash
exec python3 -I "$stub" "$dest/bin/colloquy" "\$@"
SH
chmod +x "$dest/bin/colloquy-envelope"
