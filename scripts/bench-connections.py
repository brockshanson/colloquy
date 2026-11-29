#!/usr/bin/env python3
"""Benchmark colloquyd's bounded connection strategy.

Run only through the isolated fixture wrapper:

    scripts/with-fixture.sh --daemon -- scripts/bench-connections.py

The worker seeds 2,000 messages, measures concurrent /peek latency, then
proves 1,000 additional requests do not grow the daemon's descriptor set.
"""
import argparse
import concurrent.futures
import json
import math
import os
import sqlite3
import subprocess
import sys
import time
import urllib.parse
import urllib.request


FIXTURE_MESSAGES = 2000
ROOM = "#bench/connections"


def percentile(samples, fraction):
    ordered = sorted(samples)
    return ordered[max(0, math.ceil(len(ordered) * fraction) - 1)]


def daemon_pid(base_url):
    port = urllib.parse.urlparse(base_url).port
    completed = subprocess.run(
        ["lsof", "-nP", "-iTCP:%d" % port, "-sTCP:LISTEN", "-t"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    pids = [int(line) for line in completed.stdout.splitlines() if line.strip()]
    if len(pids) != 1:
        raise RuntimeError("expected one fixture daemon pid, got %r" % pids)
    return pids[0]


def fd_count(pid):
    proc_fds = "/proc/%d/fd" % pid
    if os.path.isdir(proc_fds):
        return len(os.listdir(proc_fds))
    completed = subprocess.run(
        ["lsof", "-a", "-p", str(pid), "-Ff"],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    return sum(1 for line in completed.stdout.splitlines() if line.startswith("f"))


def seed_fixture(path):
    conn = sqlite3.connect(path, timeout=5.0, isolation_level=None)
    try:
        conn.execute("PRAGMA busy_timeout = 5000")
        conn.execute("BEGIN IMMEDIATE")
        try:
            conn.executemany(
                "INSERT INTO messages (ts, room, sender, body) VALUES (?, ?, ?, ?)",
                (
                    (1700000000 + n, ROOM, "bench-%d" % (n % 16), "message-%04d" % n)
                    for n in range(FIXTURE_MESSAGES)
                ),
            )
            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    finally:
        conn.close()


def peek_once(url):
    started = time.perf_counter_ns()
    with urllib.request.urlopen(url, timeout=5.0) as response:
        payload = json.load(response)
    if len(payload) != 20:
        raise RuntimeError("expected 20 /peek rows, got %d" % len(payload))
    return (time.perf_counter_ns() - started) / 1_000_000


def poll(url, requests):
    return [peek_once(url) for _ in range(requests)]


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--pollers", type=int, default=4)
    parser.add_argument("--requests-per-poller", type=int, default=100)
    parser.add_argument("--fd-requests", type=int, default=1000)
    parser.add_argument("--max-fd-growth", type=int, default=4)
    args = parser.parse_args()

    base_url = os.environ.get("COLLOQUY_HTTP", "")
    db_path = os.environ.get("COLLOQUY_DB", "")
    if not base_url or not db_path:
        parser.error("run through scripts/with-fixture.sh --daemon --")

    seed_fixture(db_path)
    query = urllib.parse.urlencode({"room": ROOM, "n": 20})
    peek_url = "%s/peek?%s" % (base_url.rstrip("/"), query)
    pid = daemon_pid(base_url)

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.pollers) as pool:
        futures = [
            pool.submit(poll, peek_url, args.requests_per_poller)
            for _ in range(args.pollers)
        ]
        samples = [sample for future in futures for sample in future.result()]

    before = fd_count(pid)
    for _ in range(args.fd_requests):
        peek_once(peek_url)
    after = fd_count(pid)
    growth = after - before

    result = {
        "fixture_messages": FIXTURE_MESSAGES,
        "pollers": args.pollers,
        "measured_requests": len(samples),
        "p50_ms": round(percentile(samples, 0.50), 3),
        "p99_ms": round(percentile(samples, 0.99), 3),
        "fd_requests": args.fd_requests,
        "fd_before": before,
        "fd_after": after,
        "fd_growth": growth,
        "max_fd_growth": args.max_fd_growth,
    }
    print(json.dumps(result, sort_keys=True))
    if growth > args.max_fd_growth:
        print(
            "bench-connections: daemon fd growth %d exceeds limit %d"
            % (growth, args.max_fd_growth),
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
