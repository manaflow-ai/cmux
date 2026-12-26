#!/usr/bin/env python3
"""Ratchet: an apt install in a workflow survives a Debian mirror that is mid-sync.

Handbook install-on-a-stale-package-list (mirror-sync section). On 2026-11-27, 10 false reds in 24 h were
"Swift packages on Linux" failing `apt-get update -qq && apt-get install ...` with "E: Failed to fetch <url>
File has unexpected size ... Mirror sync in progress?": a rerun a minute later was green. Fix at the class:

  * scripts/ci/apt-retry.sh runs update + install with Acquire::Retries and, only on a mirror-sync message
    (unexpected size, Hash Sum mismatch, ...), updates and installs again; any other failure stays red at once.
  * a line in .github/ that runs `apt-get update` must carry Acquire::Retries, or be in LEGACY below.

LEGACY counts the bare `apt-get update` lines that predate this ratchet, per file: a ceiling. A file may not gain
one. A file that loses one prints a warning naming the entry to lower, and does not fail: this file is cmux-infra's
copy, so a cmux pull request that removes a bare line cannot lower its entry in the same change, and an infra change
that lowers it first turns cmux's base red until that pull request merges (cmux#75162 was refused for removing one).
Lower the entry here once the cmux change has merged.
"""

from __future__ import annotations

import os
import re
import stat
import subprocess
import tempfile
import unittest
import multiprocessing
import sys
import threading
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "apt-retry.sh"

LEGACY = {
    ".github/actions/pr-media-publish/action.yml": 1,
    ".github/workflows/app-ffi-release.yml": 1,
    ".github/workflows/app-store-shelf.yml": 1,
    ".github/workflows/cloud-capture-provision.yml": 1,
    ".github/workflows/cloud-chief-machine.yml": 1,
    ".github/workflows/cloud-journey-pr.yml": 2,
    ".github/workflows/cloudflare-relay.yml": 1,
    ".github/workflows/cmux-browser-host-chromium.yml": 1,
    ".github/workflows/cmux-duress.yml": 1,
    ".github/workflows/cmux-next-base-autofix.yml": 1,
    ".github/workflows/cmux-next-car-guards.yml": 1,
    ".github/workflows/cmux-next-fast-gates.yml": 1,
    ".github/workflows/cmux-next-hot-verify.yml": 1,
    ".github/workflows/cmux-next-iphone-clips.yml": 1,
    ".github/workflows/cmux-next-media.yml": 2,
    ".github/workflows/cmux-next-pr-autofix.yml": 1,
    ".github/workflows/cmux-next-shell-integration.yml": 1,
    ".github/workflows/cmux-next-source-archive.yml": 1,
    ".github/workflows/cmux-tui-headless-debug.yml": 1,
    ".github/workflows/cmux-tui-sdks.yml": 4,
    ".github/workflows/cmux-tui-testbox-warmup.yml": 1,
    ".github/workflows/cmux-tui-windows-check.yml": 1,
    ".github/workflows/cmux-tui.yml": 6,
    ".github/workflows/cmux-vm-secrets-seal.yml": 1,
    ".github/workflows/fast-checks.yml": 1,
    ".github/workflows/gateway-e2e.yml": 1,
    ".github/workflows/migrate-journey-pr.yml": 1,
    ".github/workflows/nightly.yml": 1,
    ".github/workflows/pool-build-path.yml": 1,
    ".github/workflows/repro-capsule-journey.yml": 1,
    ".github/workflows/rfd0135-gates.yml": 1,
    ".github/workflows/rust-workspaces.yml": 1,
    ".github/workflows/screen-share-drop-gate.yml": 1,
    ".github/workflows/sdk-publish-crates.yml": 1,
    ".github/workflows/sdk-publish-go.yml": 1,
    ".github/workflows/sdk-publish-java.yml": 1,
    ".github/workflows/sdk-publish-npm.yml": 1,
    ".github/workflows/sdk-publish-python.yml": 1,
    ".github/workflows/tailnet-stable-node-move.yml": 1,
}


def bare_update_lines(path: Path) -> int:
    count = 0
    for line in path.read_text(encoding="utf-8").splitlines():
        if "apt-get update" in line and "Acquire::Retries" not in line and not line.lstrip().startswith("#"):
            count += 1
    return count


