#!/usr/bin/env python3
"""scripts/ci/guards-local.sh never reuses a half-built guard venv.

Main's "CI fast guards" failed with "run_ci_guards.py needs PyYAML; run it
through scripts/ci/guards-local.sh" (2026-12-02): a job killed mid `pip install`
left bin/python3 without PyYAML in the runner's shared cache, and the script took
any venv with bin/python3 as ready. These run the script against stub
interpreters (no network, no pip) and check a venv is used only once its
packages import.
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "guards-local.sh"

# The venv interpreter stub: `-c ...` (the import probe) passes only when the
# venv holds the marker pip writes; anything else (run_ci_guards.py) reports
# which venv ran it.
VENV_PYTHON = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    here="$(cd "$(dirname "$0")/.." && pwd)"
    if [[ "$1" == -c ]]; then [[ -f "$here/installed" ]]; exit; fi
    if [[ "$1" == -m && "$2" == pip ]]; then touch "$here/installed"; exit 0; fi
    echo "RAN-IN $here"
    """
)

# The system python3 stub: `-m venv DIR` makes a venv with the stub above.
SYSTEM_PYTHON = textwrap.dedent(
    """\
    #!/usr/bin/env bash
    if [[ "$1" == -m && "$2" == venv ]]; then
      mkdir -p "$3/bin"
      cp "$STUB_VENV_PYTHON" "$3/bin/python3"
      chmod +x "$3/bin/python3"
      exit 0
    fi
    echo "unexpected system python3 $*" >&2
    exit 1
    """
)


class GuardsLocalVenvTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="guards-venv-"))
        stubs = self.tmp / "stubs"
        stubs.mkdir()
        (stubs / "venv-python3").write_text(VENV_PYTHON)
        (stubs / "venv-python3").chmod(0o755)
        sysbin = self.tmp / "sysbin"
        sysbin.mkdir()
        (sysbin / "python3").write_text(SYSTEM_PYTHON)
        (sysbin / "python3").chmod(0o755)
        self.venv = self.tmp / "cache" / "venv"
        self.env = {
            **os.environ,
            "PATH": f"{sysbin}{os.pathsep}{os.environ['PATH']}",
            "STUB_VENV_PYTHON": str(stubs / "venv-python3"),
            "CMUX_GUARDS_VENV": str(self.venv),
        }

    def tearDown(self) -> None:
        subprocess.run(["rm", "-rf", str(self.tmp)], check=False)

    def run_script(self) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(SCRIPT), "--list"], env=self.env, text=True, capture_output=True, timeout=60
        )

    def test_a_half_built_venv_is_rebuilt_not_reused(self) -> None:
        # bin/python3 present, packages never installed: what a killed job leaves.
        (self.venv / "bin").mkdir(parents=True)
        (self.venv / "bin" / "python3").write_text(VENV_PYTHON)
        (self.venv / "bin" / "python3").chmod(0o755)
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"RAN-IN {self.venv}", result.stdout)
        print("TREE", [(str(x), x.is_file()) for x in self.venv.parent.rglob("*")])
        self.assertTrue((self.venv / "installed").is_file(), "the replaced venv holds the packages")
        leftovers = [p.name for p in self.venv.parent.iterdir() if p.name != "venv"]
        self.assertEqual(leftovers, [], "no build or stale directory is left behind")

    def test_a_missing_venv_is_built_whole(self) -> None:
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"RAN-IN {self.venv}", result.stdout)
        self.assertTrue((self.venv / "installed").is_file())

    def test_a_ready_venv_is_reused_without_a_rebuild(self) -> None:
        (self.venv / "bin").mkdir(parents=True)
        (self.venv / "bin" / "python3").write_text(VENV_PYTHON)
        (self.venv / "bin" / "python3").chmod(0o755)
        (self.venv / "installed").write_text("")
        (self.venv / "keep").write_text("same venv")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"RAN-IN {self.venv}", result.stdout)
        self.assertTrue((self.venv / "keep").is_file(), "a ready venv is not rebuilt")


if __name__ == "__main__":
    unittest.main()
