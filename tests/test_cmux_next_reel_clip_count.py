#!/usr/bin/env python3
"""The Nightly reel preflight counts clips without running media tools."""

import importlib.util
import json
import unittest
from pathlib import Path
from unittest import mock


REEL_PATH = Path(__file__).resolve().parents[1] / "scripts/cmux-next/media/reel.py"
SPEC = importlib.util.spec_from_file_location("nightly_reel", REEL_PATH)
REEL = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REEL)
REPO = "manaflow-ai/cmux"


class ClipCountTests(unittest.TestCase):
    def test_count_checks_only_requested_folders_with_one_bounded_lookup(self):
        repository = {
            "ref": {"name": "pr-media"},
            "p11": {
                "__typename": "Tree",
                "entries": [{
                    "name": "aaaaaaaa",
                    "type": "tree",
                    "object": {"entries": [{
                        "name": "next-core-after",
                        "type": "tree",
                        "object": {"entries": [{"name": "tour.mp4", "type": "blob"}]},
                    }]},
                }],
            },
            "p22": None,
        }
        with mock.patch.object(REEL, "gh", return_value=json.dumps({"data": {"repository": repository}})) as gh:
            self.assertEqual(REEL.count_clips(REPO, [11, 22]), 1)
        gh.assert_called_once()
        args, kwargs = gh.call_args
        self.assertEqual(args[0][:2], ["api", "graphql"])
        self.assertIn('object(expression: "pr-media:11")', args[0][3])
        self.assertIn('object(expression: "pr-media:22")', args[0][3])
        self.assertEqual(kwargs["timeout"], 15)

    def test_zero_requires_a_complete_listing(self):
        response = {"data": {"repository": {"ref": {"name": "pr-media"}, "p11": None}}}
        with mock.patch.object(REEL, "gh", return_value=json.dumps(response)):
            self.assertEqual(REEL.count_clips(REPO, [11]), 0)
        response["errors"] = [{"message": "a folder read failed"}]
        with mock.patch.object(REEL, "gh", return_value=json.dumps(response)):
            with self.assertRaisesRegex(RuntimeError, "complete clip listing"):
                REEL.count_clips(REPO, [11])

    def test_empty_notes_skip_discovery(self):
        with mock.patch.object(REEL, "gh") as gh:
            self.assertEqual(REEL.count_clips(REPO, []), 0)
        gh.assert_not_called()


if __name__ == "__main__":
    unittest.main()