def ratchet(root: Path, legacy: dict[str, int]) -> tuple[list[str], list[str]]:
    """(problems, stale): a file over its LEGACY ceiling is a problem; one under it is only stale."""
    files = sorted((root / ".github" / "workflows").glob("*.yml")) + sorted((root / ".github" / "actions").glob("*/action.yml"))
    problems, stale = [], []
    for path in files:
        rel = path.relative_to(root).as_posix()
        found, allowed = bare_update_lines(path), legacy.get(rel, 0)
        if found > allowed:
            problems.append(f"{rel}: {found} bare `apt-get update` (allowed {allowed}); use `bash scripts/ci/apt-retry.sh -y PKG...` "
                            "after a checkout, else add `-o Acquire::Retries=3` and retry the step's update+install")
        elif found < allowed:
            stale.append(f"{rel}: {found} bare `apt-get update` left, LEGACY says {allowed}; lower it in cmux-infra "
                         "(cmux/tests/test_ci_workflow_apt_mirror_sync.py) once this change has merged")
    return problems, stale


class WorkflowRatchet(unittest.TestCase):
    def test_no_new_bare_apt_get_update(self) -> None:
        problems, stale = ratchet(ROOT, LEGACY)
        for line in stale:
            print(f"::warning title=apt ratchet entry to lower::{line}")
        self.assertEqual(problems, [], "\n" + "\n".join(problems))

    def test_a_file_under_its_ceiling_warns_and_one_over_it_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / ".github" / "workflows").mkdir(parents=True)
            (root / ".github" / "workflows" / "fixed.yml").write_text("run: apt-get update -o Acquire::Retries=3\n", encoding="utf-8")
            (root / ".github" / "workflows" / "added.yml").write_text("run: apt-get update\n", encoding="utf-8")
            problems, stale = ratchet(root, {".github/workflows/fixed.yml": 1})
            self.assertEqual([p.split(":")[0] for p in problems], [".github/workflows/added.yml"])
            self.assertEqual([p.split(":")[0] for p in stale], [".github/workflows/fixed.yml"])
            problems, stale = ratchet(root, {".github/workflows/fixed.yml": 1, ".github/workflows/added.yml": 1})
            self.assertEqual(problems, [])

    def test_the_swift_linux_installs_use_the_retrying_script(self) -> None:
        text = (ROOT / ".github" / "workflows" / "swift-linux-packages.yml").read_text(encoding="utf-8")
        self.assertNotIn("apt-get update", text)
        self.assertIn("scripts/ci/apt-retry.sh", text)

    def test_ensure_swift_updates_only_through_the_retrying_script(self) -> None:
        # Its own bounded `apt-get update` loop never moved off a stalled archive: 5 of 9 mobile-core-linux runs on
        # feat-cmux-next failed "could not install libcurl4-openssl-dev" in 255 s with no apt line (2026-12-09).
        text = (ROOT / "scripts" / "ci" / "ensure-swift.sh").read_text(encoding="utf-8")
        code = [line for line in text.splitlines() if not line.lstrip().startswith("#")]
        self.assertFalse([line for line in code if "apt-get update" in line], "ensure-swift.sh runs its own apt-get update")
        self.assertTrue(any('apt-retry.sh"' in line for line in code), "ensure-swift.sh does not call apt-retry.sh")


