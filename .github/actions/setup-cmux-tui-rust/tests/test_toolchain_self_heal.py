#!/usr/bin/env python3
"""Behavior test: the pinned-toolchain step reinstalls a toolchain that cannot run.

Runs the step's own Python (read out of action.yml) against a fake rustup whose
toolchain is half-written, as on cmux-runner-pool-c1c-0011 (jobs 137263606985,
137336474322): install says "unchanged" and rustdoc is missing.
"""

from pathlib import Path
import os
import subprocess
import sys
import tempfile
import unittest

ACTION = Path(__file__).resolve().parents[1] / "action.yml"

FAKE_RUSTUP = r'''#!PYTHON
import pathlib, sys
state = pathlib.Path(__file__).parent / "state"
bin_dir = pathlib.Path(__file__).parent / "toolchain-bin"
with open(state / "log", "a") as log:
    print(" ".join(sys.argv[1:]), file=log)
args = sys.argv[1:]
healthy = (state / "installed").exists() and not (state / "broken").exists()
if args[:2] == ["toolchain", "install"]:
    fails = state / "install-fails"
    if fails.exists() and int(fails.read_text()) > 0:
        fails.write_text(str(int(fails.read_text()) - 1))
        print("error: failed to lookup address information: Temporary failure in name resolution")
        sys.exit(1)
    if (state / "installed").exists():
        print("1.95.0-x86_64-unknown-linux-gnu unchanged - (error reading rustc version)")
    (state / "installed").touch()
    sys.exit(0)
if args[:2] == ["toolchain", "uninstall"]:
    if (state / "uninstall-fails").exists():
        sys.exit(1)
    for name in ("installed", "broken"):
        (state / name).unlink(missing_ok=True)
    sys.exit(0)
if args[0] == "which":
    if not healthy:
        sys.exit(1)
    print(bin_dir / args[-1])
    sys.exit(0)
if args[0] == "run":
    if not healthy:
        sys.exit(1)
    print(f"{args[2]} 1.95.0")
    sys.exit(0)
if args[:3] == ["target", "list", "--installed"]:
    print("x86_64-unknown-linux-gnu")
    sys.exit(0)
if args[0] == "default":
    sys.exit(0)
sys.exit(2)
'''


# The retry backoff sleeps 10+30+60 s; the test skips the waits.
NO_SLEEP = "import time\ntime.sleep = lambda seconds: None\n"


def step_python() -> str:
    text = ACTION.read_text(encoding="utf-8")
    start = text.index("\"$python_cmd\" <<'PY'\n") + len("\"$python_cmd\" <<'PY'\n")
    end = text.index("\n        PY\n", start)
    return "\n".join(line[8:] for line in text[start:end].splitlines()) + "\n"


