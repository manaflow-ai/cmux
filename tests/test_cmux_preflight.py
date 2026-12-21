#!/usr/bin/env python3
"""Unit and synthetic differential tests for scripts/cmux-next/preflight.py (`cmux-preflight`).

Proves that `cmux-preflight` catches all 6 real post-push `land-gates` failure
classes plus Swift egress bypasses in <3 s wall-clock, while keeping clean
diffs, `#[cfg(test)]` Rust blocks, and reasoned `#[allow(...)]` attributes green.
"""

from __future__ import annotations

import functools
import json
import multiprocessing
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import traceback
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/preflight.py"
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
import preflight  # noqa: E402


def git(repo: Path, *args: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        check=True,
        timeout=60,
    )
    return proc.stdout.strip()


_TEMPLATE_REPO: tuple[Path, str] | None = None


def _build_template_repo(tmp: Path) -> tuple[Path, str]:
    repo = tmp / "repo"
    repo.mkdir()
    git(repo, "init", "-q", "-b", "feat-cmux-next")
    git(repo, "config", "user.email", "test@example.com")
    git(repo, "config", "user.name", "Test")
    git(repo, "config", "gc.auto", "0")
    (repo / "README.md").write_text("# base\n", encoding="utf-8")
    git(repo, "add", "README.md")
    git(repo, "commit", "-q", "-m", "base")
    base_sha = git(repo, "rev-parse", "HEAD")
    shutil.rmtree(repo / ".git" / "hooks", ignore_errors=True)
    return repo, base_sha


def make_repo(tmp: Path) -> tuple[Path, str]:
    if _TEMPLATE_REPO is not None:
        tpl_repo, base_sha = _TEMPLATE_REPO
        repo = tmp / "repo"
        shutil.copytree(tpl_repo, repo)
        return repo, base_sha
    return _build_template_repo(tmp)


def write_and_commit(repo: Path, files: dict[str, str], msg: str = "change") -> str:
    for rel, content in files.items():
        dest = repo / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content, encoding="utf-8")
        git(repo, "add", rel)
    git(repo, "commit", "-q", "-m", msg)
    return git(repo, "rev-parse", "HEAD")


def checks_by_id(report: dict) -> dict[str, dict]:
    return {c["id"]: c for c in report["checks"]}


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        outcome = self._case_results[fn.__name__]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_CLS = None


def _run_fork_case(name: str):
    assert _FORK_CLS is not None
    inst = _FORK_CLS(methodName=name)
    inst._running_in_pool = True
    try:
        try:
            inst.setUp()
            try:
                getattr(inst, name)()
            finally:
                inst.tearDown()
        finally:
            inst.doCleanups()
        return name, None
    except unittest.SkipTest as exc:
        return name, ("skip", str(exc))
    except BaseException:
        return name, ("fail", traceback.format_exc())


def _run_cases_in_fork_pool(cls, case_names, max_workers: int):
    global _FORK_CLS
    prev = _FORK_CLS
    _FORK_CLS = cls
    try:
        workers = min(_usable_cpus(), len(case_names), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    items = pool.map(_run_fork_case, case_names)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(items)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(name) for name in case_names)
    finally:
        _FORK_CLS = prev


class PreflightTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        global _TEMPLATE_REPO
        cls._template_tmp = Path(tempfile.mkdtemp(prefix="cmux-preflight-template-"))
        cls.addClassCleanup(shutil.rmtree, cls._template_tmp, True)
        prev_tpl = _TEMPLATE_REPO
        _TEMPLATE_REPO = _build_template_repo(cls._template_tmp)
        cls.addClassCleanup(cls._restore_template, prev_tpl)
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_fork_case", False)
        )
        cls._case_results = _run_cases_in_fork_pool(cls, case_names, max_workers=8)

    @staticmethod
    def _restore_template(prev) -> None:
        global _TEMPLATE_REPO
        _TEMPLATE_REPO = prev

    @_fork_case
    def test_scanners_share_one_diff_and_refresh_it_between_runs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            files = {f"cmux-tui/crates/demo/src/x{i}.rs": "fn f() {}\n" for i in range(5)}
            write_and_commit(repo, files)
            with mock.patch.object(preflight, "run_git", wraps=preflight.run_git) as calls:
                report = preflight.run_preflight(repo, base=base, files=list(files), run_subprocesses=False)
            self.assertTrue(report["ok"])
            self.assertEqual(sum(c.args[1][0] == "diff" for c in calls.call_args_list), 1)
            path = next(iter(files))
            (repo / path).write_text("fn f() { x.unwrap(); }\n", encoding="utf-8")
            report = preflight.run_preflight(repo, base=base, files=list(files), run_subprocesses=False)
            finding = checks_by_id(report)["rust:panic-ratchet"]["findings"][0]
            self.assertEqual((finding["file"], finding["line"]), (path, 1))

    @_fork_case
    def test_batch_matches_individual_diffs_and_falls_back_on_timeout(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, _ = make_repo(Path(td))
            base = write_and_commit(repo, {"a.ts": "a\nb\nc\n", "old.ts": "moved\n", "space here.ts": "x\n"})
            git(repo, "mv", "old.ts", "new.ts")
            (repo / "a.ts").write_text("first\nb\nlast\n")
            (repo / "space here.ts").write_text("change\n")
            (repo / "untracked.ts").write_text("new\n")
            files = ["a.ts", "new.ts", "old.ts", "space here.ts", "untracked.ts", "README.md"]
            expected = [preflight.added_lines_for_file(repo, base, p) for p in files]
            read = preflight.batch_added_lines(repo, base, files)
            self.assertEqual([read(repo, base, p) for p in files], expected)
            with mock.patch.object(preflight, "run_git", side_effect=subprocess.TimeoutExpired("git", 10)):
                fallback = preflight.batch_added_lines(repo, base, files)
            self.assertEqual([fallback(repo, base, p) for p in files], expected)

    @_fork_case
    def test_catches_design_tokens_duration_in_test_file_84287(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "webviews/src/components/Panel.test.tsx": (
                    "import { describe, it } from 'vitest';\n"
                    "describe('Panel', () => {\n"
                    "  it('animates', () => {\n"
                    "    const duration = \"120ms\";\n"
                    "    expect(duration).toBeDefined();\n"
                    "  });\n"
                    "});\n"
                ),
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            self.assertLess(report["elapsed_ms"], 3000)
            by_id = checks_by_id(report)
            self.assertEqual(by_id["webviews:design-tokens"]["status"], "FAIL")
            finding = by_id["webviews:design-tokens"]["findings"][0]
            self.assertEqual(finding["file"], "webviews/src/components/Panel.test.tsx")
            self.assertEqual(finding["line"], 4)

    @_fork_case
    def test_catches_refresh_exports_in_tsx_84301(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "webviews/src/components/PreviewCard.tsx": (
                    "export const cardToneMap = { info: 'blue' };\n"
                    "export function formatCardLabel(s: string) { return s.trim(); }\n"
                    "export function PreviewCard() { return <div />; }\n"
                ),
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = checks_by_id(report)
            self.assertEqual(by_id["webviews:refresh-exports"]["status"], "FAIL")
            lines = [f["line"] for f in by_id["webviews:refresh-exports"]["findings"]]
            self.assertEqual(lines, [1, 2])

    @_fork_case
    def test_catches_fixed_waits_and_surface_bypass_84191(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "webviews/src/components/ActionBar.tsx": (
                    "export const helperCount = 2;\n"
                    "export function ActionBar() {\n"
                    "  return <button title=\"Copy link\" onClick={() => setTimeout(() => {}, 250)}>Copy</button>;\n"
                    "}\n"
                ),
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = checks_by_id(report)
            self.assertEqual(by_id["webviews:refresh-exports"]["status"], "FAIL")
            self.assertEqual(by_id["webviews:surface-bypass"]["status"], "FAIL")
            self.assertEqual(by_id["webviews:fixed-waits"]["status"], "FAIL")
            self.assertEqual(by_id["webviews:surface-bypass"]["findings"][0]["line"], 3)
            self.assertEqual(by_id["webviews:fixed-waits"]["findings"][0]["line"], 3)

    @_fork_case
    def test_catches_rust_panic_ratchet_and_skips_cfg_test_84293(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "cmux-tui/crates/acpmux/src/parse.rs": (
                    "pub fn parse_header(input: &str) -> &str {\n"
                    "    let first = input.split(':').next().unwrap();\n"
                    "    let second = input.split(':').nth(1).expect(\"missing value\");\n"
                    "    #[allow(clippy::unwrap_used)]\n"
                    "    let _bad_allow = input.lines().next();\n"
                    "    #[allow(clippy::unwrap_used, reason = \"non-empty slice guaranteed above\")]\n"
                    "    let _ok = Some(first).unwrap();\n"
                    "    second\n"
                    "}\n"
                    "#[cfg(test)]\n"
                    "mod tests {\n"
                    "    #[test]\n"
                    "    fn parses_fine() {\n"
                    "        let _ = Some(1).unwrap();\n"
                    "    }\n"
                    "}\n"
                ),
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = checks_by_id(report)
            self.assertEqual(by_id["rust:panic-ratchet"]["status"], "FAIL")
            findings = by_id["rust:panic-ratchet"]["findings"]
            # Lines 2 (.unwrap()), 3 (.expect()), 4 (unreasoned allow) flagged;
            # line 7 (reasoned allow) and line 14 (#[cfg(test)]) skipped.
            self.assertEqual([(f["line"], f["rule"]) for f in findings], [
                (2, "clippy::unwrap_used"),
                (3, "clippy::expect_used"),
                (4, "panic-allow-reason"),
            ])

    @_fork_case
    def test_catches_stale_acpmux_protocol_ir_84109(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "cmux-tui/crates/acpmux/src/protocol/params.rs": "pub struct PingParams { pub id: u64 }\n",
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = checks_by_id(report)
            self.assertEqual(by_id["acpmux:protocol-ir"]["status"], "FAIL")
            self.assertIn("acpmux-protocol.json", by_id["acpmux:protocol-ir"]["findings"][0]["message"])

            # Updating acpmux-protocol.json in the same branch clears the gate.
            write_and_commit(repo, {
                "cmux-tui/crates/acpmux/spec/acpmux-protocol.json": "{}\n",
            })
            report2 = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertTrue(report2["ok"])
            self.assertEqual(checks_by_id(report2)["acpmux:protocol-ir"]["status"], "PASS")

    @_fork_case
    def test_catches_pr_title_trap_words_84247_84232(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            r1 = preflight.run_preflight(
                repo,
                base=base,
                title="perf(webviews): flips observer path to eliminate thrash",
                body="Cuts layout thrash.\n",
                run_subprocesses=False,
            )
            by1 = checks_by_id(r1)
            self.assertEqual(by1["pr:title-lint"]["status"], "WARN")
            rules1 = {f["rule"] for f in by1["pr:title-lint"]["findings"]}
            self.assertIn("title-behavior-trap", rules1)
            self.assertIn("body-visual-none", rules1)
            self.assertIn("body-perf-section", rules1)

            r2 = preflight.run_preflight(
                repo,
                base=base,
                title="perf(settings): narrow store subscriptions and zero-alloc state",
                body="Visual: none\n\n## Performance\n| metric | before | after |\n",
                run_subprocesses=False,
            )
            by2 = checks_by_id(r2)
            self.assertEqual(by2["pr:title-lint"]["status"], "WARN")
            self.assertEqual([f["rule"] for f in by2["pr:title-lint"]["findings"]], ["title-risk-trap"])

    @_fork_case
    def test_catches_swift_urlsession_shared_egress(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "Packages/Shared/CmuxAuthRuntime/Sources/AuthClient.swift": (
                    "import Foundation\n"
                    "func fetch(url: URL) async throws {\n"
                    "    _ = try await URLSession.shared.data(from: url)\n"
                    "}\n"
                ),
            })
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = checks_by_id(report)
            self.assertEqual(by_id["swift:egress-quick"]["status"], "FAIL")
            self.assertEqual(by_id["swift:egress-quick"]["findings"][0]["line"], 3)

    def test_all_six_classes_in_one_parallel_run_under_3_seconds_and_cli_json(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "webviews/src/Panel.test.tsx": "const t = '120ms';\n",
                "webviews/src/PreviewCard.tsx": (
                    "export const extra = 1;\n"
                    "export function PreviewCard() { return <div title=\"hi\" onClick={() => setTimeout(() => {}, 100)} />; }\n"
                ),
                "cmux-tui/crates/acpmux/src/protocol/params.rs": "pub fn bad() { let _ = Some(1).unwrap(); }\n",
            })
            t0 = time.monotonic()
            proc = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPT),
                    "--repo",
                    str(repo),
                    "--base",
                    base,
                    "--title",
                    "perf(webviews): flips subscriptions",
                    "--no-subprocesses",
                    "--json",
                ],
                capture_output=True,
                text=True,
            )
            wall_ms = int((time.monotonic() - t0) * 1000)
            self.assertEqual(proc.returncode, 1, proc.stderr)
            self.assertLess(wall_ms, 3000)
            data = json.loads(proc.stdout)
            self.assertFalse(data["ok"])
            by_id = checks_by_id(data)
            for cid in (
                "webviews:design-tokens",
                "webviews:refresh-exports",
                "webviews:surface-bypass",
                "webviews:fixed-waits",
                "rust:panic-ratchet",
                "acpmux:protocol-ir",
            ):
                self.assertEqual(by_id[cid]["status"], "FAIL", cid)
            self.assertEqual(by_id["pr:title-lint"]["status"], "WARN")

    @_fork_case
    def test_clean_change_passes_and_scopes_checks(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(repo, {
                "cmux-tui/crates/acpmux/src/ok.rs": "pub fn add(a: u32, b: u32) -> Option<u32> { a.checked_add(b) }\n",
            })
            report = preflight.run_preflight(
                repo,
                base=base,
                title="refactor(acpmux): checked arithmetic helper",
                body="Visual: none\n",
                run_subprocesses=False,
            )
            self.assertTrue(report["ok"], report)
            by_id = checks_by_id(report)
            self.assertEqual(by_id["rust:panic-ratchet"]["status"], "PASS")
            self.assertEqual(by_id["pr:title-lint"]["status"], "PASS")
            # Webviews and Swift checks were NOT planned for a Rust-only diff.
            self.assertNotIn("webviews:design-tokens", by_id)
            self.assertNotIn("swift:egress-quick", by_id)


    @_fork_case
    def test_subprocess_webviews_checks_receive_changed_files_env_and_clean_up_temp_files(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(
                repo,
                {
                    "webviews/scripts/check-design-tokens.ts": "// stub\n",
                    "webviews/scripts/check-refresh-exports.mjs": "// stub\n",
                    "webviews/scripts/check-surface-bypass.ts": "// stub\n",
                    "webviews/scripts/check-fixed-waits.ts": "// stub\n",
                    "webviews/src/ToRename.tsx": "export function Old() { return <div />; }\n",
                },
                msg="add stubs and base component",
            )
            base_with_stubs = git(repo, "rev-parse", "HEAD")
            # Rename ToRename.tsx -> Renamed.tsx (to verify --no-renames captures old path as D)
            # and modify a clean file.
            git(repo, "mv", "webviews/src/ToRename.tsx", "webviews/src/Renamed.tsx")
            (repo / "webviews/src/Clean.tsx").write_text("export function Clean() { return <div />; }\n", encoding="utf-8")
            git(repo, "add", "webviews/src/Clean.tsx")
            git(repo, "commit", "-q", "-m", "rename and add clean")

            seen_env: dict[str, tuple[str, list[str]]] = {}

            def fake_run_subprocess(cid, argv, cwd, hint, timeout, env=None):
                list_path = (env or {}).get("CMUX_WEB_LINT_CHANGED_FILES")
                self.assertIsNotNone(list_path, f"{cid} missing CMUX_WEB_LINT_CHANGED_FILES")
                assert list_path is not None
                lines = Path(list_path).read_text(encoding="utf-8").splitlines()
                seen_env[cid] = (list_path, lines)
                return preflight.CheckResult(id=cid, status="PASS", elapsed_ms=1, summary="ok")

            with (
                mock.patch.object(preflight.shutil, "which", return_value="/usr/bin/fake"),
                mock.patch.object(preflight, "run_subprocess_check", side_effect=fake_run_subprocess),
            ):
                report = preflight.run_preflight(repo, base=base_with_stubs, run_subprocesses=True)

            self.assertTrue(report["ok"], report)
            expected_cids = (
                "webviews:check:design-tokens",
                "webviews:check:refresh-exports",
                "webviews:check:surface-bypass",
                "webviews:check:fixed-waits",
            )
            for cid in expected_cids:
                self.assertIn(cid, seen_env, f"expected {cid} to run")
                list_path, lines = seen_env[cid]
                self.assertIn("webviews/src/Clean.tsx", lines)
                self.assertIn("webviews/src/Renamed.tsx", lines)
                # --no-renames ensures the old path of a rename is also included as a deleted path.
                self.assertIn("webviews/src/ToRename.tsx", lines)
                # Temp file is unlinked in finally after the check finishes.
                self.assertFalse(Path(list_path).exists(), f"leaked temp file {list_path}")

    @_fork_case
    def test_subprocess_webviews_temp_file_cleaned_up_on_write_error(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            repo, base = make_repo(Path(td))
            write_and_commit(
                repo,
                {
                    "webviews/scripts/check-refresh-exports.mjs": "// stub\n",
                },
                msg="add stub",
            )
            base_with_stub = git(repo, "rev-parse", "HEAD")
            write_and_commit(repo, {"webviews/src/Clean.tsx": "export function Clean() { return <div />; }\n"})

            created_paths: list[str] = []
            real_ntf = preflight.tempfile.NamedTemporaryFile

            class FailingWriteProxy:
                def __init__(self, real):
                    self._real = real
                    self.name = real.name
                    created_paths.append(real.name)

                def __enter__(self):
                    self._real.__enter__()
                    return self

                def __exit__(self, exc_type, exc, tb):
                    return self._real.__exit__(exc_type, exc, tb)

                def write(self, _data):
                    raise OSError("simulated disk full")

            with (
                mock.patch.object(preflight.shutil, "which", return_value="/usr/bin/node"),
                mock.patch.object(
                    preflight.tempfile,
                    "NamedTemporaryFile",
                    side_effect=lambda *a, **kw: FailingWriteProxy(real_ntf(*a, **kw)),
                ),
            ):
                tasks = preflight.plan_checks(
                    repo,
                    base_with_stub,
                    ["webviews/src/Clean.tsx"],
                    None,
                    None,
                    None,
                    run_subprocesses=True,
                    timeout=5.0,
                )
                refresh_task = next(fn for cid, fn in tasks if cid == "webviews:check:refresh-exports")
                with self.assertRaises(OSError):
                    refresh_task()

            self.assertEqual(len(created_paths), 1)
            self.assertFalse(Path(created_paths[0]).exists(), "temp file leaked on write error")


if __name__ == "__main__":
    unittest.main()
