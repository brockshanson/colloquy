#!/usr/bin/env python3
"""Run the independent clients in a guided field-exercise launch plan.

This stays deliberately small and local: it is a process/lifetime supervisor,
not a client protocol.  Client briefs and all peer communication remain outside
the plan and travel through Colloquy during an actual exercise.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path


def emit(**record):
    print(json.dumps(record, sort_keys=True), flush=True)


def fail(message):
    print("field-exercise-runner: %s" % message, file=sys.stderr)
    raise SystemExit(2)


def read_plan(path):
    try:
        with open(path, encoding="utf-8") as source:
            plan = json.load(source)
    except (OSError, json.JSONDecodeError) as error:
        fail("cannot read launch plan %s: %s" % (path, error))
    if not isinstance(plan, dict):
        fail("launch plan must be a JSON object")
    clients = plan.get("clients")
    observer = plan.get("observer")
    if not isinstance(clients, list) or not clients:
        fail("launch plan requires a non-empty clients list")
    if not isinstance(observer, dict):
        fail("launch plan requires one observer object")
    return plan


def checked_entry(entry, role):
    if not isinstance(entry, dict):
        fail("%s entry must be an object" % role)
    name = entry.get("name", role)
    argv = entry.get("argv")
    extra_env = entry.get("env", {})
    if not isinstance(name, str) or not name:
        fail("%s entry needs a non-empty name" % role)
    if not isinstance(argv, list) or not argv or not all(isinstance(arg, str) and arg for arg in argv):
        fail("%s %s needs a non-empty string argv list" % (role, name))
    if not isinstance(extra_env, dict) or not all(isinstance(key, str) and isinstance(value, str) for key, value in extra_env.items()):
        fail("%s %s env must map strings to strings" % (role, name))
    return name, argv, extra_env


def resolve(executable):
    if os.path.isabs(executable) or "/" in executable:
        candidate = Path(executable)
        if candidate.is_file() and os.access(str(candidate), os.X_OK):
            return str(candidate.resolve())
        return None
    return shutil.which(executable)


def preflight(plan):
    resolved_clients = []
    overall = 0
    seen = set()
    for raw_client in plan["clients"]:
        name, argv, extra_env = checked_entry(raw_client, "client")
        if name in seen:
            fail("client names must be unique: %s" % name)
        seen.add(name)
        executable = resolve(argv[0])
        if executable is None:
            emit(event="client-result", phase="preflight", client=name,
                 result="unusable", exit_code=127, executable=argv[0])
            overall = 127
            continue
        emit(event="client-result", phase="preflight", client=name,
             result="ready", exit_code=0, executable=executable)
        resolved_clients.append({"name": name, "argv": [executable] + argv[1:], "env": extra_env})

    observer_name, observer_argv, observer_env = checked_entry(plan["observer"], "observer")
    observer_executable = resolve(observer_argv[0])
    if observer_executable is None:
        emit(event="observer-audit", phase="preflight", observer=observer_name,
             result="unusable", exit_code=127, executable=observer_argv[0])
        overall = 127
    else:
        emit(event="observer-audit", phase="preflight", observer=observer_name,
             result="ready", exit_code=0, executable=observer_executable)

    if overall:
        return overall, None
    return 0, {"clients": resolved_clients,
               "observer": {"name": observer_name,
                            "argv": [observer_executable] + observer_argv[1:],
                            "env": observer_env}}


def child_env(extra_env):
    environment = os.environ.copy()
    environment.update(extra_env)
    return environment


def execute(plan):
    clients = []
    overall = 0
    try:
        for client in plan["clients"]:
            try:
                process = subprocess.Popen(client["argv"], env=child_env(client["env"]))
            except OSError as error:
                emit(event="client-result", phase="runtime", client=client["name"],
                     result="failed", exit_code=126, detail=str(error))
                overall = overall or 126
                continue
            clients.append((client, process))

        for client, process in clients:
            status = process.wait()
            result = "passed" if status == 0 else "failed"
            emit(event="client-result", phase="runtime", client=client["name"],
                 result=result, exit_code=status)
            if status != 0:
                overall = overall or status

        observer = plan["observer"]
        try:
            audit = subprocess.run(observer["argv"], env=child_env(observer["env"]), check=False)
            audit_status = audit.returncode
        except OSError as error:
            audit_status = 126
            emit(event="observer-audit", phase="runtime", observer=observer["name"],
                 result="failed", exit_code=audit_status, detail=str(error))
        else:
            emit(event="observer-audit", phase="runtime", observer=observer["name"],
                 result="passed" if audit_status == 0 else "failed", exit_code=audit_status)
        if audit_status != 0:
            overall = overall or audit_status
    finally:
        for _, process in clients:
            if process.poll() is None:
                process.terminate()
                process.wait()
    return overall


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--spec", help="unresolved JSON launch plan")
    parser.add_argument("--write-plan", help="write the resolved plan here")
    parser.add_argument("--preflight", action="store_true")
    parser.add_argument("--plan", help="resolved JSON launch plan")
    parser.add_argument("--execute", action="store_true")
    args = parser.parse_args(argv)

    if args.preflight == args.execute:
        fail("choose exactly one of --preflight or --execute")
    if args.preflight:
        if not args.spec or not args.write_plan or args.plan:
            fail("--preflight requires --spec and --write-plan")
        status, resolved_plan = preflight(read_plan(args.spec))
        if status:
            return status
        with open(args.write_plan, "w", encoding="utf-8") as destination:
            json.dump(resolved_plan, destination, sort_keys=True)
            destination.write("\n")
        return 0
    if not args.plan or args.spec or args.write_plan:
        fail("--execute requires --plan")
    return execute(read_plan(args.plan))


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
