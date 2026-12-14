#!/usr/bin/env python3
"""The cmux-tui tree jobs install Debian packages only when they are missing.

Run 44363923089 (2026-11-18): the three build legs placed on our own GCP build lanes failed in
15 s at "Install Linux build dependencies". The step ran `sudo apt-get update` and `sudo apt-get
install -y ...` unconditionally; the runner user there has no sudo, and every package was already
installed. scripts/ci/apt-ensure.sh asks dpkg first, installs only what is missing, takes sudo only
then, and fails naming the missing packages when it cannot install them.

This runs the script against stub dpkg-query, sudo and apt-get, and checks that no step of the
tree path's workflows calls apt-get with sudo directly any more.

Two steps of one job that run side by side and install the same package take turns: the second one's apt-get
update found the first one's lists lock, its install read empty lists, and the step failed while the other one
installed zsh (cmux#75578, tooling-tests jobs 146025129491 and 146079193268, 2026-12-06).
"""

from __future__ import annotations

# The script passes `-o Acquire::...=N` network limits to apt-get; the stubs read the call without them.
STRIP_APT_OPTIONS = ('a=(); while [ $# -gt 0 ]; do if [ "$1" = -o ]; then shift 2; else a+=("$1"); shift; fi; done; '
                     'set -- "${a[@]}"\n')

import os
import re
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "apt-ensure.sh"
TREE_WORKFLOWS = (
    "cmux-tui-artifacts.yml",
    "cmux-tui-build-package.yml",
    "cmux-tui-tree-request.yml",
    "cmux-tui-spec.yml",
)


