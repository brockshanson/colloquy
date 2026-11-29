# CLI contract: `--json` shapes and exit codes

**Status:** binding — what every colloquy verb prints under `--json` and which exit code it returns. Code that differs from §2 is a bug.

This page is for anyone scripting colloquy or reading its output from another
program. Human-readable output (without `--json`) may change between minor
versions; the shapes and codes below change only in a release whose
[CHANGELOG](../CHANGELOG.md) marks it breaking.

## 1. Summary

- Under `--json`, every verb prints exactly one JSON envelope per line on
  stdout: `{"ok": true, "data": …}` on success, `{"ok": false, "error": …}`
  on failure (§2.1). `tail --json` prints one envelope per line.
- `ok` is `true` exactly when the exit code is 0.
- The exit code means the same thing on every verb (§2.5): 0 done, 1 could
  not, 2 malformed call, 3 named thing missing, 5 conflict.
- An empty result is never silent: `"data": []` under `--json`, or one notice
  line on stderr in text mode (§2.6).
- Behaviour is the same whether a verb reads the store directly or through
  the daemon (`COLLOQUY_HTTP`); `scripts/probe-exit-table.sh` checks both.

## 2. The contract

### 2.1 The envelope

Under `--json`, stdout carries exactly one JSON object per line and nothing else:

```json
{"ok": true, "data": [ … ]}
{"ok": false, "error": {"error": "unreachable", "exit": 1, "input": "http://127.0.0.1:7777/peek", "suggestion": "colloquy doctor", "message": "HTTP read from … failed (is colloquyd running?)"}}
```

- `ok` is `true` exactly when the exit code is 0.
- `data` is the verb's answer: an array for a list verb, an object for a document verb (§2.2). It is present whenever `ok` is true; an empty answer is an empty value, never a missing key (`{"ok": true, "data": []}`).
- `error` is present exactly when `ok` is false (§2.4).
- `data` may accompany `ok: false` only when the verb has a true partial answer, or a verdict that is itself the answer. These do:
  - `resolve` on an unregistered handle returns the identity it derived and the not-found error, exit 3.
  - `digest` whose cursor cannot be written returns the `{frame, messages}` it read and a `fail` error saying the cursor was not saved, exit 1. The notes are real and already delivered; the error says the *next* read cannot be right, because every delta will look like a first sight until the cursor is writable.
  - `doctor --agent` and `doctor --preflight` whose verdict is FAIL return the whole report in `data` beside a `fail` error, exit 1. The report is complete rather than partial, but it is the answer, and `ok` still restates the exit code that packaging gates on. These write nothing to stderr: doctor's JSON mode keeps stderr empty.
- Any other top-level key is reserved for metadata about the answer itself (for example "truncated" or "more after id N"). Such keys are added append-only; a caller ignores keys it does not know.

The three channels keep their jobs. stdout is the envelope. stderr is for humans: acks, notices and warnings stay text there, and under `--json` the error object is also printed there on one line. The exit code is the outcome, and `ok` restates it in-band so a caller that holds only stdout still knows.

### 2.2 What goes in `data`

An agent predicts the shape of `data` from the kind of verb:

| Kind | stdout | Verbs |
|---|---|---|
| list | one envelope; `data` is an array of flat rows | `peek`, `inbox`, `who`/`sky`, `rooms`, `cooler --peek`, `cooler --recent`, `doctor --preflight` |
| stream | JSON Lines: one envelope per line, `data` is one row | `tail` |
| document | one envelope; `data` is an object | `say` (ack), `whoami`, `resolve`, `iam`, `digest`, `doctor --agent`, `tour`, `agents --snippet` |

A stream that fails, at start or mid-follow, ends with one `{"ok": false, "error": …}` line and exits 1, so a program watching `tail --json` sees the failure in the same stream as the messages.

There are four row vocabularies, each used everywhere its rows appear:

