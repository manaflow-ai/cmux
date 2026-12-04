#!/usr/bin/env python3
"""scripts/ios-live/host.sh: the FFI cache folder and the host's build slots.

aws-m4pro-1 (14 cores, 6 slots), 2026-12-04: every slot build said "ios-ffi cache: off (no CMUX_CI_CACHE_DIR)" and
built the Rust FFI cold (1982-4259 s), six at once, and the host sat at load 600-1000. host.sh now
  - names a CMUX_CI_CACHE_DIR for a run: the fleet worker's cmux-ci cache when it exists and is writable, else
    IOS_LIVE_ROOT/cache, and never a job identity (a slot only reads the fleet's store);
  - runs at most IOS_LIVE_BUILD_SLOTS builds at once (flocks of IOS_LIVE_ROOT/logs/build.N.lock): a test run's
    compiles through xcodebuild and cargo shims on its PATH, and up/swap/pair/phone builds through build_slot_run.
    test-without-building takes no slot. A build that waits says so once and the wait counts in the run's wait_s.

host.sh runs here for real (Linux or a Mac, no Xcode): its test tree is a clone of a scratch repo whose
scripts/ci/cmux-next-ios-sim.sh is a fake that calls `xcodebuild`, and the "real" xcodebuild and cargo after the
shims on PATH are fakes that log and wait for a release file.
"""
from __future__ import annotations

import fcntl
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST_SH = ROOT / "scripts" / "ios-live" / "host.sh"

# The step a run executes: its env to FAKE_OUT/KEY.env, then one xcodebuild (the action from FAKE_ACTION_<SLOT>).
FAKE_SIM = r'''#!/usr/bin/env bash
set -euo pipefail
key="$CMUX_CI_STEP_KEY"
{ echo "CMUX_CI_CACHE_DIR=${CMUX_CI_CACHE_DIR:-}"; echo "CI_JOB_DIR=${CI_JOB_DIR:-}"
  echo "CMUX_CI_JOB_ID=${CMUX_CI_JOB_ID:-}"; echo "PATH0=${PATH%%:*}"; echo "ARGS=$*"; } >"$FAKE_OUT/$key.env"
action="$(cat "$FAKE_OUT/$key.action" 2>/dev/null || echo build-for-testing)"
xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -quiet "$action"
# SUMMARY.md as the real step writes it (FAKE_OUT/KEY.summary instead, when the test gives one).
mkdir -p artifacts/ios-sim
if [[ -f "$FAKE_OUT/$key.summary" ]]; then cp "$FAKE_OUT/$key.summary" artifacts/ios-sim/SUMMARY.md; exit 0; fi
{ echo "# cmux-next-ios simulator step ($1)"; echo "- build: 1 s (FFI + xcodegen + Demo simulator app), bundle dev.cmux.mobile"
  [[ "$1" != test ]] || echo "- UI tests X : exit 0, passed 1, failed 0, skipped 0, xcodebuild $action 1 s, 1 s in all"
} >artifacts/ios-sim/SUMMARY.md
'''
# The "real" tool after the shims: logs start and end, holds until FAKE_OUT/release exists.
FAKE_TOOL = r'''#!/usr/bin/env bash
name="$(basename "$0")"; key="${CMUX_CI_STEP_KEY:-${FAKE_KEY:-none}}"
echo "start $name $key ${IOS_LIVE_BUILD_SLOT:-free} $*" >>"$FAKE_OUT/tools.log"
case " $* " in *" -version "*|*" -V "*|*" fetch "*) exit 0 ;; esac
while [[ ! -e "$FAKE_OUT/release" ]]; do sleep 0.05; done
echo "end $name $key" >>"$FAKE_OUT/tools.log"
'''
# The live code build that phone-build runs (scripts/live-code/ios-sim.sh build OUT CONFIG), as the tool above.
FAKE_LIVE = r'''#!/usr/bin/env bash
FAKE_KEY=phone "$FAKE_REAL_BIN/xcodebuild" live-code
mkdir -p "$2" && echo "$2/CmuxMobileApp.app" >"$2/app-path"
'''


def wait_for(pred, what: str, timeout: float = 30.0):
    end = time.time() + timeout
    while time.time() < end:
        got = pred()
        if got:
            return got
        time.sleep(0.05)
    raise AssertionError("timed out waiting for " + what)


