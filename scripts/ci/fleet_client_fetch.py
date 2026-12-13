#!/usr/bin/env python3
"""The build fleet's client (ci-client.py and its siblings), fetched from the controller, each file checked against the
controller's manifest sha256. The one fetch every workflow and script uses (tests/test_ci_fleet_client_fetch.py refuses a
new copy).

  fleet_client_fetch.py fetch ROOT CONTROLLER [--tries N] [--quiet] [--reach R]   write the client's files into ROOT
  fleet_client_fetch.py probe CONTROLLER [--timeout S] [--tries N] [--reach R]   exit 0 when the controller answers;
                                                                       prints reach=yes|public|no

--reach (default $CMUX_CI_REACH, else auto): `tailnet` reads the controller directly; `public` reads it through the
controller's public route by the job's GitHub Actions OIDC token (the job needs `permissions: id-token: write`), for a
runner off the tailnet; `auto` tries the tailnet and, when it gives no route and the job can mint a token, the public
route. Leo, 2026-11-25: "How about freeing up the Mac's from doing things that don't need Mac's asap?"

Python's urllib, not curl: 13 copies fetched the manifest with `curl`, and a runner image without curl (the swift
container, cmux#66610) failed that step every time; where the step soft-failed, the slow fallback ran with nothing in
the log to say why. A missing tool or an unreachable controller now ends with an ::error line naming it.

Exit 0 fetched (or answered), 7 no route to the controller on every try (refused or no connection) from a runner off
the tailnet, 8 the same from a runner on the tailnet (the controller is down, not the runner), 1 anything else (HTTP
error, bad manifest, sha256 mismatch). The controller's address stays out of the log.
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

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402

NO_ROUTE = 7
# A tailnet runner that got no answer: the controller is down or restarting. The action rides that out in the fetch's
# retries instead of failing fast (cmux run 46589283933, 12-01 06:20Z, went red in 11 s on a controller blip).
CONTROLLER_DOWN = 8
TAILNET = ipaddress.ip_network("100.64.0.0/10")
PUBLIC_URL = "https://gh-events.cmux.com/github/ci"
PUBLIC_AUDIENCE = "cmux-fleet-client"
PUBLIC_NOT_ROUTED = b"not on the public route"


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
    return deadline_http.request(request, timeout, raise_errors=True)[1]


def oidc_available(env=None) -> bool:
    env = os.environ if env is None else env
    return bool(env.get("ACTIONS_ID_TOKEN_REQUEST_URL") and env.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN"))


def oidc_token(timeout: float, env=None) -> str:
    """The job's GitHub Actions OIDC token for the public route's audience."""
    env = os.environ if env is None else env
    if not oidc_available(env):
        raise PermissionError("the public route needs a GitHub Actions OIDC token: give the job "
                              "`permissions: id-token: write`")
    base = env["ACTIONS_ID_TOKEN_REQUEST_URL"]
    url = base + ("&" if "?" in base else "?") + "audience=" + urllib.parse.quote(PUBLIC_AUDIENCE)
    request = urllib.request.Request(url, headers={"Authorization": "bearer " + env["ACTIONS_ID_TOKEN_REQUEST_TOKEN"],
                                                   "User-Agent": "cmux-fleet-client-fetch/1"})
    with urllib.request.urlopen(request, timeout=timeout) as resp:
        value = json.loads(resp.read() or b"{}").get("value") or ""
    if not value:
        raise PermissionError("GitHub minted no OIDC token for the public route")
    return value


def public_getter(url: str, env=None):
    """A GET of a controller path through the public route's op=call envelope (one token for the whole fetch)."""
    token: list[str] = []

    def get(path: str, timeout: float) -> bytes:
        if not token:
            token.append(oidc_token(timeout, env))
        envelope = json.dumps({"op": "call", "method": "GET", "path": path, "body": None}).encode()
        request = urllib.request.Request(url, data=envelope, method="POST", headers={
            "Content-Type": "application/json", "Authorization": "Bearer " + token[0],
            "User-Agent": "cmux-fleet-client-fetch/1"})
        try:
            with urllib.request.urlopen(request, timeout=timeout) as resp:
                return resp.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404 and PUBLIC_NOT_ROUTED in exc.read():
                raise ValueError(f"GET {path} is not on the public route") from None
            raise

    return get


def tailnet_getter(controller: str):
    return lambda path, timeout: _get(f"{controller}{path}", timeout)