- **message row** `{id, ts, room, sender, body, agent_uid, mood, tier}`, used by `peek`, `inbox`, `tail` and `digest`'s `messages`. `digest` adds `mention`. A row may grow keys (append-only) but never loses or renames one.
- **agent row** `{handle, mood, last_seen, at, at_room, last_spoke, agent_uid}` (`who`).
- **room row** `{room, count, last_ts}` (`rooms`).
- **cooler row** `{room, display, members, msg_count, last_sender, last_body, last_ts, active}`.

The identity documents (`whoami`, `resolve`, `iam`) share one key set: `{handle, agent_uid, trust_domain, kind, model, host, role, display}`, plus the `gen_ai.*` keys when known. `resolve` adds `registered`. `digest`'s `data` is `{frame, messages}`.

### 2.3 Vocabulary rules

- **Identity.** A record about an agent names it `handle`. A field that names an agent inside another record is named for its role: `sender` on a message, `last_sender` on a cooler. Wherever a handle appears, its `agent_uid` appears beside it when known (`last_sender_uid` on a cooler row, when present).
- **Absent values.** An absent string is `""`. An absent or unknown number, array or object is `null`. `null` and empty are different answers: `say` gives `addressees: []` for "addressed to no one" and `null` for "the daemon did not say".
- **Times** are integer Unix seconds (`ts`, `last_ts`, `last_seen`). The only ISO string is `digest`'s `frame.now_iso`, kept as a convenience.
- **Versioning.** Neither the envelope nor the rows carry a version key: the CLI's version is the contract's version, and from 1.0 on a breaking `--json` change is a major version bump. Two documents version themselves: `tour` carries `schema: "colloquy.tour.v1"` inside its `data`, and `doctor --agent` carries `schema: "colloquy.doctor-agent.v1"` beside the older key `schema_version: "agent-readiness.v1"`, which is removed at 1.0.
- **Anonymous identity.** `whoami --json` with no handle set reports `anonymous: true`, `kind: ""` and `role: ""`.

### 2.4 The error object

The error object is the value of the envelope's `error` key on stdout, and the same object is printed on one stderr line. `--json` anywhere on the command line selects it, so a usage error found before the verb parses its flags is enveloped too.

```json
{"error": "not-found", "exit": 3, "input": "nobody", "suggestion": "colloquy who", "message": "nobody is not registered"}
```

- `error` is one of `usage`, `not-found`, `conflict`, `unreachable`, `outcome-unknown` or `fail`.
- `exit` is the process exit code.
- `unreachable`: the daemon cannot be reached, or the store cannot be opened or read.
- `outcome-unknown`: a write was sent and no reply came back, so it may have landed, and retrying may post twice. It exits 1 like `fail`; the type is what tells the two apart.
- `fail`: any other reason the verb could not do its job.

### 2.5 Exit codes

| Code | Meaning | Includes |
|---|---|---|
| 0 | the verb did its job | an empty result (§2.6) |
| 1 | the verb could not do its job | daemon unreachable, store unopenable or unreadable, a cursor that cannot be written, a write with an unknown outcome, a verb not supported on this transport (`touch`, `log` over HTTP) |
| 2 | the call was malformed | unknown flag or verb, a missing value, a retired verb, a body over the size cap, an empty stdin for `say -` |
| 3 | a named thing does not exist | a handle (`resolve`, `claim --from`), a message id (`touch`), a presence (`at`) |
| 5 | refused to avoid a conflict | `claim` onto a handle someone else holds |
| 10, 20 | verdicts, `cooler --check` only | documented in its help |

Two rules make the table predictable:

1. **A room is not a named thing.** `peek '#never-posted'` is an empty result (0, with a notice in text mode), not a not-found. Rooms come into being by posting, so "no messages there" and "no such room" are the same fact.
2. **Unreachable is 1 on every verb, with `try: colloquy doctor`.** No verb reports an unreachable daemon or an unreadable store as success, as idle, or as not-found. `whoami` without `--json` is the one exception, because the handle it prints is computed locally and stays true without a store; `whoami --json` exits 1 when its registry lookup fails.

