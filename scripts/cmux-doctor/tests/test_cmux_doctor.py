"""Unit tests for cmux-doctor engine, all 9 built-in rules, and CLI modes."""
from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

DOCTOR_DIR = pathlib.Path(__file__).resolve().parent.parent
if str(DOCTOR_DIR) not in sys.path:
    sys.path.insert(0, str(DOCTOR_DIR))

from engine import Finding, compute_score, run_doctor  # noqa: E402
from packs import BUILTIN_PACKS, resolve_packs  # noqa: E402


class CmuxDoctorRulesTests(unittest.TestCase):
    def _scan(self, pack_name: str, files: dict[str, str]):
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            for rel, content in files.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content, encoding="utf-8")
            report = run_doctor(root, [BUILTIN_PACKS[pack_name]])
            return report

    # --- WebViews rules ---

    def test_whole_store_subscribe_positive_and_negative(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/pages/settings/components/BadCard.tsx": (
                "export function BadCard() {\n"
                "  const { host } = useSettingsState();\n"
                "  return <div>{host}</div>;\n"
                "}\n"
            ),
            "webviews/src/pages/settings/components/GoodCard.tsx": (
                "// useSettingsState() in a comment must be ignored\n"
                "export function GoodCard() {\n"
                "  const host = useSettingsSelector((s) => s.host);\n"
                "  return <div>{host}</div>;\n"
                "}\n"
            ),
            "webviews/src/pages/settings/context.ts": (
                "export function useSettingsState() {\n"
                "  return useSettingsState();\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "whole-store-subscribe"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].file, "webviews/src/pages/settings/components/BadCard.tsx")
        self.assertEqual(hits[0].line, 2)

    def test_scroll_hot_layout_or_flush_positive_and_negative(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/pages/BadScroll.tsx": (
                "export function BadScroll({ el }: { el: HTMLElement }) {\n"
                "  el.addEventListener('scroll', () => {\n"
                "    el.style.height = '1px'; const rect = el.getBoundingClientRect();\n"
                "    console.log(rect.top);\n"
                "  });\n"
                "  return <div onScroll={(e) => { flushSync(() => {}); }} />;\n"
                "}\n"
            ),
            # A read with no DOM write before it: layout is clean at the scroll event, and an at-bottom test is only
            # exact here (cmux#84305 moved it to the next commit and broke a pin test). Not a finding.
            "webviews/src/pages/AtBottom.tsx": (
                "export function AtBottom({ pinned }: { pinned: { current: boolean } }) {\n"
                "  return <pre onScroll={(e) => { const el = e.currentTarget;\n"
                "    pinned.current = el.scrollHeight - el.scrollTop - el.clientHeight < 8; }} />;\n"
                "}\n"
            ),
            # A write after the reads forces no reflow either.
            "webviews/src/pages/ReadThenWrite.tsx": (
                "export function ReadThenWrite({ el }: { el: HTMLElement }) {\n"
                "  el.addEventListener('scroll', () => { const h = el.clientHeight; el.dataset.tall = String(h > 9); });\n"
                "}\n"
            ),
            "webviews/src/pages/GoodScroll.tsx": (
                "export function GoodScroll({ el }: { el: HTMLElement }) {\n"
                "  el.addEventListener('scroll', () => {\n"
                "    requestAnimationFrame(() => {\n"
                "      const h = el.scrollHeight;\n"
                "      console.log(h);\n"
                "    });\n"
                "  });\n"
                "  return <div onScroll={(e) => { requestAnimationFrame(() => e.currentTarget.clientHeight); }} />;\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "scroll-hot-layout-or-flush"]
        self.assertEqual([(h.file, h.line) for h in hits], [
            ("webviews/src/pages/BadScroll.tsx", 3),
            ("webviews/src/pages/BadScroll.tsx", 6),
        ])

    def test_per_item_resize_observer_positive_and_negative(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/pages/RowItem.tsx": (
                "export function RowItem() {\n"
                "  const ro = new ResizeObserver(() => {});\n"
                "  return <div />;\n"
                "}\n"
            ),
            "webviews/src/scrollers.ts": (
                "export const shared = new ResizeObserver(() => {});\n"
            ),
            "webviews/src/pages/RowItem.test.tsx": (
                "const ro = new ResizeObserver(() => {});\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "per-item-resize-observer"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].file, "webviews/src/pages/RowItem.tsx")

    def test_unbounded_module_map_positive_and_negative(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/cache.ts": (
                "const leaky = new Map<string, number>();\n"
                "const bounded = new Map<string, number>();\n"
                "const readonlyTable = new Map<string, number>([['a', 1]]);\n"
                "const weak = new WeakMap<object, number>();\n"
                "export function put(k: string, v: number) {\n"
                "  leaky.set(k, v);\n"
                "  if (bounded.size > 100) bounded.clear();\n"
                "  bounded.set(k, v);\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "unbounded-module-map"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].line, 1)

    def test_json_stringify_equality_positive_and_negative(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/compare.ts": (
                "export function bad(a: unknown, b: unknown) {\n"
                "  return JSON.stringify(a) === JSON.stringify(b);\n"
                "}\n"
                "export function good(a: unknown) {\n"
                "  // JSON.stringify(a) === JSON.stringify(a)\n"
                "  return JSON.stringify(a);\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "json-stringify-equality"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].line, 2)

    # --- Swift rules ---

    def test_swift_tracking_area_invisiblerect_positive_and_negative(self) -> None:
        report = self._scan("swift", {
            "Packages/macOS/CmuxNext/Sources/UI/BadView.swift": (
                "final class BadView: NSView {\n"
                "    var area: NSTrackingArea?\n"
                "    override func updateTrackingAreas() {\n"
                "        super.updateTrackingAreas()\n"
                "        if let area { removeTrackingArea(area) }\n"
                "        let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect], owner: self)\n"
                "        addTrackingArea(next)\n"
                "        area = next\n"
                "    }\n"
                "}\n"
            ),
            "Packages/macOS/CmuxNext/Sources/UI/GoodView.swift": (
                "final class GoodView: NSView {\n"
                "    var area: NSTrackingArea?\n"
                "    override func updateTrackingAreas() {\n"
                "        super.updateTrackingAreas()\n"
                "        if area == nil {\n"
                "            let next = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .inVisibleRect], owner: self)\n"
                "            addTrackingArea(next)\n"
                "            area = next\n"
                "        }\n"
                "    }\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "swift-tracking-area-invisiblerect"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].file, "Packages/macOS/CmuxNext/Sources/UI/BadView.swift")
        self.assertEqual(hits[0].line, 6)

    def test_swift_task_sleep_in_chunk_or_loop_positive_and_negative(self) -> None:
        report = self._scan("swift", {
            "Packages/macOS/CmuxNext/Sources/Agent/Stream.swift": (
                "final class Stream {\n"
                "    var pending: Task<Void, Never>?\n"
                "    func handleChunk(_ data: Data) {\n"
                "        Task {\n"
                "            try? await Task.sleep(for: .milliseconds(50))\n"
                "            flush()\n"
                "        }\n"
                "    }\n"
                "    func handleSafeChunk(_ data: Data) {\n"
                "        pending?.cancel()\n"
                "        pending = Task {\n"
                "            try? await Task.sleep(for: .milliseconds(50))\n"
                "            flush()\n"
                "        }\n"
                "    }\n"
                "    func handleAnnotatedChunk(_ data: Data) {\n"
                "        Task {\n"
                "            // wakeup-allow: intentional backoff\n"
                "            try? await Task.sleep(for: .seconds(1))\n"
                "        }\n"
                "    }\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "swift-task-sleep-in-chunk-or-loop"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].line, 4)

    # --- Rust rules ---

    def test_rust_build_rs_unconditional_write_positive_and_negative(self) -> None:
        report = self._scan("rust", {
            "cmux-tui/crates/bad-crate/build.rs": (
                "fn main() {\n"
                "    let src = std::fs::read_to_string(\"in.json\").unwrap();\n"
                "    std::fs::write(\"out.rs\", src).unwrap();\n"
                "}\n"
            ),
            "cmux-tui/crates/good-crate/build.rs": (
                "fn write_if_changed(path: &str, body: &str) {\n"
                "    if std::fs::read_to_string(path).ok().as_deref() != Some(body) {\n"
                "        std::fs::write(path, body).unwrap();\n"
                "    }\n"
                "}\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "rust-build-rs-unconditional-write"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].file, "cmux-tui/crates/bad-crate/build.rs")
        self.assertEqual(hits[0].line, 3)

    def test_rust_vec_remove_zero_positive_and_negative(self) -> None:
        report = self._scan("rust", {
            "cmux-tui/crates/demo/src/lib.rs": (
                "pub fn pop_bad(items: &mut Vec<i32>) -> i32 {\n"
                "    items.remove(0)\n"
                "}\n"
                "pub fn pop_single(mut items: Vec<i32>) -> Option<i32> {\n"
                "    match items.len() {\n"
                "        1 => Some(items.remove(0)),\n"
                "        _ => None,\n"
                "    }\n"
                "}\n"
                "#[cfg(test)]\n"
                "mod tests {\n"
                "    fn helper(v: &mut Vec<i32>) { v.remove(0); }\n"
                "}\n"
            ),
            "cmux-tui/crates/demo/src/foo_tests.rs": (
                "fn test_only(v: &mut Vec<i32>) { v.remove(0); }\n"
            ),
        })
        hits = [f for f in report.findings if f.rule_id == "rust-vec-remove-zero"]
        self.assertEqual(len(hits), 1)
        self.assertEqual(hits[0].line, 2)

    # --- Engine & CLI features ---

    def test_inline_ignore_comments(self) -> None:
        report = self._scan("webviews", {
            "webviews/src/suppressed.ts": (
                "// cmux-doctor-ignore-next-line: json-stringify-equality\n"
                "const a = JSON.stringify(x) === JSON.stringify(y);\n"
                "const b = JSON.stringify(x) === JSON.stringify(y); // cmux-doctor-ignore: *\n"
            ),
        })
        self.assertEqual(report.findings, [])
        self.assertEqual(report.score, 100)

    def test_score_bounds_and_monotonicity(self) -> None:
        self.assertEqual(compute_score([]), 100)
        f1 = [Finding("r1", "webviews", "warn", "a.ts", 1, "m", "h")]
        f10 = [Finding("r1", "webviews", "warn", "a.ts", i, "m", "h") for i in range(1, 11)]
        e1 = [Finding("r2", "webviews", "error", "a.ts", 1, "m", "h")]
        self.assertLess(compute_score(f1), 100)
        self.assertLessEqual(compute_score(f10), compute_score(f1))
        self.assertLess(compute_score(e1), compute_score(f1))

    def test_cli_json_top_fail_on_and_external_pack(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "webviews/src").mkdir(parents=True)
            (root / "webviews/src/a.ts").write_text(
                "export const same = JSON.stringify(1) === JSON.stringify(2);\n",
                encoding="utf-8",
            )
            ext_dir = root / "custom-packs"
            ext_dir.mkdir()
            (ext_dir / "custom.py").write_text(
                "from engine import DoctorPack, Finding, RuleSpec\n"
                "RULE = RuleSpec('custom-todo', 'custom', 'info', 'TODO marker', 'Resolve TODO')\n"
                "def scan(rel, raw, masked):\n"
                "    return [Finding('custom-todo', 'custom', 'info', rel, 1, 'Found TODO', RULE.hint)] if 'TODO' in raw else []\n"
                "PACK = DoctorPack('custom', 'Custom demo pack', ('webviews/src',), ('.ts',), (RULE,), scan)\n",
                encoding="utf-8",
            )
            (root / "webviews/src/b.ts").write_text("// TODO: demo\n", encoding="utf-8")

            cli = str(DOCTOR_DIR / "cmux-doctor.py")
            proc = subprocess.run(
                [sys.executable, cli, "--root", str(root), "--pack", "webviews,custom", "--pack-dir", str(ext_dir), "--top", "1", "--json", "--fail-on", "warn"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 1)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["counts"]["total"], 2)
            self.assertEqual(len(payload["findings"]), 1)
            self.assertEqual(payload["findings"][0]["rule_id"], "json-stringify-equality")
            self.assertIn("custom", payload["packs"])

    def test_cli_changed_mode_with_git(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "test@example.com"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "Test"], check=True)
            (root / "webviews/src").mkdir(parents=True)
            (root / "webviews/src/old.ts").write_text(
                "export const oldSame = JSON.stringify(1) === JSON.stringify(2);\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "base"], check=True)
            base_sha = subprocess.check_output(["git", "-C", str(root), "rev-parse", "HEAD"], text=True).strip()

            # Add one new file with a finding; old.ts is unchanged and must NOT be scanned in --changed mode
            (root / "webviews/src/new.ts").write_text(
                "export const newSame = JSON.stringify(3) === JSON.stringify(4);\n",
                encoding="utf-8",
            )
            cli = str(DOCTOR_DIR / "cmux-doctor.py")
            proc = subprocess.run(
                [sys.executable, cli, "--root", str(root), "--pack", "webviews", "--changed", "--base", base_sha, "--json"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            payload = json.loads(proc.stdout)
            self.assertEqual(payload["files_scanned"], 1)
            self.assertEqual([f["file"] for f in payload["findings"]], ["webviews/src/new.ts"])


if __name__ == "__main__":
    unittest.main()
