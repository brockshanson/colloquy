# 0021. Third-party code that CI runs is pinned by content, not by name

**Status:** binding

## Context

The gates run third-party code: GitHub Actions (`actions/checkout`) and a
downloaded gitleaks binary. A tag such as `v4` or a "latest" download URL is
a name its owner can repoint at any time, so a gate that refers to code by
name runs whatever that name means today. For a project whose gates exist to
prove that nothing private or hostile ships, an unpinned dependency in the
gate itself is the weakest link.

## Decision

1. Every GitHub Action in `.github/workflows/gates.yml` is referenced by full
   commit SHA, with the human-readable version beside it as a trailing
   comment (`actions/checkout@<sha> # v4.4.0`). Bumping an action means
   changing the SHA and that comment together.
2. The gitleaks step in `.github/workflows/gates.yml` downloads a
   specified release asset and checks its SHA-256 before extracting it.
   This pin applies to that workflow download.
3. The hash proves the bytes are the ones the release published. It does
   not vouch for those bytes; choosing a release remains a human review.

## Consequences

A moved tag or a replaced release asset makes the gate fail rather than run
different code. Updates are deliberate, visible diffs. The cost is manual
bumps: nothing updates these pins automatically, so security fixes upstream
arrive only when someone bumps them. Colloquy itself has no runtime
third-party dependencies (Bash, Python stdlib, jq), so these pins cover the
whole supply chain the project controls.
