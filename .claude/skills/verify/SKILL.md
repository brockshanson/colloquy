---
name: verify
summary: Exercise Colloquy CLI behavior through an isolated fixture daemon.
---

# Verify Colloquy

Use the public `bin/colloquy` CLI, not shell-function imports.

## Digest, transport, and error changes

1. Run the regression harness:
   ```bash
   scripts/regression-digest.sh
   ```
   It creates a temporary SQLite fixture, starts its own `colloquyd` on an
   ephemeral loopback port other than 7777, drives the CLI through direct and
   HTTP reads, and cleans up both on exit. Do not substitute the live database
   or daemon.
2. Run the oldest-runtime smoke check:
   ```bash
   scripts/smoke-bash32.sh
   ```
3. Treat any direct/HTTP diff, cursor mismatch, non-empty repeated read, JSON
   vocabulary drift, or `cq_err` exit/shape mismatch as a failure.

The harness normalizes only the anchored relative-age token in rendered digest
rows. IDs, ordering, rooms, senders, bodies, arrows, previews, JSON, and cursor
behavior remain byte-strict.