def write_stub(directory: Path, name: str, body: str) -> None:
    path = directory / name
    path.write_text("#!/usr/bin/env bash\n" + body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class AptRetryScript(unittest.TestCase):
    def run_script(self, update_failures: list[str], install_error: str = "") -> tuple[int, int, str]:
        """Run with an apt-get stub whose first updates print the given errors and fail."""
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp) / "bin"
            stubs.mkdir()
            state = Path(tmp) / "updates"
            state.write_text("0", encoding="utf-8")
            installs = Path(tmp) / "installs"
            installs.write_text("", encoding="utf-8")
            errors = Path(tmp) / "errors"
            errors.write_text("\n".join(update_failures), encoding="utf-8")
            write_stub(stubs, "apt-get", f"""
if [ "$1" = update ]; then
  n=$(cat {state}); echo $((n + 1)) > {state}
  line=$(sed -n "$((n + 1))p" {errors})
  [ -n "$line" ] && {{ echo "$line" >&2; exit 100; }}
  exit 0
fi
echo "$*" >> {installs}
[ -n "{install_error}" ] && {{ echo "{install_error}" >&2; exit 100; }}
exit 0
""")
            write_stub(stubs, "sudo", 'shift; exec "$@"\n')
            write_stub(stubs, "id", 'echo 0\n')
            write_stub(stubs, "sleep", "exit 0\n")
            write_stub(stubs, "dpkg-query", "exit 1\n")  # nothing installed: never the host's own packages
            write_stub(stubs, "dpkg", "exit 0\n")  # never the host's own dpkg
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "APT_RETRY_PAUSE_S": "0"}
            result = subprocess.run(["bash", str(SCRIPT), "-y", "python3"], env=env, text=True,
                                    capture_output=True, check=False, stdin=subprocess.DEVNULL)
            return result.returncode, int(state.read_text()), installs.read_text()

    def run_rootless(self, installed: bool, *args: str) -> tuple[int, str, str]:
        """2026-12-09: the owned elastic runners have no passwordless sudo. Returns (exit, apt-get calls, stderr)."""
        with tempfile.TemporaryDirectory() as tmp:
            stubs = Path(tmp) / "bin"
            stubs.mkdir()
            calls = Path(tmp) / "calls"
            calls.write_text("", encoding="utf-8")
            write_stub(stubs, "apt-get", f'echo "$*" >> {calls}\n')
            write_stub(stubs, "sudo", 'echo "sudo: a password is required" >&2; exit 1\n')
            write_stub(stubs, "id", '[ "$1" = -u ] && echo 1000 || echo runner\n')
            write_stub(stubs, "sleep", "exit 0\n")
            write_stub(stubs, "dpkg", "exit 0\n")
            write_stub(stubs, "dpkg-query", 'printf "ii "\n' if installed else "exit 1\n")
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "APT_RETRY_PAUSE_S": "0"}
            result = subprocess.run(["bash", str(SCRIPT), *args], env=env, text=True, capture_output=True,
                                    check=False, stdin=subprocess.DEVNULL)
            return result.returncode, calls.read_text(), result.stderr

    def test_installed_packages_need_no_root(self) -> None:
        code, calls, err = self.run_rootless(True, "-y", "-qq", "--no-install-recommends", "python3", "zlib1g-dev")
        self.assertEqual((code, calls), (0, ""), err)
        self.assertNotIn("password", err)

    def test_a_missing_package_without_root_fails_once_naming_the_runner(self) -> None:
        code, calls, err = self.run_rootless(False, "-y", "python3")
        self.assertEqual((code, calls), (1, ""), err)
        self.assertIn("no passwordless sudo", err)
        self.assertEqual(err.count("password is required"), 0, err)

    def test_a_version_pin_is_never_taken_as_installed(self) -> None:
        code, _, err = self.run_rootless(True, "-y", "python3=3.12.3-0ubuntu1")
        self.assertEqual(code, 1, err)

    def test_clean_run_updates_and_installs_once(self) -> None:
        rc, updates, installs = self.run_script([])
        self.assertEqual((rc, updates), (0, 1))
        self.assertIn("-y python3", installs)

    def test_mirror_sync_is_retried_with_a_fresh_update(self) -> None:
        err = "E: Failed to fetch http://archive.ubuntu.com/x File has unexpected size (1 != 2). Mirror sync in progress?"
        rc, updates, _ = self.run_script([err, err])
        self.assertEqual((rc, updates), (0, 3))

    def test_a_mirror_that_never_settles_stays_red(self) -> None:
        err = "E: Failed to fetch http://archive.ubuntu.com/x Hash Sum mismatch"
        rc, updates, _ = self.run_script([err] * 10)
        self.assertEqual((rc, updates), (100, 4))

    def test_a_real_failure_is_not_retried(self) -> None:
        rc, updates, _ = self.run_script([], install_error="E: Unable to locate package nonesuch")
        self.assertEqual((rc, updates), (100, 1))


    # 2026-12-26: two steps of one job installed at the same moment. DPkg::Lock::Timeout does not cover the package
    # lists' lock, so the second one's update failed at once and its whole job went red.
    LISTS_LOCK = "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 4956 (apt-get)"

    def test_another_steps_lock_is_waited_for_beyond_the_tries(self) -> None:
        rc, updates, installs = self.run_script([self.LISTS_LOCK] * 7)
        self.assertEqual((rc, updates), (0, 8))
        self.assertIn("-y python3", installs)

    def test_a_lock_that_never_frees_stays_red(self) -> None:
        rc, updates, _ = self.run_script([self.LISTS_LOCK] * 100)
        self.assertEqual(rc, 100)
        self.assertLess(updates, 60)


