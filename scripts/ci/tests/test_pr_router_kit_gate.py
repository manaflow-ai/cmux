#!/usr/bin/env python3
"""A landing pull request that changes the CmuxMobileKit tests' inputs runs the kit before the merge.

cmux#72470 (2026-12-01) took every pull request off pr-pipeline.yml's `ios` and `ios macos` jobs, and the affected
landing tier routes no table job, so kit reds landed unseen (StressCodex, ChatJumpToTop, WorkspacesMinuteTick and
DevSwitches all landed that way). The router's kit gate writes `kit=true` for a landing head whose change routes
ci/steps.toml ios-kit; pr-router.yml passes it to pr-pipeline.yml (cmux tests/test_ci_pr_kit_route.py guards that half).
"""
from __future__ import annotations

import multiprocessing.util
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import pr_router as router  # noqa: E402

KIT_FILE = "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileAgentChat/ChatTranscriptList.swift"
AFFECTED = ("cheap", router.head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
ASKED = ("cheap", router.head_tier.LAND_ASK_REASON + ": a later push of a ready-to-land pull request runs the cheap tier")
FULL = ("full", "ready-to-land added")
DRAFT = ("cheap", "draft")


def event(fork: bool = False) -> dict:
    head = "someone/fork" if fork else "manaflow-ai/cmux"
    return {"action": "synchronize", "pull_request": {
        "labels": [{"name": router.head_tier.LAND_LABEL}],
        "head": {"repo": {"full_name": head}}, "base": {"repo": {"full_name": "manaflow-ai/cmux"}}}}


def table(routes: dict[str, list[str]]) -> router.RoutingTable:
    snapshot = router.RoutingTable()
    snapshot._table = SimpleNamespace(steps={})
    snapshot.route = lambda files, tier: routes  # type: ignore[method-assign]
    return snapshot


KIT = {"ios": ["ios-build", "ios-kit"]}
OFF_KIT = {"linux": ["guards"]}


class KitGateTests(unittest.TestCase):
    def setUp(self) -> None:
        env_overrides = {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        if hasattr(router, "KIT_GATE_VAR"):
            env_overrides[router.KIT_GATE_VAR] = "1"
        patcher = patch.dict(os.environ, env_overrides)
        patcher.start()
        self.addCleanup(patcher.stop)

    def gate(self, ev: dict, files: list[str] | None, decided: tuple[str, str], routes: dict) -> bool:
        gate = getattr(router, "kit_gate", None)
        if gate is None:  # before the gate no landing pull request ran the kit
            return False
        return gate(ev, files, decided, table(routes))[0]

    def test_a_kit_touching_landing_head_runs_the_kit(self) -> None:
        for decided in (AFFECTED, ASKED, FULL):
            with self.subTest(decided=decided[1]):
                self.assertTrue(self.gate(event(), [KIT_FILE], decided, KIT))

    def test_unknown_files_or_an_unreadable_table_route_more(self) -> None:
        self.assertTrue(self.gate(event(), None, AFFECTED, OFF_KIT), "unknown files route more, never less")
        broken = router.RoutingTable(Path(tempfile.gettempdir()) / "no-such-steps.toml")
        self.assertTrue(router.kit_gate(event(), [KIT_FILE], AFFECTED, broken)[0])

    def test_other_heads_keep_the_kit_off(self) -> None:
        self.assertFalse(self.gate(event(), ["docs/a.md"], AFFECTED, OFF_KIT), "a change off the kit's inputs")
        self.assertFalse(self.gate(event(), [KIT_FILE], DRAFT, KIT), "a cheap head before land asks")
        self.assertFalse(self.gate(event(fork=True), [KIT_FILE], FULL, KIT), "a fork has no owned simulator")
        with patch.dict(os.environ, {"CI_KIT_ON_PR": "0"}):
            self.assertFalse(self.gate(event(), [KIT_FILE], AFFECTED, KIT), "vars.CI_KIT_ON_PR=0 turns it off")

    def test_the_gate_starts_the_pipeline_and_writes_the_kit_output(self) -> None:
        start, why = ["cmux-next-fast-gates.yml"], {}
        self.assertTrue(router.kit_start(event(), [KIT_FILE], AFFECTED, start, why, table(KIT)))
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("kit gate", why["pr-pipeline.yml"])
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            with patch.dict(os.environ, {"GITHUB_OUTPUT": str(out), "GITHUB_STEP_SUMMARY": str(Path(tmp) / "s")}), \
                 patch.object(router, "area_report", return_value=([], [])), \
                 patch.object(router, "areas_output", return_value="all"):
                router.write_outputs(start, why, [KIT_FILE], kit=True)
            self.assertIn("kit=true\n", out.read_text())

    def test_the_real_step_table_routes_the_kit_for_a_kit_source(self) -> None:
        # The cmux tree run_guards.py overlays: its ci/steps.toml says which files are the kit's inputs.
        if router.ci_steps is None or not Path(router.ci_steps.TABLE).exists():
            self.skipTest("no cmux tree under this copy (run_guards.py --cmux runs it)")
        self.assertTrue(router.kit_gate(event(), [KIT_FILE], AFFECTED)[0])
        self.assertFalse(router.kit_gate(event(), ["docs/a.md"], AFFECTED)[0])




import subprocess


def _git(repo: Path, *args: str) -> None:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_CONFIG_GLOBAL": os.devnull,
        "GIT_CONFIG_NOSYSTEM": "1",
    }
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-C", str(repo), *args],
                   env=env, check=True, capture_output=True)


