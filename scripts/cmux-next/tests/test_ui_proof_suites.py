#!/usr/bin/env python3
"""Unit and real-PR replay tests for Host-World scenario-driven PR UI-proof selection and fixture loading."""
from __future__ import annotations

import json
import os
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
    @staticmethod
    def _load_hot_verify():
        import importlib.util
        spec = importlib.util.spec_from_file_location("hv_contract_mod", SCRIPTS_DIR / "hot-verify.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod

    def test_suite_to_flow_compiles_and_validates_all_seven_suites(self) -> None:
        hv = self._load_hot_verify()
        suites = ups.load_suites()
        self.assertEqual(len(suites), 7)
        kit_valid_kinds = set(hv.STEP_KINDS) | {"click", "look", "scroll"}
        with tempfile.TemporaryDirectory() as tmp:
            for suite in suites:
                suite_dir = Path(tmp) / suite["name"]
                manifest = ups.materialize_fixture(suite, suite_dir / "fixture")
                flow = ups.suite_to_flow(suite, manifest)
                self.assertEqual(flow["schema"], "cmux.host-world-flow.v1")
                self.assertEqual(flow["suite"], suite["name"])
                self.assertGreater(len(flow["steps"]), 0)
                dumped = json.dumps(flow)
                self.assertNotIn("${host_world:", dumped)
                flow_path = suite_dir / "flow.json"
                flow_path.write_text(dumped, encoding="utf-8")
                if not flow["kit_step_kinds"]:
                    loaded = hv.load_steps(str(flow_path), kit=None)
                    self.assertEqual(len(loaded), len(flow["steps"]))
                else:
                    for step in flow["steps"]:
                        kinds = [k for k in kit_valid_kinds if k in step]
                        self.assertEqual(len(kinds), 1, f"{suite['name']} invalid step: {step}")
                        if "scroll" in step:
                            sc = step["scroll"]
                            self.assertIn("element", sc)
                            self.assertIn(sc["direction"], ("up", "down", "left", "right"))
                            self.assertGreaterEqual(sc["pages"], 1)

    def test_build_look_command_and_host_world_launch_args_match_real_hot_verify(self) -> None:
        import ui_proof_exec
        hv = self._load_hot_verify()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            flow_path = root / "flow.json"
            flow_path.write_text(
                json.dumps({
                    "host_world_env": {
                        "CMUX_HOST_WORLD_FIXTURE": "f.json",
                        "CMUX_UI_PROOF_SUITE": "sidebar-rail",
                        "UNSAFE_VAR": "ignored",
                    },
                    "steps": [{"wait": 0.1}],
                }),
                encoding="utf-8",
            )
            argv = ui_proof_exec.build_look_command(
                flow_path,
                root / "look",
                app_path=root / "Base.app",
                head_app=root / "Head.app",
                kit_dir=root / "kit",
                pr="86791",
                readback=True,
            )
            self.assertNotIn("--head", argv)
            self.assertEqual(argv[argv.index("--source") + 1], "pr:86791")
            pinned_argv = ui_proof_exec.build_look_command(
                flow_path,
                root / "look",
                app_path=root / "Base.app",
                pr="86791",
                head="abcdef123456",
            )
            self.assertEqual(pinned_argv[pinned_argv.index("--source") + 1], "sha:abcdef123456")
            self.assertEqual(pinned_argv[pinned_argv.index("--pr") + 1], "86791")
            self.assertNotIn("--head", pinned_argv)
            hv_args = argv[3:]
            captured = {}
            orig = hv.command_look_recorded
            def fake_cmd(parsed):
                captured["args"] = parsed
                return 0
            hv.command_look_recorded = fake_cmd
            try:
                rc = hv.main(hv_args)
            finally:
                hv.command_look_recorded = orig
            self.assertEqual(rc, 0)
            self.assertEqual(captured["args"].source, "pr:86791")
            self.assertEqual(captured["args"].app, str(root / "Base.app"))
            self.assertEqual(captured["args"].head_app, str(root / "Head.app"))
            self.assertEqual(captured["args"].kit, str(root / "kit"))
            self.assertTrue(captured["args"].readback)

            hw_args = hv.host_world_launch_args(str(flow_path))
            self.assertEqual(
                hw_args,
                [
                    "--env", "CMUX_HOST_WORLD_FIXTURE=f.json",
                    "--env", "CMUX_UI_PROOF_SUITE=sidebar-rail",
                ],
            )

    def test_run_execute_drives_hot_verify_packages_clip_and_fails_on_bad_receipt_or_missing_clip(self) -> None:
        script = str(SCRIPTS_DIR / "ui_proof_suites.py")
        with tempfile.TemporaryDirectory() as tmp:
            root_dir = Path(tmp)
            fake_app = root_dir / "Nightly.app"
            fake_app.mkdir()
            fake_kit = root_dir / "kit"
            fake_kit.mkdir()
            fake_hv = root_dir / "fake-hot-verify.py"
            fake_hv.write_text(
                "import json, os, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "assert args[0] == 'look'\n"
                "assert '--source' in args and '--app' in args and '--head' not in args\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "state = Path(args[args.index('--state') + 1])\n"
                "(out / 'flow').mkdir(parents=True, exist_ok=True)\n"
                "mode = os.environ.get('FAKE_HV_MODE', 'ok')\n"
                "if mode == 'ok':\n"
                "    (out / 'flow' / 'after.mp4').write_bytes(b'\\x00\\x00\\x00\\x18ftypmp42FAKE')\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'ok': True}]}))\n"
                "elif mode == 'receipt_err':\n"
                "    (out / 'flow' / 'after.mp4').write_bytes(b'\\x00\\x00\\x00\\x18ftypmp42FAKE')\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'kind': 'shot', 'ok': False}]}))\n"
                "elif mode == 'no_clip':\n"
                "    (out / 'receipt.json').write_text(json.dumps({'errors': [], 'steps': [{'index': 0, 'ok': True}]}))\n"
                "(out / 'seen-env.json').write_text(json.dumps({k: v for k, v in os.environ.items() if k.startswith('CMUX_HOST_WORLD_')}))\n"
                "(out / 'seen-state.json').write_text(state.read_text())\n"
                "print(json.dumps({'ok': True}))\n",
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
            base_cmd = [
                sys.executable, "-I", script, "run",
                "--suite", "annotation-composer",
                "--execute",
                "--app", str(fake_app),
                "--kit", str(fake_kit),
                "--hot-verify", str(fake_hv),
                "--clip-tool", str(fake_clip),
                "--json",
            ]
            ok_run = subprocess.run([*base_cmd, "--out", str(root_dir / "out-ok")], check=False, capture_output=True, text=True)
            self.assertEqual(ok_run.returncode, 0, ok_run.stderr or ok_run.stdout)
            rep = json.loads(ok_run.stdout)
            run = rep["runs"][0]
            self.assertEqual(run["status"], "executed")
            self.assertTrue(Path(run["proof_dir"]).joinpath("clip-proof.json").is_file())
            seen_env = json.loads(Path(run["look_out"]).joinpath("seen-env.json").read_text())
            self.assertIn("CMUX_HOST_WORLD_FIXTURE", seen_env)

            env_err = {**os.environ, "FAKE_HV_MODE": "receipt_err"}
            bad_rec = subprocess.run([*base_cmd, "--out", str(root_dir / "out-rec")], env=env_err, check=False, capture_output=True, text=True)
            self.assertNotEqual(bad_rec.returncode, 0)
            self.assertEqual(json.loads(bad_rec.stdout)["runs"][0]["status"], "look_failed")

            env_noclip = {**os.environ, "FAKE_HV_MODE": "no_clip"}
            no_clip = subprocess.run([*base_cmd, "--out", str(root_dir / "out-noclip")], env=env_noclip, check=False, capture_output=True, text=True)
            self.assertNotEqual(no_clip.returncode, 0)
            self.assertEqual(json.loads(no_clip.stdout)["runs"][0]["status"], "missing_clip")

if __name__ == "__main__":
    unittest.main()
