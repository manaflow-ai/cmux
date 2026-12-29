#!/usr/bin/env python3
"""Exercise the simulator entrypoint with tool doubles; no native build or launch.

Run on the Linux fleet: python3 scripts/ci/tests/test_ios_sim_release_build.py
Set CMUX_IOS_SIM_SCRIPT to a saved base script to demonstrate the missing route.
The copied entrypoint is unchanged. Only its external tools and FFI dependency
are replaced in a disposable fixture. This tests routing, not Swift compilation.
"""

import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import concurrent.futures
import math
import multiprocessing
import multiprocessing.util
import threading
import time
import unittest
from unittest import mock
import zipfile


ROOT = Path(__file__).resolve().parents[3]
SCRIPT = Path(os.environ.get("CMUX_IOS_SIM_SCRIPT", ROOT / "scripts/ci/cmux-next-ios-sim.sh")).resolve()

TOOL = r'''
import json, os, pathlib, sys, zipfile
name, *args = sys.argv[1:]
root = pathlib.Path(os.environ["FIXTURE_ROOT"])
with (root / "calls.jsonl").open("a") as f:
    f.write(json.dumps([name, *args]) + "\n")
if name == "curl":
    pathlib.Path(args[args.index("-o") + 1]).write_text("fixture download")
elif name == "shasum":
    print(os.environ["FIXTURE_XCODEGEN_SHA"] + "  archive")
elif name == "unzip":
    target = pathlib.Path(args[args.index("-d") + 1]) / "xcodegen/bin/xcodegen"
    target.parent.mkdir(parents=True)
    target.write_text("#!/usr/bin/env bash\nfixture_tool xcodegen \"$@\"\n")
    target.chmod(0o755)
elif name == "git":
    if args[:1] == ["diff"]:
        sys.exit(1)  # pair-e2e keeps the Mac app's DerivedData only for a clean tree: the fixture keeps none
    assert args in (["rev-parse", "HEAD"], ["rev-parse", "--short=8", "HEAD"]), args
    print("a" * (8 if "--short=8" in args else 40))  # --short=8: pair-e2e's Mac app tag
elif name == "hostname":
    print("fixture")
elif name == "sysctl":
    print("8")
elif name == "sw_vers":
    print("26.0")
elif name == "xcodegen":
    assert args == ["generate", "-q"], args
    print("fixture project generated")
    sys.exit(int(os.environ.get("FIXTURE_XCODEGEN_FAILURE", "0")))
elif name == "ffi":
    print("fixture FFI built")
    sys.exit(int(os.environ.get("FIXTURE_FFI_FAILURE", "0")))
elif name == "xcodebuild":
    if args == ["-version"]:
        print("Xcode fixture")
    elif "-resolvePackageDependencies" in args:
        print("Resolved source packages")  # swiftpm-binary-module-guard.sh resolves before the build
    else:
        failure = int(os.environ.get("FIXTURE_BUILD_FAILURE", "0"))
        if failure:
            print("error: fixture compile failure\n** BUILD FAILED **")
            sys.exit(failure)
        config = args[args.index("-configuration") + 1]
        dd = pathlib.Path(args[args.index("-derivedDataPath") + 1])
        app = dd / "Build/Products" / (config + "-iphonesimulator") / "CmuxMobileApp.app"
        app.mkdir(parents=True)
        (app / "CmuxMobileApp").write_text("fixture executable")
        print("** BUILD SUCCEEDED **")
elif name == "ditto":
    app, archive = map(pathlib.Path, args[-2:])
    with zipfile.ZipFile(archive, "w") as z:
        for path in app.rglob("*"):
            if path.is_file():
                z.write(path, path.relative_to(app.parent))
elif name == "zip":
    assert args == ["-qr", "-1", "-n", ".png:.mp4:.jpg:.jpeg:.zip:.gz", "evidence.zip", ".", "-x", "evidence.zip"], args
    with zipfile.ZipFile("evidence.zip", "w") as z:
        for path in pathlib.Path(".").rglob("*"):
            if path.is_file() and path.name != "evidence.zip":
                z.write(path, path)
elif name == "xcrun":
    # Legacy modes must still select their runtime before building. Every other
    # simctl invocation is a test failure, especially in compile-only mode.
    if args == ["simctl", "list", "-j", "runtimes", "devicetypes"]:
        print("{}")
    elif args[:2] == ["simctl", "--set"] and args[3:5] == ["create", "cmux-next-ios-sim"]:
        # The step's iPhone is made in its own set before the build (sim_create), so a creation that cannot
        # succeed fails in seconds; the cleanup trap then empties that set.
        print("F1C70000-0000-4000-8000-000000000001")
    elif args[:2] == ["simctl", "--set"] and args[3:] in (["shutdown", "all"], ["delete", "all"]):
        pass
    else:
        raise SystemExit("unexpected simulator operation: " + repr(args))
else:
    raise SystemExit("unexpected tool: " + name)
'''

