#!/usr/bin/env python3
"""An available iPhone simulator on this Mac for the CI simulator steps: its UDID on stdout.

The ios steps of ci/steps.toml (the CmuxMobileKit tests and the reliability matrix's phone cells), the
iOS kit workflow's simulator steps and bench, the reliability matrix workflow and billing's StoreKit slot
all take their iPhone from here.

Which runtime: an iPhone on the fleet's pinned runtime build (scripts/ci/ios-sim-runtime-pin.txt, or
CMUX_CI_IOS_SIM_RUNTIME_PREFER), else one on the newest available iOS runtime that has an iPhone.
Before 2026-11-30 every picker took only an iOS 26 runtime, so a fleet Mac whose iPhones were all on
iOS 27 failed the iOS fast verdict at once with "no available iOS 26 iPhone simulator" (cmux#68439,
job 141632063570, three attempts), although Xcode 27.2, the fleet's one Xcode, runs both.
Leo: "who cares about 26? we have 27.2 xcode and 27 ios simulators".

A runner with an available iOS runtime but no available iPhone on it gets one made (`simctl create`, on the pinned
runtime else the newest, the newest iPhone type the runtime supports), and that one is used. 2026-12-04: step
ios-kit on a fleet Mac's guest user failed with "no available iPhone simulator on this runner (iOS runtimes with devices:
iOS-26-5, iOS-27-0, iOS-27-2)": the runtimes were there, the guest user's device set had no iPhone.

Exits 1 with a GitHub error line naming the runtimes it saw when the runner has no iPhone and none can be made.

    udid="$(python3 -I scripts/ci/ios_sim_udid.py)"
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

PIN_FILE = pathlib.Path(__file__).resolve().parent / "ios-sim-runtime-pin.txt"
PREFER_ENV = "CMUX_CI_IOS_SIM_RUNTIME_PREFER"
_IOS = re.compile(r"\.SimRuntime\.iOS-(\d+)(?:-(\d+))?(?:-(\d+))?$")


def pinned_builds() -> set[str]:
    """Runtime builds to prefer: CMUX_CI_IOS_SIM_RUNTIME_PREFER, else the repo's pin file."""
    raw = os.environ.get(PREFER_ENV, "")
    if not raw.strip() and PIN_FILE.is_file():
        raw = " ".join(line.split("#", 1)[0] for line in PIN_FILE.read_text().splitlines())
    return {b for b in raw.replace(",", " ").split() if b}


def _version(identifier: str) -> tuple[int, ...] | None:
    m = _IOS.search(identifier)
    return tuple(int(x or 0) for x in m.groups()) if m else None


def pick(devices: dict[str, list[dict]], runtimes: list[dict] | None = None, prefer: set[str] = frozenset()) -> str:
    """The UDID of an iPhone in `xcrun simctl list devices available -j`'s devices, or "".

    runtimes (`xcrun simctl list runtimes -j`'s list) maps the prefer builds to runtime identifiers. A pinned
    runtime with an iPhone wins; else the newest iOS runtime with one; within a runtime, an already-booted
    iPhone wins over a shut-down one (avoiding an extra cold boot and duplicate simulator RAM), then the
    newest-named iPhone."""
    pinned = {r.get("identifier") for r in runtimes or [] if r.get("buildversion") in prefer}
    found = []
    for runtime, items in devices.items():
        version = _version(runtime)
        if version is None:
            continue
        for device in items:
            if device.get("name", "").startswith("iPhone") and device.get("isAvailable", True):
                found.append((
                    runtime in pinned,
                    version,
                    device.get("state") == "Booted",
                    device.get("name", ""),
                    device["udid"],
                ))
    return max(found)[4] if found else ""


MADE_NAME = "iPhone (cmux-ci)"  # starts with iPhone, so the next pick on this Mac takes it


def make_target(runtimes: list[dict], prefer: set[str] = frozenset()) -> tuple[str, str] | None:
    """(device type identifier, runtime identifier) for an iPhone to create, or None: an available iOS runtime, the
    pinned build first else the newest, and the first iPhone type it supports (simctl lists them newest first: Xcode
    27.2's iOS 27.2 starts at iPhone 18 Pro and ends at iPhone 11)."""
    found = []
    for r in runtimes:
        version = _version(str(r.get("identifier") or ""))
        if version is None or not r.get("isAvailable", True):
            continue
        phones = [t for t in r.get("supportedDeviceTypes") or []
                  if t.get("productFamily") == "iPhone" and t.get("identifier")]
        if phones:
            found.append((r.get("buildversion") in prefer, version, phones[0]["identifier"], r["identifier"]))
    if not found:
        return None
    best = max(found)
    return best[2], best[3]


def main() -> int:
    def simctl(*args: str) -> dict:
        out = run_bounded(["xcrun", "simctl", "list", *args, "-j"], check=True,
                             capture_output=True, text=True, timeout=120).stdout
        return json.loads(out)

    devices = simctl("devices", "available")["devices"]
    runtimes = simctl("runtimes").get("runtimes", [])
    prefer = pinned_builds()
    udid = pick(devices, runtimes, prefer)
    target = None if udid else make_target(runtimes, prefer)
    if target:
        made = run_bounded(["xcrun", "simctl", "create", MADE_NAME, *target], capture_output=True, text=True,
                           timeout=120, check=False)
        udid = made.stdout.strip() if made.returncode == 0 else ""
        print(f"made {MADE_NAME} {udid or 'failed: ' + made.stderr.strip()[-200:]} ({target[0]}, {target[1]})",
              file=sys.stderr)
    if not udid:
        have = ", ".join(sorted(k.rsplit(".", 1)[-1] for k in devices if _version(k))) or "none"
        print(f"::error::no available iPhone simulator on this runner (iOS runtimes with devices: {have})",
              file=sys.stderr)
        return 1
    print(f"simulator {udid}", file=sys.stderr)
    print(udid)
    return 0


if __name__ == "__main__":
    sys.exit(main())
