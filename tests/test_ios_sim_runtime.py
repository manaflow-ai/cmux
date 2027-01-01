#!/usr/bin/env python3
"""Verify that the simulator step selects the declared iOS runtime.

With iOS 26.5 and 27.0 available, a declaration of 23F77 must still select 26.5.
Run with python3 -I tests/test_ios_sim_runtime.py.
"""
import json
import multiprocessing
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import threading
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
HELPER = ROOT / "scripts/ci/ios_sim_runtime.py"
SCRIPT = ROOT / "scripts/ci/cmux-next-ios-sim.sh"


# Identifiers that are not the name with dashes for spaces (Xcode 26 simctl list devicetypes).
REAL_IDS = {"iPhone SE (3rd generation)": "iPhone-SE-3rd-generation", "iPad mini (A17 Pro)": "iPad-mini-A17-Pro",
            "iPad Pro 13-inch (M4)": "iPad-Pro-13-inch-M4-8GB", "iPad Air 13-inch (M3)": "iPad-Air-13-inch-M3",
            "iPad Air 11-inch (M3)": "iPad-Air-11-inch-M3"}


def runtime(version, build, phones=("iPhone 17 Pro", "iPhone 17"), available=True):
    ident = "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-")
    return {
        "isAvailable": available, "platform": "iOS", "version": version, "buildversion": build,
        "identifier": ident, "name": f"iOS {version}",
        "supportedDeviceTypes": [
            {"name": p, "identifier": "com.apple.CoreSimulator.SimDeviceType." + REAL_IDS.get(p, p.replace(" ", "-"))}
            for p in phones
        ],
    }


TWO_RUNTIMES = {"runtimes": [runtime("26.5", "23F77"), runtime("27.0", "24A434")], "devicetypes": []}


def run(listing, declared=None, args=(), prefer=None):
    env = {k: v for k, v in os.environ.items() if k not in ("CMUX_CI_IOS_SIM_RUNTIME", "CMUX_CI_IOS_SIM_RUNTIME_PREFER")}
    if declared is not None:
        env["CMUX_CI_IOS_SIM_RUNTIME"] = declared
    if prefer is not None:
        env["CMUX_CI_IOS_SIM_RUNTIME_PREFER"] = prefer
    return subprocess.run([sys.executable, "-I", str(HELPER), *args], input=json.dumps(listing), env=env,
                          capture_output=True, text=True)


APPSTORE = ("--phone-class", "appstore-6.9")

SIZES = ("iPhone 17 Pro", "iPhone 17", "iPhone 16e", "iPhone 17 Pro Max", "iPhone SE (3rd generation)",
         "iPad Pro 11-inch (M5)", "iPad mini (A17 Pro)")
DEVICE_LISTING = {"runtimes": [runtime("26.5", "23F77", phones=SIZES)]}

WORKFLOWS = ROOT / ".github/workflows"
# A runtime picked by sorting or max()-ing `simctl list runtimes` output, inline in a workflow.
NEWEST_PICK = re.compile(r"simctl list[^\n]*runtimes[\s\S]{0,600}?(\bmax\(|\.sort\(|sorted\(|\[-1\])")


