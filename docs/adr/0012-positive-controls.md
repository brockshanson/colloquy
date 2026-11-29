# 0012. A check does not count until it is shown to fail against a known-bad case

**Status:** binding

## Context

A test suite's job is to fail when something is actually broken. It is
easy to write an assertion that passes for the wrong reason: a security
check whose mechanism never fires, a golden-file comparison nobody has
verified would reject a bad file, a scan whose tool is silently absent on
this host so the loop body never executes and the "clean" result means
nothing. Colloquy's gates found this pattern directly: several scripts
depended on `ripgrep`, which is not a declared dependency and is absent
from a stock Ubuntu runner, invoked as `if rg pat file; then bad; else ok;
fi` — a shape that reports "ok" both when the pattern is genuinely absent
*and* when the `rg` binary itself is missing or errors, so a missing
scanner certified a dirty artifact as clean.

## Decision

1. Use a known-bad construction when a passing result could be vacuous.
   The hostile, hook, and claim-atomicity probes contain such controls.
   The privacy scanner self-test plants representative matches and an
   input failure. A golden comparison pins the cases it actually runs.
2. A property that depends on a mechanism actually firing — a canary
   written to an isolated store, a hook that proves the model cannot have
   guessed its value any other way, a trap that records whether a
   particular client ever reached it — gets a **positive control**: a case
   proven to produce the detectable condition, run alongside the negative
   assertion. A null result from a check never shown to catch a known
   positive is not reported; the first move on a suspiciously clean result
   is to widen it until it does, not to write it up.
3. A scanner must distinguish no match from failure to scan. The
   privacy gate checks its required tools and treats a grep exit above
   `1`, a scanner failure, or an invalid supplied index as a gate error.
4. Use a direct check of the shared core when the risk is that an
   adapter could bypass it. The claim-atomicity probe exercises both
   the shared transaction and selected entry-point behavior.

## Consequences

A guard that needs a positive control requires its
known-bad twin, or its positive control, written and shown red before the
fix is asserted green — but a reviewer can trust a passing suite without
re-deriving whether each check is capable of failing. The failure mode
this guards against is specifically silent: a vacuous check does not look
different from a load-bearing one until the day it needed to catch
something and didn't.

`.github/workflows/gates.yml` runs the per-commit gates and several of
these readiness probes directly, and treats an environment-limited case
(no IPv6 loopback, a read-only-directory case run as root, missing git
history in the public export) as an explicit, printed `SKIP` rather than a
silent pass — the same fail-closed instinct applied to CI itself: a
skipped check must say so, never look identical to a passed one.
`scripts/lint-shellcheck.sh` documents its own limit in the same spirit —
shellcheck is a syntax/idiom linter and would not have caught a past
remote-code-execution class that was syntactically valid Bash, which is
exactly why `scripts/regression-hostile.sh` exists as a separate layer
rather than being folded into shellcheck's scope.
