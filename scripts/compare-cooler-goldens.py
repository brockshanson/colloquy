#!/usr/bin/env python3
"""Compare a cooler CLI transcript against the pre-dissolution capture.

Acceptance criterion 1 of the dissolution is byte-identical goldens for every
cooler sub-verb on all three transports, captured before the rewrite. That
holds for every record but one, and this script is where the one exception
is named, bounded, and itself asserted.

THE EXCEPTION. The governor is scoped with a voice guard: the brakes
evaluate only when the trailing window holds <= 3 distinct voices, and above
that the verdict is unconditionally `engage`. A `#cooler/` room with four
distinct voices in the last 30 minutes is reachable, and the probe's
`#cooler/crowded` fixture reaches it. So `cooler --check '#cooler/crowded'`
legitimately moves from stand-down (20) to engage (0) on all three
transports.

Rather than edit the golden — which would destroy the evidence the
criterion is graded on — the frozen artifact is left exactly as captured and
the exception lives here, where it must:

  * be exactly three records (one per transport) and no more;
  * have been a stand-down BEFORE, or the exception is meaningless;
  * be the ratified engage AFTER, not merely "different".

A SECOND, byte-bounded allowance: the shared `exit codes:` legend in
`cooler --help` was reworded from a per-verb promise to the shared
vocabulary. The `help` record may differ from the capture by exactly that
one line substitution and nothing else: the substitution is applied to the
BEFORE bytes and the result must then match AFTER exactly, and the old
legend must occur exactly once in BEFORE, so the allowance can neither go
vacuous nor absorb a second change. Such a record still counts as frozen.

A THIRD EXCEPTION. The say ack names the message id as "msg N" instead of
"#N" (the room already owns the '#'; cold agents misread "#scratch #1").
`say-under-cap` carries that ack on stderr, so it moves on all three
transports. Same discipline: the capture stays frozen, and the produced
record must equal the captured one with ONLY that rewrite applied to the ack
line, so a second change in the same record still fails here by name.

A FOURTH allowance, also byte-bounded: the usage table at the top of
`cooler --help` was reflowed to fit 80 columns. Like the legend, it is
applied to the BEFORE bytes of the `help` record only, the old table must
occur there exactly once, and the result must then match AFTER exactly, so
a second change to the help text still fails by name.

A FIFTH EXCEPTION. `cooler --join` with no target was a die (exit 1); a
missing argument is a usage error, so it now exits 2. The `join-missing-arg`
record may differ from the capture in its exit code alone, from exactly 1 to
exactly 2, with stdout and stderr byte-identical, on all three transports.

A SIXTH EXCEPTION (docs/cli-contract.md §2.1). Every --json answer is
wrapped in the envelope {"ok":true,"data":<value>}. The `peek-json` and
`recent-json` records may differ from the capture by exactly that wrap of
stdout: AFTER's stdout must equal the captured value placed inside the
envelope, byte for byte, with the exit code and stderr unchanged, on all
three transports.

Prints "frozen=<n> guard=<n> ack=<n> usage=<n> envelope=<n>" on success;
exits 1 with the offending records on stderr otherwise.
"""
import re
import sys

REC = re.compile(r"\[(\w+)/([a-z0-9-]+)\]\nrc=(-?\d+)\n"
                 r"stdout\.hex=(\S+)\nstderr\.hex=(\S+)")
GUARD = "check-crowded"
ACK = "say-under-cap"
USAGE = "join-missing-arg"
ENVELOPE = ("peek-json", "recent-json")


def enveloped(stdout_hex):
    """The envelope transform: <value>\n becomes {"ok":true,"data":<value>}\n."""
    if stdout_hex == "-":
        return None
    text = bytes.fromhex(stdout_hex).decode("utf-8")
    if not text.endswith("\n") or text.count("\n") != 1:
        return None
    return ('{"ok":true,"data":%s}\n' % text[:-1]).encode("utf-8").hex()
ACK_ID = re.compile(r"^(\u2192 \S+) #(\d+) ", re.M)