def _write(repo: Path, rel: str, content: str) -> None:
    target = repo / rel
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(content, encoding="utf-8")


_PRKG_TPL: Path | None = None
_GIT_ENV_ON = False
_GIT_ENV = patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})


def _ensure_prkg_tpl() -> Path:
    global _PRKG_TPL
    if _PRKG_TPL is not None and _PRKG_TPL.exists():
        return _PRKG_TPL
    tpl = Path(tempfile.mkdtemp(prefix="prkg-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None, lambda p=tpl, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
    )
    _git(tpl, "init", "-q")
    _write(tpl, "cmux-next-ios/rust/Cargo.toml", "[workspace]\nmembers = [\"crates/cmux-mobile-link-ffi\"]\n")
    _write(
        tpl,
        "cmux-next-ios/rust/crates/cmux-mobile-link-ffi/Cargo.toml",
        "[package]\nname = \"cmux-mobile-link-ffi\"\nversion = \"0.1.0\"\n"
        "[dependencies]\ncmux-rd-proto = { path = \"../../../../cmux-tui/crates/cmux-rd-proto\" }\n",
    )
    _write(
        tpl,
        "cmux-tui/Cargo.toml",
        "[workspace]\nmembers = [\"crates/cmux-rd-proto\", \"crates/cmux-tui\"]\n"
        "default-members = [\"crates/cmux-rd-proto\"]\n"
        "[workspace.package]\nedition = \"2024\"\nrust-version = \"1.91\"\n"
        "[workspace.lints.rust]\nunsafe_code = \"deny\"\n"
        "[workspace.dependencies]\nserde = \"1.0\"\nratatui = \"0.29\"\n",
    )
    _write(
        tpl,
        "cmux-tui/crates/cmux-rd-proto/Cargo.toml",
        "[package]\nname = \"cmux-rd-proto\"\nversion = \"0.1.0\"\nedition.workspace = true\n"
        "[lints]\nworkspace = true\n"
        "[dependencies]\nserde = { workspace = true }\n",
    )
    _write(
        tpl,
        "cmux-tui/crates/cmux-rd-proto/src/lib.rs",
        "#[cfg(feature = \"serde\")]\npub mod app_line;\n#[cfg(feature = \"serde\")]\npub mod control;\n"
        "pub mod input;\npub const OVERLAY_PORT: u16 = 4103;\n",
    )
    _git(tpl, "add", "-A")
    _git(tpl, "commit", "-qm", "base")
    _git(tpl, "repack", "-adq")
    _PRKG_TPL = tpl
    return tpl


def setUpModule() -> None:
    global _GIT_ENV_ON
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV.start()
    _ensure_prkg_tpl()


def tearDownModule() -> None:
    global _GIT_ENV_ON
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    _GIT_ENV.stop()


def _make_ffi_repo(root: Path) -> None:
    shutil.copytree(_ensure_prkg_tpl(), root, dirs_exist_ok=True)


def _ios_kit_table(files: list[str]) -> router.RoutingTable:
    """Mock table mimicking ci/steps.toml ios-kit inputs (including cmux-tui/Cargo.toml and cmux-rd-*)."""
    ios_prefixes = (
        "cmux-next-ios/",
        "Packages/iOS/",
        "Packages/Shared/",
        "cmux-tui/crates/cmux-rd-core/",
        "cmux-tui/crates/cmux-rd-ffi/",
        "cmux-tui/crates/cmux-rd-proto/",
        "cmux-tui/crates/cmux-wg/",
        "cmux-tui/crates/cmux-focus-core/",
    )
    ios_exact = {"cmux-tui/Cargo.toml"}

    def route_fn(paths: list[str], tier: str) -> dict[str, list[str]]:
        if any(p in ios_exact or p.startswith(ios_prefixes) for p in paths):
            return {"ios": ["ios-kit"]}
        return {"linux": ["guards"]}

    snapshot = router.RoutingTable()
    snapshot._table = SimpleNamespace(steps={})
    snapshot.route = route_fn  # type: ignore[method-assign]
    return snapshot


class KitGateScopingReplayTests(unittest.TestCase):
    def setUp(self) -> None:
        patcher = patch.dict(os.environ, {router.KIT_GATE_VAR: "1", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        patcher.start()
        self.addCleanup(patcher.stop)

    def test_pr_83870_app_pane_base_skips_ios_kit(self) -> None:
        files = [
            "cmux-tui/crates/cmux-rd-core/src/mac_screen/rd_host.rs",
            "cmux-tui/crates/cmux-rd-core/src/mac_screen/rd_host_tests.rs",
            "cmux-tui/crates/cmux-rd-ffi/include/cmux_rd_ffi.h",
            "cmux-tui/crates/cmux-rd-ffi/src/line_reader_ffi.rs",
            "cmux-tui/crates/cmux-rd-ffi/src/line_reader_tests.rs",
            "cmux-tui/crates/cmux-rd-host/src/mac/input.rs",
            "cmux-tui/crates/cmux-rd-host/src/mac/window.rs",
            "cmux-tui/crates/cmux-rd-proto/src/clipboard_tests.rs",
            "cmux-tui/crates/cmux-rd-proto/src/rd_doc.rs",
            "cmux-tui/crates/cmux-rd-proto/src/rd_doc_tests.rs",
        ]
        on, _ = router.kit_gate(event(), files, AFFECTED, _ios_kit_table(files))
        self.assertFalse(on, "PR #83870 touches only desktop/app-pane rd code and unit tests")

    def test_pr_84084_app_pane_rules_skips_ios_kit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _make_ffi_repo(root)
            lib = root / "cmux-tui/crates/cmux-rd-proto/src/lib.rs"
            lib.write_text(lib.read_text().replace("pub mod app_line;\n", "pub mod app_line;\npub mod app_pane;\n"))
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "add app_pane mod")
            files = [
                "cmux-tui/crates/cmux-rd-ffi/src/ui/app_pane.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/ui/app_pane_tests.rs",
                "cmux-tui/crates/cmux-rd-ffi/src/ui/mod.rs",
                "cmux-tui/crates/cmux-rd-host/src/lib.rs",
                "cmux-tui/crates/cmux-rd-host/src/mac/window.rs",
                "cmux-tui/crates/cmux-rd-proto/src/app_pane.rs",
                "cmux-tui/crates/cmux-rd-proto/src/app_pane_tests.rs",
                "cmux-tui/crates/cmux-rd-proto/src/lib.rs",
                "cmux-tui/crates/cmux-tui-lib/Cargo.toml",
                "cmux-tui/crates/cmux-tui/src/cli/app_pane.rs",
            ]
            on, _ = router.kit_gate(event(), files, AFFECTED, _ios_kit_table(files), root=root)
            self.assertFalse(on, "PR #84084 adds only desktop app_pane module and UI reducers")

    def test_pr_84485_new_desktop_workspace_member_skips_ios_kit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _make_ffi_repo(root)
            toml = root / "cmux-tui/Cargo.toml"
            toml.write_text(
                toml.read_text()
                .replace('"crates/cmux-tui"]', '"crates/cmux-tui", "crates/cmux-app-surface"]')
                .replace('default-members = ["crates/cmux-rd-proto"]',
                         'default-members = ["crates/cmux-rd-proto", "crates/cmux-app-surface"]')
                .replace('ratatui = "0.29"', 'ratatui = "0.30"')
            )
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "add cmux-app-surface member")
            files = [
                "cmux-tui/Cargo.lock",
                "cmux-tui/Cargo.toml",
                "cmux-tui/crates/cmux-app-surface/Cargo.toml",
                "cmux-tui/crates/cmux-app-surface/src/lib.rs",
                "scripts/cmux-next/app-surface/app_surface_pane.m",
            ]
            on, _ = router.kit_gate(event(), files, AFFECTED, _ios_kit_table(files), root=root)
            self.assertFalse(on, "PR #84485 changes only unrelated workspace members/deps in cmux-tui/Cargo.toml")

    def test_unit_tests_and_app_store_review_notes_skip_ios_kit(self) -> None:
        for files in (
            ["cmux-tui/crates/cmux-rd-ffi/src/tests.rs"],
            ["cmux-tui/crates/cmux-wg/src/tunnel_tests.rs"],
            ["cmux-next-ios/AppStoreReview/review-notes-asc.txt"],
            ["scripts/measure/app-pane-layerhost/run.sh"],
        ):
            with self.subTest(files=files):
                on, _ = router.kit_gate(event(), files, AFFECTED, _ios_kit_table(files))
                self.assertFalse(on)

    def test_real_ios_and_shared_protocol_changes_still_run_ios_kit(self) -> None:
        for path in (
            KIT_FILE,
            "Packages/iOS/CmuxTabsKit/Sources/CmuxTabsKit/Tabs.swift",
            "Packages/Shared/CmuxTheme/Sources/CmuxTheme/Palette.swift",
            "cmux-next-ios/rust/crates/cmux-mobile-link/src/lib.rs",
            "cmux-tui/crates/cmux-rd-proto/src/input.rs",
            "cmux-tui/crates/cmux-rd-proto/src/stream.rs",
            "cmux-tui/crates/cmux-rd-core/src/cc.rs",
            "cmux-tui/crates/cmux-rd-ffi/src/session.rs",
            "cmux-tui/crates/cmux-rd-ffi/src/receiver.rs",
            "cmux-tui/crates/cmux-wg/src/lib.rs",
            "cmux-tui/crates/cmux-focus-core/src/reducer.rs",
        ):
            with self.subTest(path=path):
                on, _ = router.kit_gate(event(), [path], AFFECTED, _ios_kit_table([path]))
                self.assertTrue(on, f"must still run ios-kit for {path}")

    def test_shared_lib_rs_or_inherited_cargo_toml_edits_still_run_ios_kit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            _make_ffi_repo(root)
            # 1. Changing an inherited dependency in cmux-tui/Cargo.toml must run ios-kit.
            toml = root / "cmux-tui/Cargo.toml"
            toml.write_text(toml.read_text().replace('serde = "1.0"', 'serde = "1.0.210"'))
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "bump serde")
            on, _ = router.kit_gate(event(), ["cmux-tui/Cargo.toml"], AFFECTED,
                                    _ios_kit_table(["cmux-tui/Cargo.toml"]), root=root)
            self.assertTrue(on, "FFI-inherited workspace dependency bump must run ios-kit")

            # 2. Changing a shared constant in cmux-rd-proto/src/lib.rs must run ios-kit.
            lib = root / "cmux-tui/crates/cmux-rd-proto/src/lib.rs"
            lib.write_text(lib.read_text().replace("4103", "4104"))
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "change port")
            on, _ = router.kit_gate(event(), ["cmux-tui/crates/cmux-rd-proto/src/lib.rs"], AFFECTED,
                                    _ios_kit_table(["cmux-tui/crates/cmux-rd-proto/src/lib.rs"]), root=root)
            self.assertTrue(on, "shared export change in cmux-rd-proto/src/lib.rs must run ios-kit")

            # 3. Changing #[cfg(...)] on a shared module must fail closed and run ios-kit.
            lib.write_text(lib.read_text().replace('#[cfg(feature = "serde")]\npub mod control;',
                                                   '#[cfg(feature = "other")]\npub mod control;'))
            _git(root, "add", "-A")
            _git(root, "commit", "-qm", "change shared cfg")
            on, _ = router.kit_gate(event(), ["cmux-tui/crates/cmux-rd-proto/src/lib.rs"], AFFECTED,
                                    _ios_kit_table(["cmux-tui/crates/cmux-rd-proto/src/lib.rs"]), root=root)
            self.assertTrue(on, "changing #[cfg] on shared module must run ios-kit")

    def test_unreadable_git_repo_fails_closed_for_cargo_toml_and_lib_rs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            non_git = Path(tmp)
            for path in ("cmux-tui/Cargo.toml", "cmux-tui/crates/cmux-rd-proto/src/lib.rs"):
                with self.subTest(path=path):
                    on, _ = router.kit_gate(event(), [path], AFFECTED, _ios_kit_table([path]), root=non_git)
                    self.assertTrue(on, f"unreadable git history must fail closed for {path}")



def _run_pool_case(item):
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


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_PR_ROUTER_KIT_GATE_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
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
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
