#!/usr/bin/env python3
"""An available iPhone simulator on this Mac for the CI simulator steps: its UDID on stdout.

The ios steps of ci/steps.toml (the CmuxMobileKit tests and the reliability matrix's phone cells), the
iOS kit workflow's simulator steps and bench, the reliability matrix workflow and billing's StoreKit slot
all take their iPhone from here.

Which runtime: an iPhone on the fleet's pinned runtime build (scripts/ci/ios-sim-runtime-pin.txt, or
CMUX_CI_IOS_SIM_RUNTIME_PREFER), else one on the newest available iOS runtime that has an iPhone.
Before 2026-11-30 every picker took only an iOS 26 runtime, so a fleet Mac whose iPhones were all on
iOS 27 failed the iOS fast verdict at once with "no available iOS 26 iPhone simulator" (cmux#68439,
job 141632063570 on glaeda-20, three attempts), although Xcode 27.2, the fleet's one Xcode, runs both.
Leo: "who cares about 26? we have 27.2 xcode and 27 ios simulators".

Exits 1 with a GitHub error line naming the runtimes it saw when the runner has no iPhone at all.

    udid="$(python3 -I scripts/ci/ios_sim_udid.py)"
"""

from __future__ import annotations

import json
import os
import pathlib
import re
import subprocess
import sys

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
    runtime with an iPhone wins; else the newest iOS runtime with one; within a runtime, the newest-named
    iPhone (the order sorting gives)."""
    pinned = {r.get("identifier") for r in runtimes or [] if r.get("buildversion") in prefer}
    found = []
    for runtime, items in devices.items():
        version = _version(runtime)
        if version is None:
            continue
        for device in items:
            if device.get("name", "").startswith("iPhone") and device.get("isAvailable", True):
                found.append((runtime in pinned, version, device.get("name", ""), device["udid"]))
    return max(found)[3] if found else ""


def main() -> int:
    def simctl(*args: str) -> dict:
        out = subprocess.run(["xcrun", "simctl", "list", *args, "-j"], check=True,
                             capture_output=True, text=True, timeout=120).stdout
        return json.loads(out)

    devices = simctl("devices", "available")["devices"]
    runtimes = simctl("runtimes").get("runtimes", [])
    udid = pick(devices, runtimes, pinned_builds())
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
