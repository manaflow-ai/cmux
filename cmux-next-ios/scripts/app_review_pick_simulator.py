#!/usr/bin/env python3
"""Pick (or create) and clean up the simulator for one App Review gate device family.

  iphone  the largest current iPhone (a Pro Max is regular width in
          landscape, so rotation exercises the compact/regular change)
  ipad    the iPad Air 11-inch (M3) App Review rejected 1.0.0 on (2026-12-03), else a
          13-inch iPad, the device App Review used for the 2026-11-07 run
  duo     iPhone Duo, the foldable, when the image has a runtime for it

Exit 3 when the family has no device type or runtime on this machine.

  app_review_pick_simulator.py --family ipad --print-udid
  app_review_pick_simulator.py --family iphone --print-destination
  app_review_pick_simulator.py --cleanup-udid UDID --reap-stale
"""

from __future__ import annotations

import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

PREFERRED = {
    "iphone": ["iPhone 17 Pro Max", "iPhone 16 Pro Max", "iPhone 17 Pro", "iPhone 17", "iPhone 16"],
    "ipad": ["iPad Air 11-inch (M3)", "iPad Pro 13-inch (M5)", "iPad Pro 13-inch (M4)", "iPad Air 13-inch (M3)"],
    "duo": ["iPhone Duo"],
}