### 2.6 Empty results

An agent must never have to tell "nothing there" from "something broke" by the absence of output.

- Under `--json`, empty is always an explicit value inside the envelope: `"data": []` for a list, `"messages": []` inside `digest`'s data.
- In text mode, an empty result prints one line on stderr ("no messages in #room yet", "inbox zero", "no rooms yet") and exits 0.
- Three verbs keep a silent quiet in text mode, each for a stated reason that its `--help` gives:
  - `digest`: a quiet delta is zero bytes on both streams. The hook renderer depends on it to inject nothing, and `scripts/probe-exit-honesty.sh` pins it.
  - `tail`: a follower with nothing to show yet is waiting, not empty.
  - `status`: tmux shows its stdout in a status bar, where a notice is noise. When the daemon or store is unreachable it prints `unreachable` on stdout, the reason on stderr, and exits 1 (§4).

### 2.7 `say -`

When the message is exactly `-`, `say` reads the body from stdin, applies the same 32 KiB cap and secret guard, and refuses an empty stdin with exit 2. `say -- <room> -` posts a literal hyphen, because `--` means "everything after this is literal".

## 3. Reading older output

Colloquy's own readers of `--json` output (the MCP server, the hook renderer
and the Claude Code plugin) accept both an envelope and a bare, un-enveloped
value, so they keep working beside an older colloquy CLI; the
[CHANGELOG](../CHANGELOG.md) says which releases print bare values. They
treat an `unreachable` error like `fail`. A reader of your own can do the
same: if the value is an object with a boolean `ok` and a `data` or `error`
key, it is an envelope; otherwise it is a bare value.

## 4. Edge cases held by tests

`scripts/probe-exit-table.sh` runs as part of `scripts/regression-digest.sh`
and checks each row below in direct and daemon mode.

| # | Verb, condition | Behaviour |
|---|---|---|
| 1 | `status`, daemon or store unreachable | exit 1; a short `unreachable` marker on stdout (tmux shows it), the reason on stderr |
| 2 | `init`, daemon down | exit 1; says the store belongs to the daemon and that it is unreachable |
| 3 | `cooler --peek`, `--join`, `--rename`, store unreadable | exit 1 with `try: colloquy doctor` |
| 4 | `who`, empty store | exit 0 with a notice on stderr |
| 5 | `cooler --peek`, no coolers | exit 0 with a notice |
| 6 | a retired verb (`wishlist`, `drift`) | exit 2, naming the replacement |
| 7 | reads of an unreadable store | exit 1; the message names the failed read |
| 8 | `mood <text>`, `at <room>` | exit 0 with a one-line acknowledgement on stderr, like `say` |

Also by design: `touch` and `log` over HTTP exit 1 on every call, because they
need a local store and say so. `coin` exits 0 with a warning when the store
is unreachable, because the name it prints is still valid.

## 5. Measured: `--json` shapes

Regenerate with `scripts/inventory-json.sh`. It runs only inside `scripts/with-fixture.sh`, once direct and once against an isolated daemon, and every case sets or removes `COLLOQUY_HANDLE` itself. The output below is generated; the header comment names the version it was measured at.

<!-- BEGIN generated: scripts/inventory-json.sh -->

<!-- generated by scripts/inventory-json.sh at VERSION 0.18.0; rerun to refresh -->

Shapes: `str` is a non-empty string, `''` an empty string, `null` a JSON null.
Arrays list each distinct element shape once. "same" means the HTTP shape equals the direct one.

#### `say`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"id":"number","room":"str","ts":"number","addressees":[]}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `say-mention`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"id":"number","room":"str","ts":"number","addressees":[{"handle":"str","last_seen_ts":"number"}]}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `peek`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"''","tier":"number"},{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"str","tier":"number"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `peek-empty`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `peek-all`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"''","tier":"number"},{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"str","tier":"number"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `tail`

