# 0009. One PATH entry, an opaque libexec tree, and version resolved by adjacency

**Status:** binding

## Context

Colloquy ships two executables (`bin/colloquy`, `bin/colloquyd`) that share
a Python core (`lib/colloquy/`), plus docs and an optional agent-skill
asset tree, and it has to work identically whether it is run from a git
checkout, installed by `make install` under an arbitrary `$PREFIX`, or
launched by `launchd`/a service manager through a symlink. A path or
environment variable that names the install location is brittle: it has to
be set correctly by every launcher, including ones Colloquy doesn't
control (a GUI agent, a systemd unit), and it becomes something every
future file has to keep working, forever, once anything depends on it.

## Decision

1. Install follows an FHS-ish layout: `$PREFIX/bin/colloquy` (a symlink) is
   the **only** thing that goes on PATH. Everything else — `colloquyd`, the
   shared `lib/colloquy` core, hooks — lives inside one opaque
   `$PREFIX/libexec/colloquy/` directory whose internal file layout is not
   a stable contract; no consumer invokes `colloquyd` directly or depends
   on the names or number of files libexec carries. `serve` is the only
   supported way to start the daemon.
2. Two things under `$PREFIX/share/` are a deliberate exception, because
   they are meant to be read directly by a human or another agent host:
   docs under `$PREFIX/share/doc/colloquy/` (with every file they link to,
   so the links resolve with no checkout present) and the opt-in portable
   agent-skill assets under `$PREFIX/share/colloquy-agent-assets/`,
   installed but never activated. Install never creates
   `$PREFIX/share/colloquy/` itself, because with the default `PREFIX` that
   path is the CLI's own state directory.
3. The normal launchers locate the shared core and `VERSION` relative to
   the real executable, looking beside it in libexec or in the parent
   directory in a checkout. The Bash launcher also recognizes `CQ_CORE_LIB`
   as an override for the core path. A missing version reports `unknown`.
4. `VERSION` supplies the CLI version and the daemon's startup version.
   It ships in the tarball and libexec. The source Claude plugin manifest
   also carries a version that release-check compares with `VERSION`.
   Restart the daemon after upgrading so `/health` reports the new version.
5. The runtime launchers disable bytecode writes and installation strips
   copied `__pycache__` and `*.pyc` files. This covers Colloquy's launch
   paths and installed tree.
6. `make uninstall` removes only the paths install itself placed, and never
   touches state or config (`~/.local/share/colloquy`, `~/.config/colloquy`) —
   this matters specifically because, with the default `PREFIX`, `share/colloquy/`
   *is* the state directory. Uninstall deletes the current
   `share/colloquy-agent-assets/` tree and leaves the entire state
   directory alone, including any legacy assets inside it.
7. A staged `DESTDIR` has no live PATH or plugin check. The
   `installed-check` target compares the installed surfaces it can find,
   for example the CLI, a running daemon, or an installed Claude plugin.

## Consequences

A new file in the Python core needs no install-side change: it ships
inside libexec by adjacency, and nothing outside the core has to be told it
exists. The price is that nothing may ever special-case a libexec path or
invoke `colloquyd` as a bare command — doing so would turn the "opaque"
promise into a lie the moment someone relies on it, which
`scripts/regression-digest.sh`'s static layout-contract scan (part (e))
exists to catch by scanning shipped code, comments stripped, for exactly
that.

`scripts/probe-uninstall-state.sh` holds the uninstall/state-directory
overlap case directly. `scripts/probe-no-bytecode.sh`
holds the no-bytecode rule with a positive control (the same source,
imported directly without the launcher, does write `.pyc`), proving the
zero result is the launcher refusing rather than a Python that never
writes bytecode at all. `scripts/check-install-skew.sh` is deliberately
release tooling, not part of `colloquy doctor`, because doctor stays
tool-neutral and reads no vendor configuration (a Claude Code plugin's own
version is not something doctor should know how to ask about).
