"""The nightly shelf job's CARGO_HOME is the one the R2 seed keys under, whatever slot it gets.

scripts/ci/app-store-shelf-cargo-key.sh hashes CARGO_HOME into the R2 key. Nightly run 48981756705 (2026-12-12) set a
per-slot CARGO_HOME the seed never used, found no entry and built cold (31 min against 16).
"""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
STEP = ROOT / "scripts/ci/nightly-steps/inline-15-keep-the-shelf-build-in-the-ru.sh"
FAKE_RUSTC = """#!/bin/sh
printf 'rustc 1.95.0\\nrelease: 1.95.0\\nhost: x86_64-unknown-linux-gnu\\n'
"""
FAKE_RUSTUP = """#!/bin/sh
echo 1.95.0-x86_64-unknown-linux-gnu
"""


class CanonicalCargoHome(unittest.TestCase):
    def run_step(self, home: Path, work: Path) -> str:
        fake = home / "bin"
        fake.mkdir(exist_ok=True)
        for name, body in (("rustc", FAKE_RUSTC), ("rustup", FAKE_RUSTUP)):
            (fake / name).write_text(body)
            (fake / name).chmod(0o755)
        (work / "cmux-tui").mkdir(parents=True, exist_ok=True)
        (work / "scripts/ci").mkdir(parents=True, exist_ok=True)
        for f in ("fleet-rust-cache.sh",):
            (work / "scripts/ci" / f).write_text((ROOT / "scripts/ci" / f).read_text())
        github_env = work / "github_env"
        github_env.write_text("")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("CARGO", "CI_SHARED", "CMUX_FLEET"))}
        env.update(HOME=str(home), PATH=f"{fake}:{env['PATH']}", GITHUB_ENV=str(github_env),
                   RUNNER_TEMP=str(home), GITHUB_RUN_ID="1", GITHUB_RUN_ATTEMPT="1")
        subprocess.run(["bash", str(STEP)], cwd=work, env=env, check=True, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        lines = [l for l in github_env.read_text().splitlines() if l.startswith("CARGO_HOME=")]
        self.assertEqual(len(lines), 1)
        return lines[0].split("=", 1)[1]

    def test_the_seed_path_whatever_the_workspace(self):
        with tempfile.TemporaryDirectory() as tmp:
            home = Path(tmp)
            seeded = f"{home}/.cache/cmux-build-fleet/rust-targets/app-store-shelf/cargo-home"
            self.assertEqual(self.run_step(home, home / "w3"), seeded)
            self.assertEqual(self.run_step(home, home / "w22"), seeded)
            self.assertTrue(Path(seeded).is_dir())


if __name__ == "__main__":
    unittest.main()
