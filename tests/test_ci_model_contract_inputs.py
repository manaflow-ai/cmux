#!/usr/bin/env python3
"""A slim behavior test checkout requires exact test bytes and every read input."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
from model_contract_inputs import blob, plan  # noqa: E402

TEST = "tests/test_example.py"
INPUT = "schemas/example/table.json"
SOURCE = "crates/example/src/"
BODY = b"import unittest\n"
MODELS = {TEST: (blob(BODY), (INPUT,), (SOURCE,))}


class ModelInputs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        for name, data in ((TEST, BODY), (INPUT, b"{}")):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)

    def plan(self, *paths, attempt="1"):
        return plan(self.root, paths, MODELS, attempt=attempt)

    def test_reviewed_model_and_input_only_diffs_are_narrow(self):
        self.assertEqual(self.plan(TEST, INPUT), ([TEST], [], True))
        self.assertEqual(self.plan(INPUT), ([TEST], [], True))

    def test_new_test_bytes_or_missing_inputs_require_full_tree(self):
        (self.root / TEST).write_bytes(BODY + b"# changed")
        self.assertEqual(self.plan(TEST), ([], [TEST], False))
        (self.root / TEST).write_bytes(BODY)
        (self.root / INPUT).unlink()
        self.assertEqual(self.plan(INPUT), ([], [TEST], False))

    def test_unknown_or_mixed_paths_keep_normal_checkout(self):
        self.assertEqual(self.plan("tests/test_other.py"), ([], [], False))
        self.assertEqual(self.plan(INPUT, "tests/test_other.py"), ([TEST], [], False))
        self.assertEqual(self.plan(SOURCE + "tests.rs"), ([TEST], [], False))

    def test_missing_test_is_a_fallback_obligation(self):
        (self.root / TEST).unlink()
        self.assertEqual(self.plan(INPUT), ([], [TEST], False))

    def test_rerun_uses_full_tree_and_regular_overlay(self):
        self.assertEqual(self.plan(INPUT, attempt="2"), ([], [TEST], False))

    def test_no_diff_does_not_select_a_model(self):
        self.assertEqual(self.plan(), ([], [], False))


if __name__ == "__main__":
    unittest.main()
