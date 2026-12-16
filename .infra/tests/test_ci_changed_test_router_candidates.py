#!/usr/bin/env python3
"""Changed-test routing keeps its decisions while parsing only eligible workflow texts."""
from __future__ import annotations

import sys
import tempfile
from pathlib import Path
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import changed_test_files as ctf  # noqa: E402

TEST = "rust/tests/safety.rs"
CONFIG = {"allow": "allow.txt", "suites": [], "runners": {"rust": r"\bcargo test\b"}}


def workflow(command, filter_yaml="", event="pull_request"):
    return f"name: fixture\non:\n  {event}:{filter_yaml}\njobs:\n  check:\n    runs-on: ubuntu-latest\n    steps:\n      - run: {command}\n"


def route(workflows, path=TEST):
    files = {f".github/workflows/{name}.yml": text for name, text in workflows}
    files[path] = ""
    return ctf.route([path], root=ROOT, exists=lambda p: p in files,
                     read=files.get, files=list(files), config=CONFIG)


class CandidateRouting(unittest.TestCase):
    def test_unrelated_workflow_yaml_is_never_parsed(self):
        irrelevant = [(str(i), workflow(f"echo irrelevant-{i}")) for i in range(270)]
        relevant = workflow("cargo test --locked")
        with patch.object(ctf, "pr_filters", wraps=ctf.pr_filters) as parser:
            verdict = route(irrelevant + [("match", relevant)])
            self.assertEqual(verdict["routed"][TEST],
                             ".github/workflows/match.yml starts for it and runs rust tests")
            self.assertEqual(parser.call_count, 1)
            parser.assert_called_once_with(relevant)

    def test_runner_scans_are_reused_but_yaml_already_has_a_cache(self):
        second = "rust/tests/other.rs"
        irrelevant = workflow("echo irrelevant")
        matching = workflow("cargo test --locked")
        excluded = workflow("cargo test --locked", '\n    paths: ["elsewhere/**"]')
        files = {".github/workflows/irrelevant.yml": irrelevant,
                 ".github/workflows/excluded.yml": excluded,
                 ".github/workflows/match.yml": matching, TEST: "", second: ""}
        ctf.pr_filters.cache_clear()
        self.addCleanup(ctf.pr_filters.cache_clear)
        with patch.object(ctf.re, "search", wraps=ctf.re.search) as search:
            for expected_calls in (3, 6):
                verdict = ctf.route([TEST, second], root=ROOT, exists=lambda p: p in files,
                                    read=files.get, files=list(files), config=CONFIG)
                self.assertEqual(set(verdict["routed"]), {TEST, second})
                self.assertEqual(verdict["unmapped"], [])
                scans = [call for call in search.call_args_list
                         if call.args[0] == CONFIG["runners"]["rust"]]
                self.assertEqual(len(scans), expected_calls)
                self.assertEqual(ctf.pr_filters.cache_info().misses, 2)

    def test_runner_cache_is_keyed_by_pattern_and_literal_paths_still_win(self):
        go_test = "tools/other_test.go"
        second = "rust/tests/other.rs"
        named = workflow(f"echo {TEST}")
        both = workflow("cargo test")
        files = {".github/workflows/named.yml": named,
                 ".github/workflows/both.yml": both, TEST: "", second: "", go_test: ""}
        config = {**CONFIG, "runners": {**CONFIG["runners"], "go": r"\bgo test\b"}}
        verdict = ctf.route([TEST, second, go_test], root=ROOT, exists=lambda p: p in files,
                            read=files.get, files=list(files), config=config)
        self.assertEqual(verdict["routed"][TEST],
                         ".github/workflows/named.yml names it and starts for it")
        self.assertEqual(verdict["routed"][second],
                         ".github/workflows/both.yml starts for it and runs rust tests")
        self.assertEqual(verdict["unmapped"], [go_test])

    def test_literal_path_can_route_without_runner_and_wins_in_order(self):
        named = workflow(f"echo {TEST}")
        other = workflow("cargo test")
        self.assertEqual(route([("named", named), ("runner", other)])["routed"][TEST],
                         ".github/workflows/named.yml names it and starts for it")
        self.assertEqual(route([("runner", other), ("named", named)])["routed"][TEST],
                         ".github/workflows/runner.yml starts for it and runs rust tests")

    def test_candidate_still_needs_a_matching_pull_request_filter(self):
        candidates = [
            ("push", workflow("cargo test", event="push")),
            ("excluded", workflow("cargo test", '\n    paths: ["rust/**", "!rust/tests/**"]')),
            ("ignored", workflow("cargo test", '\n    paths-ignore: ["rust/**"]')),
            ("malformed", "on: [broken\ncargo test"),
            ("include", workflow("cargo test", '\n    paths: ["rust/**", "!rust/tests/**", "rust/tests/safety.rs"]')),
        ]
        self.assertEqual(route(candidates)["routed"][TEST],
                         ".github/workflows/include.yml names it and starts for it")
        self.assertEqual(route(candidates[:-1])["unmapped"], [TEST])

    def test_glob_cache_does_not_change_ordered_negation(self):
        ctf._glob_regex.cache_clear()
        patterns = ["rust/**", "!rust/tests/**", "rust/tests/safety.rs"]
        for _ in range(10):
            self.assertTrue(ctf.admits(patterns, TEST))
            self.assertFalse(ctf.admits(patterns, "rust/tests/other.rs"))
            self.assertFalse(ctf.admits(patterns, TEST, ignore=True))
        info = ctf._glob_regex.cache_info()
        self.assertEqual(info.misses, 3)
        self.assertGreater(info.hits, 0)


class RegistryReaderIdentity(unittest.TestCase):
    PATH = "tests/test_registry_probe.py"

    def checkout(self, root, registry_name, lane):
        registry = root / "tests" / "test-execution.d"
        registry.mkdir(parents=True)
        (registry / registry_name).write_text(
            f'[[test]]\npath = "{self.PATH}"\nlane = "{lane}"\n'
        )
        (root / self.PATH).write_text("import unittest\n")
        return root

    def test_route_and_command_use_registry_of_the_requested_checkout(self):
        with tempfile.TemporaryDirectory() as tmp:
            head = self.checkout(Path(tmp) / "head", "head-only.toml", "linux-guard")
            base = self.checkout(Path(tmp) / "base", "base-only.toml", "macos-native")
            # Make the script checkout explicitly different from the replay checkout.
            with patch.object(ctf, "ROOT_GUESS", head):
                for _ in range(3):
                    self.assertEqual(ctf.route([self.PATH], root=head)["run"], [self.PATH])
                    self.assertIn(self.PATH, ctf.route([self.PATH], root=base)["allowed"])
                    self.assertEqual(ctf._command(self.PATH, head)[1], head)
                    self.assertIsNone(ctf._command(self.PATH, base))

    def test_registry_cache_reuses_only_the_same_reader(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = self.checkout(Path(tmp), "registry.toml", "linux-guard")
            first = ctf.disk(root)
            original = ctf._registry(first)
            self.assertIs(ctf._registry(first), original)
            (root / "tests" / "test-execution.d" / "registry.toml").write_text(
                f'[[test]]\npath = "{self.PATH}"\nlane = "macos-native"\n'
            )
            second = ctf.disk(root)
            self.assertEqual(ctf._registry(second)[self.PATH]["lane"], "macos-native")
            self.assertEqual(original[self.PATH]["lane"], "linux-guard")
            self.assertIsNot(ctf._registry(second), original)


if __name__ == "__main__":
    unittest.main()
