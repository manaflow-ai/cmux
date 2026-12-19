#!/usr/bin/env python3
"""Unit and real-PR replay tests for Host-World scenario-driven PR UI-proof selection and fixture loading."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]
REPO_ROOT = SCRIPTS_DIR.parents[1]
sys.path.insert(0, str(SCRIPTS_DIR))

import ui_proof_suites as ups  # noqa: E402


class TestRegistryValidation(unittest.TestCase):
    def test_shipped_suites_all_valid(self) -> None:
        suites = ups.load_suites()
        names = {s["name"] for s in suites}
        expected = {
            "transcript-scroll-120hz",
            "annotation-composer",
            "sidebar-rail",
            "appearance-glass",
            "onboarding-replay",
            "model-picker-auth",
            "terminal-input-120hz",
        }
        self.assertTrue(expected.issubset(names), f"missing expected suites: {expected - names}")
        for s in suites:
            self.assertEqual(ups.problems(s), [], f"suite {s['name']} failed validation")

    def test_rejects_click_without_readback(self) -> None:
        suites = ups.load_suites()
        bad = json.loads(json.dumps(suites[0]))
        bad["steps"] = [
            {"name": "click without look", "click": {"element": {"role": "AXButton", "labelContains": "Remove"}}},
            {"name": "shot immediately", "shot": "after"},
        ]
        errs = ups.problems(bad)
        self.assertTrue(any("preceded by a matching look" in e for e in errs))
        self.assertTrue(any("verified by a look" in e for e in errs))

    def test_rejects_invalid_fps_and_backend(self) -> None:
        suites = ups.load_suites()
        bad = json.loads(json.dumps(suites[0]))
        bad["capture"]["fps"] = 24
        bad["backend"] = "magic-cloud"
        errs = ups.problems(bad)
        self.assertTrue(any("capture.fps" in e for e in errs))
        self.assertTrue(any("backend" in e for e in errs))


class TestSemanticPRSelection(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.suites = ups.load_suites()

    def test_real_pr_81433_transcript_and_composer_shifts(self) -> None:
        # Real changed paths from cmux#81433 (commit 757b5492c20)
        files = [
            "webviews/src/agent-session/acpmux/VirtualTranscript.tsx",
            "webviews/src/agent-session/acpmux/conversation/AgentMessageRow.tsx",
            "webviews/src/agent-session/acpmux/conversation/fold.ts",
            "webviews/src/agent-session/acpmux/conversation/noMultiShift.test.tsx",
            "webviews/src/agent-session/acpmux/conversation/roomUnder.test.ts",
            "webviews/src/agent-session/acpmux/conversation/roomUnder.ts",
            "webviews/src/agent-session/acpmux/conversation/rowFlip.test.ts",
            "webviews/src/agent-session/acpmux/conversation/rowFlip.ts",
        ]
        diff = """+++ b/webviews/src/agent-session/acpmux/VirtualTranscript.tsx
