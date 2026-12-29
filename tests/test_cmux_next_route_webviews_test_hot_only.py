"""Webview JS/TS unit tests beside hot webviews/src edits must not turn hot_only off.

cmux#87489 changed 6 webviews/src/*.ts files and webviews/test/perf-wave67.test.ts. live_apply.py classifies
webviews/test/* and *.test.ts(x) as no-app (they never ship in the app), so they fell into hot_only_layers's
rest list, hit WEBVIEW / BUNDLE_INPUTS (because webviews is in tree-inputs), and turned hot_only off.
Files read by any Swift test target (such as webviews/test/fixtures/new-tab-intents.json) still keep hot_only off.
"""
from __future__ import annotations

import json
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts" / "ci"
if str(SCRIPTS) not in sys.path:
    sys.path.insert(0, str(SCRIPTS))
import cmux_next_route as router  # noqa: E402


def _fake_live_apply() -> types.SimpleNamespace:
    def classify(items, _diffs):
        path = items[0][1]
        if path.startswith("webviews/test/") or path.endswith((".test.ts", ".test.tsx")):
            return {"verdict": "no-app"}
        if path.startswith("webviews/scripts/"):
            return {"verdict": "no-app"}
        if path.startswith("webviews/"):
            return {"verdict": "web-live"}
        return {"verdict": "rebuild"}
    return types.SimpleNamespace(classify=classify)


def _make_tree(tmp: Path) -> Path:
    pkg = tmp / "Packages" / "macOS" / "CmuxNext"
    pkg.mkdir(parents=True)
    (pkg / "ci-target-graph.json").write_text(json.dumps({
        "packages": {},
        "targets": {
            "CmuxNextApp": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextApp", "targets": [], "packages": [], "reads": []},
            "CmuxNextDaemon": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextDaemon", "targets": [], "packages": [], "reads": []},
            "CmuxNextMobile": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextMobile", "targets": [], "packages": [], "reads": []},
            "CmuxNextAgentPane": {"kind": "regular", "path": "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane", "targets": [], "packages": [], "reads": []},
            "CmuxNextAppTests": {"kind": "test", "path": "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests", "targets": ["CmuxNextApp"], "packages": [], "reads": ["webviews/test/fixtures/new-tab-intents.json"]},
        },
    }), encoding="utf-8")
    (tmp / "scripts" / "cmux-next").mkdir(parents=True)
    (tmp / "scripts" / "cmux-next" / "cmux-tui-tree-inputs.txt").write_text("tree webviews\n", encoding="utf-8")
    (tmp / "scripts" / "cmux-next" / "fast-tier.json").write_text(json.dumps({"entries": []}), encoding="utf-8")
    return tmp


class WebviewsTestHotOnlyTests(unittest.TestCase):
    def _route(self, changed: list[str]):
        with tempfile.TemporaryDirectory() as td:
            root = _make_tree(Path(td))
            with mock.patch.object(router, "live_apply_module", return_value=_fake_live_apply()), \
                 mock.patch.object(router, "daemon_graph", return_value=None):
                return router.route(root, "pull_request", changed, set())

    def test_pr87489_webviews_src_and_webviews_test_stays_hot_only(self) -> None:
        files = [
            "webviews/src/agent-session/acpmux/composer/videoFramePick.ts",
            "webviews/src/agent-session/acpmux/conversation/replyScan.ts",
            "webviews/src/agent-session/acpmux/mentionMenuModel.ts",
            "webviews/src/agent-session/acpmux/started/sessionHover.ts",
            "webviews/src/agent-session/acpmux/streamReveal.ts",
            "webviews/src/pages/feed/model.ts",
            "webviews/test/perf-wave67.test.ts",
        ]
        res = self._route(files)
        self.assertTrue(res.hot_only)
        self.assertEqual(sorted(res.hot_layers), ["web"])
        self.assertFalse(res.native)
        self.assertFalse(res.scheme)
        self.assertFalse(res.webview)

    def test_colocated_src_unit_test_beside_webviews_src_stays_hot_only(self) -> None:
        res = self._route(["webviews/src/pages/feed/model.ts", "webviews/src/pages/feed/model.test.ts"])
        self.assertTrue(res.hot_only)
        self.assertFalse(res.native)
        self.assertFalse(res.scheme)

    def test_webviews_test_alone_is_not_hot_only(self) -> None:
        res = self._route(["webviews/test/perf-wave67.test.ts"])
        self.assertFalse(res.hot_only)
        self.assertFalse(res.native)

    def test_swift_read_fixture_under_webviews_test_disables_hot_only(self) -> None:
        res = self._route(["webviews/src/pages/feed/model.ts", "webviews/test/fixtures/new-tab-intents.json"])
        self.assertFalse(res.hot_only)
        self.assertIn("CmuxNextAppTests", res.tests)

    def test_webviews_scripts_web_abi_and_swift_still_disable_hot_only(self) -> None:
        for extra in (
            "webviews/scripts/pages/gen-feature-tips.mjs",
            "webviews/src/web-abi.json",
            "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift",
        ):
            with self.subTest(extra=extra):
                res = self._route(["webviews/src/pages/feed/model.ts", extra])
                self.assertFalse(res.hot_only)
                self.assertTrue(res.native)


if __name__ == "__main__":
    unittest.main()
