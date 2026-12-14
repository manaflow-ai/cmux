#!/usr/bin/env python3
"""The DEV Release compile builds from one fixed tree and DerivedData per host, under a host lock.

Xcode's compilation cache keys hold the absolute source and DerivedData paths. #24994 turned the
cache on with a per-runner path (RUNNER_NAME + workspace), and the DEV compile lands on 30+ runner
instances, so a compile only hit the cache when the same instance had built before.
scripts/cmux-next/compile-dev-release.sh builds instead from HOME/.../dev-daily-release/host/src,
cloned from the checkout, into one DerivedData per host, holding flock(2) on the host lock through
a descriptor every child inherits. These run it against stub compilers:

- two runner instances on a host build at the same paths;
- the tree is exactly the checked-out tree (a file an earlier build's checkout had is gone);
- a build that starts while another holds the host root builds per instance at once;
- a wrapper killed with SIGKILL while its compile still runs keeps the root until the compile
  exits, then the next build takes it (no stale lock, no shared tree);
- a failed tree setup builds per instance and releases the lock;
- with the cache off or off a mini nothing touches the host root;
- auto (the workflow default) compiles a host build singlefile, the first in a new host tree
  included (it seeds the cache the next landing replays), and every other build whole-module;
  a mode the variable names wins.
"""
from __future__ import annotations

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

import sys as _step_sys  # noqa: E402
from pathlib import Path as _StepPath  # noqa: E402
_step_sys.path.insert(0, str(_StepPath(__file__).resolve().parent))  # tests/cmux_next_step_text.py
from cmux_next_step_text import inline_steps  # noqa: E402
ROOT = Path(__file__).resolve().parents[1]
LOCK_TOOL = ROOT / "scripts/cmux-next/host_build_lock.py"
REAL = {
    "scripts/cmux-next/compile-dev-release.sh": ROOT / "scripts/cmux-next/compile-dev-release.sh",
    "scripts/cmux-next/host_build_lock.py": LOCK_TOOL,
    "scripts/cmux-next/release-derived-data-path.sh": ROOT / "scripts/cmux-next/release-derived-data-path.sh",
    "scripts/ci/canonical-build-root.sh": ROOT / "scripts/ci/canonical-build-root.sh",
    "scripts/ci/apfs_clone.py": ROOT / "scripts/ci/apfs_clone.py",
    "scripts/cmux-next/dev_cas_seed.py": ROOT / "scripts/cmux-next/dev_cas_seed.py",
    "scripts/ci/dev_release_product_reuse.py": ROOT / "scripts/ci/dev_release_product_reuse.py",
    "scripts/ci/ci_process_tree.py": ROOT / "scripts/ci/ci_process_tree.py",
    "scripts/ci/deadline_http.py": ROOT / "scripts/ci/deadline_http.py",
}
# A real one on macOS, where /usr/bin/git and /usr/bin/python3 resolve through it; only hashed here.
DEVELOPER_DIR = os.environ.get("DEVELOPER_DIR") or (
    subprocess.run(["xcode-select", "-p"], capture_output=True, text=True).stdout.strip()
    if sys.platform == "darwin" else "") or "/Applications/Xcode_26.6.app/Contents/Developer"
# The stub compile: where it ran and what it saw, then the app the script zips. With STUB_HOLD it
# writes its pid to STUB_HOLD and waits for STUB_HOLD.go (a build in progress).
STUB_COMPILE = r'''#!/bin/bash
set -eu
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
lock="$HOME/Library/Caches/cmux-next-ci/dev-daily-release/host/lock"
locked=false
python3 "$root/scripts/cmux-next/host_build_lock.py" probe "$lock" || locked=true
python3 - "$root" "$1" "$locked" <<'PY' > "$TEST_LOG"
import json, os, subprocess, sys
root, dd, locked = sys.argv[1:]
print(json.dumps({"root": root, "dd": dd, "head": subprocess.run(["git", "-C", root, "rev-parse", "HEAD"],
    capture_output=True, text=True).stdout.strip(), "stale": os.path.exists(os.path.join(root, "stale.txt")),
    "locked": locked == "true", "acpmux": os.environ.get("CMUX_NEXT_ACPMUX_BIN", ""),
    "swift_mode": os.environ.get("CMUX_NEXT_SWIFT_COMPILATION_MODE", ""),
    "tokens": sorted(k for k in ("CMUX_NEXT_DEV_CAS_TOKEN", "CMUX_NEXT_DEV_CAS_GH_TOKEN", "GH_TOKEN") if k in os.environ)}))
PY
if [[ -n "${STUB_CAS:-}" ]]; then mkdir -p "$1/CompilationCache.noindex/v1.1" && echo "$STUB_CAS" > "$1/CompilationCache.noindex/v1.1/data"; fi
if [[ -n "${STUB_HOLD:-}" ]]; then
  echo $$ > "$STUB_HOLD.tmp" && mv "$STUB_HOLD.tmp" "$STUB_HOLD"
  for _ in $(seq 600); do [[ -e "$STUB_HOLD.go" ]] && break; sleep 0.1; done
fi
mkdir -p "$1/Build/Products/Release/cmux NEXT DEV.app"
exit "${STUB_COMPILE_STATUS:-0}"
'''


