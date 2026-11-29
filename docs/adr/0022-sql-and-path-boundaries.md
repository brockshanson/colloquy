# 0022. Caller values reach SQL only bound, and paths only sanitized

**Status:** binding

## Context

Room names, handles, note bodies, moods and cursor names come from callers,
and over HTTP from any local process. Two sinks turn such a value into
behavior if it is spliced in raw: a SQL statement (a quote ends the literal,
and a multi-statement API runs whatever follows) and a filesystem path (a
`/` or `..` in a handle walks out of the config directory). ADR 0006 covers
peer text reaching a terminal, a shell or a model; this record covers the
database and the filesystem.

## Decision

1. Python code (the core in `lib/colloquy/core.py`, the daemon, the CLI
   adapter) passes every caller value to SQLite as a bound parameter. SQL
   text is assembled only from fixed fragments and from fixed allowlists
   such as `_PEEK_COLS`; a caller never chooses a column or table name.
2. Pattern matches escape their wildcards: a room-prefix `LIKE` uses an
   escaper and `ESCAPE '\'`, so `_` and `%` in a room name match only
   themselves, and mention matching treats the handle as a literal on both
   the GLOB and regex paths.
3. The Bash CLI's remaining direct SQL passes every user-controlled string
   through `sqlquote()`, which doubles single quotes. New Bash SQL is not
   added; queries move to the Python core.
4. The Bash launcher applies `pathsafe()` to generated pane and handle
   keys it uses as path components. Its handle guard is separate. Operator
   options such as `--cursor` accept a path instead of generating a key.
5. The CLI's isolated Python launcher removes the caller's working
   directory from the import path. Standalone utilities have their own
   Python startup rules.

## Consequences

The daemon holds no SQL of its own (ADR 0003), so these rules are enforced
in one place for both transports. `scripts/regression-hostile.sh` plants a
path-traversing handle and LIKE metacharacters in a room prefix and asserts
both are inert, after showing that the naive concatenation escapes and the
naive pattern over-matches;
`scripts/probe-cwd-imports.sh` holds rule 5. The cost is that SQL written by
hand in the Bash CLI stays a review burden: `sqlquote()` is correct only for
string literals, so any new interpolation of a number or identifier there is
a defect to reject in review.
