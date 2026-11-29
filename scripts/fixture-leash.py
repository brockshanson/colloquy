#!/usr/bin/env python3
"""fixture-leash.py -- <cmd...>: run a fixture process that cannot outlive its spawner.

Probes start throwaway colloquyd daemons and kill them from an
EXIT trap or a try/finally. That cleanup never runs when the probe itself is
SIGKILLed, when an interrupted python probe dies of SIGTERM's default action,
or when a path between the daemon's start and its kill exits without passing
through the cleanup (probe-claude-hook.sh section 15b, the source of a daemon
found alive four days later). A trap can only be made complete by vigilance;
this makes the daemon's lifetime a property of the process tree instead.

The leash forks a detached watcher, then execs <cmd> in its own place. So the
pid the spawner holds ($!, Popen.pid) IS the daemon: `kill $!`, p.kill(),
p.returncode and a daemon's own `pid=` log lines all mean the daemon, with
nothing in between to be killed instead of it. (A first version kept the
leash as a parent; a probe that SIGKILLed its handle killed the leash and
orphaned ten daemons in one gate run.)

The watcher holds no stdio of the daemon's, so a spawner reading the
daemon's output to EOF is unaffected. It TERMs the daemon, then KILLs it
after 2 s, as soon as the spawner exits, and it exits itself when the daemon
does. Exit is seen through kqueue NOTE_EXIT where there is one (macOS, BSD),
which also catches a spawner that is a zombie not yet reaped; elsewhere it
polls kill(pid, 0) and /proc/<pid>/stat for a zombie, every 0.2 s.

Usage from bash:  python3 "$leash" -- colloquyd >log 2>&1 &
From python:      Popen([sys.executable, LEASH, "--", daemon, ...])
Stdlib only; no third-party dependency for a test helper.
"""
import os
import select
import signal
import sys
import time


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    try:
        with open("/proc/%d/stat" % pid) as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (OSError, IndexError):
        return True


def wait_either(a, b):
    """Return once process a or b has exited."""
    if hasattr(select, "kqueue"):
        kq = select.kqueue()
        evs = [select.kevent(pid, select.KQ_FILTER_PROC,
                             select.KQ_EV_ADD | select.KQ_EV_ONESHOT,
                             select.KQ_NOTE_EXIT) for pid in (a, b)]
        try:
            kq.control(evs, 0)
        except OSError:
            return  # one of them is already gone
        while alive(a) and alive(b):
            if kq.control(None, 1, 1.0):
                return
        return
    while alive(a) and alive(b):
        time.sleep(0.2)


def watch(spawner, daemon):
    wait_either(spawner, daemon)
    if not alive(daemon):
        return
    try:
        os.kill(daemon, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 2
    while time.monotonic() < deadline and alive(daemon):
        time.sleep(0.05)
    try:
        os.kill(daemon, signal.SIGKILL)
    except ProcessLookupError:
        pass


def main(argv):
    if len(argv) < 2 or argv[0] != "--":
        sys.stderr.write("usage: fixture-leash.py -- <cmd...>\n")
        return 2
    spawner, daemon = os.getppid(), os.getpid()
    if os.fork() == 0:
        # Detach fully (double fork, own session, no inherited stdio) so the
        # watcher is never a zombie of the daemon, never holds the daemon's
        # pipes open, and survives a signal to the spawner's process group.
        os.setsid()
        if os.fork():
            os._exit(0)
        null = os.open(os.devnull, os.O_RDWR)
        for fd in (0, 1, 2):
            os.dup2(null, fd)
        os.closerange(3, 1 << 16)
        try:
            watch(spawner, daemon)
        finally:
            os._exit(0)
    os.wait()  # the first child exits at once; reap it before exec
    os.execvp(argv[1], argv[1:])


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
