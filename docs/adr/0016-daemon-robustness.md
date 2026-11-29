# 0016. The daemon bounds every resource a client could hold open

**Status:** binding

## Context

`colloquyd` is a threaded, stdlib-only HTTP/1.0 server. Each open client
connection holds a thread and a socket descriptor. Idle clients may keep
both open indefinitely, and numerous clients can exhaust descriptors under
load. Per-request SQLite connections add database descriptors, so writes
can lose access to the database even while `/health` still answers.

## Decision

1. Handler setup applies a 10-second socket timeout and starts a
   30-second timer. The timer ends the connection while a request is
   still being read. This bounds stalled input to a handler and does
   not impose a concurrency cap or a deadline on the database call.
2. When `accept()` fails because the process is out of file descriptors
   (`EMFILE`/`ENFILE`), `ThreadingServer.get_request()` sleeps briefly before
   re-raising rather than letting the server's select loop spin a core
   indefinitely; the per-connection timeouts above are what actually free
   the exhausted descriptors.
3. The Python HTTP client (`lib/colloquy/wire.py`) applies one wall-clock
   deadline (`_Deadline`) to an entire request/response exchange, shrinking
   the socket timeout before every connect, send, and `recv` to whatever
   time is left, rather than re-arming a fixed per-call timeout. A per-call
   timeout alone would never trip against a listener that drips one byte
   every 150ms, since each individual `recv` still "succeeds" — this is
   enforced per `recv`, not per logical read, since a single `readline()` of
   a dripped header is many `recv`s.
4. Application SQLite opens use `lib/colloquy/db.py` for WAL mode and
   bounded waits. Passive readiness is a separate immutable inspection.
5. The daemon keeps one SQLite connection for its lifetime. Its lock spans
   the entire core call, since a lock acquired per statement would let a
   second daemon handler write between the statements of a multi-query
   read.

## Consequences

An idle client holds resources only until the connection times out. The
server can still exhaust descriptors transiently under load and waits for
connections to expire. The Python client's exchange deadline also covers a
listener that continually sends data in small pieces. A genuinely slow
but legitimate
request (a very large body over a congested link) is bounded by the same
30s deadline as a hostile one; there is no per-client exemption. Regressions
here are held by `scripts/regression-hostile.sh` (the wall-clock deadline
behavior, and deadline-based liveness polling that tolerates fast-failing
attempts under load) and the daemon's own `handle_error`/`get_request`
overrides. Any new daemon handler or Python adapter that opens its own
socket or SQLite connection outside these paths loses these guarantees
silently.
