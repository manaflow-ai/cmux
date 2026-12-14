"""The classic archive can only populate ~/.cache/zig. Keep cold fetch and notices blocking."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]


class ZigRestore(unittest.TestCase):
    def test_route_the_legacy_archive_only_to_a_consumer(self):
        workflow = (ROOT / ".github/workflows/nightly.yml").read_text()
        jobs = yaml.load(workflow, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]
        probe = None
        for name in ("nightly-next-build", "nightly-next-prebuild", "nightly-next-one", "nightly-next-hedge"):
            steps = jobs[name]["steps"]
            index = next(i for i, s in enumerate(steps) if s.get("id") == "zig-kept")
            probe = probe or steps[index]
            self.assertEqual(steps[index], probe)
            restore = steps[index + 1]
            self.assertEqual(restore["with"]["path"], "~/.cache/zig")
            self.assertEqual(restore["with"]["key"], probe["env"]["KEY"])
            self.assertEqual(restore["if"], "inputs.nightly_next_unsigned_run == '' && "
                             "steps.zig-kept.outputs.kept != 'true' && "
                             "steps.zig-kept.outputs.managed != 'true' && !env.LEFT_SLOT")
            for script in ("helper-source-archive.sh", "helper-zig-packages-notices.sh"):
                check = next(s for s in steps[index + 2:] if script in s.get("run", ""))
                self.assertNotIn("continue-on-error", check)
                self.assertNotIn("zig-kept", check["if"])

        with tempfile.TemporaryDirectory() as home:
            legacy, managed = Path(home, ".cache/zig"), Path(home, "fleet cache")
            legacy.mkdir(parents=True)
            managed.mkdir()
            alias = Path(home, "alias")
            alias.symlink_to(legacy, target_is_directory=True)
            for cache, ref, distinct in ((managed, "nightly-next", True), (legacy, "nightly-next", False),
                                         (alias, "nightly-next", False), ("", "nightly-next", False),
                                         (managed, "rc/test", False), ("relative", "nightly-next", False)):
                with self.subTest(cache=cache, ref=ref):
                    output = Path(home, "output")
                    output.write_text("")
                    env = dict(PATH=os.environ["PATH"], HOME=home, GITHUB_OUTPUT=str(output),
                               GITHUB_REF=f"refs/heads/{ref}", KEY="zig-packages-" + "a" * 64,
                               ZIG_GLOBAL_CACHE_DIR=str(cache))
                    subprocess.run(["bash", "-eo", "pipefail", "-c", probe["run"]], cwd=ROOT,
                                   env=env, check=True, capture_output=True, timeout=5)
                    result = output.read_text().splitlines()
                    self.assertIn("kept=false", result)
                    self.assertEqual("managed=true" in result, distinct)


if __name__ == "__main__":
    unittest.main()
