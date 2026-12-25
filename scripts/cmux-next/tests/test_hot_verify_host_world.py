#!/usr/bin/env python3
"""Direct Host-World scenario suite execution in hot-verify.py and honest CI clip packaging.

    python3 -I scripts/cmux-next/tests/test_hot_verify_host_world.py
"""
from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import textwrap
import types
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
NEXT = HERE.parent
ROOT = NEXT.parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-next-hot-verify.yml"

if str(NEXT) not in sys.path:
    sys.path.insert(0, str(NEXT))
import ui_proof_suites  # noqa: E402

def _hv():
    mod = sys.modules.get("hot_verify")
    if mod is None:
        spec = importlib.util.spec_from_file_location("hot_verify", NEXT / "hot-verify.py")
        assert spec and spec.loader
        mod = importlib.util.module_from_spec(spec)
        sys.modules["hot_verify"] = mod
        spec.loader.exec_module(mod)
    return mod

SIDEBAR_CHANGED = ["Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/SidebarRailView.swift"]
ONBOARDING_CHANGED = ["webviews/src/pages/onboarding/OnboardingStep.tsx"]
MODEL_PICKER_CHANGED = ["Packages/macOS/CmuxNext/Sources/CmuxNextAccounts/AccountSwitcher.swift"]
COMPOSER_CHANGED = ["webviews/src/agent-session/acpmux/composer/ComposerView.tsx"]
APPEARANCE_CHANGED = ["Packages/macOS/CmuxNext/Sources/CmuxNextDesign/CardSurfaceView.swift"]
MINIMAP_CHANGED = ["webviews/src/agent-session/acpmux/threadMinimap/ThreadMinimap.tsx"]


def _validating_kit():
    return types.SimpleNamespace(validate=lambda data: list(data["steps"]))


