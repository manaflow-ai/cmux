#!/usr/bin/env python3
"""Unit tests for scripts/cmux-next/proof_relevance.py, specificity-aware flow selection, and proof coverage wiring."""

from __future__ import annotations

import importlib.util
import json
import struct
import subprocess
import sys
import tempfile
import functools
import multiprocessing
import os
import threading
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))

import look_flow  # noqa: E402
import proof_record  # noqa: E402
import proof_relevance  # noqa: E402
import ui_proof_verdict  # noqa: E402


def _load(name: str, path: Path):
    cached = sys.modules.get(name)
    if cached is not None:
        return cached
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


def _png(
    path: Path,
    rgb: tuple[int, int, int],
    w: int = 4,
    h: int = 4,
    *,
    level: int = 6,
    extra_text: bytes | None = None,
) -> None:
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))

    def chunk(kind: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)

    text_chunk = chunk(b"tEXt", extra_text) if extra_text else b""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + text_chunk
        + chunk(b"IDAT", zlib.compress(raw, level))
        + chunk(b"IEND", b"")
    )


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
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


_FORK_RESULTS = {}
_FORK_CLASSES = {}


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(classes, max_workers: int = 8):
    items = []
    cls_map = {}
    for cls in classes:
        cls_map[cls.__name__] = cls
        for name, val in sorted(cls.__dict__.items()):
            if getattr(val, "_is_fork_case", False):
                items.append((cls.__name__, name))
    if not items:
        return {}
    prev_classes = dict(_FORK_CLASSES)
    _FORK_CLASSES.update(cls_map)
    try:
        workers = min(_usable_cpus(), len(items), max_workers)
        if (
            workers >= 2
            and threading.active_count() == 1
            and getattr(sys.modules.get(__name__), "_run_fork_case", None) is _run_fork_case
        ):
            try:
                ctx = multiprocessing.get_context("fork")
                pool = ctx.Pool(processes=workers)
                try:
                    out = pool.map(_run_fork_case, items)
                    pool.close()
                    pool.join()
                except BaseException:
                    pool.terminate()
                    pool.join()
                    raise
                return dict(out)
            except (OSError, ValueError):
                pass
        return dict(_run_fork_case(item) for item in items)
    finally:
        _FORK_CLASSES.clear()
        _FORK_CLASSES.update(prev_classes)


def setUpModule() -> None:
    _FORK_RESULTS.update(_run_cases_in_fork_pool(
        [GalleryDiscoveryTests, FlowSpecificityAndSpeedTests, ProofRelevanceAnalysisTests, IntegrationTests],
        max_workers=8,
    ))


