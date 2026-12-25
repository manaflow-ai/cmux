#!/usr/bin/env python3
"""ios-live's phones are iPhone 17 Pros on the newest iOS runtime, and tap/tree/type reach them in their own set.

2026-12-06: every pair phone (cmux25, 27, 28, 29, 12s, 13s) was an iPhone 11 Pro: host.sh ensure_device took the last
iPhone "Pro" (not Max) of `simctl list devicetypes`, a list that runs newest first. Aziz's proofs run on an iPhone 17
Pro (~/.cmux/ios-next/VERIFY-RULES.md). And `ios-live pair tap|tree` answered "No simulator with UDID" on every pair:
AXe reads only CoreSimulator's default device set, and a slot's or pair's phone lives in its own (`simctl --set`).

This runs host.sh's own functions (device_pick, ensure_device, sim_create, simctl) and host.sh itself (tap, tree,
type) against a fake `xcrun` that keeps a device set in a JSON file, with listings taken from cmux29 and cmux12s:
  - device_pick: the iPhone 17 Pro on the newest runtime that has one; an older runtime when the newest lacks it (said
    on stderr); the newest runtime's last one-screen iPhone when none has it (said); rc 3 with no iOS runtime;
  - ensure_device --model (the build paths) deletes the set's unavailable devices and makes a phone of another model
    or runtime again as the iPhone 17 Pro on the newest runtime; a phone that already is one is kept;
  - plain ensure_device (shot, tap, tree, the hold) keeps the phone as it is and deletes nothing;
  - tap X Y, tap --label TEXT, tree and type run the device-set AXe with AXE_DEVICE_SET = the slot's or pair's set
    and devset.dylib inserted, on that set's phone;
  - keep_pair_runtimes (pair-up, pair-start) sets glaeda-disk's pressure_sim_runtimes false in the host's disk policy,
    keeping its other keys: glaeda-disk's pressure pass deleted the runtime under running pairs (cmux29 2026-12-06, iOS
    27.2 at 22:16Z and 27.0 at 00:41Z) because it reads only the default device set, where no pair phone is booted.
"""
from __future__ import annotations

import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"
HOST_TEXT = HOST_SH.read_text()


def runtime(version: str, build: str, phones: list[str]) -> dict:
    ident = "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")
    return {
        "platform": "iOS", "isAvailable": True, "version": version, "buildversion": build,
        "name": f"iOS {version}", "identifier": ident,
        "supportedDeviceTypes": [
            {"name": p, "identifier": "com.apple.CoreSimulator.SimDeviceType." + p.replace(" ", "-")} for p in phones
        ],
    }


# The order simctl lists them in (newest first), as cmux29 and cmux12s did on 2026-12-07.
PHONES = ["iPhone 17 Pro", "iPhone 17 Pro Max", "iPhone Air", "iPhone 17", "iPhone 16e", "iPhone 16 Pro",
          "iPhone 12 mini", "iPhone 11 Pro", "iPhone 11 Pro Max", "iPhone 11"]
DEFAULT_RUNTIMES = {"runtimes": [runtime("26.5", "23F77", PHONES), runtime("27.0", "24A434", PHONES),
                       runtime("27.2", "24B8117", PHONES)]}
CMUX12S = {"runtimes": [runtime("26.5", "23F77", PHONES), runtime("27.0", "24A434", PHONES)]}
NEWEST_DUO_ONLY = {"runtimes": [runtime("27.0", "24A434", PHONES), runtime("27.2", "24B8117a", ["iPhone Duo"])]}
NO_17_PRO = {"runtimes": [runtime("27.0", "24A434", ["iPhone 16 Pro", "iPhone 12", "iPhone Duo"])]}
NO_IOS = {"runtimes": [dict(runtime("27.0", "24A434", PHONES), platform="watchOS")]}
RT = "com.apple.CoreSimulator.SimRuntime.iOS-"
DT = "com.apple.CoreSimulator.SimDeviceType."

