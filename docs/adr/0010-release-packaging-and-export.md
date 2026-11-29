# 0010. Two explicit lists govern what ships; gates verify the built artifact, not the source tree

**Status:** binding

## Context

The development repository also tracks material that is not part of
Colloquy and must never reach a stranger installing it or reading the
public source: maintainer tooling, issue-tracker state, internal review
records, and a private-terms file used to scan for the maintainer's own
identifying strings. It also carries things
that legitimately *should* ship even though they look like internal
plumbing — the CI workflow, the packaging scripts, the private-terms
*loader* (as opposed to the terms themselves). Two different artifacts are
built from this one repo (a public source export, and a release tarball),
each with its own idea of "what ships," and getting either wrong either
leaks something private or hands a packager an artifact with a dangling
reference inside it.

## Decision

1. `packaging/manifest.txt` selects the release tarball files.
   The builder requires listed paths, unpacks recursive entries as a
   set, and applies the release excludes. Packaging lint checks the
   resulting archive and its shipped-document links.
2. The public source export is built from a separate, opposite
   **denylist**, `packaging/public-export.exclude`: every tracked path
   *except* what is named there (`git ls-files` minus the list), with no
   project history. `scripts/lint-private.sh` reads this file: in
   `--worktree`/`--rev` modes it's a filter (those paths are excluded by
   design); in `--tree`/`--tarball` modes, a path matching an entry that is
   nonetheless *present* is itself a violation. The tarball guard inventories
   the whole archive before scanning. It rejects members outside its sole
   release directory, VCS metadata at any depth, and unsupported entries.
3. The manifest, public exclude list, and `.gitleaks.toml` ship with the
   tarball. `cliff.toml` belongs to the source export. The maintainer-local
   `packaging/private-export.exclude` and `packaging/private-export.allow`
   stay out of the artifact. The privacy scan checks the overlay's names
   inside artifact paths and bytes, with an exact-word allowance scoped to
   its configured file. Standalone scans report reduced scope when owner
   inputs are missing. Maintainer release approval requires the overlay,
   owner patterns, tracker inventory, and supplied handle list.
4. Maintainer-identifying content is kept separate from the mechanism that
   scans for it: `packaging/private-terms.txt` holds the maintainer's actual
   terms and never ships; `scripts/private-terms.sh` is the one loader
   every scanning gate sources, and it is read from beside the scanning
   script, never from the artifact under inspection, so a tarball cannot
   weaken the check that inspects it. Every guard that uses it names the
   file so its absence prints `SKIP private-terms: <path> absent` and
   still runs the generic home-path check. The packaging owner scan also
   checks for non-default loopback ports.
   Terms are case-insensitive extended regular expressions, one per line.
   Only whole comment lines are ignored because a `#` can be part of
   a pattern. A present but empty or invalid terms file fails the guard.
   Generic fixture exemptions apply by named file and never exempt matches
   for actual private terms. Both artifact and export gates use the same
   list.
5. `scripts/lint-comments.py`, checked against `packaging/comment-baseline.tsv`,
   is a ratchet gate on source comments in the files that ship: it counts
   non-functional comment lines per file and fails if a file's count rises
   above its recorded baseline, or if an unlisted file has any. The
   baseline only ever goes down (`--update-baseline` refuses a rise), so a
   comment block removed for carrying a design decision stays removed.
6. The packaging and install checks inspect the built artifact. CI also
   includes packaging checks on push and pull request. `verify-install`
   defaults to a disposable prefix. `release-check` runs its own
   release-readiness checks.
7. The container bootstraps Python, then gets the remaining runtime
   packages from the artifact's `doctor --preflight` inventory. The
   pre-bootstrap dependency miss is expected. The Docker build checks
   preflight again with the dependencies installed. Apt packages are
   selected at build time from the slim base's repositories, which is why
   the Dockerfile has local Hadolint exemptions for unpinned apt versions.

## Consequences

Anything that should ship but isn't named anywhere fails loudly at build
time (a missing manifest entry) rather than silently reaching an installed
artifact with no checkout to fall back on. The two-list design means a
contributor has to know which list governs which artifact — adding a file
to the tarball and adding it to the public export are different edits, and
a file can legitimately be in one and not the other.

`scripts/lint-packaging.sh` holds manifest citation-integrity by extracting
the actual built tarball, never reading the source checkout. `scripts/lint-private.sh`
holds the export denylist, the private-terms scan, and dangling references
with a `--self-test` positive control that plants one of each violation and
asserts every one is caught. `scripts/release-check.sh` combines release metadata, refs, packaging
and privacy checks (no
early exit) and additionally proves `make dist` is byte-for-byte
reproducible across two independent builds. A change to either list, to
`private-terms.sh`'s pattern set, or to the comment ratchet's baseline
format means updating the matching probe (`lint-packaging.sh`,
`lint-private.sh`, or `lint-comments.py`) in the same change.