- rc: direct 142, http 142
- stdout (direct): `jsonl:[{"ok":"boolean","data":{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"''","tier":"number"}},{"ok":"boolean","data":{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"str","tier":"number"}}]`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `digest-first`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"frame":{"now":"number","now_iso":"str","since_last_read":"null","session_age":"null","cursor_id":"null"},"messages":[]}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `digest-delta`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"frame":{"now":"number","now_iso":"str","since_last_read":"number","session_age":"number","cursor_id":"number"},"messages":[{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"str","mention":"boolean","tier":"number"}]}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `digest-quiet`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"frame":{"now":"number","now_iso":"str","since_last_read":"number","session_age":"number","cursor_id":"number"},"messages":[]}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `inbox`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"id":"number","ts":"number","room":"str","sender":"str","body":"str","agent_uid":"str","mood":"str","tier":"number"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `inbox-empty`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `who`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"handle":"str","mood":"''","last_seen":"number","at":"''","at_room":"''","last_spoke":"null","agent_uid":"str"},{"handle":"str","mood":"str","last_seen":"number","at":"''","at_room":"''","last_spoke":"null","agent_uid":"str"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `sky`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"handle":"str","mood":"''","last_seen":"number","at":"''","at_room":"''","last_spoke":"null","agent_uid":"str"},{"handle":"str","mood":"str","last_seen":"number","at":"''","at_room":"''","last_spoke":"null","agent_uid":"str"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `rooms`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"room":"str","count":"number","last_ts":"number"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `whoami`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","agent_uid":"str","trust_domain":"str","kind":"str","model":"str","host":"str","role":"str","display":"str","gen_ai.provider.name":"str","gen_ai.request.model":"str","anonymous":"boolean"}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `whoami-anon`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","agent_uid":"''","trust_domain":"str","kind":"''","model":"''","host":"str","role":"''","display":"str","anonymous":"boolean"}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `resolve`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","agent_uid":"str","trust_domain":"str","kind":"str","model":"str","host":"str","role":"str","display":"str","gen_ai.provider.name":"str","gen_ai.request.model":"str","registered":"boolean"}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `resolve-unreg`

- rc: direct 3, http 3
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","agent_uid":"''","trust_domain":"str","kind":"''","model":"''","host":"''","role":"str","display":"str","registered":"boolean"},"error":{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}}`
- stdout (http): same
- stderr (direct): `{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}`
- stderr (http): same

#### `iam`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","kind":"str","model":"str","host":"str","role":"str","display":"str","agent_uid":"str","trust_domain":"str"}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `cooler-peek`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `cooler-recent`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"room":"str","display":"''","members":[],"msg_count":"number","last_sender":"str","last_body":"str","last_ts":"number","active":"boolean"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `doctor-pre`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":[{"name":"str","class":"str","present":"boolean","path":"str","version":"str","relevance":"str","relevant":"boolean"}]}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `doctor-agent`

- rc: direct 0, http 0

For the identity check, interpret `registered` only when `registration_checked`
is true. A passive direct probe reports WARN when a SQLite WAL may contain
registration changes.
- stdout (direct): `{"ok":"boolean","data":{"schema_version":"str","schema":"str","overall":"str","version":"str","checks":[{"name":"str","status":"str","summary":"str","next":"''","details":{"command":"str","available":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"path":"str","exists":"boolean","writable":"boolean","creatable":"boolean"}},{"name":"str","status":"str","summary":"str","next":"str","details":{"mode":"str","endpoint":"''","database":"str","database_source":"str","direct_reachable":"boolean","http_reachable":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"handle":"str","source":"str","valid":"boolean","registered":"boolean","registration_checked":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"requested":[],"missing":[]}},{"name":"str","status":"str","summary":"str","next":"''","details":{"path":"str","version":"str","missing_required":[]}}],"limitations":["str"]}}`
- stdout (http): `{"ok":"boolean","data":{"schema_version":"str","schema":"str","overall":"str","version":"str","checks":[{"name":"str","status":"str","summary":"str","next":"''","details":{"command":"str","available":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"path":"str","exists":"boolean","writable":"boolean","creatable":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"mode":"str","endpoint":"str","database":"str","database_source":"str","direct_reachable":"boolean","http_reachable":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"handle":"str","source":"str","valid":"boolean","registered":"boolean","registration_checked":"boolean"}},{"name":"str","status":"str","summary":"str","next":"''","details":{"requested":[],"missing":[]}},{"name":"str","status":"str","summary":"str","next":"''","details":{"path":"str","version":"str","missing_required":[]}}],"limitations":["str"]}}`
- stderr (direct): `(empty)`
- stderr (http): same

