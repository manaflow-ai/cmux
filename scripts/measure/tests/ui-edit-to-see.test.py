"""Load the Swift save measurement in isolation, before a fleet build can start."""

import importlib.util
import os
import subprocess
import tempfile
import time
import sys
import unittest
from pathlib import Path
from unittest.mock import patch


class UIEditToSeeTests(unittest.TestCase):
    def test_entrypoint_loads_its_dependencies_from_the_checkout(self):
        measure = Path(__file__).resolve().parents[1]
        result = subprocess.run(
            [sys.executable, "-IB", str(measure / "ui-edit-to-see.py"), "--help"],
            cwd=measure.parent.parent,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--before-rounds", result.stdout)


class UiEditProofTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        script = Path(__file__).resolve().parents[1] / "ui-edit-to-see.py"
        spec = importlib.util.spec_from_file_location("ui_edit_to_see", script)
        cls.bench = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cls.bench)

    def receipt(self):
        state = {"valid_pid": True, "loaded": True, "same_tabs": True,
                 "same_workspaces": True, "same_shells": True}

        def arm(live):
            return {"build_exit": 0, "watcher": True, "state_kept": {**state, "same_pid": live},
                    "rounds": [{"view": kind, "save_to_see_s": 1.0, "reload_exit": 0}
                               for kind in ("appkit", "swiftui")]}
        return {"after": arm(True), "before": arm(False)}

    def test_every_requested_sample_and_state_check_are_required(self):
        bench = self.bench
        self.assertTrue(bench.benchmark_passed(self.receipt(), 1, 1))
        for key in ("valid_pid", "loaded", "same_tabs", "same_workspaces", "same_shells", "same_pid"):
            result = self.receipt()
            result["after"]["state_kept"][key] = False
            self.assertFalse(bench.benchmark_passed(result, 1, 1), key)
        result = self.receipt()
        result["before"]["rounds"][0]["reload_exit"] = 1
        self.assertFalse(bench.benchmark_passed(result, 1, 1))
        self.assertTrue(bench.benchmark_passed(result, 1, 0))
        result = self.receipt()
        result["after"]["rounds"][0]["save_to_see_s"] = None
        self.assertFalse(bench.benchmark_passed(result, 1, 1))
        self.assertFalse(bench.benchmark_passed(self.receipt(), 2, 1))
        self.assertFalse(bench.benchmark_passed({"after": self.receipt()["after"]}, 1, 1))

    def test_empty_snapshots_and_missing_shells_are_not_state_preservation(self):
        bench = self.bench
        state = {"pid": None, "tabs": [], "workspaces": [], "loaded": False}
        checks = bench.kept_state(state, state, {}, {}, live=True)
        self.assertFalse(any(checks.values()))
        state = {"pid": 42, "tabs": ["tab_a"], "workspaces": ["ws_a"], "loaded": True}
        shells = {"one": {"pid": 11, "alive": True}, "two": {"pid": 12, "alive": True}}
        self.assertTrue(all(bench.kept_state(state, state, shells, shells, live=True).values()))
        changed = {**state, "pid": 43}
        self.assertFalse(bench.kept_state(state, changed, shells, shells, live=True)["same_pid"])
        self.assertTrue(all(bench.kept_state(state, changed, shells, shells, live=False).values()))
        self.assertFalse(bench.kept_state(state, state, shells, {}, live=True)["same_shells"])

    def test_failed_snapshot_cannot_reuse_old_frame(self):
        bench = self.bench
        with tempfile.TemporaryDirectory() as out:
            old = Path(out) / "trial.png"
            old.write_bytes(b"old")
            with patch.object(bench, "rpc_at", return_value={"error": "disconnected"}), \
                    patch.object(bench.APP, "pixels") as pixels:
                with self.assertRaises(RuntimeError):
                    bench.shot("socket", out, "trial")
                pixels.assert_not_called()
            self.assertEqual(old.read_bytes(), b"old")

    def test_passive_live_poll_never_requests_another_redraw(self):
        bench = self.bench
        with patch.object(bench.LMS, "socket", return_value="socket"), \
                patch.object(bench, "shot", return_value=(bench.MIN_PX, 0)), \
                patch.object(bench, "show") as show:
            seen, _ = bench.wait_color("tag", "out", {}, "red", time.time(), "trial", passive=True)
            self.assertIsNotNone(seen)
            show.assert_not_called()

    def test_measured_noop_is_refused(self):
        bench = self.bench
        with tempfile.TemporaryDirectory() as out:
            source = Path(out) / "View.swift"
            source.write_text("red")
            view = {"file": str(source), "none": "clear", "red": "red", "blue": "blue"}
            with self.assertRaises(RuntimeError):
                bench.write(view, "red", require_change=True)
            bench.write(view, "blue", require_change=True)
            self.assertEqual(source.read_text(), "blue")

    def test_reload_selects_the_fleet_agent_auth_profile_and_ci_alias(self):
        bench = self.bench
        with patch.dict(os.environ, {
            "CMUX_DOGFOOD_STACK_EMAIL": "agent@example.test",
            "CMUX_DOGFOOD_STACK_PASSWORD": "not-a-real-secret",
        }, clear=True), tempfile.TemporaryDirectory() as out, \
                patch.object(bench.subprocess, "run", return_value=type("Done", (), {"returncode": 0})()) as run, \
                patch.object(bench, "now", side_effect=(10.0, 11.25)):
            result = bench.reload("uets-live", True, str(Path(out) / "reload.log"))
        self.assertEqual(result, (0, 1.2))
        self.assertEqual(run.call_args.args[0][-2:], ["--auth-profile", "agent"])
        self.assertEqual(run.call_args.kwargs["env"]["CMUX_UITEST_STACK_EMAIL"], "agent@example.test")
        self.assertEqual(run.call_args.kwargs["env"]["CMUX_UITEST_STACK_PASSWORD"], "not-a-real-secret")

    def test_complete_ui_test_pair_wins_over_ci_alias(self):
        bench = self.bench
        with patch.dict(os.environ, {
            "CMUX_UITEST_STACK_EMAIL": "uitest@example.test",
            "CMUX_UITEST_STACK_PASSWORD": "uitest-password",
            "CMUX_DOGFOOD_STACK_EMAIL": "dogfood@example.test",
            "CMUX_DOGFOOD_STACK_PASSWORD": "dogfood-password",
        }, clear=True):
            env = bench.reload_env()
        self.assertEqual(env["CMUX_UITEST_STACK_EMAIL"], "uitest@example.test")
        self.assertEqual(env["CMUX_UITEST_STACK_PASSWORD"], "uitest-password")


if __name__ == "__main__":
    unittest.main()
