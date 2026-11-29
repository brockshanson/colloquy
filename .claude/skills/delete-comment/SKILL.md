---
name: delete-comment
description: Audit Colloquy's source comments, preserve their decisions and lower the per-file comment ratchet. Use for comment cleanup or when lint-comments rejects an addition.
---

# Delete comments in Colloquy

Run `make lint-comments` and record the starting count. Run
`python3 scripts/lint-comments.py --inventory` for file, line, kind and text.
The inventory uses tracked public-export files and both export exclude lists.
It skips heredoc payloads and strings. Inspect the surrounding source if the
scanner misses a comment or the context makes a match ambiguous.

## Classify before deleting

- **Tautology.** Delete prose that repeats the nearby code or test assertion.
- **Stale.** Verify the old claim against the current code. Delete obsolete
  prose and private tracker references. Recover any still-current rationale.
- **Excuse.** Delete the justification for a concrete implementation defect.
  Check for an existing Beads issue. If needed, file one with the location,
  failure, intended outcome and a probe that can distinguish them. Keep
  tracker IDs out of shipped files. If the tracker is unavailable, record
  the follow-up in the handoff.
- **Decision record.** Check `docs/adr/README.md` first. Extend or correct the
  existing ADR when it governs the same decision. Preserve the reason and
  the probe or code that holds it. Use `docs/adr/template.md` only for a
  distinct decision. Keep a short local constraint when an editor would
  otherwise have no way to avoid breaking that expression or ordering.

Read functional rows before editing nearby. Shebangs, lint/type directives,
license notices, generated-config markers and comments printed as
`--help` have consumers. Search for the consumer of an unfamiliar marker.
Heredoc bodies, docstrings and config string literals can be output, data,
or code in a different language. Leave their bytes intact unless you can
verify exactly which text their consumer treats as a comment.

## Verify the same behavior and lower the cap

Compare the executable code before and after. For Python, compare ASTs
with type comments enabled. For shell, check syntax and inspect the diff
for heredocs, continuations and multiline quotes. For any header that
prints as help, compare actual `--help` output byte-for-byte. Run the
relevant isolated gates from `CONTRIBUTING.md` and the export lint when
changing shipped files. Keep a failed baseline receipt even if a
rerun passes.

Run `make lint-comments-update` and then `make lint-comments`. The update
only lowers per-file counts. A new counted comment needs an equivalent
reduction in the same file. Include the baseline change with the deletion
and report physical lines removed separately from the scanner's count.
