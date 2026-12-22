#!/usr/bin/env python3
"""Unit and CLI tests for scripts/cmux-next/ui_proof_math.py."""
from __future__ import annotations

import json
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import zlib

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parents[1]
CI_DIR = REPO_ROOT / "scripts" / "ci"

for p in (SCRIPTS_DIR, CI_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

import proof_record  # noqa: E402
import ui_proof_math as upm  # noqa: E402

HEAD = "a" * 40
SCRIPT = SCRIPTS_DIR / "ui_proof_math.py"


def _write_png(path: Path, width: int = 32, height: int = 24, rgb: tuple[int, int, int] = (20, 40, 80)) -> Path:
    rows = bytearray()
    for _ in range(height):
        rows.append(0)
        rows.extend(bytes(rgb) * width)

    def _chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    data = b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", zlib.compress(bytes(rows))) + _chunk(b"IEND", b"")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return path


class TestEvaluateAssertion(unittest.TestCase):
    def test_all_operators_pass_and_fail(self) -> None:
        cases = [
            # (spec, expected_passed)
            ({"name": "eq_num", "op": "==", "actual": 0, "expected": 0.0, "unit": "pt"}, True),
            ({"name": "eq_num_fail", "op": "==", "actual": 0.5, "expected": 0.0}, False),
            ({"name": "eq_str", "op": "==", "actual": "subpixel-antialiased", "expected": "subpixel-antialiased"}, True),
            ({"name": "eq_str_fail", "op": "==", "actual": "antialiased", "expected": "subpixel-antialiased"}, False),
            ({"name": "eq_bool", "op": "==", "actual": True, "expected": True}, True),
            ({"name": "eq_bool_fail", "op": "==", "actual": False, "expected": True}, False),
            ({"name": "ne_num", "op": "!=", "actual": 2, "expected": 0}, True),
            ({"name": "ne_num_fail", "op": "!=", "actual": 0, "expected": 0}, False),
            ({"name": "ne_str", "op": "!=", "actual": "dark", "expected": "light"}, True),
            ({"name": "ne_bool", "op": "!=", "actual": True, "expected": False}, True),
            ({"name": "lte_exact", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "pt"}, True),
            ({"name": "lte_below", "op": "<=", "actual": 0.005, "expected": 0.01}, True),
            ({"name": "lte_fail", "op": "<=", "actual": 0.02, "expected": 0.01}, False),
            ({"name": "lt_pass", "op": "<", "actual": 7.9, "expected": 8.33, "unit": "ms"}, True),
            ({"name": "lt_fail_equal", "op": "<", "actual": 8.33, "expected": 8.33}, False),
            ({"name": "gte_exact", "op": ">=", "actual": 2.0, "expected": 2.0, "unit": "pt"}, True),
            ({"name": "gte_fail", "op": ">=", "actual": 1.9, "expected": 2.0}, False),
            ({"name": "gt_pass", "op": ">", "actual": 4.51, "expected": 4.5}, True),
            ({"name": "gt_fail_equal", "op": ">", "actual": 4.5, "expected": 4.5}, False),
            ({"name": "approx_pass", "op": "approx", "actual": 1.0005, "expected": 1.0, "tol": 0.001, "unit": "px"}, True),
            ({"name": "approx_fail", "op": "approx", "actual": 1.01, "expected": 1.0, "tol": 0.001}, False),
        ]
        for spec, want in cases:
            with self.subTest(name=spec["name"]):
                res = upm.evaluate_assertion(spec)
                self.assertEqual(res["passed"], want, res)

    def test_metrics_lookup_and_missing_metric_fails_closed(self) -> None:
        metrics = {"scroll_drift_px": 0.0, "bootstrapped": True}
        ok = upm.evaluate_assertion({"name": "scroll_drift_px", "op": "<=", "expected": 0.0, "unit": "px"}, metrics)
        self.assertTrue(ok["passed"])
        self.assertEqual(ok["actual"], 0.0)

        missing = upm.evaluate_assertion({"name": "nonexistent_metric", "op": "<=", "expected": 0.0}, metrics)
        self.assertFalse(missing["passed"])
        self.assertIsNone(missing["actual"])
        self.assertIn("missing", missing.get("reason", ""))

    def test_nan_inf_type_mismatch_and_invalid_op_fail_closed(self) -> None:
        bad_cases = [
            {"name": "nan_actual", "op": "<=", "actual": float("nan"), "expected": 1.0},
            {"name": "nan_expected", "op": "<=", "actual": 0.0, "expected": float("nan")},
            {"name": "nan_eq", "op": "==", "actual": float("nan"), "expected": float("nan")},
            {"name": "nan_ne", "op": "!=", "actual": float("nan"), "expected": 0.0},
            {"name": "inf_actual", "op": "<=", "actual": float("inf"), "expected": 100.0},
            {"name": "ninf_actual", "op": ">=", "actual": float("-inf"), "expected": -100.0},
            {"name": "str_nan", "op": "<=", "actual": "NaN", "expected": 1.0},
            {"name": "str_inf", "op": "<=", "actual": "Infinity", "expected": 1.0},
            {"name": "approx_nan_tol", "op": "approx", "actual": 1.0, "expected": 1.0, "tol": float("nan")},
            {"name": "approx_neg_tol", "op": "approx", "actual": 1.0, "expected": 1.0, "tol": -0.1},
            {"name": "bool_vs_int_eq", "op": "==", "actual": True, "expected": 1},
            {"name": "bool_vs_int_lte", "op": "<=", "actual": False, "expected": 1},
            {"name": "str_vs_num_lte", "op": "<=", "actual": "0.0", "expected": 0.0},
            {"name": "none_actual", "op": "==", "actual": None, "expected": 0.0},
            {"name": "bad_op", "op": "~=", "actual": 1.0, "expected": 1.0},
            {"name": "", "op": "==", "actual": 1, "expected": 1},
        ]
        for spec in bad_cases:
            with self.subTest(name=spec["name"]):
                res = upm.evaluate_assertion(spec)
                self.assertFalse(res["passed"], f"must fail closed: {res}")
                # Ensure output is strictly RFC 8259 JSON serializable (no bare NaN/Infinity).
                dumped = json.dumps(res, allow_nan=False)
                self.assertTrue(dumped)

    def test_empty_assertions_fails_closed(self) -> None:
        ev = upm.evaluate_assertions([])
        self.assertFalse(ev["passed"])
        self.assertEqual(ev["checked"], 0)
        self.assertEqual(ev["failed"], 0)


class TestWarmWebConversion(unittest.TestCase):
    def test_single_shot_passing_with_png_and_extra_css_var_assertions(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            png = _write_png(Path(td) / "hover-state.png", width=560, height=134)
            shot_report = {
                "ok": True,
                "target": "gallery:settings-dark",
                "theme": "dark",
                "screenshot": {"outPath": str(png), "width": 0, "height": 0, "bytes": png.stat().st_size},
                "geometry": {
                    "documentWidth": 1280,
                    "documentHeight": 800,
                    "viewportWidth": 1280,
                    "viewportHeight": 800,
                    "horizontalOverflowPx": 0,
                    "selectors": [
                        {"selector": ".plus-btn", "found": True, "count": 1, "visible": True, "rect": {"x": 12, "y": 8, "width": 24, "height": 24}},
                    ],
                    "cssVars": {"--cmux-font-smoothing": "subpixel-antialiased"},
                },
                "violations": [],
                "telemetry": {
                    "frameCount": 30,
                    "frameDeltaP95Ms": 6.2,
                    "frameDeltaMaxMs": 7.1,
                    "clsScore": 0.0,
                    "forcedSyncLayouts": 0,
                },
                "diff": {
                    "beforePath": "before.png",
                    "width": 560,
                    "height": 134,
                    "dimensionMismatch": False,
                    "totalPixels": 75040,
                    "changedPixels": 0,
                    "changedPercent": 0.0,
                    "diffBounds": None,
                },
                "timings": {"totalMs": 420},
            }
            extra = [
                {"name": "font_smoothing_var", "metric": "css_var:--cmux-font-smoothing", "op": "==", "expected": "subpixel-antialiased"},
                {"name": "plus_btn_visible", "metric": "selector:.plus-btn.visible", "op": "==", "expected": True},
                {"name": "plus_btn_width", "metric": "selector:.plus-btn.width", "op": "==", "expected": 24, "unit": "px"},
            ]
            rec = upm.from_warm_web_report(
                shot_report,
                repo="manaflow-ai/cmux",
                pr=87524,
                head=HEAD,
                max_cls=0.01,
                max_pixel_diff_pct=0.0,
                max_p95_frame_ms=8.33,
                extra_assertions=extra,
                now=1_766_309_608.0,
            )
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(rec["suite"], "math-proof")
            self.assertEqual(rec["schema"], 1)
            self.assertEqual(rec["head"], HEAD)
            self.assertEqual(rec["head_sha"], HEAD)
            self.assertEqual(rec["visual"]["screens"], 1)
            self.assertEqual(rec["visual"]["changed"], 0)
            self.assertTrue(rec["visual"]["diffed"])
            self.assertFalse(rec["visual"]["video"])
            self.assertTrue(rec["visual"]["invariants_passed"])

            mp = rec["math_proof"]
            self.assertEqual(mp["schema_version"], 1)
            self.assertEqual(mp["runner"], "warm-web-daemon")
            self.assertTrue(mp["passed"])
            self.assertEqual(mp["failed"], 0)
            self.assertGreaterEqual(mp["checked"], 10)
            # PNG dimensions auto-filled from header!
            self.assertEqual(mp["renders"][0]["width"], 560)
            self.assertEqual(mp["renders"][0]["height"], 134)
            self.assertEqual(rec["captures"][0]["verdict"], "same")
            self.assertEqual(len(rec["captures"][0]["sha256"]), 64)

    def test_warm_web_failing_invariants_produce_fail_verdict(self) -> None:
        suite_report = {
            "schema": "cmux.warm-web-proof.v1",
            "suite": "chat-minimap",
            "ok": False,
            "shot_count": 1,
            "passed_shots": 0,
            "failed_shots": 1,
            "total_ms": 950,
            "violations": [
                {"kind": "element-overlap", "selector": ".badge", "message": "badge overlaps title"},
                {"kind": "contrast-fail", "selector": ".muted", "message": "contrast 2.1 < 4.5"},
                {"kind": "console-error", "message": "TypeError: undefined is not a function"},
            ],
            "frame_budgets": {
                "target_fps": 120,
                "budget_p95_frame_ms": 8.33,
                "worst_p95_frame_ms": 14.2,
                "max_cls_score": 0.08,
                "total_forced_sync_layouts": 2,
            },
            "shots": [
                {
                    "id": "minimap-dark",
                    "ok": False,
                    "png_path": "minimap-dark.png",
                    "geometry": {"horizontalOverflowPx": 18},
                    "violations": [
                        {"kind": "element-overlap", "selector": ".badge", "message": "badge overlaps title"},
                    ],
                    "diff": {"changedPercent": 12.5, "dimensionMismatch": False},
                }
            ],
        }
        rec = upm.from_warm_web_report(
            suite_report,
            repo="manaflow-ai/cmux",
            pr=87524,
            head=HEAD,
            max_pixel_diff_pct=1.0,
        )
        self.assertEqual(rec["verdict"], "fail")
        self.assertFalse(rec["visual"]["invariants_passed"])
        self.assertFalse(rec["math_proof"]["passed"])
        by_name = {a["name"]: a for a in rec["math_proof"]["assertions"]}
        for must_fail in (
            "shots_ok",
            "cls",
            "overlap_count",
            "contrast_failures",
            "horizontal_overflow_px",
            "console_errors",
            "forced_sync_layouts",
            "p95_frame_ms",
            "max_pixel_diff_pct",
            "invariant_violations",
        ):
            self.assertIn(must_fail, by_name)
            self.assertFalse(by_name[must_fail]["passed"], f"{must_fail} should fail")


class TestSwiftTestParsing(unittest.TestCase):
    def test_parse_stdout_and_renders_pass(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            png = _write_png(Path(td) / "hover-state.png", width=640, height=72)
            log = "\n".join([
                "Test Case 'PaneToolbarNarrowPaneTests.crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus' started.",
                'CMUX_MATH_PROOF: {"actual":0.0,"expected":0.0,"kind":"assertion","name":"plus_button_hover_shift_compact","op":"<=","source":"PaneToolbarNarrowPaneTests","unit":"pt"}',
                'CMUX_MATH_PROOF: {"actual":true,"expected":true,"kind":"assertion","name":"web_theme_bootstrapped","op":"==","source":"WebFontSmoothingTests","unit":""}',
                'CMUX_MATH_PROOF: {"actual":"subpixel-antialiased","expected":"subpixel-antialiased","kind":"assertion","name":"web_theme_font_smoothing","op":"==","source":"WebFontSmoothingTests","unit":""}',
                f'CMUX_MATH_PROOF_RENDER: {{"height":72,"kind":"render","name":"hover-state","path":"{png}","width":640}}',
                "Test run with 2 tests passed after 0.42 seconds.",
            ])
            specs, renders = upm.parse_swift_math_proof_lines(log)
            self.assertEqual(len(specs), 3)
            self.assertEqual(len(renders), 1)
            rec = upm.from_swift_test_data(
                assertion_specs=specs,
                raw_renders=renders,
                repo="manaflow-ai/cmux",
                pr=87190,
                head=HEAD,
                duration_s=1.8,
                test_filter="PaneToolbarNarrowPaneTests",
            )
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(rec["math_proof"]["runner"], "swift-test")
            self.assertEqual(rec["math_proof"]["checked"], 3)
            self.assertEqual(rec["math_proof"]["failed"], 0)
            self.assertEqual(rec["visual"]["screens"], 1)
            self.assertEqual(rec["math_proof"]["renders"][0]["width"], 640)

    def test_swift_nonzero_exit_fails_even_if_assertions_passed(self) -> None:
        log = 'CMUX_MATH_PROOF: {"actual":0.0,"expected":0.0,"name":"shift","op":"<=","unit":"pt"}\n'
        specs, renders = upm.parse_swift_math_proof_lines(log)
        rec = upm.from_swift_test_data(
            assertion_specs=specs,
            raw_renders=renders,
            repo="manaflow-ai/cmux",
            pr=87190,
            head=HEAD,
            exit_code=1,
            duration_s=2.1,
        )
        self.assertEqual(rec["verdict"], "fail")
        self.assertFalse(rec["math_proof"]["passed"])
        self.assertEqual(rec["runs"][0]["result"], "fail")

    def test_swift_nan_assertion_fails_closed(self) -> None:
        log = 'CMUX_MATH_PROOF: {"actual":"NaN","expected":0.0,"name":"shift","op":"<=","unit":"pt"}\n'
        specs, renders = upm.parse_swift_math_proof_lines(log)
        rec = upm.from_swift_test_data(
            assertion_specs=specs,
            raw_renders=renders,
            repo="manaflow-ai/cmux",
            pr=87190,
            head=HEAD,
            exit_code=0,
        )
        self.assertEqual(rec["verdict"], "fail")
        self.assertEqual(rec["math_proof"]["failed"], 1)


class TestProofRecordCompatAndCLI(unittest.TestCase):
    def _sample_record(self, suite: str = "math-proof") -> dict:
        ev = upm.evaluate_assertions([
            {"name": "plus_button_hover_shift", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "pt"},
            {"name": "font_smoothing", "op": "==", "actual": "subpixel-antialiased", "expected": "subpixel-antialiased"},
        ])
        return upm.build_math_proof_record(
            repo="manaflow-ai/cmux",
            pr=12345,
            head=HEAD,
            runner="warm-web-daemon",
            evaluation=ev,
            renders=[{"name": "hover-state", "path": "hover-state.png", "width": 560, "height": 134}],
            captures=[{"name": "hover-state", "sha256": "0" * 64, "verdict": "same", "diff_ratio": 0.0}],
            suite=suite,
            push_to_proof_s=14,
            now=1_766_309_608.0,
        )

    def test_round_trip_with_proof_record_py(self) -> None:
        # 1. Exact round-trip with an existing proof_record.SUITES member (web-flows).
        rec_web = self._sample_record(suite="web-flows")
        self.assertEqual(proof_record.problems(rec_web), [])
        md_web = upm.render_markdown(rec_web, render_base_url="https://example.com/renders")
        self.assertTrue(md_web.startswith(f"<!-- cmux-proof-record web-flows {HEAD} -->"))
        self.assertEqual(proof_record.parse(md_web), rec_web)
        self.assertEqual(upm.parse_markdown_record(md_web), rec_web)

        # 2. Exact round-trip with suite="math-proof" (matching cmux-infra's upcoming suite addition).
        rec_math = self._sample_record(suite="math-proof")
        md_math = upm.render_markdown(rec_math, render_base_url="https://example.com/renders")
        self.assertTrue(md_math.startswith(f"<!-- cmux-proof-record math-proof {HEAD} -->"))
        self.assertIn("| Assertion | Actual | Bound | Status |", md_math)
        self.assertIn("`plus_button_hover_shift`", md_math)
        self.assertIn("[hover-state.png](https://example.com/renders/hover-state.png)", md_math)

        m = proof_record.MARKER.search(md_math)
        self.assertIsNotNone(m)
        assert m is not None
        self.assertEqual(m.group("suite"), "math-proof")
        self.assertEqual(m.group("sha"), HEAD)

        with mock.patch.object(proof_record, "SUITES", (*proof_record.SUITES, "math-proof")):
            self.assertEqual(proof_record.problems(rec_math), [])
            self.assertEqual(proof_record.parse(md_math), rec_math)
            state, desc = proof_record.gate(rec_math, "math-proof")
            self.assertEqual(state, "success", desc)

    def test_large_record_stays_within_comment_budget(self) -> None:
        specs = [{"name": f"metric_{i:03d}", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "pt"} for i in range(120)]
        ev = upm.evaluate_assertions(specs)
        caps = [{"name": f"shot_{i:03d}.png", "sha256": f"{i:064x}", "verdict": "same", "diff_ratio": 0.0} for i in range(80)]
        rec = upm.build_math_proof_record(
            repo="manaflow-ai/cmux",
            pr=12345,
            head=HEAD,
            runner="warm-web-daemon",
            evaluation=ev,
            captures=caps,
        )
        md = upm.render_markdown(rec)
        self.assertLessEqual(len(md), proof_record.COMMENT_BUDGET)
        parsed = upm.parse_markdown_record(md)
        self.assertIsNotNone(parsed)
        assert parsed is not None
        self.assertEqual(parsed["math_proof"]["checked"], 120)

    def test_cli_evaluate_and_render_markdown_end_to_end(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            spec_path = td_path / "spec.json"
            metrics_path = td_path / "metrics.json"
            out_json = td_path / "record.json"
            out_md = td_path / "comment.md"

            spec_path.write_text(
                json.dumps({
                    "runner": "direct-math",
                    "assertions": [
                        {"name": "scroll_drift", "op": "<=", "expected": 0.0, "unit": "px"},
                        {"name": "cls", "op": "approx", "expected": 0.0, "tol": 0.001},
                    ],
                }),
                encoding="utf-8",
            )
            metrics_path.write_text(json.dumps({"scroll_drift": 0.0, "cls": 0.0002}), encoding="utf-8")

            done = subprocess.run(
                [
                    sys.executable, "-I", str(SCRIPT), "evaluate",
                    "--spec", str(spec_path),
                    "--metrics", str(metrics_path),
                    "--repo", "manaflow-ai/cmux",
                    "--pr", "87149",
                    "--head", HEAD,
                    "--out", str(out_json),
                    "--markdown-out", str(out_md),
                    "--quiet",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 0, done.stderr)
            rec = json.loads(out_json.read_text(encoding="utf-8"))
            self.assertEqual(rec["verdict"], "pass")
            self.assertEqual(rec["math_proof"]["checked"], 2)

            md_cli = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "render-markdown", str(out_json)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(md_cli.returncode, 0, md_cli.stderr)
            self.assertEqual(md_cli.stdout, out_md.read_text(encoding="utf-8"))

            # Failing metric returns exit code 1 by default.
            metrics_path.write_text(json.dumps({"scroll_drift": 3.5, "cls": 0.0}), encoding="utf-8")
            fail_run = subprocess.run(
                [
                    sys.executable, "-I", str(SCRIPT), "evaluate",
                    "--spec", str(spec_path),
                    "--metrics", str(metrics_path),
                    "--repo", "manaflow-ai/cmux",
                    "--pr", "87149",
                    "--head", HEAD,
                    "--quiet",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(fail_run.returncode, 1)



class TestAdditionalCLISubcommands(unittest.TestCase):
    def test_cli_from_warm_web_and_from_swift_test_input(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            png1 = _write_png(td_path / "rest.png", width=160, height=40, rgb=(20, 24, 30))
            png2 = _write_png(td_path / "hover.png", width=160, height=40, rgb=(30, 40, 60))

            # 1. from-warm-web CLI
            report_path = td_path / "warm-report.json"
            report_path.write_text(
                json.dumps({
                    "ok": True,
                    "target": "gallery:tab-strip",
                    "screenshot": {"outPath": str(png1), "width": 160, "height": 40},
                    "geometry": {"horizontalOverflowPx": 0},
                    "violations": [],
                    "telemetry": {"clsScore": 0.0, "forcedSyncLayouts": 0, "frameCount": 12, "frameDeltaP95Ms": 6.0},
                    "diff": {"changedPercent": 0.0, "dimensionMismatch": False},
                    "timings": {"totalMs": 310},
                }),
                encoding="utf-8",
            )
            web_out = td_path / "web-record.json"
            web_md = td_path / "web-comment.md"
            done_web = subprocess.run(
                [
                    sys.executable, "-I", str(SCRIPT), "from-warm-web",
                    "--report", str(report_path),
                    "--repo", "manaflow-ai/cmux",
                    "--pr", "87524",
                    "--head", HEAD,
                    "--max-pixel-diff-pct", "0.0",
                    "--out", str(web_out),
                    "--markdown-out", str(web_md),
                    "--quiet",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done_web.returncode, 0, done_web.stderr)
            web_rec = json.loads(web_out.read_text(encoding="utf-8"))
            self.assertEqual(web_rec["verdict"], "pass")
            self.assertEqual(web_rec["math_proof"]["runner"], "warm-web-daemon")
            self.assertEqual(upm.parse_markdown_record(web_md.read_text(encoding="utf-8")), web_rec)

            # 2. from-swift-test --input CLI (JSONL + renders + contact sheet)
            jsonl_path = td_path / "swift-proof.jsonl"
            jsonl_path.write_text(
                "\n".join([
                    json.dumps({"kind": "assertion", "name": "plus_button_hover_shift", "op": "<=", "actual": 0.0, "expected": 0.0, "unit": "pt"}),
                    json.dumps({"kind": "assertion", "name": "web_theme_bootstrapped", "op": "==", "actual": True, "expected": True, "unit": ""}),
                    json.dumps({"kind": "render", "name": "rest", "path": str(png1), "width": 160, "height": 40}),
                    json.dumps({"kind": "render", "name": "hover", "path": str(png2), "width": 160, "height": 40}),
                ]) + "\n",
                encoding="utf-8",
            )
            swift_out = td_path / "swift-record.json"
            swift_md = td_path / "swift-comment.md"
            sheet_path = td_path / "contact-sheet.png"
            done_swift = subprocess.run(
                [
                    sys.executable, "-I", str(SCRIPT), "from-swift-test",
                    "--input", str(jsonl_path),
                    "--repo", "manaflow-ai/cmux",
                    "--pr", "87190",
                    "--head", HEAD,
                    "--duration-s", "1.4",
                    "--contact-sheet", str(sheet_path),
                    "--out", str(swift_out),
                    "--markdown-out", str(swift_md),
                    "--quiet",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done_swift.returncode, 0, done_swift.stderr)
            swift_rec = json.loads(swift_out.read_text(encoding="utf-8"))
            self.assertEqual(swift_rec["verdict"], "pass")
            self.assertEqual(swift_rec["math_proof"]["checked"], 2)
            self.assertEqual(len(swift_rec["math_proof"]["renders"]), 3)
            self.assertTrue(sheet_path.is_file())
            self.assertEqual(upm.read_png_dimensions(sheet_path), (332, 40))
            self.assertEqual(upm.parse_markdown_record(swift_md.read_text(encoding="utf-8")), swift_rec)

            # 3. Render markdown from stdin (-)
            md_stdin = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "render-markdown", "-"],
                input=swift_out.read_text(encoding="utf-8"),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(md_stdin.returncode, 0, md_stdin.stderr)
            self.assertEqual(md_stdin.stdout, swift_md.read_text(encoding="utf-8"))

if __name__ == "__main__":
    unittest.main()
