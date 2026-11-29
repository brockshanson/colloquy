#!/usr/bin/env python3
"""Claim atomicity proofs.

core.claim renames an identity across three tables. This probe proves the
rename is all-or-nothing two ways, and proves the proofs themselves are live:

  1. INJECTED FAILURE at EVERY statement boundary. core.claim takes an
     optional plain checkpoint callback; raising from it at each named
     boundary must leave the database byte-identical to the pre-claim state.
  2. SIGKILL. A subprocess blocks in the checkpoint at the most
     partial-looking boundary (agent row renamed, alias tombstone not yet
     written), signals this process, and is SIGKILLed with the transaction
     open. On reopen the database must read as ALL-OLD or ALL-NEW, never
     half-renamed.
  3. KNOWN-BAD. The SAME statements, run WITHOUT a transaction, must fail
     both assertions — otherwise the assertions are decoration. This is the
     shape both transports had before their BEGIN IMMEDIATE migrations
     (both phases).

Plus the behavioral cases the transaction has to preserve: the claim
phantom source (a total no-op), the destination-handle merge (uid-less legacy
target), the conflict refusal (registered and alias holders,
each with its known-bad twin), and own-lineage reclaim.

Usage: scripts/probe-claim-atomicity.py             # prints key=value results
       scripts/probe-claim-atomicity.py --child ... # internal (SIGKILL case)
Owns its own tempdir and databases; never touches the live database.
"""
import os
import signal
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(
    0, os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "lib")
)
from colloquy import core, db  # noqa: E402

BOUNDARIES = ("opened", "counted", "absorbed", "deleted", "renamed", "aliased")
SRC_UID = "ag_000000000001"
DST_UID = "ag_000000000002"


class Boom(Exception):
    pass


def build(path, dst_uid=None):
    """A source agent with facets, history, and a live destination handle
    holding NEWER presence — the merge case, which is also the case with the
    most rows to leave half-written.

    The destination row is UID-LESS (a legacy presence row predating immutable identity) unless
    `dst_uid` is given: a destination held by a
    different uid is a conflict, refused before any write, so the merge path
    this probe stresses is only reachable for a target with no durable
    identity. `dst_uid=DST_UID` builds the conflict case."""
    conn = db.connect(path)
    db.ensure_db(conn)
    conn.execute(
        "INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, "
        "trust_domain, kind, model) VALUES "
        "('src', NULL, 100, 1, ?, 'homelab', 'agent', 'opus')",
        (SRC_UID,),
    )
    conn.execute(
        "INSERT INTO agents (handle, mood, last_seen, joined_at, agent_uid, "
        "trust_domain) VALUES ('dst', 'chipper', 900, 2, ?, 'homelab')",
        (dst_uid,),
    )
    conn.execute(
        "INSERT INTO messages (ts, room, sender, body, agent_uid) VALUES "
        "(10, '#p', 'src', 'one', ?), (11, '#p', 'src', 'two', ?), "
        "(12, '#p', 'dst', 'target line', ?)",
        (SRC_UID, SRC_UID, DST_UID),
    )
    return conn


def snapshot(conn):
    rows = []
    for r in conn.execute(
        "SELECT handle, IFNULL(mood,'-'), last_seen, IFNULL(agent_uid,'-'), "
        "IFNULL(kind,'-'), IFNULL(model,'-') FROM agents ORDER BY handle"
    ):
        rows.append("agent %s" % (r,))
    for r in conn.execute(
        "SELECT id, sender, IFNULL(agent_uid,'-') FROM messages ORDER BY id"
    ):
        rows.append("msg %s" % (r,))
    for r in conn.execute(
        "SELECT old_handle, IFNULL(agent_uid,'-') FROM aliases ORDER BY old_handle"
    ):
        rows.append("alias %s" % (r,))
    return "\n".join(rows)


