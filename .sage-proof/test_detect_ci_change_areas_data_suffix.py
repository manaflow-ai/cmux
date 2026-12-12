#!/usr/bin/env python3
"""A Python string naming a helper's data file does not run the helper.

The helper walk (ci_helper_areas in detect_ci_change_areas.py) follows every Python file whose strings
name a helper's stem. compile_preflight.py's ROUTER_MANIFEST = "scripts/ci/pr_router.json" read as a
run of pr_router.py, so the walk went on to cmux-next-compile-preflight.yml's web job and made
scripts/ci/owned_build_state.py every area (cmux tests/test_ci_change_areas.py
test_repository_helpers_route_by_where_they_run, 2026-12-12).
"""
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
if str(ROOT) not in sys.path:
    sys.path.insert(0, str(ROOT))
import detect_ci_change_areas as module  # noqa: E402


class DataSuffixNamesAnotherFile(unittest.TestCase):
    def test_a_data_file_of_the_same_stem_is_not_a_run(self):
        for source in (
            'ROUTER_MANIFEST = "scripts/ci/pr_router.json"\n',
            'TABLE = "ci/pr_router.toml"\n',
            'NOTES = "docs/pr_router.md"\n',
        ):
            with self.subTest(source=source):
                self.assertIs(module._python_names(source, "pr_router"), False)

    def test_the_script_itself_is_still_a_run(self):
        for source in (
            'RUN = ["python3", "scripts/ci/pr_router.py"]\n',
            'RUN = "python3 -m pr_router"\n',
            'import pr_router\n',
            'RUN = "scripts/ci/pr_router"\n',
        ):
            with self.subTest(source=source):
                self.assertIs(module._python_names(source, "pr_router"), True)

    def test_modules_only_still_needs_the_py_file(self):
        self.assertIs(module._python_names('X = "scripts/ci/pr_router.json"\n', "pr_router", modules_only=True), False)
        self.assertIs(module._python_names('X = "scripts/ci/pr_router.py"\n', "pr_router", modules_only=True), True)


if __name__ == "__main__":
    unittest.main()