class GalleryDiscoveryTests(unittest.TestCase):
    @_fork_case
    def test_synthetic_direct_transitive_page_and_stem_galleries(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            conv = repo / "webviews/src/chat/conversation"
            page = repo / "webviews/src/pages/markdown"
            conv.mkdir(parents=True)
            page.mkdir(parents=True)

            (conv / "Widget.css").write_text(".w { color: red; }\n")
            (conv / "Widget.tsx").write_text('import "./Widget.css";\nexport const Widget = () => null;\n')
            (conv / "Wrapper.tsx").write_text('import { Widget } from "./Widget";\nexport const Wrapper = () => Widget;\n')
            (conv / "App.tsx").write_text('import { Widget } from "./Widget";\nexport const App = () => Widget;\n')
            (conv / "Widget.gallery.tsx").write_text('import { Widget } from "./Widget";\nexport default Widget;\n')
            (conv / "Wrapper.gallery.tsx").write_text('import { Wrapper } from "./Wrapper";\nexport default Wrapper;\n')
            (conv / "AppShell.gallery.tsx").write_text('import { App } from "./App";\nexport default App;\n')
            (page / "MarkdownPage.tsx").write_text("export const MarkdownPage = () => null;\n")
            (page / "markdown.gallery.ts").write_text("export default {};\n")
            (page / "extraRecipes.gallery.ts").write_text("export default {};\n")

            # Direct import ranks ahead of transitive import; App.tsx mega-barrel is skipped.
            hits = proof_relevance.discover_galleries(
                ["webviews/src/chat/conversation/Widget.tsx"], repo_root=repo
            )
            paths = [h["path"] for h in hits]
            self.assertEqual(paths[0], "webviews/src/chat/conversation/Widget.gallery.tsx")
            self.assertEqual(hits[0]["tier"], 0)
            self.assertEqual(hits[0]["reason"], "direct-import")
            self.assertIn("webviews/src/chat/conversation/Wrapper.gallery.tsx", paths)
            self.assertNotIn("webviews/src/chat/conversation/AppShell.gallery.tsx", paths)

            # CSS file resolves 1-hop through Widget.tsx -> Widget.gallery.tsx.
            css_hits = proof_relevance.discover_galleries(
                ["webviews/src/chat/conversation/Widget.css"], repo_root=repo
            )
            self.assertEqual(css_hits[0]["path"], "webviews/src/chat/conversation/Widget.gallery.tsx")

            # Page gallery ranks markdown.gallery.ts ahead of other page galleries.
            md_hits = proof_relevance.discover_galleries(
                ["webviews/src/pages/markdown/MarkdownPage.tsx"], repo_root=repo
            )
            self.assertEqual(md_hits[0]["path"], "webviews/src/pages/markdown/markdown.gallery.ts")
            self.assertEqual(md_hits[0]["tier"], 2)

    @_fork_case
    def test_real_repo_components_map_to_dedicated_galleries(self) -> None:
        cases = [
            (
                "webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx",
                "webviews/src/agent-session/acpmux/conversation/NextStepCard.gallery.tsx",
            ),
            (
                "webviews/src/agent-session/acpmux/conversation/DiagramBlock.tsx",
                "webviews/src/agent-session/acpmux/conversation/CodeBlockDiagram.gallery.tsx",
            ),
            (
                "webviews/src/pages/markdown/MarkdownPage.tsx",
                "webviews/src/pages/markdown/markdown.gallery.ts",
            ),
        ]
        for changed_file, expected_gallery in cases:
            with self.subTest(changed_file=changed_file):
                hits = proof_relevance.discover_galleries([changed_file], repo_root=ROOT)
                self.assertIn(expected_gallery, [h["path"] for h in hits], hits)

    @_fork_case
    def test_sparse_checkout_without_webviews_returns_empty(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            self.assertEqual(
                proof_relevance.discover_galleries(
                    ["webviews/src/pages/markdown/MarkdownPage.tsx"], repo_root=Path(tmp)
                ),
                [],
            )


class FlowSpecificityAndSpeedTests(unittest.TestCase):
    @_fork_case
    def test_exact_path_beats_broad_recursive_glob_regardless_of_name(self) -> None:
        flows = [
            {"name": "aa-broad", "paths": ["webviews/src/chat/**"]},
            {"name": "zz-exact", "paths": ["webviews/src/chat/NextStepCard.tsx"]},
        ]
        picked, matched = look_flow.select(flows, ["webviews/src/chat/NextStepCard.tsx"])
        self.assertEqual(picked["name"], "zz-exact")
        self.assertEqual(matched, ["webviews/src/chat/NextStepCard.tsx"])

    @_fork_case
    def test_deeper_recursive_glob_beats_shallower_on_equal_match_count(self) -> None:
        flows = [
            {"name": "aa-shallow", "paths": ["webviews/**"]},
            {"name": "zz-deep", "paths": ["webviews/src/chat/composer/**"]},
        ]
        picked, _ = look_flow.select(flows, ["webviews/src/chat/composer/Box.tsx"])
        self.assertEqual(picked["name"], "zz-deep")

    @_fork_case
    def test_unrelated_components_not_hijacked_by_transcript_streaming(self) -> None:
        flows = look_flow.load_flows()
        for path in (
            "webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx",
            "webviews/src/agent-session/acpmux/conversation/DiagramBlock.tsx",
            "webviews/src/agent-session/acpmux/transcript/RowFrame.tsx",
            "webviews/src/pages/markdown/MarkdownPage.tsx",
        ):
            with self.subTest(path=path):
                flow, _ = look_flow.select(flows, [path])
                self.assertIsNone(flow, f"{path} should not be hijacked by {flow and flow['name']}")
                plan = proof_relevance.plan_targets([path], repo_root=ROOT)
                self.assertEqual(plan["recommended_mode"], "gallery", plan)
                self.assertTrue(plan["galleries"], plan)

    @_fork_case
    def test_transcript_streaming_still_selected_for_streaming_files_and_is_bounded(self) -> None:
        flows = look_flow.load_flows()
        for path in (
            "webviews/src/agent-session/acpmux/conversation/TurnRows.tsx",
            "webviews/src/agent-session/acpmux/conversation/transcriptHeights.ts",
            "webviews/src/agent-session/acpmux/model.ts",
        ):
            flow, _ = look_flow.select(flows, [path])
            self.assertIsNotNone(flow)
            self.assertEqual(flow["name"], "transcript-streaming")

        ts = next(f for f in flows if f["name"] == "transcript-streaming")
        self.assertEqual(look_flow.problems(ts), [])
        total_wait = sum(float(s.get("wait", 0)) for s in ts["steps"] if isinstance(s, dict))
        self.assertLessEqual(total_wait, 12.0, "streaming waits per pass should stay fast")


class ProofRelevanceAnalysisTests(unittest.TestCase):
    @_fork_case
    def test_targeted_flow_with_changed_captures(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"]},
            "flow": {
                "name": "stop-and-send",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"],
                "steps_source": "look-flows/stop-and-send.json",
            },
            "route": {"id": None, "arrived": False},
        }
        captures = [
            {"name": "after/light.png", "verdict": "changed", "diff_ratio": 0.04},
            {"name": "after/dark.png", "verdict": "changed", "diff_ratio": 0.05},
        ]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "targeted")
        self.assertEqual(cov["mode"], "flow")
        self.assertEqual(cov["matched_surfaces"], ["flow:stop-and-send"])
        self.assertEqual(cov["uncovered_files"], [])
        self.assertNotIn("unchanged-generic-smoke", cov["flags"])
        md = proof_relevance.format_coverage_markdown(cov)
        self.assertIn("`targeted`", md)
        self.assertIn("stop-and-send", md)

    @_fork_case
    def test_unchanged_generic_smoke_on_generic_walk_with_dedicated_gallery(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"]},
            "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
            "route": {"id": "look-start", "matched_paths": [], "arrived": True},
        }
        captures = [
            {"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0},
            {"name": "after/dark.png", "verdict": "same", "diff_ratio": 0.0},
        ]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "unchanged-generic-smoke")
        self.assertIn("unchanged-generic-smoke", cov["flags"])
        self.assertIn("dedicated-gallery-available", cov["flags"])
        self.assertIn("webviews/src/pages/markdown/markdown.gallery.ts", cov["suggested_galleries"])
        md = proof_relevance.format_coverage_markdown(cov)
        self.assertIn("**unchanged-generic-smoke**", md)
        self.assertIn("markdown.gallery.ts", md)

    @_fork_case
    def test_unchanged_generic_smoke_when_unrelated_flow_ran_on_next_step_card(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"]},
            "flow": {
                "name": "transcript-streaming",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"],
                "steps_source": "look-flows/transcript-streaming.json",
            },
            "route": {"id": None, "arrived": False},
        }
        captures = [
            {"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0},
            {"name": "after/dark.png", "verdict": "same", "diff_ratio": 0.0},
        ]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "unchanged-generic-smoke")
        self.assertEqual(cov["covered_files"], [])
        self.assertEqual(cov["uncovered_files"], ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"])
        self.assertIn("webviews/src/agent-session/acpmux/conversation/NextStepCard.gallery.tsx", cov["suggested_galleries"])

    @_fork_case
    def test_coarse_route_unchanged_with_dedicated_gallery_flags_smoke(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/agent-session/acpmux/transcript/RowFrame.tsx"]},
            "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
            "route": {
                "id": "agent-chat",
                "matched_paths": ["webviews/src/agent-session/acpmux/transcript/RowFrame.tsx"],
                "arrived": True,
            },
        }
        captures = [
            {"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0},
            {"name": "after/dark.png", "verdict": "same", "diff_ratio": 0.0},
        ]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "unchanged-generic-smoke")
        self.assertIn("coarse-route-unchanged", cov["flags"])

    @_fork_case
    def test_specific_route_arrived_unchanged_is_targeted_not_generic_smoke(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/pages/settings/AppearanceSection.tsx"]},
            "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
            "route": {
                "id": "settings/appearance",
                "matched_paths": ["webviews/src/pages/settings/AppearanceSection.tsx"],
                "arrived": True,
            },
        }
        captures = [
            {"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0},
            {"name": "after/dark.png", "verdict": "same", "diff_ratio": 0.0},
        ]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "targeted")
        self.assertIn("captures-unchanged", cov["flags"])
        self.assertNotIn("unchanged-generic-smoke", cov["flags"])

    @_fork_case
    def test_partial_coverage_lists_uncovered_and_suggested_galleries(self) -> None:
        receipt = {
            "plan": {
                "changed": [
                    "webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx",
                    "webviews/src/pages/markdown/MarkdownPage.tsx",
                ]
            },
            "flow": {
                "name": "stop-and-send",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"],
                "steps_source": "look-flows/stop-and-send.json",
            },
            "route": {"id": None, "arrived": False},
        }
        captures = [{"name": "after/light.png", "verdict": "changed", "diff_ratio": 0.1}]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "partial")
        self.assertEqual(cov["covered_files"], ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"])
        self.assertEqual(cov["uncovered_files"], ["webviews/src/pages/markdown/MarkdownPage.tsx"])
        self.assertIn("webviews/src/pages/markdown/markdown.gallery.ts", cov["suggested_galleries"])

    @_fork_case
    def test_sparse_checkout_reads_preplanned_galleries_from_receipt(self) -> None:
        receipt = {
            "plan": {
                "changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"],
                "galleries": ["webviews/src/pages/markdown/markdown.gallery.ts"],
            },
            "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
            "route": {"id": "look-start", "matched_paths": [], "arrived": True},
        }
        captures = [{"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0}]
        with tempfile.TemporaryDirectory() as sparse:
            cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=Path(sparse))
        self.assertEqual(cov["status"], "unchanged-generic-smoke")
        self.assertEqual(cov["suggested_galleries"], ["webviews/src/pages/markdown/markdown.gallery.ts"])

    @_fork_case
    def test_non_visual_and_legacy_receipts_return_clean_neutral_statuses(self) -> None:
        non_visual = proof_relevance.analyze_proof(
            ["docs/README.md", "webviews/src/pages/markdown/MarkdownPage.disconnected.test.tsx"],
            {},
            [],
            repo_root=ROOT,
        )
        self.assertEqual(non_visual["status"], "no-visual-changes")
        self.assertEqual(proof_relevance.format_coverage_markdown(non_visual), "")

        unknown = proof_relevance.analyze_proof(None, {"plan": {"layers": ["web"]}}, [], repo_root=ROOT)
        self.assertEqual(unknown["status"], "unknown")
        self.assertEqual(proof_relevance.format_coverage_markdown(unknown), "")

    @_fork_case
    def test_state_without_declared_targets_reports_unknown_not_full_coverage(self) -> None:
        receipt = {
            "plan": {"changed": ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"]},
            "flow": {"name": "state", "matched_paths": [], "steps_source": "--state, before and after"},
            "route": {"id": None, "matched_paths": [], "arrived": False},
        }
        captures = [{"name": "after/light.png", "verdict": "changed", "diff_ratio": 0.05}]
        cov = proof_relevance.analyze_proof(None, receipt, captures, repo_root=ROOT)
        self.assertEqual(cov["status"], "unknown")
        self.assertEqual(cov["covered_files"], [])
        self.assertIn("state-targets-undeclared", cov["flags"])
        self.assertIn("`unknown`", proof_relevance.format_coverage_markdown(cov))

        # When --state declares matched_paths covering the changed visual file, it reports targeted.
        declared = {
            **receipt,
            "flow": {
                "name": "state",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"],
                "steps_source": "--state, before and after",
            },
        }
        cov_declared = proof_relevance.analyze_proof(None, declared, captures, repo_root=ROOT)
        self.assertEqual(cov_declared["status"], "targeted")
        self.assertEqual(cov_declared["matched_surfaces"], ["state:--state"])

    @_fork_case
    def test_failed_flow_does_not_claim_coverage(self) -> None:
        base_receipt = {
            "plan": {"changed": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"]},
            "route": {"id": None, "arrived": False},
        }
        # Failure reported in flow.errors
        r_err = {
            **base_receipt,
            "flow": {
                "name": "stop-and-send",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"],
                "steps_source": "look-flows/stop-and-send.json",
                "errors": ["flow after step 2: element not found"],
            },
        }
        cov_err = proof_relevance.analyze_proof(
            None, r_err, [{"name": "after/light.png", "verdict": "changed", "diff_ratio": 0.02}], repo_root=ROOT
        )
        self.assertEqual(cov_err["covered_files"], [])
        self.assertEqual(cov_err["matched_surfaces"], [])
        self.assertIn("flow-failed", cov_err["flags"])
        self.assertNotEqual(cov_err["status"], "targeted")

        # Failure reported in receipt.steps
        r_step = {
            **base_receipt,
            "flow": {
                "name": "stop-and-send",
                "matched_paths": ["webviews/src/agent-session/acpmux/conversation/PendingSteer.tsx"],
                "steps_source": "look-flows/stop-and-send.json",
                "errors": [],
            },
            "steps": [{"name": "send", "ok": False, "answer": "timed out"}],
        }
        cov_step = proof_relevance.analyze_proof(
            None, r_step, [{"name": "after/light.png", "verdict": "same", "diff_ratio": 0.0}], repo_root=ROOT
        )
        self.assertEqual(cov_step["covered_files"], [])
        self.assertIn("flow-failed", cov_step["flags"])
        self.assertEqual(cov_step["status"], "unchanged-generic-smoke")

    @_fork_case
    def test_captures_from_out_compares_pixels_not_raw_png_bytes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            # Identical pixel content encoded with different zlib levels and PNG metadata chunks.
            _png(out / "before/light.png", (120, 130, 140), level=1, extra_text=b"Comment\x00before")
            _png(out / "after/light.png", (120, 130, 140), level=9, extra_text=b"Comment\x00after-different")
            _png(out / "flow/before-card.png", (50, 60, 70), level=1)
            _png(out / "flow/after-card.png", (50, 60, 70), level=9, extra_text=b"Comment\x00meta")
            self.assertNotEqual((out / "before/light.png").read_bytes(), (out / "after/light.png").read_bytes())
            self.assertNotEqual((out / "flow/before-card.png").read_bytes(), (out / "flow/after-card.png").read_bytes())

            captures = proof_relevance._captures_from_out(out)
            by_name = {c["name"]: c for c in captures}
            self.assertEqual(by_name["after/light.png"]["verdict"], "same")
            self.assertEqual(by_name["after/light.png"]["diff_ratio"], 0.0)
            self.assertEqual(by_name["flow/after-card.png"]["verdict"], "same")
            self.assertEqual(by_name["flow/after-card.png"]["diff_ratio"], 0.0)


class IntegrationTests(unittest.TestCase):
    @_fork_case
    def test_build_record_attaches_coverage_without_breaking_pass_verdict(self) -> None:
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            # Distinct before/after light & dark frames so build_record passes under both base & ci-stable rules.
            _png(out / "before/light.png", (220, 220, 220))
            _png(out / "after/light.png", (180, 220, 220))
            _png(out / "before/dark.png", (20, 20, 20))
            _png(out / "after/dark.png", (40, 20, 20))
            (out / "receipt.json").write_text(json.dumps({
                "plan": {
                    "head": head,
                    "layers": ["web"],
                    "changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"],
                },
                "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
                "route": {"id": "look-start", "matched_paths": [], "arrived": True},
                "errors": [],
                "app": {"commit": "b" * 40},
            }))
            receipt_data = json.loads((out / "receipt.json").read_text())
            rec = ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=86737, head=head)
            self.assertEqual(rec["verdict"], "pass", "coverage is advisory and must not fail a passing proof")
            if "coverage" not in rec:
                rec["coverage"] = proof_relevance.analyze_proof(None, receipt_data, rec["captures"], rec["runs"])
            self.assertEqual(proof_record.problems(rec), [])
            self.assertEqual(rec["coverage"]["status"], "generic-fallback")
            self.assertIn("webviews/src/pages/markdown/markdown.gallery.ts", rec["coverage"]["suggested_galleries"])
            md = ui_proof_verdict.summary(rec)
            cov_line = proof_relevance.format_coverage_markdown(rec["coverage"])
            if cov_line not in md:
                md = f"{md}\n\n{cov_line}"
            self.assertIn("Proof coverage: **generic-fallback**", md)
            rendered = proof_record.render(rec, md)
            parsed = proof_record.parse(rendered)
            self.assertEqual(parsed["coverage"]["status"], "generic-fallback")

    @_fork_case
    def test_unchanged_generic_smoke_coverage_and_proof_record_roundtrip(self) -> None:
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            _png(out / "before/light.png", (220, 220, 220))
            _png(out / "after/light.png", (220, 220, 220))
            _png(out / "before/dark.png", (20, 20, 20))
            _png(out / "after/dark.png", (20, 20, 20))
            (out / "receipt.json").write_text(json.dumps({
                "plan": {
                    "head": head,
                    "layers": ["web"],
                    "changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"],
                },
                "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
                "route": {"id": "look-start", "matched_paths": [], "arrived": True},
                "errors": [],
                "app": {"commit": "b" * 40},
            }))
            receipt_data = json.loads((out / "receipt.json").read_text())
            rec = ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=86737, head=head)
            if "coverage" not in rec:
                rec["coverage"] = proof_relevance.analyze_proof(None, receipt_data, rec["captures"], rec["runs"])
            self.assertEqual(proof_record.problems(rec), [])
            self.assertEqual(rec["coverage"]["status"], "unchanged-generic-smoke")
            self.assertIn("webviews/src/pages/markdown/markdown.gallery.ts", rec["coverage"]["suggested_galleries"])
            md = ui_proof_verdict.summary(rec)
            cov_line = proof_relevance.format_coverage_markdown(rec["coverage"])
            if cov_line not in md:
                md = f"{md}\n\n{cov_line}"
            self.assertIn("Proof coverage: **unchanged-generic-smoke**", md)
            rendered = proof_record.render(rec, md)
            parsed = proof_record.parse(rendered)
            self.assertEqual(parsed["coverage"]["status"], "unchanged-generic-smoke")

    @_fork_case
    def test_legacy_receipt_without_changed_keeps_record_and_summary_unchanged(self) -> None:
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            _png(out / "before/light.png", (10, 10, 10))
            _png(out / "after/light.png", (200, 10, 10))
            (out / "receipt.json").write_text(json.dumps({
                "plan": {"head": head, "layers": ["web"]},
                "errors": [],
                "app": {"commit": "b" * 40},
            }))
            rec = ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=1, head=head)
            self.assertNotIn("coverage", rec)
            self.assertNotIn("Proof coverage:", ui_proof_verdict.summary(rec))

    @_fork_case
    def test_hot_verify_planned_galleries_and_cli(self) -> None:
        hv = _load("hot_verify", ROOT / "scripts/cmux-next/hot-verify.py")
        galleries = hv.planned_galleries(ROOT, ["webviews/src/agent-session/acpmux/conversation/NextStepCard.tsx"])
        self.assertIn("webviews/src/agent-session/acpmux/conversation/NextStepCard.gallery.tsx", galleries)
        self.assertLess(hv.REPAINT_FLOW_WEB, hv.REPAINT_WEB)

        done = subprocess.run(
            [
                sys.executable,
                str(ROOT / "scripts/cmux-next/proof_relevance.py"),
                "plan",
                "--json",
                "webviews/src/pages/markdown/MarkdownPage.tsx",
            ],
            capture_output=True,
            text=True,
            check=True,
        )
        payload = json.loads(done.stdout)
        self.assertEqual(payload["recommended_mode"], "gallery")
        self.assertEqual(payload["galleries"][0]["path"], "webviews/src/pages/markdown/markdown.gallery.ts")

    @_fork_case
    def test_hot_verify_ci_render_includes_proof_coverage_when_changed_recorded(self) -> None:
        hv_ci = _load("hot_verify_ci", ROOT / "scripts/cmux-next/hot-verify-ci.py")
        head = "a" * 40
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            _png(out / "before/light.png", (10, 10, 10))
            _png(out / "after/light.png", (10, 10, 10))
            (out / "receipt.json").write_text(json.dumps({
                "marker": f"<!-- cmux-hot-verify sha={head} app=1234567890ab layers=web source=pr -->",
                "plan": {
                    "head": head,
                    "layers": ["web"],
                    "changed": ["webviews/src/pages/markdown/MarkdownPage.tsx"],
                },
                "flow": {"name": None, "matched_paths": [], "steps_source": "generic walk"},
                "route": {"id": "look-start", "matched_paths": [], "arrived": True},
                "app": {"commit": "b" * 40, "version": "1.0"},
                "phases": {"total": 12.3},
                "errors": [],
            }))
            rendered = hv_ci.render(out, pr=86737, head=head)
            self.assertIn("Proof coverage: **unchanged-generic-smoke**", rendered)
            self.assertIn("markdown.gallery.ts", rendered)


if __name__ == "__main__":
    unittest.main()