# `xcrun simctl [--set DIR] ...`: runtimes from FAKE_RUNTIMES, the set's devices in FAKE_DEVICES (JSON), every call
# logged to FAKE_CALLS. `simctl list devices` (text) says each device is Booted, so no boot is attempted.
FAKE_XCRUN = r'''#!/usr/bin/env python3
import json, os, sys, uuid
args = sys.argv[1:]
open(os.environ["FAKE_CALLS"], "a").write(" ".join(args) + "\n")
assert args[0] == "simctl", args
args = args[1:]
if args[:1] == ["--set"]:
    args = args[2:]
path = os.environ["FAKE_DEVICES"]
devs = json.load(open(path))
def save(): json.dump(devs, open(path, "w"))
if args[:3] == ["list", "-j", "runtimes"]:
    print(open(os.environ["FAKE_RUNTIMES"]).read())
elif args[:3] == ["list", "devices", "-j"] and os.environ.get("FAKE_LIST_FAIL"):
    sys.exit("An error was encountered processing the command (domain=NSPOSIXErrorDomain, code=60)")
elif args[:3] == ["list", "devices", "-j"]:
    out = {}
    for d in devs:
        out.setdefault(d["runtime"], []).append({"name": d["name"], "udid": d["udid"], "isAvailable": d["available"],
                                                 "deviceTypeIdentifier": d["type"], "state": d.get("state", "Booted")})
    print(json.dumps({"devices": out}))
elif args[:2] == ["list", "devices"]:
    for d in devs:
        print("    %s (%s) (%s)" % (d["name"], d["udid"], d.get("state", "Booted")))
elif args[:2] == ["delete", "unavailable"]:
    devs[:] = [d for d in devs if d["available"]]; save()
elif args[:1] == ["delete"]:
    devs[:] = [d for d in devs if d["udid"] != args[1]]; save()
elif args[:1] == ["create"]:
    u = str(uuid.uuid4()).upper()
    devs.append({"name": args[1], "udid": u, "type": args[2], "runtime": args[3], "available": True}); save()
    print(u)
'''

# The device-set AXe: says which set and library it runs with, and its arguments.
FAKE_AXE = r'''#!/usr/bin/env bash
echo "AXE_DEVICE_SET=$AXE_DEVICE_SET"
echo "DYLD_INSERT_LIBRARIES=$DYLD_INSERT_LIBRARIES"
echo "ARGS=$*"
'''


def fn(text: str, name: str) -> str:
    match = re.search(rf"^{name}\(\) \{{\n.*?^\}}\n", text, re.S | re.M)
    assert match, f"host.sh has no {name}"
    return match.group(0)


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _run_parallel(runner, names: tuple[str, ...]) -> dict[str, object]:
    workers = min(_usable_cpus(), len(names), 8)
    if workers >= 2:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            return dict(pool.map(runner, names))
    return dict(runner(name) for name in names)


_MODEL_LINE = re.search(r"^device_model=.*$", HOST_TEXT, re.M).group(0)
_SIMCTL_LINE = re.search(r"^simctl\(\) \{.*\}$", HOST_TEXT, re.M).group(0)
_DEVICE_PICK_SCRIPT = (_MODEL_LINE + "\npick_xcode() { :; }\nbounded() { shift; \"$@\"; }\n"
                       + fn(HOST_TEXT, "device_pick") + "device_pick\n")
_ENSURE_FUNCS = "\n".join([_SIMCTL_LINE, fn(HOST_TEXT, "sim_create"), fn(HOST_TEXT, "device_pick"),
                           fn(HOST_TEXT, "ensure_device")])
_KEEP_PAIR_RUNTIMES_SRC = fn(HOST_TEXT, "keep_pair_runtimes")


class Fixture(unittest.TestCase):
    @classmethod
    def _init_shared_bin(cls):
        cls._bin_tmp = Path(tempfile.mkdtemp(prefix="ios-live-pair-bin-"))
        cls.addClassCleanup(shutil.rmtree, cls._bin_tmp, True)
        cls._shared_bin = cls._bin_tmp / "bin"
        cls._shared_bin.mkdir()
        (cls._shared_bin / "xcrun").write_text(FAKE_XCRUN)
        (cls._shared_bin / "xcrun").chmod(0o755)

    @classmethod
    def _cleanup_shared_bin(cls):
        shutil.rmtree(cls._bin_tmp, ignore_errors=True)

    @classmethod
    def _env_for(cls, calls: Path, devices: Path, runtimes: Path, **extra):
        return dict(os.environ, PATH=f"{cls._shared_bin}:{os.environ['PATH']}", FAKE_CALLS=str(calls),
                    FAKE_DEVICES=str(devices), FAKE_RUNTIMES=str(runtimes), **extra)