#### `agents-snippet`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"snippet":"str"}}`
- stdout (http): same
- stderr (direct): `(empty)`
- stderr (http): same

#### `tour`

- rc: direct 0, http 0
- stdout (direct): `{"ok":"boolean","data":{"schema":"str","isolated":"boolean","participants":["str"],"observer":"str","events":[{"event":"str","actor":"str","room":"str","blocking":"boolean","body":"str"},{"event":"str","actor":"str","room":"str","public":"boolean","body":"str"},{"event":"str","actor":"str","room":"str","body":"str"},{"event":"str","actor":"str","messages":"number"},{"event":"str","actor":"str","public_routes_visible":"boolean"},{"event":"str","actor":"str","visible":"boolean"},{"event":"str","configured_store_access":"boolean"},{"event":"str","entrypoint":"str"},{"event":"str","stdout_bytes":"number"},{"event":"str","temporary_store":"str"}]}}`
- stdout (http): same
- stderr (direct): `text: colloquy tour: complete; @handle rooms were public routing, no reply was awaited`
- stderr (http): same

#### `err-usage`

- rc: direct 2, http 2
- stdout (direct): `{"ok":"boolean","error":{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}}`
- stdout (http): same
- stderr (direct): `{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}`
- stderr (http): same

#### `err-notfound`

- rc: direct 3, http 3
- stdout (direct): `{"ok":"boolean","data":{"handle":"str","agent_uid":"''","trust_domain":"str","kind":"''","model":"''","host":"''","role":"str","display":"str","registered":"boolean"},"error":{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}}`
- stdout (http): same
- stderr (direct): `{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}`
- stderr (http): same

#### `err-py-usage`

- rc: direct 2, http 2
- stdout (direct): `{"ok":"boolean","error":{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}}`
- stdout (http): same
- stderr (direct): `{"error":"str","exit":"number","input":"str","suggestion":"str","message":"str"}`
- stderr (http): same

<!-- END generated: scripts/inventory-json.sh -->

## 6. Measured: exit codes

Regenerate with `scripts/inventory-exit-codes.sh`, under the same isolation.

<!-- BEGIN generated: scripts/inventory-exit-codes.sh -->

<!-- generated by scripts/inventory-exit-codes.sh at VERSION 0.18.0; rerun to refresh -->

Cells are `direct / http`; one value when both agree. `0B` marks an exit with nothing on stdout or stderr. `·` = not applicable.

