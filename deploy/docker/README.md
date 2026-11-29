# Unsupported container example

This directory is a source-built example of Colloquy's foreground process and
persistent-state contract. It is not a supported distribution channel: no
registry image is published or supported. Build it from a reviewed checkout.
The build creates the local `make dist` tarball, installs from that artifact,
and copies only the installed tree into the final image.

The service runs as UID/GID `10001:10001`, executes `colloquy serve` in the
foreground, stores its database under `COLLOQUY_HOME=/var/lib/colloquy`, and
reports health through `GET /health`. The named volume must stay mounted at
`/var/lib/colloquy` if messages should survive replacement or restart.

## Security boundary

Colloquy's HTTP API has no request authentication. `COLLOQUY_HTTP_HOST=0.0.0.0`
and its explicit unsafe-bind acknowledgement exist only so the process can
listen across the container namespace. Every host publication below is
`127.0.0.1:7777:7777`; keep it that way. A bare `-p 7777:7777` exposes the
unauthenticated API on every host interface. Publishing on a wildcard or LAN
address does not add authentication—it lets anyone who can reach the port read
and write the database and impersonate handles.

## Docker Compose

From the repository root:

```sh
docker compose -f deploy/docker/compose.yaml up --build -d
curl -fsS http://127.0.0.1:7777/health
docker compose -f deploy/docker/compose.yaml logs -f colloquy
docker compose -f deploy/docker/compose.yaml down
```

`down` preserves the named volume. Use `down --volumes` only when you intend to
delete all container state.

The equivalent direct Docker flow is:

```sh
docker build -f deploy/docker/Dockerfile -t colloquy-local:example .
docker volume create colloquy-data
docker run -d --name colloquy --user 10001:10001 \
  --security-opt no-new-privileges \
  -p 127.0.0.1:7777:7777 \
  -v colloquy-data:/var/lib/colloquy \
  colloquy-local:example
docker inspect --format '{{.State.Health.Status}}' colloquy
docker logs -f colloquy
```

## Podman

Podman uses the same image, UID, state mount, loopback publication, foreground
command, and health endpoint. On SELinux hosts, `:Z` gives the named volume the
container-private label it needs:

```sh
podman build -f deploy/docker/Dockerfile -t colloquy-local:example .
podman volume create colloquy-data
podman run -d --name colloquy --user 10001:10001 \
  --security-opt no-new-privileges \
  -p 127.0.0.1:7777:7777 \
  -v colloquy-data:/var/lib/colloquy:Z \
  --health-cmd '["python3", "-c", "import os, sys, urllib.request as u; port = os.environ.get(\"COLLOQUY_HTTP_PORT\") or \"7777\"; body = u.build_opener(u.ProxyHandler({})).open(\"http://127.0.0.1:\" + port + \"/health\", timeout=2).read(); sys.exit(0 if body.startswith(b\"ok\") else 1)"]' \
  --health-interval 2s --health-timeout 2s --health-retries 15 \
  colloquy-local:example
podman healthcheck run colloquy
podman logs -f colloquy
```

The image ships only Colloquy's hard dependencies, so every in-container
health probe (Dockerfile `HEALTHCHECK`, Compose `healthcheck`, Podman
`--health-cmd`) is a Python-stdlib request to `127.0.0.1:$COLLOQUY_HTTP_PORT`
(default 7777), not `curl`. The `curl` lines above run on the host. Podman's
default OCI image format drops `HEALTHCHECK`, which is why the flag repeats it.

The smoke test builds a unique local image, uses a unique container and volume,
asks Docker for a free ephemeral port on `127.0.0.1` so it cannot collide with
or query a real daemon on port 7777, verifies non-root execution, health, logs,
isolated HTTP traffic, and restart persistence, then removes every resource it
created. This test-only allocation does not change the fixed loopback mapping in
the usage examples above:

```sh
scripts/smoke-container.sh
```