class DevicePick(Fixture):
    @classmethod
    def setUpClass(cls):
        cls._init_shared_bin()
        scenarios = ("newest_27_2", "newest_27_0", "newest_duo", "no_17_pro", "no_ios")
        cls._results = _run_parallel(cls._run_scenario, scenarios)

    @classmethod
    def tearDownClass(cls):
        cls._cleanup_shared_bin()

    @classmethod
    def _run_scenario(cls, name: str):
        listing_map = {
            "newest_27_2": DEFAULT_RUNTIMES,
            "newest_27_0": CMUX12S,
            "newest_duo": NEWEST_DUO_ONLY,
            "no_17_pro": NO_17_PRO,
            "no_ios": NO_IOS,
        }
        with tempfile.TemporaryDirectory(prefix=f"devpick-{name}-") as tmp_name:
            tmp = Path(tmp_name)
            calls = tmp / "calls.log"
            calls.touch()
            devices = tmp / "devices.json"
            runtimes = tmp / "runtimes.json"
            devices.write_text("[]")
            runtimes.write_text(json.dumps(listing_map[name]))
            r = subprocess.run(["bash", "-c", _DEVICE_PICK_SCRIPT],
                               env=cls._env_for(calls, devices, runtimes),
                               capture_output=True, text=True, timeout=60)
            return name, r

    def test_the_iphone_17_pro_on_the_newest_runtime(self):
        r = self._results["newest_27_2"]
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().split("\t"),
                         [RT + "27-2", DT + "iPhone-17-Pro", "iPhone 17 Pro, iOS 27.2 (24B8117)"])
        self.assertEqual(r.stderr, "")

    def test_a_host_with_27_0_newest_gets_it_on_27_0(self):
        r = self._results["newest_27_0"]
        self.assertEqual(r.stdout.strip().split("\t")[:2], [RT + "27-0", DT + "iPhone-17-Pro"])

    def test_a_newest_runtime_without_it_gives_the_newest_that_has_it_and_says_so(self):
        r = self._results["newest_duo"]
        self.assertEqual(r.stdout.strip().split("\t")[:2], [RT + "27-0", DT + "iPhone-17-Pro"])
        self.assertIn("the newest iOS runtime, iOS 27.2, has no iPhone 17 Pro", r.stderr)

    def test_with_no_runtime_that_has_it_the_fallback_is_a_one_screen_iphone_and_is_said(self):
        r = self._results["no_17_pro"]
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().split("\t")[1], DT + "iPhone-12")
        self.assertIn("no iOS runtime here has iPhone 17 Pro; falling back to iPhone 12, iOS 27.0", r.stderr)

    def test_no_ios_runtime_fails(self):
        self.assertEqual(self._results["no_ios"].returncode, 3)