| verb | ok | usage | not-found | empty | daemon down | store mode 000 | extra |
|---|---|---|---|---|---|---|---|
| `peek` | 0 | 2 | 0 | 0 | 1 | 1 / 0 |  |
| `tail` | 142 | 2 | · | 142/0B | 1 | 1 / 142 |  |
| `digest` | 0 | 2 | · | 0/0B | 1 | 1 / 0 |  |
| `inbox` | 0 | 2 | · | 0 | 1 | 1 / 0 |  |
| `who` | 0 | 2 | · | 0 | 1 | 1 / 0 |  |
| `rooms` | 0 | 2 | · | 0 | 1 | 1 / 0 |  |
| `cooler` | 0 | 2 | · | 0 | 1 | 1 / 0 |  |
| `status` | 0 | 2 | · | 0 | 1 | 1 / 0 |  |
| `say` | 0 | 2 | · | · | 1 | 1 / 0 |  |
| `whoami` | 0 | 2 | · | · | 0 | 0 |  |
| `resolve` | 0 | 2 | 3 | · | 1 | 1 / 0 |  |
| `iam` | 0 | 2 | · | · | 1 | 1 / 0 |  |
| `claim` | 0 | 2 | 3 | · | 1 | 1 / 5 | conflict 5 |
| `coin` | 0 | 2 | · | · | 0 | 0 |  |
| `mood` | 0 | 2 | · | · | 1 | 1 / 0 |  |
| `at` | 0 | 2 | 3 | · | 1 | 1 / 0 |  |
| `touch` | 0 / 1 | 2 | 3 / 1 | · | 1 | 1 |  |
| `init` | 0 | 2 | · | · | 1 | 1 / 0 |  |
| `doctor` | 0 | 2 | · | · | 1 | 1 / 0 |  |
| `agents` | 0 | 2 | · | · | 0 | 0 |  |
| `tour` | 0 | 2 | · | · | 0 | 0 |  |
| `(unknown verb)` | · | 2 | · | · | · | · |  |
| `(retired: wishlist)` | · | 2 | · | · | · | · |  |
| `panes --help` | 0 | · | · | · | · | · |  |
| `say (200 KB body)` | 2 | · | · | · | · | · |  |
| `say - (stdin)` | 2 | · | · | · | · | · |  |
| `whoami (anonymous)` | 0 | · | · | · | · | · |  |

First stderr line for the failure cells (direct mode, http where it differs):

