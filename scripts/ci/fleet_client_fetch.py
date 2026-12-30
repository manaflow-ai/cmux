#!/usr/bin/env python3
"""The build fleet's client (ci-client.py and its siblings), fetched from the controller, each file checked against the
controller's manifest sha256. The one fetch every workflow and script uses (tests/test_ci_fleet_client_fetch.py refuses a
new copy).

  fleet_client_fetch.py fetch ROOT CONTROLLER [--tries N] [--quiet]   write the client's files into ROOT
  fleet_client_fetch.py probe CONTROLLER [--timeout S] [--tries N]   exit 0 when the controller answers

fetch --public URL: when the controller gives no answer on every try (exit 7 or 8), fetch the same files through the
controller's public route (RFD 0253, /github/ci op "call") with the run's GitHub Actions OIDC token (the job needs
id-token: write), and write URL to ROOT/public-route so the step's cmux-ci uses that route (CMUX_CI_PUBLIC_URL). On
2026-12-12 the Swift packages Mac fallback failed five runs in a row on this fetch: from cmux-runner-pool-w1c-0014-2
(a pool VM, no tailnet peer) and from OVH runners while the controller's tailnet member was away (08:55-10:08Z),
though the public route answers from anywhere and reaches whichever member leads.

Python's urllib, not curl: 13 copies fetched the manifest with `curl`, and a runner image without curl (the swift
container, cmux#66610) failed that step every time; where the step soft-failed, the slow fallback ran with nothing in
the log to say why. A missing tool or an unreachable controller now ends with an ::error line naming it.

Exit 0 fetched (or answered), 7 no route to the controller on every try (refused or no connection) from a runner off
the tailnet, 8 the same from a runner on the tailnet (the controller is down, not the runner), 1 anything else (HTTP
error, bad manifest, sha256 mismatch). The controller's address stays out of the log.
"""
from __future__ import annotations

import argparse
import concurrent.futures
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
# Tries of a fetch whose caller names none, while the controller gives no answer (or a 5xx) to a runner that has a route to
# it: up to 75 s of waits between them. On 2026-12-25 09:06-09:08Z the controller's link was full after its deploy: four
# typecheck submits asked once, waited 30 s for one file and went red (cmux#88767, #88769), and the next one passed. Nothing
# is submitted by then, so asking again can start no second job. A runner with no route still stops at its first try.
PATIENT_TRIES = 6
# Tries of such a caller when a file is not the one the manifest names: a controller deploy between the two reads answers
# the old manifest and the new file. Each try reads the manifest again; a file that stays wrong fails after 15 s of waits.
MISMATCH_TRIES = 3
TAILNET = ipaddress.ip_network("100.64.0.0/10")
# The run's OIDC token for the public route (controller github_ci_public.go githubCIAudience).
PUBLIC_AUDIENCE = "cmux-fleet-client"
PUBLIC_MARK = "public-route"


class Mismatch(ValueError):
    """A client file whose sha256 is not the manifest's."""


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


_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=6)


def _request_bytes(request: urllib.request.Request, timeout: float) -> bytes:
    fn = deadline_http.request
    if getattr(fn, "__module__", "") == deadline_http.__name__ and getattr(fn, "__name__", "") == "request":
        return _HTTP_POOL.request(request, timeout, follow_redirects=True, raise_errors=True)[1]
    return fn(request, timeout, raise_errors=True)[1]


def _get(url: str, timeout: float) -> bytes:
    request = urllib.request.Request(url, headers={"User-Agent": "cmux-fleet-client-fetch/1"})
    return _request_bytes(request, timeout)


def fetch_once(root: Path, controller: str, timeout: float, get=None) -> None:
    get = get or (lambda path: _get(f"{controller}{path}", timeout))
    manifest = get("/v1/client/manifest")
    files = json.loads(manifest)["files"]
    (root / "manifest.json").write_bytes(manifest)
    to_fetch: list[tuple[str, str]] = []
    for name, digest in files.items():
        if "/" in name or name.startswith("."):
            raise ValueError(f"bad client file name {name!r}")
        have = root / name
        if have.is_file() and hashlib.sha256(have.read_bytes()).hexdigest() == digest:
            continue  # an earlier try's: on a slow link each try gets further
        to_fetch.append((name, digest))

    def _fetch_one(item: tuple[str, str]) -> None:
        name, digest = item
        data = get(f"/v1/client/files/{name}")
        if hashlib.sha256(data).hexdigest() != digest:
            raise Mismatch(f"{name}: sha256 mismatch")
        (root / name).write_bytes(data)

    if len(to_fetch) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(to_fetch))) as pool:
            futs = [pool.submit(_fetch_one, item) for item in to_fetch]
            concurrent.futures.wait(futs)
        for fut in futs:
            fut.result()
    elif to_fetch:
        _fetch_one(to_fetch[0])
    if "ci-client.py" not in files:
        raise ValueError("the manifest lists no ci-client.py")