class EnsureDevice(Fixture):
    NAME = "cmux-ios-live-pair-1"

    @classmethod
    def setUpClass(cls):
        cls._init_shared_bin()
        scenarios = (
            "runtime_came_back",
            "remake_11_pro",
            "move_older_rt",
            "keep_good",
            "read_only",
            "person_and_default",
            "agent_slot",
            "listing_fails",
            "no_phone",
            "other_slot",
        )
        cls._results = _run_parallel(cls._run_scenario, scenarios)

    @classmethod
    def tearDownClass(cls):
        cls._cleanup_shared_bin()

    @classmethod
    def _phone(cls, udid, dtype, rt, available=True, name=NAME, state="Booted"):
        return {"name": name, "udid": udid, "type": DT + dtype, "runtime": RT + rt, "available": available,
                "state": state}

    @classmethod
    def _ensure_in(cls, tmp: Path, calls: Path, devices: Path, runtimes: Path, *args,
                   kind="pair=1", name=NAME, **extra):
        script = "\n".join([
            "set -euo pipefail", _MODEL_LINE, 'person=""; slot=""; pair=""', kind,
            f'sims="{tmp}/sims"; device_name={name}; pooled=1',
            'die() { echo "ios-live: $*" >&2; exit 1; }', "pick_xcode() { :; }",
            'bounded() { shift; "$@"; }',
            "sim_boot_and_wait() { echo boot >>\"$FAKE_CALLS\"; }", "keyboard_intro_off() { :; }",
            "animations_off() { :; }", "slim_device() { echo slim >>\"$FAKE_CALLS\"; }",
            _ENSURE_FUNCS, f"ensure_device {' '.join(args)}", 'echo "udid=$udid"',
        ])
        r = subprocess.run(["bash", "-c", script], env=cls._env_for(calls, devices, runtimes, **extra),
                           capture_output=True, text=True, timeout=60)
        m = re.search(r"^udid=(.*)$", r.stdout, re.M)
        return r, (m.group(1) if m else None)

    @classmethod
    def _run_scenario(cls, name: str):
        with tempfile.TemporaryDirectory(prefix=f"ensure-{name}-") as tmp_name:
            tmp = Path(tmp_name)
            calls = tmp / "calls.log"
            calls.touch()
            devices = tmp / "devices.json"
            runtimes = tmp / "runtimes.json"
            devices.write_text("[]")
            runtimes.write_text(json.dumps(DEFAULT_RUNTIMES))

            if name == "runtime_came_back":
                devices.write_text(json.dumps([
                    cls._phone("MADE-ON-27-0", "iPhone-11-Pro", "27-0"),
                    cls._phone("BACK-ON-27-2", "iPhone-11-Pro", "27-2", state="Shutdown"),
                    cls._phone("GOOD-SHUTDOWN", "iPhone-17-Pro", "27-2", state="Shutdown"),
                ]))
                r_plain, plain = cls._ensure_in(tmp, calls, devices, runtimes)
                r_model, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model")
                return name, {"r_plain": r_plain, "plain": plain, "r_model": r_model, "udid": udid,
                              "devs": json.loads(devices.read_text())}
            if name == "remake_11_pro":
                devices.write_text(json.dumps([
                    cls._phone("OLD-11-PRO", "iPhone-11-Pro", "27-0"),
                    cls._phone("CE16510A", "iPhone-11-Pro", "27-2", available=False),
                ]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model")
                return name, {"r": r, "udid": udid, "devs": json.loads(devices.read_text()),
                              "calls": calls.read_text().splitlines(), "tmp": str(tmp)}
            if name == "move_older_rt":
                devices.write_text(json.dumps([cls._phone("OLD-RT", "iPhone-17-Pro", "27-0")]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model")
                return name, {"r": r, "udid": udid, "devs": json.loads(devices.read_text())}
            if name == "keep_good":
                devices.write_text(json.dumps([cls._phone("GOOD", "iPhone-17-Pro", "27-2")]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model")
                return name, {"r": r, "udid": udid, "calls": calls.read_text().splitlines()}
            if name == "read_only":
                devices.write_text(json.dumps([
                    cls._phone("OLD-11-PRO", "iPhone-11-Pro", "27-0"),
                    cls._phone("CE16510A", "iPhone-11-Pro", "27-2", available=False),
                ]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes)
                return name, {"r": r, "udid": udid, "calls": calls.read_text().splitlines(),
                              "devs": json.loads(devices.read_text())}
            if name == "person_and_default":
                items = []
                for kind, dev_name in (("person=aziz", "cmux-ios-live-aziz"), ("", "cmux-ios-live")):
                    calls.write_text("")
                    devices.write_text(json.dumps([cls._phone("THEIRS", "iPhone-11-Pro", "27-0", name=dev_name)]))
                    r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model", kind=kind, name=dev_name)
                    items.append((kind, r, udid, calls.read_text().splitlines()))
                return name, items
            if name == "agent_slot":
                devices.write_text(json.dumps([cls._phone("SLOT-11-PRO", "iPhone-11-Pro", "27-0", name="cmux-ios-live-2")]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model", kind="slot=2", name="cmux-ios-live-2")
                return name, {"r": r, "udid": udid, "calls": calls.read_text().splitlines()}
            if name == "listing_fails":
                devices.write_text(json.dumps([cls._phone("GOOD", "iPhone-17-Pro", "27-2")]))
                attempts = []
                for args in ((), ("--model",)):
                    r, _ = cls._ensure_in(tmp, calls, devices, runtimes, *args, FAKE_LIST_FAIL="1")
                    attempts.append((args, r, calls.read_text().splitlines()))
                return name, {"attempts": attempts, "devs": json.loads(devices.read_text())}
            if name == "no_phone":
                runtimes.write_text(json.dumps(CMUX12S))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes)
                return name, {"r": r, "udid": udid, "devs": json.loads(devices.read_text())}
            if name == "other_slot":
                devices.write_text(json.dumps([cls._phone("OTHER", "iPhone-17-Pro", "27-2", name="cmux-ios-live-pair-2")]))
                r, udid = cls._ensure_in(tmp, calls, devices, runtimes, "--model")
                return name, {"r": r, "udid": udid, "devs": json.loads(devices.read_text())}
            raise AssertionError(f"unknown scenario: {name}")

    def test_a_runtime_that_came_back_leaves_two_phones_of_the_name_and_a_build_keeps_one(self):
        # cmux29 pair 1, 2026-12-07: iOS 27.2 came back with its old phone beside the one made on 27.0 meanwhile.
        d = self._results["runtime_came_back"]
        self.assertEqual(d["r_plain"].returncode, 0, d["r_plain"].stderr)
        self.assertEqual(d["plain"], "MADE-ON-27-0")  # the booted one: the hold's phone stays
        self.assertEqual(d["r_model"].returncode, 0, d["r_model"].stderr)
        self.assertEqual(d["udid"], "GOOD-SHUTDOWN")
        self.assertEqual([dev["udid"] for dev in d["devs"]], ["GOOD-SHUTDOWN"])

    def test_a_build_makes_an_iphone_11_pro_again_as_an_iphone_17_pro_on_the_newest_runtime(self):
        d = self._results["remake_11_pro"]
        r, udid, devs, calls = d["r"], d["udid"], d["devs"], d["calls"]
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual([(dev["udid"], dev["type"], dev["runtime"]) for dev in devs],
                         [(udid, DT + "iPhone-17-Pro", RT + "27-2")])
        self.assertIn("simctl --set %s/sims delete unavailable" % d["tmp"], calls)
        self.assertIn("simctl --set %s/sims delete OLD-11-PRO" % d["tmp"], calls)
        self.assertIn("(OLD-11-PRO) is iPhone-11-Pro on iOS-27-0; deleting it for iPhone 17 Pro, iOS 27.2 (24B8117)",
                      r.stderr)
        self.assertIn("ios-live: made cmux-ios-live-pair-1 (%s): iPhone 17 Pro, iOS 27.2 (24B8117)" % udid, r.stderr)
        self.assertIn("slim", calls)

    def test_a_build_moves_an_iphone_17_pro_on_an_older_runtime_to_the_newest(self):
        d = self._results["move_older_rt"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertNotEqual(d["udid"], "OLD-RT")
        self.assertEqual(d["devs"][0]["runtime"], RT + "27-2")

    def test_a_build_keeps_a_phone_that_already_is_the_iphone_17_pro_on_the_newest_runtime(self):
        d = self._results["keep_good"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertEqual(d["udid"], "GOOD")
        self.assertFalse([c for c in d["calls"] if " create " in c or c.endswith("delete GOOD")])
        self.assertEqual(d["r"].stderr, "")

    def test_the_read_only_commands_take_the_phone_as_it_is(self):
        d = self._results["read_only"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertEqual(d["udid"], "OLD-11-PRO")
        self.assertFalse([c for c in d["calls"] if "delete" in c or " create " in c])
        self.assertEqual(len(d["devs"]), 2)

    def test_a_persons_phone_and_the_host_default_are_never_made_again(self):
        # A person's phone holds their sign-in and their Macs' approvals; the host default is air-blue's device.
        for kind, r, udid, calls in self._results["person_and_default"]:
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(udid, "THEIRS", kind)
            self.assertFalse([c for c in calls if "delete" in c or " create " in c], kind)

    def test_an_agent_slots_build_makes_its_phone_again(self):
        d = self._results["agent_slot"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertNotEqual(d["udid"], "SLOT-11-PRO")
        self.assertIn("delete SLOT-11-PRO", "\n".join(d["calls"]))

    def test_a_listing_that_fails_stops_and_makes_no_second_phone(self):
        d = self._results["listing_fails"]
        for args, r, calls in d["attempts"]:
            self.assertNotEqual(r.returncode, 0, args)
            self.assertIn("simctl list devices failed", r.stderr)
            self.assertFalse([c for c in calls if " create " in c], args)
        self.assertEqual(len(d["devs"]), 1)

    def test_only_an_agent_slot_rebuild_or_app_cache_passes_model(self):
        # pair swap (rebuild on a pair) keeps the paired phone: only pair-up, which pairs the new one, remakes it.
        self.assertEqual(HOST_TEXT.count("  ensure_device ${slot:+--model} 7>&-; install_and_launch 7>&-;"), 2)
        self.assertEqual(HOST_TEXT.count("ensure_device --model"), 1)
        self.assertIn("build_ffi; gen_project; build_app; ensure_device; t1=", HOST_TEXT)

    def test_pair_up_remakes_the_phone_only_after_the_mac_build_as_the_hold_restarts(self):
        # Remade before the Mac build, the running hold stayed paired to a deleted phone for the whole build while
        # `pair list` said up (cmux25/1, 2026-12-07).
        body = HOST_TEXT[HOST_TEXT.index("  pair-up)  #"):HOST_TEXT.index("  _pair-mac-build)  #")]
        remake = body.index("ensure_device --model; state_set udid=")
        self.assertGreater(remake, body.rindex('_pair-mac-build "$tag"'))
        self.assertLess(remake, body.index('bash "$self" pair-install'))
        self.assertNotIn("ensure_device --model", body[:body.index('_pair-mac-build "$tag"')])

    def test_with_no_phone_any_command_makes_the_iphone_17_pro(self):
        d = self._results["no_phone"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertEqual([(dev["name"], dev["type"], dev["runtime"]) for dev in d["devs"]],
                         [(self.NAME, DT + "iPhone-17-Pro", RT + "27-0")])
        self.assertTrue(d["udid"])

    def test_another_slots_phone_in_the_listing_is_not_this_one(self):
        d = self._results["other_slot"]
        self.assertEqual(d["r"].returncode, 0, d["r"].stderr)
        self.assertNotEqual(d["udid"], "OTHER")
        self.assertEqual(len(d["devs"]), 2)


class AxeDeviceSet(Fixture):
    """host.sh tap/tree/type, for real, on pair 1 of a scratch IOS_LIVE_ROOT with the device-set AXe already built."""

    @classmethod
    def setUpClass(cls):
        cls._init_shared_bin()
        cls._axe_base = Path(tempfile.mkdtemp(prefix="ios-live-axe-"))
        cls.addClassCleanup(shutil.rmtree, cls._axe_base, True)
        source = re.search(r"^axe_devset_m\(\) \{\n.*?^DEVSET_M\n\}\n", HOST_TEXT, re.S | re.M).group(0)
        key = subprocess.run(["bash", "-c", source + "axe_devset_m | shasum -a 256 | cut -c1-12"],
                             capture_output=True, text=True, check=True, timeout=60).stdout.strip()
        version = re.search(r"^axe_version=(\S+)$", HOST_TEXT, re.M).group(1)
        axe_rel = Path("tools") / f"axe-devset-{version}-{key}"

        scenarios = ("tap_xy", "tap_label_id", "tree_type")
        # Pre-create per-scenario axe executable dirs on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._case_dirs: dict[str, tuple[Path, Path]] = {}
        for name in scenarios:
            case_dir = cls._axe_base / name
            root = case_dir / "ios-live"
            axe_dir = root / axe_rel
            axe_dir.mkdir(parents=True)
            (axe_dir / "axe").write_text(FAKE_AXE)
            (axe_dir / "axe").chmod(0o755)
            (axe_dir / "devset.dylib").write_text("stand-in")
            cls._case_dirs[name] = (case_dir, axe_dir)

        cls._results = _run_parallel(cls._run_scenario, scenarios)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._axe_base, ignore_errors=True)
        cls._cleanup_shared_bin()

    @classmethod
    def _run_host_cmd(cls, root: Path, calls: Path, devices: Path, runtimes: Path, *args):
        env = cls._env_for(calls, devices, runtimes, IOS_LIVE_ROOT=str(root), IOS_LIVE_PAIR="1",
                           DEVELOPER_DIR="/nonexistent")
        return subprocess.run(["bash", str(HOST_SH), *args], env=env, capture_output=True, text=True, timeout=120)

    @classmethod
    def _run_scenario(cls, name: str):
        case_dir, axe_dir = cls._case_dirs[name]
        root = case_dir / "ios-live"
        calls = case_dir / "calls.log"
        calls.touch()
        devices = case_dir / "devices.json"
        runtimes = case_dir / "runtimes.json"
        devices.write_text(json.dumps([{"name": "cmux-ios-live-pair-1", "udid": "PAIR-PHONE",
                                        "type": DT + "iPhone-17-Pro", "runtime": RT + "27-2", "available": True}]))
        runtimes.write_text(json.dumps(DEFAULT_RUNTIMES))

        def call_host(*args):
            lease_r = cls._run_host_cmd(root, calls, devices, runtimes, "lease", "take", "agent-1", "15")
            r = cls._run_host_cmd(root, calls, devices, runtimes, *args)
            return lease_r, r

        if name == "tap_xy":
            items = [call_host("tap", "agent-1", "120", "640")]
        elif name == "tap_label_id":
            items = [call_host("tap", "agent-1", "--label", "New tab"),
                     call_host("tap", "agent-1", "--id", "composer.send")]
        elif name == "tree_type":
            items = [call_host("tree"), call_host("type", "agent-1", "ls")]
        else:
            raise AssertionError(f"unknown scenario: {name}")
        return name, {"items": items, "root": root, "axe_dir": axe_dir}

    def _assert_host_call(self, lease_r, r, root: Path, axe_dir: Path) -> str:
        self.assertEqual(lease_r.returncode, 0)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = dict(line.split("=", 1) for line in r.stdout.splitlines() if "=" in line)
        self.assertEqual(lines["AXE_DEVICE_SET"], str(root / "pairs" / "1" / "sims"))
        # macOS drops DYLD_* from a script's environment (its interpreter is a protected binary), so the stand-in
        # axe sees it only on Linux; the real axe is a signed binary of its own and gets it.
        if sys.platform != "darwin":
            self.assertEqual(lines["DYLD_INSERT_LIBRARIES"], str(axe_dir / "devset.dylib"))
        return lines["ARGS"]

    def test_tap_x_y_taps_the_pairs_phone_in_its_own_set(self):
        d = self._results["tap_xy"]
        args = self._assert_host_call(*d["items"][0], d["root"], d["axe_dir"])
        self.assertEqual(args, "tap --udid PAIR-PHONE -x 120 -y 640")

    def test_tap_by_label_or_id_passes_through(self):
        d = self._results["tap_label_id"]
        self.assertEqual(self._assert_host_call(*d["items"][0], d["root"], d["axe_dir"]),
                         "tap --udid PAIR-PHONE --label New tab")
        self.assertEqual(self._assert_host_call(*d["items"][1], d["root"], d["axe_dir"]),
                         "tap --udid PAIR-PHONE --id composer.send")

    def test_tree_and_type_use_the_same_set(self):
        d = self._results["tree_type"]
        self.assertEqual(self._assert_host_call(*d["items"][0], d["root"], d["axe_dir"]),
                         "describe-ui --udid PAIR-PHONE")
        self.assertEqual(self._assert_host_call(*d["items"][1], d["root"], d["axe_dir"]),
                         "type ls --udid PAIR-PHONE")

    def test_the_client_passes_every_tap_argument(self):
        client = (ROOT / "scripts" / "ios-live" / "ios-live").read_text()
        self.assertIn('    tap) pair_need; [[ $# -gt 0 ]] || die "ios-live pair tap X Y | --label TEXT | --id ID"; '
                      'host_sh tap "$owner" "$@" ;;', client)


class KeepPairRuntimes(unittest.TestCase):
    """host.sh keep_pair_runtimes against a scratch HOME."""

    @classmethod
    def setUpClass(cls):
        cls._base_tmp = Path(tempfile.mkdtemp(prefix="keep-pair-rt-"))
        cls.addClassCleanup(shutil.rmtree, cls._base_tmp, True)
        scenarios = ("rule_goes_off", "mode_kept", "already_off", "glaeda_no_policy", "no_glaeda", "not_json")
        # Pre-create homes and any dummy executable tools on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._homes: dict[str, Path] = {}
        for name in scenarios:
            home = cls._base_tmp / name
            home.mkdir()
            cls._homes[name] = home
        for name, tool_name in (("mode_kept", "cmux-disk"), ("glaeda_no_policy", "glaeda-disk")):
            tool = cls._homes[name] / ".local" / "bin" / tool_name
            tool.parent.mkdir(parents=True)
            tool.write_text("#!/bin/sh\n")
            tool.chmod(0o755)
        # mode_kept runs twice (first without cmux-disk, then with); use two separate pre-prepared homes.
        cls._mode_home_1 = cls._base_tmp / "mode_kept_1"
        cls._mode_home_1.mkdir()
        cls._results = _run_parallel(cls._run_scenario, scenarios)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls._base_tmp, ignore_errors=True)

    @staticmethod
    def _run_fn(home: Path):
        return subprocess.run(["bash", "-c", _KEEP_PAIR_RUNTIMES_SRC + "keep_pair_runtimes"],
                              env=dict(os.environ, HOME=str(home)),
                              capture_output=True, text=True, timeout=30)

    @classmethod
    def _run_scenario(cls, name: str):
        home = cls._homes[name]
        policy = home / ".config" / "glaeda" / "disk-policy.json"
        if name == "rule_goes_off":
            policy.parent.mkdir(parents=True)
            policy.write_text('{"low": "25%:50-200", "media_tour_warm_slots": 2}\n')
            r = cls._run_fn(home)
            return name, (r, json.loads(policy.read_text()))
        if name == "mode_kept":
            p1 = cls._mode_home_1 / ".config" / "glaeda" / "disk-policy.json"
            p1.parent.mkdir(parents=True)
            p1.write_text("{}")
            p1.chmod(0o640)
            r1 = cls._run_fn(cls._mode_home_1)
            mode1 = p1.stat().st_mode & 0o777
            r2 = cls._run_fn(home)
            mode2 = policy.stat().st_mode & 0o777
            names2 = [x.name for x in policy.parent.iterdir()]
            return name, (r1, mode1, r2, mode2, names2)
        if name == "already_off":
            policy.parent.mkdir(parents=True)
            policy.write_text('{"pressure_sim_runtimes":false}')
            r = cls._run_fn(home)
            return name, (r, policy.read_text())
        if name == "glaeda_no_policy":
            r = cls._run_fn(home)
            return name, (r, json.loads(policy.read_text()))
        if name == "no_glaeda":
            r = cls._run_fn(home)
            return name, (r, policy.parent.exists())
        if name == "not_json":
            policy.parent.mkdir(parents=True)
            policy.write_text("{not json")
            r = cls._run_fn(home)
            return name, (r, policy.read_text())
        raise AssertionError(f"unknown scenario: {name}")

    def test_the_rule_goes_off_and_the_hosts_other_keys_stay(self):
        r, data = self._results["rule_goes_off"]
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(data, {"low": "25%:50-200", "media_tour_warm_slots": 2, "pressure_sim_runtimes": False})
        self.assertIn("pressure_sim_runtimes false", r.stderr)

    def test_the_files_mode_is_kept_and_a_new_one_is_owner_only(self):
        r1, mode1, r2, mode2, names2 = self._results["mode_kept"]
        self.assertEqual(r1.returncode, 0)
        self.assertEqual(mode1, 0o640)
        self.assertEqual(r2.returncode, 0)
        self.assertEqual(mode2, 0o600)
        self.assertEqual(names2, ["disk-policy.json"])

    def test_a_policy_that_has_it_off_is_not_rewritten(self):
        r, text = self._results["already_off"]
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertEqual(text, '{"pressure_sim_runtimes":false}')

    def test_a_host_with_glaeda_disk_and_no_policy_gets_one(self):
        r, data = self._results["glaeda_no_policy"]
        self.assertEqual(r.returncode, 0)
        self.assertEqual(data, {"pressure_sim_runtimes": False})

    def test_a_host_without_glaeda_gets_nothing(self):
        r, exists = self._results["no_glaeda"]
        self.assertEqual(r.returncode, 0)
        self.assertFalse(exists)

    def test_a_policy_that_is_not_json_is_left_as_it_is_and_said(self):
        r, text = self._results["not_json"]
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("is not JSON", r.stderr)
        self.assertEqual(text, "{not json")

    def test_pair_up_and_pair_start_run_it(self):
        self.assertIn("pick_xcode; ensure_xcodegen; keep_pair_runtimes || true\n    build_ffi; gen_project; build_app; "
                      "ensure_device;", HOST_TEXT)
        self.assertIn('[[ "$cmd" == pair-start ]] && { ensure_axe_set; keep_pair_runtimes || true; }', HOST_TEXT)


if __name__ == "__main__":
    unittest.main()
