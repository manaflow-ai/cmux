"""Keep complete Linux build targets reusable across new trusted source trees."""

from pathlib import Path
import json
import os
import shutil
import subprocess
import tempfile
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
        locate = named("Locate the persistent Linux target")
        namespace = named("Locate the persistent Linux target")["env"]["MACHINE_CHANNEL_WARM_POOL_NAMESPACE"]
        self.assertEqual(build["env"]["MACHINE_CHANNEL_WARM_POOL_NAMESPACE"], namespace)
        for step in (locate, build, record, release):
            self.assertIn("steps.stored-key.outputs.tree", step["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"])
            self.assertIn("github.run_id", step["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"])
            self.assertIn("matrix.target", step["env"]["MACHINE_CHANNEL_WARM_POOL_JOB"])
        for step in (build, record, release):
            self.assertIn("steps.pool-warm-linux.outputs.disk", step["env"]["POOL_DISK"])
        for step in (record, release):
            self.assertIn("steps.pool-warm-linux.outputs.disk != ''", step["env"]["LINUX_POOL_NAMESPACE"])
            self.assertNotIn("MACHINE_CHANNEL_WARM_POOL_NAMESPACE", step["env"])
            self.assertIn('export MACHINE_CHANNEL_WARM_POOL_NAMESPACE="$LINUX_POOL_NAMESPACE"', step["run"])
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
                                 "DARWIN_ON_LINUX": "false", "LINUX_TOOLCHAIN": "test-stamp",
                                 "LINUX_POOL_NAMESPACE": mode if pool else ""},
                            text=True,
                        )
                        self.assertEqual(result, expected)

    def test_thin_lookup_checks_the_helper_before_claiming_a_real_pool(self):
        for mode, namespaced in (("thin", False), ("thin", True), ("fat", False), ("fat", True)):
            with self.subTest(mode=mode, namespaced=namespaced), tempfile.TemporaryDirectory() as folder:
                repo = Path(folder)
                helper = repo / "scripts/ci/machine-channel-warm-target.sh"
                helper.parent.mkdir(parents=True)
                helper.write_text(
                    "#!/bin/bash\n"
                    "if [[ $1 == pool-dir ]]; then\n"
                    '  printf "%s\\n" "$RUNNER_NAME" >> calls\n'
                    '  if [[ $NAMESPACED == true && $MACHINE_CHANNEL_WARM_POOL_NAMESPACE == thin ]]; then\n'
                    '    echo "/pool/thin/$RUNNER_NAME/$2"\n'
                    "  else\n"
                    '    echo "/pool/$RUNNER_NAME/$2"\n'
                    "  fi\n"
                    "else\n"
                    "  echo hit\n"
                    "fi\n"
                )
                helper.chmod(0o755)
                output = repo / "output"
                subprocess.run(
                    ["bash", "-c", named("Locate the persistent Linux target")["run"]],
                    cwd=repo,
                    env={**os.environ, "RUNNER_NAME": "actual-runner", "NAMESPACED": str(namespaced).lower(),
                         "MACHINE_CHANNEL_WARM_POOL_NAMESPACE": mode, "MACHINE_CHANNEL_WARM_TOOLCHAIN": "stamp",
                         "WARM_TARGET": "x86_64-unknown-linux-musl", "GITHUB_OUTPUT": str(output)},
                    check=True, capture_output=True, text=True,
                )
                lookups = (repo / "calls").read_text().splitlines()
                if mode == "thin":
                    self.assertEqual(lookups[:2], ["cmux-runner-pool-namespace-check"] * 2)
                    lookups = lookups[2:]
                if mode == "thin" and not namespaced:
                    self.assertEqual(lookups, [])
                    self.assertFalse(output.exists())
                else:
                    self.assertEqual(lookups, ["actual-runner"])
                    prefix = "/pool/thin" if mode == "thin" else "/pool"
                    self.assertIn(f"disk={prefix}/actual-runner/x86_64-unknown-linux-musl\n", output.read_text())

    def test_exact_seed_stamp_is_carried_through_build_and_record(self):
        env = named("Build cmux-tui (Linux cross)")["env"]
        self.assertIn("steps.pool-warm-linux.outputs.toolchain", env["MACHINE_CHANNEL_WARM_TOOLCHAIN"])
        self.assertIn("steps.r2-cargo-target.outputs.cache-hit == 'true'", env["MACHINE_CHANNEL_WARM_SEED_EXACT"])
        record = named("Record the warm target")
        self.assertIn("steps.pool-warm-linux.outputs.toolchain", record["env"]["LINUX_TOOLCHAIN"])
        self.assertIn('export MACHINE_CHANNEL_WARM_TOOLCHAIN="$LINUX_TOOLCHAIN"', record["run"])

    def test_warm_hit_skips_restore_and_persistent_output_is_never_stripped(self):
        self.assertIn("steps.pool-warm-linux.outputs.hit != 'true'", named("Key the cargo build in R2")["if"])
        self.assertNotIn("steps.pool-warm-linux.outputs.disk == ''", named("Strip the workspace's own output before the R2 save")["if"])
        self.assertIn("steps.r2-cargo-strip.outcome == 'success'", named("Save the cargo build to R2")["if"])
        self.assertIn("steps.r2-cargo-strip.outputs.target-path", named("Save the cargo build to R2")["with"]["path"])

    def test_dependency_snapshot_preserves_every_persistent_target(self):
        for darwin_on_linux, triple, persistent in (
            ("false", "x86_64-unknown-linux-musl", True),
            ("false", "x86_64-unknown-linux-musl", False),
            ("true", "aarch64-apple-darwin", True),
            ("true", "aarch64-apple-darwin", False),
        ):
            with self.subTest(darwin_on_linux=darwin_on_linux, persistent=persistent):
                with tempfile.TemporaryDirectory() as folder:
                    repo = Path(folder)
                    checkout = repo / "cmux-tui/target"
                    target = repo / "persistent/target" if persistent else checkout
                    profile = target / "groups" / "1" / triple / "release"
                    for path in (".fingerprint/workspace-123/lib.json", "deps/libworkspace-123.rlib",
                                 "deps/libdependency-123.rlib", "incremental/session/object.o"):
                        dest = profile / path
                        dest.parent.mkdir(parents=True, exist_ok=True)
                        dest.write_text(path)
                    if persistent:
                        checkout.parent.mkdir()
                        checkout.symlink_to(target, target_is_directory=True)
                    script = repo / "scripts/ci/cargo_target_strip.py"
                    script.parent.mkdir(parents=True)
                    shutil.copyfile(ROOT / "scripts/ci/cargo_target_strip.py", script)
                    metadata = json.dumps({"packages": [{"name": "workspace", "targets": []}]})
                    command = repo / "bin/cargo"
                    command.parent.mkdir()
                    command.write_text("#!/bin/sh\ncat <<'METADATA'\n" + metadata + "\nMETADATA\n")
                    command.chmod(0o755)
                    temp = repo / "temp"
                    temp.mkdir()
                    registry = repo / "registry"
                    registry.mkdir()
                    output = repo / "output"
                    subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", named("Strip the workspace's own output before the R2 save")["run"]],
                        cwd=repo,
                        env={**os.environ, "PATH": str(command.parent) + os.pathsep + os.environ["PATH"],
                             "DARWIN_ON_LINUX": darwin_on_linux, "RUNNER_TEMP": str(temp),
                             "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": str(repo / "summary"),
                             "REGISTRY": str(registry)},
                        check=True, capture_output=True, text=True,
                    )
                    outputs = dict(line.split("=", 1) for line in output.read_text().splitlines())
                    snapshot = repo / outputs["target-path"]
                    self.assertEqual(outputs.get("snapshot-path"), str(snapshot) if persistent else None)
                    relative = profile.relative_to(target)
                    self.assertFalse(snapshot.is_symlink())
                    self.assertEqual(snapshot == target, not persistent)
                    self.assertEqual(checkout.is_symlink(), persistent)
                    self.assertEqual((profile / "deps/libworkspace-123.rlib").is_file(), persistent)
                    self.assertEqual((profile / ".fingerprint/workspace-123/lib.json").is_file(), persistent)
                    self.assertEqual((profile / "incremental/session/object.o").is_file(), persistent)
                    self.assertFalse((snapshot / relative / "deps/libworkspace-123.rlib").exists())
                    self.assertFalse((snapshot / relative / ".fingerprint/workspace-123").exists())
                    self.assertFalse((snapshot / relative / "incremental").exists())
                    dependency = Path("deps/libdependency-123.rlib")
                    self.assertTrue((snapshot / relative / dependency).is_file())
                    self.assertEqual((snapshot / relative / dependency).stat().st_ino,
                                     (profile / dependency).stat().st_ino)
                    if persistent:
                        subprocess.run(
                            ["bash", "-euo", "pipefail", "-c", named("Remove the temporary Cargo dependency snapshot")["run"]],
                            env={**os.environ, "RUNNER_TEMP": str(temp), "SNAPSHOT_PATH": str(snapshot)},
                            check=True, capture_output=True, text=True,
                        )
                        self.assertFalse(snapshot.exists())
                        self.assertTrue((profile / dependency).is_file())
                        self.assertTrue((profile / "deps/libworkspace-123.rlib").is_file())

    def test_snapshot_cleanup_is_failure_safe_and_rejects_live_targets(self):
        cleanup = named("Remove the temporary Cargo dependency snapshot")
        self.assertIn("always()", cleanup["if"])
        self.assertIn("steps.r2-cargo-strip.outputs.snapshot-path", cleanup["if"])
        self.assertIn('echo "snapshot-path=$cache_target"', named("Strip the workspace\'s own output before the R2 save")["run"])
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            temp = root / "temp"
            temp.mkdir()
            live = root / "live"
            live.mkdir()
            artifact = live / "dependency.rlib"
            artifact.write_text("compiled")
            snapshot = temp / "cmux-tui-r2-target.partial"
            snapshot.mkdir()
            os.link(artifact, snapshot / artifact.name)
            link = temp / "cmux-tui-r2-target.link"
            link.symlink_to(live, target_is_directory=True)
            for path, succeeds in ((snapshot, True), (snapshot, True), (live, False), (temp, False), (link, False)):
                with self.subTest(path=path):
                    result = subprocess.run(
                        ["bash", "-euo", "pipefail", "-c", cleanup["run"]],
                        env={**os.environ, "RUNNER_TEMP": str(temp), "SNAPSHOT_PATH": str(path)},
                        capture_output=True, text=True,
                    )
                    self.assertEqual(result.returncode == 0, succeeds)
                    self.assertEqual(artifact.read_text(), "compiled")
            self.assertFalse(snapshot.exists())
            self.assertTrue(link.is_symlink())

    def test_lifecycle_preserves_staging_and_final_consumers(self):
        names = [step.get("name") for step in STEPS]
        self.assertLess(names.index("Locate the persistent Linux target"), names.index("Key the cargo build in R2"))
        self.assertLess(names.index("Stage binary"), names.index("Record the warm target"))
        self.assertLess(names.index("Save the cargo build to R2"), names.index("Remove the temporary Cargo dependency snapshot"))
        self.assertLess(names.index("Remove the temporary Cargo dependency snapshot"), names.index("Release the pool warm target"))
        self.assertEqual(names[-1], "Release the pool warm target")
        self.assertIn("always()", STEPS[-1]["if"])
        self.assertIn("steps.pool-warm-linux.outputs.disk != ''", STEPS[-1]["if"])


if __name__ == "__main__":
    unittest.main()
