#!/usr/bin/env python3
"""Unit and synthetic differential tests for scripts/cmux-next/preflight.py (`cmux-preflight`).

Proves that `cmux-preflight` catches all 6 real post-push `land-gates` failure
classes plus Swift egress bypasses in <3 s wall-clock, while keeping clean
diffs, `#[cfg(test)]` Rust blocks, and reasoned `#[allow(...)]` attributes green.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import time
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
    )
    return proc.stdout.strip()


def make_repo(tmp: Path) -> tuple[Path, str]:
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
    return repo, base_sha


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


class PreflightTests(unittest.TestCase):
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


if __name__ == "__main__":
    unittest.main()