class IosLiveBuildSlots(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-build-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.out = self.tmp / "out"
        self.out.mkdir()
        self.addCleanup(lambda: (self.out / "release").touch())  # never leave a fake build waiting
        fake_bin, self.real_bin = self.tmp / "bin", self.tmp / "realbin"
        fake_bin.mkdir()
        self.real_bin.mkdir()
        (fake_bin / "df").write_text(  # df -g as macOS prints it: 400 GiB free, over any Data floor
            '#!/usr/bin/env bash\necho "Filesystem 1G-blocks Used Available Capacity Mounted on"\n'
            'echo "/dev/disk3s5 500 100 400 20% /System/Volumes/Data"\n')
        for tool in ("xcodebuild", "cargo"):
            (self.real_bin / tool).write_text(FAKE_TOOL)
        for f in [fake_bin / "df", self.real_bin / "xcodebuild", self.real_bin / "cargo"]:
            f.chmod(0o755)
        # The scratch repo, committed in the host's fleet mirror: its sim script and live code build are fakes.
        repo = self.tmp / "repo"
        (repo / "scripts" / "ci").mkdir(parents=True)
        (repo / "scripts" / "live-code").mkdir(parents=True)
        (repo / "scripts" / "ci" / "cmux-next-ios-sim.sh").write_text(FAKE_SIM)
        (repo / "scripts" / "live-code" / "ios-sim.sh").write_text(FAKE_LIVE)
        genv = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@t", GIT_COMMITTER_NAME="t",
                    GIT_COMMITTER_EMAIL="t@t", GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
        mirror = self.tmp / "fleet-git" / "cmux.git"
        for cmd in (["init", "-q", "-b", "feat-cmux-next", str(repo)], ["-C", str(repo), "add", "-A"],
                    ["-C", str(repo), "commit", "-q", "-m", "fake"],
                    ["clone", "-q", "--mirror", str(repo), str(mirror)]):
            subprocess.run(["git", *cmd], check=True, capture_output=True, env=genv)
        self.sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True,
                                  text=True).stdout.strip()
        self.root = self.tmp / "home" / "ios-live"
        self.fleet = self.tmp / "fleet-worker" / "cache" / "cmux-ci"
        self.fleet.mkdir(parents=True)
        drop = {"IOS_LIVE_SLOT", "IOS_LIVE_PERSON", "IOS_LIVE_PAIR", "IOS_LIVE_LOCKED", "IOS_LIVE_BUILD_SLOT",
                "CMUX_CI_CACHE_DIR", "RUSTUP_TOOLCHAIN"}
        self.env = {k: v for k, v in os.environ.items() if k not in drop}
        self.env.update(
            HOME=str(self.tmp / "home"), IOS_LIVE_ROOT=str(self.root), IOS_LIVE_SUPERVISE="0",
            IOS_LIVE_SLOTS_PER_HOST="4", IOS_LIVE_MIN_FREE_GIB="40", IOS_LIVE_BUILD_SLOTS="2",
            IOS_LIVE_BUILD_POLL="0.1", IOS_LIVE_FLEET_CACHE_DIRS=f"{self.tmp}/no-such-dir {self.fleet}",
            CMUX_CI_STEP_GLAEDA_MIRROR_DIR=str(mirror.parent), FAKE_OUT=str(self.out), FAKE_REAL_BIN=str(self.real_bin),
            # A caller's job identity must never reach a slot's FFI cache (it would export and claim keys).
            CI_JOB_DIR=str(self.tmp / "job"), CMUX_CI_JOB_ID="job-1",
            PATH=f"{fake_bin}{os.pathsep}{self.real_bin}{os.pathsep}{os.environ['PATH']}", **genv_only(genv))

    def host(self, slot: int | None, *args: str, timeout: float = 60, **extra: str) -> subprocess.CompletedProcess:
        env = dict(self.env, **extra)
        if slot is not None:
            env["IOS_LIVE_SLOT"] = str(slot)
        return subprocess.run(["bash", str(HOST_SH), *args], env=env, capture_output=True, text=True, timeout=timeout)

    def start(self, slot: int, mode: str = "build", action: str = "build-for-testing", **extra: str) -> Path:
        (self.out / f"ios-live-{slot}.action").write_text(action + "\n")
        r = self.host(slot, "lease", "take", f"agent-{slot}", **extra)
        self.assertEqual(r.returncode, 0, r.stderr)
        r = self.host(slot, "test-start", f"agent-{slot}", self.sha, mode, **extra)
        self.assertEqual(r.returncode, 0, f"{r.stdout}\n{r.stderr}")
        lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
        self.assertEqual(lines[0], "device: iPhone 17 Pro (the default; device=NAME for another)", r.stdout)
        return self.root / "slots" / str(slot) / "tests" / lines[-1]

    def done(self, tdir: Path) -> dict:
        wait_for(lambda: (tdir / "rc").exists(), f"{tdir.name} to end")
        return json.loads(wait_for(lambda: (tdir / "timing.json").exists() and (tdir / "timing.json").read_text(),
                                   "timing.json"))

    def run_env(self, slot: int) -> dict:
        text = wait_for(lambda: (self.out / f"ios-live-{slot}.env").exists()
                        and (self.out / f"ios-live-{slot}.env").read_text(), "the run's env")
        return dict(line.split("=", 1) for line in text.splitlines())

    def starts(self) -> list[str]:
        log = self.out / "tools.log"
        return [ln for ln in log.read_text().splitlines() if ln.startswith("start")] if log.exists() else []

    def test_cache_dir_is_the_fleet_worker_cache_when_writable(self) -> None:
        (self.out / "release").touch()
        tdir = self.start(1)
        self.assertEqual(self.done(tdir)["rc"], 0, (tdir / "step.log").read_text())
        env = self.run_env(1)
        self.assertEqual(env["CMUX_CI_CACHE_DIR"], str(self.fleet))
        self.assertEqual(env["CI_JOB_DIR"], "")
        self.assertEqual(env["CMUX_CI_JOB_ID"], "")
        # The shims come first on the step's PATH, and the run asked for the default device.
        self.assertEqual(env["PATH0"], str(tdir / "bin"))
        self.assertEqual(env["ARGS"], "build device=iPhone,17,Pro")

    def test_cache_dir_falls_back_to_the_host_cache(self) -> None:
        (self.out / "release").touch()
        if os.geteuid() != 0:  # root writes a 0555 folder anyway
            self.fleet.chmod(0o555)
            self.addCleanup(self.fleet.chmod, 0o755)
            tdir = self.start(1)
            self.assertEqual(self.done(tdir)["rc"], 0)
            self.assertEqual(self.run_env(1)["CMUX_CI_CACHE_DIR"], str(self.root / "cache"))
            (self.out / "ios-live-1.env").unlink()
        tdir = self.start(2, IOS_LIVE_FLEET_CACHE_DIRS=str(self.tmp / "no-such-dir"))
        self.assertEqual(self.done(tdir)["rc"], 0)
        self.assertEqual(self.run_env(2)["CMUX_CI_CACHE_DIR"], str(self.root / "cache"))
        self.assertTrue((self.root / "cache").is_dir())
        # A caller's own CMUX_CI_CACHE_DIR stands.
        tdir = self.start(3, CMUX_CI_CACHE_DIR=str(self.tmp / "mine"))
        self.assertEqual(self.done(tdir)["rc"], 0)
        self.assertEqual(self.run_env(3)["CMUX_CI_CACHE_DIR"], str(self.tmp / "mine"))

    def test_third_build_waits_with_two_build_slots(self) -> None:
        a, b = self.start(1), self.start(2)
        wait_for(lambda: len(self.starts()) == 2, "two builds to start")
        c = self.start(3)
        # The third build waits: it says so once in its run log, keeps a waiting marker, and test-status says it.
        wait_for(lambda: list(c.glob("build-wait.ms.waiting.*")), "the third build to wait")
        wait_for(lambda: "ios-live: waiting for a build slot" in (c / "run.log").read_text(), "the wait line")
        status = self.host(3, "test-status", c.name).stdout.strip()
        self.assertRegex(status, r"^running \d+ waiting for a build slot$")
        # A test-without-building run takes no build slot: it starts while both are held.
        d = self.start(4, mode="test", action="test-without-building")
        wait_for(lambda: any(" ios-live-4 " in s for s in self.starts()), "test-without-building to start")
        time.sleep(0.5)
        names = [s.split()[2] for s in self.starts()]
        self.assertEqual((sorted(names[:2]), names[2:]), (["ios-live-1", "ios-live-2"], ["ios-live-4"]))
        held = [s.split()[3] for s in self.starts()]
        self.assertEqual(sorted(held[:2]), [str(self.root / "logs" / "build.1.lock"), str(self.root / "logs" / "build.2.lock")])
        self.assertEqual(held[2], "free")
        (self.out / "release").touch()
        timing = [self.done(t) for t in (a, b, c, d)]
        self.assertEqual([t["rc"] for t in timing], [0, 0, 0, 0])
        self.assertTrue(any(" ios-live-3 " in s for s in self.starts()), "the third build never ran")
        # Its wait for a build slot is in wait_s, not run_s.
        self.assertGreater(timing[2]["build_wait_s"], 0.3, timing[2])
        self.assertGreaterEqual(timing[2]["wait_s"], timing[2]["build_wait_s"])
        self.assertEqual(timing[0]["build_wait_s"], 0)
        self.assertEqual((c / "run.log").read_text().count("waiting for a build slot"), 1)
        self.assertFalse(list(c.glob("build-wait.ms.waiting.*")))

    def test_exit_0_without_proof_is_a_failure(self) -> None:
        # cmux10s-mac-mini, 2026-12-04 (runs 20261204T140113Z-59596, 20261204T140634Z-6446): the ref's sim script sourced
        # a file the commit lacked, bash 3.2 exited 0 in 1-3 s, and `ios-live test` passed with no build and no test.
        (self.out / "release").touch()
        cases = {
            1: ("- exit status: 0\n", "the step never ran"),
            2: ("# cmux-next-ios simulator step (test)\n- FFI: 3 s (built)\n", "no build line"),
            3: ("# cmux-next-ios simulator step (test)\n- build: 9 s (x)\n"
                "- UI tests A/B : exit 0, passed 0, failed 0, skipped 0, xcodebuild test 1 s\n", "0 tests executed"),
            4: ("# cmux-next-ios simulator step (test)\n- build: 9 s (x)\n"
                "- CmuxMobileKit tests (iOS simulator): exit 0, no result bundle, 3 s\n", "left no xcresult"),
        }
        runs = {}
        for slot, (summary, _) in cases.items():
            (self.out / f"ios-live-{slot}.summary").write_text(summary)
            runs[slot] = self.start(slot, mode="test")
        for slot, (_, why) in cases.items():
            timing = self.done(runs[slot])
            self.assertEqual(timing["rc"], 1, (slot, timing))
            self.assertEqual((runs[slot] / "rc").read_text().strip(), "1")
            status = self.host(slot, "test-status", runs[slot].name).stdout.split()
            self.assertEqual(status[:2], ["done", "1"], status)
            summary = self.host(slot, "test-summary", runs[slot].name).stdout
            self.assertIn("- ios-live: exit 1, no proof of a run: ", summary)
            self.assertIn(why, summary)
        # A run with its build and a test that ran stays a pass (the default fake SUMMARY.md), kit and UI alike.
        (self.out / "ios-live-1.summary").write_text(
            "# cmux-next-ios simulator step (test)\n- build: 9 s (x)\n"
            "- CmuxMobileKit tests (iOS simulator): exit 0, passed 3, failed 0, skipped 0, 3 s\n"
            "- UI tests A/B : exit 0, passed 1, failed 0, skipped 0, xcodebuild test 1 s\n")
        tdir = self.start(1, mode="test")
        self.assertEqual(self.done(tdir)["rc"], 0, (tdir / "SUMMARY.md").read_text())
        self.assertNotIn("no proof", (tdir / "SUMMARY.md").read_text())

    def test_shims_take_a_slot_only_for_a_build(self) -> None:
        (self.out / "release").touch()
        tdir = self.start(1)
        self.done(tdir)
        (self.out / "release").unlink()
        # Every build slot held by someone else: a build waits, anything else runs at once.
        held = []
        (self.root / "logs").mkdir(parents=True, exist_ok=True)
        for i in (1, 2):
            fd = os.open(self.root / "logs" / f"build.{i}.lock", os.O_RDWR | os.O_CREAT, 0o644)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held.append(fd)
        self.addCleanup(lambda: [os.close(fd) for fd in held])
        env = dict(self.env, PATH=f"{tdir / 'bin'}{os.pathsep}{self.env['PATH']}", FAKE_KEY="shim")
        cases = [
            (["xcodebuild", "-version"], False),
            (["xcodebuild", "-showBuildSettings", "-scheme", "X"], False),
            (["xcodebuild", "-resolvePackageDependencies", "-project", "p"], False),
            (["xcodebuild", "test-without-building", "-xctestrun", "x.xctestrun"], False),
            (["xcodebuild", "-scheme", "build", "-showBuildSettings"], False),  # "build" names the scheme here
            (["xcodebuild", "-scheme", "X", "build"], True),
            (["xcodebuild", "-quiet", "build-for-testing", "-scheme", "X"], True),
            (["xcodebuild", "-project", "p", "-scheme", "X", "A=B", "test"], True),
            (["xcodebuild", "-project", "p", "-scheme", "X"], True),  # no action: the default build
            (["cargo", "-V"], False),
            (["cargo", "fetch", "--locked"], False),
            (["cargo", "build", "--release"], True),
            (["cargo", "+1.95.0", "build"], True),
            (["cargo", "--color", "never", "run", "-p", "x"], True),
        ]
        for argv, builds in cases:
            if not builds:
                (self.out / "release").touch()  # the fake tool ends at once
            p = subprocess.Popen(argv, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            if builds:
                wait_for(lambda: list(tdir.glob("build-wait.ms.waiting.*")), f"{argv} to wait")
                p.terminate()
                _, err = p.communicate(timeout=10)
                self.assertIn("ios-live: waiting for a build slot", err, argv)
                self.assertFalse(list(tdir.glob("build-wait.ms.waiting.*")), "a killed wait left its marker")
            else:
                _, err = p.communicate(timeout=10)
                self.assertEqual(p.returncode, 0, f"{argv}: {err}")
                self.assertNotIn("waiting for a build slot", err, argv)
                (self.out / "release").unlink()
        # A command that holds a slot already (IOS_LIVE_BUILD_SLOT) runs a nested build without taking a second.
        (self.out / "release").touch()
        r = subprocess.run(["cargo", "build"], env=dict(env, IOS_LIVE_BUILD_SLOT="/held"), capture_output=True,
                           text=True, timeout=10)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("waiting for a build slot", r.stderr)

    def test_phone_build_waits_for_a_build_slot_and_says_so(self) -> None:
        # The bash path (build_slot_run): phone-build's live code build, its wait line on the caller's stderr.
        r = self.host(1, "lease", "take", "agent-1")
        self.assertEqual(r.returncode, 0, r.stderr)
        slot = self.root / "slots" / "1"
        # A slot that is up at the scratch commit, with the pinned xcodegen in place (phone-build needs both).
        subprocess.run(["git", "clone", "-q", "--shared", str(self.env["CMUX_CI_STEP_GLAEDA_MIRROR_DIR"]) + "/cmux.git",
                        str(slot / "src")], check=True, capture_output=True)
        (slot / "state.json").write_text(json.dumps({"base": self.sha}))
        xg = self.root / "tools" / "xcodegen-2.46.0" / "xcodegen" / "bin" / "xcodegen"
        xg.parent.mkdir(parents=True)
        xg.write_text("#!/bin/sh\nexit 0\n")
        xg.chmod(0o755)
        (self.root / "logs").mkdir(parents=True, exist_ok=True)
        held = []
        for i in (1, 2):
            fd = os.open(self.root / "logs" / f"build.{i}.lock", os.O_RDWR | os.O_CREAT, 0o644)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held.append(fd)
        # pick_xcode keeps a set DEVELOPER_DIR (Linux has no xcode-select; a Mac's git is an xcrun shim that reads it).
        xcode = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True) if shutil.which("xcode-select") else None
        env = dict(self.env, IOS_LIVE_SLOT="1", DEVELOPER_DIR=xcode.stdout.strip() if xcode and xcode.returncode == 0
                   else str(self.tmp))
        p = subprocess.Popen(["bash", str(HOST_SH), "phone-build", "agent-1"], env=env, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
        wait_for(lambda: list((slot / "logs").glob("build-wait.ms.waiting.*")), "phone-build to wait")
        self.assertEqual(self.starts(), [])
        os.close(held.pop())
        wait_for(lambda: self.starts(), "the phone build to start")
        (self.out / "release").touch()
        out, err = p.communicate(timeout=30)
        for fd in held:
            os.close(fd)
        self.assertEqual(p.returncode, 0, f"{out}\n{err}")
        self.assertEqual(err.count("ios-live: waiting for a build slot"), 1, err)
        self.assertIn("the phone build", err)
        self.assertIn(str(self.root / "logs" / "build.2.lock"), self.starts()[0])
        self.assertIn("phone-app ", out)


def genv_only(genv: dict) -> dict:
    return {k: genv[k] for k in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
                                 "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL")}


if __name__ == "__main__":
    sys.exit(unittest.main())
