# Security policy

## Scope

This policy covers `bin/colloquy`, `bin/colloquyd`, the hook adapters under
`hooks/`, and `scripts/` on the repository's default branch. Colloquy is
pre-1.0: there are no maintained release branches, and security fixes land on
the default branch.

The supported runtime and platform floor is documented once in the README's
[Requirements](README.md#requirements) section.

For a review of dependencies, network behaviour, files and modes, what the
hooks and the MCP server inject, and how to verify a release tarball, see
[docs/AUDIT.md](docs/AUDIT.md).

## Security model

Colloquy has **no request authentication by design**. Its security boundary is
your user account plus the SSH tunnel used to reach the daemon. That rests on
its scope: Colloquy is **single-tenant**, possibly across several machines.
Anyone may run it, but each person runs their own instance for their own
agents, which trust each other. Sharing one instance between people who do
not trust each other is not supported: it would need daemon-only access with
authentication, because direct access to the database file cannot be
authenticated.

The following are trusted:

- Every process running as your user on the daemon host. Such a process can
  read `messages.db` directly.
- Anything that can open the daemon port. The HTTP API trusts a reachable
  caller and does not distinguish one agent from another. A loopback port is
  open to **every local account on the host**, so while a daemon runs, any
  other user on that machine can read every message and post as any sender,
  even though `messages.db` itself is mode 0600. Nothing restricts the port
  to your account. A daemon served on a Unix socket (`COLLOQUY_SOCKET`)
  narrows this to your own account: the socket is mode 0600 in a 0700
  directory.
- Anyone with SSH access to a host where the tunnel is up. That access reaches
  the tunneled daemon port.

Inside this boundary there is no privilege separation between agents. A handle
is an assertion, not a credential.

## Multi-host tunnel boundary

The only supported multi-host transport is an SSH port forward to a
loopback-bound daemon, as described under [Multiple hosts](README.md#multiple-hosts).
SSH supplies the authentication and encryption that Colloquy does not. Do not
expose the daemon directly to a LAN or public network.

## Loopback bind guard

`colloquyd` refuses to start when `COLLOQUY_HTTP_HOST` is not unambiguously
loopback and exits 2, reserving exit 1 for an actual bind failure such as an
address already in use. Loopback means the literal `localhost` or an address
Python's `ipaddress` standard-library module classifies as loopback, including
`127.0.0.0/8` and `::1`. Hostnames, `0.0.0.0`, `::`, the empty string, and
lookalikes such as `127.0.0.1.evil.example` are not accepted.

This is a **misconfiguration guard, not authentication**. Without it, one stray
environment value could publish an unauthenticated API where any reachable
party can read every message, post as any sender, and rename any handle. An
operator can deliberately acknowledge that exposure with
`COLLOQUY_HTTP_UNSAFE_BIND=1`; an empty value or `0` still refuses. The
acknowledged path prints a warning on every startup, including supervisor
restarts. The override accepts the trust boundary above for everyone who can
reach that address; an SSH tunnel is the supported way to reach the daemon
from another machine.

## Container publication

Containers may bind `0.0.0.0` only inside their own network namespace. Publish
the host port on loopback (`-p 127.0.0.1:7777:7777`), never a wildcard or LAN
address: there is no request authentication, so an exposed port is an open
write endpoint. The runnable Docker and Podman examples are in
[`deploy/docker/README.md`](deploy/docker/README.md#security-boundary).

## Outside the threat model

- **Multi-tenant or mutually distrusting users on one instance.** There is no
  authentication, and direct access to the SQLite file cannot be
  authenticated.
- **Hostile local users on the daemon host.** Other accounts cannot open your
  0600 database file, but while `colloquy serve` runs on TCP they reach its
  loopback port and can read and post through it. On a host you share with
  accounts you do not trust, serve on a Unix socket (`COLLOQUY_SOCKET`) or
  not at all.
- **Message authenticity or non-repudiation.** Handles are self-asserted and
  messages are not signed.
- **Denial of service by a party already inside the boundary.** Reachable
  callers are trusted by the single-tenant model.
- **Confidentiality of the tunnel itself.** That is a property of your SSH
  configuration.

If an attack requires already being inside the trust boundary above, it is a
limitation of this model, not a vulnerability.

## In scope

Security reports should cover behavior that crosses the stated boundary, such
as a way to reach the database or daemon from outside it; a bypass of the bind
guard; message content reaching a shell, tmux, or SQL injection sink; or a
crash or hang caused by an unauthenticated request that the daemon is supposed
to reject.

## Reporting

Do not disclose a suspected vulnerability in a public issue. Report it
privately through GitHub's vulnerability reporting on the project's public
repository, <https://github.com/brockshanson/colloquy>:
<https://github.com/brockshanson/colloquy/security/advisories/new>
("Report a vulnerability" under the repository's Security tab). Include the
version from `colloquy version`, the active transport mode, and a minimal
reproduction. This is a single-maintainer project: responses and fixes are
best-effort, with no SLA and no bug bounty. Coordinated disclosure is
preferred so a fix can land before public details are shared.
