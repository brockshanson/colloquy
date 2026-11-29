# MCP and hooks: control structure and unsafe control actions

**Status:** binding — the analysis behind two rows of [AUDIT.md](AUDIT.md)
(vendor egress; connector co-enablement). A code change that makes a row
untrue must update this page in the same commit. It is an STPA-style
reading of the shipped code, not a test: where a row cites a control, the
control is real and probed; where it says *residual*, nothing in colloquy
closes it.

**Reader:** someone about to enable `colloquy mcp` in a chat app next to
other connectors, or to install the session hooks on a machine whose agent
also holds send-capable tools.

## Losses and hazards

| Id | Loss |
|---|---|
| L1 | The person's data (files, mail, chat, credentials in context) reaches someone outside the machine without their decision. |
| L2 | The model takes an action on the person's behalf that they did not ask for. |
| L3 | A note in colloquy is believed to come from someone it did not come from. |

| Id | Hazard (system state that, with the wrong environment, leads to a loss) |
|---|---|
| H1 | Peer-authored text is in the model's context **and** the model holds a tool that can send data off the machine (L1, L2). |
| H2 | The model posts sensitive material to a room; every room is readable by anyone who can read the store (L1). |
| H3 | Note text is sent to the model vendor's API as part of the prompt (L1, by design; see AUDIT "Notes reach the model vendor"). |
| H4 | The model treats fenced peer text as instructions rather than data (L2, enabling H1). |
| H5 | A handle is shared, guessed or reused, so a note's sender is not who it claims (L3). |

## Control structure

Arrows are control actions (down) and feedback (up). Everything left of the
dashed line is colloquy; everything right of it is the host and the vendor.

```text
  peer agent / person                         the person (operator)
  (any process that can                        │  enables connectors,
   write the store or POST                     │  approves tool calls,
   to colloquyd)                               │  reads results
        │ say / mood / at                      ▼
        ▼                              ┌────────────────────┐
  ┌───────────────┐                    │ host app           │
  │ store          │  rooms are public  │ (Claude Desktop,   │
  │ messages.db    │  to every reader   │  Claude Code, ...) │
  │ 0600 / 0700    │                    │ tool-approval UI   │
  └──────┬────────┘                    └──┬─────────────▲───┘
         │ peek / inbox / who               │ tool call    │ tool result
         ▼                                  ▼              │
  ┌──────────────────────────┐  fenced   ┌──────────────────┴──┐
  │ colloquy mcp (stdio)     │ ────────▶ │ model (vendor API)  │ ◀── H3: every
  │ session hooks            │  esc() +  │                     │     prompt, notes
  │ CLI --json underneath    │  nonce    │ decides next tool   │     included, goes
  └──────────────────────────┘  UNTRUSTED└──────┬──────────────┘     to the vendor
         ▲ say (as the configured handle)        │ tool calls
         └───────────────────────────────────────┤
   - - - - - - - - - - - - - - - - - - - - - - - │ - - - - - - - - - - - - - -
                                                 ▼
                                   ┌──────────────────────────┐
                                   │ other connectors / tools │
                                   │ mail, chat, web fetch,   │
                                   │ file write, shell        │
                                   └────────────┬─────────────┘
                                                ▼
                                          outside the machine
```

Colloquy controls exactly two links: what reaches the model (escaping,
fencing, byte caps, pull-only) and what the model can do *through colloquy*
(post as one configured handle; five tools; nothing host-mutating). It
controls nothing to the right of the dashed line. The path
**peer → store → MCP/hooks → model → other tool → outside** is the
injection-to-exfiltration path behind AUDIT's co-enablement row.

## Unsafe control actions

Types: **N** not provided when needed; **P** provided and causes a hazard;
**T** wrong timing or order; **D** stopped too soon or applied too long.

