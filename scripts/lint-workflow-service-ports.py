#!/usr/bin/env python3
"""Fail any workflow `services.*.ports` entry that is not loopback-bound with a random host port.

A service container published as `5432:5432` listens on 0.0.0.0 of the runner host. If the runner is killed
mid-job the container outlives the job and is reachable from the internet (2026-12-06: a leaked postgres:17
service container on a self-hosted Linux runner was taken over and used to mine). Bind to loopback with a random host port
(`127.0.0.1::5432`, then read `job.services.NAME.ports['5432']`: a fixed host port collides when two jobs share a host) or drop `ports:` and reach the service by hostname on the job network.

Usage: lint-workflow-service-ports.py [WORKFLOW_DIR ...]   (default .github/workflows)
Exit 1 and print file:line for each offender.
"""
import re
import sys
from pathlib import Path

# Loopback with a random host port: `127.0.0.1::5432`; read the port back with job.services.NAME.ports['5432'].
LOCAL_RANDOM = re.compile(r"^(127\.0\.0\.1|\[::1\]|localhost)::\d+(-\d+)?(/\w+)?$")
ENTRY = re.compile(r"""^\s*-\s*['"]?([^'"#\s]+)['"]?\s*(#.*)?$""")
INLINE = re.compile(r"""^\s*ports:\s*\[(.*)\]\s*(#.*)?$""")


def bad(spec: str) -> bool:
    spec = spec.strip().strip("'\"")
    if "${{" in spec:
        return False
    return not LOCAL_RANDOM.match(spec)


def scan(path: Path):
    out = []
    in_services, svc_indent, ports_indent = False, None, None
    for n, line in enumerate(path.read_text().splitlines(), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        ind = len(line) - len(line.lstrip())
        if re.match(r"^\s*services:\s*$", line):
            in_services, svc_indent, ports_indent = True, ind, None
            continue
        if in_services and ind <= svc_indent:
            in_services, ports_indent = False, None
        if not in_services:
            continue
        m = INLINE.match(line)
        if m:
            for item in m.group(1).split(","):
                if item.strip() and bad(item):
                    out.append((n, item.strip()))
            continue
        if re.match(r"^\s*ports:\s*$", line):
            ports_indent = ind
            continue
        if ports_indent is not None:
            if ind <= ports_indent and not line.lstrip().startswith("-"):
                ports_indent = None
                continue
            e = ENTRY.match(line)
            if e and bad(e.group(1)):
                out.append((n, e.group(1)))
    return out


def main(argv):
    dirs = [Path(a) for a in argv] or [Path(".github/workflows")]
    fails = 0
    for d in dirs:
        for p in sorted(list(d.glob("*.yml")) + list(d.glob("*.yaml"))):
            for n, spec in scan(p):
                print(f"{p}:{n}: service port '{spec}' is not `127.0.0.1::CONTAINER_PORT` (random loopback host port); read it via job.services.NAME.ports or drop ports")
                fails += 1
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
