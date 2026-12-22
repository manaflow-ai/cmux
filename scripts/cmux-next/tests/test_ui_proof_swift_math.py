#!/usr/bin/env python3
"""Unit + end-to-end tests for Swift Tier 0/1 math-proof & offscreen-render CI wiring."""
from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

import yaml

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parents[1]
CI_DIR = REPO_ROOT / "scripts" / "ci"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "cmux-next-hot-verify.yml"
SCHEMA = REPO_ROOT / "ci" / "proof-record" / "schema.json"

for p in (SCRIPTS_DIR, CI_DIR):
    if str(p) not in sys.path:
        sys.path.insert(0, str(p))

import proof_record  # noqa: E402
import ui_proof_math as upm  # noqa: E402
import ui_proof_swift_math as usm  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _load_hot_verify_ci():
    spec = importlib.util.spec_from_file_location("hot_verify_ci_sm", SCRIPTS_DIR / "hot-verify-ci.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_png(width: int, height: int, rgba: tuple[int, int, int, int] = (20, 40, 80, 255)) -> bytes:
    row = bytes([0]) + bytes(rgba) * width
    raw = row * height

    def _chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", width, height, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", zlib.compress(raw, 6)) + _chunk(b"IEND", b"")


FAKE_SWIFT_BIN = r'''#!/usr/bin/env python3
import json, os, struct, sys, zlib
from pathlib import Path

args = sys.argv[1:]
if len(args) >= 2 and args[0] == "test" and "--help" in args:
    print("USAGE: swift test [--build-system swiftbuild] [--test-product NAME] [--filter PATTERN]")
    sys.exit(0)

mode = os.environ.get("FAKE_SWIFT_MODE", "pass")
filt = ""
for i, a in enumerate(args):
    if a == "--filter" and i + 1 < len(args):
        filt = args[i + 1]

def make_png(w, h):
    row = b"\x00" + bytes((30, 120, 220, 255)) * w
    raw = row * h
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body) & 0xFFFFFFFF)
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", zlib.compress(raw, 6)) + chunk(b"IEND", b"")

jsonl_out = os.environ.get("CMUX_MATH_PROOF_OUT")
renders_dir = os.environ.get("CMUX_MATH_PROOF_RENDERS_DIR")
offscreen_dir = os.environ.get("CMUX_OFFSCREEN_PROOF_DIR")

if "OffscreenViewRenderProofTests" in filt and offscreen_dir:
    odir = Path(offscreen_dir)
    odir.mkdir(parents=True, exist_ok=True)
    png_path = odir / "tabbar-plus-hover-dark.png"
    png_path.write_bytes(make_png(120, 32))
    contact_path = odir / "tabbar-plus-contact-dark.png"
    contact_path.write_bytes(make_png(364, 32))
    drift_actual = "0.000" if mode == "pass" else "3.500"
    manifest = {
        "schema": "cmux.math_proof.v1",
        "suite": "OffscreenViewRenderProofTests.tabBarPlusHover",
        "generatedAt": "2026-12-22T00:00:00Z",
        "assertions": [
            {"name": "dark.plus_frame_drift", "passed": mode == "pass", "expected": "0.0", "actual": drift_actual, "unit": "pt"},
            {"name": "dark.left_of_plus_changed_px", "passed": True, "expected": "0", "actual": "0", "unit": "px"},
            {"name": "dark.chevron_diff_min_x", "passed": True, "expected": ">=234.5", "actual": "238.0", "unit": "pt"},
        ],
        "renders": [
            {
                "label": "tabbar-plus-hover",
                "appearance": "dark",
                "path": str(png_path),
                "widthPx": 120,
                "heightPx": 32,
                "scale": 2.0,
                "inkRatio": 0.12,
                "nonEmptyPixels": 460,
            }
        ],
    }
    (odir / "tabbar-plus-hover.manifest.json").write_text(json.dumps(manifest), encoding="utf-8")
elif "crowdedInnerPaneHoverRevealsChevronWithoutShiftingPlus" in filt and jsonl_out:
    lines = [
        json.dumps({"kind": "assertion", "name": "plus_button_hover_shift_compact", "op": "<=", "actual": 0.0 if mode == "pass" else 2.0, "expected": 0.0, "unit": "pt", "source": filt}),
        json.dumps({"kind": "assertion", "name": "plus_chevron_separation_compact", "op": ">=", "actual": 3.0, "expected": 2.0, "unit": "pt", "source": filt}),
    ]
    if renders_dir:
        rdir = Path(renders_dir)
        rdir.mkdir(parents=True, exist_ok=True)
        rp = rdir / "plus-button-hover-compact.png"
        rp.write_bytes(make_png(100, 28))
        lines.append(json.dumps({"kind": "render", "name": "plus-button-hover-compact", "path": str(rp), "width": 100, "height": 28}))
    Path(jsonl_out).write_text("\n".join(lines) + "\n", encoding="utf-8")
elif "WebFontSmoothingTests" in filt and jsonl_out:
    lines = [
        json.dumps({"kind": "assertion", "name": "web_theme_bootstrapped", "op": "==", "actual": True, "expected": True, "unit": "", "source": filt}),
        json.dumps({"kind": "assertion", "name": "web_theme_style_tag_count", "op": "==", "actual": 1 if mode == "pass" else 2, "expected": 1, "unit": "nodes", "source": filt}),
    ]
    Path(jsonl_out).write_text("\n".join(lines) + "\n", encoding="utf-8")

sys.exit(0 if mode == "pass" else 1)
'''


