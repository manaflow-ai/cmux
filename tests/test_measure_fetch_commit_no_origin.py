"""A measure script that fetches a commit by SHA must not need an `origin` remote.

A fleet step's source is a shallow tree with no `origin` (step-source-shallow-v1), so `git fetch origin SHA`
alone fails there with "'origin' does not appear to be a git repository" and the before arm never runs
(cmux#58752's bench died that way on an exclusive Mac after 4 h in the queue). Fetch the commit with
measure_fetch_commit (scripts/measure/fetch-commit.sh), or follow the origin fetch with one from the public
repository (https://github.com/manaflow-ai/cmux.git, $CMUX_MEASURE_FETCH_URL or a $fetch_url holding it) in
the same command. Branch fetches (a literal branch name, a refspec, a $base) are not commits and pass.
"""
import pathlib
import re
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = pathlib.Path(__file__).resolve().parents[1]
# `fetch ... origin X` where X is a 40-hex literal or a quoted variable that is not a base branch.
COMMIT_FROM_ORIGIN = re.compile(
    r"\bfetch\b[^|;&]*?\sorigin\s+(?:[0-9a-f]{40}\b|\"\$\{?(?![A-Za-z_]*(?:base|BASE))[A-Za-z_0-9]+\}?\")"
)
FALLBACK = re.compile(r"github\.com/manaflow-ai/cmux|CMUX_MEASURE_FETCH_URL|\$\{?fetch_url\b")


def logical_lines(text):
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        start, line = i, lines[i]
        # A command continues past a trailing backslash, and past a trailing `||`, `&&` or `|` (cu-pointer-stays.sh puts
        # its public-repository fallback on the line after `... origin "$engine_ref" 2>/dev/null ||`).
        while i + 1 < len(lines) and (line.endswith("\\") or re.search(r"(\|\||&&|\|)\s*$", line)):
            i += 1
            line = (line[:-1] if line.endswith("\\") else line + " ") + lines[i]
        yield start + 1, line
        i += 1


def offenders():
    bad = []
    for path in sorted((ROOT / "scripts/measure").rglob("*.sh")):
        if path.name == "fetch-commit.sh":
            continue
        for number, line in logical_lines(path.read_text()):
            if line.lstrip().startswith("#") or not COMMIT_FROM_ORIGIN.search(line):
                continue
            if not FALLBACK.search(line):
                bad.append(f"{path.relative_to(ROOT)}:{number}")
    return bad


class MeasureFetchCommitNoOrigin(unittest.TestCase):
    def test_commit_fetches_fall_back_to_the_public_repository(self):
        bad = offenders()
        self.assertEqual(bad, [], "fetch the commit with measure_fetch_commit (scripts/measure/fetch-commit.sh): " + ", ".join(bad))

    def test_detector_catches_a_bare_origin_fetch(self):
        self.assertTrue(COMMIT_FROM_ORIGIN.search('git fetch -q --depth=1 origin "$sha"'))
        self.assertTrue(COMMIT_FROM_ORIGIN.search("git fetch --no-tags --depth=1 origin " + "a" * 40))
        self.assertFalse(COMMIT_FROM_ORIGIN.search('git fetch -q origin "${base#origin/}"'))
        self.assertFalse(COMMIT_FROM_ORIGIN.search("git fetch -q origin feat-cmux-next main"))

    def test_a_fallback_after_a_trailing_or_counts(self):
        text = 'git fetch -q origin "$sha" 2>/dev/null ||\n  git fetch -q https://github.com/manaflow-ai/cmux.git "$sha"\n'
        joined = [line for _, line in logical_lines(text) if line.strip()]
        self.assertEqual(len(joined), 1)
        self.assertTrue(FALLBACK.search(joined[0]))


if __name__ == "__main__":
    unittest.main()