def write_executable(path: Path, content: str):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content)
    path.chmod(0o755)


def wait_for(path: Path, seconds: float = 60):
    deadline = time.monotonic() + seconds
    while not path.exists():
        if time.monotonic() > deadline:
            raise AssertionError(f"{path} never appeared")
        time.sleep(0.05)


def probe(lock: Path) -> int:
    return subprocess.run([sys.executable, str(LOCK_TOOL), "probe", str(lock)],
                          stdin=subprocess.DEVNULL, timeout=300).returncode


def wait_free(lock: Path, seconds: float = 30) -> int:
    deadline = time.monotonic() + seconds
    while probe(lock) != 0 and time.monotonic() < deadline:
        time.sleep(0.05)
    return probe(lock)


class HostRootTests(unittest.TestCase):
    def setUp(self):
        if sys.platform != "darwin" and not shutil.which("rsync"):
            self.skipTest("canonical-build-root.sh copies with rsync off macOS")
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(os.path.realpath(self.temp.name))
        self.home = self.root / "home"
        self.home.mkdir()
        self.host = self.home / "Library/Caches/cmux-next-ci/dev-daily-release/host"
        self.lock = self.host / "lock"
        self.bin = self.root / "bin"
        write_executable(self.bin / "xcodebuild", '#!/bin/bash\necho "Xcode 26.6"; echo "Build version 17F1"\n')
        write_executable(self.bin / "xcrun", '#!/bin/bash\necho 26A1\n')
        write_executable(self.bin / "ditto", '#!/bin/bash\ntouch "${@: -1}"\n')
        # This interpreter: macOS's /usr/bin/python3 is an xcrun shim (so is git: DEVELOPER_DIR above).
        (self.bin / "python3").symlink_to(sys.executable)
        self.jobs = 0
        self.pids = []
        self.addCleanup(self.kill_leftovers)

    def kill_leftovers(self):
        for pid in self.pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass

    def workspace(self, name: str, *, extra: str = "") -> Path:
        ws = self.root / name / "_work/cmux/cmux"
        for rel, src in REAL.items():
            (ws / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src, ws / rel)
        write_executable(ws / "scripts/cmux-next/check-cmux-scheme-compile.sh", STUB_COMPILE)
        write_executable(ws / "scripts/cmux-next/check-app-personalities.sh", "#!/bin/bash\n")
        (ws / "Sources.swift").write_text(f"// {name} {extra}\n")
        git = ["git", "-C", str(ws), "-c", "user.name=t", "-c", "user.email=t@t"]
        subprocess.run(["git", "init", "-q", str(ws)], check=True)
        subprocess.run(git + ["add", "-A"], check=True)
        subprocess.run(git + ["commit", "-qm", name], check=True)
        return ws

    def start(self, ws: Path, runner: str = "cmux14-glaeda-2", **overrides):
        self.jobs += 1
        job = self.root / f"job-{self.jobs}"
        job.mkdir()
        env = git_fixture_env.fixture_env({
            "PATH": f"{self.bin}:/usr/bin:/bin", "HOME": str(self.home), "RUNNER_TEMP": str(job),
            "RUNNER_NAME": runner, "GITHUB_WORKSPACE": str(ws), "TEST_LOG": str(job / "seen.json"),
            "CMUX_NEXT_RUNNER": "glaeda-side-std-xcode-26.6", "CMUX_NEXT_COMPILATION_CACHE": "1",
            "DEVELOPER_DIR": DEVELOPER_DIR,
            # The bare compile: the product parts (dev-product-components.sh) fetch and build for real.
            "CMUX_NEXT_DEV_PRODUCT": "0",
        })
        env.update(overrides)
        proc = subprocess.Popen(["/bin/bash", str(ws / "scripts/cmux-next/compile-dev-release.sh"),
                                 str(job / "app.zip")], cwd=ws, env=env, text=True,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        self.pids.append(proc.pid)
        return proc, job

    def finish(self, proc, job: Path, status: int = 0) -> dict:
        out, _ = proc.communicate(timeout=120)
        self.assertEqual(proc.returncode, status, out)
        if status:
            return {"out": out}
        self.assertTrue((job / "app.zip").exists(), "no archive")
        seen = json.loads((job / "seen.json").read_text())
        seen["out"] = out
        return seen

    def compile(self, ws: Path, runner: str = "cmux14-glaeda-2", **overrides) -> dict:
        return self.finish(*self.start(ws, runner, **overrides))

    def assert_host(self, seen: dict, ws: Path):
        self.assertEqual(seen["root"], str(self.host / "src"), seen["out"])
        self.assertTrue(seen["dd"].startswith(str(self.host / "Release/xcode-")), seen["dd"])
        self.assertTrue(seen["locked"], "the host build ran without the host lock")
        self.assertEqual(seen["head"], subprocess.run(["git", "-C", str(ws), "rev-parse", "HEAD"],
                                                       capture_output=True, text=True).stdout.strip())

    def assert_instance(self, seen: dict, ws: Path, *, other_holder: bool = False):
        self.assertEqual(seen["root"], str(ws), seen["out"])
        self.assertNotIn("/host/", seen["dd"])
        if not other_holder:
            self.assertFalse(seen["locked"], "a per-instance build kept the host lock")

    def test_the_compile_cache_seed_keeps_its_tokens_from_the_build_and_marks_the_host(self):
        ws = self.workspace("runner-2")
        zstd = self.bin / "zstd"
        write_executable(zstd, "#!/bin/bash\nexec cat\n")
        pack = self.root / "pack"
        seen = self.compile(ws, CMUX_NEXT_DEV_CAS_TOKEN="store-token", CMUX_NEXT_DEV_CAS_GH_TOKEN="gh-token",
                            CMUX_NEXT_DEV_CAS_PACK_DIR=str(pack), CMUX_NEXT_DEV_CAS_ZSTD=str(zstd), STUB_CAS="objects")
        self.assert_host(seen, ws)
        self.assertEqual(seen["tokens"], [], "a compile cache token reached the build's environment")
        self.assertIn("no seed installed: the shared compile cache is off", seen["out"])
        marker = json.loads((self.host / "cas-origin.json").read_text())
        self.assertEqual(marker["sha"], seen["head"])
        info = json.loads((pack / "pack.json").read_text())
        self.assertEqual((info["source_sha"], info["key_fields"]["derived_data"]), (seen["head"], seen["dd"]))
        self.assertTrue((pack / "seed.tar.zst").is_file())

    def test_two_runner_instances_build_at_one_host_path(self):
        first = self.compile(self.workspace("runner-2"), "cmux14-glaeda-2")
        second = self.compile(self.workspace("runner-5"), "cmux14-glaeda-5")
        self.assert_host(first, self.root / "runner-2/_work/cmux/cmux")
        self.assert_host(second, self.root / "runner-5/_work/cmux/cmux")
        self.assertEqual((first["root"], first["dd"]), (second["root"], second["dd"]),
                         "two runner instances built at different paths: the cache keys cannot match")
        self.assertEqual(probe(self.lock), 0, "the host lock outlived the build")

    def test_the_host_tree_is_exactly_this_checkout(self):
        old = self.workspace("runner-2")
        (old / "stale.txt").write_text("from an earlier checkout\n")
        self.assertTrue(self.compile(old)["stale"])
        new = self.workspace("runner-5", extra="next commit")
        seen = self.compile(new, "cmux14-glaeda-5")
        self.assert_host(seen, new)
        self.assertFalse(seen["stale"], "a file from an earlier build's tree survived into the host tree")
        self.assertIn("next commit", (self.host / "src/Sources.swift").read_text())

    def test_a_build_during_another_builds_per_instance_at_once(self):
        hold = self.root / "hold"
        first, first_job = self.start(self.workspace("runner-2"), STUB_HOLD=str(hold))
        wait_for(hold)
        ws = self.workspace("runner-5")
        started = time.monotonic()
        seen = self.compile(ws, "cmux14-glaeda-5")
        self.assertLess(time.monotonic() - started, 60, "a busy host root made the build wait")
        self.assert_instance(seen, ws, other_holder=True)
        self.assertIn("another build holds the host root", seen["out"])
        self.assertEqual(probe(self.lock), 1, "the fallback build dropped the running build's lock")
        (self.root / "hold.go").touch()
        self.assert_host(self.finish(first, first_job), self.root / "runner-2/_work/cmux/cmux")

    def test_a_killed_wrapper_keeps_the_root_until_its_compile_exits(self):
        hold = self.root / "hold"
        wrapper, _ = self.start(self.workspace("runner-2"), STUB_HOLD=str(hold))
        wait_for(hold)
        compile_pid = int(hold.read_text())
        self.pids.append(compile_pid)
        wrapper.kill()  # SIGKILL: no trap runs
        wrapper.wait(timeout=60)
        wrapper.stdout.close()
        ws = self.workspace("runner-5")
        self.assert_instance(self.compile(ws, "cmux14-glaeda-5"), ws, other_holder=True)
        os.kill(compile_pid, signal.SIGKILL)
        self.assertEqual(wait_free(self.lock), 0, "the lock outlived every process that held it")
        self.assert_host(self.compile(ws, "cmux14-glaeda-5"), ws)

    def test_a_lock_file_left_behind_is_not_held(self):
        self.host.mkdir(parents=True)
        self.lock.write_text(json.dumps({"pid": 1, "runner": "gone"}))
        ws = self.workspace("runner-2")
        self.assert_host(self.compile(ws), ws)

    def test_a_failed_tree_setup_builds_per_instance_and_releases_the_lock(self):
        if os.geteuid() == 0:
            self.skipTest("root removes a read-only directory")
        ws = self.workspace("runner-2")
        locked = self.host / "src/locked"
        locked.mkdir(parents=True)
        (locked / "file").write_text("x")
        locked.chmod(0o500)
        self.addCleanup(locked.chmod, 0o700)
        seen = self.compile(ws)
        self.assert_instance(seen, ws)
        self.assertIn("host tree setup failed", seen["out"])

    def test_cache_off_or_off_a_mini_never_touches_the_host_root(self):
        ws = self.workspace("runner-2")
        for overrides in ({"CMUX_NEXT_COMPILATION_CACHE": "0"}, {"CMUX_NEXT_RUNNER": "blacksmith-6vcpu-macos-26"}):
            with self.subTest(overrides=overrides):
                self.assert_instance(self.compile(ws, **overrides), ws)
                self.assertFalse(self.host.exists())

    def test_the_checkout_acpmux_is_read_from_the_host_tree(self):
        ws = self.workspace("runner-2")
        (ws / "cmux-tui/target/hosted/tree/k").mkdir(parents=True)
        (ws / "cmux-tui/target/hosted/tree/k/acpmux").write_text("bin")
        seen = self.compile(ws, CMUX_NEXT_ACPMUX_BIN=str(ws / "cmux-tui/target/hosted/tree/k/acpmux"))
        self.assertEqual(seen["acpmux"], str(self.host / "src/cmux-tui/target/hosted/tree/k/acpmux"))
        elsewhere = str(self.root / "job-temp/acpmux")
        self.assertEqual(self.compile(ws, CMUX_NEXT_ACPMUX_BIN=elsewhere)["acpmux"], elsewhere)

    def test_the_report_names_the_commit_the_host_tree_held(self):
        report = self.root / "report.txt"
        first = self.workspace("runner-2")
        self.compile(first, CMUX_NEXT_DEV_COMPILE_REPORT=str(report))
        self.assertIn("mode=host\n", report.read_text())
        self.assertIn("previous_sha=\n", report.read_text(), "a fresh host holds no earlier build")
        first_head = subprocess.run(["git", "-C", str(first), "rev-parse", "HEAD"],
                                    capture_output=True, text=True).stdout.strip()
        seen = self.compile(self.workspace("runner-5", extra="next"), "cmux14-glaeda-5", CMUX_NEXT_DEV_COMPILE_REPORT=str(report))
        self.assertIn(f"previous_sha={first_head}\n", report.read_text(), "the landing log names the cache's commit")
        self.assertIn(f"compilation cache source sha: {first_head}\n", seen["out"], "the per-landing harness reads this line")
        self.compile(first, CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26", CMUX_NEXT_DEV_COMPILE_REPORT=str(report))
        self.assertIn("mode=instance\n", report.read_text())
        self.assertIn("previous_sha=\n", report.read_text())

    def test_auto_compiles_singlefile_on_the_host_cache_and_whole_module_without_it(self):
        report = self.root / "report.txt"
        first = self.workspace("runner-2")
        seen = self.compile(first, CMUX_NEXT_SWIFT_COMPILATION_MODE="auto", CMUX_NEXT_DEV_COMPILE_REPORT=str(report))
        self.assertEqual(seen["swift_mode"], "singlefile", "a first host build seeds the host cache")
        self.assertIn("no host cache yet: singlefile, so the fleet seed applies and this build fills the cache -> singlefile", seen["out"])
        self.assertIn("swift_mode=singlefile\n", report.read_text())
        seen = self.compile(self.workspace("runner-5", extra="next"), "cmux14-glaeda-5")
        self.assertEqual(seen["swift_mode"], "singlefile", "unset is auto")
        self.assertIn("host cache from ", seen["out"])
        for overrides, why in (({"CMUX_NEXT_COMPILATION_CACHE": "0"}, "compilation cache off"),
                               ({"CMUX_NEXT_RUNNER": "blacksmith-6vcpu-macos-26"}, "not a mini")):
            with self.subTest(overrides=overrides):
                seen = self.compile(first, CMUX_NEXT_SWIFT_COMPILATION_MODE="auto",
                                    CMUX_NEXT_DEV_COMPILE_REPORT=str(report), **overrides)
                self.assertEqual(seen["swift_mode"], "wholemodule", seen["out"])
                self.assertIn(f"cache cold: {why} -> wholemodule", seen["out"])
                self.assertIn("swift_mode=wholemodule\n", report.read_text())

    def test_a_blacksmith_vm_with_its_restored_cache_compiles_singlefile_from_the_checkout(self):
        report = self.root / "report.txt"
        ws = self.workspace("runner-2")
        seen = self.compile(ws, CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26", CMUX_NEXT_DEV_VM_CACHE="1",
                            CMUX_NEXT_SWIFT_COMPILATION_MODE="auto", CMUX_NEXT_DEV_COMPILE_REPORT=str(report))
        self.assertEqual(seen["swift_mode"], "singlefile", seen["out"])
        self.assertIn("VM cache from actions/cache", seen["out"])
        self.assertIn("mode=vm\n", report.read_text())
        self.assertEqual(seen["root"], str(ws), "a VM builds from its checkout, the same path on every VM")
        self.assertTrue(seen["dd"].endswith("/cmux-next-dev-daily-release"), seen["dd"])
        self.assertFalse(self.host.exists(), "a VM build never touches the host root")
        seen = self.compile(ws, CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26", CMUX_NEXT_DEV_VM_CACHE="1",
                            CMUX_NEXT_COMPILATION_CACHE="0", CMUX_NEXT_SWIFT_COMPILATION_MODE="auto")
        self.assertIn("cache cold: not a mini -> wholemodule", seen["out"], "the cache switch still turns it off")

    def test_auto_compiles_whole_module_while_another_build_holds_the_host_root(self):
        hold = self.root / "hold"
        first, first_job = self.start(self.workspace("runner-2"), STUB_HOLD=str(hold))
        wait_for(hold)
        seen = self.compile(self.workspace("runner-5"), "cmux14-glaeda-5", CMUX_NEXT_SWIFT_COMPILATION_MODE="auto")
        self.assertEqual(seen["swift_mode"], "wholemodule", seen["out"])
        self.assertIn("cache cold: another build holds the host root -> wholemodule", seen["out"])
        (self.root / "hold.go").touch()
        self.assertEqual(self.finish(first, first_job)["swift_mode"], "singlefile")

    def test_a_mode_the_variable_names_wins(self):
        ws = self.workspace("runner-2")
        self.assertEqual(self.compile(ws, CMUX_NEXT_SWIFT_COMPILATION_MODE="wholemodule")["swift_mode"], "wholemodule")
        seen = self.compile(ws, CMUX_NEXT_SWIFT_COMPILATION_MODE="singlefile", CMUX_NEXT_RUNNER="blacksmith-6vcpu-macos-26")
        self.assertEqual(seen["swift_mode"], "singlefile")
        self.assertIn("set by CMUX_NEXT_SWIFT_COMPILATION_MODE -> singlefile", seen["out"])
        proc, job = self.start(ws, CMUX_NEXT_SWIFT_COMPILATION_MODE="fast")
        self.assertIn("unsupported CMUX_NEXT_SWIFT_COMPILATION_MODE 'fast'", self.finish(proc, job, status=2)["out"])
        self.assertEqual(probe(self.lock), 0)

    def test_a_failed_compile_fails_and_releases_the_lock(self):
        proc, job = self.start(self.workspace("runner-2"), STUB_COMPILE_STATUS="65")
        self.finish(proc, job, status=65)
        self.assertEqual(probe(self.lock), 0)


class LockTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.lock = Path(self.temp.name) / "lock"

    def hold(self, extra: str = "exec sleep 120"):
        """A shell that takes the lock the way compile-dev-release.sh does, then runs EXTRA."""
        proc = subprocess.Popen(["/bin/bash", "-c", f'exec 9>>"$0"; "$1" "$2" acquire "$0" --fd 9; echo $?; {extra}',
                                 str(self.lock), sys.executable, str(LOCK_TOOL)], stdout=subprocess.PIPE, text=True,
                                 stdin=subprocess.DEVNULL)
        self.addCleanup(lambda: (proc.kill(), proc.wait(), proc.stdout.close()))
        return proc, int(proc.stdout.readline())

    def test_one_holder_at_a_time_without_waiting(self):
        self.assertEqual(probe(self.lock), 0)
        first, status = self.hold()
        self.assertEqual(status, 0)
        self.assertEqual(probe(self.lock), 1)
        started = time.monotonic()
        _, status = self.hold()
        self.assertEqual(status, 1)
        self.assertLess(time.monotonic() - started, 10)
        first.kill()
        first.wait()
        self.assertEqual(wait_free(self.lock), 0, "the kernel did not drop a killed holder's lock")

    def test_a_child_keeps_the_lock_after_its_shell_is_gone(self):
        proc, status = self.hold(extra="sleep 120 & echo $!; wait")
        self.assertEqual(status, 0)
        child = int(proc.stdout.readline())
        self.addCleanup(lambda: os.kill(child, signal.SIGKILL) if probe(self.lock) else None)
        proc.kill()
        proc.wait()
        self.assertEqual(probe(self.lock), 1, "the lock went with the shell while its child still ran")
        os.kill(child, signal.SIGKILL)
        self.assertEqual(wait_free(self.lock), 0)

    def test_a_descriptor_for_another_file_is_an_error(self):
        self.lock.touch()
        other = Path(self.temp.name) / "other"
        result = subprocess.run(["/bin/bash", "-c", 'exec 9>>"$0"; "$1" "$2" acquire "$3" --fd 9',
                                 str(other), sys.executable, str(LOCK_TOOL), str(self.lock)],
                                 stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(result.returncode, 2)


class WorkflowTests(unittest.TestCase):
    def test_the_dev_step_compiles_through_the_host_root(self):
        text = inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text())
        step = text[text.index("id: compile-cmux-next-dev-release\n"):text.index("      - name: Upload DEV daily compile timing")]
        self.assertIn('scripts/cmux-next/compile-dev-release.sh "$archive"', step)
        self.assertNotIn("check-cmux-scheme-compile.sh", step, "the step builds around the host root")
        self.assertIn("CMUX_NEXT_COMPILATION_CACHE: ${{ vars.CMUX_NEXT_DEV_COMPILATION_CACHE || '1' }}", step)
        # auto: compile-dev-release.sh picks the mode from the build mode; the variable still wins.
        self.assertIn("CMUX_NEXT_SWIFT_COMPILATION_MODE: ${{ vars.CMUX_NEXT_DEV_SWIFT_COMPILATION_MODE || 'auto' }}", step)
        # Every reuse key and REF settings line names the same policy as the compile, never a resolved mode.
        self.assertNotIn("CMUX_NEXT_DEV_SWIFT_COMPILATION_MODE || 'singlefile'", text)


if __name__ == "__main__":
    unittest.main()
