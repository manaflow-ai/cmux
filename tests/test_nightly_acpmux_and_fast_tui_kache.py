#!/usr/bin/env python3
"""Unit tests for app-build-in-tree-acpmux alias skip and app-build-fast-cmux-tui kache guard."""
from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class NightlyAcpmuxAndFastTuiKacheTests(unittest.TestCase):
    def test_app_build_in_tree_acpmux_skips_when_aliased_to_cmux(self) -> None:
        script_src = ROOT / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh"
        for argv in (["start"], ["join"], ["build"]):
            with self.subTest(argv=argv), tempfile.TemporaryDirectory() as td:
                repo = Path(td)
                dst = repo / "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh"
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(script_src, dst)
                bundle = repo / "scripts/cmux-next/bundle-acpmux.sh"
                bundle.parent.mkdir(parents=True, exist_ok=True)
                bundle.write_text("#!/usr/bin/env bash\nmode=alias-to-cmux\n", encoding="utf-8")
                build_acpmux = repo / "scripts/cmux-next/build-acpmux.sh"
                build_acpmux.write_text("#!/usr/bin/env bash\nexit 99\n", encoding="utf-8")
                build_acpmux.chmod(0o755)
                gh_env = repo / "github.env"
                gh_env.write_text("", encoding="utf-8")
                (repo / "tmp").mkdir()
                res = subprocess.run(
                    ["bash", "scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh", *argv],
                    cwd=str(repo),
                    env={
                        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
                        "RUNNER_TEMP": str(repo / "tmp"),
                        "GITHUB_ENV": str(gh_env),
                    },
                    capture_output=True,
                    text=True,
                )
                self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
                if argv != ["start"]:
                    self.assertIn("CMUX_NEXT_ACPMUX_BIN=", gh_env.read_text(encoding="utf-8"))

    def test_app_build_fast_cmux_tui_enforces_kache_and_disables_release_incremental(self) -> None:
        src = (ROOT / "scripts/ci/nightly-steps/app-build-fast-cmux-tui.sh").read_text(encoding="utf-8")
        self.assertIn("CARGO_PROFILE_RELEASE_INCREMENTAL=false", src)
        self.assertIn("CARGO_PROFILE_DEV_INCREMENTAL=false", src)
        self.assertIn("CMUX_NEXT_KACHE", src)
        self.assertIn("cmux_next_rust_cache_env", src)


if __name__ == "__main__":
    unittest.main()
