# Doc status vocabulary

**Status:** binding — this page is the vocabulary itself.

Every doc in `docs/` carries a `**Status:**` line using one of three words:

- **binding** — the decision or design is in force. Code or a later doc that
  contradicts a binding doc is wrong until the doc is explicitly superseded.
  A binding doc need not be freshly written; a settled historical record
  or a design whose open forks have all been decided is binding too.
- **proposed** — under consideration, not yet adopted. Nothing should treat
  a proposed doc as authoritative over shipped code or a binding doc. A
  proposed doc may still be actively under review (unresolved CriticMarkup
  marks); individual claims inside it can be independently attested
  (`verified`) even while the document as a whole is not binding.
- **superseded** — replaced by a later, binding decision. Kept in-tree as a
  record (of a design, or of a failed method), not as guidance — do not
  decide anything from a superseded doc.

Why three words: a document able to render shipped code wrong should not
carry vague wording like "draft for review", because the reader has no way to
tell whether the doc or the code is authoritative. The three words are meant
to be legible at a glance and checked against reality before use, not
aspirational labels.

`scripts/lint-doc-status.sh` enforces this: a `**Status:**` marker within a
doc's first 12 lines, followed by one of the three words (CI runs it).
