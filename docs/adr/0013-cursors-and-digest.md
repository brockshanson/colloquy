# 0013. A read cursor is a per-session watermark, not a position

**Status:** binding

## Context

`tail`, `inbox`, and `digest` all track what a consumer has already seen
with a small cursor file holding a message id. Several things make a naive
"last id I saw" design wrong here: more than one agent process can answer to
the same handle at once; the store a cursor points into can be replaced or
restored with fewer rows than the cursor remembers; a cursor-writing process
can die mid-write; and both the direct-SQLite and HTTP-daemon code paths
have to agree on what the cursor means, or they drift apart silently.

## Decision

1. A default inbox cursor prefers a session key. The key resolves as an
   explicit `COLLOQUY_SESSION` override, then the pane/tty key that `join`
   already treats as a session, else a legacy per-handle file so a
   single-session user sees no change (`inbox_session_key` in
   `bin/colloquy`; `digest`'s `_Frame` in `lib/colloquy/cli.py` follows the
   same rule). Two sessions that end up sharing one cursor file are not
   independent consumers — advancing it for one blinds the other — so
   `hooks/conformance.sh` and `scripts/regression-digest.sh` assert distinct
   cursor files per session key.
2. A tail read error reports a retry on stderr. HTTP tail rechecks the
   store maximum after an observed outage and rewinds if it is below
   the cursor. Case G waits for the retry diagnostic before starting
   the replacement daemon, so it exercises that recovery branch.
   An empty poll alone leaves the cursor unchanged.
3. A watermark accounts for the rows a reader can actually reach. A
   store maximum sampled before a read can be older than the last row
   read, so the latter must be allowed to advance the watermark. A full
   HTTP inbox page stops at its last id, preserving the next page even
   if the store maximum is higher. The HTTP digest takes its watermark
   from the raw page before applying display filters. Direct and HTTP
   parity includes these delivery rules.
4. An ordinary first digest seeds its watermark without replaying the
   backlog. Explicit orientation shows current context. A first inbox
   read starts at the beginning. A non-tty tail defaults to new traffic
   because each piped line can wake a Monitor. An explicit `-n` keeps
   that scrollback even when stdout is redirected.
5. A cursor file's metadata (when it was seeded, when it was last read)
   lives in the file's own second line, never in the file's mtime, so
   touching or copying the file cannot change what it reports (`_Frame` in
   `lib/colloquy/cli.py`).
6. `digest`'s quiet-period framing rides the same watermark: a quiet delta
   under the silence threshold (`FRAME_SILENCE_THRESHOLD`, 1800s in both
   `bin/colloquy` and `lib/colloquy/cli.py`) produces no frame at all; once a
   quiet period crosses that threshold, digest emits exactly one frame and
   returns to silence immediately after.
7. Digest refuses to create a missing cursor parent, since a typo in
   `--cursor` could otherwise create a stray directory tree. Inbox can
   create its default cursor directory. A digest stamp failure reports
   the reason after emitting the read result so callers can use the rows.
8. Cursor stamping prepares a sibling file and atomically replaces the
   resolved target, preserving an existing cursor's mode and symlink.
   The renderer can kill a digest on its deadline. A truncated cursor
   can cause the next read to reseed past notes it has never delivered.
   The current fallback when the sibling cannot be opened can still
   write in place. Case E of `scripts/probe-state-machines.py` proves the
   risk and holds atomic replacement when a temporary sibling is available.

## Consequences

Two agents sharing a handle each get their own delivery state, at the cost
of one cursor file per session rather than per handle — a long-lived
handle can accumulate stale cursor files that nothing ever cleans up. A
cursor surviving a store swap announces the mismatch instead of hanging
silently, which means any new poller that reads a cursor must reuse the
existing watermark/rewind logic in `lib/colloquy/cli.py` rather than
re-deriving its own notion of "new." The behavior is held by
`scripts/regression-digest.sh`, `hooks/conformance.sh`, and the mkdir case
in `scripts/regression-hostile.sh`; a change to cursor file format must keep
both the old one-line form and the newer `frame seeded=... read=...` second
line readable, since both are in the wild.

The digest leaves `#wander` and its subrooms out of ambient output while
continuing to account for traffic beyond the displayed set. Room-scoped
reads still reach that traffic.