_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        wrapper.__name__ = fn.__name__
        wrapper.__qualname__ = fn.__qualname__
        wrapper.__doc__ = fn.__doc__
        return wrapper

    return decorator


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    workers = min(len(_FORK_METHODS), _usable_cpus())
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, _FORK_METHODS)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class IOSSimRuntimeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if cls is IOSSimRuntimeTest:
            _ensure_fork_pool()

    @_fork_case("IOSSimRuntimeTest")
    def test_declared_runtime_wins_over_a_newer_one(self):
        p = run(TWO_RUNTIMES, "23F77")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split(), ["com.apple.CoreSimulator.SimRuntime.iOS-26-5",
                                            "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"])

    @_fork_case("IOSSimRuntimeTest")
    def test_declared_list_takes_the_newest_declared(self):
        listing = {"runtimes": [runtime("26.3", "23D8133"), runtime("26.5", "23F77"), runtime("27.0", "24A434")]}
        p = run(listing, "23D8133, 23F77")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[0], "com.apple.CoreSimulator.SimRuntime.iOS-26-5")

    @_fork_case("IOSSimRuntimeTest")
    def test_missing_declared_runtime_fails_clearly(self):
        listing = {"runtimes": [runtime("26.5", "23F77", available=False), runtime("27.0", "24A434")]}
        p = run(listing, "23F77")
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        self.assertIn("declared iOS simulator runtime 23F77", p.stderr)
        self.assertIn("iOS 27.0 (24A434)", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_bad_declaration_is_refused(self):
        p = run(TWO_RUNTIMES, "iOS-26-5")
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("wants simulator runtime builds", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_unset_keeps_the_newest_outside_the_fleet(self):
        for declared in (None, ""):
            p = run(TWO_RUNTIMES, declared)
            self.assertEqual(p.returncode, 0, p.stderr)
            self.assertEqual(p.stdout.split()[0], "com.apple.CoreSimulator.SimRuntime.iOS-27-0")

    @_fork_case("IOSSimRuntimeTest")
    def test_falls_back_to_another_iphone(self):
        p = run({"runtimes": [runtime("26.5", "23F77", phones=("iPad Pro", "iPhone Air"))]}, "23F77")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[1], "com.apple.CoreSimulator.SimDeviceType.iPhone-Air")

    @_fork_case("IOSSimRuntimeTest")
    def test_appstore_class_takes_the_69_inch_iphone(self):
        phones = ("iPhone 17 Pro", "iPhone 16 Pro Max", "iPhone 17 Pro Max")
        p = run({"runtimes": [runtime("26.5", "23F77", phones=phones)]}, "23F77", APPSTORE)
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[1], "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro-Max")

    @_fork_case("IOSSimRuntimeTest")
    def test_appstore_class_never_falls_back_to_another_size(self):
        p = run({"runtimes": [runtime("26.5", "23F77")]}, "23F77", APPSTORE)
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        self.assertIn("iPhone 17 Pro Max", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_unknown_argument_is_refused(self):
        p = run(TWO_RUNTIMES, "23F77", ("--phone-class", "6.7"))
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")

    @_fork_case("IOSSimRuntimeTest")
    def test_step_script_shoots_app_store_screens_on_the_69_inch_iphone(self):
        text = SCRIPT.read_text()
        self.assertIn("--phone-class appstore-6.9", text)
        self.assertIn("status_bar \"$udid\" override --time 9:41", text)
        self.assertIn("1320x2868", text)

    @_fork_case("IOSSimRuntimeTest")
    def test_default_device_is_unchanged_without_device(self):
        p = run(DEVICE_LISTING, "23F77")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split(), ["com.apple.CoreSimulator.SimRuntime.iOS-26-5",
                                            "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"])
        p = run(DEVICE_LISTING, "23F77", ["--with-name"])
        self.assertEqual(p.stdout.split(" ", 2)[2].strip(), "iPhone 17 Pro")

    @_fork_case("IOSSimRuntimeTest")
    def test_device_by_name_by_commas_and_by_identifier(self):
        for want, ident, name in (
            ("iPhone 16e", "iPhone-16e", "iPhone 16e"),
            ("iPhone,17,Pro,Max", "iPhone-17-Pro-Max", "iPhone 17 Pro Max"),
            ("iPhone 17", "iPhone-17", "iPhone 17"),
            ("iPhone-SE-3rd-generation", "iPhone-SE-3rd-generation", "iPhone SE (3rd generation)"),
            ("iPhone SE (3rd generation)", "iPhone-SE-3rd-generation", "iPhone SE (3rd generation)"),
        ):
            p = run(DEVICE_LISTING, "23F77", ["--device", want, "--with-name"])
            self.assertEqual(p.returncode, 0, (want, p.stderr))
            rt, dt, got = p.stdout.rstrip("\n").split(" ", 2)
            self.assertEqual(dt, "com.apple.CoreSimulator.SimDeviceType." + ident, want)
            self.assertEqual(got, name, want)

    @_fork_case("IOSSimRuntimeTest")
    def test_unknown_device_fails_with_the_iphone_types_and_no_fallback(self):
        p = run(DEVICE_LISTING, "23F77", ["--device", "iPhone 99 Ultra"])
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        self.assertIn("device=iPhone 99 Ultra", p.stderr)
        self.assertIn("available iPhone types: iPad mini (A17 Pro), iPhone 16e, iPhone 17, iPhone 17 Pro, "
                      "iPhone 17 Pro Max, iPhone SE (3rd generation)", p.stderr)
        self.assertNotIn("iPad Pro", p.stderr.split("available iPhone types:")[1])

    @_fork_case("IOSSimRuntimeTest")
    def test_an_ipad_is_not_an_iphone(self):
        p = run(DEVICE_LISTING, "23F77", ["--device", "iPad Pro 11-inch (M5)"])
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        self.assertIn("no such iPhone, iPad mini or App Review iPad device type", p.stderr)

    # 2026-11-27: a swipe-back proof on App Review's 13-inch iPad (cmux#56847) exited 3 here, while
    # ios-review-gate.yml's iPad leg runs on exactly that device (app_review_pick_simulator.py).
    @_fork_case("IOSSimRuntimeTest")
    def test_ipad_13_takes_app_reviews_13_inch_ipad_in_its_order(self):
        ipads = {"runtimes": [runtime("26.5", "23F77", phones=SIZES + ("iPad Air 13-inch (M3)", "iPad Pro 13-inch (M4)"))]}
        p = run(ipads, "23F77", ["--device", "ipad-13", "--with-name"])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.rstrip("\n").split(" ", 2)[1:],
                         ["com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M4-8GB", "iPad Pro 13-inch (M4)"])
        for want in ("iPad Air 13-inch (M3)", "iPad-Air-13-inch-M3"):
            p = run(ipads, "23F77", ["--device", want, "--with-name"])
            self.assertEqual(p.returncode, 0, (want, p.stderr))
            self.assertEqual(p.stdout.rstrip("\n").split(" ", 2)[2], "iPad Air 13-inch (M3)", want)

    # ReviewerWalkUITests uses the iPad Air 11-inch (M3), also selectable as ipad-air-11.
    @_fork_case("IOSSimRuntimeTest")
    def test_ipad_air_11_takes_the_ipad_of_the_december_rejection(self):
        ipads = {"runtimes": [runtime("26.5", "23F77", phones=SIZES + ("iPad Air 11-inch (M3)", "iPad Pro 13-inch (M4)"))]}
        for want in ("ipad-air-11", "iPad Air 11-inch (M3)", "iPad-Air-11-inch-M3", "iPad,Air,11-inch,(M3)"):
            p = run(ipads, "23F77", ["--device", want, "--with-name"])
            self.assertEqual(p.returncode, 0, (want, p.stderr))
            self.assertEqual(p.stdout.rstrip("\n").split(" ", 2)[1:],
                             ["com.apple.CoreSimulator.SimDeviceType.iPad-Air-11-inch-M3", "iPad Air 11-inch (M3)"], want)
        p = run(DEVICE_LISTING, "23F77", ["--device", "ipad-air-11"])
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("no iPad Air 11-inch (M3); available iPad types: iPad Pro 11-inch (M5), iPad mini (A17 Pro)", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_the_sim_step_uses_project_device_families_on_every_app_review_ipad(self):
        # The shared CI script must let the app target declare its device families. An override
        # here would make review iPads exercise a different binary from the shipping target.
        script = SCRIPT.read_text()
        self.assertNotRegex(script, r"\bTARGETED_DEVICE_FAMILY\s*=")

    @_fork_case("IOSSimRuntimeTest")
    def test_ipad_13_without_one_fails_with_the_ipads_it_has(self):
        p = run(DEVICE_LISTING, "23F77", ["--device", "ipad-13"])
        self.assertNotEqual(p.returncode, 0)
        self.assertEqual(p.stdout, "")
        self.assertIn("none of iPad Pro 13-inch (M5), iPad Pro 13-inch (M4), iPad Air 13-inch (M3)", p.stderr)
        self.assertIn("available iPad types: iPad Pro 11-inch (M5), iPad mini (A17 Pro)", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_app_review_ipads_match_the_app_review_gates_ipad_list(self):
        sys.path.insert(0, str(HELPER.parent))
        try:
            import ios_sim_runtime
        finally:
            sys.path.pop(0)
        gate = (ROOT / "cmux-next-ios/scripts/app_review_pick_simulator.py").read_text()
        self.assertIn('"ipad": ' + json.dumps(list(ios_sim_runtime.IPAD_REVIEW)), gate)

    @_fork_case("IOSSimRuntimeTest")
    def test_review_devices_run_the_native_app_and_extensions(self):
        project = (ROOT / "cmux-next-ios/project.yml").read_text()
        families = re.findall(r'^        TARGETED_DEVICE_FAMILY: "([^"]+)"', project, re.MULTILINE)
        # The app and its extensions (both notification extensions, the Share extension, ...): each on iPhone and iPad.
        self.assertEqual(families, ["1,2"] * 5)
        self.assertIn("UISupportedInterfaceOrientations~ipad:", project)
        workflow = (ROOT / ".github/workflows/ios-review-gate.yml").read_text()
        commands = "\n".join(line for line in workflow.splitlines() if not line.lstrip().startswith("#"))
        self.assertNotRegex(commands, r"\bTARGETED_DEVICE_FAMILY\s*=")

    @_fork_case("IOSSimRuntimeTest")
    def test_step_script_does_not_override_the_app_device_family(self):
        # The app project owns TARGETED_DEVICE_FAMILY. The simulator step only selects a device.
        self.assertNotRegex(SCRIPT.read_text(), r"\bTARGETED_DEVICE_FAMILY\s*=")

    @_fork_case("IOSSimRuntimeTest")
    def test_an_ipad_mini_stands_in_for_an_unfolded_foldable(self):
        for want in ("iPad mini (A17 Pro)", "iPad-mini-A17-Pro"):
            p = run(DEVICE_LISTING, "23F77", ["--device", want, "--with-name"])
            self.assertEqual(p.returncode, 0, (want, p.stderr))
            self.assertEqual(p.stdout.rstrip("\n").split(" ", 2)[2], "iPad mini (A17 Pro)", want)

    # 2026-11-17: owned minis carry iOS 27.0 (24A434) beside the 26.5 pin, and Xcode 26.6 runs it, so the
    # workflows' "newest runtime" moved runs to iOS 27. --prefer-pin keeps them on the pin where it exists.
    @_fork_case("IOSSimRuntimeTest")
    def test_prefer_pin_keeps_the_pin_beside_a_newer_runtime(self):
        p = run(TWO_RUNTIMES, None, ("--prefer-pin",))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[0], "com.apple.CoreSimulator.SimRuntime.iOS-26-5")

    @_fork_case("IOSSimRuntimeTest")
    def test_prefer_pin_falls_back_to_the_newest_without_the_pin(self):
        listing = {"runtimes": [runtime("26.3", "23D8133"), runtime("27.0", "24A434")]}
        p = run(listing, None, ("--prefer-pin", "--runtime-only"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-0")

    @_fork_case("IOSSimRuntimeTest")
    def test_prefer_env_overrides_the_pin_file(self):
        p = run(TWO_RUNTIMES, None, ("--prefer-pin", "--runtime-only"), prefer="24A434")
        self.assertEqual(p.stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-0")

    @_fork_case("IOSSimRuntimeTest")
    def test_strict_declaration_wins_over_prefer(self):
        # An explicit CMUX_CI_IOS_SIM_RUNTIME takes precedence over --prefer-pin.
        p = run(TWO_RUNTIMES, "24A434", ("--prefer-pin", "--runtime-only"))
        self.assertEqual(p.stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-0")
        p = run({"runtimes": [runtime("27.0", "24A434")]}, "23F77", ("--prefer-pin",))
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("declared iOS simulator runtime 23F77", p.stderr)

    @_fork_case("IOSSimRuntimeTest")
    def test_prefer_pin_keeps_device_and_with_name(self):
        listing = {"runtimes": DEVICE_LISTING["runtimes"] + [runtime("27.0", "24A434", phones=SIZES)]}
        p = run(listing, None, ("--prefer-pin", "--device", "iPhone 16e", "--with-name"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[0], "com.apple.CoreSimulator.SimRuntime.iOS-26-5")
        self.assertTrue(p.stdout.rstrip().endswith("iPhone 16e"), p.stdout)

    # 2026-12-01: a host had iOS 27.2's iPhone19,4 runtime (only iPhone Duo) beside the standard 27.2
    # one; device=iPhone,17,Pro took the newest and failed (or, unnamed, ran on the Duo).
    @_fork_case("IOSSimRuntimeTest")
    def test_device_takes_the_newest_runtime_that_has_it(self):
        duo = runtime("27.2", "24B91016s", phones=("iPhone Duo",))
        duo["identifier"] += "-iPhone19-4"
        listing = {"runtimes": [runtime("26.5", "23F77"), runtime("27.2", "24B8117"), duo]}
        p = run(listing, None, ("--device", "iPhone,17,Pro"))
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split(), ["com.apple.CoreSimulator.SimRuntime.iOS-27-2",
                                            "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro"])
        # Declared builds stay strict: the Duo-only build declared alone still fails with the phones it has.
        p = run(listing, "24B91016s", ("--device", "iPhone,17,Pro"))
        self.assertNotEqual(p.returncode, 0)
        self.assertIn("available iPhone types: iPhone Duo", p.stderr)
        # Declared builds where one has the phone: that one.
        p = run(listing, "24B91016s 23F77", ("--device", "iPhone,17,Pro", "--runtime-only"))
        self.assertEqual(p.stdout.strip(), "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4")
        p = run(listing, "24B91016s 23F77", ("--device", "iPhone,17,Pro"))
        self.assertEqual(p.stdout.split()[0], "com.apple.CoreSimulator.SimRuntime.iOS-26-5")

    @_fork_case("IOSSimRuntimeTest")
    def test_runtime_only_prints_one_identifier(self):
        p = run(TWO_RUNTIMES, "23F77", ("--runtime-only",))
        self.assertEqual(p.stdout.split(), ["com.apple.CoreSimulator.SimRuntime.iOS-26-5"])

    @_fork_case("IOSSimRuntimeTest")
    def test_pin_file_names_valid_builds(self):
        text = (ROOT / "scripts/ci/ios-sim-runtime-pin.txt").read_text()
        builds = [line.split("#", 1)[0].strip() for line in text.splitlines()]
        self.assertEqual([b for b in builds if b], ["23F77"])

    @_fork_case("IOSSimRuntimeTest")
    def test_unknown_option_is_refused(self):
        p = run(TWO_RUNTIMES, None, ("--newest",))
        self.assertNotEqual(p.returncode, 0)

    @_fork_case("IOSSimRuntimeTest")
    def test_no_workflow_picks_the_newest_runtime_itself(self):
        # The class detector: a workflow that sorts or max()es `simctl list runtimes` output picks iOS 27 on a
        # host that has it beside the pin. Pick through scripts/ci/ios_sim_runtime.py --prefer-pin instead.
        offenders = [str(path.relative_to(ROOT)) for path in sorted(WORKFLOWS.glob("*.y*ml"))
                     if NEWEST_PICK.search(path.read_text())]
        self.assertEqual(offenders, [])

    @_fork_case("IOSSimRuntimeTest")
    def test_fallback_skips_the_two_display_phone(self):
        # The iOS 27.2 runtime lists iPhone Duo last; its screenshots refuse without --display.
        phones = ("iPhone 18 Pro", "iPhone 18", "iPhone Duo")
        p = run({"runtimes": [runtime("27.2", "24C5", phones=phones)]}, "24C5")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[1], "com.apple.CoreSimulator.SimDeviceType.iPhone-18")

    @_fork_case("IOSSimRuntimeTest")
    def test_two_display_phone_is_the_fallback_only_when_alone(self):
        p = run({"runtimes": [runtime("27.2", "24C5", phones=("iPad Pro", "iPhone Duo"))]}, "24C5")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.split()[1], "com.apple.CoreSimulator.SimDeviceType.iPhone-Duo")

    @_fork_case("IOSSimRuntimeTest")
    def test_step_script_names_the_primary_display_for_screens_and_recordings(self):
        text = SCRIPT.read_text()
        self.assertIn("(primary)", text)
        # A background recorder needs the flag computed in the foreground so SIGINT reaches xcrun.
        # Accept the saved flag only for the same simulator and device set, immediately after lookup.
        lines = text.splitlines()
        for index, line in enumerate(lines):
            if "xcrun simctl" in line and ("screenshot" in line or "recordVideo" in line):
                if 'recordVideo ${rec_display:+"$rec_display"}' in line:
                    self.assertIn('xcrun simctl --set "$sims" io "$udid" recordVideo', line)
                    self.assertGreater(index, 0)
                    self.assertEqual(lines[index - 1].strip(), 'rec_display="$(sim_display "$udid" "$sims")"')
                elif 'screenshot ${display:+"$display"}' in line:
                    # Both screenshot paths use the wrapper's saved display. Exercise both below.
                    self.assertIn('xcrun simctl --set "$sims" io "$2" screenshot', line)
                else:
                    self.assertTrue("sim_display" in line or "--display" in line or "$probe" in line, line)

    @_fork_case("IOSSimRuntimeTest")
    def test_direct_and_staged_screenshots_use_the_selected_devices_display(self):
        text = SCRIPT.read_text()
        start = text.index("\nsimctl() {")
        wrapper = text[start:text.index("\n}", start) + 2]
        # Exercise the real wrapper with a fake device set, no simulator and a temporary output root.
        harness = r'''
sims="test set"
sim_display() { [[ "$1" == phone && "$2" == "$sims" ]] && echo --display=7; }
sim_path_on_boot_volume() { [[ "$mode" == direct ]]; }
sim_io_root() { pwd; }
xcrun() {
    printf '%s\n' "$@"
    touch "${@: -1}"
}
simctl io phone screenshot --type=png "$PWD/result.png"
'''
        for mode in ("direct", "staged"):
            with self.subTest(mode=mode), tempfile.TemporaryDirectory() as tmp:
                result = subprocess.run(["bash", "-eu", "-c", wrapper + harness], cwd=tmp,
                                        env={**os.environ, "mode": mode}, text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                args = result.stdout.splitlines()
                self.assertEqual(args[:-1], ["simctl", "--set", "test set", "io", "phone",
                                             "screenshot", "--display=7", "--type=png"])
                dest = pathlib.Path(tmp) / "result.png"
                self.assertTrue(dest.is_file())
                self.assertEqual(pathlib.Path(args[-1]).resolve() == dest.resolve(), mode == "direct")

    @_fork_case("IOSSimRuntimeTest")
    def test_step_script_selects_through_the_helper(self):
        text = SCRIPT.read_text()
        self.assertIn("python3 -I scripts/ci/ios_sim_runtime.py", text)
        # Chosen before the build, so a host without the runtime fails in seconds.
        self.assertLess(text.index("scripts/ci/ios_sim_runtime.py"), text.index("# --- Build ---"))
        self.assertNotIn('rts.sort(', text)


_FORK_CLASSES.update({"IOSSimRuntimeTest": IOSSimRuntimeTest})


if __name__ == "__main__":
    unittest.main()
