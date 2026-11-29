#!/usr/bin/env bash
set -uo pipefail

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
fixture="$repo_root/scripts/with-fixture.sh"
command -v python3 >/dev/null 2>&1 \
  || { echo "probe-mcpb: missing required tool: python3" >&2; exit 2; }

tmp=$(mktemp -d "${TMPDIR:-/tmp}/colloquy-mcpb.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
trap 'exit 130' INT TERM HUP

checks=0
fails=0
ok()  { checks=$((checks + 1)); printf '  ok   %s\n' "$*"; }
bad() { checks=$((checks + 1)); fails=$((fails + 1)); printf '  FAIL %s\n' "$*"; }

cat >"$tmp/check.py" <<'PY'
"""Validate an .mcpb. argv: bundle repo_root. Prints one line per problem."""
import json, os, sys, zipfile
bundle, root = sys.argv[1:3]
sys.path.insert(0, os.path.join(root, "lib"))
from colloquy import mcp
bad = []
z = zipfile.ZipFile(bundle)
names = sorted(z.namelist())
if names != ["README.md", "manifest.json"]:
    bad.append("bundle is not thin: holds %s" % names)
m = json.loads(z.read("manifest.json"))
TOP = {"$schema", "dxt_version", "manifest_version", "name", "display_name", "version",
       "description", "long_description", "author", "repository", "homepage",
       "documentation", "support", "icon", "icons", "screenshots", "localization",
       "server", "tools", "tools_generated", "prompts", "prompts_generated",
       "keywords", "license", "privacy_policies", "compatibility", "user_config", "_meta"}
for k in set(m) - TOP:
    bad.append("unknown top-level key %r" % k)
for k in ("manifest_version", "name", "version", "description", "author", "server"):
    if k not in m:
        bad.append("missing %s" % k)
if m.get("manifest_version") != "0.3":
    bad.append("manifest_version is %r, want '0.3'" % m.get("manifest_version"))
if set(m.get("author", {})) - {"name", "email", "url"} or "name" not in m.get("author", {}):
    bad.append("author must be {name[, email, url]}")
s = m.get("server", {})
if set(s) - {"type", "entry_point", "mcp_config"} or not {"type", "entry_point", "mcp_config"} <= set(s):
    bad.append("server keys %s" % sorted(s))
if s.get("type") != "binary":
    bad.append("server.type %r: want binary (no bundled runtime)" % s.get("type"))
mc = s.get("mcp_config", {})
if set(mc) - {"command", "args", "env", "platform_overrides"} or "command" not in mc:
    bad.append("mcp_config keys %s" % sorted(mc))
if mc.get("command") != "${user_config.colloquy_path}":
    bad.append("command %r is not the user's installed colloquy" % mc.get("command"))
if "__dirname" in json.dumps(mc):
    bad.append("mcp_config points into the bundle (${__dirname})")
if not all(isinstance(a, str) for a in mc.get("args", [])) or \
        not all(isinstance(v, str) for v in mc.get("env", {}).values()):
    bad.append("args/env must be strings")
for t in m.get("tools", []):
    if set(t) - {"name", "description"} or "name" not in t:
        bad.append("tool entry %r" % t)
want = [{"name": t["name"], "description": t["description"]} for t in mcp.TOOLS]
if m.get("tools") != want:
    bad.append("declared tools differ from mcp.TOOLS")
uc = m.get("user_config", {})
for k, v in uc.items():
    if set(v) - {"type", "title", "description", "required", "default", "multiple",
                 "sensitive", "min", "max"} or not {"type", "title", "description"} <= set(v):
        bad.append("user_config.%s keys %s" % (k, sorted(v)))
    if v.get("type") not in ("string", "number", "boolean", "directory", "file"):
        bad.append("user_config.%s type %r" % (k, v.get("type")))
    if "${" in json.dumps(v.get("default", "")):
        # Claude Desktop passes a default through literally: a 2026-10-28
        # install failed with "No executable file at ${HOME}/.local/bin/colloquy".
        bad.append("user_config.%s default %r holds a placeholder Desktop will not expand" % (k, v["default"]))
    if not v.get("required") and "default" not in v:
        bad.append("optional user_config.%s has no default: an unset value could reach the env as a placeholder" % k)
used = json.dumps(mc)
for k in uc:
    if "${user_config.%s}" % k not in used:
        bad.append("user_config.%s is never used" % k)
c = m.get("compatibility", {})
if c.get("platforms") != ["darwin"] or set(c) - {"claude_desktop", "platforms", "runtimes"}:
    bad.append("compatibility %r: want platforms ['darwin']" % c)
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY

echo "== build =="
s1=$(python3 "$repo_root/scripts/build-mcpb.py" --out "$tmp/b1" | sed -n 's/^build-mcpb: sha256 //p')
s2=$(python3 "$repo_root/scripts/build-mcpb.py" --out "$tmp/b2" | sed -n 's/^build-mcpb: sha256 //p')
bundle=$(ls "$tmp"/b1/colloquy-*-unsigned.mcpb 2>/dev/null | head -1)
if [[ -n "$s1" && "$s1" == "$s2" && -f "$bundle" ]]; then
  ok "build: two builds give one sha256 ($s1)"
else
  bad "build: '$s1' vs '$s2', bundle '${bundle:-none}'"
fi

echo "== known-bad: the checker rejects what it must =="
repack() {
  python3 - "$bundle" "$tmp/kb-$1.mcpb" "$2" <<'PY'
import json, sys, zipfile
src, dst, edit = sys.argv[1:4]
z = zipfile.ZipFile(src)
m = json.loads(z.read("manifest.json"))
x = {"README.md": z.read("README.md")}
exec(edit)
with zipfile.ZipFile(dst, "w") as o:
    o.writestr("manifest.json", json.dumps(m))
    for k, v in x.items():
        o.writestr(k, v)
PY
}
repack unknown 'm["autorun"] = True'
repack script  'x["server/launch.py"] = b"import os"'
repack inside  'm["server"]["mcp_config"]["command"] = "${__dirname}/server/launch.py"'
repack homedef 'm["user_config"]["colloquy_path"]["default"] = "${HOME}/.local/bin/colloquy"'
for kb in unknown:"unknown top-level key" script:"not thin" inside:"not the user's installed colloquy" homedef:"placeholder Desktop will not expand"; do
  name=${kb%%:*} want=${kb#*:}
  got=$(python3 "$tmp/check.py" "$tmp/kb-$name.mcpb" "$repo_root" 2>&1)
  if [[ "$got" == *"$want"* ]]; then
    ok "known-bad ($name): rejected — $(head -1 <<<"$got")"
  else
    bad "known-bad ($name): not rejected (want '$want'; got '${got:-nothing}')"
  fi
done

echo "== manifest =="
if got=$(python3 "$tmp/check.py" "$bundle" "$repo_root" 2>&1); then
  ok "thin bundle (manifest.json + README.md), v0.3 shape, binary type, darwin, tools == mcp.TOOLS"
else
  bad "manifest:"; printf '%s\n' "$got" | sed 's/^/       /'
fi

echo "== launch the substituted command =="
cat >"$tmp/launch.py" <<'PY'
"""Substitute user_config the way Desktop does, run exactly the result.
argv: bundle cli golden handle http_url"""
import json, os, re, subprocess, sys, zipfile
bundle, cli, golden, handle, http_url = sys.argv[1:6]
m = json.loads(zipfile.ZipFile(bundle).read("manifest.json"))
uc = m["user_config"]
# Desktop substitutes ${user_config.*} with the value as given: a default is
# used verbatim, never expanded again (a 2026-10-28 install proved it).
# A user who accepts the defaults gets them verbatim, so a field with a
# default keeps it here; only fields without one take the test value.
vals = {k: v.get("default", "") for k, v in uc.items()}
for k, test in (("colloquy_path", cli), ("handle", handle)):
    if "default" not in uc.get(k, {}):
        vals[k] = test
vals["http_url"] = http_url
def sub(s):
    # Literal, as Desktop does it: no ${HOME} or other expansion afterwards.
    # Anything still holding "${" is caught as a leftover placeholder below.
    return re.sub(r"\$\{user_config\.([A-Za-z0-9_]+)\}", lambda g: str(vals[g.group(1)]), s)
mc = m["server"]["mcp_config"]
cmd = [sub(mc["command"])] + [sub(a) for a in mc.get("args", [])]
env = dict(os.environ)
env.update({k: sub(v) for k, v in mc.get("env", {}).items()})
env.pop("COLLOQUY_HANDLE", None)
leftover = [x for x in cmd + list(env.values()) if "${" in x]
if leftover:
    sys.exit("unsubstituted placeholder: %r" % leftover)
# with-fixture's sentinel names the daemon it vouches for; keep it in step
# with whatever the manifest put in COLLOQUY_HTTP.
env["COLLOQUY_FIXTURE_HTTP"] = env.get("COLLOQUY_HTTP", "")
p = subprocess.Popen(cmd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE)
n = 0
def call(method, params):
    global n
    n += 1
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": n, "method": method,
                               "params": params}) + "\n").encode())
    p.stdin.flush()
    return json.loads(p.stdout.readline())
