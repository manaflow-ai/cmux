"""ts_check runs a workspace that installs into another's directory after it (cmux#80967, 2026-12-11)."""
import importlib.util
import os
import sys
import unittest
from pathlib import Path

# Load this tree's gate by path: the changed-test runner puts ci-infra/stable's scripts/ci first on sys.path.
_SPEC = importlib.util.spec_from_file_location(
    "cmux_next_fast_gates_under_test", Path(__file__).resolve().parents[1] / "scripts" / "ci" / "cmux_next_fast_gates.py")
g = importlib.util.module_from_spec(_SPEC)
sys.modules[_SPEC.name] = g
_SPEC.loader.exec_module(g)


class TsWaves(unittest.TestCase):
    def test_frontends_web_waits_for_bindings(self):
        waves = g.ts_waves(["agent-chat", "cmux-tui-bindings-ts", "cmux-tui-frontends-web", "webviews"])
        self.assertEqual(waves, [["agent-chat", "cmux-tui-bindings-ts", "webviews"], ["cmux-tui-frontends-web"]])

    def test_alone_it_runs_at_once(self):
        self.assertEqual(g.ts_waves(["cmux-tui-frontends-web"]), [["cmux-tui-frontends-web"]])

    def test_every_after_name_is_a_workspace(self):
        for name, deps in g.TS_AFTER.items():
            self.assertIn(name, g.TS_WORKSPACES)
            for dep in deps:
                self.assertIn(dep, g.TS_WORKSPACES)

    def test_no_two_parallel_workspaces_share_an_install_dir(self):
        for wave in g.ts_waves(list(g.TS_WORKSPACES)):
            dirs = {os.path.normpath(g.TS_WORKSPACES[m][0]): m for m in wave}
            for n in wave:
                for step in g.TS_WORKSPACES[n][1]:
                    if step.startswith("cd "):
                        target = os.path.normpath(os.path.join(g.TS_WORKSPACES[n][0], step.split()[1]))
                        self.assertNotIn(target, dirs, f"{n} installs into {target} beside {dirs.get(target)}")


if __name__ == "__main__":
    unittest.main()
