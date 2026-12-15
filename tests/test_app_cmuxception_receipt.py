import importlib.util
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/cmuxception-receipt.py"
spec = importlib.util.spec_from_file_location("cmuxception_receipt", SCRIPT)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class ReceiptTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        (self.root / "record.log").write_text("synthetic unit test")
        (self.root / "screen.png").write_bytes(b"synthetic screenshot")
        (self.root / "video.mp4").write_bytes(b"synthetic video")
        self.sha = "a" * 40
        self.receipt = {
            "schema": 1, "run_kind": "installed", "parent_tag": "test-parent",
            "run_id": "fixture", "parent_commit": self.sha,
            "cases": {name: {"outcome": "pass", "observation": "fixture",
                             "duration_s": 1.5, "artifacts": ["record.log"]}
                      for name in module.CASES},
        }
        self.receipt["cases"]["embedded_launch"]["artifacts"] += ["screen.png", "video.mp4"]
        parent = {"instance_id": "parent", "generation": "p1", "commit": self.sha}
        child = {"instance_id": "child", "generation": "c1", "commit": "b" * 40}
        for name in ("detach_reattach", "child_crash"):
            self.receipt["cases"][name]["readback"] = {
                "before": {"parent": dict(parent), "child": dict(child)},
                "after": {"parent": dict(parent), "child": {
                    **child, "generation": "c2" if name == "child_crash" else "c1"}},
            }

    def errors(self):
        return module.validate(self.receipt, self.root, self.sha)

    def test_complete_fixture(self):
        self.assertEqual(self.errors(), [])

    def test_missing_case(self):
        del self.receipt["cases"]["grandchild"]
        self.assertIn("grandchild: missing case", self.errors())

    def test_skipped_case(self):
        self.receipt["cases"]["child_input"]["outcome"] = "skipped"
        self.assertIn("child_input: outcome is not pass", self.errors())

    def test_stale_or_fixture_build(self):
        self.receipt.update(parent_commit="b" * 40, run_kind="mock")
        self.assertEqual(len(self.errors()), 2)

    def test_invalid_timings(self):
        for value in (True, -1, float("nan"), float("inf"), "1", 10**500):
            with self.subTest(value=value):
                self.receipt["cases"]["child_crash"]["duration_s"] = value
                self.assertIn("child_crash: invalid duration_s", self.errors())

    def test_missing_artifacts(self):
        (self.root / "record.log").unlink()
        self.assertEqual(len(self.errors()), len(module.CASES))

    def test_empty_artifact(self):
        (self.root / "record.log").write_text("")
        self.assertEqual(len(self.errors()), len(module.CASES))

    def test_missing_media(self):
        self.receipt["cases"]["embedded_launch"]["artifacts"] = ["record.log"]
        self.assertEqual(self.errors(), ["a complete run requires a screenshot and video"])

    def test_external_artifact(self):
        with tempfile.TemporaryDirectory() as outside:
            target = Path(outside) / "other.log"
            target.write_text("outside")
            (self.root / "external.log").symlink_to(target)
            self.receipt["cases"]["child_input"]["artifacts"] = ["external.log"]
            self.assertEqual(len(self.errors()), 1)


    def test_missing_lifecycle_readback(self):
        del self.receipt["cases"]["detach_reattach"]["readback"]
        self.assertIn("detach_reattach: before readback required", self.errors())

    def test_missing_generation(self):
        self.receipt["cases"]["detach_reattach"]["readback"]["after"]["child"]["generation"] = ""
        self.assertIn("detach_reattach: after child invalid identity", self.errors())

    def test_child_must_be_distinct_from_parent(self):
        after = self.receipt["cases"]["detach_reattach"]["readback"]["after"]
        after["child"] = dict(after["parent"])
        self.assertIn("detach_reattach: after roles share an instance_id", self.errors())

    def test_parent_commit_must_match(self):
        self.receipt["cases"]["detach_reattach"]["readback"]["before"]["parent"]["commit"] = "f" * 40
        self.assertIn("detach_reattach: before parent commit mismatch", self.errors())

    def test_detach_cannot_restart_child(self):
        self.receipt["cases"]["detach_reattach"]["readback"]["after"]["child"]["generation"] = "c2"
        self.assertIn("detach_reattach: child generation changed", self.errors())

    def test_crash_recovery_must_observe_new_generation(self):
        self.receipt["cases"]["child_crash"]["readback"]["after"]["child"]["generation"] = "c1"
        self.assertIn("child_crash: child recovery generation unchanged", self.errors())

    def test_crash_recovery_must_preserve_logical_child(self):
        self.receipt["cases"]["child_crash"]["readback"]["after"]["child"]["instance_id"] = "replacement"
        self.assertIn("child_crash: child identity or commit changed", self.errors())


    def test_detach_requires_distinct_process_generations(self):
        readback = self.receipt["cases"]["detach_reattach"]["readback"]
        for phase in ("before", "after"):
            readback[phase]["child"]["generation"] = readback[phase]["parent"]["generation"]
        self.assertIn("detach_reattach: before roles share a generation", self.errors())
        self.assertIn("detach_reattach: after roles share a generation", self.errors())

    def test_crash_cannot_recover_into_parent_process(self):
        after = self.receipt["cases"]["child_crash"]["readback"]["after"]
        after["child"]["generation"] = after["parent"]["generation"]
        self.assertIn("child_crash: after roles share a generation", self.errors())

    def test_parent_must_stay_running(self):
        self.receipt["cases"]["child_crash"]["readback"]["after"]["parent"]["generation"] = "p2"
        self.assertIn("child_crash: parent identity changed", self.errors())


if __name__ == "__main__":
    unittest.main()
