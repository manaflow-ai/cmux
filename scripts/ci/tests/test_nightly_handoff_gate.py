import importlib.util
import pathlib
import unittest


MODULE_PATH = pathlib.Path(__file__).parents[1] / "nightly_handoff_gate.py"
SPEC = importlib.util.spec_from_file_location("nightly_handoff_gate", MODULE_PATH)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class NightlyHandoffGateTests(unittest.TestCase):
    def test_blocks_main_push_without_handoff(self):
        self.assertTrue(
            MODULE.blocks_main_push(
                "manaflow-ai/cmux", "push", "refs/heads/main", ""
            )
        )

    def test_allows_main_push_after_handoff(self):
        self.assertFalse(
            MODULE.blocks_main_push(
                "manaflow-ai/cmux", "push", "refs/heads/main", "1"
            )
        )

    def test_allows_other_events_and_repositories(self):
        cases = (
            ("schedule", "refs/heads/main", ""),
            ("workflow_dispatch", "refs/heads/main", ""),
            ("push", "refs/heads/feat-cmux-next", ""),
            ("push", "refs/heads/main", "", "fork"),
        )
        for case in cases:
            if len(case) == 4:
                repository = "example/cmux"
                event_name, ref, handoff, _ = case
            else:
                repository = "manaflow-ai/cmux"
                event_name, ref, handoff = case
            with self.subTest(event_name=event_name, ref=ref, repository=repository):
                self.assertFalse(
                    MODULE.blocks_main_push(repository, event_name, ref, handoff)
                )


if __name__ == "__main__":
    unittest.main()
