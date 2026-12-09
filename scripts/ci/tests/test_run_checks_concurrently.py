#!/usr/bin/env python3
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "run-checks-concurrently.sh"


class RunChecksConcurrentlyTests(unittest.TestCase):
    def test_command_files_are_read_without_spawning_cat(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            marker = tmp_path / "cat-command-files"
            wrapper = fake_bin / "cat"
            wrapper.write_text(
                """#!/bin/sh
for arg in "$@"; do
  case "$arg" in
    *.cmd) printf '%s\\n' "$arg" >> "$CAT_MARKER"; exit 99 ;;
  esac
done
exec "$REAL_CAT" "$@"
""",
                encoding="utf-8",
            )
            wrapper.chmod(0o755)
            env = os.environ.copy()
            env["CAT_MARKER"] = str(marker)
            env["REAL_CAT"] = shutil.which("cat") or "/bin/cat"
            env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"

            result = subprocess.run(
                ["bash", str(SCRIPT), "--jobs", "1"],
                input="printf ok\n",
                text=True,
                capture_output=True,
                env=env,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("printf ok", result.stdout)
            self.assertFalse(marker.exists(), marker.read_text(encoding="utf-8") if marker.exists() else "")

    def test_pool_does_not_depend_on_xargs_for_worker_dispatch(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            fake_bin = tmp_path / "bin"
            fake_bin.mkdir()
            wrapper = fake_bin / "xargs"
            wrapper.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8")
            wrapper.chmod(0o755)
            env = os.environ.copy()
            env["PATH"] = f"{fake_bin}{os.pathsep}{env['PATH']}"

            result = subprocess.run(
                ["bash", str(SCRIPT), "--jobs", "1"],
                input="printf ok\n",
                text=True,
                capture_output=True,
                env=env,
                check=False,
            )

            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("printf ok", result.stdout)


if __name__ == "__main__":
    unittest.main()