CACHE_TOOL = r'''
import json, os, pathlib, sys
root = pathlib.Path(os.environ["FIXTURE_ROOT"])
name, *args = sys.argv[1:]
with (root / "calls.jsonl").open("a") as f:
    f.write(json.dumps(["cache", name, *args]) + "\n")
if name == "key":
    pathlib.Path(args[1]).write_text("{}\n")
    print("b" * 64)
elif name == "restore":
    if os.environ.get("FIXTURE_CACHE_MODE") != "hit":
        raise SystemExit(1)
    app = pathlib.Path(args[0]) / "cmux-next-ios/CmuxMobileKit"
    (app / "Frameworks/CmuxMobileLinkFFI.xcframework").mkdir(parents=True)
    (app / "Frameworks/CmuxMobileLinkFFI.xcframework/Info.plist").write_text("fixture")
    (app / "Sources/CmuxMobileLinkFFI").mkdir(parents=True)
    (app / "Sources/CmuxMobileLinkFFI/CmuxMobileLinkFFI.swift").write_text("fixture")
elif name == "probe":
    pathlib.Path(args[1]).write_text("{}\n")
elif name == "store":
    pass
elif name == "build":
    # build ROOT RC CMD...: runs the FFI build (on a miss) and writes its exit code to RC.
    import subprocess
    rc = subprocess.call(args[2:], cwd=args[0])
    pathlib.Path(args[1]).write_text(str(rc) + "\n")
else:
    raise SystemExit("unexpected cache operation: " + name)
'''


# What the entrypoint loads from the repo: `source "$(dirname "${BASH_SOURCE[0]}")/X"` and other script-relative
# paths, and repo-relative `scripts/...` .sh/.py files it sources or runs. Followed through every sourced .sh file,
# so a helper a sourced file loads (swiftpm-binary-module-guard.sh -> github-egress-direct.sh) counts too.
SCRIPT_RELATIVE = re.compile(r'\$\(dirname "\$\{BASH_SOURCE\[0\]\}"\)/([\w./-]+\.(?:sh|py))')
REPO_RELATIVE = re.compile(r'(?<![\w./-])(scripts/[\w./-]+\.(?:sh|py))')


def repo_references(start="scripts/ci/cmux-next-ios-sim.sh", source=None):
    """Repo-relative paths of every file `start` (and what it sources) loads, that exist in this checkout."""
    found, todo = set(), [(start, source)]
    while todo:
        rel, path = todo.pop()
        text = (path or ROOT / rel).read_text()
        here = Path(rel).parent
        for line in text.splitlines():
            if line.lstrip().startswith("#"):
                continue
            names = [os.path.normpath(here / m) for m in SCRIPT_RELATIVE.findall(line)]
            names += REPO_RELATIVE.findall(line)
            for name in names:
                if name not in found and (ROOT / name).is_file():
                    found.add(name)
                    if name.endswith(".sh"):
                        todo.append((name, None))
    return sorted(found)


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_IOS_TPL = None
_IOS_TPL_PID = None