class ToolchainSelfHealTests(unittest.TestCase):
    def run_step(self, root: Path, *, broken: bool, uninstall_fails: bool = False, install_fails: int = 0,
                 targets: str = "", frozen: bool = False):
        state = root / "state"
        state.mkdir()
        bin_dir = root / "toolchain-bin"
        bin_dir.mkdir()
        for tool in ("rustc", "cargo", "rustdoc"):
            tool_file = bin_dir / tool
            tool_file.write_text("#!/bin/sh\necho \"$0 1.95.0\"\n")
            tool_file.chmod(0o755)
        rustup = root / "rustup"
        rustup.write_text(FAKE_RUSTUP.replace("PYTHON", sys.executable, 1))
        rustup.chmod(0o755)
        rustup_home = root / "rustup-home"
        (rustup_home / "toolchains" / "1.95.0-x86_64-unknown-linux-gnu").mkdir(parents=True)
        (rustup_home / "update-hashes").mkdir()
        (rustup_home / "update-hashes" / "1.95.0-x86_64-unknown-linux-gnu").write_text("x")
        if frozen:
            (rustup_home / "toolchains" / "1.95.0-x86_64-unknown-linux-gnu").chmod(0o555)
        if broken:
            (state / "installed").touch()
            (state / "broken").touch()
        if uninstall_fails:
            (state / "uninstall-fails").touch()
        if install_fails:
            (state / "install-fails").write_text(str(install_fails))
        toolchain_file = root / "rust-toolchain.toml"
        toolchain_file.write_text(
            '[toolchain]\nchannel = "1.95.0"\nprofile = "minimal"\n'
            'components = ["clippy", "rustfmt"]\n'
        )
        github_path = root / "github_path"
        github_env = root / "github_env"
        github_path.touch()
        github_env.touch()
        result = subprocess.run(
            [sys.executable, "-I", "-c", NO_SLEEP + step_python()],
            env={
                **os.environ,
                "PATH": f"{root}:/bin:/usr/bin",
                "RUSTUP_HOME": str(rustup_home),
                "TOOLCHAIN_FILE": str(toolchain_file),
                "GITHUB_PATH": str(github_path),
                "GITHUB_ENV": str(github_env),
                "CMUX_RUST_TARGETS": targets,
                "RUNNER_TEMP": str(root / "runner-temp"),
            },
            capture_output=True,
            text=True,
        )
        if frozen:
            (rustup_home / "toolchains" / "1.95.0-x86_64-unknown-linux-gnu").chmod(0o755)
        log = (state / "log").read_text().splitlines()
        return result, log, github_env.read_text(), rustup_home

    def test_healthy_toolchain_installs_once(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, log, env, rustup_home = self.run_step(Path(directory), broken=False)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("toolchain uninstall 1.95.0", log)
            installs = [line for line in log if line.startswith("toolchain install")]
            self.assertEqual(
                installs,
                ["toolchain install 1.95.0 --profile minimal --component clippy --component rustfmt"],
            )
            self.assertIn(f"CMUX_TUI_RUSTUP={Path(directory) / 'rustup'}", env)
            self.assertIn("CMUX_TUI_RUSTDOC=", env)
            self.assertTrue((rustup_home / "cmux-toolchain.lock").exists())

    def test_broken_toolchain_is_uninstalled_and_reinstalled(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, log, env, _ = self.run_step(Path(directory), broken=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("reinstalling it", result.stdout)
            uninstall = log.index("toolchain uninstall 1.95.0")
            reinstall = [i for i, line in enumerate(log) if line.startswith("toolchain install")]
            self.assertEqual(len(reinstall), 2)
            self.assertLess(reinstall[0], uninstall)
            self.assertLess(uninstall, reinstall[1])
            self.assertIn("rustdoc", env)

    def test_unreadable_toolchain_files_are_dropped_before_reinstall(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, _, _, rustup_home = self.run_step(
                Path(directory), broken=True, uninstall_fails=True
            )
            # The fake's uninstall fails and leaves its marker, so the repair still fails,
            # but the step dropped the toolchain's files and says so.
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("still broken after a reinstall", result.stderr)
            self.assertEqual(list((rustup_home / "toolchains").iterdir()), [])
            self.assertEqual(list((rustup_home / "update-hashes").iterdir()), [])

    def test_network_failure_is_retried_without_a_reinstall(self) -> None:
        # Run 46580221953 (2026-12-01): the install lost DNS and the job failed.
        with tempfile.TemporaryDirectory() as directory:
            result, log, env, _ = self.run_step(Path(directory), broken=False, install_fails=2)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("retrying in", result.stdout)
            self.assertNotIn("reinstalling it", result.stdout)
            self.assertNotIn("toolchain uninstall 1.95.0", log)
            installs = [line for line in log if line.startswith("toolchain install")]
            self.assertEqual(len(installs), 3)
            self.assertIn("rustdoc", env)

    def test_lasting_network_failure_still_fails(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, log, _, _ = self.run_step(Path(directory), broken=False, install_fails=99)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("still broken after a reinstall", result.stderr)
            installs = [line for line in log if line.startswith("toolchain install")]
            self.assertEqual(len(installs), 8)

    def test_targets_install_with_the_toolchain(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, log, env, _ = self.run_step(Path(directory), broken=False, targets="aarch64-apple-ios")
            self.assertEqual(result.returncode, 0, result.stderr)
            installs = [line for line in log if line.startswith("toolchain install")]
            self.assertEqual(len(installs), 1)
            self.assertTrue(installs[0].endswith("--target aarch64-apple-ios"), installs[0])
            self.assertNotIn("RUSTUP_HOME=", env)

    def test_a_read_only_toolchain_without_a_target_uses_a_private_home(self) -> None:
        # Run 47560008107: the shared read-only toolchain lacked x86_64-apple-ios and `rustup target add`
        # failed "Read-only file system (os error 30)".
        with tempfile.TemporaryDirectory() as directory:
            result, log, env, _ = self.run_step(
                Path(directory), broken=False, targets="x86_64-apple-ios", frozen=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"RUSTUP_HOME={Path(directory) / 'runner-temp' / 'rustup-home'}", env)
            self.assertIn("is read-only and lacks x86_64-apple-ios", result.stdout)

    def test_a_read_only_toolchain_with_every_target_is_used_as_is(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            result, _, env, _ = self.run_step(
                Path(directory), broken=False, targets="x86_64-unknown-linux-gnu", frozen=True
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn("RUSTUP_HOME=", env)


if __name__ == "__main__":
    unittest.main()
