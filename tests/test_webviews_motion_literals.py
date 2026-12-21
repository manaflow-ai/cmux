#!/usr/bin/env python3
"""Tests for fast diff-scoped webviews motion-literal detection in prepush-gate.py & preflight.py."""
from __future__ import annotations

import subprocess
import sys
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
    proc = subprocess.run(
        ["git", "-C", str(repo), *args],
        capture_output=True,
        text=True,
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
