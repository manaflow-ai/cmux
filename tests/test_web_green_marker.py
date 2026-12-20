"""web_subareas.green_key: the reuse key of a pull request's React inputs (ci500k)."""

import importlib.util
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
# tests/script_module.py, loaded by path: one module object per script file across test files.
_script_module_spec = importlib.util.spec_from_file_location(
    "_script_module", __import__("pathlib").Path(__file__).resolve().parents[1] / "tests" / "script_module.py")
_script_module = importlib.util.module_from_spec(_script_module_spec)
_script_module_spec.loader.exec_module(_script_module)
web_subareas = _script_module.load(ROOT / "scripts/ci/web_subareas.py", "web_subareas")


def git(cwd, *args):
    subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args], cwd=cwd, check=True, capture_output=True)


def commit(cwd, files, message):
    for name, text in files.items():
        path = Path(cwd, name)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
    git(cwd, "add", "-A")
    git(cwd, "commit", "-m", message)


class GreenKeyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name)
        git(self.repo, "init", "-q")
        # an empty scripts/cmux-next/web-bundle-key.py is absent here: the matcher is None, the declared prefixes decide
        commit(self.repo, {"webviews/a.ts": "1", "Sources/a.swift": "1", "cmux-tui/x.rs": "1"}, "base")

    def key(self, kind):
        old = os.getcwd()
        os.chdir(self.repo)
        try:
            web_subareas.web_bundle_input_matcher.cache_clear()
            return web_subareas.green_key(kind, self.repo)
        finally:
            os.chdir(old)

    def merge_with(self, files):
        """Move to a child commit, the way a PR's merge commit is a child of its base."""
        commit(self.repo, files, "merge")

    def test_non_react_change_keeps_key(self):
        self.merge_with({"Sources/a.swift": "2"})
        before = self.key("react")
        self.merge_with({"Sources/a.swift": "3"})
        self.assertEqual(before, self.key("react"))
        self.assertNotEqual(before, "")

    def test_react_change_moves_key(self):
        self.merge_with({"Sources/a.swift": "2"})
        before = self.key("react")
        self.merge_with({"webviews/a.ts": "2"})
        self.assertNotEqual(before, self.key("react"))

    def test_parent_react_change_moves_key(self):
        self.merge_with({"Sources/a.swift": "2"})
        before = self.key("react")
        # same head inputs, different merge parent inputs
        git(self.repo, "reset", "-q", "--hard", "HEAD~1")
        commit(self.repo, {"webviews/b.ts": "1"}, "parent")
        commit(self.repo, {"Sources/a.swift": "2"}, "merge")
        self.assertNotEqual(before, self.key("react"))

    def test_cmux_tui_moves_agent_key_only(self):
        self.merge_with({"Sources/a.swift": "2"})
        react, agent = self.key("react"), self.key("agent")
        self.merge_with({"cmux-tui/x.rs": "2"})
        self.assertEqual(react, self.key("react"))
        self.assertNotEqual(agent, self.key("agent"))

    def test_workflow_wires_markers(self):
        text = (ROOT / ".github/workflows/ci-web.yml").read_text()
        for needle in (
            "webviews-react-green-${{ steps.scope.outputs.react_key }}",
            "webviews-react-green-${{ needs.web-subarea-scope.outputs.react_key }}",
            "webviews-agent-green-${{ steps.scope.outputs.agent_key }}",
            "webviews-agent-green-${{ needs.web-subarea-scope.outputs.agent_key }}",
            "react_apps: ${{ steps.reuse.outputs.react_apps }}",
        ):
            self.assertIn(needle, text)
        # a full-ci pull request never reuses a marker (since the one-shot full-ci rule: the label skips the
        # lookup for a non-feat-cmux-next base, the labeled event itself, or CI_FULL_CI_ONE_SHOT=0)
        self.assertEqual(text.count("&& !(contains(github.event.pull_request.labels.*.name, 'full-ci') && "
                                    "(github.event.pull_request.base.ref != 'feat-cmux-next' || "
                                    "(github.event.action == 'labeled' && github.event.label.name == 'full-ci') || "
                                    "(vars.CI_FULL_CI_ONE_SHOT || '1') == '0')) }}\n        continue-on-error: true\n"
                                    "        uses: actions/cache/restore"), 2)


if __name__ == "__main__":
    unittest.main()