CREATED_PREFIX = "cmux review gate "
# Safely above ios-review-gate.yml's timeout-minutes: 120 so an active job is never reaped.
DEFAULT_STALE_SECONDS = 9000.0
ACTIVE_PROC_MARKERS = ("xcodebuild", "simctl", "xctest")
UDID_RE = re.compile(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")


def simctl(*args: str) -> dict:
    return json.loads(subprocess.check_output(["xcrun", "simctl", "list", *args, "-j"], text=True))


PIN_FILE = Path(__file__).resolve().parents[2] / "scripts/ci/ios-sim-runtime-pin.txt"


def pinned_builds() -> set[str]:
    """The fleet's pinned runtime builds (scripts/ci/ios-sim-runtime-pin.txt); empty when unreadable."""
    try:
        return {line.split("#", 1)[0].strip() for line in PIN_FILE.read_text().splitlines()} - {""}
    except OSError:
        return set()


def version(runtime: dict) -> tuple[int, ...]:
    return tuple(int(x) for x in str(runtime.get("version", "0")).split(".") if x.isdigit())


def order(runtimes: list[dict]) -> list[dict]:
    """The pinned runtimes first, then newest first: a host with iOS 27 beside the pin keeps to the pin."""
    pinned = pinned_builds()
    return sorted(runtimes, key=lambda r: (r.get("buildversion") in pinned, version(r)), reverse=True)


def parse_created_run_id(name: str) -> str | None:
    if not name.startswith(CREATED_PREFIX):
        return None
    rest = name[len(CREATED_PREFIX):].strip()
    if not rest:
        return None
    return rest.split(" ", 1)[0]


def device_age_seconds(device: dict, now: float) -> float | None:
    last_used = device.get("lastUsedAt")
    if isinstance(last_used, str) and last_used.strip():
        raw = last_used.strip()
        if raw.endswith("Z"):
            raw = raw[:-1] + "+00:00"
        try:
            dt = datetime.fromisoformat(raw)
            if dt.tzinfo is None:
                dt = dt.replace(tzinfo=timezone.utc)
            return max(0.0, now - dt.timestamp())
        except ValueError:
            pass
    data_path = device.get("dataPath")
    if isinstance(data_path, str) and data_path:
        base = Path(data_path)
        for candidate in (base.parent / "device.plist", base):
            try:
                return max(0.0, now - candidate.stat().st_mtime)
            except OSError:
                continue
    return None


def active_udids_in_use(ps_output: str | None = None) -> set[str]:
    if ps_output is None:
        try:
            done = subprocess.run(
                ["ps", "-u", str(os.getuid()), "-o", "args="],
                capture_output=True,
                text=True,
                check=False,
            )
            ps_output = done.stdout if done.returncode == 0 else ""
        except OSError:
            ps_output = ""
    in_use: set[str] = set()
    for line in ps_output.splitlines():
        if "app_review_pick_simulator.py" in line:
            continue
        low = line.lower()
        if not any(marker in low for marker in ACTIVE_PROC_MARKERS):
            continue
        for udid in UDID_RE.findall(line):
            in_use.add(udid.upper())
    return in_use


def _simctl_best_effort(*args: str) -> None:
    try:
        subprocess.run(["xcrun", "simctl", *args], capture_output=True, text=True, check=False)
    except OSError:
        pass


def cleanup_udid(udid: str) -> bool:
    """Shut down UDID and delete it if (and only if) it is a `cmux review gate ...` simulator.

    Returns True when a created review-gate simulator was deleted.
    """
    if not udid:
        return False
    _simctl_best_effort("shutdown", udid)
    try:
        devices = simctl("devices").get("devices", {})
    except (OSError, ValueError, subprocess.CalledProcessError):
        return False
    for runtime_devices in devices.values():
        for device in runtime_devices:
            if device.get("udid") != udid:
                continue
            name = str(device.get("name", ""))
            if name.startswith(CREATED_PREFIX):
                _simctl_best_effort("delete", udid)
                print(f"cleaned up review-gate simulator: {name} ({udid})", file=sys.stderr)
                return True
            return False
    return False


def reap_stale(
    stale_seconds: float = DEFAULT_STALE_SECONDS,
    current_run_id: str | None = None,
    now: float | None = None,
    ps_output: str | None = None,
) -> list[str]:
    """Shut down and delete orphaned `cmux review gate *` simulators from dead/prior runs."""
    now_ts = time.time() if now is None else now
    run_id_now = os.environ.get("GITHUB_RUN_ID", "") if current_run_id is None else current_run_id
    try:
        devices = simctl("devices").get("devices", {})
    except (OSError, ValueError, subprocess.CalledProcessError):
        return []
    in_use = active_udids_in_use(ps_output=ps_output)
    reaped: list[str] = []
    for runtime_devices in devices.values():
        for device in runtime_devices:
            name = str(device.get("name", ""))
            run_id = parse_created_run_id(name)
            if run_id is None:
                continue
            if run_id_now and run_id == run_id_now:
                continue
            udid = str(device.get("udid", ""))
            if not udid or udid.upper() in in_use:
                continue
            age = device_age_seconds(device, now_ts)
            if age is None:
                if device.get("isAvailable", True):
                    continue
            elif age < stale_seconds:
                continue
            _simctl_best_effort("shutdown", udid)
            _simctl_best_effort("delete", udid)
            age_desc = "unavailable" if age is None else f"{int(age)}s"
            print(
                f"reaped stale review-gate simulator: {name} ({udid}, state={device.get('state')}, age={age_desc})",
                file=sys.stderr,
            )
            reaped.append(udid)
    return reaped


def pick(family: str) -> str:
    names = PREFERRED[family]
    runtimes = [
        r for r in simctl("runtimes")["runtimes"]
        if r.get("isAvailable", True) and r.get("platform", "iOS") == "iOS"
    ]
    ordered = order(runtimes)
    devices = simctl("devices", "available")["devices"]
    for name in names:
        for runtime in ordered:
            for device in devices.get(runtime["identifier"], []):
                if device.get("name") == name and device.get("isAvailable", True):
                    return device["udid"]
    # Reuse a simulator already created for this run before creating a duplicate.
    run_id = os.environ.get("GITHUB_RUN_ID", "")
    if run_id:
        for name in names:
            wanted = f"{CREATED_PREFIX}{run_id} {name}"
            for runtime in ordered:
                for device in devices.get(runtime["identifier"], []):
                    if device.get("name") == wanted and device.get("isAvailable", True):
                        return device["udid"]
    device_types = {d["name"]: d for d in simctl("devicetypes")["devicetypes"]}
    for name in names:
        dtype = device_types.get(name)
        if not dtype:
            continue
        for runtime in ordered:
            supported = {d["identifier"] for d in runtime.get("supportedDeviceTypes", [])}
            if supported and dtype["identifier"] not in supported:
                continue
            created = f"{CREATED_PREFIX}{run_id or 'local'} {name}"
            return subprocess.check_output(
                ["xcrun", "simctl", "create", created, dtype["identifier"], runtime["identifier"]], text=True
            ).strip()
    raise SystemExit(3)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--family", choices=sorted(PREFERRED))
    out = parser.add_mutually_exclusive_group()
    out.add_argument("--print-udid", action="store_true")
    out.add_argument("--print-destination", action="store_true")
    parser.add_argument("--cleanup-udid", default="", help="Shut down UDID and delete it if created by review gate.")
    parser.add_argument("--reap-stale", action="store_true", help="Shut down and delete stale review-gate simulators.")
    parser.add_argument("--stale-seconds", type=float, default=DEFAULT_STALE_SECONDS)
    args = parser.parse_args(argv)
    did_action = False
    if args.cleanup_udid:
        cleanup_udid(args.cleanup_udid)
        did_action = True
    if args.reap_stale:
        reap_stale(stale_seconds=args.stale_seconds)
        did_action = True
    if args.family:
        if not (args.print_udid or args.print_destination):
            parser.error("--family requires --print-udid or --print-destination")
        udid = pick(args.family)
        print(udid if args.print_udid else f"platform=iOS Simulator,id={udid}")
        return 0
    if not did_action:
        parser.error("specify --family with --print-udid/--print-destination, or --cleanup-udid/--reap-stale")
    return 0


if __name__ == "__main__":
    sys.exit(main())
