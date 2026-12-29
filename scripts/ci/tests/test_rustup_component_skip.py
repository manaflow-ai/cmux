#!/usr/bin/env python3
"""Hermetic tests for on-demand rustup component installation in cmux-tui-rust-check.sh and feat-parity-check.sh."""

from __future__ import annotations

import concurrent.futures
import functools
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


@functools.lru_cache(maxsize=1)
def _extract_rust_check_rustup_block() -> str:
    text = RUST_CHECK.read_text(encoding="utf-8")
    start = text.index("# The step's own RUSTUP_HOME auto-installed")
    end = text.index("# The toolchain cmux-tui/rust-toolchain.toml pins", start)
    return text[start:end]


@functools.lru_cache(maxsize=1)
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
        modes = ("api-compat", "api-compat-write", "test", "channel", "terminal", "duress", "rd-bench")
        installed = "cargo-aarch64-apple-darwin\nrustc-aarch64-apple-darwin"
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            rows = list(ex.map(lambda m: (m, *self._run_rust_check_block(m, installed=installed)), modes))
        for mode, rc, calls, out in rows:
            self.assertEqual(rc, 0, f"mode={mode}: {out}")
            self.assertFalse(any(c.startswith("component add") for c in calls), f"mode={mode} called add: {calls}")

    def test_rust_check_skips_component_add_when_already_installed(self) -> None:
        installed = "cargo-x86_64-unknown-linux-gnu\nclippy-x86_64-unknown-linux-gnu\nrustfmt-x86_64-unknown-linux-gnu"
        modes = ("fmt", "clippy", "all", "panic", "rd-host", "optchat-chief")
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            rows = list(ex.map(lambda m: (m, *self._run_rust_check_block(m, installed=installed)), modes))
        for mode, rc, calls, out in rows:
            self.assertEqual(rc, 0, f"mode={mode}: {out}")
            self.assertFalse(any(c.startswith("component add") for c in calls), f"mode={mode} called add: {calls}")

    def test_rust_check_installs_only_missing_needed_components_and_fails_exit_3(self) -> None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            f1 = ex.submit(self._run_rust_check_block, "fmt", "cargo-x86_64-unknown-linux-gnu")
            f2 = ex.submit(self._run_rust_check_block, "clippy", "cargo-x86_64-unknown-linux-gnu")
            f3 = ex.submit(self._run_rust_check_block, "all", "clippy-x86_64-unknown-linux-gnu")
            f4 = ex.submit(self._run_rust_check_block, "clippy", "cargo-x86_64-unknown-linux-gnu", 1)
            (rc1, calls1, out1), (rc2, calls2, out2), (rc3, calls3, out3), (rc4, _, out4) = (
                f1.result(), f2.result(), f3.result(), f4.result(),
            )
        self.assertEqual(rc1, 0, out1)
        self.assertIn("component add rustfmt", calls1)
        self.assertEqual(rc2, 0, out2)
        self.assertIn("component add clippy", calls2)
        self.assertEqual(rc3, 0, out3)
        self.assertIn("component add rustfmt", calls3)
        self.assertEqual(rc4, 3, out4)
        self.assertIn("rustup component add clippy failed", out4)

    def test_feat_parity_use_pinned_cargo_installs_only_needed_missing_components(self) -> None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            f1 = ex.submit(self._run_feat_parity_fn, ["none"], "cargo-x86_64-unknown-linux-gnu")
            f2 = ex.submit(self._run_feat_parity_fn, ["clippy"], "clippy-x86_64-unknown-linux-gnu")
            f3 = ex.submit(self._run_feat_parity_fn, ["clippy"], "cargo-x86_64-unknown-linux-gnu")
            f4 = ex.submit(self._run_feat_parity_fn, [], "clippy-x86_64-unknown-linux-gnu")
            (rc1, calls1, out1), (rc2, calls2, out2), (rc3, calls3, out3), (rc4, calls4, out4) = (
                f1.result(), f2.result(), f3.result(), f4.result(),
            )
        self.assertEqual(rc1, 0, out1)
        self.assertFalse(any(c.startswith("component add") for c in calls1), calls1)
        self.assertEqual(rc2, 0, out2)
        self.assertFalse(any(c.startswith("component add") for c in calls2), calls2)
        self.assertEqual(rc3, 0, out3)
        self.assertIn("component add clippy", calls3)
        self.assertEqual(rc4, 0, out4)
        self.assertIn("component add rustfmt", calls4)



def _run_pool_case(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _run_parallel_main() -> bool:
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_RUSTUP_COMPONENT_SKIP_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return False
    loader = unittest.defaultTestLoader
    items: list[tuple[str, str]] = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return False
    _extract_rust_check_rustup_block()
    _extract_feat_parity_use_pinned_cargo()
    t0 = _time.monotonic()
    ctx = mp.get_context("fork")
    with ctx.Pool(processes=workers) as pool:
        rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")


    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