def tool(name, args):
    r = call("tools/call", {"name": name, "arguments": args})["result"]
    return r.get("isError"), r["content"][0]["text"]
out = []
init = call("initialize", {"protocolVersion": "2025-06-18"})["result"]
out.append("init:%s" % init["serverInfo"]["name"])
tl = call("tools/list", {})["result"]["tools"]
canon = json.dumps(tl, indent=2, sort_keys=True, ensure_ascii=False) + "\n"
out.append("golden:%s" % (canon == open(golden).read()))
err, t = tool("say", {"room": "#mcpb", "body": "hello from the extension"})
out.append("say:%s" % (not err and t.startswith("posted note #")))
err, t = tool("peek", {"room": "#mcpb"})
out.append("peek:%s" % (not err and "hello from the extension" in t and handle in t))
p.stdin.close(); p.wait(timeout=10)
print(" ".join(out))
sys.exit(0 if out == ["init:colloquy", "golden:True", "say:True", "peek:True"] else 1)
PY
cat >"$tmp/run.sh" <<SH
#!/usr/bin/env bash
# \$1 = http_url to substitute ('' or the fixture daemon's URL)
exec python3 "$tmp/launch.py" "$bundle" "$repo_root/bin/colloquy" "$repo_root/scripts/mcp-tools.expected" desk-mcpb-probe "\$1"
SH
chmod +x "$tmp/run.sh"
if out=$(env -u COLLOQUY_HANDLE "$fixture" -- "$tmp/run.sh" "" 2>/dev/null); then
  ok "direct (http_url empty default): $out"
