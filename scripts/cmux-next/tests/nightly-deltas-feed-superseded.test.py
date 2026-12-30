#!/usr/bin/env python3
"""Tests for scripts/nightly/deltas-feed-superseded.py and build-nightly-deltas early skip."""
from __future__ import annotations

import importlib.util
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/nightly/deltas-feed-superseded.py"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"

spec = importlib.util.spec_from_file_location("deltas_feed_superseded", SCRIPT)
assert spec is not None and spec.loader is not None
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)


def _feed(versions: list[str]) -> str:
    items = "".join(
        f"<item><sparkle:version>{v}</sparkle:version></item>" for v in versions
    )
    return (
        '<?xml version="1.0" encoding="utf-8"?>'
        '<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">'
        f"<channel>{items}</channel></rss>"
    )


class DeltasFeedSupersededTest(unittest.TestCase):
    def test_newer_build_on_feed_is_superseded(self) -> None:
        superseded, live = mod.is_superseded(5241344466401, _feed(["5246284756501", "5241344466401"]))
        self.assertTrue(superseded)
        self.assertEqual(live, 5246284756501)

    def test_same_or_older_build_is_not_superseded(self) -> None:
        for live_ver in ("5241344466401", "5240000000001"):
            with self.subTest(live_ver=live_ver):
                superseded, live = mod.is_superseded(5241344466401, _feed([live_ver]))
                self.assertFalse(superseded)
                self.assertEqual(live, int(live_ver))

    def test_malformed_or_missing_feed_fails_open(self) -> None:
        for payload in (None, "", "<not-xml", _feed([]), _feed(["abc"])):
            with self.subTest(payload=payload):
                superseded, live = mod.is_superseded(5241344466401, payload)
                self.assertFalse(superseded)
                self.assertIsNone(live)

    def test_main_writes_github_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "gh_out.txt"
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out_file)}), \
                    mock.patch.object(mod, "fetch_feed", return_value=_feed(["5246284756501"])):
                rc = mod.main(["--build", "5241344466401", "--feed", "https://example.invalid/appcast.xml"])
            self.assertEqual(rc, 0)
            self.assertEqual(out_file.read_text().strip(), "superseded=true")

    def test_main_fails_open_on_non_numeric_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_file = Path(tmp) / "gh_out.txt"
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out_file)}):
                rc = mod.main(["--build", "not-a-number", "--feed", "https://example.invalid/appcast.xml"])
            self.assertEqual(rc, 0)
            self.assertEqual(out_file.read_text().strip(), "superseded=false")

    def test_workflow_precheck_guards_heavy_steps_and_keeps_single_yield(self) -> None:
        data = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = data["jobs"]["build-nightly-deltas"]["steps"]
        by_name = {s.get("name"): s for s in steps if isinstance(s, dict) and s.get("name")}
        precheck = by_name["Skip when a newer build is already on the feed"]
        self.assertEqual(precheck.get("id"), "precheck-feed")
        self.assertIn("deltas-feed-superseded.py", precheck.get("run", ""))
        precheck_idx = steps.index(precheck)
        for guarded in (
            "Select Xcode",
            "Download published variant (parallel)",
            "Wait for API budget before the variant download action",
            "Download published variant",
            "Build the deltas without the key",
            "Upload the prebuilt deltas",
            "Upload the prebuilt deltas (retry)",
            "Give primary Nightlies first use of the signers",
        ):
            step = by_name[guarded]
            self.assertGreater(steps.index(step), precheck_idx, f"{guarded} must follow precheck-feed")
            self.assertIn("steps.precheck-feed.outputs.superseded != 'true'", str(step.get("if", "")))
        yield_steps = [s for s in steps if "nightly_deltas_yield.py" in str(s.get("run", ""))]
        self.assertEqual(len(yield_steps), 1)
        self.assertNotIn("precheck-feed", str(yield_steps[0].get("if", "")))


if __name__ == "__main__":
    unittest.main()
