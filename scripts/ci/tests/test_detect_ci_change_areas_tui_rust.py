#!/usr/bin/env python3
"""A cmux-tui Rust source that names a helper places it in cmux-tui's own areas, not every area.

cmux-tui/crates/cmux-tui-core/src/live_auto/tests.rs names scripts/cmux-next/live_apply.py in a classify
test's strings. The helper walk (ci_helper_areas in detect_ci_change_areas.py) could not place a .rs file
outside scripts/ and tests/, so it answered every area for live_apply.py and every helper it reaches
(cmux#81253, 2026-12-12).
"""
from __future__ import annotations

import multiprocessing.util
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402

CI_YML = "name: CI\non: pull_request\njobs:\n  noop:\n    runs-on: ubuntu-latest\n    steps:\n      - run: true\n"
HELPER = "scripts/cmux-next/live_apply.py"
TUI_TEST = (
    "#[test]\nfn classifies_live_apply() {\n"
    '    assert_eq!(kind("scripts/cmux-next/live_apply.py"), Kind::Script);\n}\n'
)


_GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
_GIT_ENV_ON = False
_TUI_RUST_TPL: pathlib.Path | None = None
_TUI_RUST_TPL_PID: int | None = None


def _ensure_tui_rust_tpl() -> pathlib.Path:
    global _TUI_RUST_TPL, _TUI_RUST_TPL_PID
    if _TUI_RUST_TPL is not None and _TUI_RUST_TPL.exists():
        return _TUI_RUST_TPL
    tpl = pathlib.Path(tempfile.mkdtemp(prefix="tui-rust-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True),
        exitpriority=0,
    )
    repo = tpl / "repo"
    for path, text in {".github/workflows/ci.yml": CI_YML, HELPER: "print('apply')\n"}.items():
        (repo / path).parent.mkdir(parents=True, exist_ok=True)
        (repo / path).write_text(text, encoding="utf-8")
    env = {**module._git_env(), "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "init", "-q", "--template="], check=True, env=env)
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(repo), "add", "-A"], check=True, env=env)
    (tpl / "empty").mkdir()
    _TUI_RUST_TPL = tpl
    _TUI_RUST_TPL_PID = owner_pid
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_PATCH.start()
    _GIT_ENV_ON = True
    _ensure_tui_rust_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV_PATCH.stop()


class TuiRustReferrer(unittest.TestCase):
    def setUp(self):
        # is_web_bundle_input reads the web bundle's inputs from the checkout at this root (else the cwd); in CI
        # that is the real cmux tree, whose bundle builds from cmux-tui-core. Point it at an empty tree so the
        # answer is the detector's own rule, the same in any checkout (run 49004504863).
        empty_dir = _ensure_tui_rust_tpl() / "empty"
        patch = mock.patch.dict(os.environ, {
            module.HEAD_TEST_REFERENCE_ROOT_ENV: str(empty_dir),
            "GIT_CONFIG_GLOBAL": os.devnull,
            "GIT_CONFIG_NOSYSTEM": "1",
        })
        patch.start()
        self.addCleanup(patch.stop)

    def walk(self, files: dict[str, str]):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp) / "repo"
            shutil.copytree(_ensure_tui_rust_tpl() / "repo", root)
            for path, text in files.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text, encoding="utf-8")
            if files:
                subprocess.run(
                    ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "add", "--", *files.keys()],
                    check=True,
                    env=module._git_env(),
                )
            why: list[str] = []
            with module._helper_walk_scope():
                areas = module.ci_helper_areas(HELPER, root, None, why=why)
            return areas, why

    def test_a_tui_test_string_does_not_widen_live_apply_81253(self):
        areas, why = self.walk({"cmux-tui/crates/cmux-tui-core/src/live_auto/tests.rs": TUI_TEST})
        self.assertEqual(areas, module.NO_AREAS, why)

    def test_a_tui_crate_ci_web_tests_keeps_web(self):
        areas, why = self.walk({"cmux-tui/crates/cmux-git/src/lib.rs": TUI_TEST})
        self.assertIsNotNone(areas, why)
        self.assertTrue(areas.web)
        self.assertFalse(areas.macos)

    def test_rust_outside_cmux_tui_still_fails_open(self):
        areas, why = self.walk({"daemon/src/main.rs": TUI_TEST})
        self.assertIsNone(areas)
        self.assertTrue(any("daemon/src/main.rs" in reason for reason in why), why)

    def test_the_mapping_matches_a_change_to_the_file(self):
        self.assertEqual(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/src/lib.rs"), module.NO_AREAS)
        self.assertIsNone(module.cmux_tui_source_areas("cmux-tui/Cargo.toml"))
        # A JSON table compiled into a crate (ui_goto/routes.json) routes like the crate's sources; one outside src/ does not.
        self.assertEqual(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/src/table.json"), module.NO_AREAS)
        self.assertIsNone(module.cmux_tui_source_areas("cmux-tui/crates/cmux-tui-core/fixtures/table.json"))
        self.assertIsNone(module.cmux_tui_source_areas("Sources/App.rs"))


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
    if (
        len(sys.argv) > 1
        or os.environ.get("TEST_DETECT_CI_CHANGE_AREAS_TUI_RUST_SERIAL") == "1"
        or sys.platform == "win32"
        or "fork" not in mp.get_all_start_methods()
    ):
        return False
    loader = unittest.defaultTestLoader
    items = [(TuiRustReferrer.__name__, m) for m in loader.getTestCaseNames(TuiRustReferrer)]
    workers = min(len(items), os.cpu_count() or 1, 4)
    if workers <= 1:
        return False
    t0 = time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
    dt = time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    sys.stderr.write(f"OK{suffix}\n")


    return True


if __name__ == "__main__":
    if not _run_parallel_main():
        unittest.main()
