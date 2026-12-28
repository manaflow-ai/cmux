"""scripts/ci/ensure-setup-node.sh: node VERSION ends up on GITHUB_PATH even when setup-node left it off."""

from __future__ import annotations

import hashlib
import os
import platform
import shutil
import signal
import subprocess
import tarfile
import tempfile
import time
import unittest
from pathlib import Path
import multiprocessing
import sys
import threading

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/ensure-setup-node.sh"
VERSION = "24.22.1"
OS = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system(), "")
ARCH = {"arm64": "arm64", "aarch64": "arm64", "x86_64": "x64"}.get(platform.machine(), "")


def fake_node(path: Path, version: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!/bin/sh\necho v{version}\n")
    path.chmod(0o755)


@unittest.skipUnless(OS and ARCH, "needs macOS or Linux on arm64 or x64")
class EnsureSetupNode(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.tmp)])
        self.cache = self.tmp / "toolcache"
        self.github_path = self.tmp / "github_path"
        self.github_path.write_text("")
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.dist = self.tmp / "dist" / f"v{VERSION}"
        self.dist.mkdir(parents=True)
        self.tool = self.cache / "node" / VERSION / ARCH

    def publish(self, *, corrupt: bool = False, reports: str = VERSION) -> None:
        name = f"node-v{VERSION}-{OS}-{ARCH}"
        staged = self.tmp / "staged"
        fake_node(staged / name / "bin" / "node", reports)
        tarball = self.dist / f"{name}.tar.gz"
        with tarfile.open(tarball, "w:gz") as archive:
            archive.add(staged / name, arcname=name)
        digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
        if corrupt:
            digest = "0" * 64
        (self.dist / "SHASUMS256.txt").write_text(f"{'f' * 64}  other.tar.gz\n{digest}  {name}.tar.gz\n")

    def run_script(self, path: str = "") -> subprocess.CompletedProcess[str]:
        env = {"PATH": path or f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.tmp),
               "RUNNER_TOOL_CACHE": str(self.cache), "GITHUB_PATH": str(self.github_path),
               "ENSURE_NODE_DIST": (self.tmp / "dist").as_uri()}
        return subprocess.run([shutil.which("bash") or "bash", str(SCRIPT), VERSION], env=env, text=True,
                              capture_output=True, timeout=60)

    def leftovers(self) -> list[str]:
        return sorted(p.name for p in self.tool.parent.iterdir() if p.name not in (ARCH, f"{ARCH}.complete"))

    def test_node_already_on_path_is_left_alone(self) -> None:
        fake_node(self.bin / "node", VERSION)
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.github_path.read_text(), "")
        self.assertFalse(self.cache.exists())

    def test_a_complete_tool_cache_entry_goes_on_path_without_a_download(self) -> None:
        fake_node(self.bin / "node", "20.20.2")  # another node on PATH does not count
        fake_node(self.tool / "bin" / "node", VERSION)
        Path(f"{self.tool}.complete").touch()
        result = self.run_script()  # nothing published: a download would fail
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")
        self.assertNotIn("installing it from nodejs.org", result.stdout)

    def test_a_missing_entry_is_downloaded_checked_and_cached(self) -> None:
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("installing it from nodejs.org", result.stdout)
        self.assertTrue(Path(f"{self.tool}.complete").exists())
        self.assertEqual(subprocess.run([str(self.tool / "bin" / "node")], text=True,
                                        capture_output=True).stdout.strip(), f"v{VERSION}")
        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")

    def test_an_entry_another_job_installs_meanwhile_is_kept(self) -> None:
        # Jobs on one host share the tool cache: this tar finishes as another job's install lands.
        theirs = self.tool / "theirs"
        (self.bin / "tar").write_text(
            f'#!/bin/sh\n{shutil.which("tar")} "$@" || exit\n'
            f'mkdir -p "{self.tool}/bin" && printf \'#!/bin/sh\\necho v{VERSION}\\n\' > "{self.tool}/bin/node"\n'
            f'chmod +x "{self.tool}/bin/node" && touch "{theirs}" "{self.tool}.complete"\n')
        (self.bin / "tar").chmod(0o755)
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("another job installed", result.stdout)
        self.assertTrue(theirs.exists())
        self.assertEqual(sorted(p.name for p in self.tool.iterdir()), ["bin", "theirs"])
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")

    def test_the_checksum_is_checked_with_only_sha256sum_or_only_shasum(self) -> None:
        tools = ["uname", "curl", "awk", "tar", "gzip", "mktemp", "rm", "rmdir", "mkdir", "mv", "touch", "dirname",
                 "find"]
        for hasher in ("sha256sum", "shasum"):
            with self.subTest(hasher=hasher):
                if not shutil.which(hasher):
                    continue  # skipTest here would skip the other hasher's case too
                only = self.tmp / f"only-{hasher}"
                only.mkdir()
                for tool in tools + [hasher]:
                    (only / tool).symlink_to(shutil.which(tool) or self.fail(f"no {tool}"))
                for corrupt in (True, False):
                    subprocess.run(["rm", "-rf", str(self.cache)], check=True)
                    self.github_path.write_text("")
                    self.publish(corrupt=corrupt)
                    result = self.run_script(str(only))
                    if corrupt:
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("does not match SHASUMS256.txt", result.stdout)
                        self.assertFalse(Path(f"{self.tool}.complete").exists())
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")

    def test_a_working_entry_that_lands_before_the_lock_is_kept(self) -> None:
        # Another job renames its entry in (no marker yet) after this one found none: it is never moved aside.
        theirs = self.tool / "theirs"
        (self.bin / "tar").write_text(
            f'#!/bin/sh\n{shutil.which("tar")} "$@" || exit\n'
            f'mkdir -p "{self.tool}/bin" && printf \'#!/bin/sh\\necho v{VERSION}\\n\' > "{self.tool}/bin/node"\n'
            f'chmod +x "{self.tool}/bin/node" && touch "{theirs}"\n')
        (self.bin / "tar").chmod(0o755)
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("another job installed", result.stdout)
        self.assertTrue(theirs.exists())
        self.assertTrue(Path(f"{self.tool}.complete").exists())
        self.assertEqual(self.leftovers(), [])

    def test_a_killed_jobs_lock_is_taken_over(self) -> None:
        lock = Path(f"{self.tool}.lock")
        lock.mkdir(parents=True)
        os.utime(lock, (0, 0))  # left by a SIGKILLed job long ago
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(Path(f"{self.tool}.complete").exists())
        self.assertEqual(self.leftovers(), [])

    def test_stale_stage_dirs_of_this_script_are_swept(self) -> None:
        self.tool.parent.mkdir(parents=True)
        old, fresh, other = (self.tool.parent / n for n in (f"{ARCH}.Ab12Cd", f"{ARCH}.Ef34Gh", f"{ARCH}-keep.Ab12Cd"))
        for d in (old, fresh, other):
            (d / "node").mkdir(parents=True)
        for d in (old, other):
            os.utime(d, (0, 0))
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(old.exists())
        self.assertTrue(fresh.exists())  # may belong to a job still unpacking
        self.assertTrue(other.exists())  # not this script's template

    def test_sigterm_during_the_unpack_leaves_no_stage(self) -> None:
        started = self.tmp / "tar-started"
        (self.bin / "tar").write_text(f'#!/bin/sh\ntouch "{started}"\nexec sleep 30\n')
        (self.bin / "tar").chmod(0o755)
        self.publish()
        env = {"PATH": f"{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(self.tmp),
               "RUNNER_TOOL_CACHE": str(self.cache), "GITHUB_PATH": str(self.github_path),
               "ENSURE_NODE_DIST": (self.tmp / "dist").as_uri(), "TMPDIR": str(self.tmp / "t")}
        (self.tmp / "t").mkdir()
        proc = subprocess.Popen([shutil.which("bash") or "bash", str(SCRIPT), VERSION], env=env,
                                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
        for _ in range(300):
            if started.exists():
                break
            time.sleep(0.1)
        self.assertTrue(started.exists())
        os.killpg(proc.pid, signal.SIGTERM)  # the runner signals the job's process group
        self.assertEqual(proc.wait(timeout=30), 143)
        self.assertEqual(self.leftovers(), [])
        self.assertEqual(list((self.tmp / "t").iterdir()), [])

    def test_a_partial_entry_without_its_marker_is_replaced(self) -> None:
        (self.tool / "bin").mkdir(parents=True)
        (self.tool / "stale").write_text("left by a killed setup-node")
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.tool / "stale").exists())
        self.assertTrue((self.tool / "bin" / "node").exists())
        self.assertEqual(self.leftovers(), [])

    def test_a_complete_entry_that_cannot_run_is_replaced(self) -> None:
        self.tool.joinpath("bin").mkdir(parents=True)
        broken = self.tool / "bin" / "node"
        broken.write_text("#!/bin/sh\necho 'dyld: Library not loaded' >&2\nexit 7\n")
        broken.chmod(0o755)
        Path(f"{self.tool}.complete").touch()
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("installing it from nodejs.org", result.stdout)
        self.assertEqual(subprocess.run([str(broken)], text=True, capture_output=True).stdout.strip(), f"v{VERSION}")
        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")

    def test_a_node_that_prints_the_version_but_fails_does_not_count(self) -> None:
        failing = "#!/bin/sh\necho v{v}\nexit 7\n".format(v=VERSION)
        (self.bin / "node").write_text(failing)
        (self.bin / "node").chmod(0o755)
        self.tool.joinpath("bin").mkdir(parents=True)
        (self.tool / "bin" / "node").write_text(failing)
        (self.tool / "bin" / "node").chmod(0o755)
        Path(f"{self.tool}.complete").touch()
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("installing it from nodejs.org", result.stdout)
        self.assertEqual(subprocess.run([str(self.tool / "bin" / "node")]).returncode, 0)
        self.assertEqual(self.github_path.read_text(), f"{self.tool}/bin\n")

    def test_a_download_that_fails_to_run_caches_nothing(self) -> None:
        name = f"node-v{VERSION}-{OS}-{ARCH}"
        staged = self.tmp / "staged" / name / "bin"
        staged.mkdir(parents=True)
        (staged / "node").write_text(f"#!/bin/sh\necho v{VERSION}\nexit 7\n")
        (staged / "node").chmod(0o755)
        tarball = self.dist / f"{name}.tar.gz"
        with tarfile.open(tarball, "w:gz") as archive:
            archive.add(staged.parent, arcname=name)
        digest = hashlib.sha256(tarball.read_bytes()).hexdigest()
        (self.dist / "SHASUMS256.txt").write_text(f"{digest}  {name}.tar.gz\n")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(Path(f"{self.tool}.complete").exists())
        self.assertEqual(self.github_path.read_text(), "")

    def test_a_complete_entry_of_another_version_is_replaced(self) -> None:
        fake_node(self.tool / "bin" / "node", "24.11.1")
        Path(f"{self.tool}.complete").touch()
        self.publish()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(subprocess.run([str(self.tool / "bin" / "node")], text=True,
                                        capture_output=True).stdout.strip(), f"v{VERSION}")

    def test_a_download_that_does_not_run_as_the_version_fails_and_caches_nothing(self) -> None:
        self.publish(reports="20.20.2")
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not v24.22.1", result.stdout)
        self.assertFalse(Path(f"{self.tool}.complete").exists())
        self.assertEqual(self.github_path.read_text(), "")

    def test_a_checksum_mismatch_fails_and_caches_nothing(self) -> None:
        self.publish(corrupt=True)
        result = self.run_script()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match SHASUMS256.txt", result.stdout)
        self.assertFalse(Path(f"{self.tool}.complete").exists())
        self.assertEqual(self.github_path.read_text(), "")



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


def _run_parallel_main():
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
    work.sort()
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
        and os.environ.get('TEST_ENSURE_SETUP_NODE_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
