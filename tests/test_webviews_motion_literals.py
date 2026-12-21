#!/usr/bin/env python3
"""Tests for fast diff-scoped webviews motion-literal detection in prepush-gate.py & preflight.py."""
from __future__ import annotations

import importlib.util
import os
import subprocess
import sys
from unittest import mock
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts" / "cmux-next") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts" / "cmux-next"))

import preflight  # noqa: E402
import webviews_motion_literals as wml  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    clean_env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
        env=clean_env,
        check=True,
    )
    return proc.stdout.strip()


def _commit(repo: Path, files: dict[str, str], msg: str) -> str:
    for rel, content in files.items():
        dest = repo / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(content, encoding="utf-8")
    _git(repo, "add", "-A")
    _git(repo, "-c", "user.email=test@example.com", "-c", "user.name=Test", "commit", "-q", "-m", msg)
    return _git(repo, "rev-parse", "HEAD")


class WebviewsMotionLiteralsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.scale = wml.load_scale(ROOT)

    def test_catches_pr_87489_regressions(self) -> None:
        stream_src = (
            "export class StreamReveal {\n"
            "  private cachedLagMs: number | undefined;\n"
            "  lagMs(): number {\n"
            "    this.cachedLagMs = 120;\n"
            "    return 120;\n"
            "  }\n"
            "}\n"
        )
        hits = wml.scan_script_motion_literals("webviews/src/agent-session/acpmux/streamReveal.ts", stream_src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in hits], [(4, "number", "120")])

        test_src = (
            "const frames = [\n"
            "  { atMs: 0, data: 'a' },\n"
            "  { atMs: 120, data: 'b' },\n"
            "];\n"
        )
        thits = wml.scan_script_motion_literals("webviews/test/perf-wave67.test.ts", test_src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in thits], [(3, "number", "120")])

    def test_binding_forms_and_string_literals(self) -> None:
        src = "\n".join([
            "const FOLD_MS = 180;",
            "let durationMs: number = 240;",
            "const cfg = { fadeDuration: 80 };",
            "expect(fold.durationMs).toBe(180);",
            "const css = 'transition: opacity 120ms cubic-bezier(0.16, 1, 0.3, 1)';",
            "const hexMs = 0x78;",
        ]) + "\n"
        hits = wml.scan_script_motion_literals("webviews/src/a.ts", src, self.scale)
        self.assertEqual(
            [(h.line, h.property, h.value) for h in hits],
            [
                (1, "number", "180"),
                (2, "number", "240"),
                (3, "number", "80"),
                (4, "number", "180"),
                (5, "string", "120ms"),
                (5, "string", "cubic-bezier(0.16, 1, 0.3, 1)"),
                (6, "number", "120"),
            ],
        )

    def test_allows_exemptions_comments_fallbacks_destructuring_and_jsx_apostrophes(self) -> None:
        src = "\n".join([
            "// this.cachedLagMs = 120;",
            "/* const FOLD_MS = 180; */",
            "this.cachedLagMs = 120; // motion-allow: network jitter default",
            "// motion-allow: intentional test timeout",
            "const waitMs = 180;",
            "const css = 'transition: opacity var(--cmux-motion-micro, 120ms) var(--cmux-ease-out)';",
            "const totalMs = 120 * 1000;",
            "const other = 120;",
            "const oddMs = 125;",
            "function say({ chunkMs = 120, afterMs = 80 } = {}) { return chunkMs + afterMs; }",
            "const view = <div><h1>A turn's end</h1>{/* motion-allow: copy */}<p>waits 180 ms</p></div>;",
        ]) + "\n"
        hits = wml.scan_script_motion_literals("webviews/src/clean.tsx", src, self.scale)
        self.assertEqual(hits, [])

    def test_jsx_text_flags_without_motion_allow(self) -> None:
        src = "const view = <div><h1>A turn's end</h1><p>waits 180 ms</p></div>;\n"
        hits = wml.scan_script_motion_literals("webviews/src/copy.tsx", src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in hits], [(1, "string", "180 ms")])

    def test_jsx_closing_tags_not_misparsed_as_regex(self) -> None:
        # Comment after closing tag must stay a comment (no FP).
        fp_src = 'const a = <span>ok</span>; // "120ms"\n'
        self.assertEqual(wml.scan_script_motion_literals("webviews/src/a.tsx", fp_src, self.scale), [])

        # Live expression between closing tags must not be swallowed (no FN).
        fn_src = "const b = <div><span>a</span> {bar({ atMs: 120 })} </div>;\n"
        hits = wml.scan_script_motion_literals("webviews/src/b.tsx", fn_src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in hits], [(1, "number", "120")])

    def test_ts_type_contexts_vs_nested_object_literals(self) -> None:
        # Type contexts at top of file, with generics, extends, return types, Readonly<...>, Record<...>, params.
        type_only_cases = [
            "type Config = { durationMs: 120 };\n",
            "type Foo<T> = { durationMs: 120 };\n",
            "interface B extends A { durationMs: 120 }\n",
            "type X = Readonly<{ durationMs: 120 }>;\n",
            "const x: Record<string, { durationMs: 120 }> = {};\n",
            "function f(a: number, x: { durationMs: 120 }) { return a + x.durationMs; }\n",
            "type Outer = { a: number; timing: { atMs: 120 } };\n",
            "class C { cfg: { durationMs: 120 } | null = null; }\n",
        ]
        for case in type_only_cases:
            with self.subTest(case=case.strip()):
                self.assertEqual(wml.scan_script_motion_literals("webviews/src/types.ts", case, self.scale), [])

        # Return type is ignored, runtime return value is flagged.
        ret_src = "function f(): { durationMs: 120 } {\n  return { durationMs: 120 };\n}\n"
        ret_hits = wml.scan_script_motion_literals("webviews/src/ret.ts", ret_src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in ret_hits], [(2, "number", "120")])

        # Nested object literal and ternary branch MUST be flagged (no FN).
        nested_src = (
            "const cfg = { a: 1, timing: { atMs: 120 } };\n"
            "const picked = cond ? fn() : { atMs: 180 };\n"
        )
        nested_hits = wml.scan_script_motion_literals("webviews/src/obj.ts", nested_src, self.scale)
        self.assertEqual(
            [(h.line, h.property, h.value) for h in nested_hits],
            [(1, "number", "120"), (2, "number", "180")],
        )

    def test_destructuring_alias_and_switch_case_not_misparsed(self) -> None:
        clean_src = (
            "function f({ delayMs: count = 120 }) { return count; }\n"
            "switch (k) { case durationMs: count = 120; break; }\n"
        )
        self.assertEqual(wml.scan_script_motion_literals("webviews/src/switch.ts", clean_src, self.scale), [])

        # Real assignment to durationMs inside switch case is still caught.
        bad_src = "switch (k) { case other: durationMs = 120; break; }\n"
        hits = wml.scan_script_motion_literals("webviews/src/switch_bad.ts", bad_src, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in hits], [(1, "number", "120")])

    def test_expect_subject_binary_expr_vs_second_arg(self) -> None:
        # Binary expression in expect() must not be flagged (no FP).
        self.assertEqual(
            wml.scan_script_motion_literals("webviews/test/a.test.ts", "expect(a.end - b.startMs).toBe(120);\n", self.scale),
            [],
        )
        # Second diagnostic message argument and call-chain member subject MUST be flagged (no FN).
        src = (
            'expect(x.durationMs, "msg").toBe(180);\n'
            "expect(getFoo(a - b).durationMs).toBe(120);\n"
        )
        hits = wml.scan_script_motion_literals("webviews/test/b.test.ts", src, self.scale)
        self.assertEqual(
            [(h.line, h.property, h.value) for h in hits],
            [(1, "number", "180"), (2, "number", "120")],
        )

    def test_load_scale_from_invalid_json_falls_back_to_defaults(self) -> None:
        fallback = wml.load_scale_from_text("{invalid json")
        self.assertEqual(fallback.ms, wml.DEFAULT_SCALE_MS)
        fallback_list = wml.load_scale_from_text("[]")
        self.assertEqual(fallback_list.ms, wml.DEFAULT_SCALE_MS)

    def test_prepush_gate_findings_have_line_independent_keys(self) -> None:
        spec = importlib.util.spec_from_file_location("cmux_next_prepush_gate_mod", ROOT / "scripts/cmux-next/prepush-gate.py")
        assert spec is not None and spec.loader is not None
        pg = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(pg)
        with tempfile.TemporaryDirectory(prefix="prepush-motion-key-") as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q", "-b", "feat-cmux-next")
            scale_text = (ROOT / wml.SCALE_JSON_REL).read_text(encoding="utf-8")
            base = _commit(repo, {
                wml.SCALE_JSON_REL: scale_text,
                "webviews/src/a.ts": "export const ok = 1;\n",
            }, "base")
            head = _commit(repo, {
                "webviews/src/a.ts": "export const ok = 1;\nexport const lagMs = 120;\n",
            }, "add")
            findings = pg.webviews_motion_literal_problems(repo, base, head, ROOT / "scripts/cmux-next")
            self.assertEqual(len(findings), 1)
            self.assertIsInstance(findings[0], pg.Finding)
            self.assertEqual(findings[0].key, "webviews/src/a.ts\tnumber\t120")

    def test_preflight_schedules_design_tokens_on_script_baseline_or_schema_edits(self) -> None:
        for changed_file in (
            "webviews/scripts/check-design-tokens.ts",
            "webviews/scripts/design-tokens-baseline.jsonl",
            "schemas/motion-scale/motion-scale.json",
        ):
            with self.subTest(changed_file=changed_file):
                with mock.patch.object(preflight.shutil, "which", return_value="/usr/bin/bun"):
                    tasks = preflight.plan_checks(
                        repo=ROOT,
                        base=None,
                        changed=[changed_file],
                        title=None,
                        body=None,
                        checker_path=None,
                        run_subprocesses=True,
                        timeout=15.0,
                    )
                task_ids = [tid for tid, _ in tasks]
                self.assertIn("webviews:check:design-tokens", task_ids)

    def test_diff_reports_only_newly_added_hits(self) -> None:
        base = "const firstMs = 120;\n"
        head = "const firstMs = 120;\nconst secondMs = 180;\n"
        added = wml.diff_script_motion_literals("webviews/src/a.ts", head, base, self.scale)
        self.assertEqual([(h.line, h.property, h.value) for h in added], [(2, "number", "180")])

    def test_prepush_gate_and_preflight_catch_numeric_motion_literal(self) -> None:
        with tempfile.TemporaryDirectory(prefix="prepush-motion-") as td:
            repo = Path(td) / "repo"
            repo.mkdir()
            _git(repo, "init", "-q", "-b", "feat-cmux-next")
            scale_text = (ROOT / wml.SCALE_JSON_REL).read_text(encoding="utf-8")
            base = _commit(repo, {
                wml.SCALE_JSON_REL: scale_text,
                "webviews/src/agent-session/acpmux/streamReveal.ts": "export const ok = 1;\n",
            }, "base")
            _commit(repo, {
                "webviews/src/agent-session/acpmux/streamReveal.ts": (
                    "export class R { private cachedLagMs = 120; }\n"
                ),
            }, "bad motion literal")

            # 1. prepush-gate.py --only webviews-motion-literals refuses the commit in <1s
            t0 = time.monotonic()
            proc = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(ROOT / "scripts/cmux-next/prepush-gate.py"),
                    "--repo",
                    str(repo),
                    "--base",
                    base,
                    "--head",
                    "HEAD",
                    "--only",
                    "webviews-motion-literals",
                    "--trusted-scripts-dir",
                    str(ROOT / "scripts/cmux-next"),
                    "--no-guardrails",
                ],
                capture_output=True,
                text=True,
            )
            elapsed = time.monotonic() - t0
            output = proc.stdout + proc.stderr
            self.assertEqual(proc.returncode, 1, output)
            self.assertLess(elapsed, 3.0)
            self.assertIn("motion-literal (number) 120", output)
            self.assertIn("scale.generated.ts", output)

            # 2. preflight.py catches it too in fast diff mode
            report = preflight.run_preflight(repo, base=base, run_subprocesses=False)
            self.assertFalse(report["ok"])
            by_id = {c["id"]: c for c in report["checks"]}
            self.assertEqual(by_id["webviews:design-tokens"]["status"], "FAIL")
            self.assertTrue(
                any("120" in f["message"] for f in by_id["webviews:design-tokens"]["findings"]),
                by_id["webviews:design-tokens"],
            )

            # 3. Adding `// motion-allow: <reason>` makes prepush-gate pass
            _commit(repo, {
                "webviews/src/agent-session/acpmux/streamReveal.ts": (
                    "export class R { private cachedLagMs = 120; // motion-allow: jitter floor\n}\n"
                ),
            }, "allow motion literal")
            proc_ok = subprocess.run(
                [
                    sys.executable,
                    "-I",
                    str(ROOT / "scripts/cmux-next/prepush-gate.py"),
                    "--repo",
                    str(repo),
                    "--base",
                    base,
                    "--head",
                    "HEAD",
                    "--only",
                    "webviews-motion-literals",
                    "--trusted-scripts-dir",
                    str(ROOT / "scripts/cmux-next"),
                    "--no-guardrails",
                ],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc_ok.returncode, 0, proc_ok.stdout + proc_ok.stderr)


if __name__ == "__main__":
    unittest.main()
