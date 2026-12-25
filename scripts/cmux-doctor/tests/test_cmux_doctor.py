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

import engine  # noqa: E402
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




class FastPathEquivalenceTests(unittest.TestCase):
    def test_mask_c_style_comments_and_strings_matches_reference(self) -> None:
        import re as _re
        import engine as _eng

        ref_re = _re.compile(
            r"//[^\n]*|/\*[\s\S]*?\*/|\"(?:\\.|[^\"\\])*\"|'(?:\\.|[^'\\])*'|`(?:\\.|[^`\\])*`"
        )
        non_nl = _re.compile(r"[^\n]")

        def ref_mask(text: str, keep_strings: bool) -> str:
            if keep_strings:
                return ref_re.sub(
                    lambda m: non_nl.sub(" ", m.group(0)) if m.group(0).startswith(("//", "/*")) else m.group(0),
                    text,
                )
            return ref_re.sub(lambda m: non_nl.sub(" ", m.group(0)), text)

        samples = [
            "",
            "const x = 1 + 2;",
            "// line comment\nconst a = 1;",
            "/* block */ /**/ /***/ /* multi\n * line\n */ const b = 2;",
            "/* unclosed * comment",
            'const s = "hello \\"world\\" \\\\ end";',
            "const sq = 'it\\'s \\\\ ok';",
            "const tpl = `line1\n${x}\nline2`;",
            'const broken = "a\\\nb";',
            'const mix = "not // comment" + /* "not str" */ `// still str` // real\n;',
        ]
        for s in samples:
            for keep in (False, True):
                with self.subTest(sample=s, keep_strings=keep):
                    self.assertEqual(_eng.mask_c_style_comments_and_strings(s, keep_strings=keep), ref_mask(s, keep))

    def test_find_matching_delimiter_and_path_filter_equivalence(self) -> None:
        import engine as _eng

        text = "fn a() { if (x) { let y = { 1 }; } } // unclosed {"
        for i, ch in enumerate(text):
            if ch in "{(":
                close = "}" if ch == "{" else ")"
                depth = 0
                expected = -1
                for j in range(i, len(text)):
                    if text[j] == ch:
                        depth += 1
                    elif text[j] == close:
                        depth -= 1
                        if depth == 0:
                            expected = j
                            break
                self.assertEqual(_eng.find_matching_delimiter(text, i, ch, close), expected)

        paths = [
            "webviews/src/App.tsx",
            "webviews/src/App.test.tsx",
            "webviews/src/App.spec.ts",
            "webviews/src/types.d.ts",
            "webviews/src/__tests__/a.ts",
            "Packages/macOS/CmuxNext/Sources/App/Foo.swift",
            "Packages/macOS/CmuxNext/Tests/AppTests/FooTests.swift",
            "Packages/macOS/CmuxNext/Sources/App/FooTest.swift",
            "cmux-tui/crates/foo/src/lib.rs",
            "cmux-tui/crates/foo/src/foo_test.rs",
            "cmux-tui/crates/foo/src/tests.rs",
            "cmux-tui/crates/foo/tests/int.rs",
            "test_helper.py",
            "helper.py",
        ]
        for p in paths:
            parts = p.split("/")
            ref = any(
                part in _eng.SKIP_DIR_NAMES or part.endswith("Tests") or part in ("tests", "benches", "examples")
                for part in parts[:-1]
            )
            name = parts[-1]
            lower = name.lower()
            ref = ref or any(
                tok in lower for tok in (".test.", ".spec.", ".stories.", ".bench.", ".generated.", ".d.ts")
            )
            ref = ref or (
                name.endswith("Tests.swift")
                or name.endswith("Test.swift")
                or name.endswith("_test.rs")
                or name.endswith("_tests.rs")
                or name in ("tests.rs", "test.rs")
                or lower.startswith("test_")
            )
            self.assertEqual(_eng.is_test_or_generated_path(p), ref, p)

    def test_strip_raf_blocks_and_cfg_test_blocks_overlapping(self) -> None:
        from packs import rust as _rust, webviews as _web

        js = "a();\nrequestAnimationFrame(() => { requestAnimationFrame(() => { x(); }); });\nb();"
        stripped_js = _web._strip_raf_blocks(js)
        self.assertEqual(len(stripped_js), len(js))
        self.assertEqual(stripped_js.count("\n"), js.count("\n"))
        self.assertNotIn("x()", stripped_js)
        self.assertIn("b()", stripped_js)

        rs = "fn ok() {}\n#[cfg(test)]\nmod t { fn f() { v.remove(0); } }\nfn after() { v.remove(0); }\n"
        stripped_rs = _rust._strip_cfg_test_blocks(rs)
        self.assertEqual(len(stripped_rs), len(rs))
        self.assertEqual(stripped_rs.count("\n"), rs.count("\n"))
        self.assertEqual(stripped_rs.count("remove(0)"), 1)



    def test_iter_module_map_sets_matches_reference_regex(self) -> None:
        from packs import webviews as _web

        src = (
            "const a = new Map<string, number>();\n"
            "export const b = new Set();\n"
            "export\n\nconst c =\n  new Map();\n"
            "const d: Map<string, { x: number; y: string }> =\n  new Map();\n"
            "export\nconst\nfoo\n:\nRecord<string, { a: number; b: string }>\n=\nnew\nMap\n(\n);\n"
            "const\nconst\n:\nconstType\n= new Map();\n"
            "function f() {\n"
            "  const local = new Map();\n"
            "  return local;\n"
            "}\n"
            "export const e: Set<string> = new Set<string>();\n"
        )
        expected = [(m.start(), m.end(), m.group(1), m.group(2)) for m in _web.MODULE_MAP_SET_RE.finditer(src)]
        actual = [(m.start(), m.end(), m.group(1), m.group(2)) for m in _web._iter_module_map_sets(src)]
        self.assertEqual(actual, expected)

    def test_iter_resize_observer_and_json_eq_match_reference_regex(self) -> None:
        from packs import webviews as _web

        ro_src = (
            "const a = new ResizeObserver(cb);\n"
            "const b = (new window.ResizeObserver(cb));\n"
            "const c = new\n" + (" " * 400) + "\nglobalThis.sub$1.ResizeObserver (cb);\n"
            "const d = mynew ResizeObserver(cb);\n"
            "const e = new foo_ResizeObserver(cb);\n"
            "const f = foo.new ResizeObserver(cb);\n"
            "type T = ResizeObserver;\n"
        )
        self.assertEqual(
            [(m.start(), m.end()) for m in _web._iter_resize_observer_news(ro_src)],
            [(m.start(), m.end()) for m in _web.RESIZE_OBSERVER_NEW_RE.finditer(ro_src)],
        )

        js_src = (
            "if (JSON.stringify(a) === JSON.stringify(b)) {}\n"
            "if (JSON.stringify(a)\n  !==\n  JSON.stringify(b)) {}\n"
            "if (fooJSON.stringify(a) === JSON.stringify(b)) {}\n"
            "if (JSON.stringify(a) === JSON.stringify(b) === JSON.stringify(c)) {}\n"
            "const s = JSON.stringify(x); const t = JSON.stringify(y);\n"
        )
        self.assertEqual(
            [(m.start(), m.end()) for m in _web._iter_json_eq(js_src)],
            [(m.start(), m.end()) for m in _web.JSON_EQ_RE.finditer(js_src)],
        )