def _ensure_ios_tpl():
    global _IOS_TPL, _IOS_TPL_PID
    if _IOS_TPL is not None and _IOS_TPL[0].exists():
        return _IOS_TPL
    tpl = Path(tempfile.mkdtemp(prefix="ios-release-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda d=tpl, owner=owner_pid: shutil.rmtree(d, True) if os.getpid() == owner else None,
        exitpriority=0,
    )
    script = tpl / "scripts/ci/cmux-next-ios-sim.sh"
    script.parent.mkdir(parents=True)
    shutil.copyfile(SCRIPT, script)
    guard = tpl / "scripts/cmux-next/lib/fleet-only.sh"
    guard.parent.mkdir(parents=True)
    guard.write_text("cmux_next_require_fleet() { :; }\n", encoding="utf-8")
    ffi = tpl / "cmux-next-ios/rust/scripts/build-xcframework.sh"
    ffi.parent.mkdir(parents=True)
    ffi.write_text('printf \'["ffi"]\\n\' >> "$FIXTURE_ROOT/calls.jsonl"\nprintf "fixture FFI built\\n"\nexit "${FIXTURE_FFI_FAILURE:-0}"\n', encoding="utf-8")
    cache = tpl / "scripts/ci/ios_ffi_cache.py"
    cache.parent.mkdir(parents=True, exist_ok=True)
    cache.write_text(CACHE_TOOL, encoding="utf-8")
    (script.parent / "lib").mkdir()
    for lib in ("ios-sim-reduce-motion.sh", "ios-sim-appearance.sh", "ios-sim-keyboard.sh"):
        shutil.copyfile(SCRIPT.parent / "lib" / lib, script.parent / "lib" / lib)
    # The pinned XcodeGen fetch (fetch-xcodegen.sh, #58050) as a double: the fixture's xcodegen, no download.
    (script.parent / "fetch-xcodegen.sh").write_text(
        'mkdir -p "$3/xcodegen/bin"\n'
        "printf '#!/usr/bin/env bash\\nfixture_tool xcodegen \"$@\"\\n' >\"$3/xcodegen/bin/xcodegen\"\n"
        'chmod +x "$3/xcodegen/bin/xcodegen"\n'
        'echo "$3/xcodegen/bin/xcodegen"\n',
        encoding="utf-8",
    )
    (script.parent / "ios_sim_runtime.py").write_text(
        "import json, sys\njson.load(sys.stdin)\nprint('fixture-runtime fixture-device')\n",
        encoding="utf-8",
    )
    for rel in repo_references(source=SCRIPT):
        if not (tpl / rel).exists():
            (tpl / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / rel, tpl / rel)
    (tpl / "developer").mkdir()
    (tpl / "tool.py").write_text(TOOL, encoding="utf-8")
    sha = re.search(r"^xcodegen_sha256=(\w+)$", SCRIPT.read_text(encoding="utf-8"), re.MULTILINE).group(1)
    _IOS_TPL = (tpl, sha)
    _IOS_TPL_PID = owner_pid
    return _IOS_TPL


def setUpModule():
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_ios_tpl()


def tearDownModule():
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


class ReleaseBuildTests(unittest.TestCase):
    def setUp(self):
        tpl, xcodegen_sha = _ensure_ios_tpl()
        self.temp = tempfile.TemporaryDirectory(prefix="ios-release-route-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name) / "ws"
        shutil.copytree(tpl, self.root)
        self.script = self.root / "scripts/ci/cmux-next-ios-sim.sh"
        self.developer = self.root / "developer"
        self.tool = self.root / "tool.py"
        self.bash_env = self.root / "bash-env.sh"
        def _make_bash_env(tool_path):
            py_cmd = shlex.quote(sys.executable) + " -IS " + shlex.quote(str(tool_path))
            fast = (
                f'fixture_tool() {{ {py_cmd} "$@"; }}\n'
                + r'''hostname() { if [ "$#" -eq 0 ]; then printf '["hostname"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf 'fixture
'; else fixture_tool hostname "$@"; fi; }
sysctl() { if [ "$#" -eq 2 ] && [ "$1" = "-n" ] && [ "$2" = "hw.ncpu" ]; then printf '["sysctl", "-n", "hw.ncpu"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf '8
'; else fixture_tool sysctl "$@"; fi; }
sw_vers() { if [ "$#" -eq 1 ] && [ "$1" = "-productVersion" ]; then printf '["sw_vers", "-productVersion"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf '26.0
'; else fixture_tool sw_vers "$@"; fi; }
git() { if [ "$#" -eq 2 ] && [ "$1" = "rev-parse" ] && [ "$2" = "HEAD" ]; then printf '["git", "rev-parse", "HEAD"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
'; elif [ "$#" -eq 3 ] && [ "$1" = "rev-parse" ] && [ "$2" = "--short=8" ] && [ "$3" = "HEAD" ]; then printf '["git", "rev-parse", "--short=8", "HEAD"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf 'aaaaaaaa
'; else fixture_tool git "$@"; fi; }
xcodegen() { if [ "$#" -eq 2 ] && [ "$1" = "generate" ] && [ "$2" = "-q" ]; then printf '["xcodegen", "generate", "-q"]
' >> "$FIXTURE_ROOT/calls.jsonl"; printf 'fixture project generated
'; return "${FIXTURE_XCODEGEN_FAILURE:-0}"; else fixture_tool xcodegen "$@"; fi; }
'''
            )
            return fast + "".join(
                f'{name}() {{ fixture_tool {name} "$@"; }}\n'
                for name in ("curl", "shasum", "unzip", "xcodebuild", "ditto", "zip", "xcrun")
            )
        self._make_bash_env = _make_bash_env
        self.bash_env.write_text(_make_bash_env(self.tool), encoding="utf-8")
        self.env = {
            **os.environ,
            "BASH_ENV": str(self.bash_env),
            "FIXTURE_ROOT": str(self.root),
            "FIXTURE_XCODEGEN_SHA": xcodegen_sha,
            "DEVELOPER_DIR": str(self.developer),
            "TMPDIR": str(self.root),
            "CMUX_CI_CACHE_DIR": str(self.root / "cache"),
            "FIXTURE_CACHE_MODE": "miss",
        }
        self.out = self.root / "artifacts/ios-sim"

    def run_script(self, *args, **env):
        return subprocess.run(
            ["bash", str(self.script), *args], cwd=self.root,
            env={**self.env, **env}, capture_output=True, text=True, timeout=30,
        )

    def calls(self):
        path = self.root / "calls.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def build_call(self):
        # -version and the SwiftPM guard's -resolvePackageDependencies (swiftpm-binary-module-guard.sh) are not builds.
        builds = [c for c in self.calls() if c[0] == "xcodebuild" and c[1:] != ["-version"]
                  and "-resolvePackageDependencies" not in c]
        self.assertEqual(len(builds), 1, self.calls())
        return builds[0]

    def assert_evidence(self, result, expected_status, logs):
        self.assertEqual(result.returncode, expected_status, result.stdout + result.stderr)
        with zipfile.ZipFile(self.out / "evidence.zip") as archive:
            self.assertIn("SUMMARY.md", archive.namelist())
            self.assertIn(f"- exit status: {expected_status}", archive.read("SUMMARY.md").decode())
            for log in logs:
                self.assertIn(log, archive.namelist())
                self.assertTrue(archive.read(log))

    def test_the_fixture_holds_every_file_the_script_loads(self):
        # A helper the entrypoint sources or runs but the fixture lacks fails every route at that line (#3414's
        # swiftpm-binary-module-guard.sh and ios_sim_enospc.py went missing this way): copy or double them all.
        refs = repo_references(source=SCRIPT)
        self.assertIn("scripts/ci/swiftpm-binary-module-guard.sh", refs)
        self.assertIn("scripts/ci/github-egress-direct.sh", refs)
        self.assertIn("scripts/ci/ios_sim_enospc.py", refs)
        missing = [r for r in refs if not (self.root / r).is_file()]
        self.assertEqual(missing, [])

    def test_release_build_is_unsigned_compile_only_with_evidence(self):
        result = self.run_script("release-build")
        self.assert_evidence(result, 0, ["ffi.log", "xcodegen.log", "build.log"])
        command = self.build_call()
        self.assertEqual(command[command.index("-project") + 1], "cmux-next-ios/CmuxMobileApp.xcodeproj")
        self.assertEqual(command[command.index("-configuration") + 1], "Release")
        self.assertEqual(command[command.index("-destination") + 1], "generic/platform=iOS Simulator")
        self.assertEqual(command[-1], "build")
        self.assertIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertIn("CODE_SIGNING_REQUIRED=NO", command)
        self.assertFalse(any("DEBUG" in arg or "DEMO" in arg for arg in command))
        self.assertFalse(any(arg.startswith("SWIFT_ACTIVE_COMPILATION_CONDITIONS=") for arg in command))
        self.assertEqual(shlex.split((self.out / "build-command.txt").read_text()), command)
        names = [c[0] for c in self.calls()]
        self.assertLess(names.index("ffi"), names.index("xcodegen"))
        self.assertNotIn("xcrun", names)
        with zipfile.ZipFile(self.out / "evidence.zip") as archive:
            self.assertIn("CmuxMobileApp-Release-simulator.app.zip", archive.namelist())
        self.assertFalse((self.root / ".build/ios-sim/sims").exists())
        self.assertEqual(list(self.root.glob("cmux-next-ios-sim-xcodegen.*")), [])

    def test_release_build_cache_hit_skips_ffi_rebuild(self):
        result = self.run_script("release-build", FIXTURE_CACHE_MODE="hit")
        self.assert_evidence(result, 0, ["xcodegen.log", "build.log"])
        self.assertFalse(any(c[0] == "ffi" for c in self.calls()))
        cache_calls = [c for c in self.calls() if c[0] == "cache"]
        self.assertEqual([c[1] for c in cache_calls[:2]], ["key", "restore"])
        self.assertEqual(cache_calls[1][3], "b" * 64)
        self.assertIn("- FFI: ", (self.out / "SUMMARY.md").read_text())

    def test_release_build_cache_miss_rebuilds_and_probes(self):
        result = self.run_script("release-build", FIXTURE_CACHE_MODE="miss")
        self.assert_evidence(result, 0, ["ffi.log", "xcodegen.log", "build.log"])
        self.assertTrue(any(c[0] == "ffi" for c in self.calls()))
        cache_ops = [c[1] for c in self.calls() if c[0] == "cache"]
        # The probe runs alongside the FFI build, so either worker may finish first.
        self.assertEqual(cache_ops[:2], ["key", "restore"])
        self.assertEqual(len(cache_ops), 5)
        self.assertCountEqual(cache_ops[2:4], ["probe", "build"])
        self.assertEqual(cache_ops[4], "store")

    def test_release_build_sign_adhoc_keeps_the_simulator_entitlements(self):
        # An unsigned simulator app has no keychain entitlement (-34018): a rig's phone keeps no sign-in or
        # pairing identity. sign=adhoc signs it with CODE_SIGN_IDENTITY=-, so project.yml's simulator
        # entitlements are linked in; everything else is the release build's.
        result = self.run_script("release-build", "sign=adhoc")
        self.assert_evidence(result, 0, ["ffi.log", "xcodegen.log", "build.log"])
        command = self.build_call()
        self.assertEqual(command[command.index("-configuration") + 1], "Release")
        self.assertIn("CODE_SIGN_IDENTITY=-", command)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertNotIn("CODE_SIGNING_REQUIRED=NO", command)
        self.assertFalse(any("DEBUG" in arg or "DEMO" in arg for arg in command))
        self.assertIn("signing: adhoc", (self.out / "SUMMARY.md").read_text())
        with zipfile.ZipFile(self.out / "evidence.zip") as archive:
            self.assertIn("CmuxMobileApp-Release-simulator.app.zip", archive.namelist())

    def test_release_refuses_another_signing(self):
        result = self.run_script("release-build", "sign=apple")
        self.assertEqual(result.returncode, 2)
        self.assertIn("takes no further arguments but sign=adhoc", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_release_build_sign_adhoc_keeps_the_simulator_entitlements(self):
        # An unsigned simulator app has no keychain entitlement (-34018): a rig's phone keeps no sign-in or
        # pairing identity. sign=adhoc signs it with CODE_SIGN_IDENTITY=-, so project.yml's simulator
        # entitlements are linked in; everything else is the release build's.
        result = self.run_script("release-build", "sign=adhoc")
        self.assert_evidence(result, 0, ["ffi.log", "xcodegen.log", "build.log"])
        command = self.build_call()
        self.assertEqual(command[command.index("-configuration") + 1], "Release")
        self.assertIn("CODE_SIGN_IDENTITY=-", command)
        self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)
        self.assertNotIn("CODE_SIGNING_REQUIRED=NO", command)
        self.assertFalse(any("DEBUG" in arg or "DEMO" in arg for arg in command))
        self.assertIn("signing: adhoc", (self.out / "SUMMARY.md").read_text())
        with zipfile.ZipFile(self.out / "evidence.zip") as archive:
            self.assertIn("CmuxMobileApp-Release-simulator.app.zip", archive.namelist())

    def test_release_refuses_another_signing(self):
        result = self.run_script("release-build", "sign=apple")
        self.assertEqual(result.returncode, 2)
        self.assertIn("takes no further arguments but sign=adhoc", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_release_rejects_extra_arguments_before_any_work(self):
        result = self.run_script("release-build", "ui=SomeSuite")
        self.assertEqual(result.returncode, 2)
        self.assertIn("takes no further arguments", result.stderr)
        self.assertEqual(self.calls(), [])

    def test_compile_failure_retains_evidence_and_fails(self):
        result = self.run_script("release-build", FIXTURE_BUILD_FAILURE="65")
        self.assert_evidence(result, 1, ["ffi.log", "xcodegen.log", "build.log"])
        self.assertIn("fixture compile failure", (self.out / "build.log").read_text())
        self.assertNotIn("xcrun", [c[0] for c in self.calls()])
        self.assertFalse((self.out / "CmuxMobileApp-Release-simulator.app.zip").exists())

    def test_ffi_failure_keeps_evidence_without_starting_app_build(self):
        result = self.run_script("release-build", FIXTURE_FFI_FAILURE="7")
        self.assert_evidence(result, 1, ["ffi.log"])
        self.assertNotIn("xcodegen", [c[0] for c in self.calls()])
        self.assertFalse(any(c[-1] == "build" for c in self.calls()))

    def test_project_generation_failure_keeps_evidence(self):
        result = self.run_script("release-build", FIXTURE_XCODEGEN_FAILURE="7")
        self.assert_evidence(result, 1, ["ffi.log", "xcodegen.log"])
        self.assertFalse(any(c[-1] == "build" for c in self.calls()))

    def _run_isolated_case(self, idx, args, extra_env, setup_fn=None):
        tpl, _ = _ensure_ios_tpl()
        sub_root = Path(self.temp.name) / f"sub-{idx}"
        shutil.copytree(tpl, sub_root)
        sub_script = sub_root / "scripts/ci/cmux-next-ios-sim.sh"
        sub_tool = sub_root / "tool.py"
        sub_bash_env = sub_root / "bash-env.sh"
        sub_bash_env.write_text(self._make_bash_env(sub_tool), encoding="utf-8")
        if setup_fn is not None:
            setup_fn(sub_root, sub_script)
        env = {
            **self.env,
            "BASH_ENV": str(sub_bash_env),
            "FIXTURE_ROOT": str(sub_root),
            "DEVELOPER_DIR": str(sub_root / "developer"),
            "TMPDIR": str(sub_root),
            "CMUX_CI_CACHE_DIR": str(sub_root / "cache"),
            **extra_env,
        }
        result = subprocess.run(
            ["bash", str(sub_script), *args], cwd=sub_root,
            env=env, capture_output=True, text=True, timeout=30,
        )
        calls_path = sub_root / "calls.jsonl"
        calls = [json.loads(line) for line in calls_path.read_text(encoding="utf-8").splitlines()] if calls_path.exists() else []
        return sub_root, result, calls

    def test_existing_modes_still_build_demo(self):
        cases = [(), ("build",), ("test",), ("bench",), ("all",),
                 ("pair-e2e",), ("shots", "settings=-cmux-mobile-tab,settings")]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cases)) as ex:
            rows = list(ex.map(lambda item: self._run_isolated_case(item[0], item[1], {"FIXTURE_BUILD_FAILURE": "65"}),
                               enumerate(cases)))
        for args, (_sub_root, result, calls) in zip(cases, rows):
            with self.subTest(args=args):
                # Stop deliberately at the build, before the legacy launch path.
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                builds = [c for c in calls if c[0] == "xcodebuild" and c[1:] != ["-version"]
                          and "-resolvePackageDependencies" not in c]
                self.assertEqual(len(builds), 1, calls)
                command = builds[0]
                self.assertEqual(command[command.index("-configuration") + 1], "Demo")
                self.assertIn("SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) DEBUG CMUX_MOBILE_DEMO", command)
                self.assertNotIn("CODE_SIGNING_ALLOWED=NO", command)
                self.assertIn(["xcrun", "simctl", "list", "-j", "runtimes", "devicetypes"], calls)

    def fake_runtime_helper(self):
        """The runtime helper records its arguments and refuses device=nope as the real one would."""
        (self.script.parent / "ios_sim_runtime.py").write_text(
            "import json, os, sys\n"
            "json.load(sys.stdin)\n"
            "open(os.path.join(os.environ['FIXTURE_ROOT'], 'helper-argv.json'), 'w').write(json.dumps(sys.argv[1:]))\n"
            "if os.environ.get('FIXTURE_HELPER_STOP'):\n"
            "    raise SystemExit('fixture: stop at the simulator choice')\n"
            "if 'nope' in sys.argv:\n"
            "    raise SystemExit('cmux-next-ios-sim.sh: device=nope: this runtime has no such device type; "
            "available iPhone types: iPhone 16e, iPhone 17')\n"
            "print('fixture-runtime fixture-device', 'Fixture Phone (2nd generation)')\n"
        )
        # listperf and energy check that the head has the list rig before anything else.
        for rel in ("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ListStressRig.swift",
                    "cmux-next-ios/verify/feedperf/summarize.py"):
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text("# fixture\n")
        return self.root / "helper-argv.json"

    def test_device_and_reducemotion_are_taken_out_for_every_simulator_mode(self):
        self.fake_runtime_helper()
        helper_src = (self.script.parent / "ios_sim_runtime.py").read_text(encoding="utf-8")

        def _prep(sub_root, sub_script):
            (sub_script.parent / "ios_sim_runtime.py").write_text(helper_src, encoding="utf-8")
            for rel in ("cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ListStressRig.swift",
                        "cmux-next-ios/verify/feedperf/summarize.py"):
                (sub_root / rel).parent.mkdir(parents=True, exist_ok=True)
                (sub_root / rel).write_text("# fixture\n", encoding="utf-8")

        cases = [("build", "device=iPhone,16e"), ("test", "only=A/B", "reducemotion=1", "device=iPhone 16e"),
                 ("shots", "device=iPhone-SE-(3rd-generation)", "settings=-cmux-mobile-tab,settings"),
                 ("listperf", "reps=1", "device=iPhone,17,Pro,Max"), ("energy", "device=iPhone,16e", "seconds=10")]
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cases)) as ex:
            rows = list(ex.map(lambda item: self._run_isolated_case(100 + item[0], item[1], {"FIXTURE_HELPER_STOP": "1"}, _prep),
                               enumerate(cases)))
        for args, (sub_root, result, _calls) in zip(cases, rows):
            with self.subTest(args=args):
                # Each mode's own parsing accepted what was left (it refuses with exit 2 before the
                # helper runs), so the step reached the simulator choice with the device named.
                self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
                self.assertIn("fixture: stop at the simulator choice", result.stderr)
                device = next(a for a in args if a.startswith("device="))[len("device="):]
                self.assertEqual(json.loads((sub_root / "helper-argv.json").read_text(encoding="utf-8")),
                                 ["--with-name", "--device", device])

    def test_the_log_names_the_chosen_device(self):
        self.fake_runtime_helper()
        result = self.run_script("build", "device=iPhone,16e", FIXTURE_BUILD_FAILURE="65")
        self.assertIn("simulator device type: Fixture Phone (2nd generation) (fixture-device), from device=iPhone,16e",
                      result.stdout)

    def test_no_device_keeps_the_default_choice(self):
        argv = self.fake_runtime_helper()
        self.run_script("build", FIXTURE_HELPER_STOP="1")
        self.assertEqual(json.loads(argv.read_text()), ["--with-name"])

    def test_unknown_device_exits_3_with_the_list_before_the_build(self):
        self.fake_runtime_helper()
        result = self.run_script("shots", "device=nope", "settings=-cmux-mobile-tab,settings")
        self.assertEqual(result.returncode, 3, result.stdout + result.stderr)
        self.assertIn("available iPhone types: iPhone 16e, iPhone 17", result.stderr)
        self.assertFalse(any(c[0] == "xcodebuild" and c[1:] != ["-version"] for c in self.calls()))

    def test_bad_simulator_options_are_refused_before_any_work(self):
        for args, message in [(("release-build", "device=iPhone,16e"), "boots no simulator"),
                              (("shots", "reducemotion=0", "a=b"), "only reducemotion=1"),
                              (("build", "device=iPhone,16e", "device=iPhone,17"), "device= given twice"),
                              (("build", "device=iPhone;rm"), "device= wants")]:
            with self.subTest(args=args):
                result = self.run_script(*args)
                self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
                self.assertIn(message, result.stderr)


