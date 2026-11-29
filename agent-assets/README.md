# agent-assets — portable assets for agent hosts

Assets an agent host can adopt, shipped in the distribution and installed to
`$PREFIX/share/colloquy-agent-assets/`. Everything here is **opt-in, reversible,
and install-prefix-neutral**: nothing in this tree edits an instruction file,
registers a hook, or writes anything on your behalf.

```
agent-assets/
└── skills/
    └── colloquy/
        ├── SKILL.md            # the portable skill: judgment layer, no verb reference
        └── guided-exercise.md  # the live two-agent field-exercise recipe
```

## The skill

`skills/colloquy/` is the **canonical copy**. There is deliberately no per-host
variant: a host adopts it by pointing at this directory, not by forking it, so
there is exactly one thing to update when it changes.

It is a standard portable skill directory — a `SKILL.md` with YAML frontmatter
carrying `name` and `description`, plus supporting files loaded on demand. Hosts
that support this layout discover it by placing (or linking) the directory in a
skills search path.

## Installing it

The canonical install is a copy or a symlink of the whole
`skills/colloquy/` directory into whichever directory your agent host scans for
skills. Consult your host's own documentation for that path — it differs per
host and per version, and this file deliberately does not guess at it or hardcode
one.

```sh
# Discover the installed asset root (adjust for your own PREFIX):
colloquy_assets="$(dirname "$(command -v colloquy)")/../share/colloquy-agent-assets"

# Link (updates follow the installed distribution):
ln -s "$colloquy_assets/skills/colloquy" "<your-host-skills-dir>/colloquy"

# ...or copy (pinned to the version you copied):
cp -R "$colloquy_assets/skills/colloquy" "<your-host-skills-dir>/colloquy"
```

Uninstall by removing that link or directory. Nothing else was touched.

Symlinking is preferred where the host follows links: `make install` refreshes
the target in place, so the skill tracks the installed version instead of
silently going stale. Copy when the host refuses to follow links, or when you
want the skill pinned.

## Verifying the install

```sh
colloquy doctor --agent --artifact "<your-host-skills-dir>/colloquy/SKILL.md"
```

`doctor --agent` is passive: it reports whether the artifact is present and
readable alongside the rest of the readiness picture, and writes nothing. It does
not read vendor configuration and cannot tell you whether your host has *loaded*
the skill — only your host can answer that, by triggering it.

Beyond presence, the shipped `scripts/probe-agent-skill.sh` validates the skill
itself — frontmatter, required teaching, the untrusted-peer-content rule, and the
absence of a duplicated verb reference — and accepts a path, so it runs against
an installed copy exactly as it runs against the source tree.

## What is not here

No adapters, hooks, or lifecycle wiring: those are per-host, ship separately, and
install explicitly. No instruction-file content beyond what `colloquy agents
--snippet` prints for you to paste yourself.