class EnsureSwiftSaysWhyAnInstallFailed(unittest.TestCase):
    def test_apts_own_error_reaches_stderr(self) -> None:
        """Callers read the bin dir off stdout (`$(... | tail -n 1)`), so an error printed there is lost."""
        with tempfile.TemporaryDirectory() as tmp:
            scripts, stubs = Path(tmp) / "ci", Path(tmp) / "bin"
            scripts.mkdir()
            stubs.mkdir()
            (scripts / "ensure-swift.sh").write_text((ROOT / "scripts/ci/ensure-swift.sh").read_text(encoding="utf-8"), encoding="utf-8")
            write_stub(scripts, "apt-retry.sh", 'echo "E: the reason"; exit 100\n')
            write_stub(stubs, "uname", "echo x86_64\n")
            write_stub(stubs, "id", "echo 0\n")
            write_stub(stubs, "dpkg", "exit 1\n")
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin"}
            result = subprocess.run(["bash", str(scripts / "ensure-swift.sh")], env=env, text=True,
                                    capture_output=True, check=False, stdin=subprocess.DEVNULL)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("E: the reason", result.stderr)
        self.assertEqual(result.stdout, "")


class AptRetryUnreachableArchive(unittest.TestCase):
    """2026-11-30 13:02-14:02Z: archive.ubuntu.com stalled ~20 min per `apt-get update` from the runner pools."""

    def run_script(self, update_body: str, mirrors: str = "http://m1.example/ubuntu http://m2.example/ubuntu") -> tuple[int, str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            stubs, apt = Path(tmp) / "bin", Path(tmp) / "apt"
            stubs.mkdir()
            (apt / "sources.list.d").mkdir(parents=True)
            sources = apt / "sources.list.d" / "ubuntu.sources"
            sources.write_text("Types: deb\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: noble noble-updates\n"
                               "Types: deb\nURIs: http://security.ubuntu.com/ubuntu/\nSuites: noble-security\n", encoding="utf-8")
            (apt / "sources.list").write_text("deb http://ports.ubuntu.com/ubuntu-ports noble main\n", encoding="utf-8")
            write_stub(stubs, "apt-get", f"""
src=$(cat {sources})
if [ "$1" = update ]; then
  rm -f {tmp}/no-lists
{update_body}
  exit 0
fi
[ -e {tmp}/no-lists ] && {{ echo "E: Package 'python3' has no installation candidate" >&2; exit 100; }}
exit 0
""")
            write_stub(stubs, "id", "echo 0\n")
            write_stub(stubs, "sleep", "exit 0\n")
            write_stub(stubs, "dpkg-query", "exit 1\n")  # nothing installed: never the host's own packages
            write_stub(stubs, "dpkg", "exit 0\n")
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "APT_RETRY_PAUSE_S": "0", "APT_RETRY_UPDATE_S": "2",
                   "APT_RETRY_SOURCES_DIR": str(apt), "APT_RETRY_MIRRORS": mirrors}
            result = subprocess.run(["bash", str(SCRIPT), "-y", "python3"], env=env, text=True,
                                    capture_output=True, check=False, timeout=60)
            ports = (apt / "sources.list").read_text(encoding="utf-8")
            self.assertIn("http://ports.ubuntu.com/ubuntu-ports", ports, "a non-archive source is left alone")
            return result.returncode, sources.read_text(encoding="utf-8"), result.stderr

    REFUSED = """  case "$src" in *archive.ubuntu.com*|*m1.example*)
    echo "W: Failed to fetch http://archive.ubuntu.com/ubuntu/dists/noble/InRelease  Connection failed [IP: 91.189.91.82 80]" >&2
    echo "W: Some index files failed to download. They have been ignored, or old ones used instead." >&2
    : > "$(dirname "$0")/../no-lists";;
  esac"""

    def test_a_refused_archive_moves_to_the_next_mirror(self) -> None:
        rc, sources, err = self.run_script(self.REFUSED)
        self.assertEqual(rc, 0, err)
        self.assertIn("URIs: http://m2.example/ubuntu/", sources)
        self.assertNotIn("ubuntu.com", sources)
        self.assertNotIn("m1.example", sources)

    def test_a_stalled_update_is_cut_at_its_deadline(self) -> None:
        stall = """  case "$src" in *archive.ubuntu.com*) exec /bin/sleep 300;; esac"""
        rc, sources, err = self.run_script(stall)
        self.assertEqual(rc, 0, err)
        self.assertIn("URIs: http://m1.example/ubuntu/", sources)

    def test_no_mirror_answers_stays_red(self) -> None:
        rc, _, _ = self.run_script(self.REFUSED, mirrors="http://m1.example/ubuntu")
        self.assertEqual(rc, 100)


