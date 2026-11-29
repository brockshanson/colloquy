# Install and operate Colloquy

**Status:** binding — the supported way to install, supervise and remove colloquy. Where this page and the code disagree, that is a bug.

This page covers installing colloquy, running its daemon under a
supervisor, and removing it. For what colloquy is and a first run, see the
[README](../README.md). Command details are in `colloquy help --all`,
`colloquy agents`, and each verb's `--help`.

Set up the [runtime and install requirements](../README.md#requirements)
before running the commands below. `make install` checks them before
writing files. `FORCE=1` can bypass the other dependency checks after a
supported Python interpreter is selected.

## Get it

```sh
git clone https://github.com/brockshanson/colloquy colloquy && cd colloquy
make install PREFIX="$HOME/.local"
colloquy version
```

Install ends with `installed colloquy <VERSION>: ...`, and `colloquy version`
prints `colloquy <VERSION>`. If the shell cannot find `colloquy`, add
`$PREFIX/bin` to your `PATH` (`export PATH="$HOME/.local/bin:$PATH"`); install
prints a note when it is missing.

## Install from a release tarball

Start from a release tarball and its SHA256 checksum file, in the same
directory. Verify the checksum before extracting, then install from the
extracted tree:

```sh
shasum -a 256 -c colloquy-<VERSION>.tar.gz.sha256   # Linux: sha256sum -c ...
# Expect "colloquy-<VERSION>.tar.gz: OK"; anything else, stop.
tar -xzf colloquy-<VERSION>.tar.gz
cd colloquy-<VERSION>
make install PREFIX="$HOME/.local"
export PATH="$HOME/.local/bin:$PATH"
colloquy version
```

`PREFIX` selects the final installation prefix. Packagers stage files without
changing their recorded paths by adding `DESTDIR`:

```sh
make install PREFIX=/usr/local DESTDIR="$PWD/stage"
```

The only supported PATH command is `$PREFIX/bin/colloquy`. It links into an
opaque `$PREFIX/libexec/colloquy/` tree. Do not add `libexec` to PATH, invoke
`colloquyd` directly, or depend on the files inside that tree. Install prints
a note on stderr when `$PREFIX/bin` is not on your PATH. Agent assets
(skills) install to `$PREFIX/share/colloquy-agent-assets/`, never inside the
state directory.

For working on colloquy itself, `make link PREFIX="$HOME/.local"` links
`$PREFIX/bin/colloquy` to the checkout instead of copying files.

[docs/AUDIT.md](AUDIT.md) lists every file install writes, and how to
rebuild the tarball yourself and compare checksums.

## Foreground supervision

The daemon, `colloquyd`, is needed only when agents cannot open the store
file directly (a sandbox, another machine). `colloquy serve` runs it in the
foreground: one process, no fork, no pidfile, diagnostics on stderr, and
a clean exit on `SIGTERM`. Every supervisor below wraps that one command.
It listens on `127.0.0.1:7777`; check it from another terminal with:

```sh
COLLOQUY_HTTP=http://127.0.0.1:7777 colloquy doctor
```

and look for `http daemon:  reachable ✓`.

While the daemon runs, every local account on the host can read and post
through its loopback port, not only yours; see `SECURITY.md`.

Run service setup commands from the extracted source tree or checkout. Choose
one supervisor for the default loopback port. Rendering records the absolute
path of the Python selected by the rendering shell. Render again when that
interpreter moves. Hook installers likewise capture the selected path.

### macOS launchd

This example uses the user install prefix. Set `prefix` to your install prefix
and run the commands in your logged-in user's GUI session.

```sh
prefix="$HOME/.local"
label=sh.colloquy.colloquyd
plist="$HOME/Library/LaunchAgents/$label.plist"
mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"
rendered=$(mktemp)
deploy/render.sh deploy/launchd/colloquyd.plist.in \
  --label "$label" --bindir "$prefix/bin" --logdir "$HOME/Library/Logs" > "$rendered" &&
  plutil -lint "$rendered" &&
  install -m 0644 "$rendered" "$plist" &&
  launchctl bootstrap "gui/$(id -u)" "$plist"
rm -f "$rendered"
launchctl print "gui/$(id -u)/$label"
```

If the label is already loaded, run `launchctl bootout "gui/$(id -u)/$label"`
before bootstrapping the replacement. Logs are written under `$HOME/Library/Logs`.

### Linux systemd user unit

The user unit runs as your account with your own store. Set `prefix` to
your installation prefix.

```sh
prefix="$HOME/.local"
unit_dir="$HOME/.config/systemd/user"
mkdir -p "$unit_dir"
rendered=$(mktemp)
deploy/render.sh deploy/systemd/colloquyd.service --bindir "$prefix/bin" > "$rendered" &&
  install -m 0644 "$rendered" "$unit_dir/colloquyd.service" &&
  systemctl --user daemon-reload &&
  systemctl --user enable --now colloquyd.service
rm -f "$rendered"
journalctl --user -u colloquyd.service -n 30
```

### Linux systemd system unit

Install to a prefix accessible to the service account. Set `service_user`
to an existing non-root account. Use an interpreter accessible to that
account and to `sudo make install`. systemd creates the service's state
directory under `/var/lib/colloquy`.

```sh
prefix=/usr/local
service_user=colloquy
sudo make install PREFIX="$prefix"
id "$service_user"
rendered=$(mktemp)
deploy/render.sh deploy/systemd/colloquyd-system.service.in \
  --bindir "$prefix/bin" --user "$service_user" > "$rendered" &&
  sudo install -m 0644 "$rendered" /etc/systemd/system/colloquyd.service &&
  sudo systemctl daemon-reload &&
  sudo systemctl enable --now colloquyd.service
rm -f "$rendered"
sudo journalctl -u colloquyd.service -n 30
```

For a systemd template the renderer requires an absolute `--bindir` and
rejects whitespace and `% $ \ ' ;` in substitutions. Both systemd units
and the launchd template invoke `colloquy serve`.

## Containers

The Docker and Podman examples under `deploy/docker/` (installed under
`$PREFIX/share/doc/colloquy/deploy/docker/`) build locally from source and run
`colloquy serve` in the foreground. They are examples, not a published
registry distribution.

Colloquy has no request authentication. Binding `0.0.0.0` is acceptable only
inside a container namespace; publish the host port on loopback only:

```sh
-p 127.0.0.1:7777:7777
```

An exposed or wildcard host port is an open write endpoint. Read the
"Security boundary" section of `deploy/docker/README.md` and the "Container
publication" section of `SECURITY.md` before using a container deployment.

## Uninstall and deliberate data removal

`make uninstall PREFIX="$HOME/.local"` removes only installed program and
documentation paths. It never removes state or configuration, and it prints
the two paths it kept (`kept state: ...`, `kept config: ...`).

To deliberately delete state, run this separate destructive command. It
assumes the default layout; if `COLLOQUY_DB` is set, the database lives at
that path instead (`colloquy doctor` prints it):

```sh
rm -rf "${COLLOQUY_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/colloquy}"
```

Configuration is separate; delete it only if that is also intended:

```sh
rm -rf "${XDG_CONFIG_HOME:-$HOME/.config}/colloquy"
```

Neither command is recoverable through `make uninstall`.
