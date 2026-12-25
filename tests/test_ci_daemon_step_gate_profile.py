#!/usr/bin/env python3
"""The base legs' cmux_next_ daemon tests step builds as the daemon gate does, so it can read the gate's saved build.

The step (ci/steps.toml cmux-next-daemon-tests) restores the target the gate saved. Since 2026-12-21 the gate builds with
the `fast-test` profile and cargo keeps each profile in its own folder, so the step's plain `cargo test` read none of
it, compiled everything, and was cut at the leg's 55-minute deadline before its first test. The profile, the linker and
the profile arguments live in one place, scripts/ci/lib/cmux-next-gate-cargo.sh. This runs the step's own text on stubs
and reads the arguments cargo got.

Run: python3 -I tests/test_ci_daemon_step_gate_profile.py
"""
from __future__ import annotations

import subprocess
import tempfile
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RUN = tomllib.loads((ROOT / "ci" / "steps.toml").read_text(encoding="utf-8"))["step"]["cmux-next-daemon-tests"]["run"]
LIB = """cmux_next_gate_cargo() {
  export RUSTFLAGS="-C link-arg=-fuse-ld=gate"
  cmux_next_gate_args=(--profile fast-test --config "profile.fast-test.package.acpmux.debug=0")
}
"""


class DaemonStepGateProfile(unittest.TestCase):
    def cargo_calls(self, lib: str | None) -> tuple[int, list[str]]:
        """Runs the step in a tree of stubs: its exit code and one line per cargo call, RUSTFLAGS first."""
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            ci, stubs = root / "scripts" / "ci", root / "bin"
            for d in (ci / "lib", stubs, root / "scripts" / "cmux-next", root / "cmux-tui"):
                d.mkdir(parents=True)
            (root / "cmux-tui" / "rust-toolchain.toml").write_text('channel = "1.0.0"\n', encoding="utf-8")
            if lib is not None:
                (ci / "lib" / "cmux-next-gate-cargo.sh").write_text(lib, encoding="utf-8")
            (ci / "crate_results.py").write_text("print('')\n", encoding="utf-8")
            (root / "scripts" / "cmux-next" / "cargo-locks.py").write_text("raise SystemExit(1)\n", encoding="utf-8")
            scripts = {ci / "cmux-next-daemon-test-packages.sh": "echo -p acpmux -p cmux-tui",
                       ci / "cargo-mem-jobs.sh": "echo 2", ci / "cmux-tui-test-target.sh": ":",
                       stubs / "rustup": ":", stubs / "sleep": ":",
                       stubs / "cargo": f'echo "${{RUSTFLAGS:-}} | $*" >> {root}/calls\n'
                                        'echo "test result: ok. 3 passed; 0 failed"'}
            for path, body in scripts.items():
                path.write_text(f"#!/usr/bin/env bash\n{body}\n", encoding="utf-8")
                path.chmod(0o755)
            got = subprocess.run(["bash", "-euo", "pipefail", "-c", RUN], cwd=root, capture_output=True, text=True,
                                 timeout=60, env={"PATH": f"{stubs}:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
                                                  "HOME": str(root)})
            calls = root / "calls"
            self.assertTrue(calls.exists(), got.stderr[-2000:])
            return got.returncode, calls.read_text(encoding="utf-8").splitlines()

    def test_the_step_builds_with_the_gates_profile_linker_and_arguments(self):
        code, calls = self.cargo_calls(LIB)
        self.assertEqual((code, len(calls)), (0, 1), calls)
        self.assertTrue(calls[0].startswith("-C link-arg=-fuse-ld=gate | test "), calls)
        for want in ("--profile fast-test", "--config profile.fast-test.package.acpmux.debug=0", "-p acpmux -p cmux-tui",
                     "--no-fail-fast", "--locked cmux_next_"):
            self.assertIn(want, calls[0])

    def test_without_the_shared_file_the_step_runs_as_before(self):
        code, calls = self.cargo_calls(None)
        self.assertEqual((code, calls), (0, [" | test --no-fail-fast -p acpmux -p cmux-tui --locked cmux_next_"]))


if __name__ == "__main__":
    unittest.main()
