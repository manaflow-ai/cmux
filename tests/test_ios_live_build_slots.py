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

IosLiveDiskCap (below): the disk cap the launchd supervisor keeps (supervisor_version 6 on). 2026-12-04: slot hosts fell
back under the 40 GiB Data floor within about 30 min of a cleanup. A cold slot build takes 25-50 GiB (src, test-src,
test-dd) and the floor only stopped new work once the volume was already under it; a client older than #74522 also wrote
warm_slots=6 / warm_every=600 into host.conf on every take. aws-m4pro-1 reached 0 bytes free and its test runs died on
ENOSPC. An old client runs its own host.sh for slot-take and test-start, so the cap lives in the supervisor and acts
through the slot leases every host.sh honours:
  - the warm keeper keeps at most 2 slots, one start per 1800 s, whatever host.conf says (test_ios_live_person_slot.sh);
  - with no room for one cold slot over the floor the supervisor holds the free cold slots (lease owner
    ios-live-disk-cap), so an old client's take gets a built slot or none, and lets them go once there is room;
  - this host.sh's slot-take hands out no cold slot without room, and says why;
  - under the floor plus one cold slot it trims finished test runs over 2 h old and the build products of free slots,
    never a held slot, a run still going, a pair or a person slot.
Those run with a fake `df -g` (FAKE_DF_FREE, or FAKE_DF_FILE's number), `lsof` (FAKE_LSOF_OPEN names a folder something
has open) and `launchctl`.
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
  echo "CMUX_CI_JOB_ID=${CMUX_CI_JOB_ID:-}"; echo "PATH0=${PATH%%:*}"; echo "ARGS=$*"
  echo "CMUX_CI_IOS_SIM_RUNTIME=${CMUX_CI_IOS_SIM_RUNTIME:-}"; } >"$FAKE_OUT/$key.env"
action="$(cat "$FAKE_OUT/$key.action" 2>/dev/null || echo build-for-testing)"
xcodebuild -project cmux-next-ios/CmuxMobileApp.xcodeproj -scheme CmuxMobileApp -quiet "$action"
# FAKE_OUT/KEY.say: lines the step prints (its log), FAKE_OUT/KEY.rc: its exit with a given summary.
[[ ! -f "$FAKE_OUT/$key.say" ]] || cat "$FAKE_OUT/$key.say" >&2
# SUMMARY.md as the real step writes it (FAKE_OUT/KEY.summary instead, when the test gives one).
mkdir -p artifacts/ios-sim
if [[ -f "$FAKE_OUT/$key.summary" ]]; then
  cp "$FAKE_OUT/$key.summary" artifacts/ios-sim/SUMMARY.md; exit "$(cat "$FAKE_OUT/$key.rc" 2>/dev/null || echo 0)"
fi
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
# The live code build that phone-build runs (scripts/live-code/ios-sim.sh build OUT CONFIG), as the tool above. With a
# stale GhosttyNextKit .pcm in OUT/dd it fails as ios-sim.sh does: xcodebuild's error in OUT/xcodebuild.log, which it
# names, and only its error lines on stderr (FAKE_OUT/live.error: another error, no stale module).
FAKE_LIVE = r'''#!/usr/bin/env bash
echo "live build $2" >>"$FAKE_OUT/live.log"
pcm="$2/dd/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules/GhosttyNextKit-EV2DREVJGM5TY038FD34H4M47.pcm"
if [[ -f "$pcm" || -f "$FAKE_OUT/live.error" ]]; then
  if [[ -f "$pcm" ]]; then
    echo "<unknown>:0: error: file '$2/dd/Build/Products/Demo-iphonesimulator/include/ghostty.h' has been modified since the module file '$pcm' was built" >"$2/xcodebuild.log"
  else
    echo "Foo.swift:1:1: error: cannot find 'bar' in scope" >"$2/xcodebuild.log"
  fi
  echo "error: emit-module command failed with exit code 1" >&2
  echo "ios-sim live code: xcodebuild failed (log $2/xcodebuild.log)" >&2
  exit 1
fi
FAKE_KEY=phone "$FAKE_REAL_BIN/xcodebuild" live-code
mkdir -p "$2" && echo "$2/CmuxMobileApp.app" >"$2/app-path"
'''

