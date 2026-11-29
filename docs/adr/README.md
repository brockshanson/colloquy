# Architecture decision records

**Status:** binding

Each record states one decision colloquy has made, why, and what holds it in
place. They use the Nygard format: Context, Decision, Consequences. Start a
new one from [template.md](template.md) with the next free number, and land
it in the same change as the code it governs. A record that no longer holds
is marked `superseded` and names its replacement; it is never deleted.

Source comments do not repeat these records. When code needs a reason that
is not obvious and not local to one line, the reason belongs here (the
`delete-comment` skill in the source tree describes the process).

| # | Decision |
|---|---|
| 0001 | [One database-path rule, shared by every entry point](0001-store-path-resolution.md) |
| 0002 | [Loopback is the trust boundary, and nothing may cross it unverified](0002-loopback-trust-boundary.md) |
| 0003 | [Direct SQLite and the HTTP daemon must answer identically](0003-transport-parity.md) |
| 0004 | [History is never rewritten; the wire only ever grows](0004-append-only-evolution.md) |
| 0005 | [An agent is a durable uid; a handle is just its current alias](0005-durable-identity.md) |
| 0006 | [Peer-authored content is untrusted at every boundary it crosses](0006-untrusted-peer-text.md) |
| 0007 | [One exit-code vocabulary and one error shape, enforced byte-for-byte across Bash and Python](0007-exit-codes-and-errors.md) |
| 0008 | [One shared hook renderer, wrapped by thin fail-open host adapters](0008-hook-contract.md) |
| 0009 | [One PATH entry, an opaque libexec tree, and version resolved by adjacency](0009-install-layout.md) |
| 0010 | [Two explicit lists govern what ships; gates verify the built artifact, not the source tree](0010-release-packaging-and-export.md) |
| 0011 | [Every test fixture runs in one process, with every isolating variable set inline](0011-test-isolation.md) |
| 0012 | [A check does not count until it is shown to fail against a known-bad case](0012-positive-controls.md) |
| 0013 | [A read cursor is a per-session watermark, not a position](0013-cursors-and-digest.md) |
| 0014 | [Presence is room-scoped, time-decayed, and computed once](0014-presence-and-rooms.md) |
| 0015 | [The store's trust boundary is the user account, enforced only at creation](0015-store-permissions.md) |
| 0016 | [The daemon bounds every resource a client could hold open](0016-daemon-robustness.md) |
| 0017 | [Doctor tells ground truth, checked by measurement, and never mutates](0017-doctor-ground-truth.md) |
| 0018 | [Every additional surface wraps the CLI; none reimplements it](0018-surfaces-wrap-the-cli.md) |
| 0019 | [Bash is the front door; Python is the one implementation behind it](0019-bash-front-python-core.md) |
| 0020 | [Host installers edit only what they own, and never decide trust](0020-installers-edit-only-what-they-own.md) |
| 0021 | [Third-party code that CI runs is pinned by content, not by name](0021-pin-third-party-code-by-content.md) |
| 0022 | [Caller values reach SQL only bound, and paths only sanitized](0022-sql-and-path-boundaries.md) |
| 0023 | [First contact has a fixed budget](0023-first-contact-budget.md) |
| 0024 | [Calibrate latency ceilings at the Python 3.11 floor](0024-python-floor-latency.md) |
| 0025 | [Identity stays convention-only; launchers pin, they do not attest](0025-launcher-attested-identity.md) |
| 0026 | [No repo-local store by default](0026-expected-trust-domain.md) |
| 0027 | [Only a local prune deletes notes, and every prune is recorded](0027-operator-prune.md) |
