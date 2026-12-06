#!/usr/bin/env python3
"""Fail any workflow `services.*.ports` entry that publishes to all interfaces.

A service container published as `5432:5432` listens on 0.0.0.0 of the runner host. If the runner is killed
mid-job the container outlives the job and is reachable from the internet (2026-12-06: a leaked postgres:17
service container on a self-hosted Linux runner was taken over and used to mine). Bind to loopback
(`127.0.0.1:5432:5432`) or drop `ports:` and reach the service by hostname on the job network.

Usage: lint-workflow-service-ports.py [WORKFLOW_DIR ...]   (default .github/workflows)
Exit 1 and print file:line for each offender.
"""
import re
import sys
from pathlib import Path

LOCAL = ("127.0.0.1:", "[::1]:", "localhost:")
ENTRY = re.compile(r"""^\s*-\s*['"]?([^'"#\s]+)['"]?\s*(#.*)?$""")
INLINE = re.compile(r"""^\s*ports:\s*\[(.*)\]\s*(#.*)?$""")


def bad(spec: str) -> bool:
    spec = spec.strip().strip("'\"")
    if "${{" in spec:
        return False
    if spec.startswith(LOCAL):
        return False
    return bool(re.match(r"^(\d+(-\d+)?|\d+:\d+(-\d+)?|\d+:\d+/\w+|\d+/\w+)$", spec)) or spec.count(":") >= 2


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
                print(f"{p}:{n}: service port '{spec}' publishes on all interfaces; use 127.0.0.1:{spec} or drop ports")
                fails += 1
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
