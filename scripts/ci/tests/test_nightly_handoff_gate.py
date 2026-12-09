import importlib.util
import pathlib
import unittest


MODULE_PATH = pathlib.Path(__file__).parents[1] / "nightly_handoff_gate.py"
SPEC = importlib.util.spec_from_file_location("nightly_handoff_gate", MODULE_PATH)
assert SPEC and SPEC.loader
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)


class NightlyHandoffGateTests(unittest.TestCase):
    def test_blocks_publication_capable_events_until_handoff(self):
        cases = (
            ("push", "refs/heads/main", "", "", "", "", True),
            ("schedule", "refs/heads/main", "", "47 8 * * *", "", "", True),
            ("workflow_dispatch", "refs/heads/main", "", "", "", "", True),
        )
        for event_name, ref, handoff, schedule, build_only, seed_only, expected in cases:
            with self.subTest(event_name=event_name, schedule=schedule):
                self.assertEqual(
                    MODULE.blocks_classic_publication(
                        "manaflow-ai/cmux",
                        event_name,
                        ref,
                        handoff,
                        schedule=schedule,
                        build_only=build_only,
                        seed_only=seed_only,
                    ),
                    expected,
                )

    def test_allows_handoff_and_nonpublishing_events(self):
        cases = (
            ("push", "refs/heads/main", "1", "", "", "", "", False),
            ("schedule", "refs/heads/main", "", "17 */6 * * *", "", "", "", False),
            ("workflow_dispatch", "refs/heads/main", "", "", "true", "", "", False),
            ("workflow_dispatch", "refs/heads/main", "", "", "", "true", "", False),
            ("workflow_dispatch", "refs/heads/main", "", "", "", "", "true", False),
            ("push", "refs/heads/rc/v2.0.0", "", "", "", "", "", False),
            ("push", "refs/heads/nightly-next", "", "", "", "", "", False),
            ("push", "refs/heads/main", "", "", "", "", "", False),
        )
        for event_name, ref, handoff, schedule, build_only, seed_only, fast_build, expected in cases:
            repository = (
                "example/cmux"
                if ref == "refs/heads/main" and event_name == "push" and not handoff
                else "manaflow-ai/cmux"
            )
            with self.subTest(event_name=event_name, ref=ref, schedule=schedule):
                self.assertEqual(
                    MODULE.blocks_classic_publication(
                        repository,
                        event_name,
                        ref,
                        handoff,
                        schedule=schedule,
                        build_only=build_only,
                        seed_only=seed_only,
                        fast_build=fast_build,
                    ),
                    expected,
                )


if __name__ == "__main__":
    unittest.main()