def claim_untransacted(conn, *, old, new, ts, checkpoint=None):
    """The KNOWN-BAD twin: core.claim's statements with no db.tx() around
    them. The connection is autocommit (isolation_level=None), so each
    statement lands on its own. Never called by anything but this probe."""
    def cp(name):
        if checkpoint is not None:
            checkpoint(name)

    cp("opened")
    source_existed = conn.execute(
        "SELECT 1 FROM agents WHERE handle = ?", (old,)
    ).fetchone() is not None
    renamed = conn.execute(
        "SELECT COUNT(*) FROM %s WHERE %s = ?" % (core.MSG_FROM, core.MSG_SENDER),
        (old,),
    ).fetchone()[0]
    source_existed = source_existed or renamed > 0
    cp("counted")
    conn.execute(
        "UPDATE agents SET "
        "  last_seen = MAX(last_seen, IFNULL((SELECT last_seen FROM agents WHERE handle = ?), 0)), "
        "  mood = COALESCE(mood, (SELECT mood FROM agents WHERE handle = ?)) "
        "WHERE handle = ?",
        (new, new, old),
    )
    cp("absorbed")
    conn.execute(
        "DELETE FROM agents WHERE handle = ? "
        "AND EXISTS (SELECT 1 FROM agents WHERE handle = ?)",
        (new, old),
    )
    cp("deleted")
    conn.execute("UPDATE agents SET handle = ? WHERE handle = ?", (new, old))
    cp("renamed")
    if source_existed:
        conn.execute(
            "INSERT INTO aliases (old_handle, agent_uid, renamed_at) "
            "SELECT ?, agent_uid, ? FROM agents WHERE handle = ? AND agent_uid IS NOT NULL "
            "ON CONFLICT(old_handle) DO UPDATE SET "
            "  agent_uid = excluded.agent_uid, renamed_at = excluded.renamed_at",
            (old, ts, new),
        )
    cp("aliased")
    return {"renamed": renamed, "aliased": bool(source_existed)}


def child_main(argv):
    """--child <db> <boundary> <ready-file> [--untransacted]: open the claim,
    block forever at <boundary> after touching <ready-file>. The parent
    SIGKILLs us there."""
    path, boundary, ready = argv[0], argv[1], argv[2]
    fn = claim_untransacted if "--untransacted" in argv else core.claim
    conn = db.connect(path)

    def checkpoint(name):
        if name == boundary:
            with open(ready, "w") as f:
                f.write("blocked\n")
            while True:
                time.sleep(0.05)

    fn(conn, old="src", new="dst", ts=500, checkpoint=checkpoint)
    return 0


def injection_run(fn, root, tag):
    """Raise at every boundary in turn; count how many left the database
    changed. For a transactional claim that count must be 0."""
    partial = 0
    for boundary in BOUNDARIES:
        path = os.path.join(root, "inject-%s-%s.db" % (tag, boundary))
        conn = build(path)
        before = snapshot(conn)

        def checkpoint(name, _b=boundary):
            if name == _b:
                raise Boom(_b)

        try:
            fn(conn, old="src", new="dst", ts=500, checkpoint=checkpoint)
        except Boom:
            pass
        else:
            raise SystemExit("probe-claim-atomicity: checkpoint %r never fired" % boundary)
        conn.close()
        after_conn = db.connect(path)
        after = snapshot(after_conn)
        after_conn.close()
        if after != before:
            partial += 1
    return partial


def sigkill_run(root, tag, untransacted):
    """Block a child mid-claim, SIGKILL it, and classify what survived."""
    path = os.path.join(root, "kill-%s.db" % tag)
    conn = build(path)
    before = snapshot(conn)
    conn.close()
    ref_path = os.path.join(root, "kill-%s-ref.db" % tag)
    ref = build(ref_path)
    core.claim(ref, old="src", new="dst", ts=500)
    after_new = snapshot(ref)
    ref.close()

    ready = os.path.join(root, "ready-%s" % tag)
    cmd = [sys.executable, os.path.realpath(__file__), "--child", path, "renamed", ready]
    if untransacted:
        cmd.append("--untransacted")
    proc = subprocess.Popen(cmd)
    for _ in range(200):
        if os.path.exists(ready):
            break
        time.sleep(0.05)
    else:
        proc.kill()
        raise SystemExit("probe-claim-atomicity: child never reached the boundary")
    os.kill(proc.pid, signal.SIGKILL)
    proc.wait()
    recovered_conn = db.connect(path)
    recovered = snapshot(recovered_conn)
    recovered_conn.close()
    if recovered == before:
        return "all-old"
    if recovered == after_new:
        return "all-new"
    return "partial"


