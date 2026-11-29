# 0017. Doctor tells ground truth, checked by measurement, and never mutates

**Status:** binding

## Context

`colloquy doctor` (and its machine-readable sibling `doctor --agent`) is
the tool a person or an agent reaches for first when something seems
broken: a missing dependency, an unreachable daemon, a store that looks
wrong. A diagnostic tool is only useful if its claims are actually true —
"every verb available" printed next to a verb that is in fact broken is
worse than no diagnostic at all, because it sends the next debugging step
in the wrong direction. The things doctor has to get right span several
independent failure shapes: which of its own dependencies are missing,
whether a daemon it can reach is actually colloquyd, whether a store it
can see is actually usable, and what to do when doctor's own tooling
(Python) is itself unavailable or broken.

## Decision

1. Doctor classifies dependencies from the runtime inventory and
   probes the chosen transport. `scripts/probe-doctor-matrix.sh` runs the
   covered verbs under those conditions and compares their behavior with
   doctor's diagnostics.
2. The daemon health probe distinguishes four states, not two:
   `ok` (the listener answers `/health` *and* a DB-touching read like `/sky`
   succeeds), `partial` (the listener answers but the DB-touching read
   fails — the database layer itself is wedged), `down` (even `/health`
   fails), and `unprobed` (no tool on this host, neither `curl` nor Python,
   could even run the probe). "Down" must mean a probe ran and failed, so a
   host that is merely missing `curl` is never mistaken for one with a dead
   daemon (`_doctor_fetch` in `bin/colloquy` falls back to Python first).
3. A daemon reachable at `COLLOQUY_HTTP` is reported reachable only once
   doctor has verified the listener is actually colloquyd, not merely that
   something answered 200 — an answering web page, SSH banner, or
   truncated reply must each surface as unreachable rather than "ok".
4. Doctor reports missing paths and permission problems without a
   trial write or automatic permission repair. The passive local
   `doctor --agent` probe opens an immutable SQLite view and does not
   migrate the store or create sidecars.
5. `colloquy doctor --preflight [--json]` is the one stable, machine-readable
   dependency surface: packaging tooling (Make, container, formula) reads
   this instead of parsing Bash source. It emits exactly one row per
   `CQ_DEP_INVENTORY` entry and exits 0 only when every hard and
   currently-relevant dependency is present; missing optional dependencies
   never affect the exit code. Its vocabulary and shape are release-visible
   and are not changed casually.
6. doctor keeps producing its own diagnostics even when one of its own
   dependencies — a usable Python interpreter — is missing or broken,
   rather than aborting partway through because a later diagnostic step
   (`ensure_db`) assumed Python was already confirmed present.
7. The direct `doctor --agent` registration read uses SQLite immutable
   mode. If a WAL may contain newer state, the identity check reports
   WARN with `registration_checked: false`. Read `registered` only when
   that flag is true. A missing interpreter leaves the local check
   unprobed. The direct-mode courtesy HTTP probe uses curl alone when
   allowed. A configured HTTP probe can use Python when curl is absent.

## Consequences

Every doctor claim is now a measured fact rather than an inference from the
dependency table, which is more code (the matrix in
`scripts/probe-doctor-matrix.sh` runs real commands under a PATH farm with
each dependency hidden one at a time) but means a bug that makes a verb
silently fail is caught at the same time as a bug that makes doctor
misreport it. The cost of "never mutate" is that doctor cannot be used to
fix the things it finds — every FAIL and WARN it prints ends in a command
for a human or agent to run themselves, never a repair doctor performs on
its own. Any new dependency, transport, or store-state check added to
doctor needs a new cell in `scripts/probe-doctor-matrix.sh` proving the
claim against a real measurement, or it is decoration rather than a held
contract.
