#!/usr/bin/env python3
"""Pick the iOS simulator runtime and iPhone for scripts/ci/cmux-next-ios-sim.sh and the iOS workflows.

Reads `xcrun simctl list -j runtimes devicetypes` on stdin and prints
"RUNTIME_IDENTIFIER DEVICE_TYPE_IDENTIFIER", or only the runtime identifier
with --runtime-only (for callers that rank their own devices).

CMUX_CI_IOS_SIM_RUNTIME names the runtime builds the fleet declares (simctl
buildversion, e.g. 23F77; space or comma separated). The build fleet's
controller sets it on every simulator step from its one declaration (HQ
build-fleet/mini-fleet.json defaults.ios_simulator.runtimes, which
sim-slots.json is checked against), so the step runs the same runtime on an
owned Mac and on a Blacksmith macOS overflow runner. With it set, only those
builds are candidates, and a host that has none of them fails here with the
builds it has, before anything is built. A Blacksmith image with both iOS 26.5
(23F77) and iOS 27.0 ran 27.0 before this (2026-10-29), because the newest
available runtime won. A step that asks for iOS 27 by label (HQ sim-slots.json
opt_in_runtimes, `--label ios27`) gets that build here instead.

--prefer-pin (the iOS workflows, 2026-11-17): with CMUX_CI_IOS_SIM_RUNTIME
unset, prefer the builds in CMUX_CI_IOS_SIM_RUNTIME_PREFER, else in
scripts/ci/ios-sim-runtime-pin.txt, and take the newest available runtime only
when none of them is installed (a GitHub-hosted or Blacksmith image without the
pin keeps working). Owned minis now carry iOS 27.0 (24A434) beside the pin, and
Xcode 26.6 runs it, so "the newest" there moved a run to iOS 27.

Neither set: the newest available iOS runtime, as before.

A runtime simctl lists as available whose bundlePath or runtimeRoot is not on disk is skipped, with a line on
stderr, and the next newest usable one is taken (2026-12-09, PagedList stress run 48321822344: a fleet host listed
iOS 27.2 (24B8117) as available, but its cryptex was not mounted for the job user, so `simctl create` failed three
times with "runtime path not found" and all 24 cases measured nothing). A listing without those fields (an older
Xcode) is believed as before.

--probe (the same day): a listed runtime whose files are there can still refuse a device. On an AWS Mac with SIP
enabled, iOS 27.2 is a mounted cryptex, yet `simctl create` on it from the job user's Background launchd domain fails
with "runtime path not found" while iOS 26.5 (a disk image) works (cmuxterm-hq REPAIR.md). With --probe the chosen
runtime and device type are created once in a scratch device set; a runtime that refuses is logged, dropped, and the
pick runs again on the rest, so the step fails only when no runtime on the host can make the device.

The iPhone is the first of PHONES the runtime supports, unless the step names one:
`--device NAME` (the step's device= argument) picks that iPhone type and nothing else, on the newest
candidate runtime that has it (2026-12-01: a host's newest iOS 27.2 runtime listed only iPhone Duo). The one
other families it takes are the iPad mini: its window (744 x 1133 pt) stands in for an unfolded
foldable iPhone's nearly square screen, which the app's Debug build lays out for (cmuxterm-hq
docs/design/ios-foldable.md); and the iPads App Review judges the app on (IPAD_REVIEW: the iPad Air
11-inch (M3) of the 2026-12-03 rejection and the 13-inch ones, IPAD_13, the same list as
ios-review-gate.yml's iPad leg, cmux-next-ios/scripts/app_review_pick_simulator.py), which
cmux-next-ios-sim.sh builds iPhone-only for, as that leg does. `--device ipad-13` takes the first of
IPAD_13 the runtime has, `--device ipad-air-11` the iPad Air 11-inch (M3) (fleet step arguments hold no
parentheses). No other iPad. NAME
is the device type's name ("iPhone 16e"), the same with commas for spaces ("iPhone,16e",
since fleet step arguments hold no spaces), or its identifier's last part
("iPhone-SE-3rd-generation", for names with parentheses). A name the runtime does not
support fails with the iPhone types it has; there is no fallback to another device.
`--with-name` adds the chosen device type's name as a third field (it may hold spaces, so
it comes last).
`--phone-class appstore-6.9` picks the 6.9" iPhone App Store Connect requires
screenshots of (iPhone 17 Pro Max, else 16 Pro Max) and never another phone,
since a screenshot of any other size is refused there.
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ENV = "CMUX_CI_IOS_SIM_RUNTIME"
PREFER_ENV = "CMUX_CI_IOS_SIM_RUNTIME_PREFER"
PIN_FILE = pathlib.Path(__file__).resolve().parent / "ios-sim-runtime-pin.txt"
BUILD = re.compile(r"^[0-9]{2}[A-Z][0-9]{1,5}[a-z]?$")
PHONES = ("iPhone 17 Pro", "iPhone 17", "iPhone 16 Pro")
# iPhone device types with two displays: never the default.
TWO_DISPLAY = ("iPhone Duo",)
# App Store Connect's 6.9" iPhone display: 1320x2868 (17 Pro Max) or 1290x2796 (16 Pro Max).
APPSTORE_69 = ("iPhone 17 Pro Max", "iPhone 16 Pro Max")


def version_key(runtime):
    return [int(x) if x.isdigit() else 0 for x in str(runtime.get("version", "0")).split(".")]


# App Review's iPads (app_review_pick_simulator.py PREFERRED["ipad"], in its order): the iPad Air
# 11-inch (M3) App Review rejected 1.0.0 on (2026-12-03), and the 13-inch ones (2026-11-07).
IPAD_AIR_11 = "iPad Air 11-inch (M3)"
IPAD_AIR_11_ALIAS = "ipad-air-11"
IPAD_13 = ("iPad Pro 13-inch (M5)", "iPad Pro 13-inch (M4)", "iPad Air 13-inch (M3)")
IPAD_13_ALIAS = "ipad-13"
IPAD_REVIEW = (IPAD_AIR_11,) + IPAD_13
# Device families a step may name: every iPhone, the iPad mini (an unfolded foldable's stand-in) and
# the iPads App Review uses.
FAMILIES = ("iPhone", "iPad mini") + IPAD_REVIEW


def find_device(types, want):
    """The device type identifier and name for want among types ({name: identifier}), or raise SystemExit."""
    if want.lower() == IPAD_AIR_11_ALIAS:
        if IPAD_AIR_11 in types:
            return types[IPAD_AIR_11], IPAD_AIR_11
        raise SystemExit(
            f"cmux-next-ios-sim.sh: device={want}: this runtime has no {IPAD_AIR_11}; "
            f"available iPad types: {', '.join(sorted(k for k in types if k.startswith('iPad'))) or 'none'}"
        )
    if want.lower() == IPAD_13_ALIAS:
        for name in IPAD_13:
            if name in types:
                return types[name], name
        raise SystemExit(
            f"cmux-next-ios-sim.sh: device={want}: this runtime has none of {', '.join(IPAD_13)}; "
            f"available iPad types: {', '.join(sorted(k for k in types if k.startswith('iPad'))) or 'none'}"
        )
    spaced = want.replace(",", " ").strip()
    types = {k: v for k, v in types.items() if k.startswith(FAMILIES)}
    for name, ident in types.items():
        if want in (name, ident, ident.rsplit(".", 1)[-1]) or spaced == name:
            return ident, name
    phones = sorted(types)
    raise SystemExit(
        f"cmux-next-ios-sim.sh: device={want}: this runtime has no such iPhone, iPad mini or App Review iPad device type; "
        f"available iPhone types: {', '.join(phones) or 'none'}"
    )


def has_device(runtime, want):
    """Whether runtime supports the device a step names (find_device's match), without failing."""
    names = {t["name"]: t["identifier"] for t in runtime.get("supportedDeviceTypes", []) if "name" in t and "identifier" in t}
    try:
        find_device(names, want)
    except SystemExit:
        return False
    return True


def missing_paths(runtime, exists=os.path.exists):
    """The bundlePath / runtimeRoot values simctl lists for runtime that are not on disk (none when it lists neither)."""
    return [runtime[k] for k in ("bundlePath", "runtimeRoot") if runtime.get(k) and not exists(runtime[k])]


def usable(runtimes, exists=os.path.exists, log=sys.stderr):
    """runtimes without the ones whose files are gone, each skipped one named on log."""
    keep = []
    for r in runtimes:
        gone = missing_paths(r, exists)
        if gone:
            print(
                f"ios_sim_runtime.py: skipping {r.get('name', r.get('identifier'))} ({r.get('buildversion')}): "
                f"simctl lists it as available but {gone[0]} is not on disk",
                file=log,
            )
            continue
        keep.append(r)
    return keep


def pick_runtime(listing, declared, prefer=(), device=None, exists=os.path.exists):
    """The runtime dict, or raise SystemExit with the reason.

    device: the newest of the candidates that has that device type, when one has it (a host's newest
    runtime is not always one with the phone: iOS 27.2's iPhone19,4 runtime lists only the two-display
    iPhone Duo, PagedList stress runs 46535783801 and 46535461726). With a declaration, only declared
    builds; without one, a preferred build first, then any. A runtime whose files are gone is never a
    candidate (usable)."""
    listed = [r for r in listing.get("runtimes", []) if r.get("isAvailable") and r.get("platform") == "iOS"]
    runtimes = usable(listed, exists)
    if declared:
        candidates = [r for r in runtimes if r.get("buildversion") in declared]
        if not candidates:
            have = ", ".join(f"{r.get('name', r.get('identifier'))} ({r.get('buildversion')})" for r in runtimes) or "none"
            gone = [r for r in listed if r not in runtimes and r.get("buildversion") in declared]
            why = " (listed, but its files are not on disk)" if gone else ""
            raise SystemExit(
                f"cmux-next-ios-sim.sh: the declared iOS simulator runtime {' or '.join(declared)} ({ENV}) "
                f"is not available on this host{why}; available iOS runtimes: {have}"
            )
    else:
        candidates = [r for r in runtimes if r.get("buildversion") in prefer] or runtimes
    if not candidates:
        why = f" ({len(listed)} listed, none with its files on disk)" if listed else ""
        raise SystemExit(f"cmux-next-ios-sim.sh: no available iOS simulator runtime on this host{why}")
    if device:
        pool = candidates if declared else candidates + [r for r in runtimes if r not in candidates]
        with_device = [r for r in candidates if has_device(r, device)] or [r for r in pool if has_device(r, device)]
        candidates = with_device or candidates
    return max(candidates, key=version_key)


def probe_create(runtime_id, device_type, timeout=120):
    """'' when `simctl create` makes device_type on runtime_id in a scratch device set, else why it did not."""
    scratch = tempfile.mkdtemp(prefix="cmux-sim-probe-")
    try:
        try:
            out = run_bounded(
                ["xcrun", "simctl", "--set", scratch, "create", "cmux-runtime-probe", device_type, runtime_id],
                capture_output=True, text=True, timeout=timeout,
            )
        except (OSError, subprocess.TimeoutExpired) as e:
            return f"simctl create did not finish: {e}"
        if out.returncode == 0:
            run_bounded(["xcrun", "simctl", "--set", scratch, "delete", "all"], capture_output=True, timeout=timeout)
            return ""
        lines = [l.strip() for l in (out.stderr or out.stdout).splitlines() if l.strip()]
        return f"simctl create exited {out.returncode}: " + " / ".join(lines[-3:])
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


def select(listing, declared, device=None, prefer=(), phones=PHONES, exact=False, probe=None, log=sys.stderr):
    """(runtime identifier, device type identifier, device type name), or raise SystemExit with the reason.

    exact: only a phone in `phones`, no fallback to another iPhone.
    probe: probe_create or a double; a runtime it refuses is dropped and the pick runs again on the rest."""
    if not probe:
        return select_once(listing, declared, device, prefer, phones, exact)
    listing = dict(listing, runtimes=list(listing.get("runtimes", [])))
    refused = []
    while True:
        try:
            runtime_id, ident, name = select_once(listing, declared, device, prefer, phones, exact)
        except SystemExit as e:
            if refused:
                raise SystemExit(f"{e} (refused by simctl create: {'; '.join(refused)})")
            raise
        why = probe(runtime_id, ident)
        if not why:
            return runtime_id, ident, name
        runtime = next(r for r in listing["runtimes"] if r.get("identifier") == runtime_id)
        label = f"{runtime.get('name', runtime_id)} ({runtime.get('buildversion')})"
        print(f"ios_sim_runtime.py: skipping {label}: {name} cannot be created on it here: {why}", file=log)
        refused.append(label)
        listing["runtimes"] = [r for r in listing["runtimes"] if r is not runtime]


def select_once(listing, declared, device=None, prefer=(), phones=PHONES, exact=False):
    runtime = pick_runtime(listing, declared, prefer, device)
    names = {t["name"]: t["identifier"] for t in runtime.get("supportedDeviceTypes", []) if "name" in t and "identifier" in t}
    if device:
        ident, name = find_device(names, device)
        return runtime["identifier"], ident, name
    for want in phones:
        if want in names:
            return runtime["identifier"], names[want], want
    if exact:
        raise SystemExit(
            f"cmux-next-ios-sim.sh: iOS runtime {runtime.get('buildversion')} supports none of {', '.join(phones)}"
        )
    phones = [k for k in names if k.startswith("iPhone")]
    # The fallback is a one-screen phone: a newer runtime lists a two-display foldable (iPhone Duo)
    # last, whose screenshots and recordings need --display and whose layout is its own leg
    # (device=iPhone,Duo). It is the fallback only when the runtime has no other iPhone.
    phones = [k for k in phones if k not in TWO_DISPLAY] or phones
    if not phones:
        raise SystemExit(f"cmux-next-ios-sim.sh: iOS runtime {runtime.get('buildversion')} supports no iPhone device type")
    return runtime["identifier"], names[phones[-1]], phones[-1]


def declared_builds(value, name=ENV):
    builds = [b for b in re.split(r"[\s,]+", value.strip()) if b]
    for b in builds:
        if not BUILD.match(b):
            raise SystemExit(f"cmux-next-ios-sim.sh: {name} wants simulator runtime builds such as 23F77, got '{b}'")
    return builds


def pinned_builds():
    """The prefer list: CMUX_CI_IOS_SIM_RUNTIME_PREFER, else the repo's pin file."""
    if os.environ.get(PREFER_ENV, "").strip():
        return declared_builds(os.environ[PREFER_ENV], PREFER_ENV)
    lines = [line.split("#", 1)[0] for line in PIN_FILE.read_text().splitlines()]
    return declared_builds(" ".join(lines), PIN_FILE.name)


def main(argv):
    device, with_name, prefer_pin, runtime_only, appstore, probe = None, False, False, False, False, None
    args = list(argv)
    while args:
        arg = args.pop(0)
        if arg == "--device" and args and args[0].strip():
            device = args.pop(0).strip()
        elif arg == "--with-name":
            with_name = True
        elif arg == "--prefer-pin":
            prefer_pin = True
        elif arg == "--probe":
            probe = probe_create
        elif arg == "--runtime-only":
            runtime_only = True
        elif arg == "--phone-class" and args and args[0] == "appstore-6.9":
            args.pop(0)
            appstore = True
        else:
            raise SystemExit(
                "ios_sim_runtime.py: takes --device NAME, --with-name, --prefer-pin, --probe, --runtime-only and "
                f"--phone-class appstore-6.9, got '{arg}'"
            )
    if appstore and device:
        raise SystemExit("ios_sim_runtime.py: --phone-class appstore-6.9 picks the device; drop --device")
    declared = declared_builds(os.environ.get(ENV, ""))
    prefer = pinned_builds() if prefer_pin else ()
    listing = json.load(sys.stdin)
    if runtime_only and probe:
        raise SystemExit("ios_sim_runtime.py: --probe creates a device, so it needs the device pick; drop --runtime-only")
    if runtime_only:
        print(pick_runtime(listing, declared, prefer)["identifier"])
        return
    if appstore:
        runtime, ident, name = select(listing, declared, prefer=prefer, phones=APPSTORE_69, exact=True, probe=probe)
    else:
        runtime, ident, name = select(listing, declared, device, prefer, probe=probe)
    fields = [runtime, ident] + ([name] if with_name else [])
    print(*fields)


if __name__ == "__main__":
    main(sys.argv[1:])