def write_stub(directory: Path, name: str, body: str) -> None:
    path = directory / name
    path.write_text("#!/usr/bin/env bash\n" + body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class AptEnsureTest(unittest.TestCase):
    def run_script(self, installed: set[str], sudo: bool, *packages: str) -> tuple[subprocess.CompletedProcess, list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp) / "bin"
            stubs.mkdir()
            calls = Path(tmp) / "calls"
            state = Path(tmp) / "installed"
            state.write_text("\n".join(sorted(installed)) + "\n", encoding="utf-8")
            # dpkg-query -W -f=FORMAT PACKAGE: "installed" for a package in the state file.
            write_stub(stubs, "dpkg-query",
                       f'grep -qx -- "${{@: -1}}" {state} && printf installed || exit 1\n')
            # apt-get install -y P...: records the call and marks each package installed.
            write_stub(stubs, "apt-get",
                       STRIP_APT_OPTIONS +
                       f'echo "apt-get $*" >> {calls}\n'
                       f'if [ "$1" = install ]; then shift 2; printf "%s\\n" "$@" >> {state}; fi\n')
            write_stub(stubs, "sudo",
                       f'echo "sudo $*" >> {calls}\n'
                       + ('[ "$1" = -n ] && shift; [ "$1" = true ] && exit 0; exec "$@"\n' if sudo else "exit 1\n"))
            write_stub(stubs, "id", '[ "$1" = -u ] && echo 1010 || echo ghrun\n')
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "RUNNER_NAME": "lane-build-1"}
            result = subprocess.run(["bash", str(SCRIPT), *packages], env=env, text=True,
                                    capture_output=True, check=False, stdin=subprocess.DEVNULL)
            log = calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []
            return result, log

    def test_nothing_missing_runs_no_sudo_and_no_apt(self) -> None:
        packages = ("binutils", "clang", "libclang-dev", "musl-tools", "pkg-config")
        result, calls = self.run_script(set(packages), False, *packages)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls, [])

    def test_missing_without_sudo_fails_naming_the_packages(self) -> None:
        result, calls = self.run_script({"clang", "binutils"}, False, "binutils", "clang", "musl-tools", "pkg-config")
        self.assertEqual(result.returncode, 1)
        self.assertIn("lane-build-1 is missing musl-tools pkg-config", result.stdout)
        self.assertIn("no passwordless sudo", result.stdout)
        self.assertFalse([call for call in calls if "apt-get" in call], calls)

    def test_missing_with_sudo_installs_only_the_missing_ones(self) -> None:
        result, calls = self.run_script({"clang-19"}, True, "clang-19", "lld-19", "llvm-19")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Through apt-retry.sh: bounded, with its Acquire and lock options before the packages.
        self.assertTrue(any(c.startswith("apt-get install ") and c.endswith(" -y lld-19 llvm-19") for c in calls), calls)
        self.assertNotIn("clang-19", " ".join(call for call in calls if "install" in call))

    def test_two_callers_side_by_side_take_turns_and_the_second_installs_nothing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp) / "bin"
            stubs.mkdir()
            calls = Path(tmp) / "calls"
            state = Path(tmp) / "installed"
            state.write_text("", encoding="utf-8")
            held = Path(tmp) / "apt-lock"
            write_stub(stubs, "dpkg-query",
                       f'grep -qx -- "${{@: -1}}" {state} && printf installed || exit 1\n')
            # apt-get holds the lists and dpkg locks while it runs; a second apt-get meanwhile fails on them, and an
            # install that could not update first finds no candidate, as on a fresh runner whose lists are empty.
            write_stub(stubs, "apt-get",
                       STRIP_APT_OPTIONS +
                       f'echo "apt-get $*" >> {calls}\n'
                       f'mkdir {held} 2>/dev/null || {{ echo "E: Could not get lock {held}" >&2; exit 100; }}\n'
                       f'sleep 0.5\n'
                       f'if [ "$1" = install ]; then shift 2; printf "%s\\n" "$@" >> {state}; fi\n'
                       f'rmdir {held}\n')
            write_stub(stubs, "sudo", '[ "$1" = -n ] && shift; [ "$1" = true ] && exit 0; exec "$@"\n')
            write_stub(stubs, "id", '[ "$1" = -u ] && echo 1010 || echo ghrun\n')
            # util-linux flock -w SECONDS FD, here as fcntl.flock on the shell's inherited descriptor (macOS has none).
            flock = stubs / "flock"
            flock.write_text(f"#!{sys.executable}\nimport fcntl, sys\nfcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX)\n",
                             encoding="utf-8")
            flock.chmod(0o755)
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "RUNNER_NAME": "blacksmith-4vcpu",
                   "RUNNER_TEMP": tmp}
            env.pop("APT_ENSURE_LOCK", None)
            callers = [subprocess.Popen(["bash", str(SCRIPT), "zsh"], env=env, text=True,
                                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL) for _ in range(2)]
            outputs = [caller.communicate(timeout=60)[0] for caller in callers]
            for caller, output in zip(callers, outputs):
                self.assertEqual(caller.returncode, 0, output)
            log = calls.read_text(encoding="utf-8").splitlines()
            installs = [call for call in log if call.startswith("apt-get install ") and "--download-only" not in call]
            self.assertEqual(len(installs), 1, log)
            self.assertTrue(installs[0].endswith(" -y zsh"), log)
            self.assertTrue(any("already installed: zsh" in output for output in outputs), outputs)

    def run_with_dpkg_interrupted(self, broken_at_start: bool) -> tuple[subprocess.CompletedProcess, list[str], list[str]]:
        # Job 151484925016 (2026-12-14): the per-attempt timeout killed dpkg mid-unpack, and attempt 2 failed at once on
        # "dpkg was interrupted, you must manually run 'sudo dpkg --configure -a'", leaving the runner broken.
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp) / "bin"
            stubs.mkdir()
            calls = Path(tmp) / "calls"
            state = Path(tmp) / "installed"
            state.write_text("", encoding="utf-8")
            interrupted = Path(tmp) / "interrupted"
            first = Path(tmp) / "first-unpack-done"
            if broken_at_start:
                interrupted.touch()
                first.touch()
            write_stub(stubs, "dpkg-query",
                       f'grep -qx -- "${{@: -1}}" {state} && printf installed || exit 1\n')
            # The first unpack dies half done and leaves dpkg interrupted; apt-get then refuses until dpkg is finished.
            write_stub(stubs, "apt-get",
                       STRIP_APT_OPTIONS +
                       f'echo "apt-get $*" >> {calls}\n'
                       f'[ "$1" = install ] || exit 0\n'
                       f'if [ -e {interrupted} ]; then echo "E: dpkg was interrupted" >&2; exit 100; fi\n'
                       f'[ "$2" = --download-only ] && exit 0\n'
                       f'if [ ! -e {first} ]; then touch {first} {interrupted}; exit 137; fi\n'
                       f'shift 3; printf "%s\\n" "$@" >> {state}\n')
            write_stub(stubs, "dpkg",
                       f'echo "dpkg $*" >> {calls}\n'
                       f'[ "$1 $2" = "--configure -a" ] && rm -f {interrupted}\n')
            write_stub(stubs, "sudo", '[ "$1" = -n ] && shift; [ "$1" = true ] && exit 0; exec "$@"\n')
            write_stub(stubs, "id", '[ "$1" = -u ] && echo 1010 || echo ghrun\n')
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "RUNNER_NAME": "lane-build-1"}
            result = subprocess.run(["bash", str(SCRIPT), "clang", "libclang-dev"], env=env, text=True,
                                    capture_output=True, check=False, stdin=subprocess.DEVNULL)
            log = calls.read_text(encoding="utf-8").splitlines()
            return result, log, state.read_text(encoding="utf-8").split()

    def test_an_install_killed_mid_unpack_is_finished_and_retried(self) -> None:
        result, log, installed = self.run_with_dpkg_interrupted(broken_at_start=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr + "\n".join(log))
        self.assertIn("dpkg --configure -a", log)
        self.assertEqual(installed, ["clang", "libclang-dev"])

    def test_a_runner_an_earlier_job_left_interrupted_recovers(self) -> None:
        result, log, installed = self.run_with_dpkg_interrupted(broken_at_start=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr + "\n".join(log))
        self.assertEqual(installed, ["clang", "libclang-dev"])

    def test_only_the_download_runs_under_the_timeout(self) -> None:
        # Killing apt-get while dpkg unpacks breaks the runner; only the network part may be bounded.
        text = SCRIPT.read_text(encoding="utf-8")
        for line in text.splitlines():
            if re.search(r"\bapt-get\b.*\binstall\b", line) and not line.lstrip().startswith("#"):
                with self.subTest(line=line):
                    self.assertEqual("bounded" in line, "--download-only" in line)

    def test_the_tree_workflows_never_run_apt_get_under_sudo(self) -> None:
        for name in TREE_WORKFLOWS:
            text = (ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8")
            with self.subTest(workflow=name):
                self.assertIsNone(re.search(r"sudo\s+(-\S+\s+)*apt(-get)?\s", text))

    def test_a_replayed_commit_runs_the_kept_helper(self) -> None:
        # cmux#47809 review: a commit replayed from before 2026-11-18 has no scripts/ci/apt-ensure.sh, so a
        # step after "Check out the replayed commit" runs the copy kept in RUNNER_TEMP before the checkout.
        text = (ROOT / ".github" / "workflows" / "cmux-tui-spec.yml").read_text(encoding="utf-8")
        for match in re.finditer(r"- name: Check out the replayed commit\n", text):
            before, after = text[:match.start()], text[match.end():]
            job_end = re.search(r"\n  [A-Za-z0-9_-]+:\n", after)
            after = after[:job_end.start()] if job_end else after
            keep_at = before.rfind("- name: Keep this run's check scripts")
            self.assertNotEqual(keep_at, -1)
            keep_step = before[keep_at:].split("\n      - name:")[0]
            self.assertIn("scripts/ci/apt-ensure.sh", keep_step)
            self.assertNotRegex(after, r"bash scripts/ci/apt-ensure\.sh")
            self.assertIn('bash "$RUNNER_TEMP/apt-ensure.sh"', after)


if __name__ == "__main__":
    unittest.main()
