#!/usr/bin/env python3
"""Hermetic tests for on-demand rustup component installation in cmux-tui-rust-check.sh and feat-parity-check.sh."""

from __future__ import annotations

import os
from pathlib import Path
import stat
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
RUST_CHECK = ROOT / "scripts/ci/cmux-tui-rust-check.sh"
FEAT_PARITY = ROOT / "scripts/ci/feat-parity-check.sh"


def _write_exec(path: Path, body: str) -> None:
    path.write_text(body, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _extract_rust_check_rustup_block() -> str:
    text = RUST_CHECK.read_text(encoding="utf-8")
    start = text.index("# The step's own RUSTUP_HOME auto-installed")
    end = text.index("# The toolchain cmux-tui/rust-toolchain.toml pins", start)
    return text[start:end]


def _extract_feat_parity_use_pinned_cargo() -> str:
    text = FEAT_PARITY.read_text(encoding="utf-8")
    start = text.index("use_pinned_cargo() {")
    end = text.index("\n}\n", start) + 3
    return text[start:end]


class RustupComponentSkipTests(unittest.TestCase):
    def _make_fake_rustup(self, tmp: Path, installed: str, add_rc: int = 0) -> tuple[Path, Path]:
        bin_dir = tmp / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        calls = tmp / "rustup-calls.txt"
        _write_exec(bin_dir / "cargo", "#!/usr/bin/env bash\necho cargo-stub\n")
        _write_exec(
            bin_dir / "rustup",
            f"""#!/usr/bin/env bash
echo "$*" >> {str(calls)!r}
case "$1 $2" in
  "show active-toolchain") echo "1.95.0-x86_64-unknown-linux-gnu (overridden)" ;;
  "component list") printf '%b\\n' {installed!r} ;;
  "component add") exit {add_rc} ;;
  "which cargo") echo {str(bin_dir / "cargo")!r} ;;
  *) exit 0 ;;
esac
""",
        )
        return bin_dir, calls

    def _run_rust_check_block(self, mode: str, installed: str, add_rc: int = 0) -> tuple[int, list[str], str]:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bin_dir, calls = self._make_fake_rustup(tmp, installed, add_rc=add_rc)
            harness = tmp / "run.sh"
            harness.write_text(
                f"set -euo pipefail\nmode={mode!r}\n" + _extract_rust_check_rustup_block(),
                encoding="utf-8",
            )
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(tmp)}
            proc = subprocess.run(["bash", str(harness)], capture_output=True, text=True, env=env, timeout=15)
            recorded = calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []
            return proc.returncode, recorded, proc.stdout + proc.stderr

    def _run_feat_parity_fn(self, args: list[str], installed: str, add_rc: int = 0) -> tuple[int, list[str], str]:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bin_dir, calls = self._make_fake_rustup(tmp, installed, add_rc=add_rc)
            ws = tmp / "cmux-tui"
            ws.mkdir()
            arg_str = " ".join(f'"{a}"' for a in args)
            harness = tmp / "run.sh"
            harness.write_text(
                "set -euo pipefail\n"
                + _extract_feat_parity_use_pinned_cargo()
                + f'use_pinned_cargo "{ws}" {arg_str}\n',
                encoding="utf-8",
            )
            env = {"PATH": f"{bin_dir}:/usr/bin:/bin", "HOME": str(tmp)}
            proc = subprocess.run(["bash", str(harness)], capture_output=True, text=True, env=env, timeout=15)
            recorded = calls.read_text(encoding="utf-8").splitlines() if calls.exists() else []
            return proc.returncode, recorded, proc.stdout + proc.stderr

    def test_rust_check_skips_component_add_for_non_lint_modes(self) -> None:
        for mode in ("api-compat", "api-compat-write", "test", "channel", "terminal", "duress", "rd-bench"):
            rc, calls, out = self._run_rust_check_block(mode, installed="cargo-aarch64-apple-darwin\nrustc-aarch64-apple-darwin")
            self.assertEqual(rc, 0, f"mode={mode}: {out}")
            self.assertFalse(any(c.startswith("component add") for c in calls), f"mode={mode} called add: {calls}")

    def test_rust_check_skips_component_add_when_already_installed(self) -> None:
        installed = "cargo-x86_64-unknown-linux-gnu\nclippy-x86_64-unknown-linux-gnu\nrustfmt-x86_64-unknown-linux-gnu"
        for mode in ("fmt", "clippy", "all", "panic", "rd-host", "optchat-chief"):
            rc, calls, out = self._run_rust_check_block(mode, installed=installed)
            self.assertEqual(rc, 0, f"mode={mode}: {out}")
            self.assertFalse(any(c.startswith("component add") for c in calls), f"mode={mode} called add: {calls}")

    def test_rust_check_installs_only_missing_needed_components_and_fails_exit_3(self) -> None:
        rc, calls, out = self._run_rust_check_block("fmt", installed="cargo-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertIn("component add rustfmt", calls)

        rc, calls, out = self._run_rust_check_block("clippy", installed="cargo-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertIn("component add clippy", calls)

        rc, calls, out = self._run_rust_check_block("all", installed="clippy-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertIn("component add rustfmt", calls)

        rc, _, out = self._run_rust_check_block("clippy", installed="cargo-x86_64-unknown-linux-gnu", add_rc=1)
        self.assertEqual(rc, 3, out)
        self.assertIn("rustup component add clippy failed", out)

    def test_feat_parity_use_pinned_cargo_installs_only_needed_missing_components(self) -> None:
        rc, calls, out = self._run_feat_parity_fn(["none"], installed="cargo-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertFalse(any(c.startswith("component add") for c in calls), calls)

        rc, calls, out = self._run_feat_parity_fn(["clippy"], installed="clippy-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertFalse(any(c.startswith("component add") for c in calls), calls)

        rc, calls, out = self._run_feat_parity_fn(["clippy"], installed="cargo-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertIn("component add clippy", calls)

        rc, calls, out = self._run_feat_parity_fn([], installed="clippy-x86_64-unknown-linux-gnu")
        self.assertEqual(rc, 0, out)
        self.assertIn("component add rustfmt", calls)


if __name__ == "__main__":
    unittest.main()
