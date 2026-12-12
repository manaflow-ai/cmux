#!/usr/bin/env python3
"""The look's planner (scripts/cmux-next/hot-verify.py plan) takes its web layer from the webview router.

cmux#56364 at 40124f05: the planner chose layers=rust while land-judge's webview_routes (the router,
scripts/ci/web_subareas.py classify_paths react_apps) routed schemas/settings/source/machines.json to the
webviews. live_apply filed schemas/ as no-app, so the look never showed the web the change makes. The planner now
asks the router itself, so the two never keep two lists.

    python3 tests/test_hot_verify_plan_web_routes.py
"""
from __future__ import annotations

import os
import importlib
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest import mock
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
if hv is None:
    hv = sys.modules.get('hot_verify')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
    if hv is None:
        _hv_spec = importlib.util.spec_from_file_location('hot_verify', ROOT / "scripts/cmux-next/hot-verify.py")
        hv = importlib.util.module_from_spec(_hv_spec)
        sys.modules['hot_verify'] = hv
        _hv_spec.loader.exec_module(hv)

SCHEMA = "schemas/settings/source/machines.json"
RUST = "cmux-tui/crates/acpmux/src/lib.rs"
# A docs path no webviews file names. The router routes every repository path a webviews file names as a quoted
# literal (web-bundle-key.py read_inputs, cmux#65643), so a common name is not docs-only: "docs/notes.md" is a
# fixture string in webviews/test/agent-pane-write-row-label.test.tsx and agent-session-refs.test.tsx, and the
# router rightly sent it to the webviews. This one is named only here, outside webviews/.
DOCS = "docs/hot-verify-plan-web-routes-docs-only.md"


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True).stdout.strip()


class PlanWebRoutes(unittest.TestCase):
    def plan(self, changed: list[str], parts: list[str]) -> dict:
        """hv.plan of a head that changes CHANGED over its base, with hot-apply's own rules faked to PARTS (as
        live_apply sorts the paths: schemas/ is no-app there) and the real webview router of this checkout."""
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git(repo, "init", "-q")
            git(repo, "config", "user.email", "t@example.com")
            git(repo, "config", "user.name", "t")
            (repo / "README").write_text("base\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "base")
            base = git(repo, "rev-parse", "HEAD")
            git(repo, "update-ref", f"refs/remotes/origin/{hv.BASE_BRANCH}", base)
            for path in changed:
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text("changed\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", "head")
            head = git(repo, "rev-parse", "HEAD")
            h = SimpleNamespace(
                _plan=lambda *a, **k: {"parts": parts, "left": {hv.LEFT_WEB: []}, "notes": [], "tree_key": "k",
                                       "published": True},
                abi_at=lambda repo, commit: 1, tree_key=lambda rules, commit: "k", published=lambda key: True)
            with mock.patch.object(hv, "hot", return_value=h), \
                    mock.patch.object(hv, "rules_for", return_value=ROOT), \
                    mock.patch.object(hv, "pins_differ", return_value=False):
                return hv.plan(repo, f"sha:{head}", base=base)

    def test_router_routes_the_settings_schema(self) -> None:
        self.assertEqual(hv.webview_routed(ROOT, [SCHEMA, RUST, DOCS]), [SCHEMA])

    def test_settings_schema_plans_the_web_layer(self) -> None:
        planned = self.plan([SCHEMA, RUST], ["rust"])
        self.assertIn("web", planned["layers"])
        self.assertIn("rust", planned["layers"])
        self.assertFalse(planned["needs_build"], planned["build"])

    def test_rust_only_change_still_plans_rust_alone(self) -> None:
        planned = self.plan([RUST], ["rust"])
        self.assertEqual(planned["layers"], ["rust"])

    def test_docs_only_change_plans_no_layer(self) -> None:
        # The fixture must stay a path the router leaves alone, or this test would check the fixture, not the plan.
        self.assertEqual(hv.webview_routed(ROOT, [DOCS]), [], f"a webviews file names {DOCS}: pick another")
        self.assertEqual(self.plan([DOCS], [])["layers"], [])

    def test_router_loads_on_a_python_with_no_tomllib(self) -> None:
        """`cmux app try` runs hot-verify.py on the Mac's own python3 (3.9 on macOS), which has no tomllib: the
        router's top-level `import tomllib` failed every try (team-dev-build-swap, hq#30355's row,
        ModuleNotFoundError at web_subareas.py:15). The router still routes; acpmux's crates just go unread."""
        with mock.patch.dict(sys.modules, {"tomllib": None, "hot_verify_web_subareas": None}):
            sys.modules.pop("hot_verify_web_subareas")
            self.assertEqual(hv.webview_routed(ROOT, [SCHEMA, RUST, DOCS]), [SCHEMA])
            router = sys.modules["hot_verify_web_subareas"]
            self.assertIsNone(router.tomllib)
            self.assertIsNone(router.acpmux_build_crates.__wrapped__(str(ROOT)))


if __name__ == "__main__":
    unittest.main()