def ack_rewrite(stderr_hex):
    """The ack-id transform: '→ <room> #N ' becomes '→ <room> msg N '."""
    if stderr_hex == "-":
        return stderr_hex
    text = bytes.fromhex(stderr_hex).decode("utf-8")
    new, n = ACK_ID.subn(r"\1 msg \2 ", text)
    if n != 1:
        return None
    return new.encode("utf-8").hex()
TRANSPORTS = ("direct", "http", "mixed")
ENGAGE = ("0",
          "656e6761676520e28094206c6f6f6b73206865616c7468792e207265706c79"
          "20696620796f7527766520676f7420736f6d657468696e672e0a",
          "-")


LEGEND_RECORD = "help"
LEGEND_OLD = ("exit codes: 0 ok · 1 fail · 2 usage · "
              "3 not-found · 5 conflict\n").encode("utf-8").hex()
LEGEND_NEW = ("exit codes (shared vocabulary; each verb uses a subset): "
              "0 ok · 1 fail · 2 usage · 3 not-found "
              "· 5 conflict\n").encode("utf-8").hex()


def legend_reworded(before_rec):
    """BEFORE with the legend substitution applied, or None when the
    old legend is not there exactly once (the allowance must not go
    vacuous). Hex is byte-aligned only at even offsets, hence the filter."""
    rc, out, err = before_rec
    hits = [i for i in range(0, len(out), 2) if out.startswith(LEGEND_OLD, i)]
    if len(hits) != 1:
        return None
    i = hits[0]
    return (rc, out[:i] + LEGEND_NEW + out[i + len(LEGEND_OLD):], err)


# The cooler --help usage table, before and after its 80-column
# reflow. Exact text; nothing else in the record may move.
REFLOW_OLD = (
    '  colloquy cooler                          start a cooler (prompts for an opening line)\n'
    '  colloquy cooler "<line>"                 start with an opening line\n'
    "  colloquy cooler --join <handle|topic>    walk over to someone's cooler\n"
    '  colloquy cooler --peek [target]          list active coolers, or peek a specific one\n'
    '  colloquy cooler --peek --briefing        compact form for the briefing hook\n'
    '  colloquy cooler --peek --json            discovery as JSON (room, display, members,\n'
    '                                           silent, last_sender, last_body, last_ts)\n'
    '  colloquy cooler --recent [hours]         surface cold coolers from last N hours (default 6h)\n'
    '  colloquy cooler --check [room]           should I keep engaging? verdict + exit code 0/10/20\n'
    '  colloquy cooler --listen [room]          live nudge stream (for a Monitor); each peer msg = one line\n'
    '  colloquy cooler --rename "<new topic>"   rename the displayed topic\n'
    '  colloquy cooler --leave                  walk away explicitly\n'
).encode("utf-8").hex()
REFLOW_NEW = (
    '  colloquy cooler                        start one (prompts for an opening line)\n'
    '  colloquy cooler "<line>"               start with an opening line\n'
    "  colloquy cooler --join <handle|topic>  walk over to someone's cooler\n"
    '  colloquy cooler --peek [target]        list active coolers, or peek at one\n'
    '  colloquy cooler --peek --briefing      compact form for the briefing hook\n'
    '  colloquy cooler --peek --json          discovery as JSON (room, display,\n'
    '                                         members, silent, last_sender,\n'
    '                                         last_body, last_ts)\n'
    '  colloquy cooler --recent [hours]       cold coolers from the last N hours\n'
    '                                         (default 6)\n'
    '  colloquy cooler --check [room]         keep engaging? a verdict, exit 0/10/20\n'
    '  colloquy cooler --listen [room]        live nudges for a Monitor; each peer\n'
    '                                         message arrives as one line\n'
    '  colloquy cooler --rename "<new topic>" rename the displayed topic\n'
    '  colloquy cooler --leave                walk away explicitly\n'
).encode("utf-8").hex()


def help_reflowed(rec):
    """rec with the reflow applied to stdout, or None when the old
    table is not there exactly once."""
    if rec is None:
        return None
    rc, out, err = rec
    hits = [i for i in range(0, len(out), 2) if out.startswith(REFLOW_OLD, i)]
    if len(hits) != 1:
        return None
    i = hits[0]
    return (rc, out[:i] + REFLOW_NEW + out[i + len(REFLOW_OLD):], err)