class AptRetryInterruptedDpkg(unittest.TestCase):
    """2026-12-05, "Swift to Rust FFI on Linux": a deadline cut dpkg mid-unpack (this script's install bound in one job,
    the workflow's pre-checkout `timeout 40 apt-get install git` in another), and the next apt-get refused with "E: dpkg
    was interrupted, you must manually run 'dpkg --configure -a'": exit 100 both times, every package downloaded."""

    UNPACK = ('  echo "Unpacking libssl3t64:amd64 (3.0.13-0ubuntu3.18) over (3.0.13-0ubuntu3.16) ..."\n'
              '  echo "Setting up python3.12 (3.12.3-1ubuntu0.18) ..."\n')

    def run_script(self, *, slow_installs: int = 0, interrupted: bool = False, configure_failures: int = 0,
                   stall_download: bool = False) -> tuple[int, int, int, str, str]:
        """Returns (exit, apt-get installs, dpkg --configure -a runs, the archive source after, stderr)."""
        with tempfile.TemporaryDirectory() as tmp_name:
            tmp = Path(tmp_name)
            stubs, apt = tmp / "bin", tmp / "apt"
            stubs.mkdir()
            (apt / "sources.list.d").mkdir(parents=True)
            sources = apt / "sources.list.d" / "ubuntu.sources"
            sources.write_text("Types: deb\nURIs: http://archive.ubuntu.com/ubuntu/\nSuites: noble noble-updates\n",
                               encoding="utf-8")
            pending, installs, configures = tmp / "dpkg-pending", tmp / "installs", tmp / "configures"
            installs.write_text("", encoding="utf-8")
            configures.write_text("", encoding="utf-8")
            if interrupted:
                pending.touch()
            # apt-get refuses while dpkg's run is pending, as apt does. The first SLOW installs unpack, leave the run
            # pending and stall until the deadline cuts them; STALL_DOWNLOAD stalls before dpkg, on the archive only.
            write_stub(stubs, "apt-get", f"""
[ "$1" = update ] && exit 0
echo install >> {installs}
[ -e {pending} ] && {{ echo "E: dpkg was interrupted, you must manually run 'dpkg --configure -a' to correct the problem." >&2; exit 100; }}
[ {int(stall_download)} = 1 ] && grep -q archive.ubuntu.com {sources} && exec /bin/sleep 300
if (( $(wc -l < {installs}) <= {slow_installs} )); then
{self.UNPACK}  : > {pending}
  exec /bin/sleep 300
fi
exit 0
""")
            # dpkg --configure -a finishes the pending run, except the first FAILURES times (cut by its own deadline).
            write_stub(stubs, "dpkg-query", "exit 1\n")  # nothing installed: never the host's own packages
            write_stub(stubs, "dpkg", f"""
echo "$*" >> {configures}
(( $(wc -l < {configures}) <= {configure_failures} )) && exit 124
rm -f {pending}
exit 0
""")
            write_stub(stubs, "id", "echo 0\n")
            write_stub(stubs, "sleep", "exit 0\n")
            env = {**os.environ, "PATH": f"{stubs}:/usr/bin:/bin", "APT_RETRY_PAUSE_S": "0", "APT_RETRY_UPDATE_S": "5",
                   "APT_RETRY_INSTALL_S": "2", "APT_RETRY_SOURCES_DIR": str(apt),
                   "APT_RETRY_MIRRORS": "http://m1.example/ubuntu"}
            result = subprocess.run(["bash", str(SCRIPT), "-y", "python3"], env=env, text=True,
                                    capture_output=True, check=False, timeout=90)
            runs = configures.read_text(encoding="utf-8").splitlines()
            self.assertEqual(set(runs) - {"--configure -a"}, set(), "dpkg is only ever asked to finish a run")
            return (result.returncode, len(installs.read_text(encoding="utf-8").splitlines()), len(runs),
                    sources.read_text(encoding="utf-8"), result.stderr)

    def test_a_deadline_that_cut_dpkg_installs_again_from_the_same_archive(self) -> None:
        rc, installs, configures, sources, err = self.run_script(slow_installs=1)
        self.assertEqual((rc, installs, configures), (0, 2, 2), err)
        self.assertIn("cut dpkg mid-install", err)
        self.assertNotIn("did not answer", err, "the packages downloaded: the archive answered")
        self.assertIn("URIs: http://archive.ubuntu.com/ubuntu/", sources)

    def test_dpkg_an_earlier_step_left_interrupted_is_finished_before_the_first_try(self) -> None:
        rc, installs, configures, _, err = self.run_script(interrupted=True)
        self.assertEqual((rc, installs, configures), (0, 1, 1), err)

    def test_dpkg_was_interrupted_is_retried_once_dpkg_is_finished(self) -> None:
        rc, installs, configures, _, err = self.run_script(interrupted=True, configure_failures=1)
        self.assertEqual((rc, installs, configures), (0, 2, 2), err)
        self.assertIn("dpkg was left mid-run", err)

    def test_dpkg_that_never_finishes_stays_red(self) -> None:
        rc, installs, _, _, _ = self.run_script(interrupted=True, configure_failures=99)
        self.assertEqual((rc, installs), (100, 4))

    def test_a_download_cut_before_dpkg_still_moves_to_the_next_mirror(self) -> None:
        rc, installs, _, sources, err = self.run_script(stall_download=True)
        self.assertEqual((rc, installs), (0, 2), err)
        self.assertIn("URIs: http://m1.example/ubuntu/", sources)