else
  bad "direct launch: $out"
fi
# shellcheck disable=SC2016  # $COLLOQUY_HTTP expands inside the fixture, not here
if out=$(env -u COLLOQUY_HANDLE "$fixture" --daemon -- bash -c '"$0" "$COLLOQUY_HTTP"' "$tmp/run.sh" 2>/dev/null); then
  ok "http (http_url = fixture daemon): $out"
else
  bad "http launch: $out"
fi

echo "== self-contained bundle (make mcpb-sc) =="
sc1=$(python3 "$repo_root/scripts/build-mcpb-sc.py" --out "$tmp/sc1" | sed -n 's/^build-mcpb-sc: sha256 //p')
sc2=$(python3 "$repo_root/scripts/build-mcpb-sc.py" --out "$tmp/sc2" | sed -n 's/^build-mcpb-sc: sha256 //p')
scb=$(ls "$tmp"/sc1/colloquy-*.mcpb 2>/dev/null | head -1)
if [[ -n "$sc1" && "$sc1" == "$sc2" && -f "$scb" ]]; then
  ok "sc build: two builds give one sha256 ($sc1)"
else
  bad "sc build: '$sc1' vs '$sc2'"
fi
cat >"$tmp/check_sc.py" <<'PY'
"""Shape of the self-contained bundle. argv: bundle repo_root."""
import json, os, sys, zipfile
bundle, root = sys.argv[1:3]
sys.path.insert(0, os.path.join(root, "lib"))
from colloquy import mcp
z = zipfile.ZipFile(bundle)
names = set(z.namelist())
bad = []
lib = {"server/lib/colloquy/" + n for n in os.listdir(os.path.join(root, "lib", "colloquy")) if n.endswith(".py")}
want = {"manifest.json", "README.md", "server/colloquy_mcp.py", "server/VERSION",
        "server/hooks/colloquy-hook-render"} | lib
if names != want:
    bad.append("bundle files differ: extra %s, missing %s" % (sorted(names - want), sorted(want - names)))