class Wave9EngineParallelAndSymlinkTests(unittest.TestCase):
    def test_python39_ast_and_managed_fork_pool_lifecycle(self) -> None:
        import ast
        from unittest import mock

        eng_path = pathlib.Path(__file__).resolve().parents[1] / "engine.py"
        ast.parse(eng_path.read_text(encoding="utf-8"), str(eng_path), feature_version=(3, 9))

        fake_ok = mock.MagicMock()
        fake_ctx = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_ok
        with mock.patch.object(engine.multiprocessing, "get_context", return_value=fake_ctx):
            with engine._managed_fork_pool(2) as pool:
                self.assertIs(pool, fake_ok)
        fake_ok.close.assert_called_once()
        fake_ok.terminate.assert_not_called()
        fake_ok.join.assert_called_once()

        fake_err = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_err
        with mock.patch.object(engine.multiprocessing, "get_context", return_value=fake_ctx):
            with self.assertRaises(KeyboardInterrupt):
                with engine._managed_fork_pool(2) as pool:
                    self.assertIs(pool, fake_err)
                    raise KeyboardInterrupt("stop")
        fake_err.terminate.assert_called_once()
        fake_err.close.assert_not_called()
        fake_err.join.assert_called_once()

    def test_fallback_scandir_skips_symlinked_dir_with_source_ext(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = pathlib.Path(td)
            src = root / "src"
            ext = root / "ext"
            src.mkdir()
            ext.mkdir()
            (ext / "Hidden.swift").write_text("let x = BAD_TOKEN\n", encoding="utf-8")
            (src / "Linked.swift").symlink_to(ext)
            (src / "Real.swift").write_text("let x = BAD_TOKEN\n", encoding="utf-8")
            pack = engine.DoctorPack(
                name="test-pack",
                description="test",
                roots=("src",),
                extensions=(".swift",),
                rules=(engine.RuleSpec("test.bad", "test-pack", "error", "bad", "fix"),),
                scan_file=lambda rel, raw, masked: [
                    engine.Finding("test.bad", "test-pack", "error", rel, 1, "bad", "fix")
                ] if "BAD_TOKEN" in masked else [],
                prefilter_pattern=None,
            )
            rep = engine.run_doctor(root, [pack])
            files = [f.file for f in rep.findings]
            self.assertEqual(files, ["src/Real.swift"])


if __name__ == "__main__":
    unittest.main()