def oidc_token(timeout: float) -> str:
    """This run's GitHub Actions OIDC token for the public route, or "" when the job has no id-token: write."""
    base, bearer = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_URL"), os.environ.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
    if not (base and bearer):
        return ""
    url = base + ("&" if "?" in base else "?") + "audience=" + urllib.parse.quote(PUBLIC_AUDIENCE)
    request = urllib.request.Request(url, headers={"Authorization": "bearer " + bearer,
                                                   "User-Agent": "cmux-fleet-client-fetch/1"})
    doc = json.loads(deadline_http.request(request, timeout, raise_errors=True)[1] or b"{}")
    return str(doc.get("value") or "") if isinstance(doc, dict) else ""


def public_get(public: str, token: str, timeout: float):
    """A GET of the controller's PATH through the public route's op "call" (github_ci_call.go carries the client
    manifest and files), as _get reads it on the tailnet."""
    def get(path: str) -> bytes:
        body = json.dumps({"op": "call", "method": "GET", "path": path, "body": None}).encode()
        request = urllib.request.Request(public, data=body, method="POST", headers={
            "Content-Type": "application/json", "User-Agent": "cmux-fleet-client-fetch/1",
            "Authorization": "Bearer " + token})
        return _request_bytes(request, timeout)
    return get


def _worth_asking_again(exc: BaseException, controller: str, mismatches: int = 0) -> bool:
    if isinstance(exc, Mismatch):
        return mismatches < MISMATCH_TRIES
    if isinstance(exc, urllib.error.HTTPError):
        return exc.code >= 500
    return _no_route(exc) and runner_on_tailnet(controller)


def run(tries: int, quiet: bool, what: str, attempt, sleep: float = 5, controller: str = "") -> int:
    """TRIES 0: PATIENT_TRIES, but only while asking again can help (_worth_asking_again)."""
    patient = tries == 0
    tries = tries or PATIENT_TRIES
    no_route = mismatches = 0
    last: BaseException | None = None
    for i in range(1, tries + 1):
        try:
            attempt()
            return 0
        except (OSError, ValueError, KeyError, json.JSONDecodeError) as exc:
            last = exc
            no_route += _no_route(exc)
            mismatches += isinstance(exc, Mismatch)
            if patient and not _worth_asking_again(exc, controller, mismatches):
                tries = i
                break
            if i < tries:
                time.sleep(i * sleep)
    kind = type(last).__name__
    if no_route == tries:
        runner = os.environ.get('RUNNER_NAME') or '?'
        if controller and runner_on_tailnet(controller):
            _error(f"{what}: runner {runner} is on the tailnet but the controller did not answer ({tries} tries, {kind}): "
                   "the controller is down or off the tailnet, not this runner; rerun once `fleet_client_fetch.py probe` "
                   "answers", quiet)
            return CONTROLLER_DOWN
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
    f.add_argument("--tries", type=int, default=0, help=f"default: up to {PATIENT_TRIES} while a controller this runner "
                   "has a route to does not answer, else 1")
    f.add_argument("--timeout", type=float, default=30)
    f.add_argument("--quiet", action="store_true", help="no ::error line (the caller reports its own fallback)")
    f.add_argument("--sleep", type=float, default=5, help="seconds before try 2; try n waits n times this")
    f.add_argument("--public", default="", help="the controller's public route (https://.../github/ci): fetch "
                   "through it with the run's OIDC token when the controller gives no answer")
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
    (a.root / PUBLIC_MARK).unlink(missing_ok=True)
    rc = run(a.tries, a.quiet, "client fetch", lambda: fetch_once(a.root, controller, a.timeout), a.sleep, controller)
    public = a.public.rstrip("/")
    if rc not in (NO_ROUTE, CONTROLLER_DOWN) or not public:
        return rc
    try:
        token = oidc_token(a.timeout)
    except (OSError, ValueError) as exc:
        _error(f"client fetch: no OIDC token for the public route: {type(exc).__name__}", a.quiet)
        return rc
    if not token:
        _error("client fetch: the public route needs the run's OIDC token, and this job has no id-token: write",
               a.quiet)
        return rc
    got = run(a.tries, True, "client fetch (public route)",
              lambda: fetch_once(a.root, controller, a.timeout, public_get(public, token, a.timeout)), a.sleep)
    if got != 0:
        _error(f"client fetch: the controller's public route gave no client either ({a.tries} tries)", a.quiet)
        return rc
    (a.root / PUBLIC_MARK).write_text(public + "\n")
    print(f"::notice title=fleet client::fetched through the controller's public route {public} (runner "
          f"{os.environ.get('RUNNER_NAME') or '?'}): the tailnet controller gave no answer", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