m = json.loads(z.read("manifest.json"))
s = m.get("server", {})
mc = s.get("mcp_config", {})
if s.get("type") != "python" or mc.get("command") != "python3":
    bad.append("want server.type python with command python3 (Desktop then picks a system Python)")
args = mc.get("args", [])
# -I first: isolated, so Apple python writes no bytecode.
if args[:1] != ["-I"]:
    bad.append("args[0] %r is not -I (isolated, no bytecode)" % (args[:1],))
if len(args) < 2 or args[1] != "${__dirname}/server/colloquy_mcp.py":
    bad.append("args[1] %r is not anchored on ${__dirname}" % (args[1:2],))
if set(m.get("user_config", {})) != {"handle", "http_url"}:
    bad.append("user_config is %s, want handle and http_url only" % sorted(m.get("user_config", {})))
for k, v in m.get("user_config", {}).items():
    if "${" in json.dumps(v.get("default", "")):
        bad.append("user_config.%s default holds a placeholder Desktop will not expand" % k)
if (m.get("compatibility", {}).get("runtimes") or {}).get("python") != ">=3.11":
    bad.append("compatibility.runtimes.python must be >=3.11")
if m.get("tools") != [{"name": t["name"], "description": t["description"]} for t in mcp.TOOLS]:
    bad.append("declared tools differ from mcp.TOOLS")
print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
if got=$(python3 "$tmp/check_sc.py" "$scb" "$repo_root" 2>&1); then
  ok "sc manifest: python type, \${__dirname}-anchored entry, handle + http_url only, python >=3.11, files exactly lib + renderer + entry"
else
  bad "sc manifest:"; printf '%s\n' "$got" | sed 's/^/       /'
fi
mkdir -p "$tmp/sc-unzip"
python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$scb" "$tmp/sc-unzip"
stale=""
cmp -s "$tmp/sc-unzip/server/hooks/colloquy-hook-render" "$repo_root/hooks/colloquy-hook-render" \
  || stale="$stale hooks/colloquy-hook-render"
