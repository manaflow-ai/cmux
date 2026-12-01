#!/usr/bin/env python3
"""check-fixture-daemon-capabilities.py: a test's stand-in daemon advertises what its commands need.

LayoutSizeCommandsTests' stand-in answered `set-viewport-pane-width` without advertising
`viewport-column-resize-v1`, which the generated SetColumnWidthRequest requires (#56679), so the
app refused to send it and the daemon tests were red on feat-cmux-next until #69977. This test runs
the check on the tree, and on that stand-in before and after #69977's fix in a scratch repo.
"""
from __future__ import annotations

import importlib.util
import shutil
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "check-fixture-daemon-capabilities.py"

STAND_IN = '''import Testing

struct LayoutSizeCommandsTests {
    private static let fixture = #"""
    import json, sys
    serves = sys.argv[1] == 'yes'
    for line in sys.stdin:
        frame = json.loads(line)
        cmd = frame.get('cmd')
        if cmd == 'identify':
            result = {'app':'cmux-tui','protocol':12,
                'capabilities':CAPABILITIES}
        elif cmd in ('set-layout-sizes', 'set-viewport-pane-width', 'set-split-ratio'):
            result = {}
        print(json.dumps({'id': frame.get('id'), 'ok': True, 'data': result}), flush=True)
    """#
}
'''

BEFORE_69977 = "['layout-sizes-batch-v1'] if serves else []"
AFTER_69977 = "['viewport-column-resize-v1'] + (['layout-sizes-batch-v1'] if serves else [])"


def load():
    spec = importlib.util.spec_from_file_location("check_fixture_daemon_capabilities", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FixtureDaemonCapabilitiesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.check = load()

    def scratch(self, swift: str) -> Path:
        repo = Path(tempfile.mkdtemp(prefix="fixture-capabilities-"))
        self.addCleanup(shutil.rmtree, repo)
        for relative in (self.check.SCHEMA, self.check.BINDINGS):
            (repo / relative).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / relative, repo / relative)
        tests = repo / self.check.TESTS / "CmuxNextDaemonTests"
        tests.mkdir(parents=True)
        (tests / "LayoutSizeCommandsTests.swift").write_text(swift, encoding="utf-8")
        return repo

    def test_the_tree_passes(self):
        self.assertEqual(self.check.findings(ROOT), [])

    def test_set_viewport_pane_width_is_gated(self):
        self.assertEqual(self.check.gated_commands(ROOT).get("set-viewport-pane-width"), "viewport-column-resize-v1")

    def test_the_stand_in_before_69977_is_refused(self):
        found = self.check.findings(self.scratch(STAND_IN.replace("CAPABILITIES", BEFORE_69977)))
        self.assertEqual(len(found), 1, found)
        self.assertIn("`set-viewport-pane-width`", found[0])
        self.assertIn("`viewport-column-resize-v1`", found[0])
        self.assertIn("LayoutSizeCommandsTests.swift:4:", found[0])

    def test_the_stand_in_after_69977_passes(self):
        self.assertEqual(self.check.findings(self.scratch(STAND_IN.replace("CAPABILITIES", AFTER_69977))), [])

    def test_a_marked_refusal_passes(self):
        swift = STAND_IN.replace("CAPABILITIES", BEFORE_69977).replace(
            "    for line in sys.stdin:", "    # fixture-capability-unadvertised: set-viewport-pane-width\n    for line in sys.stdin:")
        self.assertEqual(self.check.findings(self.scratch(swift)), [])

    def test_main_exits_one_on_a_finding(self):
        repo = self.scratch(STAND_IN.replace("CAPABILITIES", BEFORE_69977))
        self.assertEqual(self.check.main(["--repo", str(repo)]), 1)
        self.assertEqual(self.check.main(["--repo", str(self.scratch(STAND_IN.replace("CAPABILITIES", AFTER_69977)))]), 0)


if __name__ == "__main__":
    unittest.main()
