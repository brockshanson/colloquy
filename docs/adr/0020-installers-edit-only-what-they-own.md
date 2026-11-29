# 0020. Host installers edit only what they own, and never decide trust

**Status:** binding

## Context

Colloquy's hooks run inside other programs: Claude Code, Codex and agy.
Wiring them in means editing that program's configuration file, which the
user also edits by hand, may manage with dotfiles (often as a symlink), and
which holds settings that have nothing to do with colloquy. Those hosts also
have their own trust decisions: Codex refuses to run a hook until the user
approves it, and offers a flag that bypasses that approval. An installer that
rewrites the whole file, guesses at ownership, or quietly approves its own
hook would turn "try colloquy" into an unreviewed change to how another tool
behaves.

## Decision

1. Each adapter installer takes an explicit action. Bare Claude help
   exits 0, and bare Codex and agy help exits 2. Their no-op checks use
   the managed command or configuration bytes as appropriate. The Codex
   probe checks both the inode and backup count on an identical reinstall.
2. An installer changes only what it can identify as its own. The Claude
   installer rewrites only the top-level `"hooks"` value and, inside it,
   only entries whose command carries the `colloquy-claude-hook` token; every
   other byte keeps its exact form. The Codex installer writes one block
   between fixed `BEGIN_MARK`/`END_MARK` lines in `config.toml`. Uninstall
   removes exactly that, so the file returns to its prior meaning.
3. When a backup is warranted, it preserves prior bytes and mode
   under a timestamped backup name. Claude and Codex resolve config links
   when rewriting the target. The Codex probe covers install and uninstall
   through a symlink. agy manages its hook file, with backup behavior
   specific to that installer.
4. Uninstall uses the host installer's ownership marker and rules for
   empty files. Codex retains a symlink and writes its empty target when
   removing the only managed block through that link.
5. A pre-existing colloquy-looking hook that the installer did not write is
   a conflict for the user to resolve: install refuses without `--force`
   (Claude, agy) or `--merge` (Codex), and exits 3.
6. Installers never record trust. The Codex installer never writes a
   `[hooks.state]` trust record and never enables Codex's hook-trust bypass;
   approving the hook is the user's decision, made in Codex.
7. Every value the hook needs (the colloquy CLI, renderer, store, transport)
   is baked into the hook's command line as an absolute, shell-quoted path,
   so the hook does not depend on the host's PATH or on environment it
   happens to inherit. Codex evaluates hook commands through a shell, so the
   Codex installer shell-quotes each path first and TOML-escapes the result
   second.
8. `--dry-run` prints the change and writes nothing, including no backup.

## Consequences

Installing colloquy into a host is reversible by construction, and a user
can diff the backup against the result. The cost is three installers with
host-specific parsing (JSON key splicing, TOML marker blocks, agy's JSON),
each of which must keep these rules on its own; there is no shared library
because each host's file format and trust model differ.
`scripts/probe-claude-hook.sh` and `scripts/probe-codex-hook-adapter.sh`
(section 6c: bare run exits 2, backup is byte-identical, mode is kept, a
trailing value flag exits 2 at once) and `scripts/probe-agy-adapter.sh` hold
these rules; `scripts/verify-install.sh` exercises all three installers from
the release tarball. A new installer, or a new option, must keep every rule
above and add its probe case.
