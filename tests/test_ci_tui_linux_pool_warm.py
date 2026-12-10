"""Keep complete Linux build targets reusable across new trusted source trees."""

from pathlib import Path
import os
import subprocess
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
STEPS = yaml.safe_load(
    (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text()
)["jobs"]["build"]["steps"]


def named(name):
    return next(step for step in STEPS if step.get("name") == name)


class LinuxPoolWarmTest(unittest.TestCase):
    def test_only_trusted_builds_select_persistent_state(self):
        locate = named("Locate the persistent Linux target")
        for condition in (
            "matrix.cross == true", "!matrix.darwin_on_linux",
            "runner.os == 'Linux'", "github.repository == 'manaflow-ai/cmux'",
            "github.event_name == 'push'", "github.event_name == 'workflow_dispatch'",
            "github.ref == 'refs/heads/feat-cmux-next'",
            "steps.stored.outputs.hit != 'true'",
        ):
            self.assertIn(condition, locate["if"])
        stamp = locate["env"]["MACHINE_CHANNEL_WARM_TOOLCHAIN"]
        for path in ("cmux-tui/rust-toolchain.toml", "cmux-tui/Cargo.lock", ".cargo/config.toml"):
            self.assertIn(path, stamp)

    def test_each_build_mode_records_and_releases_the_target_it_restored(self):
        build = named("Build cmux-tui (Linux cross)")
        record = named("Record the warm target")
        release = named("Release the pool warm target")
        namespace = named("Locate the persistent Linux target")["env"]["MACHINE_CHANNEL_WARM_POOL_NAMESPACE"]
        for step in (build, record, release):
            self.assertEqual(step["env"]["MACHINE_CHANNEL_WARM_POOL_NAMESPACE"], namespace)
            self.assertIn("steps.pool-warm-linux.outputs.disk", step["env"]["POOL_DISK"])
        for mode in ("thin", "fat"):
            for pool in ("", "/persistent/slot/target"):
                expected = pool or ("/home/runner/machine-channel-warm" if mode == "thin" else "/home/runner/cmux-tui-fat-warm")
                for step in (build, record):
                    with self.subTest(mode=mode, pool=pool, step=step["name"]):
                        run = step["run"]
                        start = run.index("          disk=") if "          disk=" in run else run.index("disk=")
                        end = run.index("machine-channel-warm-target.sh", start)
                        selection = run[start:end].rsplit("\n", 1)[0]
                        result = subprocess.check_output(
                            ["bash", "-eu", "-c", selection + '\nprintf "%s" "$disk"'],
                            env={**os.environ, "LTO": mode, "POOL_DISK": pool,
                                 "DARWIN_ON_LINUX": "false", "LINUX_TOOLCHAIN": "test-stamp"},
                            text=True,
                        )
                        self.assertEqual(result, expected)

    def test_exact_seed_stamp_is_carried_through_build_and_record(self):
        env = named("Build cmux-tui (Linux cross)")["env"]
        self.assertIn("steps.pool-warm-linux.outputs.toolchain", env["MACHINE_CHANNEL_WARM_TOOLCHAIN"])
        self.assertIn("steps.r2-cargo-target.outputs.cache-hit == 'true'", env["MACHINE_CHANNEL_WARM_SEED_EXACT"])
        record = named("Record the warm target")
        self.assertIn("steps.pool-warm-linux.outputs.toolchain", record["env"]["LINUX_TOOLCHAIN"])
        self.assertIn('export MACHINE_CHANNEL_WARM_TOOLCHAIN="$LINUX_TOOLCHAIN"', record["run"])

    def test_warm_hit_skips_restore_and_persistent_output_is_never_stripped(self):
        self.assertIn("steps.pool-warm-linux.outputs.hit != 'true'", named("Key the cargo build in R2")["if"])
        self.assertIn("steps.pool-warm-linux.outputs.disk == ''", named("Strip the workspace's own output before the R2 save")["if"])
        self.assertIn("steps.r2-cargo-strip.outcome == 'success'", named("Save the cargo build to R2")["if"])

    def test_lifecycle_preserves_staging_and_final_consumers(self):
        names = [step.get("name") for step in STEPS]
        self.assertLess(names.index("Locate the persistent Linux target"), names.index("Key the cargo build in R2"))
        self.assertLess(names.index("Stage binary"), names.index("Record the warm target"))
        self.assertEqual(names[-1], "Release the pool warm target")
        self.assertIn("always()", STEPS[-1]["if"])
        self.assertIn("steps.pool-warm-linux.outputs.disk != ''", STEPS[-1]["if"])


if __name__ == "__main__":
    unittest.main()
