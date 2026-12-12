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
CMUX29 = {"runtimes": [runtime("26.5", "23F77", PHONES), runtime("27.0", "24A434", PHONES),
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


class Fixture(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        (self.bin / "xcrun").write_text(FAKE_XCRUN)
        (self.bin / "xcrun").chmod(0o755)
        self.calls = self.tmp / "calls.log"
        self.calls.touch()
        self.devices = self.tmp / "devices.json"
        self.runtimes = self.tmp / "runtimes.json"
        self.set_devices([])
        self.set_runtimes(CMUX29)

    def set_devices(self, devs):
        self.devices.write_text(json.dumps(devs))

    def set_runtimes(self, listing):
        self.runtimes.write_text(json.dumps(listing))

    def env(self, **extra):
        return dict(os.environ, PATH=f"{self.bin}:{os.environ['PATH']}", FAKE_CALLS=str(self.calls),
                    FAKE_DEVICES=str(self.devices), FAKE_RUNTIMES=str(self.runtimes), **extra)

    def call_log(self):
        return self.calls.read_text().splitlines()


class DevicePick(Fixture):
    def pick(self):
        text = HOST_SH.read_text()
        model = re.search(r"^device_model=.*$", text, re.M).group(0)
        script = (model + "\npick_xcode() { :; }\nbounded() { shift; \"$@\"; }\n" + fn(text, "device_pick")
                  + "device_pick\n")
        return subprocess.run(["bash", "-c", script], env=self.env(), capture_output=True, text=True, timeout=60)

    def test_the_iphone_17_pro_on_the_newest_runtime(self):
        r = self.pick()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().split("\t"),
                         [RT + "27-2", DT + "iPhone-17-Pro", "iPhone 17 Pro, iOS 27.2 (24B8117)"])
        self.assertEqual(r.stderr, "")

    def test_a_host_with_27_0_newest_gets_it_on_27_0(self):
        self.set_runtimes(CMUX12S)
        r = self.pick()
        self.assertEqual(r.stdout.strip().split("\t")[:2], [RT + "27-0", DT + "iPhone-17-Pro"])

    def test_a_newest_runtime_without_it_gives_the_newest_that_has_it_and_says_so(self):
        self.set_runtimes(NEWEST_DUO_ONLY)
        r = self.pick()
        self.assertEqual(r.stdout.strip().split("\t")[:2], [RT + "27-0", DT + "iPhone-17-Pro"])
        self.assertIn("the newest iOS runtime, iOS 27.2, has no iPhone 17 Pro", r.stderr)

    def test_with_no_runtime_that_has_it_the_fallback_is_a_one_screen_iphone_and_is_said(self):
        self.set_runtimes(NO_17_PRO)
        r = self.pick()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip().split("\t")[1], DT + "iPhone-12")
        self.assertIn("no iOS runtime here has iPhone 17 Pro; falling back to iPhone 12, iOS 27.0", r.stderr)

    def test_no_ios_runtime_fails(self):
        self.set_runtimes(NO_IOS)
        self.assertEqual(self.pick().returncode, 3)


class EnsureDevice(Fixture):
    NAME = "cmux-ios-live-pair-1"

    def ensure(self, *args, kind="pair=1", name=NAME, ok=True, **env):
        """ensure_device ARGS as host.sh runs it for KIND (pair=1, slot=2, person=aziz, or "" for the host default)."""
        text = HOST_SH.read_text()
        model = re.search(r"^device_model=.*$", text, re.M).group(0)
        script = "\n".join([
            "set -euo pipefail", model, 'person=""; slot=""; pair=""', kind,
            f'sims="{self.tmp}/sims"; device_name={name}; pooled=1',
            'die() { echo "ios-live: $*" >&2; exit 1; }', "pick_xcode() { :; }",
            'bounded() { shift; "$@"; }',
            "sim_boot_and_wait() { echo boot >>\"$FAKE_CALLS\"; }", "keyboard_intro_off() { :; }",
            "animations_off() { :; }", "slim_device() { echo slim >>\"$FAKE_CALLS\"; }",
            re.search(r"^simctl\(\) \{.*\}$", text, re.M).group(0),
            fn(text, "sim_create"), fn(text, "device_pick"), fn(text, "ensure_device"),
            f"ensure_device {' '.join(args)}", 'echo "udid=$udid"',
        ])
        r = subprocess.run(["bash", "-c", script], env=self.env(**env), capture_output=True, text=True, timeout=60)
        if not ok:
            return r, None
        self.assertEqual(r.returncode, 0, r.stderr)
        return r, re.search(r"^udid=(.*)$", r.stdout, re.M).group(1)

    def phone(self, udid, dtype, rt, available=True, name=NAME, state="Booted"):
        return {"name": name, "udid": udid, "type": DT + dtype, "runtime": RT + rt, "available": available,
                "state": state}

    def test_a_runtime_that_came_back_leaves_two_phones_of_the_name_and_a_build_keeps_one(self):
        # cmux29 pair 1, 2026-12-07: iOS 27.2 came back with its old phone beside the one made on 27.0 meanwhile.
        self.set_devices([self.phone("MADE-ON-27-0", "iPhone-11-Pro", "27-0"),
                          self.phone("BACK-ON-27-2", "iPhone-11-Pro", "27-2", state="Shutdown"),
                          self.phone("GOOD-SHUTDOWN", "iPhone-17-Pro", "27-2", state="Shutdown")])
        _, plain = self.ensure()
        self.assertEqual(plain, "MADE-ON-27-0")  # the booted one: the hold's phone stays
        _, udid = self.ensure("--model")
        self.assertEqual(udid, "GOOD-SHUTDOWN")
        self.assertEqual([d["udid"] for d in json.loads(self.devices.read_text())], ["GOOD-SHUTDOWN"])

    def test_a_build_makes_an_iphone_11_pro_again_as_an_iphone_17_pro_on_the_newest_runtime(self):
        self.set_devices([self.phone("OLD-11-PRO", "iPhone-11-Pro", "27-0"),
                          self.phone("CE16510A", "iPhone-11-Pro", "27-2", available=False)])
        r, udid = self.ensure("--model")
        devs = json.loads(self.devices.read_text())
        self.assertEqual([(d["udid"], d["type"], d["runtime"]) for d in devs],
                         [(udid, DT + "iPhone-17-Pro", RT + "27-2")])
        calls = self.call_log()
        self.assertIn("simctl --set %s/sims delete unavailable" % self.tmp, calls)
        self.assertIn("simctl --set %s/sims delete OLD-11-PRO" % self.tmp, calls)
        self.assertIn("(OLD-11-PRO) is iPhone-11-Pro on iOS-27-0; deleting it for iPhone 17 Pro, iOS 27.2 (24B8117)",
                      r.stderr)
        self.assertIn("ios-live: made cmux-ios-live-pair-1 (%s): iPhone 17 Pro, iOS 27.2 (24B8117)" % udid, r.stderr)
        self.assertIn("slim", calls)

    def test_a_build_moves_an_iphone_17_pro_on_an_older_runtime_to_the_newest(self):
        self.set_devices([self.phone("OLD-RT", "iPhone-17-Pro", "27-0")])
        _, udid = self.ensure("--model")
        self.assertNotEqual(udid, "OLD-RT")
        self.assertEqual(json.loads(self.devices.read_text())[0]["runtime"], RT + "27-2")

    def test_a_build_keeps_a_phone_that_already_is_the_iphone_17_pro_on_the_newest_runtime(self):
        self.set_devices([self.phone("GOOD", "iPhone-17-Pro", "27-2")])
        r, udid = self.ensure("--model")
        self.assertEqual(udid, "GOOD")
        self.assertFalse([c for c in self.call_log() if " create " in c or c.endswith("delete GOOD")])
        self.assertEqual(r.stderr, "")

    def test_the_read_only_commands_take_the_phone_as_it_is(self):
        self.set_devices([self.phone("OLD-11-PRO", "iPhone-11-Pro", "27-0"),
                          self.phone("CE16510A", "iPhone-11-Pro", "27-2", available=False)])
        _, udid = self.ensure()
        self.assertEqual(udid, "OLD-11-PRO")
        self.assertFalse([c for c in self.call_log() if "delete" in c or " create " in c])
        self.assertEqual(len(json.loads(self.devices.read_text())), 2)

    def test_a_persons_phone_and_the_host_default_are_never_made_again(self):
        # A person's phone holds their sign-in and their Macs' approvals; the host default is air-blue's device.
        for kind, name in (("person=aziz", "cmux-ios-live-aziz"), ("", "cmux-ios-live")):
            self.calls.write_text("")
            self.set_devices([self.phone("THEIRS", "iPhone-11-Pro", "27-0", name=name)])
            _, udid = self.ensure("--model", kind=kind, name=name)
            self.assertEqual(udid, "THEIRS", kind)
            self.assertFalse([c for c in self.call_log() if "delete" in c or " create " in c], kind)

    def test_an_agent_slots_build_makes_its_phone_again(self):
        self.set_devices([self.phone("SLOT-11-PRO", "iPhone-11-Pro", "27-0", name="cmux-ios-live-2")])
        _, udid = self.ensure("--model", kind="slot=2", name="cmux-ios-live-2")
        self.assertNotEqual(udid, "SLOT-11-PRO")
        self.assertIn("delete SLOT-11-PRO", "\n".join(self.call_log()))

    def test_a_listing_that_fails_stops_and_makes_no_second_phone(self):
        self.set_devices([self.phone("GOOD", "iPhone-17-Pro", "27-2")])
        for args in ((), ("--model",)):
            r, _ = self.ensure(*args, ok=False, FAKE_LIST_FAIL="1")
            self.assertNotEqual(r.returncode, 0, args)
            self.assertIn("simctl list devices failed", r.stderr)
            self.assertFalse([c for c in self.call_log() if " create " in c], args)
        self.assertEqual(len(json.loads(self.devices.read_text())), 1)

    def test_only_an_agent_slot_rebuild_or_app_cache_passes_model(self):
        # pair swap (rebuild on a pair) keeps the paired phone: only pair-up, which pairs the new one, remakes it.
        text = HOST_SH.read_text()
        self.assertEqual(text.count("  ensure_device ${slot:+--model} 7>&-; install_and_launch 7>&-;"), 2)
        self.assertEqual(text.count("ensure_device --model"), 1)
        self.assertIn("build_ffi; gen_project; build_app; ensure_device; t1=", text)

    def test_pair_up_remakes_the_phone_only_after_the_mac_build_as_the_hold_restarts(self):
        # Remade before the Mac build, the running hold stayed paired to a deleted phone for the whole build while
        # `pair list` said up (cmux25/1, 2026-12-07).
        text = HOST_SH.read_text()
        body = text[text.index("  pair-up)  #"):text.index("  _pair-mac-build)  #")]
        remake = body.index("ensure_device --model; state_set udid=")
        self.assertGreater(remake, body.rindex('_pair-mac-build "$tag"'))
        self.assertLess(remake, body.index('bash "$self" pair-install'))
        self.assertNotIn("ensure_device --model", body[:body.index('_pair-mac-build "$tag"')])

    def test_with_no_phone_any_command_makes_the_iphone_17_pro(self):
        self.set_runtimes(CMUX12S)
        _, udid = self.ensure()
        self.assertEqual([(d["name"], d["type"], d["runtime"]) for d in json.loads(self.devices.read_text())],
                         [(self.NAME, DT + "iPhone-17-Pro", RT + "27-0")])
        self.assertTrue(udid)

    def test_another_slots_phone_in_the_listing_is_not_this_one(self):
        self.set_devices([self.phone("OTHER", "iPhone-17-Pro", "27-2", name="cmux-ios-live-pair-2")])
        _, udid = self.ensure("--model")
        self.assertNotEqual(udid, "OTHER")
        self.assertEqual(len(json.loads(self.devices.read_text())), 2)


class AxeDeviceSet(Fixture):
    """host.sh tap/tree/type, for real, on pair 1 of a scratch IOS_LIVE_ROOT with the device-set AXe already built."""

    def setUp(self):
        super().setUp()
        self.root = self.tmp / "ios-live"
        self.set_devices([{"name": "cmux-ios-live-pair-1", "udid": "PAIR-PHONE", "type": DT + "iPhone-17-Pro",
                           "runtime": RT + "27-2", "available": True}])
        text = HOST_SH.read_text()
        source = re.search(r"^axe_devset_m\(\) \{\n.*?^DEVSET_M\n\}\n", text, re.S | re.M).group(0)
        key = subprocess.run(["bash", "-c", source + "axe_devset_m | shasum -a 256 | cut -c1-12"],
                             capture_output=True, text=True, check=True).stdout.strip()
        version = re.search(r"^axe_version=(\S+)$", text, re.M).group(1)
        self.axe_dir = self.root / "tools" / f"axe-devset-{version}-{key}"
        self.axe_dir.mkdir(parents=True)
        (self.axe_dir / "axe").write_text(FAKE_AXE)
        (self.axe_dir / "axe").chmod(0o755)
        (self.axe_dir / "devset.dylib").write_text("stand-in")

    def run_host(self, *args):
        env = self.env(IOS_LIVE_ROOT=str(self.root), IOS_LIVE_PAIR="1", DEVELOPER_DIR="/nonexistent")
        return subprocess.run(["bash", str(HOST_SH), *args], env=env, capture_output=True, text=True, timeout=120)

    def host(self, *args):
        self.assertEqual(self.run_host("lease", "take", "agent-1", "15").returncode, 0)  # tap and type drive the phone
        r = self.run_host(*args)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        lines = dict(line.split("=", 1) for line in r.stdout.splitlines() if "=" in line)
        self.assertEqual(lines["AXE_DEVICE_SET"], str(self.root / "pairs" / "1" / "sims"))
        # macOS drops DYLD_* from a script's environment (its interpreter is a protected binary), so the stand-in
        # axe sees it only on Linux; the real axe is a signed binary of its own and gets it.
        if sys.platform != "darwin":
            self.assertEqual(lines["DYLD_INSERT_LIBRARIES"], str(self.axe_dir / "devset.dylib"))
        return lines["ARGS"]

    def test_tap_x_y_taps_the_pairs_phone_in_its_own_set(self):
        self.assertEqual(self.host("tap", "agent-1", "120", "640"), "tap --udid PAIR-PHONE -x 120 -y 640")

    def test_tap_by_label_or_id_passes_through(self):
        self.assertEqual(self.host("tap", "agent-1", "--label", "New tab"), "tap --udid PAIR-PHONE --label New tab")
        self.assertEqual(self.host("tap", "agent-1", "--id", "composer.send"), "tap --udid PAIR-PHONE --id composer.send")

    def test_tree_and_type_use_the_same_set(self):
        self.assertEqual(self.host("tree"), "describe-ui --udid PAIR-PHONE")
        self.assertEqual(self.host("type", "agent-1", "ls"), "type ls --udid PAIR-PHONE")

    def test_the_client_passes_every_tap_argument(self):
        client = (ROOT / "scripts" / "ios-live" / "ios-live").read_text()
        self.assertIn('    tap) pair_need; [[ $# -gt 0 ]] || die "ios-live pair tap X Y | --label TEXT | --id ID"; '
                      'host_sh tap "$owner" "$@" ;;', client)


class KeepPairRuntimes(unittest.TestCase):
    """host.sh keep_pair_runtimes against a scratch HOME."""

    def setUp(self):
        self.home = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.home, True)
        self.policy = self.home / ".config" / "glaeda" / "disk-policy.json"

    def run_fn(self):
        source = fn(HOST_SH.read_text(), "keep_pair_runtimes")
        return subprocess.run(["bash", "-c", source + "keep_pair_runtimes"], env=dict(os.environ, HOME=str(self.home)),
                              capture_output=True, text=True, timeout=30)

    def test_the_rule_goes_off_and_the_hosts_other_keys_stay(self):
        self.policy.parent.mkdir(parents=True)
        self.policy.write_text('{"low": "25%:50-200", "media_tour_warm_slots": 2}\n')
        r = self.run_fn()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(json.loads(self.policy.read_text()),
                         {"low": "25%:50-200", "media_tour_warm_slots": 2, "pressure_sim_runtimes": False})
        self.assertIn("pressure_sim_runtimes false", r.stderr)

    def test_the_files_mode_is_kept_and_a_new_one_is_owner_only(self):
        self.policy.parent.mkdir(parents=True)
        self.policy.write_text("{}")
        self.policy.chmod(0o640)
        self.assertEqual(self.run_fn().returncode, 0)
        self.assertEqual(self.policy.stat().st_mode & 0o777, 0o640)
        self.policy.unlink()
        tool = self.home / ".local" / "bin" / "cmux-disk"
        tool.parent.mkdir(parents=True)
        tool.write_text("#!/bin/sh\n")
        tool.chmod(0o755)
        self.assertEqual(self.run_fn().returncode, 0)
        self.assertEqual(self.policy.stat().st_mode & 0o777, 0o600)
        self.assertEqual([x.name for x in self.policy.parent.iterdir()], ["disk-policy.json"])

    def test_a_policy_that_has_it_off_is_not_rewritten(self):
        self.policy.parent.mkdir(parents=True)
        self.policy.write_text('{"pressure_sim_runtimes":false}')
        r = self.run_fn()
        self.assertEqual((r.returncode, r.stderr), (0, ""))
        self.assertEqual(self.policy.read_text(), '{"pressure_sim_runtimes":false}')

    def test_a_host_with_glaeda_disk_and_no_policy_gets_one(self):
        tool = self.home / ".local" / "bin" / "glaeda-disk"
        tool.parent.mkdir(parents=True)
        tool.write_text("#!/bin/sh\n")
        tool.chmod(0o755)
        self.assertEqual(self.run_fn().returncode, 0)
        self.assertEqual(json.loads(self.policy.read_text()), {"pressure_sim_runtimes": False})

    def test_a_host_without_glaeda_gets_nothing(self):
        self.assertEqual(self.run_fn().returncode, 0)
        self.assertFalse(self.policy.parent.exists())

    def test_a_policy_that_is_not_json_is_left_as_it_is_and_said(self):
        self.policy.parent.mkdir(parents=True)
        self.policy.write_text("{not json")
        r = self.run_fn()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("is not JSON", r.stderr)
        self.assertEqual(self.policy.read_text(), "{not json")

    def test_pair_up_and_pair_start_run_it(self):
        text = HOST_SH.read_text()
        self.assertIn("pick_xcode; ensure_xcodegen; keep_pair_runtimes || true\n    build_ffi; gen_project; build_app; "
                      "ensure_device;", text)
        self.assertIn('[[ "$cmd" == pair-start ]] && { ensure_axe_set; keep_pair_runtimes || true; }', text)


if __name__ == "__main__":
    unittest.main()