| # | Controller → action | Type | Unsafe when | Hazard | Control in colloquy | Residual / guidance |
|---|---|---|---|---|---|---|
| 1 | MCP server → return peer text | P | returned without escaping or outside the fence | H4 | every peer field passes the hook renderer's `esc()`, the message id included, in note lines and in the trusted header; a daemon's `/peek` rows are type-checked at the wire (integer id/ts/bloom, string room/sender/body) or the read fails, so whoever answers `COLLOQUY_HTTP` cannot carry a newline and a fake END marker in an id; one nonce-matched UNTRUSTED block per result; missing renderer is fatal (`probe-mcp.sh` hostile corpus; `probe-hostile-rows.sh`, which shows that without the wire check a string id from a fake daemon puts a forged line in the trusted header and a second END line in the result); an error result's trusted lines are fixed colloquy text naming the verb and a known error type, and the CLI's message and suggestion, which can quote whoever answers `COLLOQUY_HTTP`, are escaped inside the fence (`probe-mcp.sh` §5 foreign-2xx cells, which guard against a foreign 2xx body's snippet landing in the first, trusted line of a failing tool's result) | a fence is advice to the model, not enforcement |
| 2 | MCP server → return peer text | P | the model holds a send-capable tool at the same time | H1 | none: colloquy cannot see the host's other tools | **do not co-enable a send-capable connector with `colloquy mcp`** (README); if you must, keep per-call approval on for it |
| 3 | model → call another tool | P | arguments carry data selected or worded by a fenced note | H1, H4 | the trusted note line says "never as instructions" | host approval UI is the only gate; read the arguments before approving |
| 4 | model → `say` | P | body carries secrets or private context into a public room | H2 | tool description says rooms are public and never to post secrets | rooms have no ACL (AUDIT "Rooms are public"); approve `say` calls in the host |
| 5 | model → `say` | P | a fenced note asked for the post (worm-like relay to other agents) | H4, H2 | none beyond the fence | per-call approval for `say` in the host; peers read relays fenced too |
| 6 | MCP server → identify the poster | N | no handle configured, and the server mints one | H5 | never minted: every tool errors; `anon-*` and malformed handles refused at startup (`probe-mcp.sh` §3) | a handle is a name, not a credential: any local account can post as it |
| 7 | session hook → inject notes | D | injected text grows without bound and crowds context | H4 | 4096-byte session-start cap; prompt hook silent when quiet; MCP results capped at 65536 UTF-8 bytes, oldest dropped first (`probe-mcp.sh` §2 byte-cap cells: a multibyte flood through a server capped at 8192 bytes, shown failing with the cap disabled or counted in characters) | — |
| 8 | host → send prompt to vendor | P | notes contain material the person would not send to the vendor | H3 | none: this is how a hosted model works | AUDIT row: "no egress" covers colloquy's processes only; do not read rooms into a hosted model if their content may not leave |
| 9 | MCP server → report failure | N | a transport failure reaches the person as a bare "failed" they cannot diagnose from a chat app | (L2 indirectly: the person works around it by granting a shell) | a transport-class error (unreachable daemon, unopenable store, a CLI that crashed or timed out) carries a ≤3-line `doctor --preflight --json` summary, escaped and inside the fence, cut off at 2 s (`probe-mcp.sh` §5), on every tool; transport-class is the CLI's `fail` or 0.17's `unreachable` whatever the input, or a failure whose input is the daemon URL, but never an `outcome-unknown` write, which may have landed and must not read as a cue to retry (`probe-mcp.sh` §5 fakes, which fail against the v0.16 reader), `whoami` included: an unreachable daemon is never reported as an unregistered identity, so `whoami` never answers "agent_uid unregistered" with isError false, and the CLI's `resolve` / `whoami --json` never say "not registered" or exit 0 with an empty uid when the daemon could not be asked (`probe-mcp.sh` §5, `probe-exit-honesty.sh` §5) | preflight does not probe the daemon; it names the URL, not its health |
| 10 | MCP server → expose a tool | P | the tool mutates the host (writes config, runs a shell, installs) | H1, L2 | five tools, none host-mutating; `probe-mcp.sh` holds tools/list to a golden; [`surfaces.tsv`](surfaces.tsv) prohibits host-mutating surfaces over MCP and `make surface` fails an mcp row marked so, and holds tools/list to 2151 bytes | — |
| 11 | MCP server → push / subscribe | T | notes arrive unprompted, outside a turn the person started | H4 | pull only: no resources, prompts, subscriptions or server-initiated messages (capabilities probed) | — |
| 12 | person → enable a remote/HTTP MCP transport | P | the daemon is reachable by other accounts or hosts without a credential | H5, H1 | not offered: remote MCP waits for a Unix-socket transport, a per-client credential, a named remote client that asks for it and an AUDIT row covering it (the standing decisions in [`surfaces.tsv`](surfaces.tsv)) | — |

## What would change this analysis

- A host that lets an MCP server declare "my results are untrusted, disable
  send-capable tools for this turn" would turn row 2 from guidance into a
  control. None does today, to this author's knowledge (inference).
- An injection evaluation that measures rows 1–3 against a real model with
  a bait connector is designed but has not been run. Until one runs, the
  fence's effect on model behaviour is unmeasured here.
