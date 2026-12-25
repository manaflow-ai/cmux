"""The drop-partial-dir action stops a writer orphaned by a step timeout and never fails the job.

cmux run 49419413786, job 152115724579 (2026-12-14): a Bun cache restore timed out, its tar kept writing, and the
cleanup's `rm -rf ~/.bun/install/cache` failed with "Directory not empty", failing the job before any test ran.
"""

import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
ACTION = ROOT / ".github/actions/drop-partial-dir"


def run_action(path: str, home: pathlib.Path, env_name: str = "") -> tuple[subprocess.CompletedProcess, str]:
    step = yaml.safe_load((ACTION / "action.yml").read_text())["runs"]["steps"][0]
    github_env = home / "github_env"
    github_env.write_text("")
    env = dict(os.environ, HOME=str(home), GITHUB_ACTION_PATH=str(ACTION), GITHUB_ENV=str(github_env),
               RUNNER_TEMP=str(home), DROP_PATH=path, DROP_ENV_NAME=env_name)
    result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True, timeout=60)
    return result, github_env.read_text()


@unittest.skipUnless(sys.platform.startswith("linux"), "stop_writers.py reads /proc")
class DropPartialDirTest(unittest.TestCase):
    def test_an_orphaned_writer_is_stopped_and_the_directory_dropped(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp)
            cache = home / ".bun/install/cache"
            cache.mkdir(parents=True)
            # A writer like tar -P: keeps creating files in the directory, with one open, until it is stopped.
            writer = subprocess.Popen([sys.executable, "-c", (
                "import os, sys, itertools\n"
                "d = os.environ['WRITE_IN']\n"
                "for i in itertools.count():\n"
                "    sub = os.path.join(d, f'pkg{i % 50}')\n"
                "    os.makedirs(sub, exist_ok=True)\n"
                "    with open(os.path.join(sub, f'f{i}'), 'w') as f:\n"
                "        f.write('x' * 4096)\n"
            # The directory comes through the environment, so only its open files can give the writer away.
            )], env=dict(os.environ, WRITE_IN=str(cache)))
            try:
                result, github_env = run_action("~/.bun/install/cache", home, "BUN_INSTALL_CACHE_DIR")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIsNotNone(writer.wait(timeout=10), "the writer still runs")
                self.assertIn(f"killed pid {writer.pid}", result.stdout)
                self.assertFalse(cache.exists(), result.stdout)
                self.assertEqual(list(home.glob(".bun/install/cache.dropped.*")), [])
                self.assertEqual(github_env, "")
            finally:
                if writer.poll() is None:
                    writer.kill()
                    writer.wait()

    def test_a_missing_directory_is_not_an_error(self):
        with tempfile.TemporaryDirectory() as tmp:
            result, github_env = run_action("~/.bun/install/cache", pathlib.Path(tmp), "BUN_INSTALL_CACHE_DIR")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("nothing was writing", result.stdout)
            self.assertEqual(github_env, "")

    def test_a_directory_that_cannot_be_cleared_points_the_job_at_an_empty_one(self):
        if os.geteuid() == 0:
            self.skipTest("root ignores the permission this test relies on")
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp)
            locked = home / "locked"
            cache = locked / "cache"
            (cache / "pkg").mkdir(parents=True)
            (cache / "pkg/file").write_text("x")
            os.chmod(cache / "pkg", 0o500)
            os.chmod(locked, 0o500)
            try:
                result, github_env = run_action(str(cache), home, "BUN_INSTALL_CACHE_DIR")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertTrue(github_env.startswith("BUN_INSTALL_CACHE_DIR="), result.stdout)
                fresh = pathlib.Path(github_env.strip().split("=", 1)[1])
                self.assertTrue(fresh.is_dir())
                self.assertEqual(list(fresh.iterdir()), [])
            finally:
                os.chmod(locked, 0o700)
                os.chmod(cache / "pkg", 0o700)

    def test_it_refuses_home_and_root(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = pathlib.Path(tmp)
            (home / "keep").write_text("x")
            for path in ("~", "/", "~/"):
                result, _ = run_action(path, home)
                self.assertEqual(result.returncode, 0)
                self.assertIn("refusing", result.stdout)
            self.assertTrue((home / "keep").exists())


if __name__ == "__main__":
    unittest.main()