for f in "$repo_root"/lib/colloquy/*.py; do
  cmp -s "$tmp/sc-unzip/server/lib/colloquy/$(basename "$f")" "$f" || stale="$stale lib/colloquy/$(basename "$f")"
done
if [[ -z "$stale" ]]; then
  ok "sc copies: the bundled renderer (esc()) and every lib/colloquy module are byte-identical to the tree"
else
  bad "sc copies differ from the tree:$stale"
fi
cat >"$tmp/launch_sc.py" <<'PY'
"""Launch the unzipped bundle as Desktop's python type does. argv: dir
python golden handle manifest_override(optional). cwd "/", PATH
/usr/bin:/bin, env = HOME + COLLOQUY_DB + the manifest's env, literally
substituted."""
import json, os, re, subprocess, sys
d, py, golden, handle = sys.argv[1:5]
m = json.load(open(sys.argv[5] if len(sys.argv) > 5 else os.path.join(d, "manifest.json")))
uc = m["user_config"]
vals = {k: v.get("default", "") for k, v in uc.items()}
vals["handle"] = handle
def sub(x):
    x = x.replace("${__dirname}", d)
    return re.sub(r"\$\{user_config\.([A-Za-z0-9_]+)\}", lambda g: str(vals[g.group(1)]), x)
mc = m["server"]["mcp_config"]
args = [sub(a) for a in mc.get("args", [])]
root = os.environ["COLLOQUY_FIXTURE_ROOT"]
db = os.environ["COLLOQUY_DB"]
if not db.startswith(root + "/"):
    sys.exit("refusing: COLLOQUY_DB is not inside the fixture")
env = {"PATH": "/usr/bin:/bin", "HOME": os.path.join(root, "home-sc"), "COLLOQUY_DB": db,
       "VIRTUAL_ENV": ""}
env.update({k: sub(v) for k, v in mc.get("env", {}).items()})
leftover = [x for x in args + list(env.values()) if "${" in x]
if leftover:
    sys.exit("unsubstituted placeholder: %r" % leftover)
p = subprocess.Popen([py] + args, env=env, cwd="/", stdin=subprocess.PIPE,
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
n = 0
def call(method, params):
    global n
    n += 1
    p.stdin.write((json.dumps({"jsonrpc": "2.0", "id": n, "method": method,
                               "params": params}) + "\n").encode())
    p.stdin.flush()
    line = p.stdout.readline()
    if not line:
        sys.exit("server closed: %s" % p.stderr.read().decode("utf-8", "replace")[-300:])
    return json.loads(line)
def tool(name, a):
    r = call("tools/call", {"name": name, "arguments": a})["result"]
    return r.get("isError"), r["content"][0]["text"]
out = []
init = call("initialize", {"protocolVersion": "2025-06-18"})["result"]
out.append("init:%s" % init["serverInfo"]["name"])
tl = call("tools/list", {})["result"]["tools"]
out.append("golden:%s" % (json.dumps(tl, indent=2, sort_keys=True, ensure_ascii=False) + "\n" == open(golden).read()))
err, t = tool("say", {"room": "#mcpb-sc", "body": "from the bundle"})
out.append("say:%s" % (not err and t.startswith("posted note #")))
err, t = tool("peek", {"room": "#mcpb-sc"})
out.append("peek:%s" % (not err and "from the bundle" in t))
err, t = tool("whoami", {})
out.append("whoami:%s" % (not err and t.startswith("posting as %s " % handle)))
p.stdin.close(); p.wait(timeout=10)
print(" ".join(out))
sys.exit(0 if all(x.endswith(("True", "colloquy")) for x in out) else 1)
PY
# Known-bad: an entry path relative to the bundle only works if cwd is the
# bundle, and Desktop's python type starts it from "/".
python3 - "$tmp/sc-unzip/manifest.json" "$tmp/sc-relative.json" <<'PY'
import json, sys
m = json.load(open(sys.argv[1]))
m["server"]["mcp_config"]["args"][1] = "server/colloquy_mcp.py"
json.dump(m, open(sys.argv[2], "w"))
PY
if env -u COLLOQUY_HANDLE "$fixture" -- python3 "$tmp/launch_sc.py" "$tmp/sc-unzip" python3 "$repo_root/scripts/mcp-tools.expected" desk-sc-probe "$tmp/sc-relative.json" >/dev/null 2>&1; then
  bad "sc known-bad: a cwd-relative entry launched from / (the launch check cannot fail)"
else
  ok "sc known-bad: a cwd-relative entry fails when launched from /, as Desktop launches it"
fi
newest=$(command -v python3)
for py in /usr/bin/python3 "$newest"; do
  [[ -x "$py" ]] || { echo "  SKIP sc launch: $py not present"; continue; }
  ver=$("$py" -c 'import platform; print(platform.python_version())' 2>/dev/null)
  if ! "$py" -c 'import sys; raise SystemExit(sys.version_info < (3, 11))'; then
    rc=0
    env -i PATH=/usr/bin:/bin HOME="$tmp" COLLOQUY_DB="$tmp/below-floor.db" \
      "$py" -I "$tmp/sc-unzip/server/colloquy_mcp.py" </dev/null \
      >"$tmp/below-floor.out" 2>"$tmp/below-floor.err" || rc=$?
    if [[ $rc == 1 && ! -s "$tmp/below-floor.out" && ! -e "$tmp/below-floor.db" ]] \
      && [[ $(wc -l < "$tmp/below-floor.err") -eq 1 ]] \
      && grep -Fq "Python >= 3.11 required; found $ver at " "$tmp/below-floor.err"; then
      ok "sc launch with $py ($ver) refuses below-floor Python before opening a store"
    else
      bad "sc below-floor launch with $py ($ver) did not refuse cleanly: $(< "$tmp/below-floor.err")"
    fi
    continue
  fi
  if out=$(env -u COLLOQUY_HANDLE "$fixture" -- python3 "$tmp/launch_sc.py" "$tmp/sc-unzip" "$py" "$repo_root/scripts/mcp-tools.expected" desk-sc-probe 2>&1 | grep -v '^with-fixture:'); then
    ok "sc launch with $py ($ver), cwd /, PATH=/usr/bin:/bin: $out"
  else
    bad "sc launch with $py ($ver): $out"
  fi
done

if (( fails > 0 )); then
  printf 'probe-mcpb: FAIL (%d of %d checks)\n' "$fails" "$checks"
  exit 1
fi
printf 'probe-mcpb: OK (%d checks; thin and self-contained bundles, launched as Desktop would)\n' "$checks"
