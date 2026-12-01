#!/usr/bin/env python3
"""The build fleet's client (ci-client.py and its siblings), fetched from the controller, each file checked against the
controller's manifest sha256. The one fetch every workflow and script uses (tests/test_ci_fleet_client_fetch.py refuses a
new copy).

  fleet_client_fetch.py fetch ROOT CONTROLLER [--tries N] [--quiet]   write the client's files into ROOT
  fleet_client_fetch.py probe CONTROLLER [--timeout S] [--tries N]   exit 0 when the controller answers

Python's urllib, not curl: 13 copies fetched the manifest with `curl`, and a runner image without curl (the swift
container, cmux#66610) failed that step every time; where the step soft-failed, the slow fallback ran with nothing in
the log to say why. A missing tool or an unreachable controller now ends with an ::error line naming it.

Exit 0 fetched (or answered), 7 no route to the controller on every try from a runner off the tailnet (refused or no
connection, and no 100.64/10 route), 6 the same from a runner on the tailnet (the controller is down or stalled, not
this runner), 1 anything else (HTTP error, bad manifest, sha256 mismatch). The controller's address stays out of the log.
7 and 6 differ so a caller fails fast only when the runner itself has no route: on 12-01 06:06-06:27Z the action's 11 s
probe exited 7 on three tailnet Macs (jobs 142441886575, 142446354850, 142439852489) during a controller
stall, and each cmux ios verify went red in 11 s where the fetch's ~105 s of tries would have ridden it out.
"""
from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import os
import socket
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

NO_ROUTE = 7
CONTROLLER_SILENT = 6
TAILNET = ipaddress.ip_network("100.64.0.0/10")


def _error(msg: str, quiet: bool = False) -> None:
    if not quiet:
        print(f"::error title=fleet client::{msg} (runner {os.environ.get('RUNNER_NAME') or '?'})", file=sys.stderr)


def _no_route(exc: BaseException) -> bool:
    reason = getattr(exc, "reason", exc)
    if isinstance(exc, urllib.error.HTTPError):
        return False
    return isinstance(reason, (ConnectionRefusedError, socket.timeout, TimeoutError, socket.gaierror, OSError))


def runner_on_tailnet(controller: str) -> bool:
    """True when this runner would reach the controller from a tailnet address (100.64.0.0/10).

    A UDP connect sends nothing; it only asks the kernel which source address routes to the controller. A Mac mini on the
    tailnet gets its 100.x address back even while the controller itself is down, so the error can blame the right side:
    on 12-01 01:35-02:14Z every fleet Mac failed "this runner is not on the tailnet" while the controller was the one gone.
    """
    host = urllib.parse.urlsplit(controller).hostname
    if not host:
        return False
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect((socket.gethostbyname(host), 9))
            return ipaddress.ip_address(s.getsockname()[0]) in TAILNET
    except (OSError, ValueError):
        return False


def _get(url: str, timeout: float) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-fleet-client-fetch/1"})
    with urllib.request.urlopen(request, timeout=timeout) as resp:
        return resp.read()


def fetch_once(root: Path, controller: str, timeout: float) -> None:
    manifest = _get(f"{controller}/v1/client/manifest", timeout)
    files = json.loads(manifest)["files"]
    (root / "manifest.json").write_bytes(manifest)
    for name, digest in files.items():
        if "/" in name or name.startswith("."):
            raise ValueError(f"bad client file name {name!r}")
        data = _get(f"{controller}/v1/client/files/{name}", timeout)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"{name}: sha256 mismatch")
        (root / name).write_bytes(data)
    if "ci-client.py" not in files:
        raise ValueError("the manifest lists no ci-client.py")


def run(tries: int, quiet: bool, what: str, attempt, sleep: float = 5, controller: str = "") -> int:
    no_route = 0
    last: BaseException | None = None
    for i in range(1, tries + 1):
        try:
            attempt()
            return 0
        except (OSError, ValueError, KeyError, json.JSONDecodeError) as exc:
            last = exc
            no_route += _no_route(exc)
            if i < tries:
                time.sleep(i * sleep)
    kind = type(last).__name__
    if no_route == tries:
        runner = os.environ.get('RUNNER_NAME') or '?'
        if controller and runner_on_tailnet(controller):
            _error(f"{what}: runner {runner} is on the tailnet but the controller did not answer ({tries} tries, {kind}): "
                   "the controller is down or off the tailnet, not this runner; rerun once `fleet_client_fetch.py probe` "
                   "answers", quiet)
            return CONTROLLER_SILENT
        else:
            _error(f"{what}: runner {runner} has no route to the controller ({tries} tries, {kind}): "
                   "this runner is not on the tailnet, cmuxterm-hq docs/handbook/fleet-waiter-job-holds-its-mini.md"
                   "#the-cmux-linux-pool-is-off-the-tailnet-2026-11-28", quiet)
        return NO_ROUTE
    _error(f"{what} failed after {tries} tries: {kind}: {str(last)[:200]}", quiet)
    return 1


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    f = sub.add_parser("fetch")
    f.add_argument("root", type=Path)
    f.add_argument("controller")
    f.add_argument("--tries", type=int, default=1)
    f.add_argument("--timeout", type=float, default=30)
    f.add_argument("--quiet", action="store_true", help="no ::error line (the caller reports its own fallback)")
    f.add_argument("--sleep", type=float, default=5, help="seconds before try 2; try n waits n times this")
    p = sub.add_parser("probe")
    p.add_argument("controller")
    p.add_argument("--tries", type=int, default=1)
    p.add_argument("--timeout", type=float, default=5)
    p.add_argument("--quiet", action="store_true")
    p.add_argument("--sleep", type=float, default=2)
    a = ap.parse_args(argv)
    controller = a.controller.rstrip("/")
    if not controller:
        _error("no CMUX_FLEET_CONTROLLER variable, so no client to drive the fleet", a.quiet)
        return 1
    if a.cmd == "probe":
        return run(a.tries, a.quiet, "controller probe", lambda: _get(f"{controller}/v1/client/manifest", a.timeout), a.sleep,
                   controller)
    a.root.mkdir(parents=True, exist_ok=True)
    return run(a.tries, a.quiet, "client fetch", lambda: fetch_once(a.root, controller, a.timeout), a.sleep, controller)


if __name__ == "__main__":
    sys.exit(main())