+function VirtualTranscript() { return rowFlip(roomUnder()); }
"""
        plan = ups.plan_suites(
            self.suites,
            files,
            diff_text=diff,
            pr_title="fix(webviews): eliminate multi-movement transcript and composer shifts (#81433)",
        )
        self.assertEqual(plan["status"], "run")
        self.assertEqual(plan["selection_mode"], "semantic")
        selected = [s["name"] for s in plan["selected"]]
        self.assertEqual(selected[0], "transcript-scroll-120hz")
        # Test files must be filtered out as non-visual
        self.assertEqual(len(plan["ignored_non_visual_files"]), 3)
        self.assertIn("VirtualTranscript", plan["selected"][0]["matched_symbols"])

    def test_real_pr_81373_onboarding_and_settings(self) -> None:
        # Real changed paths from cmux#81373 (commit 614e702d712)
        files = [
            "tests/test_cmux_next_tool_packs.py",
            "webviews/src/pages/onboarding/immersive/ImmersiveOnboarding.tsx",
            "webviews/src/pages/onboarding/immersive/WorkflowPreviewImage.tsx",
            "webviews/src/pages/onboarding/main.tsx",
            "webviews/src/pages/onboarding/mountClassicOnboarding.tsx",
            "webviews/src/pages/settings/components/BackgroundShelf.tsx",
            "webviews/src/pages/settings/look.css",
        ]
        plan = ups.plan_suites(
            self.suites,
            files,
            pr_title="Fix onboarding startup, light wallpaper contrast, Settings captions, and RC size (#81373)",
        )
        self.assertEqual(plan["status"], "run")
        names = [s["name"] for s in plan["selected"]]
        self.assertIn("onboarding-replay", names)
        self.assertIn("appearance-glass", names)
        self.assertNotIn("terminal-input-120hz", names)

    def test_annotation_and_composer_selection(self) -> None:
        files = [
            "webviews/src/annotations/AnnotationOverlay.tsx",
            "webviews/src/annotations/ViewerSendDock.tsx",
        ]
        plan = ups.plan_suites(self.suites, files, pr_title="Polish annotation box anchor")
        self.assertEqual(plan["status"], "run")
        self.assertEqual([s["name"] for s in plan["selected"]], ["annotation-composer"])

    def test_terminal_and_sidebar_and_model_picker_selection(self) -> None:
        term = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextTerminal/TerminalSurface+Renderer.swift"],
            pr_title="Improve terminal key latency at 120Hz",
        )
        self.assertEqual([s["name"] for s in term["selected"]], ["terminal-input-120hz"])

        side = ups.plan_suites(
            self.suites,
            ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Views/WorkspaceHoverCard.swift"],
        )
        self.assertEqual([s["name"] for s in side["selected"]], ["sidebar-rail"])

        auth = ups.plan_suites(
            self.suites,
            ["webviews/src/agent-session/acpmux/ComposerPickers.tsx"],
            pr_title="Fix model picker sign-in prompt",
        )
        self.assertIn("model-picker-auth", [s["name"] for s in auth["selected"]])

    def test_zero_false_triggers_on_backend_ci_docs_and_tests(self) -> None:
        cases = [
            # Real cmux#82085 Rust test-only PR
            (["cmux-tui/crates/cmux-tui/tests/terminal_resources.rs"], "terminal sidebar composer test"),
            # Real cmux#82090 CI-only PR
            ([".github/workflows/nightly-pr-build.yml", "tests/test_nightly_pr_build.py"], "nightly ci onboarding"),
            # Real cmux#80954 schema/docs PR
            (["docs/mdm/com.manaflow.cmux.plist", "schemas/settings/settings-schema.json"], "Settings exports"),
            # Unit tests & localization strings under visual root
            (
                [
                    "webviews/src/annotations/markerLayout.test.ts",
                    "webviews/src/agent-session/acpmux/Localizable.xcstrings.d/annotation.add.xcstrings",
                    "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/SidebarTests.swift",
                ],
                "annotation sidebar tests",
            ),
        ]
        for files, title in cases:
            plan = ups.plan_suites(self.suites, files, pr_title=title)
            self.assertEqual(plan["status"], "skipped", f"unexpected trigger for {files}: {plan}")
            self.assertFalse(plan["visual_required"])
            self.assertEqual(plan["selected"], [])

    def test_visual_none_in_pr_body_skips_cleanly(self) -> None:
        plan = ups.plan_suites(
            self.suites,
            ["webviews/src/annotations/AnnotationOverlay.tsx"],
            pr_body="Refactor internal helper.\n\nVisual: none\n",
        )
        self.assertEqual(plan["status"], "skipped")
        self.assertIn("Visual: none", plan["skip_reason"])

    def test_explicit_suite_picker_cli_body_and_labels(self) -> None:
        # PR body explicit pick overrides non-visual skip
        plan_body = ups.plan_suites(
            self.suites,
            ["scripts/ci/foo.py"],
            pr_body="Please verify both:\nUI-Proof-Suites: transcript-scroll-120hz, annotation-composer\n",
        )
        self.assertEqual(plan_body["status"], "run")
        self.assertEqual(plan_body["selection_mode"], "explicit")
        self.assertEqual(
            [s["name"] for s in plan_body["selected"]],
            ["annotation-composer", "transcript-scroll-120hz"],
        )

        # Label pick + unknown detection
        plan_label = ups.plan_suites(
            self.suites,
            [],
            pr_labels=["ui-proof:suite/sidebar-rail"],
            cli_suites=["nonexistent-suite"],
        )
        self.assertEqual([s["name"] for s in plan_label["selected"]], ["sidebar-rail"])
        self.assertEqual(plan_label["unknown_suites"], ["nonexistent-suite"])


class TestHostWorldFixtureMaterializer(unittest.TestCase):
    def test_deterministic_digest_and_token_substitution(self) -> None:
        suites = {s["name"]: s for s in ups.load_suites()}
        suite = suites["annotation-composer"]
        with tempfile.TemporaryDirectory() as d1, tempfile.TemporaryDirectory() as d2:
            m1 = ups.materialize_fixture(suite, Path(d1))
            m2 = ups.materialize_fixture(suite, Path(d2))
            self.assertEqual(m1["digest_sha256"], m2["digest_sha256"])
            self.assertTrue(Path(m1["files"]["fixture_png"]).is_file())
            self.assertTrue(Path(m1["files"]["world_state"]).is_file())
            self.assertTrue(Path(m1["files"]["cmux_config"]).is_file())
            # Ensure ${host_world:fixture_png} token was substituted
            dumped_steps = json.dumps(m1["steps"])
            self.assertNotIn("${host_world:", dumped_steps)
            self.assertIn("fixture.png", dumped_steps)


class TestCLISubcommands(unittest.TestCase):
    def test_cli_validate_list_plan_and_run_dry(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        val = subprocess.run([sys.executable, "-I", script, "validate", "--json"], check=True, capture_output=True, text=True)
        self.assertTrue(json.loads(val.stdout)["ok"])

        plan = subprocess.run(
            [
                sys.executable, "-I", script, "plan",
                "--files", "webviews/src/annotations/AnnotationOverlay.tsx",
                "--pr-title", "Improve annotation overlay",
                "--json",
            ],
            check=True, capture_output=True, text=True,
        )
        data = json.loads(plan.stdout)
        self.assertEqual(data["status"], "run")
        self.assertEqual(data["selected"][0]["name"], "annotation-composer")

        with tempfile.TemporaryDirectory() as tmp:
            run_out = subprocess.run(
                [
                    sys.executable, "-I", script, "run",
                    "--suite", "transcript-scroll-120hz",
                    "--out", tmp,
                    "--dry-run", "--json",
                ],
                check=True, capture_output=True, text=True,
            )
            rep = json.loads(run_out.stdout)
            self.assertEqual(len(rep["runs"]), 1)
            self.assertTrue(Path(rep["runs"][0]["fixture_manifest"]).is_file())



class TestHostWorldFlowExecution(unittest.TestCase):
    def test_suite_to_flow_compiles_all_seven_suites(self) -> None:
        suites = ups.load_suites()
        self.assertGreaterEqual(len(suites), 7)
        for suite in suites:
            with tempfile.TemporaryDirectory() as tmp:
                manifest = ups.materialize_fixture(suite, Path(tmp))
                flow = ups.suite_to_flow(suite, manifest)
                self.assertEqual(flow["suite"], suite["name"])
                self.assertEqual(flow["compare"], bool(suite["capture"].get("before_after", True)))
                self.assertEqual(flow["fps"], suite["capture"]["fps"])
                self.assertTrue(flow["steps"])
                dumped = json.dumps(flow)
                self.assertNotIn("${host_world:", dumped)
                for step in flow["steps"]:
                    self.assertNotIn("wait_ms", step)
                    self.assertNotIn("keyframe", step)

    def test_run_execute_drives_hot_verify_and_packages_clip(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        with tempfile.TemporaryDirectory() as tmp:
            root_dir = Path(tmp)
            fake_hv = root_dir / "fake-hot-verify.py"
            fake_hv.write_text(
                "import json, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "state = Path(args[args.index('--state') + 1])\n"
                "(out / 'flow').mkdir(parents=True, exist_ok=True)\n"
                "(out / 'flow' / 'after.mp4').write_bytes(b'\\x00\\x00\\x00\\x18ftypmp42FAKE')\n"
                "(out / 'seen-state.json').write_text(state.read_text())\n"
                "print(json.dumps({'ok': True, 'state': str(state)}))\n",
                encoding="utf-8",
            )
            fake_clip = root_dir / "fake-clip.py"
            fake_clip.write_text(
                "import json, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "out.mkdir(parents=True, exist_ok=True)\n"
                "(out / 'clip-proof.json').write_text(json.dumps({'ok': True, 'clip': args[args.index('--clip') + 1]}))\n"
                "print(json.dumps({'ok': True}))\n",
                encoding="utf-8",
            )
            run_out = subprocess.run(
                [
                    sys.executable, "-I", script, "run",
                    "--suite", "annotation-composer",
                    "--out", str(root_dir / "out"),
                    "--execute",
                    "--hot-verify", str(fake_hv),
                    "--clip-tool", str(fake_clip),
                    "--json",
                ],
                check=True, capture_output=True, text=True,
            )
            rep = json.loads(run_out.stdout)
            self.assertEqual(len(rep["runs"]), 1)
            run = rep["runs"][0]
            self.assertEqual(run["status"], "executed")
            self.assertTrue(Path(run["flow_path"]).is_file())
            self.assertTrue(Path(run["proof_dir"]).joinpath("clip-proof.json").is_file())
            self.assertTrue(Path(run["look_out"]).joinpath("seen-state.json").is_file())

if __name__ == "__main__":
    unittest.main()