class TestSchemaAndOffscreenManifest(unittest.TestCase):
    def test_proof_record_schema_supports_math_proof(self) -> None:
        doc = json.loads(SCHEMA.read_text(encoding="utf-8"))
        self.assertIn("math-proof", doc["properties"]["suite"]["enum"])
        mp = doc["properties"]["math_proof"]
        self.assertEqual(mp["type"], "object")
        self.assertEqual(set(mp["required"]), {"passed", "checked", "failed", "assertions"})
        self.assertEqual(mp["properties"]["schema_version"], {"const": 1})
        self.assertIn("renders", mp["properties"])

    def test_parse_offscreen_proof_manifest_evaluates_bounds_strictly(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            img = root / "shot.png"
            img.write_bytes(_make_png(80, 40))
            manifest = root / "appkit.manifest.json"
            manifest.write_text(
                json.dumps({
                    "schema": "cmux.math_proof.v1",
                    "suite": "OffscreenViewRenderProofTests.appKitChrome",
                    "assertions": [
                        {"name": "light.plus_frame_drift", "passed": True, "expected": "0.0", "actual": "0.000", "unit": "pt"},
                        {"name": "light.chevron_diff_min_x", "passed": True, "expected": ">=234.5", "actual": "238.0", "unit": "pt"},
                        {"name": "agent_tag.non_empty_px", "passed": True, "expected": ">500", "actual": "1240", "unit": "px"},
                    ],
                    "renders": [
                        {"label": "appkit-pane-toolbar", "appearance": "light", "path": "shot.png", "widthPx": 80, "heightPx": 40},
                    ],
                }),
                encoding="utf-8",
            )
            specs, renders = upm.parse_offscreen_proof_manifest(manifest)
            ev = upm.evaluate_assertions(specs)
            self.assertTrue(ev["passed"])
            self.assertEqual(ev["checked"], 3)
            self.assertEqual(ev["failed"], 0)
            self.assertEqual(len(renders), 1)
            self.assertEqual(renders[0]["name"], "appkit-pane-toolbar-light")
            self.assertEqual(renders[0]["width"], 80)

            # Violated numeric bound fails closed even if manifest falsely says passed=True.
            bad_specs, _ = upm.parse_offscreen_proof_manifest({
                "suite": "s",
                "assertions": [
                    {"name": "drift", "passed": True, "expected": "0.0", "actual": "1.5", "unit": "pt"},
                ],
                "renders": [],
            })
            bad_ev = upm.evaluate_assertions(bad_specs)
            self.assertFalse(bad_ev["passed"])
            self.assertEqual(bad_ev["failed"], 1)


class TestSwiftMathEligibility(unittest.TestCase):
    def test_covered_tabstrip_and_pane_toolbar_is_eligible(self) -> None:
        route = usm.evaluate_swift_math_eligibility(
            [
                "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripView+Layout.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/PaneToolbarView.swift",
                "Packages/macOS/CmuxNext/Tests/CmuxNextTabsTests/PaneToolbarNarrowPaneTests.swift",
                "docs/notes.md",
            ],
            hot_verify_layers="app",
        )
        self.assertTrue(route["eligible"], route["reason"])
        self.assertEqual(route["backend"], usm.SWIFT_MATH_BACKEND)
        self.assertEqual(route["probes"], ["tabs-toolbar-offscreen-math"])
        self.assertEqual(route["uncovered_files"], [])

    def test_covered_web_theme_is_eligible(self) -> None:
        route = usm.evaluate_swift_math_eligibility(
            [
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme+SeeThroughPage.swift",
            ],
            hot_verify_layers="app",
        )
        self.assertTrue(route["eligible"], route["reason"])
        self.assertEqual(route["probes"], ["web-theme-font-smoothing-math"])

    def test_both_probes_selected_when_both_surfaces_touched(self) -> None:
        route = usm.evaluate_swift_math_eligibility(
            [
                "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Windows/WebTheme.swift",
            ],
            hot_verify_layers="app",
        )
        self.assertTrue(route["eligible"])
        self.assertEqual(route["probes"], ["tabs-toolbar-offscreen-math", "web-theme-font-smoothing-math"])

    def test_uncovered_swift_visual_file_falls_back_to_display(self) -> None:
        route = usm.evaluate_swift_math_eligibility(
            [
                "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarView.swift",
            ],
            hot_verify_layers="app",
        )
        self.assertFalse(route["eligible"])
        self.assertEqual(route["backend"], usm.NATIVE_BACKEND)
        self.assertEqual(route["uncovered_files"], ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarView.swift"])

    def test_new_visible_ui_requires_display_unless_declared_not_new(self) -> None:
        files = ["Packages/macOS/CmuxNext/Sources/CmuxNextTabs/TabStripView+Extra.swift"]
        blocked = usm.evaluate_swift_math_eligibility(files, added_files=files, hot_verify_layers="app")
        self.assertFalse(blocked["eligible"])
        self.assertIn("new visible UI", blocked["reason"])

        allowed = usm.evaluate_swift_math_eligibility(
            files,
            added_files=files,
            hot_verify_layers="app",
            pr_body="Visible-UI: none (extracted helper extension)",
        )
        self.assertTrue(allowed["eligible"], allowed["reason"])

    def test_overrides_and_mixed_layers_fall_back(self) -> None:
        f = ["Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift"]
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, force_display=True)["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, proof_backend="display")["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, pr_labels=["ui-proof:display"])["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, pr_body="UI-Proof-Backend: display")["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, hot_verify_layers="app,web")["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, kind="merge")["eligible"])
        self.assertFalse(usm.evaluate_swift_math_eligibility(f, pr_body="Visual: none (refactor)")["eligible"])
        self.assertFalse(
            usm.evaluate_swift_math_eligibility(f + ["webviews/src/App.tsx"], hot_verify_layers="app")["eligible"]
        )

    def test_cli_plan_swift_math_pr_files_json_github_output(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            pf = Path(td) / "files.json"
            pf.write_text(
                json.dumps([
                    {"filename": "Packages/macOS/CmuxNext/Sources/CmuxNextTabs/NewTabChooserInPlus.swift", "status": "modified"},
                    {"filename": "Packages/macOS/CmuxNext/Tests/CmuxNextTabsTests/OffscreenViewRenderProofTests.swift", "status": "modified"},
                ]),
                encoding="utf-8",
            )
            done = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "ui_proof_swift_math.py"),
                    "plan-swift-math",
                    "--pr-files-json",
                    str(pf),
                    "--layers",
                    "app",
                    "--github-output",
                ],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertIn("swift_math_eligible=true\n", done.stdout)
            self.assertIn("swift_math_probes=tabs-toolbar-offscreen-math\n", done.stdout)
            self.assertIn("proof_backend=swift-math-proof\n", done.stdout)


class TestSwiftMathEndToEnd(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.hv_ci = _load_hot_verify_ci()

    def _make_fake_swift(self, directory: Path) -> Path:
        p = directory / "fake-swift"
        p.write_text(FAKE_SWIFT_BIN, encoding="utf-8")
        p.chmod(p.stat().st_mode | stat.S_IXUSR)
        return p

    def test_passing_run_stages_renders_and_builds_math_proof_record(self) -> None:
        head = "a" * 40
        base = "b" * 40
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_swift = self._make_fake_swift(root)
            out_dir = root / "out"
            out_tar = root / "out.tar"
            env = {**os.environ, "FAKE_SWIFT_MODE": "pass"}
            done = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "ui_proof_swift_math.py"),
                    "run",
                    "--probes",
                    "tabs-toolbar-offscreen-math,web-theme-font-smoothing-math",
                    "--package-path",
                    str(root),
                    "--out",
                    str(out_dir),
                    "--out-tar",
                    str(out_tar),
                    "--pr",
                    "9001",
                    "--repo",
                    "manaflow-ai/cmux",
                    "--head",
                    head,
                    "--base",
                    base,
                    "--swift-bin",
                    str(fake_swift),
                ],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertTrue(out_tar.is_file() and out_tar.stat().st_size > 0)
            self.assertTrue((out_dir / "math-proof.json").is_file())

            # Unpack + stage + render via hot-verify-ci.py (privileged publish path).
            unpacked = self.hv_ci.unpack(out_tar, root / "unpacked")
            stage_res = self.hv_ci.stage(
                unpacked,
                pr=9001,
                head=head,
                staging=root / "hv" / "media",
                text_path=root / "hv" / "text" / "hv-text.txt",
            )
            self.assertFalse(stage_res["needs_build"])
            self.assertEqual(stage_res["withheld"], [])
            self.assertGreaterEqual(len(stage_res["staged"]), 2)

            comment = self.hv_ci.render(
                unpacked,
                pr=9001,
                head=head,
                repo="manaflow-ai/cmux",
                uploaded=self.hv_ci.uploaded_names(stage_res),
            )
            self.assertIn("First look: app (swift-math-proof)", comment)
            self.assertIn("7/7 invariants passed", comment)

            # Build and validate the trusted `math-proof` cmux-proof-record.
            record, rendered = usm.build_swift_math_record(
                unpacked,
                repo="manaflow-ai/cmux",
                pr=9001,
                head=head,
                base_sha=base,
                pushed_at=1700000000.0,
                now=1700000012.0,
            )
            probs = proof_record.problems(record)
            if "math-proof" not in proof_record.SUITES:
                probs = [p for p in probs if not p.startswith("suite is not one of ")]
            self.assertEqual(probs, [])
            self.assertEqual(record["suite"], "math-proof")
            self.assertEqual(record["verdict"], "pass")
            mp = record["math_proof"]
            self.assertTrue(mp["passed"])
            self.assertEqual(mp["checked"], 7)
            self.assertEqual(mp["failed"], 0)
            names = {a["name"] for a in mp["assertions"]}
            self.assertTrue({
                "dark.plus_frame_drift",
                "dark.left_of_plus_changed_px",
                "dark.chevron_diff_min_x",
                "plus_button_hover_shift_compact",
                "web_theme_bootstrapped",
            }.issubset(names))
            self.assertGreaterEqual(len(mp["renders"]), 2)
            self.assertEqual(upm.parse_markdown_record(rendered), record)
            if "math-proof" in proof_record.SUITES:
                self.assertEqual(proof_record.parse(rendered), record)
            self.assertIn("| Assertion | Actual | Bound | Status |", rendered)

    def test_failing_swift_probe_posts_honest_failing_record(self) -> None:
        head = "c" * 40
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            fake_swift = self._make_fake_swift(root)
            out_dir = root / "out"
            out_tar = root / "out.tar"
            env = {**os.environ, "FAKE_SWIFT_MODE": "fail"}
            done = subprocess.run(
                [
                    sys.executable,
                    str(SCRIPTS_DIR / "ui_proof_swift_math.py"),
                    "run",
                    "--probes",
                    "tabs-toolbar-offscreen-math",
                    "--package-path",
                    str(root),
                    "--out",
                    str(out_dir),
                    "--out-tar",
                    str(out_tar),
                    "--pr",
                    "9002",
                    "--repo",
                    "manaflow-ai/cmux",
                    "--head",
                    head,
                    "--swift-bin",
                    str(fake_swift),
                ],
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
            self.assertTrue(out_tar.is_file())
            record, rendered = usm.build_swift_math_record(
                out_dir, repo="manaflow-ai/cmux", pr=9002, head=head
            )
            self.assertEqual(record["verdict"], "fail")
            self.assertFalse(record["math_proof"]["passed"])
            self.assertGreaterEqual(record["math_proof"]["failed"], 2)
            self.assertIn("FAIL", rendered)

    def test_missing_swift_binary_triggers_infra_fallback_without_tar(self) -> None:
        head = "d" * 40
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            out_dir = root / "out"
            out_tar = root / "out.tar"
            res = usm.run_swift_math_probes(
                probe_names=["web-theme-font-smoothing-math"],
                out_dir=out_dir,
                repo="manaflow-ai/cmux",
                pr=9003,
                head_sha=head,
                package_path=root,
                out_tar=out_tar,
                swift_bin=str(root / "nonexistent-swift"),
            )
            self.assertTrue(res["infra_fallback"])
            self.assertFalse(out_tar.exists())


class TestHotVerifySwiftMathWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.raw = WORKFLOW.read_text(encoding="utf-8")
        cls.doc = yaml.load(cls.raw, Loader=_YAML_SAFE_LOADER)
        cls.jobs = cls.doc["jobs"]

    def test_workflow_routes_and_guards_swift_math(self) -> None:
        self.assertIn("swift_math", self.jobs["target"]["outputs"])
        self.assertIn("swift_math_probes", self.jobs["target"]["outputs"])
        self.assertIn("needs.target.outputs.swift_math != 'true'", self.jobs["request"]["if"])

        cap = self.jobs["capture-swift-math"]
        self.assertNotIn("environment", cap)
        self.assertEqual(cap["permissions"], {"contents": "read"})
        self.assertNotIn("secrets.", yaml.safe_dump(cap))
        self.assertIn("needs.target.outputs.swift_math == 'true'", cap["if"])
        self.assertIn("'cmux-mac'", cap["runs-on"])

        pub = self.jobs["publish"]
        self.assertEqual(pub["needs"], ["target", "capture-web-daemon", "capture-swift-math"])
        self.assertIn("needs.target.outputs.swift_math == 'true'", pub["if"])
        steps = {s.get("name"): s for s in pub["steps"]}
        self.assertIn("Download Swift math-proof artifact", steps)
        self.assertIn("ui_proof_swift_math.py record", steps["Post the proof record"]["run"])
        self.assertIn("SWIFT_MATH", steps["Dispatch one more look"]["run"])

    def test_capture_swift_math_shell_steps_pass_bash_n(self) -> None:
        if not shutil.which("bash"):
            self.skipTest("bash not installed")
        expr_re = re.compile(r"\$\{\{.*?\}\}", re.S)
        for step in self.jobs["capture-swift-math"]["steps"]:
            script = step.get("run")
            if not isinstance(script, str) or not script.strip():
                continue
            sanitized = expr_re.sub("PLACEHOLDER", script)
            done = subprocess.run(["bash", "-n"], input=sanitized, text=True, capture_output=True, check=False, timeout=30)
            self.assertEqual(done.returncode, 0, f"{step.get('name')} bash -n failed: {done.stderr}")


if __name__ == "__main__":
    unittest.main()