FAKE_XCRUN = r"""#!/usr/bin/env bash
# simctl [--set SET] spawn UDID defaults write|read ... / notifyutil: records the call, answers the read.
# FIXTURE_READ_BACK holds one answer per line: the Nth read gets line N, every read past the last gets the last.
# FIXTURE_WRITE_FAILS=N: the first N writes exit 7.
printf '%s\n' "$*" >>"$FIXTURE_CALLS"
case "$*" in
  *"defaults write com.apple.Accessibility ReduceMotionEnabled -bool true")
    [ "$(grep -c 'defaults write com.apple.Accessibility' "$FIXTURE_CALLS")" -gt "${FIXTURE_WRITE_FAILS:-0}" ] || exit 7 ;;
  *"defaults read com.apple.Accessibility ReduceMotionEnabled")
    n="$(grep -c 'defaults read com.apple.Accessibility ReduceMotionEnabled' "$FIXTURE_CALLS")"
    lines="$(printf '%s\n' "$FIXTURE_READ_BACK" | wc -l | tr -d ' ')"
    [ "$n" -le "$lines" ] || n="$lines"
    printf '%s\n' "$FIXTURE_READ_BACK" | sed -n "${n}p" ;;
esac
"""

# The pause between attempts: recorded, never waited out.
FAKE_SLEEP = r"""#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >>"$FIXTURE_CALLS"
"""