class PreCheckoutGitInstall(unittest.TestCase):
    """ios-link-ffi-linux.yml installs git before its checkout, so not through apt-retry.sh: its own loop finishes a
    dpkg run its 40 s bound cut before the retry, and every bound in the loop fits the step's timeout-minutes.
    Since #77235 the job runs on plain cmux-linux, not as root in a container, so each call goes through `sudo -n`."""

    def test_the_retry_finishes_dpkg_and_both_tries_fit_the_step(self) -> None:
        text = (ROOT / ".github" / "workflows" / "ios-link-ffi-linux.yml").read_text(encoding="utf-8")
        steps = [step for step in re.split(r"\n      - name: ", text) if step.startswith("Install git")]
        self.assertEqual(len(steps), 2, "the linkage and pair-skew jobs each install git before the checkout")
        for step in steps:
            loop = next(line for line in step.splitlines() if "for try in" in line)
            tries = len(re.search(r"for try in ([\d ]+);", loop).group(1).split())
            configure = re.search(r"timeout (\d+) (?:sudo -n )?dpkg --configure -a", loop)
            self.assertIsNotNone(configure, f"a retry must finish a dpkg run the bound cut, bounded: {loop}")
            per_try = sum(int(n) for n in re.findall(r"timeout (\d+) (?:sudo -n )?apt-get", loop))
            between = int(configure.group(1)) + sum(int(n) for n in re.findall(r"\bsleep (\d+)", loop))
            budget = int(re.search(r"timeout-minutes: (\d+)", step).group(1)) * 60
            worst = tries * per_try + (tries - 1) * between
            self.assertLessEqual(worst, budget, f"{tries} tries of {per_try} s plus {between} s between them "
                                                f"exceed the step's {budget} s")


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_CI_WORKFLOW_APT_MIRROR_SYNC_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('AptRetryUnreachableArchive', 'AptRetryInterruptedDpkg', 'AptRetryScript')))
    unittest.main()
