#!/usr/bin/env python3
"""Guard tests for cmux/scripts/ci/nightly-steps/refresh-* compilation-cache scripts."""
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
REFRESH_CAS = ROOT / "scripts/ci/nightly-steps/refresh-universal-compilation-cache.sh"
REFRESH_ACPMUX = ROOT / "scripts/ci/nightly-steps/refresh-build-in-tree-acpmux.sh"


class RefreshCompilationCacheTest(unittest.TestCase):
    def test_refresh_universal_compilation_cache_unifies_flags_with_nightly_and_release(self):
        script = REFRESH_CAS.read_text(encoding="utf-8")
        self.assertIn('CMUX_FLEET_CAS_REPO_ROOT="$PWD"', script)
        self.assertIn('CMUX_FLEET_CAS_DERIVED_DATA="$derived_data"', script)
        self.assertIn("scripts/cmux-next/lib/swift-size-opt.sh", script)
        self.assertIn("swift_size_opt_xcodebuild_args", script)
        self.assertIn("scripts/cmux-next/lib/nightly-swift-defines.sh", script)
        self.assertIn("CMUX_NIGHTLY_NEXT_SWIFT_DEFINES", script)
        self.assertIn("cmux_next_cas_limit_bytes", script)
        self.assertIn("ONLY_ACTIVE_ARCH=YES", script)

    def test_refresh_build_in_tree_acpmux_skips_when_bundle_aliases_cmux(self):
        with tempfile.TemporaryDirectory() as td:
            work = Path(td)
            (work / "scripts/cmux-next").mkdir(parents=True)
            (work / "scripts/cmux-next/bundle-acpmux.sh").write_text(
                "#!/usr/bin/env bash\ncat <<EOF\ncommit=abc\nsource=alias\nmode=alias-to-cmux\nEOF\n", encoding="utf-8"
            )
            # Fail loudly if build-acpmux.sh were ever invoked on an alias bundle.
            build_stub = work / "scripts/cmux-next/build-acpmux.sh"
            build_stub.write_text("#!/usr/bin/env bash\nexit 99\n", encoding="utf-8")
            build_stub.chmod(0o755)
            github_env = work / "github_env"
            res = subprocess.run(
                ["bash", str(REFRESH_ACPMUX)],
                cwd=work,
                env={"PATH": "/usr/bin:/bin", "GITHUB_ENV": str(github_env), "RUNNER_TEMP": str(work)},
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("bundled cmux-tui alias", res.stdout)
            self.assertEqual(github_env.read_text(encoding="utf-8").strip(), "CMUX_NEXT_ACPMUX_BIN=")


if __name__ == "__main__":
    unittest.main()
