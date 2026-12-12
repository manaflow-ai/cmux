#!/usr/bin/env python3
"""The short-timeout ratchet runs on every pull request that touches a file it scans, and judges only the new hits.

cmux#78738 (2026-12-09) fixed a red "Validate short timeout ratchet" on feat-cmux-next: pull requests that added a
short timeout in webviews/src/agent-session/, acpmux or the CmuxNext app merged with the ratchet's red unread. Its
only run was a step of `pr pipeline / linux`, which the router starts for some changes only, and that step was red
on the base, so every new hit was excused as "red on base too". scripts/ci/fast_gate_static_checks.py (the fast
gates' "static checks (changed inputs)" job, started for every pull request whose change selects a guard) now runs
it, routed by the script's own PATH_PREFIXES, and fails only on finding lines the base does not print.

fast_gate_static_checks.py reaches cmux's jobs from cmux-infra's ci-stable (RFD 0284). cmux-infra#3285 had deleted
scripts/ci/check_short_timeouts.py here while cmux's tests/test_short_timeout_guard.py still loads it by path;
test_the_script_is_here guards that, and cmux/check_deleted_still_referenced.py refuses the class.

Run: python3 -I cmux/tests/test_short_timeout_guard_runs_on_every_pr.py -v
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_static_checks as gate  # noqa: E402

NAME = "Validate short timeout ratchet"
SCRIPT = ROOT / "scripts/ci/check_short_timeouts.py"


def guard_names(changed: list[str]) -> list[str]:
    return [g[0] for g in gate.selected(changed)]


class ShortTimeoutGuardRoutes(unittest.TestCase):
    def test_the_script_is_here(self):
        # cmux's tests/test_short_timeout_guard.py loads scripts/ci/check_short_timeouts.py by path.
        self.assertTrue(SCRIPT.is_file(), f"{SCRIPT} is gone; cmux still loads it")

    def test_a_webview_only_pull_request_runs_it(self):
        self.assertIn(NAME, guard_names(["webviews/src/agent-session/useAgentSession.test.ts"]))

    def test_a_rust_only_and_a_swift_only_pull_request_run_it(self):
        for path in ("cmux-tui/crates/acpmux/src/hub_tests.rs",
                     "cmux-tui/crates/cmux-tui/src/cli/mesh_read.rs",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AgentPaneTests.swift"):
            self.assertIn(NAME, guard_names([path]), path)

    def test_every_scanned_prefix_and_its_own_files_route_it(self):
        import check_short_timeouts as sto
        for prefix in sto.PATH_PREFIXES:
            self.assertIn(NAME, guard_names([prefix + "x.ts"]), prefix)
        for path in ("scripts/ci/check_short_timeouts.py", "tests/short-timeout-allowlist.json",
                     "tests/test_short_timeout_guard.py"):
            self.assertIn(NAME, guard_names([path]), path)
        for path in ("docs/x.md", "webviews/src/settings/x.ts", "cmux-tui/crates/other/src/x.rs"):
            self.assertNotIn(NAME, guard_names([path]), path)

    def test_it_runs_the_trees_script_and_allowlist(self):
        argv = next(g[1] for g in gate.GUARDS if g[0] == NAME)
        self.assertIn("scripts/ci/check_short_timeouts.py", argv)
        self.assertIn("{root}/tests/short-timeout-allowlist.json", argv)


class ShortTimeoutGuardJudges(unittest.TestCase):
    def tree(self, tmp: str, source: str) -> Path:
        root = Path(tmp)
        (root / "tests").mkdir()
        (root / "tests/short-timeout-allowlist.json").write_text('{"about": "x", "allow": {}}\n')
        # Each guard runs the tree's own script, as the gate's exports of the base and merge trees hold it.
        (root / "scripts/ci").mkdir(parents=True)
        (root / "scripts/ci/check_short_timeouts.py").write_text(SCRIPT.read_text())
        f = root / "webviews/src/agent-session/send.ts"
        f.parent.mkdir(parents=True)
        f.write_text(source)
        env = {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "PATH": "/usr/bin:/bin:/usr/local/bin"}
        subprocess.run(["git", "init", "-q"], cwd=root, check=True, env=env)
        subprocess.run(["git", "add", "-A"], cwd=root, check=True, env=env)
        return root

    def test_a_new_short_timeout_is_a_finding_and_a_reasoned_one_is_not(self):
        argv = next(g[1] for g in gate.GUARDS if g[0] == NAME)
        with tempfile.TemporaryDirectory() as tmp:
            rc, out, _ = gate.run(argv, self.tree(tmp, "const sendTimeoutMs = 5000;\n"))
        self.assertEqual(rc, 1, out)
        self.assertIn("webviews/src/agent-session/send.ts", out)
        with tempfile.TemporaryDirectory() as tmp:
            rc, out, _ = gate.run(argv, self.tree(tmp, "// timeout: the server answers within a second\n"
                                                       "const sendTimeoutMs = 5000;\n"))
        self.assertEqual(rc, 0, out)


class ReasonComment(unittest.TestCase):
    # DX's matcher fix (cmux 310a3e3a): cmux#75945's host_broker_forward.rs and cmux#78191's mesh_read.rs each gave
    # their timeout a reason that wrapped onto a second line or sat above `#[cfg(...)]`; the guard read only the
    # line above.
    def test_a_reason_comment_counts_across_its_own_wrapped_lines_and_attributes(self) -> None:
        import check_short_timeouts as guard
        rel = "cmux-tui/crates/acpmux/src/cli/x.rs"
        for annotated in (
            "// timeout: a client reads the answer once its write ends; one that never\n"
            "// stops writing holds this task no longer than this.\n"
            "const DRAIN_WAIT: Duration = Duration::from_secs(2);\n",
            "/// How long a read waits.\n// timeout: the hub message after it has its own wait.\n"
            "#[cfg(feature = \"hub-carrier\")]\nconst DIRECT_WAIT: Duration = Duration::from_secs(15);\n",
        ):
            with self.subTest(annotated=annotated):
                self.assertEqual(guard.scan_source(annotated, rel), [])
        # A reason above a code line belongs to that code, not to the timeout after it.
        unrelated = "// timeout: the first wait's reason\nlet a = 1;\nconst B_WAIT: Duration = Duration::from_secs(2);\n"
        self.assertEqual([hit["line"] for hit in guard.scan_source(unrelated, rel)], [3])


if __name__ == "__main__":
    unittest.main()
