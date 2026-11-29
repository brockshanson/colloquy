# 0007. One exit-code vocabulary and one error shape, enforced byte-for-byte across Bash and Python

**Status:** binding

## Context

Colloquy has two implementations of the same CLI surface: `bin/colloquy`
(Bash) calls into `lib/colloquy/cli.py` (Python) for the heavier verbs, and
a client may talk to `colloquy-hook-render`, the MCP adapter, or the daemon
directly instead of through `bin/colloquy` at all. Any of these can fail,
and a script or agent parsing the result needs the failure to mean the same
thing regardless of which path produced it. Left alone, each layer tends to
invent its own convention: a usage mistake that looks like a runtime
failure, a traceback where a caller expected a one-line reason, a quiet
verb whose "nothing happened" output is indistinguishable from "it crashed
silently."

The risk is not theoretical. The CLI's `--json` output itself changed shape
across a version boundary (a bare value in v0.16, an `{"ok":...}` envelope
from v0.17 on), and every machine reader that lived through that transition
had to keep working against both.

## Decision

1. The ordinary CLI codes are `0` success, `1` failure,
   `2` usage, `3` not found, and `5` conflict. Cooler commands that
   document wait or listen outcomes can also return `10` and `20`.
   Use `colloquy help` and the verb's help for the applicable codes.
2. The ordinary CLI error emitters `cq_err` and `_cq_err_emit`
   provide a reason and next command for the cases covered by
   `scripts/probe-exit-honesty.sh` and `scripts/probe-error-messages.sh`.
   Some machine-readable commands carry their diagnostics on stdout.
3. A structured JSON failure uses `ok: false` and an `error` object.
   Commands can also carry `data`, such as a readiness report or digest
   rows read before cursor stamping failed. A request sent before the
   reply timed out can report `outcome-unknown`, since the write may
   already have landed.
4. Routine and quiet output keep stdout empty (0 bytes) so scripts can pipe
   it safely; any note, reason, or status marker goes to stderr
   unconditionally. The quiet/no-news state is byte-empty, never merely
   short text, so a caller can test for it with a byte count rather than
   parsing content.
5. The MCP reader recognizes an envelope by a boolean `ok` plus at
   least one of `data` or `error`. A bare daemon ack also has `ok`.
   Older CLI response shapes are handled separately.

## Consequences

This makes it possible to write one error-handling branch in a script or
hook against `colloquy`, `colloquyd`, and anything that calls `core.py`
directly, instead of one per entry point. It costs discipline: every new
error path has to pick a code from the fixed five rather than inventing a
sixth, and every `--json` path has to thread `json_mode` through far enough
that a failure it didn't anticipate still gets the envelope rather than
plain text.

`scripts/probe-exit-honesty.sh` holds the vocabulary, the one-reason
invariant, and the Bash/Python byte-identity; `scripts/probe-error-messages.sh`
holds the house error form end to end, including for a client that talks to
the daemon directly rather than through the CLI; `scripts/regression-hostile.sh`
covers the failure modes that leak outside the vocabulary entirely (a raw
`curl` exit code, exit `127` from a missing dependency, a Python
`UnicodeEncodeError` from undecodable argv). Changing the vocabulary, the
envelope's key order, or which errors count as transport-down means
updating all three together, plus `docs/cli-contract.md`, which is the
document these probes are checked against.