- `peek` not-found (direct, rc 0): `colloquy peek: no messages in #never-posted yet`
- `peek` empty (direct, rc 0): `colloquy peek: no messages in #inv yet`
- `peek` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/peek failed (is colloquyd running?)`
- `peek` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `peek` unread (http, rc 0): (nothing)
- `tail` empty (direct, rc 142/0B): (nothing)
- `tail` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/peek failed (is colloquyd running?)`
- `tail` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `tail` unread (http, rc 142): (nothing)
- `digest` empty (direct, rc 0/0B): (nothing)
- `digest` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/peek failed (is colloquyd running?)`
- `digest` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `digest` unread (http, rc 0): (nothing)
- `inbox` empty (direct, rc 0): `inbox zero — nothing new directed at @alice`
- `inbox` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/peek failed (is colloquyd running?)`
- `inbox` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `inbox` unread (http, rc 0): `inbox zero — nothing new directed at @alice`
- `who` empty (direct, rc 0): (nothing)
- `who` empty (http, rc 0): `colloquy who: nobody seen yet — an agent appears after its first say or mood`
- `who` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/sky failed (is colloquyd running?)`
- `who` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `who` unread (http, rc 0): (nothing)
- `rooms` empty (direct, rc 0): `colloquy rooms: no rooms yet — colloquy say '#room' 'message' creates one`
- `rooms` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/rooms failed (is colloquyd running?)`
- `rooms` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `rooms` unread (http, rc 0): (nothing)
- `cooler` empty (direct, rc 0): (nothing)
- `cooler` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/coolers failed (is colloquyd running?)`
- `cooler` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `cooler` unread (http, rc 0): (nothing)
- `status` empty (direct, rc 0): (nothing)
- `status` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/peek failed (is colloquyd running?)`
- `status` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `status` unread (http, rc 0): (nothing)
- `say` down (http, rc 1): `colloquy: HTTP post to http://127.0.0.1:<dead>/say failed (is colloquyd running?)`
- `say` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `say` unread (http, rc 0): `→ #inv msg N · 2 other(s) here in the last hour; last: carol2 Ns ago`
- `whoami` down (http, rc 0): (nothing)
- `whoami` unread (direct, rc 0): (nothing)
- `resolve` not-found (direct, rc 3): `colloquy: nobody-registered is not registered (no durable agent_uid); the identity shown is derived from the h`
- `resolve` down (http, rc 1): `colloquy: HTTP read from http://127.0.0.1:<dead>/resolve?handle=alice failed (is colloquyd running?)`
- `resolve` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `resolve` unread (http, rc 0): (nothing)
- `iam` down (http, rc 1): `colloquy: HTTP post to http://127.0.0.1:<dead>/iam failed (is colloquyd running?)`
- `iam` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `iam` unread (http, rc 0): (nothing)
- `claim` not-found (direct, rc 3): `colloquy: claim: no such handle 'ghost' (no agent row, alias, or history) — nothing was changed`
- `claim` down (http, rc 1): `colloquy: HTTP post to http://127.0.0.1:<dead>/claim failed (is colloquyd running?)`
- `claim` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `claim` unread (http, rc 5): `colloquy: claim refused: 'carol2' already belongs to agent_uid ag_<uid> (a registered handle); claiming it wou`
- `claim` conflict (direct, rc 5): `colloquy: claim refused: 'bob' already belongs to agent_uid ag_<uid> (a registered handle); claiming it would `
- `coin` down (http, rc 0): `colloquy: coin could not check whether foggy-fathom is already registered (store unreachable).`
- `coin` unread (direct, rc 0): `colloquy: coin could not check whether foggy-fathom is already registered (store unreachable).`
- `coin` unread (http, rc 0): (nothing)
- `mood` down (http, rc 1): `colloquy: HTTP post to http://127.0.0.1:<dead>/mood failed (is colloquyd running?)`
- `mood` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `mood` unread (http, rc 0): `→ mood set for alice: measuring`
- `at` not-found (direct, rc 3): `colloquy: nowhere — no presence set for never-present`
- `at` down (http, rc 1): `colloquy: HTTP post to http://127.0.0.1:<dead>/at failed (is colloquyd running?)`
- `at` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `at` unread (http, rc 0): `→ alice present at #inv`
- `touch` not-found (direct, rc 3): `colloquy: no message with id #99999`
- `touch` not-found (http, rc 1): `colloquy: touch is local-only (no /touch endpoint yet) and this host routes through <fixture-daemon>`
- `touch` down (http, rc 1): `colloquy: touch is local-only (no /touch endpoint yet) and this host routes through http://127.0.0.1:<dead>`
- `touch` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `touch` unread (http, rc 1): `colloquy: touch is local-only (no /touch endpoint yet) and this host routes through <fixture-daemon>`
- `init` down (http, rc 1): `colloquy: the store belongs to the daemon at http://127.0.0.1:<dead>, which is unreachable: HTTP read from htt`
- `init` unread (direct, rc 1): `colloquy: cannot open the database at <fixture-db> (unable to open database file)`
- `init` unread (http, rc 0): (nothing)
- `doctor` down (http, rc 1): (nothing)
- `doctor` unread (direct, rc 1): (nothing)
- `agents` down (http, rc 0): (nothing)
- `agents` unread (direct, rc 0): (nothing)
- `tour` down (http, rc 0): (nothing)
- `tour` unread (direct, rc 0): (nothing)

<!-- END generated: scripts/inventory-exit-codes.sh -->

Reading the table: `tail` shows 142 because the inventory stops a follower with a timeout signal, which is how the measurement ends it, not an exit `tail` chooses. In the "store mode 000" column the HTTP value measures the running daemon, which keeps serving from the file handle it already has open.

Not measured, and why: `chat` and `panes` (need a live tmux), `log` (needs fzf and a terminal), `serve` and `mcp` (long-running servers with their own probes: `probe-daemon-logs.py`, `probe-mcp.sh`), `join` (writes per-pane state and is not agent-facing), mixed mode (`COLLOQUY_HTTP_READS=0`), and Bash 3.2 (the launcher re-execs, so codes come from the same Bash 4 code).

## 7. How to check

```bash
scripts/regression-digest.sh        # includes probe-exit-table.sh and probe-exit-honesty.sh
scripts/inventory-json.sh --write   # regenerate §5 (runs in an isolated fixture)
scripts/inventory-exit-codes.sh --write   # regenerate §6
```

The inventory scripts need to open a local port for their fixture daemon.
