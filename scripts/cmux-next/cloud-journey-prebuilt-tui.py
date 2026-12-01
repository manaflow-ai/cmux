#!/usr/bin/env python3
"""A published Linux cmux-tui for the Cloud journey when its own build fails.

The production journey (.github/workflows/cloud-journey-prod.yml) builds cmux-tui from the journey commit for the
app's part (--preclaim-login, --cmux). When that build failed, the job failed before any machine was made and the
run counted as a red journey: 15 of 33 failed jobs in one day were the build, not Cloud (Leo, 2026-12-01: "normal
cloud working is the gate to launch"). This picks a published build instead, in order:

1. the journey commit's own (files.cmux.com/cmux-tui/<commit>/manifest.json, the `cmux-tui artifacts` workflow);
2. the Cloud machine channel's (files.cmux.com/cmux-tui/channels/cloud-machine.json): the last commit whose build
   passed and that Cloud machines run now.

Every download is checked against the sha256 its manifest names. It prints GitHub step outputs (path=, source=,
commit=) and exits 0, or exits 3 when neither is available: the journey is then not run, never failed or passed.

Usage: cloud-journey-prebuilt-tui.py --commit SHA --dest DIR [--target TRIPLE] [--base URL]
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import platform
import sys
import urllib.error
import urllib.request
from typing import Callable

BASE = "https://files.cmux.com/cmux-tui"
CHANNEL = "channels/cloud-machine.json"
NOT_AVAILABLE = 3

Fetch = Callable[[str], bytes]


def default_target() -> str:
    arch = platform.machine().lower()
    return "aarch64-unknown-linux-musl" if arch in ("aarch64", "arm64") else "x86_64-unknown-linux-musl"


def http_get(url: str) -> bytes:
    req = urllib.request.Request(url, headers={"User-Agent": "cmux-cloud-journey"})
    with urllib.request.urlopen(req, timeout=300) as r:  # noqa: S310 (fixed https origin)
        return r.read()


def commit_candidate(base: str, commit: str, target: str, fetch: Fetch) -> tuple[str, str] | None:
    """The journey commit's own build: (url, sha256), or None when that commit published none."""
    try:
        manifest = json.loads(fetch(f"{base}/{commit}/manifest.json"))
    except (urllib.error.URLError, ValueError, OSError):
        return None
    name = f"cmux-tui-{target}"
    sha = (manifest.get("binaries") or {}).get(name, "")
    if manifest.get("commit") != commit or not isinstance(sha, str) or len(sha) != 64:
        return None
    return f"{base}/{commit}/{name}", sha


def channel_candidate(base: str, target: str, fetch: Fetch) -> tuple[str, str, str] | None:
    """The Cloud machine channel's build: (url, sha256, commit), or None when it does not read."""
    try:
        signed = json.loads(fetch(f"{base}/{CHANNEL}"))
        payload = json.loads(base64.b64decode(signed["payload"]))
        entry = payload["targets"][target]["cmux-tui"]
        url, sha, commit = entry["url"], entry["sha256"], payload["commit"]
    except (urllib.error.URLError, ValueError, OSError, KeyError, TypeError):
        return None
    if not (isinstance(url, str) and url.startswith(f"{base}/") and isinstance(sha, str) and len(sha) == 64):
        return None
    return url, sha, str(commit)


def pick(commit: str, dest: str, target: str, base: str = BASE, fetch: Fetch = http_get, log=print) -> dict[str, str] | None:
    """Download and verify the first available build; its step outputs, or None."""
    tried: list[str] = []
    own = commit_candidate(base, commit, target, fetch)
    candidates: list[tuple[str, str, str, str]] = []
    if own:
        candidates.append((own[0], own[1], commit, "commit"))
    else:
        tried.append(f"no published build for {commit[:12]}")
    channel = channel_candidate(base, target, fetch)
    if channel:
        candidates.append((channel[0], channel[1], channel[2], "last-green"))
    else:
        tried.append("the Cloud machine channel did not read")
    for url, sha, at, source in candidates:
        try:
            blob = fetch(url)
        except (urllib.error.URLError, OSError) as e:
            tried.append(f"{source} {at[:12]}: download failed ({e})")
            continue
        got = hashlib.sha256(blob).hexdigest()
        if got != sha:
            tried.append(f"{source} {at[:12]}: sha256 {got[:12]} is not the manifest's {sha[:12]}")
            continue
        os.makedirs(dest, exist_ok=True)
        out = os.path.join(dest, "cmux-tui")
        with open(out, "wb") as f:
            f.write(blob)
        os.chmod(out, 0o755)
        for line in tried:
            log(f"prebuilt cmux-tui: {line}", file=sys.stderr)
        return {"path": out, "source": source, "commit": at}
    for line in tried:
        log(f"prebuilt cmux-tui: {line}", file=sys.stderr)
    return None


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--commit", required=True)
    ap.add_argument("--dest", required=True)
    ap.add_argument("--target", default=default_target())
    ap.add_argument("--base", default=BASE)
    a = ap.parse_args(argv)
    if len(a.commit) != 40 or any(c not in "0123456789abcdef" for c in a.commit):
        print(f"--commit is not a 40-hex commit: {a.commit[:60]!r}", file=sys.stderr)
        return 64
    got = pick(a.commit, a.dest, a.target, a.base.rstrip("/"))
    if got is None:
        return NOT_AVAILABLE
    for k, v in got.items():
        print(f"{k}={v}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
