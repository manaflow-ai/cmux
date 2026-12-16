import os
import subprocess
import tempfile
import unittest
from pathlib import Path


HELPER = (
    Path(__file__).resolve().parent
    / "scripts/ci/cmux-next-steps/build-in-tree-acpmux-for-the-app-bundle.sh"
)


class AppAcpmuxAliasTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.runner_temp = self.root / "runner"
        self.output = self.root / "github-env"
        self.env = {
            "PATH": os.environ["PATH"],
            "GITHUB_ENV": str(self.output),
            "RUNNER_TEMP": str(self.runner_temp),
        }

    def write_script(self, name, content):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/usr/bin/env bash\n" + content)
        path.chmod(0o755)

    def run_helper(self):
        result = subprocess.run(
            ["bash", str(HELPER), "--report-same-tree"],
            cwd=self.root,
            env=self.env,
            capture_output=True,
            text=True, stdin=subprocess.DEVNULL
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return self.output.read_text()

    def test_alias_skips_the_standalone_companion_lookup_and_build(self):
        self.write_script(
            "scripts/cmux-next/bundle-acpmux.sh",
            "cat <<'EOF'\nmode=alias-to-cmux\nEOF\n",
        )
        # No pin, cache, or Cargo helpers exist. Reaching any of them fails.
        self.assertEqual(self.run_helper(), "CMUX_NEXT_ACPMUX_BIN=\n")

    def test_legacy_bundle_still_builds_the_companion_on_cache_miss(self):
        self.write_script("scripts/cmux-next/bundle-acpmux.sh", ":\n")
        self.write_script("scripts/cmux-next/pin-cmux-tui.sh", "echo ./missing-acpmux\n")
        self.write_script("scripts/ci/acpmux-tree-cache.sh", "exit 1\n")
        self.write_script(
            "scripts/cmux-next/build-acpmux.sh",
            'test "$1" = --output || exit 1\n'
            'mkdir -p "$(dirname "$2")"\n'
            'echo built > "$2"\n',
        )
        built = self.runner_temp / "cmux-next-acpmux/acpmux"
        self.assertEqual(self.run_helper(), f"CMUX_NEXT_ACPMUX_BIN={built}\n")
        self.assertEqual(built.read_text(), "built\n")


if __name__ == "__main__":
    unittest.main()