def fetch_once(root: Path, controller: str, timeout: float, get=None) -> None:
    get = get or tailnet_getter(controller)
    manifest = get("/v1/client/manifest", timeout)
    files = json.loads(manifest)["files"]
    (root / "manifest.json").write_bytes(manifest)
    for name, digest in files.items():
        if "/" in name or name.startswith("."):
            raise ValueError(f"bad client file name {name!r}")
        data = get(f"/v1/client/files/{name}", timeout)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError(f"{name}: sha256 mismatch")
        (root / name).write_bytes(data)
    if "ci-client.py" not in files:
        raise ValueError("the manifest lists no ci-client.py")


def run(tries: int, quiet: bool, what: str, attempt, sleep: float = 5, controller: str = "",
        held: list[str] | None = None, public: bool = False) -> int:
    def say(msg: str, quiet: bool) -> None:  # held: the caller decides later whether this error is the answer
        if held is None:
            _error(msg, quiet)
        else:
            held.append(msg)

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
    if public and isinstance(last, PermissionError):  # the job cannot mint a token: no retry would fix that
        say(f"{what}: {last}", quiet)
        return NO_ROUTE
    if public and no_route == tries:
        say(f"{what}: runner {os.environ.get('RUNNER_NAME') or '?'} got no answer from the controller's public route "
               f"({tries} tries, {kind})", quiet)
        return NO_ROUTE
    if no_route == tries:
        runner = os.environ.get('RUNNER_NAME') or '?'
        if controller and runner_on_tailnet(controller):
            say(f"{what}: runner {runner} is on the tailnet but the controller did not answer ({tries} tries, {kind}): "
                   "the controller is down or off the tailnet, not this runner; rerun once `fleet_client_fetch.py probe` "
                   "answers", quiet)
            return CONTROLLER_DOWN
        else:
            say(f"{what}: runner {runner} has no route to the controller ({tries} tries, {kind}): "
                   "this runner is not on the tailnet, cmuxterm-hq docs/handbook/fleet-waiter-job-holds-its-mini.md"
                   "#the-cmux-linux-pool-is-off-the-tailnet-2026-11-28", quiet)
        return NO_ROUTE
    say(f"{what} failed after {tries} tries: {kind}: {str(last)[:200]}", quiet)
    return 1


def reach_run(reach: str, tries: int, quiet: bool, what: str, attempt, sleep: float, controller: str, public_url: str,
              say_reach: bool = False) -> int:
    """run() over the tailnet, the public route, or the tailnet then the public route (auto). say_reach prints the
    route that answered (reach=yes|public|no) on stdout."""
    def say(word: str) -> None:
        if say_reach:
            print(f"reach={word}", flush=True)

    if reach == "public":
        code = run(tries, quiet, what + " (public route)", lambda: attempt(public_getter(public_url)), sleep, public=True)
        say("public" if code == 0 else "no")
        return code
    auto = reach == "auto" and oidc_available()
    held: list[str] | None = [] if auto else None
    code = run(tries, quiet, what, lambda: attempt(tailnet_getter(controller)), sleep, controller, held)
    if code == 0:
        say("yes")
        return 0
    if auto and code == NO_ROUTE:
        code = run(tries, quiet, what + " (public route, the tailnet gave no route)",
                   lambda: attempt(public_getter(public_url)), sleep, public=True)
        if code != 0:
            for msg in held or []:  # neither route answered: the tailnet's line too, which names the runner
                _error(msg, quiet)
        say("public" if code == 0 else "no")
        return code if code == 0 else NO_ROUTE
    for msg in held or []:  # the tailnet's own error is the answer: no public route to try
        _error(msg, quiet)
    say("no")
    return code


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
    for sp in (f, p):
        sp.add_argument("--reach", choices=("auto", "tailnet", "public"),
                        default=(os.environ.get("CMUX_CI_REACH") or "auto").strip().lower())
        sp.add_argument("--public-url", default=os.environ.get("CMUX_CI_PUBLIC_URL") or PUBLIC_URL)
    a = ap.parse_args(argv)
    controller = a.controller.rstrip("/")
    if not controller and a.reach != "public":
        _error("no CMUX_FLEET_CONTROLLER variable, so no client to drive the fleet", a.quiet)
        return 1
    if a.cmd == "probe":
        return reach_run(a.reach, a.tries, a.quiet, "controller probe",
                         lambda get: get("/v1/client/manifest", a.timeout), a.sleep, controller, a.public_url, say_reach=True)
    a.root.mkdir(parents=True, exist_ok=True)
    return reach_run(a.reach, a.tries, a.quiet, "client fetch", lambda get: fetch_once(a.root, controller, a.timeout, get),
                     a.sleep, controller, a.public_url)


if __name__ == "__main__":
    sys.exit(main())