def load(path):
    text = open(path, encoding="utf-8").read()
    return {(t, l): (rc, o, e) for t, l, rc, o, e in REC.findall(text)}


def main(argv):
    if len(argv) != 3:
        sys.stderr.write("usage: compare-cooler-goldens.py "
                         "<expected> <produced>\n")
        return 2
    before, after = load(argv[1]), load(argv[2])
    problems = []
    if not before:
        problems.append("expected artifact parsed to zero records")
    if set(before) != set(after):
        missing = sorted(set(before) - set(after))
        extra = sorted(set(after) - set(before))
        problems.append("record sets differ (missing=%s extra=%s)"
                        % (missing, extra))

    frozen = 0
    for key in sorted(set(before) & set(after)):
        if key[1] in (GUARD, ACK, USAGE) + ENVELOPE:
            continue
        want = before[key]
        if key[1] == LEGEND_RECORD:
            want = legend_reworded(before[key])
            if want is None:
                problems.append("%s/%s: the legend allowance no longer "
                                "matches the capture exactly once" % key)
                continue
            want = help_reflowed(want)
            if want is None:
                problems.append("%s/%s: the help reflow allowance no "
                                "longer matches the capture exactly once"
                                % key)
                continue
        if want != after[key]:
            problems.append("%s/%s drifted from the frozen capture" % key)
        else:
            frozen += 1

    guard = 0
    for transport in TRANSPORTS:
        key = (transport, GUARD)
        if key not in before or key not in after:
            problems.append("%s/%s missing — the >3-voice guard case is not "
                            "being exercised at all" % key)
            continue
        guard += 1
        if before[key][0] != "20":
            problems.append(
                "%s/%s: the pre-dissolution capture is no longer the "
                "stand-down this exception exists to explain (rc=%s)"
                % (transport, GUARD, before[key][0]))
        if after[key] != ENGAGE:
            problems.append(
                "%s/%s: the voice guard did not produce the ratified "
                "unconditional engage (rc=%s)"
                % (transport, GUARD, after[key][0]))

    ack = 0
    for transport in TRANSPORTS:
        key = (transport, ACK)
        if key not in before or key not in after:
            problems.append("%s/%s missing — the say ack is not being "
                            "exercised at all" % key)
            continue
        ack += 1
        rc, out, err = before[key]
        want = (rc, out, ack_rewrite(err))
        if want[2] is None:
            problems.append("%s/%s: the frozen capture holds no '#N' ack "
                            "for this exception to explain" % key)
        elif after[key] != want:
            problems.append("%s/%s: differs from the capture by more than "
                            "the ack id format" % key)

    usage = 0
    for transport in TRANSPORTS:
        key = (transport, USAGE)
        if key not in before or key not in after:
            problems.append("%s/%s missing — the --join usage case is not "
                            "being exercised at all" % key)
            continue
        usage += 1
        rc, out, err = before[key]
        if rc != "1":
            problems.append("%s/%s: the frozen capture is no longer the exit-1 "
                            "die this exception exists to explain (rc=%s)"
                            % (transport, USAGE, rc))
        elif after[key] != ("2", out, err):
            problems.append("%s/%s: differs from the capture by more than "
                            "exit 1 -> 2" % key)

    envelope = 0
    for transport in TRANSPORTS:
        for label in ENVELOPE:
            key = (transport, label)
            if key not in before or key not in after:
                problems.append("%s/%s missing — the --json envelope case is "
                                "not being exercised at all" % key)
                continue
            envelope += 1
            rc, out, err = before[key]
            want = enveloped(out)
            if want is None:
                problems.append("%s/%s: the frozen capture holds no one-line "
                                "JSON value for the envelope to wrap" % key)
            elif after[key] != (rc, want, err):
                problems.append("%s/%s: differs from the capture by more than "
                                "the --json envelope" % key)

    if problems:
        for p in problems:
            sys.stderr.write(p + "\n")
        return 1
    print("frozen=%d guard=%d ack=%d usage=%d envelope=%d"
          % (frozen, guard, ack, usage, envelope))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
