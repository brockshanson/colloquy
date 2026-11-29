"""A stub colloquy CLI that speaks the 0.17 --json contract.

docs/cli-contract.md (§2.1, §2.4; binding since the 2026-11-06 ruling on
D1-B and D5) changes what every --json verb prints: stdout carries one
envelope, {"ok": true, "data": <today's value>} or {"ok": false, "error":
{...}}, and the error object gains "exit" and types a transport failure
"unreachable" where v0.16 says "fail". Lane F makes that flip in bin/colloquy
and lib/colloquy/cli.py; until it lands, readers of the CLI (the MCP server
first) are tested against this stub, which runs a real v0.16 CLI and
rewrites its --json output into the 0.17 shape.

Two entry points, one transform:

  python3 -I cli-envelope-stub.py <real-colloquy> <argv...>
      run <real-colloquy> <argv...>; without --json, pass everything
      through untouched; with it, rewrite stdout and stderr (the CLI
      engine's view: `colloquy mcp --colloquy <a wrapper running this>`).

  transform(json_mode, rc, out, err) -> (rc, out, err)
      the same rewrite for an in-process caller: plant-envelope-tree.sh
      wraps lib/colloquy/cli.py's call() with it (the core engine's view).

The stub retypes EVERY "fail" as "unreachable". v0.16 uses "fail" for an
unreachable daemon and an unopenable store, which is what 0.17 renames; a
reader must treat both as transport, so retyping the rest too only widens
what the probe asks of it. It is a test double, not lane F's implementation:
where the contract leaves a case open (a plain-text die with no JSON error),
it leaves stdout as the CLI wrote it.
"""
import json
import os
import subprocess
import sys


def _dumps(obj):
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def _retype(obj, rc):
    obj = dict(obj)
    if obj.get("error") == "fail":
        obj["error"] = "unreachable"
    out = {"error": obj.pop("error", "fail"), "exit": rc}
    obj.pop("exit", None)
    out.update(obj)
    return out


def _parse(out):
    """stdout as one JSON value, or a JSON Lines stream (tail) as a list of
    values, or None when it is not JSON at all."""
    text = out.strip()
    if not text:
        return None, False
    try:
        return json.loads(text), False
    except ValueError:
        pass
    try:
        return [json.loads(ln) for ln in text.splitlines() if ln.strip()], True
    except ValueError:
        return None, False


def _is_envelope(v):
    return (isinstance(v, dict) and isinstance(v.get("ok"), bool)
            and ("data" in v or "error" in v))


def transform(json_mode, rc, out, err):
    if not json_mode:
        return rc, out, err
    error = None
    new_err = []
    for line in err.splitlines():
        try:
            obj = json.loads(line)
        except ValueError:
            new_err.append(line)
            continue
        if isinstance(obj, dict) and "error" in obj and "message" in obj:
            obj = _retype(obj, rc)
            error = obj
            new_err.append(_dumps(obj))
        else:
            new_err.append(line)
    err = "\n".join(new_err) + ("\n" if new_err else "")
    value, stream = _parse(out)
# The real CLI now prints the envelope itself. Wrapping it again would
# test a shape nothing prints; what the stub still adds is exit and
# "unreachable" typing, so an already-enveloped answer only has its
# error retyped.
    vals = value if stream else [value]
    if value is not None and all(_is_envelope(v) for v in vals):
        for v in vals:
            if isinstance(v.get("error"), dict):
                v["error"] = _retype(v["error"], rc)
        out = "".join(_dumps(v) + "\n" for v in vals)
        return rc, out, err
    if rc == 0:
        if stream:
            out = "".join(_dumps({"ok": True, "data": v}) + "\n" for v in value)
        elif value is not None:
            out = _dumps({"ok": True, "data": value}) + "\n"
    elif error is not None:
        env = {"ok": False}
        if value is not None and not stream:
            env["data"] = value  # resolve's partial answer (§2.1)
        env["error"] = error
        out = _dumps(env) + "\n"
    return rc, out, err


def main(argv):
    if len(argv) < 2:
        sys.stderr.write("usage: cli-envelope-stub.py <real-colloquy> <argv...>\n")
        return 2
    real, rest = argv[1], argv[2:]
    p = subprocess.run([real] + rest, stdin=sys.stdin, stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, env=os.environ)
    rc, out, err = transform("--json" in rest, p.returncode,
                             p.stdout.decode("utf-8", "surrogateescape"),
                             p.stderr.decode("utf-8", "surrogateescape"))
    sys.stdout.buffer.write(out.encode("utf-8", "surrogateescape"))
    sys.stderr.buffer.write(err.encode("utf-8", "surrogateescape"))
    return rc


if __name__ == "__main__":
    sys.exit(main(sys.argv))
