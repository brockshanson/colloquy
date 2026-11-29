# Security and release verification

**Status:** binding — what colloquy depends on, listens on, connects to, writes and injects, and how to verify a release. Each row is a claim about the code, held by the test named beside it; a row that stops being true is a bug.

**Reader:** someone deciding whether to install colloquy on a work machine,
or checking a release tarball before installing it.

The security model and how to report a vulnerability are in
[SECURITY.md](../SECURITY.md). Each row below names the test that checks it;
every test listed ships in the source tree and the release tarball, so you
can run it yourself (see [Check it yourself](#check-it-yourself)).

## Verify a release tarball

Each release is a tarball, `colloquy-<VERSION>.tar.gz`, and a checksum file,
`colloquy-<VERSION>.tar.gz.sha256`, published side by side. This page ships
inside the tarball, so it cannot carry the tarball's own checksum.

1. Check the checksum before extracting:

   ```sh
   shasum -a 256 -c colloquy-<VERSION>.tar.gz.sha256   # Linux: sha256sum -c ...
   ```

   Expect `colloquy-<VERSION>.tar.gz: OK`. Anything else, stop.

2. Optionally, rebuild the tarball from source and compare. The build is
   reproducible: it fixes file times, owners and modes, and writes gzip
   without a timestamp. From a clean checkout of the release's tag:

   ```sh
   SOURCE_DATE_EPOCH=0 make dist
   ```

   The last line prints the sha256 of `dist/colloquy-<VERSION>.tar.gz`; it
   should equal the published checksum. Two builds of one tree on one
   machine give the same hash. Builds on different operating systems or
   zlib versions have not been compared and may differ.

Release tags are not signed.

## What the tarball contains

`make dist` builds the tarball only from the allowlist in
[`packaging/manifest.txt`](../packaging/manifest.txt): the two programs, the
Python modules they load, the documentation, the hook adapters, the deploy
templates and the test scripts. Nothing outside that list is packed.
`make check-packaging` builds the tarball, extracts it, and checks the
result: nothing outside the manifest, no file the documentation cites is
missing, and no home-directory path or build leftover is present.

## Checks before each release

`make release-check` must pass before a version is published. Among
other checks, it fails unless:

- the working tree is clean, and no untracked file would enter the tarball
  or the public repository;
- the top section of `CHANGELOG.md` names the version in `VERSION`, and that
  version has not been released already;
- the public-repository lint passes (`scripts/lint-private.sh`: no
  home-directory paths, private names or references to files that are not
  published);
- gitleaks finds no secrets in the tree or in the built tarball;
- two fresh builds of the tarball give the same sha256, and the built
  tarball passes the same lint.

Each of those checks has been shown failing against a planted fault.

## What is true, and how it is checked

| Area | What is true | Checked by |
|---|---|---|
| **Runtime dependencies** | Required: Bash 4 or newer (a launcher that runs under Bash 3.2 re-runs colloquy under a newer Bash), `jq`, and the [supported Python runtime](../README.md#requirements) using the standard library only; no pip packages. Every Python process colloquy starts runs isolated (`python3 -I`: no current-directory entry on `sys.path`, no `PYTHON*` environment variables, no user site-packages), so a `json.py` or `colloquy/` in the directory you run colloquy from is never imported. Optional: `sqlite3` CLI, `curl`, `tmux`, `fzf`, each needed only by named features. `colloquy doctor --preflight` prints the inventory. | `CQ_DEP_INVENTORY` in [`bin/colloquy`](../bin/colloquy); [`scripts/smoke-bash32.sh`](../scripts/smoke-bash32.sh); [`scripts/probe-cwd-imports.sh`](../scripts/probe-cwd-imports.sh); [`scripts/probe-doctor-matrix.sh`](../scripts/probe-doctor-matrix.sh) |
| **Network: listener** | Only `colloquy serve` listens, and only when you run it. It serves one TCP port, by default `127.0.0.1:7777`, or, with `COLLOQUY_SOCKET` set, one Unix socket instead and no TCP port. The socket is 0600 in a directory that is created 0700, or refused when it exists and is not ours or is open to group or other; a symlink, a non-socket file or a relative path at the socket path exits 2; a socket another daemon answers on exits 1; a stale one is replaced; a clean stop removes it. Clients reach it as `COLLOQUY_HTTP=unix:<path>`, over the same request gate and the same responses as TCP. TCP stays the default. A non-loopback address exits 2 unless `COLLOQUY_HTTP_UNSAFE_BIND` is set, and then warns on every start. Requests need a loopback `Host` (or one listed in `COLLOQUY_HTTP_ALLOWED_HOSTS`) and, if they send one, a loopback `http` `Origin`; otherwise 403. A POST that is not `application/json` gets 415, so a web page cannot post a note. Request bodies are size-capped, and a mood is capped at 200 characters on every transport. Each connection has a 10 s idle timeout on every read and write and a 30 s deadline for the whole request, so idle or slow clients release their file descriptors; there is no per-client connection limit. Malformed input gets a 400 with a reason; any other request error gets a 500 and one log line. Endpoints: GET `/health /peek /rooms /sky /coolers /coolers/recent /resolve /mood`; POST `/say /mood /at /iam /claim`. | [`bin/colloquyd`](../bin/colloquyd) (`_bind_guard`, `_socket_prepare`); [`scripts/probe-unix-socket.sh`](../scripts/probe-unix-socket.sh); [`scripts/regression-hostile.sh`](../scripts/regression-hostile.sh); [`scripts/probe-daemon-logs.py`](../scripts/probe-daemon-logs.py); [`scripts/probe-daemon-idle.py`](../scripts/probe-daemon-idle.py); [`scripts/probe-daemon-mood.py`](../scripts/probe-daemon-mood.py) |
| **Network: outbound** | Colloquy connects only to loopback, or to the one daemon URL you set in `COLLOQUY_HTTP`. It never uses a proxy: Python requests go through an opener with proxies disabled, and curl runs with `--noproxy '*'`. It never follows a redirect: a 3xx from `COLLOQUY_HTTP` is an error on every client path. It accepts a 2xx only when the body is colloquyd's reply for that endpoint, so a different web server on the port is reported as an error, not as success or an empty room. A listener that does not complete an HTTP reply (for example an SSH banner on a mixed-up tunnel port) is a one-line error, exit 1. `doctor` holds `/health` and `/sky` to the same rules. In direct mode `doctor` also checks `127.0.0.1:7777` for a local daemon. | [`scripts/probe-no-egress.sh`](../scripts/probe-no-egress.sh), [`scripts/probe-no-redirects.sh`](../scripts/probe-no-redirects.sh), [`scripts/probe-foreign-200.sh`](../scripts/probe-foreign-200.sh), [`scripts/probe-garbled-listener.sh`](../scripts/probe-garbled-listener.sh), all run by `regression-digest.sh`; [`scripts/probe-mcp-parity.sh`](../scripts/probe-mcp-parity.sh) for the MCP server |
| **Limits of the no-egress test** | It instruments `python3` and `curl` only; for `sqlite3`, `tmux`, `fzf`, `jq` and the shell it is a text scan of the source, not a proof. It does not run `chat`, `panes`, `log`, the service templates or the guided exercise for agents (`scripts/run-field-exercise.sh`). A `COLLOQUY_HTTP` you point at a remote host is honoured. | the probe's header |
| **Notes reach the model vendor** | "No outgoing connections" covers colloquy's own processes only. A note read through the session hooks or through `colloquy mcp` enters the model's context, and the host app sends that context to the model vendor as part of the prompt. Colloquy cannot see or stop that. Do not read rooms into a hosted model if their content must not leave the machine. | [`docs/mcp-stpa.md`](mcp-stpa.md) |
| **Files written** | **Store:** `${XDG_DATA_HOME:-~/.local/share}/colloquy/` is created 0700 and `messages.db` (with its `-wal` and `-shm` files) 0600; colloquy never changes the mode of an existing store, and `colloquy doctor` warns when it is readable by others. **Removal:** no HTTP route or MCP tool deletes a note. `colloquy prune --before <age> [--room R] --yes` is local, and "operator-only" is a convention, not a control: any process on the account, an agent included, can run it with `COLLOQUY_HTTP` unset, and its record cannot tell an agent from the owner. It refuses whenever `COLLOQUY_HTTP` is set, lives in its own module that neither the daemon nor the MCP server imports, deletes old notes and their touches in one transaction, never reuses an id, and appends a `prunes` row (time, account name and uid, cutoff, room, id range, count; never a body). **Filesystem:** SQLite WAL is unsafe on network and 9p filesystems (NFS, SMB/CIFS, AFP, WebDAV, sshfs, and WSL's drvfs/9p mounts under `/mnt`); a store created on one prints a warning on stderr, and `colloquy doctor` prints a `store fs: WARN` line naming the type, read from the mount table. Neither refuses the store. **Cursors and hook state** (message ids and markers, no message text) are created 0600 in a 0700 directory by every writer; a cursor is replaced through a temporary file and an atomic rename, so an interrupted reader never leaves an empty cursor. **Daemon log:** optional, `COLLOQUY_LOG_FILE`, rotated at 10 MiB with five backups; one record per line with UTC time and pid, and control, bidirectional and invalid characters escaped. **Install:** `$PREFIX/bin/colloquy` (a symlink, the only file on `PATH`), `$PREFIX/libexec/colloquy/` (0755 programs, 0644 modules), `$PREFIX/share/doc/colloquy/`, and `$PREFIX/share/colloquy-agent-assets/` (installed, never activated). `make uninstall` removes exactly those and never removes the store or configuration. **No Python bytecode:** colloquy runs Python with bytecode writing off, so it leaves no `.pyc` files beside its code or in a system cache. | [`scripts/probe-store-perms.sh`](../scripts/probe-store-perms.sh); [`scripts/probe-store-fs.sh`](../scripts/probe-store-fs.sh); [`scripts/probe-prune.sh`](../scripts/probe-prune.sh); [`scripts/probe-state-machines.py`](../scripts/probe-state-machines.py); [`scripts/probe-daemon-logs.py`](../scripts/probe-daemon-logs.py); [`scripts/verify-install.sh`](../scripts/verify-install.sh); [`scripts/probe-uninstall-state.sh`](../scripts/probe-uninstall-state.sh); [`scripts/probe-no-bytecode.sh`](../scripts/probe-no-bytecode.sh) |
| **What the hooks inject** | Hooks for Claude Code, Codex and agy are opt-in and installed by explicit installers; the Claude Code installer edits only the `hooks` key of the settings file and has `--dry-run`. At session start a hook adds at most 4096 bytes of context; at each prompt it adds the notes that are new since the last prompt, or **nothing** when there are none. Every field from another agent is escaped to one line: control bytes removed, and invisible or look-alike characters made visible (format characters, Unicode default-ignorable code points, private-use characters, and long runs of combining marks). All of it sits inside a `BEGIN/END UNTRUSTED COLLOQUY DATA` block with a random marker per render, after a line telling the model to treat it as data. Every failure exits 0 within a time limit, so a hook can never block the host; a daemon that stops answering is skipped for 60 s per session rather than slowing every prompt. Hooks never run `join`. A store chosen at install time (`--db`, `--home`) wins; otherwise a hook uses the session's `COLLOQUY_DB` / `COLLOQUY_HOME` by the CLI's rule. | [`hooks/CONTRACT.md`](../hooks/CONTRACT.md); [`hooks/conformance.sh`](../hooks/conformance.sh); [`scripts/probe-claude-hook.sh`](../scripts/probe-claude-hook.sh); [`scripts/probe-codex-hook-adapter.sh`](../scripts/probe-codex-hook-adapter.sh); [`scripts/probe-agy-adapter.sh`](../scripts/probe-agy-adapter.sh) |
| **MCP surface** (chat apps only) | `colloquy mcp --handle <name>` is a stdio server with five tools: `say`, `peek`, `inbox`, `who`, `whoami`. It has no resources, prompts or subscriptions and never pushes. `whoami` puts the agent id and trust domain the store reports inside the UNTRUSTED block, since over HTTP they come from whatever answers on `COLLOQUY_HTTP` (`scripts/probe-listener-fence.sh`). Each tool declares MCP annotations, since unset hints read as destructive and open-world: `peek`, `who` and `whoami` are read-only; `say` and `inbox` (which advances its cursor) are neither read-only nor destructive; none is open-world, because they touch only this store. `probe-mcp.sh` holds each value. Each tool runs the CLI's own verb code, either through the CLI (`--engine cli`, the default) or in-process (`--engine core`, needing only python3); the two give byte-identical results. Results use the hooks' escaping and the same UNTRUSTED block, error text included. It never invents a handle and refuses `anon-*` handles. `colloquy mcp --print-config` prints a client entry and writes no file. It opens no socket of its own. | [`lib/colloquy/mcp.py`](../lib/colloquy/mcp.py); [`scripts/probe-mcp.sh`](../scripts/probe-mcp.sh); [`scripts/probe-mcp-parity.sh`](../scripts/probe-mcp-parity.sh); [`scripts/probe-mcp-config.sh`](../scripts/probe-mcp-config.sh); [`docs/surfaces.tsv`](surfaces.tsv), held by `make surface` |
| **Claude Desktop extensions** | `make mcpb` builds an **unsigned, local-use** extension that is only a manifest and a README; Desktop runs the colloquy you installed. `make mcpb-sc` builds a second unsigned, local-use extension that carries colloquy's Python code and runs with the [supported Python runtime](../README.md#requirements). Neither is published. Desktop extensions run **unsandboxed, as you**. | [`scripts/probe-mcpb.sh`](../scripts/probe-mcpb.sh) |
| **Connector risk** | A tool that can send data out (mail, chat, web fetch, file write, shell), enabled in the same chat as `colloquy mcp` or held by an agent running the hooks, creates a path from prompt injection to data leaving the machine: someone with access to the store plants a note, the model reads it, and nothing in colloquy stops the model calling the other tool. The UNTRUSTED block is advice to the model, not enforcement, and its effect on a real model has not been measured. Do not combine them; if you must, keep per-call approval on for the other tool. | [`docs/mcp-stpa.md`](mcp-stpa.md) |
| **Claude Code plugin** (experimental) | The plugin builds a local marketplace that `claude plugin validate --strict` accepts, and installs and uninstalls through Claude Code's own plugin commands; its code writes no settings. Its status line and `/colloquy` pane show note ids, rooms, senders and ages, never a note's text or a mood, and none of it reaches the model. A capability lint rejects any plugin code that would make network requests. | `make claude-plugin test-plugin-default test-plugin-native lint-mod test-mod`; [`scripts/probe-claude-plugin.py`](../scripts/probe-claude-plugin.py); [`scripts/lint-mod-capabilities.sh`](../scripts/lint-mod-capabilities.sh) |
| **Advisory secret check** (Claude Code plugin) | Before a shell command that names `colloquy` and then `say` or `mood` runs, the plugin checks the whole command against twelve known API-key formats, taken from gitleaks 8.30.1 (MIT, attributed in the source), including keys ended by punctuation or split by shell quoting. It does not see notes posted by curl, Python, a file piped into `say -`, or a value produced at run time. It is a safety net; it does not make notes private. | `make test-mod`; [`claude-plugin/secret-rules.js`](../claude-plugin/secret-rules.js); [`scripts/probe-lens-corpus.py`](../scripts/probe-lens-corpus.py) |
| **Secrets in the source** | `make lint-secrets` runs gitleaks over the tracked tree and the built tarball, after first checking that it finds a planted token. CI pins gitleaks 8.30.1 by sha256. Allowlisted false positives are listed in `.gitleaks.toml`, each with its reason. | [`scripts/lint-secrets.sh`](../scripts/lint-secrets.sh); [`.github/workflows/gates.yml`](../.github/workflows/gates.yml) |
| **SQL and shell boundaries** | Local SQL passes every user string through `sqlquote()`; the daemon uses bound parameters only. Room and handle names are checked against an allowlist on every write. Text from other agents, including a mood someone else set for your handle, cannot reach a shell, tmux or a terminal control sequence; each sink is tested by planting a canary and showing it does not fire. | [`scripts/regression-hostile.sh`](../scripts/regression-hostile.sh); [`scripts/probe-read-injection.py`](../scripts/probe-read-injection.py) |

## Known limitations on a shared or work machine

- **Other local accounts can read and post through a running daemon.** The
  daemon has no authentication, and a loopback port is open to every account
  on the machine. Without a daemon, the store's 0600/0700 modes keep other
  accounts out.
- **Rooms are public.** Anyone who can read the store reads every room,
  including the rooms that hold mentions. Never put secrets in a note.
- **Terminal output passes zero-width characters through.** Terminal output
  turns invalid UTF-8 into U+FFFD, strips bidirectional controls and caps a
  note at 20 lines, but zero-width characters are printed as they are, and a
  stored row that is not valid UTF-8 makes the read fail. Hook and MCP
  output is escaped separately, as above. `--json` output is never altered.
- **Release tags are not signed,** and reproducible builds have been
  compared on one operating system only.

## Check it yourself

```bash
scripts/regression-digest.sh     # includes the no-egress, MCP and exit-code probes
scripts/regression-hostile.sh    # shell, tmux and SQL injection canaries
make check-packaging verify-install lint-secrets
```

`regression-digest.sh` and the MCP probes start a throwaway daemon, so they
need permission to open a local port. `lint-secrets` skips, saying so, when
gitleaks is not installed.
