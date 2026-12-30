#!/usr/bin/env python3
"""The fleet's iOS simulator pool step by GitHub OIDC, for a runner that is not a tailnet peer.

`cmux-linux` is also served by GCP pool runners (cmux-runner-pool-*) and the Blacksmith Macs that are off the
tailnet: from there the controller (vars.CMUX_FLEET_CONTROLLER) does not answer. Its public listener does, and
takes this one step on the job's own OIDC token (cmuxterm-hq build-fleet/cmd/controller/ios_sim_public.go):

    POST https://gh-events.cmux.com/github/ios-sim    audience cmux-ios-sim, manaflow-ai/cmux only

The repository, commit and run are the token's. The job needs `permissions: id-token: write`.

    ios_sim_public.py probe                        exit 0 and print the simsdk supply (true|false) when the route
                                                   answers; exit 1 when it does not (no token, no route)
    ios_sim_public.py put FILE SHA256              upload one products part for this run's step; print sha256:HEX
    ios_sim_public.py run --products P [--skip B]... --out FILE [--timeout S] [--queue-timeout S] [--total S]
                                                   submit the step, print "step ID", wait, download its result.tgz
                                                   (or the failed result) to FILE, exit with the step's exit code
                                                   (0 pass, 1 tests failed); 3 for no verdict, 4 for a queue timeout

Leo, 2026-11-28: "aren't they on yet? They need to be on, and they need to be serving all of these things."
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402

_ORIG_DEADLINE_REQUEST = deadline_http.request
_ORIG_DEADLINE_STREAM = deadline_http.stream
_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)


def _request(req: urllib.request.Request, timeout: float):
    if deadline_http.request is _ORIG_DEADLINE_REQUEST:
        return _HTTP_POOL.request(req, timeout, raise_errors=True)
    return deadline_http.request(req, timeout, raise_errors=True)


def _stream(req: urllib.request.Request, timeout: float, *, stall: float):
    if deadline_http.stream is _ORIG_DEADLINE_STREAM:
        return _HTTP_POOL.stream(req, timeout, stall=stall, raise_errors=True)
    return deadline_http.stream(req, timeout, stall=stall, raise_errors=True)

AUDIENCE = "cmux-ios-sim"
ROUTE = os.environ.get("CMUX_IOS_SIM_PUBLIC", "https://gh-events.cmux.com/github/ios-sim")
TERMINAL = {"done", "failed", "cancelled"}
# gh-events.cmux.com sits behind Cloudflare, which answers urllib's default User-Agent ("Python-urllib/3.x") with
# 403 "error code: 1010" (a banned client signature). Every pool runner then read the route as down and fell back
# to the owned Mac (run 46240672308, job 141285377954). Each request this client makes sends its own name.
USER_AGENT = "cmux-ios-sim-public"
# The longest one upload or download may take in all (deadline_http.stream); each wait has its own stall bound.
TRANSFER_S = 3600


class Refused(Exception):
    def __init__(self, code: int, text: str):
        super().__init__(f"{code}: {text}")
        self.code = code


def token() -> str:
    url, bearer = os.environ.get("ACTIONS_ID_TOKEN_REQUEST_URL"), os.environ.get("ACTIONS_ID_TOKEN_REQUEST_TOKEN")
    if not url or not bearer:
        raise Refused(0, "no OIDC token: the job needs permissions: id-token: write")
    req = urllib.request.Request(url + ("&" if "?" in url else "?") + urllib.parse.urlencode({"audience": AUDIENCE}),
                                 headers={"Authorization": f"Bearer {bearer}", "User-Agent": USER_AGENT})
    return json.loads(_request(req, 20)[1])["value"]


def call(op: str, tries: int = 4, **body) -> dict:
    """One op, a fresh token each try (tokens are short-lived). Retries a 429, a 503 and a network error."""
    last: Exception | None = None
    for attempt in range(tries):
        try:
            req = urllib.request.Request(ROUTE, data=json.dumps({"op": op, **body}).encode(), method="POST",
                                         headers={"Authorization": f"Bearer {token()}", "Content-Type": "application/json",
                                                  "User-Agent": USER_AGENT})
            return json.loads(_request(req, 30)[1])
        except urllib.error.HTTPError as e:
            text = e.read().decode(errors="replace").strip()
            if e.code not in (429, 502, 503, 504):
                raise Refused(e.code, text) from None
            last = Refused(e.code, text)
            wait = int(e.headers.get("Retry-After") or 10)
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            last, wait = e, 10
        if attempt + 1 < tries:
            time.sleep(min(wait, 60))
    raise last if isinstance(last, Refused) else Refused(0, f"no answer from {ROUTE}: {last}")


def probe() -> int:
    try:
        caps = call("capabilities", tries=2)
    except Refused as e:
        print(f"ios_sim_public: {e}", file=sys.stderr)
        return 1
    print("false" if caps.get("simsdk") is False else "true")
    return 0


def put(path: str, digest: str) -> int:
    key = digest if digest.startswith("sha256:") else "sha256:" + digest
    size = os.path.getsize(path)
    signed = call("put-url", key=key, size=size)
    for attempt in range(3):
        try:
            with open(path, "rb") as f:
                req = urllib.request.Request(signed["url"], data=f, method="PUT",
                                             headers={"User-Agent": USER_AGENT, **signed.get("headers", {}),
                                                      "Content-Length": str(size)})
                # urlopen(timeout=900) was a 900 s bound on each wait: STALL keeps it, and the whole PUT ends by
                # TRANSFER_S, so a server that trickles never holds the job past it.
                with _stream(req, TRANSFER_S, stall=900) as answer:
                    answer.read()
            print(key)
            return 0
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            print(f"ios_sim_public: put {key} try {attempt + 1}: {e}", file=sys.stderr)
            time.sleep(10)
    return 1


def download(url: str, out: str) -> bool:
    for attempt in range(3):
        try:
            req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
            with _stream(req, TRANSFER_S, stall=300) as r, open(out, "wb") as f:
                while chunk := r.read(1 << 20):
                    f.write(chunk)
            return True
        except (urllib.error.URLError, TimeoutError, OSError) as e:
            print(f"ios_sim_public: result download try {attempt + 1}: {e}", file=sys.stderr)
            time.sleep(5)
    return False


def run(a: argparse.Namespace) -> int:
    try:
        sub = call("submit", products=a.products, skips=a.skip)
    except Refused as e:
        print(f"ios_sim_public: submit refused: {e}", file=sys.stderr)
        return 3
    step = sub["step"]
    print(f"step {step} submitted by OIDC ({ROUTE})", flush=True)
    # Each budget counts from the step's latest change into its state: the controller requeues a step whose worker
    # it lost or whose simsdk attempt it retries, and that retry is a fresh run. Counting the run budget from submit
    # gave a requeued step what the lost attempt left: kit run 46252208967 (step 79149d2e31466a8f551a648d) ran 32 s
    # in, was requeued at 1277 s, ran again at 1486 s, and this client gave up at 2400 s while the retry ran; it
    # finished on Linux 6 min later and the job reported no verdict. --total caps the whole wait under the step's
    # timeout-minutes, so a step requeued again still ends here with "no verdict", never a killed job.
    start, state, st = time.monotonic(), sub.get("state", ""), sub
    since = start
    while True:
        if state in TERMINAL:
            break
        now = time.monotonic()
        if now - start > a.total:
            print(f"ios_sim_public: step {step} {state} after {a.total} s in all", file=sys.stderr)
            return 3
        if state == "queued" and now - since > a.queue_timeout:
            print(f"ios_sim_public: step {step} still queued after {a.queue_timeout} s", file=sys.stderr)
            return 4
        if state != "queued" and now - since > a.timeout:
            print(f"ios_sim_public: step {step} {state} for {a.timeout} s", file=sys.stderr)
            return 3
        time.sleep(a.poll)
        try:
            st = call("status", step=step)
        except Refused as e:
            print(f"ios_sim_public: status: {e}", file=sys.stderr)
            continue
        new = st.get("state", "")
        if new != state:
            print(f"step {step}: {new} after {int(time.monotonic() - start)} s", flush=True)
            if (new == "queued") != (state == "queued"):
                since = time.monotonic()
        state = new
    if st.get("error"):
        print(f"step {step}: {st['error']}", file=sys.stderr)
    if st.get("get_url") and not download(st["get_url"], a.out):
        print("ios_sim_public: the result did not download", file=sys.stderr)
    code = st.get("exit_code")
    print(f"step {step} {state}, exit {code if code is not None else 'none'}", flush=True)
    return code if isinstance(code, int) and code in (0, 1) else 3


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    sub = p.add_subparsers(dest="op", required=True)
    sub.add_parser("probe")
    pp = sub.add_parser("put")
    pp.add_argument("file")
    pp.add_argument("sha256")
    pr = sub.add_parser("run")
    pr.add_argument("--products", required=True)
    pr.add_argument("--skip", action="append", default=[])
    pr.add_argument("--out", required=True)
    pr.add_argument("--timeout", type=float, default=2400, help="seconds one run may take, from its latest start")
    pr.add_argument("--queue-timeout", type=float, default=900, help="seconds one queued spell may take")
    pr.add_argument("--total", type=float, default=2880, help="seconds the whole wait may take, requeues included")
    pr.add_argument("--poll", type=float, default=15)
    a = p.parse_args(argv)
    try:
        if a.op == "probe":
            return probe()
        if a.op == "put":
            return put(a.file, a.sha256)
        return run(a)
    except Refused as e:
        print(f"ios_sim_public: {e}", file=sys.stderr)
        return 3 if a.op == "run" else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