class HostWorldFlowSelectionTests(unittest.TestCase):
    def _args(self, *, state=None, suite=None):
        return types.SimpleNamespace(state=state, suite=suite)

    def test_auto_selects_and_materializes_sidebar_rail_when_no_legacy_flow_matches(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            flow, steps, info = _hv().choose_flow(
                self._args(), {"changed": SIDEBAR_CHANGED}, _validating_kit(), scratch
            )
            self.assertIsNotNone(flow)
            self.assertEqual(flow["name"], "sidebar-rail")
            self.assertEqual(flow["suite"], "sidebar-rail")
            self.assertTrue(flow["compare"])
            self.assertGreater(len(steps), 0)
            self.assertEqual(info["name"], "sidebar-rail")
            self.assertEqual(info["steps_source"], "ui-proof-suites/sidebar-rail.json")
            self.assertEqual(info["matched_paths"], SIDEBAR_CHANGED)
            self.assertEqual(info["errors"], [])

            hw = info.get("host_world")
            self.assertIsInstance(hw, dict)
            self.assertEqual(hw["suite"], "sidebar-rail")
            self.assertEqual(hw["backend"], "host-world-native")
            self.assertFalse(hw["explicit"])
            self.assertTrue(hw["fixture_digest"])

            flow_path = Path(hw["flow_path"])
            self.assertEqual(flow_path, scratch / "host-world" / "sidebar-rail" / "flow.json")
            self.assertTrue(flow_path.is_file())
            written = json.loads(flow_path.read_text(encoding="utf-8"))
            self.assertEqual(written["suite"], "sidebar-rail")
            self.assertIn("host_world_env", written)
            fixture_path = written["host_world_env"]["CMUX_HOST_WORLD_FIXTURE"]
            digest = written["host_world_env"]["CMUX_HOST_WORLD_DIGEST"]
            self.assertTrue(Path(fixture_path).is_file())
            self.assertEqual(digest, hw["fixture_digest"])

            # host_world_launch_args receives CMUX_HOST_WORLD_* from flow["host_world_env"] without --state.
            launch = _hv().host_world_launch_args(None, flow["host_world_env"])
            self.assertIn("--env", launch)
            self.assertIn(f"CMUX_HOST_WORLD_FIXTURE={fixture_path}", launch)
            self.assertIn(f"CMUX_HOST_WORLD_DIGEST={digest}", launch)
            self.assertFalse(any(arg.startswith("HOME=") or arg.startswith("CMUX_DATA_DIR=") for arg in launch))

    def test_conceptual_suite_skips_natively_and_translated_suites_execute(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            # onboarding-replay uses conceptual actions (ui.goto onboarding, onboarding.next) -> must skip cleanly.
            flow, steps, info = _hv().choose_flow(
                self._args(), {"changed": ONBOARDING_CHANGED}, _validating_kit(), scratch
            )
            self.assertIsNone(flow)
            self.assertEqual(steps, _hv().DEFAULT_WALK)
            self.assertEqual(info["name"], "onboarding-replay")
            self.assertIn("conceptual actions not supported natively", info.get("host_world_skipped", ""))
            self.assertNotIn("host_world", info)

            # appearance-glass translates ui.goto(settings)->openSettings and theme.set->rpc settings.set cleanly.
            aflow, asteps, ainfo = _hv().choose_flow(
                self._args(), {"changed": APPEARANCE_CHANGED}, _validating_kit(), scratch
            )
            self.assertIsNotNone(aflow)
            self.assertEqual(aflow["name"], "appearance-glass")
            self.assertEqual(ainfo["steps_source"], "ui-proof-suites/appearance-glass.json")
            self.assertTrue(Path(ainfo["host_world"]["flow_path"]).is_file())
            self.assertTrue(any(st.get("action") == "openSettings" for st in asteps))
            sets = [st["params"] for st in asteps if st.get("rpc") == "settings.set"]
            self.assertTrue(sets)
            for params in sets:  # the app reads `path` (ControlRouter settingsPath); `key` was refused as missing
                self.assertEqual(set(params), {"path", "value"})
            self.assertFalse(any(str(st.get("action") or "").startswith(("ui.", "theme.")) for st in asteps))

            # thread-minimap-rail translates ui.goto(agent-chat)->palette.newAgentChat cleanly.
            mflow, msteps, minfo = _hv().choose_flow(
                self._args(), {"changed": MINIMAP_CHANGED}, _validating_kit(), scratch
            )
            self.assertIsNotNone(mflow)
            self.assertEqual(mflow["name"], "thread-minimap-rail")
            self.assertTrue(any(st.get("action") == "palette.newAgentChat" for st in msteps))

    def test_no_host_world_suite_ever_emits_conceptual_native_action(self) -> None:
        conceptual = ("ui.", "theme.", "composer.", "onboarding.", "terminal.")
        for suite in ui_proof_suites.load_suites():
            with self.subTest(suite=suite["name"]), tempfile.TemporaryDirectory() as tmp:
                flow, steps, info = _hv().choose_flow(
                    self._args(suite=suite["name"]), {"changed": []}, _validating_kit(), Path(tmp)
                )
                all_steps = [*(steps or []), *((flow or {}).get("cleanup") or [])]
                for st in all_steps:
                    act = st.get("action") if isinstance(st, dict) else None
                    self.assertFalse(
                        isinstance(act, str) and act.startswith(conceptual),
                        f"suite {suite['name']} emitted untranslated conceptual native action {act!r}",
                    )

    def test_explicit_suite_flag_selects_and_materializes_directly(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            flow, steps, info = _hv().choose_flow(
                self._args(suite="sidebar-rail"), {"changed": ["README.md"]}, _validating_kit(), scratch
            )
            self.assertIsNotNone(flow)
            self.assertEqual(flow["name"], "sidebar-rail")
            self.assertEqual(info["steps_source"], "--suite sidebar-rail")
            self.assertTrue(info["host_world"]["explicit"])
            self.assertEqual(info["host_world"]["suite"], "sidebar-rail")
            self.assertGreater(len(steps), 0)

            with self.assertRaises(_hv().Usage):
                _hv().choose_flow(
                    self._args(suite="does-not-exist"), {"changed": []}, _validating_kit(), scratch
                )

    def test_state_override_wins_over_suite_and_extracts_host_world_meta(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            suite = next(s for s in ui_proof_suites.load_suites() if s["name"] == "sidebar-rail")
            manifest = ui_proof_suites.materialize_fixture(suite, scratch / "manual-hw")
            compiled = ui_proof_suites.suite_to_flow(suite, manifest)
            state_path = scratch / "manual-flow.json"
            state_path.write_text(json.dumps(compiled), encoding="utf-8")

            flow, steps, info = _hv().choose_flow(
                self._args(state=str(state_path), suite="onboarding-replay"),
                {"changed": ONBOARDING_CHANGED},
                _validating_kit(),
                scratch,
            )
            self.assertIsNotNone(flow)
            self.assertEqual(info["steps_source"], "--state, before and after")
            self.assertEqual(info["host_world"]["suite"], "sidebar-rail")
            self.assertEqual(info["host_world"]["fixture_digest"], manifest["digest_sha256"])
            self.assertGreater(len(steps), 0)

    def test_legacy_look_flow_still_takes_priority_over_host_world_auto_select(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            flow, _, info = _hv().choose_flow(
                self._args(), {"changed": COMPOSER_CHANGED}, _validating_kit(), Path(tmp)
            )
            self.assertEqual(flow["name"], "composer-attachment")
            self.assertEqual(info["steps_source"], "look-flows/composer-attachment.json")
            self.assertNotIn("host_world", info)

    def test_without_kit_kit_only_suite_skips_cleanly_to_generic_walk(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            flow, steps, info = _hv().choose_flow(
                self._args(suite="annotation-composer"), {"changed": []}, None, Path(tmp)
            )
            self.assertIsNone(flow)
            self.assertEqual(steps, _hv().DEFAULT_WALK)
            self.assertEqual(info["name"], "annotation-composer")
            self.assertIn("needs the capture kit", info["steps_source"])
            self.assertIn("host_world_skipped", info)
            self.assertNotIn("host_world", info)

    def test_without_kit_builtin_only_suite_runs_natively_with_host_world_env(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            scratch = Path(tmp)
            flow, steps, info = _hv().choose_flow(
                self._args(), {"changed": SIDEBAR_CHANGED}, None, scratch
            )
            self.assertIsNone(flow)
            self.assertNotEqual(steps, _hv().DEFAULT_WALK)
            self.assertEqual(info["name"], "sidebar-rail")
            self.assertEqual(info["steps_source"], "ui-proof-suites/sidebar-rail.json")
            self.assertEqual(info["host_world"]["suite"], "sidebar-rail")
            hw_args = _hv().host_world_launch_args(info["host_world"]["flow_path"])
            self.assertTrue(any(a.startswith("CMUX_HOST_WORLD_FIXTURE=") for a in hw_args))
            self.assertTrue(any(a.startswith("CMUX_HOST_WORLD_DIGEST=") for a in hw_args))

    def test_kit_validation_refusal_records_error_and_falls_back(self) -> None:
        def refuse(_data):
            raise ValueError("unsupported step")

        with tempfile.TemporaryDirectory() as tmp:
            flow, steps, info = _hv().choose_flow(
                self._args(), {"changed": SIDEBAR_CHANGED}, types.SimpleNamespace(validate=refuse), Path(tmp)
            )
            self.assertIsNone(flow)
            self.assertEqual(steps, _hv().DEFAULT_WALK)
            self.assertTrue(any("refused" in err for err in info["errors"]))
            self.assertNotIn("host_world", info)

    def test_non_visual_paths_never_false_trigger_host_world_suite(self) -> None:
        for paths in ([], ["README.md"], ["rust/cmux-tui/src/lib.rs"], ["docs/architecture.md"]):
            with self.subTest(paths=paths):
                self.assertIsNone(_hv().planned_flow(paths))
                with tempfile.TemporaryDirectory() as tmp:
                    flow, steps, info = _hv().choose_flow(
                        self._args(), {"changed": paths}, _validating_kit(), Path(tmp)
                    )
                    self.assertIsNone(flow)
                    self.assertEqual(steps, _hv().DEFAULT_WALK)
                    self.assertEqual(info["steps_source"], "generic walk")
                    self.assertNotIn("host_world", info)

    def test_planned_flow_and_steps_cover_host_world_suites(self) -> None:
        self.assertEqual(_hv().planned_flow(SIDEBAR_CHANGED), "sidebar-rail")
        self.assertEqual(_hv().planned_flow(APPEARANCE_CHANGED), "appearance-glass")
        self.assertEqual(_hv().planned_flow(MINIMAP_CHANGED), "thread-minimap-rail")
        self.assertIsNone(_hv().planned_flow(ONBOARDING_CHANGED))
        self.assertIsNone(_hv().planned_flow(MODEL_PICKER_CHANGED))
        self.assertEqual(_hv().planned_flow(COMPOSER_CHANGED), "composer-attachment")
        self.assertGreater(len(_hv().planned_flow_steps("sidebar-rail")), 0)
        mp_steps = _hv().planned_flow_steps("model-picker-auth")
        self.assertTrue(any(s.get("key") == "escape" for s in mp_steps))

    def test_cli_look_parser_accepts_suite_flag(self) -> None:
        captured = {}

        def fake_look(args):
            captured["args"] = args
            return 0

        with unittest.mock.patch.object(_hv(), "command_look_recorded", side_effect=fake_look):
            rc = _hv().main(["look", "--source", "sha:" + "a" * 40, "--app", "/x.app",
                          "--out", "/tmp/out", "--suite", "sidebar-rail"])
        self.assertEqual(rc, 0)
        self.assertEqual(captured["args"].suite, "sidebar-rail")


class WorkflowHonestPackagingTests(unittest.TestCase):
    def _extract_package_script(self) -> str:
        wf_text = WORKFLOW.read_text(encoding="utf-8")
        marker = "- name: Package Host-World UI proof clips"
        start = wf_text.index(marker)
        heredoc = "python3 - \"$PLAN\" \"$OUT\" \"$PROOF_DIR\" <<'PY'\n"
        py_start = wf_text.index(heredoc, start) + len(heredoc)
        py_end = wf_text.index("\n          PY\n", py_start)
        return textwrap.dedent(wf_text[py_start:py_end])

    def _run_package_step(self, *, receipt: dict, selected: list[dict], staged_rels: list[str],
                          files: dict[str, bytes]) -> tuple[dict, dict[str, str], list[dict]]:
        script = self._extract_package_script()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            stub = root / "scripts" / "cmux-next" / "ui_proof_clip.py"
            stub.parent.mkdir(parents=True, exist_ok=True)
            log_path = root / "clip-calls.jsonl"
            stub.write_text(
                "import json, sys\n"
                "from pathlib import Path\n"
                "args = sys.argv[1:]\n"
                "out = Path(args[args.index('--out') + 1])\n"
                "out.mkdir(parents=True, exist_ok=True)\n"
                "clip = args[args.index('--clip') + 1]\n"
                "suite = args[args.index('--suite') + 1]\n"
                f"with open({str(log_path)!r}, 'a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps({'suite': suite, 'clip': clip}) + '\\n')\n"
                "(out / 'clip-proof.json').write_text(json.dumps({'suite': suite, 'clip': clip}))\n",
                encoding="utf-8",
            )
            plan_path = root / "plan.json"
            plan_path.write_text(json.dumps({"selected": selected}), encoding="utf-8")
            out_dir = root / "out"
            out_dir.mkdir()
            (out_dir / "receipt.json").write_text(json.dumps(receipt), encoding="utf-8")
            for rel, content in files.items():
                dest = out_dir / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_bytes(content)
            runner_temp = root / "runner_temp"
            (runner_temp / "hv").mkdir(parents=True)
            (runner_temp / "hv" / "stage.json").write_text(
                json.dumps({"staged": [{"rel": rel} for rel in staged_rels]}),
                encoding="utf-8",
            )
            gh_out = root / "github_output.txt"
            gh_out.write_text("", encoding="utf-8")
            proof_dir = root / "proof"

            env = {
                **os.environ,
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_OUTPUT": str(gh_out),
            }
            done = subprocess.run(
                [sys.executable, "-c", script, str(plan_path), str(out_dir), str(proof_dir)],
                cwd=str(root),
                env=env,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(done.returncode, 0, done.stderr or done.stdout)
            manifest = json.loads((proof_dir / "manifest.json").read_text(encoding="utf-8"))
            outputs = dict(
                line.split("=", 1) for line in gh_out.read_text(encoding="utf-8").splitlines() if "=" in line
            )
            calls = (
                [json.loads(line) for line in log_path.read_text(encoding="utf-8").splitlines() if line.strip()]
                if log_path.is_file()
                else []
            )
            return manifest, outputs, calls

    def test_direct_host_world_only_packages_executed_suite_and_prefers_flow_after_clip(self) -> None:
        selected = [
            {"name": "sidebar-rail", "fps": 120, "why": "sidebar", "backend": "host-world-native", "budgets": {}},
            {"name": "appearance-glass", "fps": 120, "why": "glass", "backend": "host-world-native", "budgets": {}},
            {"name": "onboarding-replay", "fps": 60, "why": "onboard", "backend": "dual", "budgets": {}},
        ]
        receipt = {
            "host_world": {
                "suite": "sidebar-rail",
                "title": "Sidebar Rail",
                "fixture_digest": "deadbeef1234",
                "backend": "host-world-native",
            }
        }
        manifest, outputs, calls = self._run_package_step(
            receipt=receipt,
            selected=selected,
            staged_rels=["video.mp4", "flow/after.mp4"],
            files={"video.mp4": b"vid", "flow/after.mp4": b"flow-after"},
        )
        self.assertEqual(manifest["mode"], "direct-host-world")
        self.assertEqual(manifest["executed_suite"], "sidebar-rail")
        self.assertEqual(manifest["suites"], ["sidebar-rail"])
        self.assertEqual(manifest["skipped_unexecuted"], ["appearance-glass", "onboarding-replay"])
        self.assertEqual(len(manifest["entries"]), 1)
        self.assertTrue(manifest["entries"][0]["executed"])
        self.assertEqual(manifest["entries"][0]["clip"], "flow/after.mp4")
        self.assertEqual(manifest["entries"][0]["fixture_digest"], "deadbeef1234")
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["suite"], "sidebar-rail")
        self.assertTrue(calls[0]["clip"].endswith("flow/after.mp4"))
        self.assertEqual(outputs["has_proof"], "true")
        self.assertEqual(outputs["suites"], "sidebar-rail")
        self.assertEqual(outputs["mode"], "direct-host-world")

    def test_legacy_look_marks_legacy_repackaged_and_does_not_duplicate_across_all_suites(self) -> None:
        selected = [
            {"name": "sidebar-rail", "fps": 120, "why": "sidebar", "backend": "host-world-native", "budgets": {}},
            {"name": "appearance-glass", "fps": 120, "why": "glass", "backend": "host-world-native", "budgets": {}},
            {"name": "onboarding-replay", "fps": 60, "why": "onboard", "backend": "dual", "budgets": {}},
        ]
        receipt = {"flow": {"name": "composer-attachment", "steps_source": "look-flows/composer-attachment.json"}}
        manifest, outputs, calls = self._run_package_step(
            receipt=receipt,
            selected=selected,
            staged_rels=["video.mp4", "flow/after.mp4"],
            files={"video.mp4": b"vid", "flow/after.mp4": b"flow-after"},
        )
        self.assertEqual(manifest["mode"], "legacy-repackaged")
        self.assertIsNone(manifest["executed_suite"])
        self.assertEqual(manifest["suites"], ["sidebar-rail"])
        self.assertEqual(manifest["skipped_unexecuted"], ["appearance-glass", "onboarding-replay"])
        self.assertEqual(len(calls), 1)
        self.assertFalse(manifest["entries"][0]["executed"])
        self.assertEqual(outputs["mode"], "legacy-repackaged")


if __name__ == "__main__":
    unittest.main()
