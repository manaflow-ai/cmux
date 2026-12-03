#!/usr/bin/env python3
"""The detector for "a PR edits a file a shell guard reads, and the guard does not run" (shell_guards_reading_changes.py)."""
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
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import shell_guards_reading_changes as step  # noqa: E402


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


WORKFLOW = "jobs:\n  g:\n    steps:\n      - run: bash tests/test_a.sh\n      - run: ./tests/test_b.sh\n"


class SelectTests(unittest.TestCase):
    def test_a_path_behind_a_root_variable_selects_the_guard(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, ".github/workflows/nightly.yml": "x",
                     "tests/test_a.sh": 'grep -q zig "$ROOT/.github/workflows/nightly.yml"\n',
                     "tests/test_b.sh": "true\n"})
        self.assertEqual([g for g, _ in step.select([".github/workflows/nightly.yml"], root)], ["tests/test_a.sh"])

    def test_a_spelled_helper_script_is_followed(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW,
                     "tests/test_a.sh": "source tests/lib/helper.sh\n",
                     "tests/lib/helper.sh": 'cat "${REPO_ROOT}/scripts/install-zig-ci.sh"\n',
                     "scripts/install-zig-ci.sh": "x", "tests/test_b.sh": "true\n"})
        self.assertIn("tests/test_a.sh", dict(step.select(["scripts/install-zig-ci.sh"], root)))

    def test_autofix_reads_the_supplied_tree_without_following_symlinks(self) -> None:
        root = tree({step.WORKFLOW: WORKFLOW, step.INPUTS: "stale\n",
                     "tests/test_a.sh": "source tests/lib/helper.bash\nsource tests/lib/linked.bash\n",
                     "tests/lib/helper.bash": "cat scripts/ci/good.py\n",
                     "tests/test_b.sh": "true\n"})
        with tempfile.TemporaryDirectory() as directory:
            outside = Path(directory) / "outside.bash"
            outside.write_text("cat scripts/ci/outside.py\n")
            (root / "tests/lib/linked.bash").symlink_to(outside)
            subprocess.run([sys.executable, "-I", step.__file__, "--root", str(root), "--write"], check=True)
        output = (root / step.INPUTS).read_text()
        self.assertIn("scripts/ci/good.py\n", output)
        self.assertNotIn("scripts/ci/outside.py\n", output)

    def test_a_guard_selects_itself_and_nothing_unrelated(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": "true\n",
                     "tests/test_b.sh": "cat docs/x.md\n", "docs/x.md": "x", "docs/y.md": "y"})
        self.assertEqual([g for g, _ in step.select(["tests/test_a.sh", "docs/y.md"], root)], ["tests/test_a.sh"])

    def test_a_guard_ci_guards_does_not_run_is_not_selected(self) -> None:
        root = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": "true\n",
                     "tests/test_b.sh": "true\n", "tests/test_c.sh": "cat docs/x.md\n", "docs/x.md": "x"})
        self.assertEqual(step.select(["docs/x.md"], root), [])

    def test_a_file_a_guard_spells_before_it_exists_routes_the_pull_request_that_adds_it(self) -> None:
        # cmux#70115 made a guard spell scripts/ci/check_runs_on_pools.py and #70777 generated the map a minute
        # apart; a path counted only once tracked, so the change that made it real changed the map with no step to
        # judge it. A not-yet-tracked path under tests/, scripts/, ci/ or .github/ that names a file counts now.
        guard = "grep -q x scripts/ci/new_check.py\nls scripts/ci/*.sh scripts/ci/dir/ docs/later.md\n"
        before = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": guard,
                       "tests/test_b.sh": "true\n"})
        self.assertIn("scripts/ci/new_check.py\n", step.render(before))
        self.assertEqual(dict(step.select(["scripts/ci/new_check.py"], before)),
                         {"tests/test_a.sh": ["scripts/ci/new_check.py"]})
        # Globs, directories and paths outside those trees stay out.
        for absent in ("scripts/ci/*.sh", "scripts/ci/dir", "docs/later.md"):
            self.assertNotIn(f"{absent}\n", step.render(before))
        # Adding the file leaves the map as it was: no drift for the next pull request.
        after = tree({".github/workflows/ci-guards.yml": WORKFLOW, "tests/test_a.sh": guard,
                      "tests/test_b.sh": "true\n", "scripts/ci/new_check.py": "x"})
        self.assertEqual(step.render(before), step.render(after))

    def test_the_real_tree(self) -> None:
        got = dict(step.select([".github/workflows/nightly.yml", "scripts/install-zig-ci.sh"]))
        self.assertIn("tests/test_ci_universal_release_settings.sh", got)
        self.assertIn("tests/test_install_zig_ci_no_sudo.sh", got)

    def test_every_shell_guard_of_ci_guards_is_covered(self) -> None:
        text = (ROOT / step.WORKFLOW).read_text()
        named = {g for g in step.GUARD.findall(text) if (ROOT / g).is_file()}
        self.assertEqual(set(step.guards()), named)
        self.assertTrue(all(g in r for g, r in step.reads().items()), "a guard must route on its own file")

    def test_the_step_inputs_are_exactly_the_derived_reads(self) -> None:
        self.assertEqual((ROOT / step.INPUTS).read_text(), step.render(),
                         f"{step.INPUTS} drifted from what the shell guards read: "
                         "python3 scripts/ci/shell_guards_reading_changes.py --write")

    def test_the_step_routes_by_a_derived_read_on_a_pull_request(self) -> None:
        import ci_steps
        got = ci_steps.route(ci_steps.load(), ["scripts/install-zig-ci.sh"], pr_scope=True)
        self.assertIn("shell-guards-reading-changes", got["linux"])


if __name__ == "__main__":
    unittest.main()