def behavior_checks(root):
    """The two shapes the transaction has to preserve, unchanged."""
    out = []
    path = os.path.join(root, "phantom.db")
    conn = build(path)
    before = snapshot(conn)
    res = core.claim(conn, old="never-existed", new="phantom-target", ts=500)
    out.append("phantom_noop=%s" % (
        "ok" if (snapshot(conn) == before and res == {"renamed": 0, "aliased": False})
        else "BROKEN"))
    conn.close()
    path = os.path.join(root, "merge.db")
    conn = build(path)
    res = core.claim(conn, old="src", new="dst", ts=500)
    row = conn.execute(
        "SELECT IFNULL(agent_uid,'-'), IFNULL(kind,'-'), IFNULL(model,'-'), "
        "IFNULL(mood,'-'), last_seen FROM agents WHERE handle = 'dst'"
    ).fetchone()
    live = conn.execute(
        "SELECT COUNT(*) FROM agents WHERE agent_uid = ?", (SRC_UID,)
    ).fetchone()[0]
    alias = conn.execute(
        "SELECT IFNULL(agent_uid,'-') FROM aliases WHERE old_handle = 'src'"
    ).fetchone()
    senders = conn.execute(
        "SELECT group_concat(sender, ',') FROM (SELECT sender FROM messages ORDER BY id)"
    ).fetchone()[0]
    rendered = conn.execute(
        "SELECT group_concat(s, ',') FROM (SELECT %s AS s FROM %s ORDER BY m.id)"
        % (core.MSG_SENDER, core.MSG_FROM)
    ).fetchone()[0]
    out.append("merge_row=%s|%s|%s|%s|%s" % row)
    out.append("merge_live_uid_rows=%d" % live)
    out.append("merge_alias=%s" % (alias[0] if alias else "-"))
    out.append("merge_renamed=%d" % res["renamed"])
    out.append("merge_aliased=%s" % res["aliased"])
    out.append("merge_stored_senders=%s" % senders)
    out.append("merge_rendered_senders=%s" % rendered)
    conn.close()
    for tag, setup in (
        ("registered", None),
        ("alias", "INSERT INTO aliases (old_handle, agent_uid, renamed_at) "
                  "VALUES ('held', '%s', 1)" % DST_UID),
    ):
        path = os.path.join(root, "conflict-%s.db" % tag)
        conn = build(path, dst_uid=DST_UID)
        target = "dst"
        if setup:
            conn.execute(setup)
            target = "held"
        before = snapshot(conn)
        try:
            core.claim(conn, old="src", new=target, ts=500)
        except core.ClaimConflict as c:
            verdict = ("ok" if (snapshot(conn) == before
                                and c.holder_uid == DST_UID and c.via == tag)
                       else "BROKEN")
        else:
            verdict = "TAKEOVER"
        out.append("conflict_%s=%s" % (tag, verdict))
        conn.close()
        path = os.path.join(root, "conflict-%s-bad.db" % tag)
        conn = build(path, dst_uid=DST_UID)
        if setup:
            conn.execute(setup)
        before = snapshot(conn)
        claim_untransacted(conn, old="src", new=target, ts=500)
        out.append("conflict_%s_knownbad=%s" % (
            tag, "unchanged" if snapshot(conn) == before else "takeover"))
        conn.close()
    # Own lineage: a source re-taking a handle its OWN uid used to have (an
    # alias tombstone of SRC_UID) is not a conflict.
    path = os.path.join(root, "lineage.db")
    conn = build(path)
    conn.execute("INSERT INTO aliases (old_handle, agent_uid, renamed_at) "
                 "VALUES ('was-src', ?, 1)", (SRC_UID,))
    try:
        core.claim(conn, old="src", new="was-src", ts=500)
        uid = conn.execute("SELECT agent_uid FROM agents WHERE handle = "
                           "'was-src'").fetchone()
        out.append("own_lineage_reclaim=%s" % (
            "ok" if uid and uid[0] == SRC_UID else "BROKEN"))
    except core.ClaimConflict:
        out.append("own_lineage_reclaim=REFUSED")
    conn.close()
    return out


def main():
    argv = sys.argv[1:]
    if argv and argv[0] == "--child":
        return child_main(argv[1:])
    root = tempfile.mkdtemp(prefix="cq-claim-atomicity.")
    try:
        lines = []
        lines.append("inject_partial_transacted=%d/%d"
                     % (injection_run(core.claim, root, "tx"), len(BOUNDARIES)))
        lines.append("inject_partial_knownbad=%d/%d"
                     % (injection_run(claim_untransacted, root, "bad"), len(BOUNDARIES)))
        lines.append("sigkill_transacted=%s" % sigkill_run(root, "tx", False))
        lines.append("sigkill_knownbad=%s" % sigkill_run(root, "bad", True))
        lines.extend(behavior_checks(root))
        sys.stdout.write("\n".join(lines) + "\n")
    finally:
        shutil.rmtree(root, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
