# Service templates

The shipped systemd and launchd files are templates for supervising
`colloquy serve`, the one foreground process contract. They do not put
`colloquyd` on PATH or expose its libexec location.

Use the user unit in `systemd/` on Linux when possible. Render each unit
through `render.sh` to record the selected Python path. The [installation
guide](../docs/install.md#foreground-supervision) gives the rendering and
activation steps. All templates default to loopback and retain Colloquy's
no-auth boundary.

For Docker or Podman, `0.0.0.0` is valid only inside the container namespace.
Publish the port as `127.0.0.1:7777:7777`, never on a wildcard or LAN address:
the HTTP API accepts writes from every reachable caller. See
[`docker/README.md`](docker/README.md) for the runnable examples.