class ReduceMotionTests(unittest.TestCase):
    """reducemotion=1: the simulator write and read-back, and the app's own launch line, each fail with exit 3."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ios-sim-reduce-motion-test-")
        self.addCleanup(self.temp.cleanup)
        self.dir = Path(self.temp.name)
        for name, text in (("xcrun", FAKE_XCRUN), ("sleep", FAKE_SLEEP)):
            (self.dir / name).write_text(text)
            (self.dir / name).chmod(0o755)
        self.calls = self.dir / "calls"
        self.lib = SCRIPT.parent / "lib/ios-sim-reduce-motion.sh"

    def bash(self, body, read_back="1", write_fails=0):
        env = {**os.environ, "PATH": f"{self.dir}:{os.environ['PATH']}", "FIXTURE_CALLS": str(self.calls),
               "FIXTURE_READ_BACK": read_back, "FIXTURE_WRITE_FAILS": str(write_fails)}
        return subprocess.run(["bash", "-c", f"set -euo pipefail; source {shlex.quote(str(self.lib))}; {body}"],
                              env=env, capture_output=True, text=True, timeout=30)

    WRITE = "spawn UDID1 defaults write com.apple.Accessibility ReduceMotionEnabled -bool true"
    READ = "spawn UDID1 defaults read com.apple.Accessibility ReduceMotionEnabled"

    def calls_of(self, suffix):
        return [c for c in self.calls.read_text().splitlines() if c.endswith(suffix)]

    def test_write_then_read_back_inside_the_simulator(self):
        # A first read of 1 that still reads 1 after the settle: one write, two reads, nothing on stderr.
        p = self.bash('v="$(sim_reduce_motion UDID1 /sims)"; echo "value=$v"')
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("value=1", p.stdout)
        self.assertEqual(p.stderr, "")
        calls = self.calls.read_text().splitlines()
        self.assertEqual(calls, [
            "simctl --set /sims " + self.WRITE,
            "simctl --set /sims spawn UDID1 notifyutil -p com.apple.accessibility.reduce.motion.status",
            "simctl --set /sims " + self.READ,
            "sleep 5",
            "simctl --set /sims " + self.READ,
        ])

    def test_a_1_the_simulator_resets_after_boot_is_written_again(self):
        # iOS 27.2 read back 1 at once, then reset the domain a few seconds after boot: the app launched
        # with isReduceMotionEnabled=false. A 1 that is gone after the settle is a miss; the next write sticks.
        p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }; echo "value=$v"',
                      "1\n0\n1\n1")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("value=1", p.stdout)
        self.assertEqual((len(self.calls_of(self.WRITE)), len(self.calls_of(self.READ))), (2, 4))
        self.assertEqual(self.calls_of("sleep 5"), ["sleep 5", "sleep 5"])
        self.assertIn("attempt 1 of 15: ReduceMotionEnabled read back '1, then 0 after 5 s'", p.stderr)
        self.assertIn("read back 1 on attempt 2 of 15", p.stderr)
        # A 1 that never stays fails, and says so.
        self.calls.unlink()
        p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }', "1\n0\n" * 15)
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn("last value: '1, then 0 after 5 s'", p.stderr)

    def test_a_late_1_passes_after_writing_again(self):
        # A just-made iPhone once read back 0 right after the write. Each attempt writes again,
        # after a pause, and the read that gives 1 ends it.
        p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }; echo "value=$v"',
                      "0\n0\n1")
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertIn("value=1", p.stdout)
        self.assertEqual(len(self.calls_of(self.WRITE)), 3)
        self.assertEqual(len(self.calls_of(self.READ)), 4)
        self.assertEqual(self.calls_of("sleep 2"), ["sleep 2", "sleep 2"])
        self.assertEqual(self.calls_of("sleep 5"), ["sleep 5"])
        self.assertIn("read back 1 on attempt 3 of 15", p.stderr)
        # Each attempt that misses says what it read.
        self.assertIn("attempt 1 of 15: ReduceMotionEnabled read back '0'", p.stderr)
        self.assertIn("attempt 2 of 15: ReduceMotionEnabled read back '0'", p.stderr)
        self.assertNotIn("attempt 3 of 15: ReduceMotionEnabled read back", p.stderr)
        # Each pause between attempts is followed by a fresh write, never by a bare re-read.
        calls = self.calls.read_text().splitlines()
        for i, call in enumerate(calls):
            if call == "sleep 2":
                self.assertTrue(calls[i + 1].endswith(self.WRITE), calls)

    def test_a_failed_write_is_tried_again_and_named_when_it_never_works(self):
        # Two failed writes, then one that sticks: the read after the third write gives 1. A write that always
        # fails is never read back; the failure names its exit status.
        p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }; echo "value=$v"',
                      write_fails=2)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertEqual((len(self.calls_of(self.WRITE)), len(self.calls_of(self.READ))), (3, 2))
        self.assertIn("read back 1 on attempt 3 of 15", p.stderr)
        self.calls.unlink()
        p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }', write_fails=99)
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertEqual((len(self.calls_of(self.WRITE)), len(self.calls_of(self.READ))), (15, 0))
        self.assertIn("last value: 'defaults write exited 7'", p.stderr)

    def test_a_read_back_other_than_1_fails_after_15_attempts(self):
        for read_back in ("0", "", "The domain/default pair does not exist"):
            with self.subTest(read_back=read_back):
                self.calls.unlink(missing_ok=True)
                p = self.bash('v="$(sim_reduce_motion UDID1)" || { echo "failed with $v"; exit 3; }', read_back)
                self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
                self.assertIn(f"failed with {read_back}\n", p.stdout)
                self.assertEqual(len(self.calls_of(self.WRITE)), 15)
                self.assertEqual(len(self.calls_of(self.READ)), 15)
                self.assertEqual(len(self.calls_of("sleep 2")), 14)
                self.assertIn(f"never read back 1 in UDID1: 15 attempts (write, then read back), 2 s apart; "
                              f"last value: '{read_back}'", p.stderr)
                self.assertIn("com.apple.Accessibility in UDID1 now:", p.stderr)
                self.assertEqual(self.calls_of("spawn UDID1 defaults read com.apple.Accessibility"),
                                 ["simctl spawn UDID1 defaults read com.apple.Accessibility"])

    def test_the_app_must_report_true(self):
        for log, verdict, status in (
            ("... [dev.cmux.mobile:accessibility] launch: isReduceMotionEnabled=true", "true", 0),
            ("... [dev.cmux.mobile:accessibility] launch: isReduceMotionEnabled=false", "false", 3),
            ("", "not logged", 3),
        ):
            with self.subTest(verdict=verdict):
                p = self.bash(f'v="$(reduce_motion_app_verdict {shlex.quote(log)})" || {{ echo "v=$v"; exit 3; }}; echo "v=$v"')
                self.assertEqual(p.returncode, status, p.stdout + p.stderr)
                self.assertIn("v=" + verdict, p.stdout)

    def test_step_turns_it_on_before_install_and_fails_with_3(self):
        text = SCRIPT.read_text()
        launch = text.index('simctl install "$udid" "$app"')
        write = text.index('rm_value="$(sim_reduce_motion "$udid" "$sims")" || {')
        check = text.index('a11y_seen="$(reduce_motion_app_verdict "$a11y_log")" || a11y_ok=0')
        self.assertLess(write, launch)
        self.assertGreater(check, launch)
        self.assertIn("exit 3", text[write:launch])
        self.assertIn('if [[ $reduce_motion -eq 1 && $a11y_ok -eq 0 ]]; then', text[check:check + 400])
        self.assertIn("exit 3", text[check:check + 400])


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_IOS_SIM_RELEASE_BUILD_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    setUpModule()
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