# xcrun simctl list -j runtimes devicetypes for device_say: one available iOS runtime per FAKE_RUNTIMES word
# (BUILD=VERSION), each with an iPhone 17 Pro.
FAKE_XCRUN = r'''#!/usr/bin/env python3
import json, os, sys
if sys.argv[1:4] != ["simctl", "list", "-j"]:
    sys.exit(1)
phone = [{"identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro", "name": "iPhone 17 Pro",
          "productFamily": "iPhone"}]
runtimes = []
for word in os.environ.get("FAKE_RUNTIMES", "").split():
    build, version = word.split("=")
    runtimes.append({"identifier": "com.apple.CoreSimulator.SimRuntime.iOS-" + version.replace(".", "-"),
                     "name": "iOS " + version, "version": version, "buildversion": build, "platform": "iOS",
                     "isAvailable": True, "supportedDeviceTypes": phone})
print(json.dumps({"runtimes": runtimes, "devicetypes": phone}))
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
        # The iPhone app's live code watcher, which has_live_code also looks for (#74190): without it phone-build
        # refuses with "this base has no live code".
        (repo / "cmux-next-ios" / "App").mkdir(parents=True)
        (repo / "cmux-next-ios" / "App" / "LiveCode.swift").write_text("enum LiveCodeRedraw {}\n")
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

    def test_a_build_quiet_past_the_silence_limit_is_stopped_with_a_named_stop(self) -> None:
        """2026-12-12: an ios-live pair xcodebuild sat 18.7 h with a quiet log. The slot wrapper supervises
        its build, and a build whose watched log is quiet for IOS_LIVE_SILENCE_S fails the leg (exit 124)."""
        (self.out / "release").touch()
        tdir = self.start(1)
        self.done(tdir)
        (self.out / "release").unlink()  # the fake tool now waits for ever and writes nothing to run.log
        env = dict(self.env, PATH=f"{tdir / 'bin'}{os.pathsep}{self.env['PATH']}", FAKE_KEY="quiet",
                   IOS_LIVE_SILENCE_S="1")
        t0 = time.time()
        r = subprocess.run(["xcodebuild", "-scheme", "X", "build"], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 124, r.stderr)
        self.assertIn("ios-live: STOPPED", r.stderr)
        self.assertIn("silence watchdog", r.stderr)
        self.assertLess(time.time() - t0, 25)
        # A build that ends by itself is left alone and its exit code comes back.
        (self.out / "release").touch()
        r = subprocess.run(["cargo", "build"], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)

    def quiet_build(self, watch: str) -> subprocess.Popen:
        """A fake xcodebuild that writes nothing and waits for ever, watched through WATCH, silence limit 1 s."""
        (self.out / "release").touch()
        tdir = self.start(1)
        self.done(tdir)
        (self.out / "release").unlink()
        env = dict(self.env, PATH=f"{tdir / 'bin'}{os.pathsep}{self.env['PATH']}", FAKE_KEY="quiet",
                   IOS_LIVE_SILENCE_S="1", IOS_LIVE_SILENCE_FILE=watch)
        p = subprocess.Popen(["xcodebuild", "-scheme", "X", "build"], env=env, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True)
        self.addCleanup(lambda: p.poll() is None and p.kill())
        return p

    def grows_then_stops(self, p: subprocess.Popen, log: Path) -> str:
        """LOG is written for 3 s (three silence limits) while the build runs on; then nothing writes and the build
        is stopped. Returns the stop's stderr."""
        until = time.time() + 3
        while time.time() < until:
            with log.open("a") as f:
                f.write("CompileSwift\n")
            time.sleep(0.1)
            self.assertIsNone(p.poll(), "stopped while one of its logs was still growing: " + (p.stderr.read() if p.poll() is not None else ""))
        _, err = p.communicate(timeout=30)
        self.assertEqual(p.returncode, 124, err)
        self.assertIn("silence watchdog", err)
        return err

    def test_a_build_quiet_in_one_log_and_writing_another_is_not_stopped(self) -> None:
        """2026-12-13, aws-m4pro-8 pair 1: reload.sh sends its xcodebuild to its own log and one line to the caller's,
        so the watchdog on logs/mac-build.log alone stopped a Mac app build at 1201 s that ended at 1203 s. Every
        log listed in IOS_LIVE_SILENCE_FILE counts; the build is stopped only when all of them are quiet."""
        quiet, busy = self.tmp / "mac-build.log", self.tmp / "reload.log"
        quiet.write_text("")
        err = self.grows_then_stops(self.quiet_build(f"{quiet}{os.pathsep}{busy}"), busy)
        self.assertIn(str(busy), err)  # the stop names the log that was written last

    def test_a_log_the_watched_log_names_is_watched_too(self) -> None:
        """reload.sh's one line to its caller names its log ("==> reload starting (tag: T, log: /PATH)"); when its
        usual folder is not its own it logs elsewhere and only that line says where."""
        quiet, busy = self.tmp / "mac-build.log", self.tmp / "elsewhere.log"
        quiet.write_text(f"==> reload starting (tag: livepair-x-1, log: {busy})\n")
        self.grows_then_stops(self.quiet_build(str(quiet)), busy)

    def test_a_mac_build_stopped_as_it_ended_is_kept(self) -> None:
        """The same build: stopped (exit 124) with its app built and reload.sh's last line in its log. pair-up
        cleared mac-dd and built from nothing. mac_build_ended says such a build ended; it needs both the line and
        the app."""
        root = self.tmp / "pair"
        app = root / "mac-dd" / "Build" / "Products" / "Debug" / "cmux DEV livepair-x-1.app"
        (root / "logs").mkdir(parents=True)
        log = root / "logs" / "mac-build.log"
        def ended() -> bool:
            r = subprocess.run(["bash", "-c", 'root="$1"; eval "$(sed -n "/^mac_build_ended()/,/^[}]/p" "$2")"; '
                                'declare -F mac_build_ended >/dev/null || exit 9; mac_build_ended "$3"',
                                "-", str(root), str(HOST_SH), "livepair-x-1"], capture_output=True, text=True)
            self.assertIn(r.returncode, (0, 1), r.stderr)
            return r.returncode == 0
        log.write_text("==> reload starting (tag: livepair-x-1, log: /x.log)\n==> reload succeeded in 1203s\n\n"
                       "Build complete. Pass --launch to open the app, or cmd-click the path above.\n")
        self.assertFalse(ended())  # the line with no app
        app.mkdir(parents=True)
        self.assertTrue(ended())
        log.write_text("==> reload starting (tag: livepair-x-1, log: /x.log)\n")
        self.assertFalse(ended())  # an app from an earlier build, this build did not end

    def phone_slot(self) -> tuple[Path, dict]:
        """Slot 1 taken by agent-1 and up at the scratch commit, with the pinned xcodegen in place (phone-build needs
        both); the env to run phone-build in."""
        r = self.host(1, "lease", "take", "agent-1")
        self.assertEqual(r.returncode, 0, r.stderr)
        slot = self.root / "slots" / "1"
        subprocess.run(["git", "clone", "-q", "--shared", str(self.env["CMUX_CI_STEP_GLAEDA_MIRROR_DIR"]) + "/cmux.git",
                        str(slot / "src")], check=True, capture_output=True)
        (slot / "state.json").write_text(json.dumps({"base": self.sha}))
        xg = self.root / "tools" / "xcodegen-2.46.0" / "xcodegen" / "bin" / "xcodegen"
        xg.parent.mkdir(parents=True)
        xg.write_text("#!/bin/sh\nexit 0\n")
        xg.chmod(0o755)
        (self.root / "logs").mkdir(parents=True, exist_ok=True)
        # pick_xcode keeps a set DEVELOPER_DIR (Linux has no xcode-select; a Mac's git is an xcrun shim that reads it).
        xcode = subprocess.run(["xcode-select", "-p"], capture_output=True, text=True) if shutil.which("xcode-select") else None
        return slot, dict(self.env, IOS_LIVE_SLOT="1", DEVELOPER_DIR=xcode.stdout.strip()
                          if xcode and xcode.returncode == 0 else str(self.tmp))

    def test_phone_build_waits_for_a_build_slot_and_says_so(self) -> None:
        # The bash path (build_slot_run): phone-build's live code build, its wait line on the caller's stderr.
        slot, env = self.phone_slot()
        held = []
        for i in (1, 2):
            fd = os.open(self.root / "logs" / f"build.{i}.lock", os.O_RDWR | os.O_CREAT, 0o644)
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held.append(fd)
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

    def test_stale_precompiled_modules_are_set_aside_and_built_once_more(self) -> None:
        # cmux11s-mac-mini slot 2, 2026-12-04: the GhosttyNextKit pin moved, Xcode reused the slot's old .pcm and every
        # `ios-live up` failed for 12 h on "ghostty.h has been modified since the module file ... was built". The live
        # code builds (up, swap, phone-build) and the plain build share healing_build; phone-build runs it here.
        (self.out / "release").touch()
        slot, env = self.phone_slot()
        dd = slot / "phone" / "dd"
        inter = dd / "Build" / "Intermediates.noindex"
        stale = ["ModuleCache.noindex", "Build/Intermediates.noindex/ExplicitPrecompiledModules",
                 "Build/Intermediates.noindex/SwiftExplicitPrecompiledModules", "Build/Intermediates.noindex/XCBuildData"]
        for d in stale:
            (dd / d).mkdir(parents=True)
            (dd / d / "kept-before").write_text("x")
        (inter / "SwiftExplicitPrecompiledModules" / "GhosttyNextKit-EV2DREVJGM5TY038FD34H4M47.pcm").write_text("old")
        (inter / "CmuxMobileApp.build").mkdir()  # an ordinary build output: stays
        r = subprocess.run(["bash", str(HOST_SH), "phone-build", "agent-1"], env=env, capture_output=True, text=True,
                           timeout=60)
        self.assertEqual(r.returncode, 0, f"{r.stdout}\n{r.stderr}")
        self.assertIn("phone-app ", r.stdout)
        lines = [ln for ln in r.stderr.splitlines() if ln.startswith("ios-live: stale precompiled modules")]
        self.assertEqual(lines, [
            f"ios-live: stale precompiled modules (has been modified since the module file '): set aside "
            f"ModuleCache.noindex ExplicitPrecompiledModules SwiftExplicitPrecompiledModules XCBuildData of {dd}, "
            "building once more"], r.stderr)
        self.assertEqual((self.out / "live.log").read_text().count("live build"), 2)
        for d in stale:
            self.assertFalse((dd / d).exists(), d)
        self.assertTrue((inter / "CmuxMobileApp.build").is_dir())
        self.assertEqual([p.name for p in dd.parent.iterdir() if p.name.startswith("dd.stale-")], [], "the aside stayed")
        # Both tries' logs are kept: the first one's with its error, the second one's under the usual name.
        firsts = list((slot / "logs").glob("phone-build-*.first.log"))
        self.assertEqual(len(firsts), 1)
        self.assertIn("xcodebuild failed", firsts[0].read_text())
        self.assertTrue(firsts[0].with_name(firsts[0].name.replace(".first.log", ".log")).is_file())

        # A failure with no stale module sign is not built again and keeps the modules.
        (inter / "SwiftExplicitPrecompiledModules").mkdir()
        (self.out / "live.error").touch()
        (self.out / "live.log").unlink()
        r = subprocess.run(["bash", str(HOST_SH), "phone-build", "agent-1"], env=env, capture_output=True, text=True,
                           timeout=60)
        self.assertNotEqual(r.returncode, 0, r.stdout)
        self.assertIn("phone live code build failed", r.stderr)
        self.assertNotIn("stale precompiled modules", r.stderr)
        self.assertEqual((self.out / "live.log").read_text().count("live build"), 1)
        self.assertTrue((inter / "SwiftExplicitPrecompiledModules").is_dir())

    def runtime_host(self, slot: int, runtimes: str) -> dict:
        """The slot's app checkout has ios_sim_runtime.py (device_say reads it) and simctl lists RUNTIMES."""
        ci = self.root / "slots" / str(slot) / "src" / "scripts" / "ci"
        ci.mkdir(parents=True)
        shutil.copy(ROOT / "scripts" / "ci" / "ios_sim_runtime.py", ci / "ios_sim_runtime.py")
        xbin = self.tmp / "xcrun-bin"
        xbin.mkdir(exist_ok=True)
        (xbin / "xcrun").write_text(FAKE_XCRUN)
        (xbin / "xcrun").chmod(0o755)
        return {"PATH": f"{xbin}{os.pathsep}{self.env['PATH']}", "FAKE_RUNTIMES": runtimes}

    def test_runtime_asked_for_reaches_the_step_and_the_device_line(self) -> None:
        # 2026-12-06: host.sh test-start with CMUX_CI_IOS_SIM_RUNTIME=23F77 booted iOS 26.5, and its device line said
        # "iOS 27.2 (24B8117)": device_say named the newest runtime whatever the run asked for.
        (self.out / "release").touch()
        env = self.runtime_host(1, "24B8117=27.2 23F77=26.5")
        self.assertEqual(self.host(1, "lease", "take", "agent-1", **env).returncode, 0)
        r = self.host(1, "test-start", "agent-1", self.sha, "test", CMUX_CI_IOS_SIM_RUNTIME="23F77", **env)
        self.assertEqual(r.returncode, 0, f"{r.stdout}\n{r.stderr}")
        lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
        self.assertEqual(lines[0], "device: iPhone 17 Pro, iOS 26.5 (23F77) (the default; device=NAME for another)"
                                   " (runtime 23F77, as asked)")
        tdir = self.root / "slots" / "1" / "tests" / lines[-1]
        self.assertEqual((tdir / "runtime").read_text().strip(), "23F77")
        self.done(tdir)
        self.assertEqual(self.run_env(1)["CMUX_CI_IOS_SIM_RUNTIME"], "23F77")

    def test_no_runtime_asked_is_the_newest_and_the_step_gets_none(self) -> None:
        (self.out / "release").touch()
        env = self.runtime_host(1, "24B8117=27.2 23F77=26.5")
        self.assertEqual(self.host(1, "lease", "take", "agent-1", **env).returncode, 0)
        r = self.host(1, "test-start", "agent-1", self.sha, "test", **env)
        self.assertEqual(r.returncode, 0, f"{r.stdout}\n{r.stderr}")
        lines = [ln for ln in r.stdout.splitlines() if ln.strip()]
        self.assertEqual(lines[0], "device: iPhone 17 Pro, iOS 27.2 (24B8117) (the default; device=NAME for another)")
        tdir = self.root / "slots" / "1" / "tests" / lines[-1]
        self.assertFalse((tdir / "runtime").exists())
        self.done(tdir)
        self.assertEqual(self.run_env(1)["CMUX_CI_IOS_SIM_RUNTIME"], "")

    def test_a_host_without_the_runtime_starts_no_run(self) -> None:
        env = self.runtime_host(1, "24B8117=27.2")
        self.assertEqual(self.host(1, "lease", "take", "agent-1", **env).returncode, 0)
        r = self.host(1, "test-start", "agent-1", self.sha, "test", CMUX_CI_IOS_SIM_RUNTIME="23F77", **env)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("ios-live: no test run here: iOS runtime 23F77 is not on this host; it has iOS 27.2 (24B8117)",
                      r.stderr)
        self.assertFalse((self.root / "slots" / "1" / "tests").exists() and
                         any((self.root / "slots" / "1" / "tests").iterdir()))
        bad = self.host(1, "test-start", "agent-1", self.sha, "test", CMUX_CI_IOS_SIM_RUNTIME="23F77;x", **env)
        self.assertEqual(bad.returncode, 1, bad.stdout + bad.stderr)
        self.assertIn("CMUX_CI_IOS_SIM_RUNTIME wants simulator runtime builds such as 23F77, got '23F77;x'", bad.stderr)

    def test_a_full_disk_says_so_in_the_summary(self) -> None:
        # cmux12s-mac-mini, 2026-12-04, run 20261204T165817Z-70282: "No space left on device" in step.log, and SUMMARY.md
        # said only "exit status: 1".
        (self.out / "release").touch()
        (self.out / "ios-live-1.say").write_text("ld: write output file: No space left on device\n")
        (self.out / "ios-live-1.summary").write_text("- exit status: 1\n")
        (self.out / "ios-live-1.rc").write_text("1\n")
        full, ok = self.start(1, mode="test"), self.start(2, mode="test")
        self.assertEqual(self.done(full)["rc"], 1)
        self.assertEqual(self.done(ok)["rc"], 0)
        summary = self.host(1, "test-summary", full.name).stdout
        self.assertTrue(summary.startswith("- exit status: 1\n"), summary)
        self.assertRegex(summary, r"\n- ios-live: disk full \(No space left on device\) in this run's step log; "
                                  r"Data 400 GiB free now on \S+\n$")
        self.assertNotIn("disk full", self.host(2, "test-summary", ok.name).stdout)


def genv_only(genv: dict) -> dict:
    return {k: genv[k] for k in ("GIT_AUTHOR_NAME", "GIT_AUTHOR_EMAIL", "GIT_COMMITTER_NAME", "GIT_COMMITTER_EMAIL",
                                 "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL")}


# --- the disk cap ------------------------------------------------------------------------------------------------------
TIP = "a" * 40

# df -g as macOS prints it. FAKE_DF_FILE (a number in a file) wins over FAKE_DF_FREE, so a trim can see space come back.
FAKE_DF = r'''#!/usr/bin/env bash
[[ "${1:-}" == -g ]] || { echo "fake df: only -g" >&2; exit 1; }
free="${FAKE_DF_FREE:-400}"
if [[ -n "${FAKE_DF_FILE:-}" && -f "$FAKE_DF_FILE" ]]; then free="$(cat "$FAKE_DF_FILE")"; fi
echo "Filesystem 1G-blocks Used Available Capacity Mounted on"
echo "/dev/disk3s5 500 $((500 - free)) $free 90% /System/Volumes/Data"
'''
# launchctl: logged, never the real one (slot-take on a Mac installs the supervisor for the scratch HOME otherwise).
FAKE_LAUNCHCTL = r'''#!/usr/bin/env bash
echo "$*" >>"${FAKE_LAUNCHCTL_LOG:-/dev/null}"
'''
# lsof -t +D DIR: a pid when DIR is under FAKE_LSOF_OPEN (exit 0), else nothing (exit 1), as lsof answers.
FAKE_LSOF = r'''#!/usr/bin/env bash
d="${@: -1}"
if [[ -n "${FAKE_LSOF_OPEN:-}" && "$d" == "$FAKE_LSOF_OPEN"* ]]; then echo 4242; exit 0; fi
exit 1
'''


class IosLiveDiskCap(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-diskcap-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.root = self.tmp / "home" / "ios-live"
        (self.root / "logs").mkdir(parents=True)
        (self.root / "slots").mkdir()
        # The supervisor starts a trim under the mark at most every 10 min (logs/trim.stamp): none here, but in the trim
        # tests, so a background trim never races the others (it would take a free slot's test-dd).
        (self.root / "logs" / "trim.stamp").touch()
        # Four slots whatever the machine running the test has: slot_cap otherwise clamps the count to one per 4 cores
        # and 12 GiB, and a small Linux CI runner held only slot 1.
        (self.root / "host.own.conf").write_text("slots=4\n")
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        for name, text in (("df", FAKE_DF), ("lsof", FAKE_LSOF), ("launchctl", FAKE_LAUNCHCTL)):
            (bin_dir / name).write_text(text)
            (bin_dir / name).chmod(0o755)
        # The warm keeper is off (IOS_LIVE_WARM_SLOTS=0): with no fleet mirror it would read the tip from GitHub and build.
        # Its clamp and room check are in tests/test_ios_live_person_slot.sh, against a scratch mirror.
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("IOS_LIVE_")}
        self.env.update(PATH=f"{bin_dir}{os.pathsep}{os.environ['PATH']}", HOME=str(self.tmp / "home"),
                        IOS_LIVE_ROOT=str(self.root), IOS_LIVE_SLOTS_PER_HOST="4", IOS_LIVE_WARM_SLOTS="0",
                        CMUX_CI_STEP_GLAEDA_MIRROR_DIR=str(self.tmp / "no-mirror"))

    # --- helpers -------------------------------------------------------------------------------------------------------
    def host(self, *args: str, ok: bool = True, **extra: str) -> subprocess.CompletedProcess:
        env = dict(self.env, **extra)
        p = subprocess.run(["bash", str(HOST_SH), *args], env=env, capture_output=True, text=True, timeout=120)
        if ok:
            self.assertEqual(p.returncode, 0, f"host.sh {' '.join(args)}:\n{p.stdout}\n{p.stderr}")
        return p

    def slot(self, n: int) -> Path:
        d = self.root / "slots" / str(n)
        (d / "lease").mkdir(parents=True, exist_ok=True)
        return d

    def up(self, n: int) -> None:  # an app build at the tip, as `up` leaves state.json
        (self.slot(n) / "state.json").write_text(json.dumps({"base": TIP, "bundle_id": "dev.cmux.test"}))

    def hold(self, n: int, owner: str, minutes: int = 30, since: int | None = None) -> None:
        now = int(time.time())
        (self.slot(n) / "lease" / "owner.json").write_text(
            json.dumps({"owner": owner, "since": since or now, "until": now + 60 * minutes}))

    def owner(self, n: int) -> str:
        try:
            cur = json.loads((self.slot(n) / "lease" / "owner.json").read_text())
        except (OSError, ValueError):
            return ""
        return cur.get("owner", "") if cur.get("until", 0) > time.time() else ""

    def supervise(self, free: int, **extra: str) -> str:
        p = self.host("supervise", FAKE_DF_FREE=str(free), **extra)
        return p.stdout + p.stderr

    def run_dir(self, n: int, name: str, ended_h: float | None, size_kb: int = 64) -> Path:
        d = self.slot(n) / "tests" / name
        d.mkdir(parents=True)
        (d / "evidence.zip").write_bytes(b"z" * size_kb * 1024)
        if ended_h is not None:
            (d / "rc").write_text("0\n")
            t = time.time() - ended_h * 3600
            os.utime(d / "rc", (t, t))
        return d

    def trim(self, free_file: Path, **extra: str) -> str:
        # The trim in the foreground, as disk_cap_tick starts it (it runs detached there).
        p = self.host("_disk-trim", FAKE_DF_FILE=str(free_file), **extra)
        return p.stdout + p.stderr

    # --- the holds ---------------------------------------------------------------------------------------------------------
    def test_no_room_holds_free_cold_slots_and_an_old_take_skips_them(self) -> None:
        # Slot 1 built and free, 2 held by an agent, 3 and 4 free and never built. 60 GiB free: over the 40 GiB floor,
        # under the 75 GiB a cold slot needs. The supervisor holds 3 and 4; a plain take (as an old host.sh's slots_py
        # does: it skips any held slot) gets the built slot 1, then nothing.
        self.up(1)
        self.hold(2, "agent-b")
        out = self.supervise(60)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["", "agent-b", "ios-live-disk-cap", "ios-live-disk-cap"])
        self.assertIn("disk: Data 60 GiB free, room for 0 cold slot builds of 35 GiB over the 40 GiB floor; "
                      "holding free slots 3,4 (took 3,4, released none)", out)
        ev = [json.loads(x) for x in (self.root / "leases.jsonl").read_text().splitlines()]
        self.assertEqual([(e["event"], e["slot"], e["owner"]) for e in ev],
                         [("take", "3", "ios-live-disk-cap"), ("take", "4", "ios-live-disk-cap")])
        # A take with this host.sh: the built slot, then refused with the reason (exit 3: the client goes on).
        self.assertEqual(self.host("slot-take", "agent-c", "20", FAKE_DF_FREE="60").stdout.split()[-1], "1")
        p = self.host("slot-take", "agent-d", "20", ok=False, FAKE_DF_FREE="60")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn(": Data 60 GiB free, under the 75 GiB a cold slot needs (the 40 GiB floor, 35 GiB to build it); "
                      "no new cold slot here", p.stdout)
        self.assertEqual(self.owner(3), "ios-live-disk-cap")
        # The holder of slot 2 still renews hers, and the supervisor never touches a slot an agent holds.
        self.assertEqual(self.host("slot-take", "agent-b", "20", FAKE_DF_FREE="60").stdout.split()[-1], "2")

    def test_holds_go_once_there_is_room_and_take_back_none_held(self) -> None:
        self.supervise(60)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["ios-live-disk-cap"] * 4)
        # 110 GiB free: room for (110 - 40) // 35 = 2 cold builds, so slots 1 and 2 open and 3 and 4 stay held.
        out = self.supervise(110)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["", "", "ios-live-disk-cap", "ios-live-disk-cap"])
        self.assertIn("released 1,2", out)
        # A cold take now gets slot 1 and counts as still growing (taken cold, not up, no test run ended), so the room
        # left is 1: slot 2 stays open, and a second cold take after it is refused while slot 1 builds.
        self.assertEqual(self.host("slot-take", "agent-a", "20", FAKE_DF_FREE="110").stdout.split()[-1], "1")
        self.assertEqual(self.host("slot-take", "agent-b", "20", FAKE_DF_FREE="110").stdout.split()[-1], "2")
        p = self.host("slot-take", "agent-c", "20", ok=False, FAKE_DF_FREE="110")
        self.assertEqual(p.returncode, 3, p.stdout + p.stderr)
        self.assertIn("for each of 2 slots still building", p.stdout)
        # Plenty of room: every hold goes, and nothing an agent holds changes.
        self.supervise(400)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["agent-a", "agent-b", "", ""])

    def test_under_the_floor_every_free_slot_is_held_built_or_not(self) -> None:
        self.up(1)
        self.up(2)
        self.hold(2, "agent-b")
        self.supervise(30)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)],
                         ["ios-live-disk-cap", "agent-b", "ios-live-disk-cap", "ios-live-disk-cap"])
        # A hold is a 2 h lease (a relaunch held one supervise pass for 38 min), renewed by the supervisor once under
        # 90 min is left; never a held slot's.
        cur = json.loads((self.slot(1) / "lease" / "owner.json").read_text())
        self.assertLessEqual(cur["until"] - time.time(), 2 * 3600 + 5)
        self.assertGreater(cur["until"] - time.time(), 2 * 3600 - 60)
        p = self.slot(1) / "lease" / "owner.json"
        later = int(time.time()) + 100 * 60
        p.write_text(json.dumps(dict(cur, until=later)))
        self.supervise(30)
        self.assertEqual(json.loads(p.read_text())["until"], later, "over 90 min left: no renewal")
        p.write_text(json.dumps(dict(cur, until=int(time.time()) + 80 * 60)))
        self.supervise(30)
        self.assertGreater(json.loads(p.read_text())["until"] - time.time(), 2 * 3600 - 60)

    def test_a_slot_with_its_test_tree_built_counts_as_warm(self) -> None:
        # Most agents only run tests: a slot whose test-dd is built costs little more disk. It stays open with no room.
        (self.slot(3) / "test-dd").mkdir(parents=True)
        self.supervise(60)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["ios-live-disk-cap", "ios-live-disk-cap", "", "ios-live-disk-cap"])
        self.assertEqual(self.host("slot-take", "agent-a", "20", FAKE_DF_FREE="60").stdout.split()[-1], "3")

    def test_cap_is_off_with_no_floor_no_supervisor_or_no_df(self) -> None:
        self.supervise(60, IOS_LIVE_SUPERVISE="0")
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], [""] * 4)
        self.supervise(10, IOS_LIVE_MIN_FREE_GIB="0")
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], [""] * 4)
        self.assertEqual(self.host("slot-take", "agent-a", "20", FAKE_DF_FREE="10", IOS_LIVE_MIN_FREE_GIB="0").stdout.split()[-1], "1")

    def test_supervisor_floor_is_40_whatever_host_conf_says(self) -> None:
        # The last take's client wrote no floor, or 0 (a client older than the floor drops min_free_gib): the
        # supervisor still holds the cold slots at 60 GiB free.
        (self.root / "host.conf").write_text("slots=4\nwarm_slots=6\nwarm_every=600\nmin_free_gib=0\n")
        self.supervise(60)
        self.assertEqual([self.owner(i) for i in (1, 2, 3, 4)], ["ios-live-disk-cap"] * 4)

    # --- the trim ----------------------------------------------------------------------------------------------------------
    def test_trim_removes_only_finished_unheld_data(self) -> None:
        free = self.tmp / "free"
        free.write_text("50\n")  # under the 75 GiB mark: the trim runs until the volume is back over it
        # Slot 1: held by an agent: nothing in it is touched, not even its old finished run.
        self.hold(1, "agent-a")
        held_run = self.run_dir(1, "held-old", ended_h=5)
        (self.slot(1) / "test-dd").mkdir()
        # Slot 2: free. An old finished run goes; a recent one, one still running (no rc) and one something has open stay.
        old = self.run_dir(2, "old", ended_h=3)
        recent = self.run_dir(2, "recent", ended_h=1)
        running = self.run_dir(2, "running", ended_h=None)
        open_run = self.run_dir(2, "open", ended_h=4)
        (self.slot(2) / "src" / "cmux-next-ios" / "rust" / "target").mkdir(parents=True)
        (self.slot(2) / "test-dd" / "Build").mkdir(parents=True)
        (self.slot(2) / "test-src" / "cmux-tui" / "target").mkdir(parents=True)
        (self.slot(2) / "src" / "cmux-next-ios" / "App.swift").parent.mkdir(parents=True, exist_ok=True)
        (self.slot(2) / "src" / "cmux-next-ios" / "App.swift").write_text("// the checkout\n")
        # Slot 3: free, but a build holds its drive lock (a swap is running): untouched.
        (self.slot(3) / "test-dd").mkdir()
        lock = open(self.slot(3) / "lease" / "drive.lock", "w")
        self.addCleanup(lock.close)

        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        # A pair and a person slot: never the trim's.
        pair_dd = self.root / "pairs" / "1" / "dd"
        pair_dd.mkdir(parents=True)
        person_dd = self.root / "people" / "aziz" / "test-dd"
        person_dd.mkdir(parents=True)
        out = self.trim(free, FAKE_LSOF_OPEN=str(open_run))
        self.assertIn("trim: start: Data 50 GiB free, under the 75 GiB mark", out)
        self.assertFalse(old.exists(), out)
        for kept in (recent, running, open_run, held_run, self.slot(1) / "test-dd", self.slot(3) / "test-dd", pair_dd,
                     person_dd, self.slot(2) / "src" / "cmux-next-ios" / "App.swift"):
            self.assertTrue(kept.exists(), f"{kept} was trimmed:\n{out}")
        # The free slot's build products went (the volume never came back over the mark here).
        for gone in ("src/cmux-next-ios/rust/target", "test-dd", "test-src/cmux-tui/target"):
            self.assertFalse((self.slot(2) / gone).exists(), f"{gone} stayed:\n{out}")
        self.assertIn("slot 2: removed test run old (ended 3.0 h ago)", out)
        self.assertIn("slot 2: kept test run open (ended 4.0 h ago): open in pid 4242", out)
        self.assertIn("slot 2: removed test-dd", out)
        self.assertNotIn("recent", out.replace(str(recent), ""))  # under 2 h old: not even looked at

    def test_trim_empties_a_slot_the_cap_has_held_a_day(self) -> None:
        # 2026-12-08: slots the cap held for days kept their checkouts and DerivedData.
        free = self.tmp / "free"
        free.write_text("50\n")
        day = int(time.time()) - 25 * 3600
        self.hold(3, "ios-live-disk-cap", since=day)  # parked: held over a day
        self.hold(4, "ios-live-disk-cap")  # held just now: its checkout stays
        self.hold(2, "agent-b", since=day)  # an agent's: never the trim's
        for n in (2, 3, 4):
            for rel in ("dd/Build", "test-src/cmux-next-ios", "src/cmux-next-ios"):
                (self.slot(n) / rel).mkdir(parents=True)
        out = self.trim(free)
        for rel in ("dd", "test-src", "src"):
            self.assertFalse((self.slot(3) / rel).exists(), f"parked slot 3 kept {rel}:\n{out}")
            self.assertTrue((self.slot(2) / rel).exists(), f"agent slot 2 lost {rel}:\n{out}")
        self.assertTrue((self.slot(4) / "src").exists(), out)
        self.assertTrue((self.slot(4) / "test-src").exists(), out)
        self.assertIn("slot 3: removed src (parked 25 h)", out)

    def pair(self, n: int, *, agent: bool = True, idle_h: float = 0) -> Path:
        # A built pair as pair-up leaves it: both DerivedData folders, the checkout, the phone set and its state.
        d = self.root / "pairs" / str(n)
        for rel in ("lease", "logs", "sims/phone", "src/cmux-next-ios", "rig-out", "src/cmux-tui/target/client-app",
                    "dd/Build/Products/Demo-iphonesimulator", "dd/Build/Intermediates.noindex", "dd/ModuleCache.noindex",
                    "mac-dd/Build/Products/Debug", "mac-dd/Build/Intermediates.noindex", "mac-dd/ModuleCache.noindex",
                    "mac-dd/Index.noindex", "dd/SourcePackages/checkouts/pkg", "mac-dd/SourcePackages/checkouts/pkg"):
            (d / rel).mkdir(parents=True, exist_ok=True)
        (d / "src/cmux-next-ios/App.swift").write_text("// the checkout\n")
        (d / "mac-dd/Build/Products/Debug/app").write_text("the running Mac app\n")
        (d / "dd/Build/Products/Demo-iphonesimulator/app").write_text("the running phone app\n")
        same = os.urandom(40000)
        for dd in ("dd", "mac-dd"):
            (d / dd / "SourcePackages/checkouts/pkg/pack").write_bytes(same)
        (d / "mac-dd/SourcePackages/checkouts/pkg/own").write_bytes(b"m" * 40000)
        (d / "dd/SourcePackages/checkouts/pkg/own").write_bytes(b"d" * 40000)
        (d / "state.json").write_text(json.dumps({"base": TIP}))
        if idle_h:
            t = time.time() - idle_h * 3600
            os.utime(d / "state.json", (t, t))
        if agent:
            agents = self.tmp / "home" / "Library" / "LaunchAgents"
            agents.mkdir(parents=True, exist_ok=True)
            (agents / f"com.cmux.ios-live.pair-{n}.plist").write_text("<plist/>\n")
        return d

    def test_trim_frees_a_running_pair_s_build_state_never_what_runs(self) -> None:
        # A host whose only big user was a running pair: every trim under the floor freed nothing.
        free = self.tmp / "free"
        free.write_text("30\n")  # under the 40 GiB floor
        p1 = self.pair(1)
        p2 = self.pair(2)  # a pair-up build holds its drive lock: untouched
        lock = open(p2 / "lease" / "drive.lock", "w")
        self.addCleanup(lock.close)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        p3 = self.pair(3, agent=False, idle_h=30)  # no agent runs it and nobody built it for a day
        out = self.trim(free)
        for rel in ("mac-dd/Index.noindex", "dd/ModuleCache.noindex", "mac-dd/ModuleCache.noindex",
                    "dd/Build/Intermediates.noindex", "mac-dd/Build/Intermediates.noindex"):
            self.assertFalse((p1 / rel).exists(), f"pair 1 kept {rel}:\n{out}")
            self.assertTrue((p2 / rel).exists(), f"pair 2 (building) lost {rel}:\n{out}")
        for kept in ("mac-dd/Build/Products/Debug/app", "dd/Build/Products/Demo-iphonesimulator/app",
                     "src/cmux-next-ios/App.swift", "sims/phone", "state.json", "src/cmux-tui/target/client-app"):
            self.assertTrue((p1 / kept).exists(), f"pair 1 lost {kept}:\n{out}")
        self.assertEqual((p1 / "mac-dd/SourcePackages/checkouts/pkg/pack").read_bytes(),
                         (p1 / "dd/SourcePackages/checkouts/pkg/pack").read_bytes())
        self.assertEqual((p1 / "mac-dd/SourcePackages/checkouts/pkg/own").read_bytes(), b"m" * 40000)
        if sys.platform == "darwin":  # cp -c: an APFS clone (GNU cp has no -c, and the files stay as they are)
            self.assertIn("pair 1: 1 SourcePackages files of mac-dd are now APFS clones of dd", out)
            self.assertEqual((p1 / "logs/spm-clones.base").read_text(), TIP + "\n")
        self.assertIn("pair 2: kept: its drive.lock is held", out)
        for rel in ("mac-dd", "dd", "src/cmux-tui/target", "rig-out"):
            self.assertFalse((p3 / rel).exists(), f"abandoned pair 3 kept {rel}:\n{out}")
        self.assertTrue((p3 / "src/cmux-next-ios/App.swift").exists(), out)
        self.assertIn("pair 3: removed mac-dd (no pair agent, idle 30 h)", out)

    def test_trim_over_the_floor_keeps_a_pair_s_warm_build_state(self) -> None:
        free = self.tmp / "free"
        free.write_text("50\n")  # under the 75 GiB mark, over the 40 GiB floor
        p1 = self.pair(1)
        out = self.trim(free)
        self.assertFalse((p1 / "mac-dd/Index.noindex").exists(), out)
        for rel in ("dd/ModuleCache.noindex", "mac-dd/ModuleCache.noindex", "dd/Build/Intermediates.noindex",
                    "mac-dd/Build/Intermediates.noindex", "mac-dd", "dd"):
            self.assertTrue((p1 / rel).exists(), f"pair 1 lost {rel} over the floor:\n{out}")

    def test_trim_stops_once_back_over_the_mark(self) -> None:
        # The fake df answers from a file the fake rm can't change, so the stop is shown by the volume being over the
        # mark from the start: nothing goes, not even an old finished run.
        free = self.tmp / "free"
        free.write_text("80\n")
        old = self.run_dir(2, "old", ended_h=3)
        (self.slot(2) / "test-dd").mkdir()
        out = self.trim(free)
        self.assertTrue(old.exists(), out)
        self.assertTrue((self.slot(2) / "test-dd").exists(), out)
        self.assertIn("trim: end: Data 80 GiB free (was 80)", out)

    def test_supervise_starts_the_trim_under_the_mark_at_most_every_10_min(self) -> None:
        (self.root / "logs" / "trim.stamp").unlink()
        old = self.run_dir(4, "old", ended_h=3)
        out = self.supervise(60)
        self.assertIn("disk: Data 60 GiB free, under 75 GiB; trimming", out)
        for _ in range(200):
            if "trim: end" in (self.root / "logs" / "disk.log").read_text(errors="replace") if (self.root / "logs" / "disk.log").exists() else False:
                break
            time.sleep(0.05)
        self.assertFalse(old.exists(), (self.root / "logs" / "disk.log").read_text())
        self.assertNotIn("trimming", self.supervise(60))  # within 10 min of the last start
        self.assertNotIn("trimming", self.supervise(80))  # over the mark

    # --- the supervisor copy -----------------------------------------------------------------------------------------------
    def test_an_older_host_sh_never_replaces_a_newer_supervisor(self) -> None:
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        newer = bin_dir / "supervise-host.sh"
        newer.write_text("#!/usr/bin/env bash\nsupervisor_version=99\n")
        p = self.host("supervise-install", FAKE_LAUNCHCTL_LOG=str(self.tmp / "launchctl.log"))
        self.assertIn("version 99 runs, newer than this host.sh's", p.stdout)
        self.assertEqual(newer.read_text(), "#!/usr/bin/env bash\nsupervisor_version=99\n")
        self.assertFalse((self.tmp / "launchctl.log").exists())
        # The cap needs 6 at least (7: holds that outlive a supervise pass), so every host running an older one takes it.
        version = [int(x.split("=")[1]) for x in HOST_SH.read_text().splitlines() if x.startswith("supervisor_version=")]
        self.assertEqual(len(version), 1)
        self.assertGreaterEqual(version[0], 7)




class IosLiveWarmYield(unittest.TestCase):
    """Warm prep builds give way to real ones (build_slot_py, supervisor_version 10). cmux13s-mac-mini (1 build slot),
    2026-12-06: the warm keeper's test tree build (_warm-one, xcodebuild pid 53034 from 14:13Z) held the only build slot
    for about 65 min, its test-start leg at nice 0, while a pair swap and another agent's build-for-testing waited. Now a
    warm build (IOS_LIVE_WARM=1) runs at nice 10 or more in its own process group, takes no slot while a real build
    waits, and a real build that finds every slot held stops the warm build holding one and takes its slot."""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ios-live-warm-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        text = HOST_SH.read_text()
        start = text.index("build_slot_py='\n") + len("build_slot_py='\n")
        self.script = self.tmp / "build-slot.py"
        self.script.write_text(text[start:text.index("\n'\n", start)])
        self.locks = self.tmp / "logs"
        self.env = {k: v for k, v in os.environ.items() if not k.startswith("IOS_LIVE_")}
        self.env.update(IOS_LIVE_BUILD_POLL="0.1", IOS_LIVE_PREEMPT_KILL_S="5")
        self.procs: list[subprocess.Popen] = []
        self.addCleanup(self.stop_all)

    def stop_all(self) -> None:
        (self.tmp / "release").touch()
        for p in self.procs:
            if p.poll() is None:
                p.kill()
            p.communicate(timeout=10)

    def build(self, name: str, cmd: str, warm: bool = False) -> subprocess.Popen:
        """build_slot_py run with one build slot; CMD runs in self.tmp holding it."""
        env = dict(self.env, IOS_LIVE_WARM="1") if warm else self.env
        p = subprocess.Popen([sys.executable, "-I", str(self.script), "run", str(self.locks), "1",
                              str(self.tmp / f"{name}.wait.ms"), f"{name} build", "-", "bash", "-c", cmd],
                             cwd=self.tmp, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.procs.append(p)
        return p

    HOLD = 'echo $$ >{n}.pid; ps -o nice= -p $$ >{n}.nice; while [ ! -e release ]; do sleep 0.05; done; echo done >{n}.out'

    def test_a_real_build_stops_the_warm_build_holding_the_only_slot(self) -> None:
        warm = self.build("warm", self.HOLD.format(n="warm"), warm=True)
        wait_for(lambda: (self.tmp / "warm.nice").exists() and (self.tmp / "warm.nice").read_text().strip(), "the warm build")
        self.assertGreaterEqual(int((self.tmp / "warm.nice").read_text()), 10, "the warm build is not niced")
        pid = int((self.tmp / "warm.pid").read_text())
        self.assertEqual(os.getpgid(pid), pid, "the warm build does not lead its own process group")
        holder = json.loads((self.locks / "build.1.holder").read_text())
        self.assertEqual((holder["pid"], holder["warm"]), (pid, True))
        real = self.build("real", "echo ran >real.out")
        _, err = real.communicate(timeout=30)
        self.assertEqual(real.returncode, 0, err)
        self.assertEqual((self.tmp / "real.out").read_text().strip(), "ran")
        self.assertIn(f"ios-live: stopped the warm prep build holding build slot 1 (pid {pid}: warm build): "
                      "a real build comes first; real build", err)
        warm.communicate(timeout=30)
        self.assertNotEqual(warm.returncode, 0)
        self.assertFalse((self.tmp / "warm.out").exists(), "the warm build ran to its end")
        self.assertEqual(int((self.tmp / "real.wait.ms").read_text().split()[0]) > 0, True)
        self.assertFalse(list(self.locks.glob("build.want.*")), "the real build left its want file")

    def test_a_real_build_holding_the_slot_is_never_stopped(self) -> None:
        real = self.build("real", self.HOLD.format(n="real"))
        wait_for(lambda: (self.tmp / "real.pid").exists(), "the real build")
        self.assertLess(int(wait_for(lambda: (self.tmp / "real.nice").read_text().strip(), "nice")), 10)
        other = self.build("other", "echo ran >other.out")
        wait_for(lambda: list(self.tmp.glob("other.wait.ms.waiting.*")), "the second real build to wait")
        time.sleep(1)
        self.assertIsNone(real.poll(), "a real build stopped another real build")
        (self.tmp / "release").touch()
        self.assertEqual(real.wait(timeout=30), 0)
        self.assertEqual(other.wait(timeout=30), 0)

    def test_a_warm_build_lets_a_waiting_real_build_go_first(self) -> None:
        self.locks.mkdir()
        fd = os.open(self.locks / "build.1.lock", os.O_RDWR | os.O_CREAT, 0o644)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)  # the slot held by someone with no holder record
        real = self.build("real", self.HOLD.format(n="real"))
        wait_for(lambda: list(self.locks.glob("build.want.*")), "the real build to wait")
        warm = self.build("warm", "echo ran >warm.out", warm=True)
        wait_for(lambda: list(self.tmp.glob("warm.wait.ms.waiting.*")), "the warm build to wait")
        os.close(fd)
        wait_for(lambda: (self.tmp / "real.pid").exists(), "the real build to take the slot")
        time.sleep(1)
        self.assertFalse((self.tmp / "warm.out").exists(), "the warm build took the slot from a waiting real build")
        (self.tmp / "release").touch()
        self.assertEqual(real.wait(timeout=30), 0)
        _, err = warm.communicate(timeout=30)
        self.assertEqual(warm.returncode, 0, err)
        self.assertIn("and a warm build lets a real one go first", err)
        self.assertTrue((self.tmp / "warm.out").exists())

    def test_the_warm_keeper_runs_both_legs_as_warm_builds_at_nice_10(self) -> None:
        text = HOST_SH.read_text()
        leg = text[text.index("  _warm-one)"):text.index("  _fill-one)")]
        self.assertIn('IOS_LIVE_WARM=1 IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" IOS_LIVE_APP_CACHE=publish nice -n 10 bash "$self" up', leg)
        self.assertIn('IOS_LIVE_WARM=1 IOS_LIVE_SLOT="$n" IOS_LIVE_PERSON="" nice -n 10 bash "$self" test-start', leg)
        run = text[text.index("  _test-run)"):text.index("  test-status)")]
        self.assertIn('if [[ "${IOS_LIVE_WARM:-}" == 1 ]]; then', run)  # a GUI-session run starts at launchd's nice 0


class IosLiveSimLoadGuards(unittest.TestCase):
    """Guards added after 2026-12-05 macOS simulator host load >900 incidents."""

    def test_sim_boot_and_wait_serializes_concurrent_boots(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lock_dir = root / "boot-lock"
            fake_bin = root / "bin"
            fake_bin.mkdir()
            log_file = root / "boot.log"
            xcrun = fake_bin / "xcrun"
            xcrun.write_text(
                "#!/usr/bin/env bash\n"
                'if [[ "$1" == simctl ]]; then shift; fi\n'
                'if [[ "$1" == --set ]]; then shift 2; fi\n'
                'cmd="$1"; udid="$2"\n'
                'if [[ "$cmd" == bootstatus ]]; then\n'
                '  python3 -c "import time,sys; open(sys.argv[1],\'a\').write(f\'start {sys.argv[2]} {time.monotonic():.4f}\\n\'); time.sleep(0.35); open(sys.argv[1],\'a\').write(f\'end {sys.argv[2]} {time.monotonic():.4f}\\n\')" '
                + repr(str(log_file))
                + ' "$udid"\n'
                "fi\n"
            )
            xcrun.chmod(0o755)
            host_text = HOST_SH.read_text()
            start_idx = host_text.index("sim_boot_and_wait() {")
            end_idx = host_text.index("\nPYBOOT\n}", start_idx) + len("\nPYBOOT\n}")
            fn_src = "pick_xcode() { :; }\n" + host_text[start_idx:end_idx]
            runner = root / "run_boot.sh"
            runner.write_text('#!/usr/bin/env bash\nset -euo pipefail\n' + fn_src + '\nsim_boot_and_wait "" "$1"\n')
            runner.chmod(0o755)
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "CMUX_IOS_SIM_BOOT_LOCK_DIR": str(lock_dir),
                "CMUX_IOS_SIM_BOOT_SLOTS": "1",
                "CMUX_IOS_SIM_BOOT_WAIT_S": "30",
            }
            p1 = subprocess.Popen(["bash", str(runner), "UDID-1"], env=env, stderr=subprocess.PIPE, text=True)
            p2 = subprocess.Popen(["bash", str(runner), "UDID-2"], env=env, stderr=subprocess.PIPE, text=True)
            _, err1 = p1.communicate(timeout=15)
            _, err2 = p2.communicate(timeout=15)
            self.assertEqual(p1.returncode, 0, err1)
            self.assertEqual(p2.returncode, 0, err2)
            events = [line.split() for line in log_file.read_text().splitlines() if line.strip()]
            self.assertEqual(len(events), 4, events)
            self.assertEqual([e[0] for e in events], ["start", "end", "start", "end"], events)

    def test_pick_xcode_matches_coresim_version(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            xc26 = root / "Xcode_26.6.app/Contents/Developer/usr/bin"
            xc27 = root / "Xcode_27.2.app/Contents/Developer/usr/bin"
            xc26.mkdir(parents=True)
            xc27.mkdir(parents=True)
            (xc26 / "simctl").write_text('#!/bin/bash\nEXPECTED_VERSION="1051.55"\n')
            (xc27 / "simctl").write_text('#!/bin/bash\nEXPECTED_VERSION="1174.21"\n')
            plist = root / "Info.plist"
            plist.write_text(
                '<?xml version="1.0" encoding="UTF-8"?>\n'
                '<plist version="1.0"><dict><key>CFBundleVersion</key><string>1174.21</string></dict></plist>\n'
            )
            xs = fake_bin / "xcode-select"
            xs.write_text(f"#!/bin/bash\necho {root}/Xcode_26.6.app/Contents/Developer\n")
            xs.chmod(0o755)
            host_text = HOST_SH.read_text()
            start_idx = host_text.index("pick_xcode() {")
            end_idx = host_text.index("\n}\n", start_idx) + 3
            fn_src = host_text[start_idx:end_idx]
            script = (
                "set -euo pipefail\n"
                + fn_src
                + "unset DEVELOPER_DIR\n"
                + "pick_xcode\n"
                + 'echo "$DEVELOPER_DIR"\n'
            )
            env = {
                **os.environ,
                "PATH": f"{fake_bin}:{os.environ.get('PATH', '/usr/bin:/bin')}",
                "IOS_LIVE_CORESIM_PLIST": str(plist),
                "IOS_LIVE_XCODE_APPS": f"{root}/Xcode_*.app",
            }
            env.pop("DEVELOPER_DIR", None)
            r = subprocess.run(["bash", "-c", script], env=env, capture_output=True, text=True, check=True)
            if Path("/usr/libexec/PlistBuddy").exists():
                self.assertEqual(r.stdout.strip(), f"{root}/Xcode_27.2.app/Contents/Developer")
            else:
                self.assertEqual(r.stdout.strip(), f"{root}/Xcode_26.6.app/Contents/Developer")


if __name__ == "__main__":
    sys.exit(unittest.main())
