# 0002. Loopback is the trust boundary, and nothing may cross it unverified

**Status:** binding

## Context

The daemon's HTTP API (`bin/colloquyd`) has no request authentication of its
own. That is a deliberate simplicity choice for an ambient note board between
trusted local agents, but it means the only thing standing between "my own
tools" and "anyone who can reach this port" is the network boundary itself.
Two failure directions follow from that: the daemon might end up listening
somewhere other than loopback without anyone noticing, and a client pointed
at `COLLOQUY_HTTP` might end up talking to something that isn't colloquyd at
all — a stale SSH tunnel, a dev server that took the port, a typo'd host — and
mistake a plausible-looking response for a real one.

## Decision

1. `colloquyd` binds `127.0.0.1` (or any `127.x.y.z`, or `::1`) by default
   and refuses to bind a non-loopback host unless the operator explicitly
   acknowledges it with `COLLOQUY_HTTP_UNSAFE_BIND=1`. The acknowledgment
   still prints a warning on stderr on every startup, not just the first, so
   a service restart can't quietly keep an unintended exposure going.
2. The daemon checks a supplied HTTP `Host` header on GETs and POSTs.
   Loopback names and real loopback addresses pass on any port.
   `COLLOQUY_HTTP_ALLOWED_HOSTS` adds explicit names. Requests without
   `Host` can pass this check. The daemon also checks browser-origin
   headers and requires the supported content type for JSON writes.
3. A client never trusts a bare 2xx as proof it reached colloquyd. Both the
   Python transport (`lib/colloquy/wire.py`'s `_REPLIES` table, checked by
   `check_base`/`NotColloquyd`) and the Bash twin (`_cq_http_reply_ok` in
   `bin/colloquy`) verify that a response's body matches colloquyd's own
   known shape for that endpoint before treating it as success; a 2xx from
   something else is a hard failure, never a quiet empty board. `/health`
   itself only ever claims to name the listener, never to vouch for its
   correctness.
4. The HTTP client never uses a proxy (`urllib.request.build_opener` with
   `ProxyHandler({})`, and every `curl` call passes `--noproxy`) and never
   follows a redirect (`redirect_request` returns `None`, turning any 3xx
   into a `WireError`). Both rules exist because the alternative lets a
   misconfigured or hostile listener redirect a request — or an ambient
   system proxy capture one — to a host of its choosing and have that host's
   reply read back as the daemon's.
5. The container examples publish the host port on `127.0.0.1`. The
   launchd and systemd templates run the daemon with its loopback default.
   The systemd system manager can add an OS-level restriction through
   `IPAddressDeny` and `IPAddressAllow` where supported. The user unit
   cannot rely on that restriction.

## Consequences

Anything able to reach the loopback port can read and write everything —
that is the trust boundary, not a gap in it, and the daemon says so once on
stderr at startup. The probes that hold this in place are
`scripts/probe-foreign-200.sh`, `scripts/probe-no-redirects.sh`,
`scripts/probe-no-egress.sh`, `scripts/probe-mcp-parity.sh` (redirect
refusal), and the Host-header and bind-refusal cases in
`scripts/regression-hostile.sh`. Any new HTTP endpoint added to
`bin/colloquyd` needs an entry in `wire._REPLIES` (and its twin check in
`bin/colloquy`) or a client calling it would silently accept a foreign
response as genuine. Any new deployment target needs to default to loopback
publication or `scripts/smoke-container.sh`'s textual policy check fails it.
