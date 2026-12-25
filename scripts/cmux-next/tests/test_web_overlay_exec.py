"""web-overlay.sh keeps its exec bit, and the engines run it through bash so a lost bit cannot stop a look.

On 2026-12-16 a change to web-overlay.sh also flipped its mode to 100644; every `hot-verify --look` that put the
head's web into its copy then died on `PermissionError: [Errno 13]` before taking a frame."""
import re
import subprocess
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent.parent
SCRIPT = "scripts/cmux-next/web-overlay.sh"
# A call that runs the script itself, not `bash SCRIPT`: the file's mode decides whether it starts.
DIRECT_PY = re.compile(r'\[\s*str\((?:HERE|ROOT) / "(?:scripts/cmux-next/)?web-overlay\.sh"\)')
DIRECT_SH = re.compile(r'^\s*(?:if !\s*|exec\s+)?"\$[A-Za-z_]+/scripts/cmux-next/web-overlay\.sh"', re.M)


class WebOverlayExecTest(unittest.TestCase):
    def test_the_engines_run_it_through_bash(self):
        for name in ("hot-verify.py", "hot-apply.py"):
            text = (HERE / name).read_text()
            self.assertIn('"bash", str(', text, name)
            self.assertIsNone(DIRECT_PY.search(text), f"{name} runs web-overlay.sh by its exec bit")
        self.assertIsNone(DIRECT_SH.search((HERE / "dev-live-web.sh").read_text()),
                          "dev-live-web.sh runs web-overlay.sh by its exec bit")

    def test_the_script_is_executable_in_git(self):
        root = HERE.parent.parent
        try:
            staged = subprocess.run(["git", "-C", str(root), "ls-files", "-s", "--", SCRIPT],
                                    capture_output=True, text=True, timeout=30)
        except (OSError, subprocess.SubprocessError) as err:
            self.skipTest(f"no git here: {err}")
        if staged.returncode != 0 or not staged.stdout.strip():
            self.skipTest("not a git checkout of this repo")
        self.assertEqual(staged.stdout.split()[0], "100755", f"{SCRIPT} lost its exec bit: {staged.stdout.strip()}")


if __name__ == "__main__":
    unittest.main()
