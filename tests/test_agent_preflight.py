#!/usr/bin/env python3
"""Unit, differential, and workflow-policy tests for scripts/cmux-next/agent_preflight.py."""
from __future__ import annotations

import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import io
import tempfile
import urllib.error
import unittest
from typing import Any
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT_DIR = ROOT / "scripts" / "cmux-next"
WORKFLOW = ROOT / ".github" / "workflows" / "agent-preflight.yml"
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

import agent_preflight as ap  # noqa: E402


def _git(repo: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test Bot",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test Bot",
        "GIT_COMMITTER_EMAIL": "test@example.com",
        "GIT_CONFIG_NOSYSTEM": "1",
    }
    proc = subprocess.run(
        ["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", *args],
        capture_output=True,
        text=True,
        env=env,
        check=True,
    )
    return proc.stdout.strip()


def _make_repo(base_files: dict[str, str], head_files: dict[str, str]) -> tuple[Path, str, str]:
    tmp = Path(tempfile.mkdtemp(prefix="agent-preflight-test-"))
    _git(tmp, "init", "-q")
    for rel, content in base_files.items():
        path = tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(tmp, "add", "-A")
    _git(tmp, "commit", "-q", "-m", "base")
    base_sha = _git(tmp, "rev-parse", "HEAD")

    for rel, content in head_files.items():
        path = tmp / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    _git(tmp, "add", "-A")
    _git(tmp, "commit", "-q", "-m", "head")
    head_sha = _git(tmp, "rev-parse", "HEAD")
    return tmp, base_sha, head_sha


class AgentPreflightUnitTests(unittest.TestCase):
    def test_merge_readiness_states(self) -> None:
        sha = "a" * 40
        # 1. MERGED
        m = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": True, "merge_commit_sha": "b" * 40},
            check_runs=[],
            statuses=[],
        )
        self.assertEqual(m["verdict"], "MERGED")
        self.assertEqual(m["merge_commit_sha"], "b" * 40)

        # 2. PASS (all checks green, no holds, advisory red ignored)
        p = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": False, "draft": False, "mergeable": True, "mergeable_state": "clean", "labels": [{"name": "risk:low"}]},
            check_runs=[
                {"id": 1, "name": "clippy (changed cmux-tui packages)", "status": "completed", "conclusion": "success"},
                {"id": 2, "name": "PR checks (advisory)", "status": "completed", "conclusion": "failure"},
                {"id": 3, "name": "agent-preflight", "status": "completed", "conclusion": "failure"},
            ],
            statuses=[{"context": "cmux-next/fast-gates", "state": "success"}],
        )
        self.assertEqual(p["verdict"], "PASS")
        self.assertTrue(p["ready"])

        # 3. BLOCKED on risk:high without SHIP receipt
        b_high = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": False, "draft": False, "mergeable": True, "labels": [{"name": "risk:high"}], "body": "no receipt"},
            check_runs=[],
            statuses=[],
            comments_text=[],
        )
        self.assertEqual(b_high["verdict"], "BLOCKED")
        self.assertIn("risk_high_needs_ship_receipt", b_high["holds"])

        # 4. PASS on risk:high WITH exact SHIP receipt on head SHA
        p_high = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": False, "draft": False, "mergeable": True, "labels": [{"name": "risk:high"}], "body": ""},
            check_runs=[],
            statuses=[],
            comments_text=[f"Review (reviewer): SHIP at {sha}"],
        )
        self.assertEqual(p_high["verdict"], "PASS")
        self.assertEqual(p_high["holds"], [])

        # 5. BLOCKED on pending check + HOLD: line + hold label
        b_hold = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": False, "draft": False, "mergeable": True, "labels": [{"name": "hold:manual"}], "body": "HOLD: wait for Leo"},
            check_runs=[{"id": 10, "name": "cmux-next / build", "status": "in_progress", "conclusion": None}],
            statuses=[],
        )
        self.assertEqual(b_hold["verdict"], "BLOCKED")
        self.assertIn("hold_label:hold:manual", b_hold["holds"])
        self.assertIn("body_hold", b_hold["holds"])
        self.assertIn("cmux-next / build", b_hold["pending_checks"])

        # 6. NEEDS_FIX on merge conflicts
        nf = ap.evaluate_merge_readiness(
            head_sha=sha,
            parity_failed=False,
            pr_meta={"merged": False, "draft": False, "mergeable": False, "mergeable_state": "dirty", "labels": []},
            check_runs=[],
            statuses=[],
        )
        self.assertEqual(nf["verdict"], "NEEDS_FIX")
        self.assertTrue(nf["has_conflicts"])

    def test_render_check_run_contains_valid_fenced_json_and_annotations(self) -> None:
        result = {
            "schema_version": ap.SCHEMA_VERSION,
            "verdict": "NEEDS_FIX",
            "pr": 42,
            "head_sha": "c" * 40,
            "base_ref": "feat-cmux-next",
            "base_sha": "d" * 40,
            "changed_files_count": 1,
            "duration_ms": 120,
            "checks": [{"name": "cargo-toml", "status": "fail", "duration_ms": 10}],
            "diagnostics": [{
                "check": "cargo-toml",
                "severity": "error",
                "file": "cmux-tui/Cargo.toml",
                "line": 7,
                "message": "duplicate key",
                "fix_hint": "Remove duplicate key",
                "autofixable": False,
            }],
            "autofix": {"available": False, "files": [], "label": "autofix", "workflow": "pr-format-autofix.yml"},
            "merge_readiness": {"ready": False, "merged": False, "has_conflicts": False, "holds": [], "failing_checks": [], "pending_checks": []},
            "next_action": "Fix 1 parity issue(s) in: cargo-toml, then push.",
        }
        payload = ap.render_check_run(result)
        self.assertEqual(payload["name"], "agent-preflight")
        self.assertEqual(payload["conclusion"], "failure")
        self.assertTrue(payload["output"]["title"].startswith("NEEDS_FIX —"))
        self.assertEqual(len(payload["output"]["annotations"]), 1)
        self.assertEqual(payload["output"]["annotations"][0]["path"], "cmux-tui/Cargo.toml")
        self.assertEqual(payload["output"]["annotations"][0]["start_line"], 7)
        m = re.search(r"```json\n(.*?)\n```", payload["output"]["summary"], re.S)
        self.assertIsNotNone(m)
        parsed = json.loads(m.group(1))
        self.assertEqual(parsed["schema_version"], "agent-preflight/v1")
        self.assertEqual(parsed["verdict"], "NEEDS_FIX")
        self.assertEqual(parsed["diagnostics"][0]["file"], "cmux-tui/Cargo.toml")


class AgentPreflightDifferentialTests(unittest.TestCase):
    """Differential tests proving every local pre-commit / pre-push failure class produces an exact Check Run verdict."""

    def _run_case(self, base_files: dict[str, str], head_files: dict[str, str], **kwargs) -> dict:
        repo, base_sha, head_sha = _make_repo(base_files, head_files)
        self.addCleanup(shutil.rmtree, repo, True)
        return ap.run_preflight(repo=repo, base=base_sha, head=head_sha, pr_number=999, **kwargs)

    def test_a_file_that_is_not_utf8_does_not_crash_the_check(self) -> None:
        # A Latin-1 test page (cmux#87493) crashed the check reading the diff as UTF-8.
        repo, base_sha, _ = _make_repo({"README.md": "hello\n"}, {"README.md": "hello again\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        (repo / "fixtures").mkdir()
        (repo / "fixtures" / "latin1.html").write_bytes("<meta charset=iso-8859-1><p>caf\u00e9</p>\n".encode("latin-1"))
        _git(repo, "add", "-A")
        _git(repo, "commit", "-q", "-m", "latin1")
        head_sha = _git(repo, "rev-parse", "HEAD")
        result = ap.run_preflight(repo=repo, base=base_sha, head=head_sha, pr_number=999)
        self.assertEqual(result["verdict"], "PASS", result.get("diagnostics"))

    def test_differential_workflow_yaml_duplicate_key_and_syntax(self) -> None:
        bad = self._run_case(
            {"README.md": "hello\n"},
            {".github/workflows/bad.yml": "name: a\nname: b\non: push\njobs: {}\n"},
        )
        self.assertEqual(bad["verdict"], "NEEDS_FIX")
        self.assertTrue(any(d["check"] == "workflow-yaml" and d["file"] == ".github/workflows/bad.yml" and d["line"] == 2 for d in bad["diagnostics"]))

        good = self._run_case(
            {"README.md": "hello\n"},
            {".github/workflows/good.yml": "name: a\non: push\njobs: {}\n"},
        )
        self.assertEqual(good["verdict"], "PASS")

    def test_a_workflow_past_nine_tenths_of_its_budget_may_only_shrink(self) -> None:
        def text(size: int) -> str:
            head = "name: a\non: push\njobs: {}\n"
            return head + "#" * (size - len(head) - 1) + "\n"

        path, near = ".github/workflows/a.yml", ap.WORKFLOW_SIZE_BUDGET * 9 // 10
        for before, after, refused in ((near + 100, near + 101, True), (near + 100, near + 99, False),
                                       (near - 100, near, False), (near - 100, near + 1, True)):
            with self.subTest(before=before, after=after):
                result = self._run_case({path: text(before)}, {path: text(after)})
                found = [d for d in result["diagnostics"] if d["check"] == "workflow-size"]
                self.assertEqual([d["file"] for d in found], [path] if refused else [])
                if refused:
                    self.assertIn(f"grew from {before:,} to {after:,} bytes", found[0]["message"])

    def test_the_workflow_size_budget_is_the_landing_checks(self) -> None:
        guard = (ROOT / "tests/test_ci_workflow_file_size.py").read_text(encoding="utf-8")
        number = {name: int(value.replace("_", "")) for name, value in re.findall(r"^(LIMIT|MARGIN) = ([\d_]+)$", guard, re.M)}
        self.assertEqual(ap.WORKFLOW_SIZE_BUDGET, number["LIMIT"] - number["MARGIN"])

    def test_differential_cargo_toml_duplicate_key(self) -> None:
        bad = self._run_case(
            {"cmux-tui/Cargo.toml": '[package]\nname = "a"\nversion = "0.1.0"\n'},
            {"cmux-tui/Cargo.toml": '[package]\nname = "a"\nname = "b"\nversion = "0.1.0"\n'},
        )
        self.assertEqual(bad["verdict"], "NEEDS_FIX")
        self.assertTrue(any(d["check"] == "cargo-toml" and d["file"] == "cmux-tui/Cargo.toml" for d in bad["diagnostics"]))

        good = self._run_case(
            {"cmux-tui/Cargo.toml": '[package]\nname = "a"\nversion = "0.1.0"\n'},
            {"cmux-tui/Cargo.toml": '[package]\nname = "a"\nversion = "0.2.0"\n'},
        )
        self.assertEqual(good["verdict"], "PASS")

    def test_differential_conflict_markers_and_private_key_hygiene(self) -> None:
        bad = self._run_case(
            {"src/app.py": "x = 1\n"},
            {"src/app.py": "<<<<<<< HEAD\nx = 1\n=======\nx = 2\n>>>>>>> feat\n"},
        )
        self.assertEqual(bad["verdict"], "NEEDS_FIX")
        self.assertTrue(any(d["check"] == "pr-metadata" and d["file"] == "src/app.py" and d["line"] == 1 for d in bad["diagnostics"]))

        bad_key = self._run_case(
            {"src/secret.py": "k = ''\n"},
            {"src/secret.py": "k = '-----BEGIN RSA PRIVATE KEY-----'\n"},
        )
        self.assertEqual(bad_key["verdict"], "NEEDS_FIX")
        self.assertTrue(any(d["check"] == "hygiene" and d["file"] == "src/secret.py" for d in bad_key["diagnostics"]))

    def test_differential_invalid_xcstrings_catalog(self) -> None:
        bad = self._run_case(
            {"Localizable.xcstrings": '{"sourceLanguage":"en","strings":{}}\n'},
            {"Localizable.xcstrings": '{"sourceLanguage":"en", broken json\n'},
        )
        self.assertEqual(bad["verdict"], "NEEDS_FIX")
        self.assertTrue(any(d["check"] == "xcstrings" and d["file"] == "Localizable.xcstrings" for d in bad["diagnostics"]))

        good = self._run_case(
            {"Localizable.xcstrings": '{"sourceLanguage":"en","strings":{}}\n'},
            {"Localizable.xcstrings": '{"sourceLanguage":"en","strings":{"ok":{}}}\n'},
        )
        self.assertEqual(good["verdict"], "PASS")

    def test_differential_rustfmt_catches_unformatted_and_respects_base_debt(self) -> None:
        if not shutil.which("rustfmt"):
            self.skipTest("rustfmt not installed on test host")
        base_rs = "fn main() {\n    println!(\"ok\");\n}\n"
        bad_rs = "fn main(){println!(\"bad\");}\n"
        res = self._run_case(
            {
                "cmux-tui/Cargo.toml": '[package]\nname = "demo"\nedition = "2021"\n',
                "cmux-tui/src/main.rs": base_rs,
            },
            {"cmux-tui/src/main.rs": bad_rs},
        )
        self.assertEqual(res["verdict"], "NEEDS_FIX")
        self.assertTrue(res["autofix"]["available"])
        self.assertEqual(res["autofix"]["files"], ["cmux-tui/src/main.rs"])
        self.assertTrue(any(d["check"] == "rustfmt" and d["autofixable"] for d in res["diagnostics"]))

        # Base debt already unformatted: should not fail parity check.
        debt_res = self._run_case(
            {
                "cmux-tui/Cargo.toml": '[package]\nname = "demo"\nedition = "2021"\n',
                "cmux-tui/src/main.rs": "fn main(){println!(\"old\");}\n",
            },
            {"cmux-tui/src/main.rs": "fn main(){println!(\"old2\");}\n"},
        )
        self.assertEqual(debt_res["verdict"], "PASS")

    def test_differential_real_repo_profanity_and_test_registry_scripts(self) -> None:
        # Exercise real scripts/check-profanity.py against PR title when available in repo.
        repo, base_sha, head_sha = _make_repo({"README.md": "clean\n"}, {"README.md": "clean update\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.run_preflight(
            repo=repo,
            base=base_sha,
            head=head_sha,
            scripts_root=ROOT,
            pr_title="clean title",
            pr_body="clean body",
        )
        self.assertEqual(res["verdict"], "PASS")


    def test_changed_files_are_the_pr_diff_not_base_commits_the_head_lacks(self) -> None:
        # The base advanced after the head forked: BASE..HEAD would count base-only.txt as this change's.
        repo, fork_sha, head_sha = _make_repo({"shared.txt": "a\n"}, {"mine.txt": "mine\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        _git(repo, "checkout", "-q", "-b", "base-line", fork_sha)
        (repo / "base-only.txt").write_text("base\n", encoding="utf-8")
        _git(repo, "add", "-A")
        _git(repo, "commit", "-q", "-m", "base advances")
        base_tip = _git(repo, "rev-parse", "HEAD")
        self.assertEqual(ap.git_changed_files(repo, base_tip, head_sha), ["mine.txt"])

    def test_test_registry_validates_the_head_not_the_trusted_scripts_checkout(self) -> None:
        # The validator defaulted to its own checkout (the trusted base scripts): a sparse base had no
        # registry ("no test execution registry"), and a full one judged the base, never the head.
        repo, base_sha, head_sha = _make_repo(
            {"README.md": "x\n"},
            {"tests/test_unregistered_probe.py": "print('hi')\n"},
        )
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.check_test_registry(repo, ROOT, ["tests/test_unregistered_probe.py"], base_sha)
        self.assertEqual(res["status"], "fail")
        text = "\n".join(d["message"] for d in res["diagnostics"])
        self.assertIn(str(repo), text)
        self.assertNotIn(str(ROOT / "tests" / "test-execution.d"), text)

    def _fake_validator(self, stdout: str, stderr: str, code: int) -> Path:
        root = Path(tempfile.mkdtemp(prefix="agent-preflight-fake-validator-"))
        self.addCleanup(shutil.rmtree, root, True)
        script = root / "scripts" / "ci" / "validate_test_execution_registry.py"
        script.parent.mkdir(parents=True)
        script.write_text(
            "import sys\n"
            f"sys.stdout.write({stdout!r})\n"
            f"sys.stderr.write({stderr!r})\n"
            f"raise SystemExit({code})\n",
            encoding="utf-8",
        )
        return root

    # The validator's warnings for the base's unregistered tests, as it printed them on cmux#82820.
    BASE_WARNINGS = "".join(
        f"warning: tests/{name}.py: test exists but has no execution registry entry. It was not added by this "
        "pull request, so this is a warning and does not fail the build.\n"
        "      Run python3 scripts/ci/validate_test_execution_registry.py --write, or paste into\n"
        f"      tests/test-execution.d/{name}.toml:\n\n"
        "          [[test]]\n"
        f"          path = \"tests/{name}.py\"\n"
        "          lane = \"<lane>\"\n\n"
        f"      No workflow runs tests/{name}.py directly, so pick the lane that should own it.\n"
        for name in [f"test_base_unregistered_{i:03d}" for i in range(200)]
    )

    def test_test_registry_reports_the_validators_errors_not_its_warnings(self) -> None:
        # cmux#82820 (check run 153130516000): the validator failed on the PR's own entry, but every line
        # of its ~200 base warnings matched a keyword, filled the 15-diagnostic cap as "error"s, and the
        # PR's real error was cut.
        own = (
            "tests/test_crash_gate_split.py: added to an area fragment of tests/test-execution.d/; a new entry "
            "goes in its own file, tests/test-execution.d/test_crash_gate_split.toml"
        )
        root = self._fake_validator(
            self.BASE_WARNINGS,
            f"Python test execution registry validation failed:\n  - {own}\n",
            1,
        )
        repo, base_sha, _ = _make_repo({"README.md": "x\n"}, {"tests/test_crash_gate_split.py": "x\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.check_test_registry(repo, root, ["tests/test-execution.d/other.toml", "tests/test_crash_gate_split.py"], base_sha)
        self.assertEqual(res["status"], "fail", res)
        messages = [d["message"] for d in res["diagnostics"]]
        self.assertEqual(messages, [own[:300]], messages)
        self.assertEqual(res["diagnostics"][0]["file"], "tests/test_crash_gate_split.py")

    def test_test_registry_passes_on_warnings_alone(self) -> None:
        root = self._fake_validator(self.BASE_WARNINGS + "Python test execution registry valid: 9 tests\n", "", 0)
        repo, base_sha, _ = _make_repo({"README.md": "x\n"}, {"tests/test_probe.py": "x\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.check_test_registry(repo, root, ["tests/test_probe.py"], base_sha)
        self.assertEqual(res["status"], "pass", res)

    def test_test_registry_still_fails_a_validator_that_crashes(self) -> None:
        # No itemized errors (a traceback) is still a failure, and it shows the traceback, not a warning.
        root = self._fake_validator(
            self.BASE_WARNINGS,
            "Traceback (most recent call last):\n  File \"x.py\", line 1\nPermissionError: [Errno 1] boom\n",
            1,
        )
        repo, base_sha, _ = _make_repo({"README.md": "x\n"}, {"tests/test_probe.py": "x\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.check_test_registry(repo, root, ["tests/test_probe.py"], base_sha)
        self.assertEqual(res["status"], "fail", res)
        self.assertEqual(len(res["diagnostics"]), 1, res)
        self.assertIn("PermissionError", res["diagnostics"][0]["message"])
        self.assertNotIn("warning", res["diagnostics"][0]["message"])

    def test_test_registry_ignores_base_warnings_and_reports_only_real_stderr_errors(self) -> None:
        repo, base_sha, _ = _make_repo(
            {"README.md": "x\n"},
            {
                ".github/workflows/ci-guards.yml": "name: ci\n",
                "tests/test-execution.d/release.toml": "[[test]]\n",
                "tests/test_release_gate.py": "print('ok')\n",
            },
        )
        self.addCleanup(shutil.rmtree, repo, True)
        stub_root = Path(tempfile.mkdtemp(prefix="agent-preflight-reg-stub-"))
        self.addCleanup(shutil.rmtree, stub_root, True)
        validator = stub_root / "scripts" / "ci" / "validate_test_execution_registry.py"
        validator.parent.mkdir(parents=True, exist_ok=True)
        env_log = stub_root / "env.json"
        validator.write_text(
            "import json, os, sys\n"
            f"open({str(env_log)!r}, 'w', encoding='utf-8').write(json.dumps({{"
            "'GITHUB_ACTIONS': os.environ.get('GITHUB_ACTIONS'), "
            "'GITHUB_STEP_SUMMARY': os.environ.get('GITHUB_STEP_SUMMARY')}))\n"
            "for i in range(20):\n"
            "    print(f'warning: tests/test_unrelated_base_{i}.py: test exists but has no execution registry entry. "
            "It was not added by this pull request, so this is a warning and does not fail the build.')\n"
            "    print('      Run python3 scripts/ci/validate_test_execution_registry.py --write, or paste into')\n"
            "    print(f'      tests/test-execution.d/test_unrelated_base_{i}.toml:')\n"
            "    print('')\n"
            "    print('          [[test]]')\n"
            '    print(f\'          path = "tests/test_unrelated_base_{i}.py"\')\n'
            "    print(f'::warning file=tests/test_unrelated_base_{i}.py::unregistered')\n"
            "print('Python test execution registry validation failed:', file=sys.stderr)\n"
            "print('  - tests/test_release_gate.py: added to an area fragment of tests/test-execution.d/; "
            "a new entry goes in its own file, tests/test-execution.d/test_release_gate.toml (RFD 0212). "
            "Fix: python3 scripts/ci/test_execution_registry.py fix --base deadbeef', file=sys.stderr)\n"
            "sys.exit(1)\n",
            encoding="utf-8",
        )
        changed = [
            ".github/workflows/ci-guards.yml",
            "tests/test-execution.d/release.toml",
            "tests/test_release_gate.py",
        ]
        with mock.patch.dict(os.environ, {"GITHUB_ACTIONS": "true", "GITHUB_STEP_SUMMARY": str(stub_root / "summary.md")}):
            res = ap.check_test_registry(repo, stub_root, changed, base_sha)
        self.assertEqual(res["status"], "fail")
        self.assertEqual(len(res["diagnostics"]), 1, res["diagnostics"])
        diag = res["diagnostics"][0]
        self.assertEqual(diag["file"], "tests/test_release_gate.py")
        self.assertNotIn("warning:", diag["message"])
        self.assertNotIn("test_unrelated_base_", diag["message"])
        self.assertIn("tests/test_release_gate.py", diag["message"])
        self.assertEqual(diag["fix_hint"], "python3 scripts/ci/test_execution_registry.py fix --base deadbeef")
        # Subprocess must not inherit GITHUB_ACTIONS / GITHUB_STEP_SUMMARY to avoid base-warning summary spam.
        seen_env = json.loads(env_log.read_text(encoding="utf-8"))
        self.assertEqual(seen_env["GITHUB_ACTIONS"], "")
        self.assertEqual(seen_env["GITHUB_STEP_SUMMARY"], "")

    def test_test_registry_passes_when_validator_exits_zero_with_base_warnings(self) -> None:
        repo, base_sha, _ = _make_repo({"README.md": "x\n"}, {"tests/test_clean_probe.py": "print('ok')\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        stub_root = Path(tempfile.mkdtemp(prefix="agent-preflight-reg-ok-"))
        self.addCleanup(shutil.rmtree, stub_root, True)
        validator = stub_root / "scripts" / "ci" / "validate_test_execution_registry.py"
        validator.parent.mkdir(parents=True, exist_ok=True)
        validator.write_text(
            "print('warning: tests/test_base_only.py: test exists but has no execution registry entry.')\n"
            "print('Python test execution registry valid: 10 tests (linux-guard=10)')\n",
            encoding="utf-8",
        )
        res = ap.check_test_registry(repo, stub_root, ["tests/test_clean_probe.py"], base_sha)
        self.assertEqual(res["status"], "pass")
        self.assertEqual(res["diagnostics"], [])

    def test_no_godfiles_disables_blame_walk_and_allows_30s_headroom(self) -> None:
        repo, base_sha, _ = _make_repo(
            {"cmux-tui/src/lib.rs": "fn a() {}\n"},
            {"cmux-tui/src/lib.rs": "fn a() {}\nfn b() {}\n"},
        )
        self.addCleanup(shutil.rmtree, repo, True)
        seen: dict[str, object] = {}

        def fake_run(argv, cwd, timeout=12.0, stdin_text=None, env=None):
            seen["timeout"] = timeout
            seen["env"] = env or {}
            return 0, "", ""

        with mock.patch.object(ap, "_run", side_effect=fake_run):
            res = ap.check_no_godfiles(repo, ROOT, base_sha, ["cmux-tui/src/lib.rs"])
        self.assertEqual(res["status"], "pass")
        self.assertGreaterEqual(seen["timeout"], 30.0)
        self.assertEqual(seen["env"].get("GODFILES_NO_BLAME"), "1")

    def test_no_godfiles_measures_the_head_and_spares_base_debt(self) -> None:
        big = "".join(f"// line {i}\n" for i in range(1105)) + "fn main() {}\n"
        grown = big + "".join(f"// more {i}\n" for i in range(50))
        # A new over-budget Rust file in the head fails (it measured the trusted base checkout before).
        repo, base_sha, head_sha = _make_repo({"cmux-tui/src/lib.rs": "fn a() {}\n"}, {"cmux-tui/src/big_probe.rs": big})
        self.addCleanup(shutil.rmtree, repo, True)
        res = ap.check_no_godfiles(repo, ROOT, base_sha, ["cmux-tui/src/big_probe.rs"])
        self.assertEqual(res["status"], "fail", res)
        # The same file already that big on the base, touched but not grown, is the base's debt.
        repo2, base2, _ = _make_repo({"cmux-tui/src/big_probe.rs": big}, {"cmux-tui/src/big_probe.rs": big.replace("line 0", "line zero")})
        self.addCleanup(shutil.rmtree, repo2, True)
        res2 = ap.check_no_godfiles(repo2, ROOT, base2, ["cmux-tui/src/big_probe.rs"])
        self.assertEqual(res2["status"], "pass", res2)
        repo3, base3, _ = _make_repo({"cmux-tui/src/big_probe.rs": big}, {"cmux-tui/src/big_probe.rs": grown})
        self.addCleanup(shutil.rmtree, repo3, True)
        res3 = ap.check_no_godfiles(repo3, ROOT, base3, ["cmux-tui/src/big_probe.rs"])
        self.assertEqual(res3["status"], "fail", res3)

    def test_no_godfiles_makes_no_fetch_when_the_base_blobs_are_local(self) -> None:
        # agent-preflight's pr-head is a blobless clone whose promisor remote fetches +refs/heads/*. The
        # workflow's `git diff -U0 MERGE_BASE HEAD` already brought every changed file's base blob, so
        # the godfile check's base side lacked nothing, yet it ran `git fetch --stdin REMOTE` with an
        # empty stdin, which falls back to the remote's refspecs: every branch, past the 12 s bound
        # (cmux#85044 touching durable_agents.rs, 4441 lines on base, run 49701921609).
        big = "".join(f"// line {i}\n" for i in range(1105)) + "fn main() {}\n"
        repo, base_sha, _ = _make_repo({"cmux-tui/src/big_probe.rs": big}, {"cmux-tui/src/big_probe.rs": big.replace("line 0", "line zero")})
        self.addCleanup(shutil.rmtree, repo, True)
        _git(repo, "config", "core.repositoryformatversion", "1")
        _git(repo, "config", "extensions.partialclone", "origin")
        _git(repo, "remote", "add", "origin", str(repo / "no-such-remote.git"))
        _git(repo, "config", "remote.origin.promisor", "true")
        _git(repo, "config", "remote.origin.partialclonefilter", "blob:none")
        stub_dir = Path(tempfile.mkdtemp(prefix="agent-preflight-git-stub-"))
        self.addCleanup(shutil.rmtree, stub_dir, True)
        log = stub_dir / "fetches.log"
        real_git = shutil.which("git")
        assert real_git
        stub = stub_dir / "git"
        stub.write_text(
            "#!/bin/sh\n"
            f'for a in "$@"; do [ "$a" = fetch ] && echo "$*" >> "{log}" && break; done\n'
            f'exec "{real_git}" "$@"\n',
            encoding="utf-8",
        )
        stub.chmod(0o755)
        old_path = os.environ.get("PATH", "")
        os.environ["PATH"] = f"{stub_dir}{os.pathsep}{old_path}"
        self.addCleanup(os.environ.__setitem__, "PATH", old_path)
        res = ap.check_no_godfiles(repo, ROOT, base_sha, ["cmux-tui/src/big_probe.rs"])
        self.assertEqual(res["status"], "pass", res)
        fetches = log.read_text(encoding="utf-8").splitlines() if log.exists() else []
        self.assertEqual(fetches, [], "the godfile check fetched inside its 12 s bound with no blob missing")


class AgentPreflightInfraTests(unittest.TestCase):
    """A check that could not run, or a PR context that could not be read, is infra, never a parity verdict.

    After #84913, 4 of 7 sampled NEEDS_FIX verdicts were a tool that timed out (test-registry "timed out
    after 30s", run 49665205393; no-godfiles "timed out after 12s", run 49665636337) reported as the PR's
    parity issue with a fix hint to split files or register tests.
    """

    def _repo(self, head_files: dict[str, str]) -> tuple[Path, str, str]:
        repo, base_sha, head_sha = _make_repo({"README.md": "x\n"}, head_files)
        self.addCleanup(shutil.rmtree, repo, True)
        return repo, base_sha, head_sha

    def test_a_check_tool_that_times_out_is_infra_not_needs_fix(self) -> None:
        repo, base_sha, head_sha = self._repo({"tests/test_probe_timeout.py": "print('hi')\n"})
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if any(str(a).endswith("validate_test_execution_registry.py") for a in argv):
                raise subprocess.TimeoutExpired(argv, kwargs.get("timeout") or 30.0)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(ap.subprocess, "run", side_effect=fake_run):
            result = ap.run_preflight(repo=repo, base=base_sha, head=head_sha, scripts_root=ROOT, pr_number=999)
        self.assertEqual(result["verdict"], "INFRA", result)
        registry = next(c for c in result["checks"] if c["name"] == "test-registry")
        self.assertEqual(registry["status"], "error", result["checks"])
        self.assertIn("timed out", registry["reason"])
        # Nothing tells the author to change their PR for a tool that never answered.
        self.assertFalse([d for d in result["diagnostics"] if d.get("check") == "test-registry"], result["diagnostics"])
        payload = ap.render_check_run(result)
        self.assertEqual(payload["conclusion"], "failure")
        self.assertTrue(payload["output"]["title"].startswith("INFRA"), payload["output"]["title"])
        self.assertNotIn("parity issue", payload["output"]["title"])

    def test_a_real_parity_failure_beside_an_infra_error_is_still_reported(self) -> None:
        repo, base_sha, head_sha = self._repo({
            "tests/test_probe_timeout.py": "print('hi')\n",
            ".github/workflows/bad.yml": "name: a\nname: b\non: push\njobs: {}\n",
        })
        real_run = subprocess.run

        def fake_run(argv, *args, **kwargs):
            if any(str(a).endswith("validate_test_execution_registry.py") for a in argv):
                raise subprocess.TimeoutExpired(argv, 30.0)
            return real_run(argv, *args, **kwargs)

        with mock.patch.object(ap.subprocess, "run", side_effect=fake_run):
            result = ap.run_preflight(repo=repo, base=base_sha, head=head_sha, scripts_root=ROOT, pr_number=999)
        self.assertEqual(result["verdict"], "INFRA", result)
        self.assertTrue(any(d["check"] == "workflow-yaml" for d in result["diagnostics"]), result["diagnostics"])

    def test_an_unreadable_pr_context_is_infra_and_exits_red(self) -> None:
        repo, base_sha, head_sha = self._repo({"docs/note.txt": "plain\n"})
        err = ap.urllib.error.HTTPError(
            "https://api.github.com/repos/o/r/pulls/1", 403,
            "API rate limit exceeded for installation", hdrs=None, fp=None,
        )
        out = tempfile.NamedTemporaryFile("w+", suffix=".json", delete=False)
        out.close()
        self.addCleanup(os.unlink, out.name)
        argv = [
            "check", "--repo", str(repo), "--trusted-scripts-root", str(ROOT), "--base", base_sha,
            "--head", head_sha, "--pr", "1", "--repo-slug", "o/r", "--fetch-github", "--json-out", out.name,
        ]
        with mock.patch.dict(os.environ, {"GH_TOKEN": "t"}), \
                mock.patch.object(ap, "fetch_github_pr_context", side_effect=err):
            code = ap.main(argv)
        result = json.loads(Path(out.name).read_text(encoding="utf-8"))
        self.assertEqual(result["verdict"], "INFRA", result)
        self.assertNotEqual(code, 0)
        self.assertIn("403", result["next_action"])

    def test_a_200_with_an_empty_pr_context_is_infra_and_exits_red_never_pass(self) -> None:
        # #84938 (run 49637999644): an exhausted installation token, no PR context, and the check
        # said "PASS, ready to land". A 200 that names no PR, title or checks is no context either.
        repo, base_sha, head_sha = self._repo({"docs/note.txt": "plain\n"})
        pr = {"number": 1, "title": "docs: note", "body": None, "head": {"sha": head_sha}, "draft": False}
        runs = {"total_count": 1, "check_runs": [{"id": 1, "name": "ci", "status": "completed", "conclusion": "success"}]}
        cases = {
            "every response empty": ({}, {}),
            "no title": ({**pr, "title": ""}, runs),
            "no body key": ({k: v for k, v in pr.items() if k != "body"}, runs),
            "another PR": ({**pr, "number": 2}, runs),
            "no check runs": (pr, {"total_count": 0, "check_runs": []}),
            "no check_runs key": (pr, {}),
        }
        for label, (pr_resp, runs_resp) in cases.items():
            with self.subTest(label):
                def fake_api(method: str, url: str, token: str, payload: Any = None, timeout: float = 20.0) -> Any:
                    if url.endswith("/pulls/1"):
                        return pr_resp
                    if "/check-runs" in url:
                        return runs_resp
                    return {}
                out = tempfile.NamedTemporaryFile("w+", suffix=".json", delete=False)
                out.close()
                self.addCleanup(os.unlink, out.name)
                argv = [
                    "check", "--repo", str(repo), "--trusted-scripts-root", str(ROOT), "--base", base_sha,
                    "--head", head_sha, "--pr", "1", "--repo-slug", "o/r", "--fetch-github", "--json-out", out.name,
                ]
                with mock.patch.dict(os.environ, {"GH_TOKEN": "t"}), mock.patch.object(ap, "_gh_api", side_effect=fake_api):
                    code = ap.main(argv)
                result = json.loads(Path(out.name).read_text(encoding="utf-8"))
                self.assertEqual(result["verdict"], "INFRA", f"{label}: {result['verdict']}")
                self.assertEqual(code, 2, label)

    def test_a_complete_pr_context_with_a_null_body_is_not_infra(self) -> None:
        # GitHub sends "body": null for a PR with no description: that is a real answer.
        repo, base_sha, head_sha = self._repo({"docs/note.txt": "plain\n"})
        pr = {"number": 1, "title": "docs: note", "body": None, "head": {"sha": head_sha}, "draft": False}
        runs = {"total_count": 1, "check_runs": [{"id": 1, "name": "ci", "status": "completed", "conclusion": "success"}]}

        def fake_api(method: str, url: str, token: str, payload: Any = None, timeout: float = 20.0) -> Any:
            return pr if url.endswith("/pulls/1") else runs if "/check-runs" in url else {"statuses": []}
        out = tempfile.NamedTemporaryFile("w+", suffix=".json", delete=False)
        out.close()
        self.addCleanup(os.unlink, out.name)
        argv = [
            "check", "--repo", str(repo), "--trusted-scripts-root", str(ROOT), "--base", base_sha,
            "--head", head_sha, "--pr", "1", "--repo-slug", "o/r", "--fetch-github", "--json-out", out.name,
        ]
        with mock.patch.dict(os.environ, {"GH_TOKEN": "t"}), mock.patch.object(ap, "_gh_api", side_effect=fake_api):
            ap.main(argv)
        result = json.loads(Path(out.name).read_text(encoding="utf-8"))
        self.assertNotEqual(result["verdict"], "INFRA", result.get("infra_errors"))


class AgentPreflightRateLimitTests(unittest.TestCase):
    def test_rate_limit_waits_for_the_reset_and_other_errors_do_not(self) -> None:
        exhausted = {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1100"}
        self.assertEqual(ap.rate_limit_delay(403, exhausted, 1000.0), 101.0)
        self.assertEqual(ap.rate_limit_delay(429, {"Retry-After": "7"}, 1000.0), 8.0)
        # A plain permission 403 (budget left) and any other status are real answers, not waits.
        self.assertIsNone(ap.rate_limit_delay(403, {"X-RateLimit-Remaining": "4000"}, 1000.0))
        self.assertIsNone(ap.rate_limit_delay(404, exhausted, 1000.0))

    def test_event_path_loads_pr_metadata_without_calling_get_pulls(self) -> None:
        repo, base_sha, head_sha = _make_repo({"README.md": "clean\n"}, {"README.md": "updated\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        tmp = Path(tempfile.mkdtemp(prefix="agent-preflight-event-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        event_file = tmp / "event.json"
        event_file.write_text(
            json.dumps({
                "pull_request": {
                    "number": 85150,
                    "title": "ci(release): fast linux preflight",
                    "body": "Clean PR body",
                    "draft": False,
                    "merged": False,
                    "mergeable": True,
                    "mergeable_state": "clean",
                    "labels": [{"name": "ci"}],
                    "base": {"ref": "feat-cmux-next", "sha": base_sha},
                    "head": {"sha": head_sha},
                }
            }),
            encoding="utf-8",
        )
        json_out = tmp / "out.json"
        called_urls: list[tuple[str, str]] = []

        class _FakeResp:
            def __init__(self, payload: dict) -> None:
                self._raw = json.dumps(payload).encode("utf-8")
            def read(self) -> bytes:
                return self._raw
            def __enter__(self):
                return self
            def __exit__(self, *args):
                return False

        def fake_urlopen(req, timeout=20.0):
            called_urls.append((req.get_method(), req.full_url))
            if "/check-runs?" in req.full_url:
                # This workflow's own job is always one of the head's check runs.
                return _FakeResp({"check_runs": [{"id": 1, "name": "agent-preflight", "status": "in_progress", "conclusion": None}]})
            if req.full_url.endswith("/status"):
                return _FakeResp({"statuses": []})
            if req.get_method() == "POST" and req.full_url.endswith("/check-runs"):
                return _FakeResp({"id": 999, "html_url": "https://example.test/runs/999"})
            raise AssertionError(f"unexpected GitHub API call: {req.get_method()} {req.full_url}")

        with mock.patch.dict(os.environ, {"GH_TOKEN": "tok", "PREFLIGHT_RATE_WAIT_S": "0"}), \
             mock.patch.object(ap.urllib.request, "urlopen", side_effect=fake_urlopen):
            rc = ap.main([
                "check",
                "--repo", str(repo),
                "--trusted-scripts-root", str(ROOT),
                "--base", base_sha,
                "--head", head_sha,
                "--pr", "85150",
                "--repo-slug", "manaflow-ai/cmux",
                "--event-path", str(event_file),
                "--fetch-github",
                "--publish",
                "--json-out", str(json_out),
            ])
        self.assertEqual(rc, 0)
        self.assertFalse(any("/pulls/85150" in url for _, url in called_urls), called_urls)
        result = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(result["verdict"], "PASS")
        self.assertEqual(result["merge_readiness"]["labels"], ["ci"])

    def test_rate_limit_403_preserves_event_metadata_and_skips_doomed_calls(self) -> None:
        repo, base_sha, head_sha = _make_repo({"README.md": "clean\n"}, {"README.md": "updated\n"})
        self.addCleanup(shutil.rmtree, repo, True)
        tmp = Path(tempfile.mkdtemp(prefix="agent-preflight-403-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        event_file = tmp / "event.json"
        event_file.write_text(
            json.dumps({
                "pull_request": {
                    "number": 85150,
                    "title": "ci(release): fast linux preflight",
                    "body": "Clean PR body",
                    "draft": False,
                    "merged": False,
                    "labels": [{"name": "ci"}],
                    "base": {"ref": "feat-cmux-next", "sha": base_sha},
                    "head": {"sha": head_sha},
                }
            }),
            encoding="utf-8",
        )
        json_out = tmp / "out.json"
        summary_file = tmp / "summary.md"
        called_urls: list[tuple[str, str]] = []

        def fake_urlopen(req, timeout=20.0):
            called_urls.append((req.get_method(), req.full_url))
            hdrs = {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "5000"}
            raise urllib.error.HTTPError(
                req.full_url,
                403,
                "Forbidden",
                hdrs,
                io.BytesIO(b'{"message":"API rate limit exceeded for installation"}'),
            )

        err_buf = io.StringIO()
        out_buf = io.StringIO()
        with mock.patch.dict(os.environ, {"GH_TOKEN": "tok", "PREFLIGHT_RATE_WAIT_S": "0"}), \
             mock.patch.object(ap.time, "time", return_value=1000.0), \
             mock.patch.object(ap.urllib.request, "urlopen", side_effect=fake_urlopen), \
             mock.patch.object(sys, "stderr", err_buf), \
             mock.patch.object(sys, "stdout", out_buf):
            rc = ap.main([
                "check",
                "--repo", str(repo),
                "--trusted-scripts-root", str(ROOT),
                "--base", base_sha,
                "--head", head_sha,
                "--pr", "85150",
                "--repo-slug", "manaflow-ai/cmux",
                "--event-path", str(event_file),
                "--fetch-github",
                "--publish",
                "--step-summary", str(summary_file),
                "--json-out", str(json_out),
            ])
        self.assertEqual(rc, 0)
        # 0 GET /pulls/{n}, only 1 GET /commits/.../check-runs probe, and no redundant /status or POST /check-runs.
        self.assertEqual(len(called_urls), 1, called_urls)
        self.assertIn("/check-runs?per_page=100", called_urls[0][1])
        self.assertNotIn("::warning::", err_buf.getvalue())
        self.assertIn("::notice::", err_buf.getvalue())
        self.assertIn("check run publish skipped", out_buf.getvalue())
        self.assertTrue(summary_file.is_file() and "PASS" in summary_file.read_text(encoding="utf-8"))
        result = json.loads(json_out.read_text(encoding="utf-8"))
        self.assertEqual(result["verdict"], "PASS")
        self.assertEqual(result["merge_readiness"]["labels"], ["ci"])


HEAD_STEP = "Checkout PR head read-only for diff and parity inspection"


class AgentPreflightHeadFetchTests(unittest.TestCase):
    """Runs the workflow's real head-fetch step against a local remote: a PR one commit behind its base.

    The step's shell comes from the YAML, `https://github.com/o/r.git` is rewritten to a local bare repo
    and `gh` is a stub, so this measures the fetch itself: does the shallow checkout reach the merge base
    that check-profanity.py's `git log BASE...HEAD` and the changed-file diff need?"""

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="agent-preflight-fetch-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        work = self.tmp / "work"
        work.mkdir()
        _git(work, "init", "-q", "-b", "feat-cmux-next")
        for index in range(3):
            (work / "README.md").write_text(f"base {index}\n", encoding="utf-8")
            _git(work, "add", "-A")
            _git(work, "commit", "-q", "-m", f"base {index}")
        self.fork = _git(work, "rev-parse", "HEAD")
        _git(work, "checkout", "-q", "-b", "pr", self.fork)
        (work / "mine.txt").write_text("mine\n", encoding="utf-8")
        _git(work, "add", "-A")
        _git(work, "commit", "-q", "-m", "pr change")
        self.head = _git(work, "rev-parse", "HEAD")
        (work / "mine.txt").write_text("mine, pushed again\n", encoding="utf-8")
        _git(work, "commit", "-q", "-am", "pr push after the event")
        self.moved_head = _git(work, "rev-parse", "HEAD")
        _git(work, "checkout", "-q", "feat-cmux-next")
        (work / "base-only.txt").write_text("base moved on\n", encoding="utf-8")
        _git(work, "add", "-A")
        _git(work, "commit", "-q", "-m", "base advances: the PR is one commit behind")
        self.base = _git(work, "rev-parse", "HEAD")
        self.remote = self.tmp / "remote.git"
        _git(self.tmp, "clone", "-q", "--bare", str(work), str(self.remote))
        _git(self.remote, "config", "uploadpack.allowFilter", "true")
        _git(self.remote, "config", "uploadpack.allowAnySHA1InWant", "true")
        self.bin = self.tmp / "bin"
        self.bin.mkdir()

    def _run_step(self, compare: str | None, pull_head: str) -> tuple[subprocess.CompletedProcess[str], Path, str]:
        _git(self.remote, "update-ref", "refs/pull/7/head", pull_head)
        gh = self.bin / "gh"
        gh.write_text("#!/bin/sh\n" + (f"echo '{compare}'\n" if compare is not None else "echo 'API rate limit' >&2; exit 1\n"), encoding="utf-8")
        gh.chmod(0o755)
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        run = {step.get("name"): step for step in doc["jobs"]["preflight"]["steps"]}[HEAD_STEP]["run"]
        script = self.tmp / "step.sh"
        script.write_text(run, encoding="utf-8")
        job = self.tmp / "job"
        shutil.rmtree(job, True)
        (job / "temp").mkdir(parents=True)
        (job / "base").symlink_to(ROOT)  # the trusted scripts checkout
        output = job / "github-output"
        output.write_text("", encoding="utf-8")
        env = {
            **os.environ,
            "PATH": f"{self.bin}{os.pathsep}{os.environ.get('PATH', '')}",
            "GITHUB_REPOSITORY": "o/r",
            "GH_TOKEN": "test-token",
            "BASE_SHA": self.base,
            "HEAD_SHA": self.head,
            "PR_NUM": "7",
            "RUNNER_TEMP": str(job / "temp"),
            "GITHUB_OUTPUT": str(output),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "CMUX_PR_HISTORY_STORE": str(self.tmp / "no-store"),
            "CMUX_PR_HISTORY_DEPTHS": "2 4",
            "CMUX_PR_HISTORY_RETRY_S": "0",
            "CMUX_PREFLIGHT_DEEPENS": "1 1",
            "GIT_CONFIG_COUNT": "1",
            "GIT_CONFIG_KEY_0": f"url.file://{self.remote}.insteadOf",
            "GIT_CONFIG_VALUE_0": "https://github.com/o/r.git",
        }
        proc = subprocess.run(["bash", "-e", str(script)], cwd=job, env=env, capture_output=True, text=True, timeout=120)
        outputs = dict(line.split("=", 1) for line in output.read_text(encoding="utf-8").splitlines() if "=" in line)
        # The parity step passes MERGE_BASE when the head step names it, else (before) the base tip.
        judged_base = outputs.get("merge_base", self.base)
        return proc, job / "pr-head", judged_base

    def _assert_reaches_merge_base(self, compare: str | None, pull_head: str) -> None:
        proc, checkout, judged_base = self._run_step(compare, pull_head)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        reached = subprocess.run(["git", "-C", str(checkout), "merge-base", judged_base, self.head], capture_output=True, text=True)
        self.assertEqual(reached.stdout.strip(), self.fork, f"no merge base of {judged_base} and {self.head}: {reached.stderr}")
        changed = (checkout.parent / "temp" / "changed-paths.txt").read_text(encoding="utf-8").split()
        self.assertEqual(changed, ["mine.txt"])

    def test_head_one_commit_behind_base_reaches_its_merge_base(self) -> None:
        self._assert_reaches_merge_base(f"{self.fork} 1", self.head)

    def test_pull_ref_moved_past_the_event_head_deepens_to_the_merge_base(self) -> None:
        # refs/pull/7/head is a push newer than HEAD_SHA: ahead_by + 1 from it stops short of the merge base.
        self._assert_reaches_merge_base(f"{self.fork} 1", self.moved_head)

    def test_compare_api_failure_deepens_to_the_merge_base(self) -> None:
        self._assert_reaches_merge_base(None, self.head)

    def test_a_merge_brings_in_old_base_commits_and_only_the_prs_own_are_judged(self) -> None:
        """cmux#44872: a branch that started 39 days back merged the base in. The fetch met the merge base at once,
        and its first-parent walk ran past the branch's start into base commits the base side was too shallow to
        hold, so their messages read as the pull request's."""
        work = self.tmp / "work"

        def commit(day: int, message: str, *merge: str) -> str:
            with mock.patch.dict(os.environ, {"GIT_COMMITTER_DATE": f"@{1_760_000_000 + day * 86400} +0000"}):
                if merge:
                    _git(work, "merge", "-q", "--no-ff", "-m", message, *merge)
                else:
                    _git(work, "commit", "-q", "--allow-empty", "-m", message)
            return _git(work, "rev-parse", "HEAD")

        _git(work, "checkout", "-q", "feat-cmux-next")
        for day in range(40):
            started = commit(day, f"old base {day}")
        for day in range(40, 110):
            merged = commit(day, f"new base {day}")
        self.base = commit(110, "base tip")
        _git(work, "checkout", "-q", "-b", "old-branch", started)
        (work / "mine.txt").write_text("mine\n", encoding="utf-8")
        _git(work, "add", "-A")
        commit(40, "the old change")
        self.head = commit(111, "merge the base in", merged)
        _git(work, "push", "-q", str(self.remote), "feat-cmux-next", "old-branch")

        proc, checkout, judged_base = self._run_step(None, self.head)
        self.assertEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(judged_base, merged)
        judged = _git(checkout, "log", "--first-parent", "--format=%s", f"{judged_base}..{self.head}").splitlines()
        self.assertEqual(judged, ["merge the base in", "the old change"], proc.stdout + proc.stderr)

    def test_unrelated_history_fails_loudly_as_infra(self) -> None:
        other = self.tmp / "other"
        other.mkdir()
        _git(other, "init", "-q")
        (other / "x.txt").write_text("x\n", encoding="utf-8")
        _git(other, "add", "-A")
        _git(other, "commit", "-q", "-m", "unrelated root")
        _git(other, "push", "-q", str(self.remote), "HEAD:refs/heads/unrelated")
        self.head = _git(other, "rev-parse", "HEAD")
        proc, _, _ = self._run_step(None, self.head)
        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertIn("::error::infra:", proc.stdout + proc.stderr)


class AgentPreflightWorkflowContractTests(unittest.TestCase):
    def test_workflow_fetches_the_head_to_its_merge_base_and_judges_from_it(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in doc["jobs"]["preflight"]["steps"]}
        head = steps["Checkout PR head read-only for diff and parity inspection"]
        self.assertEqual(head.get("id"), "head")
        run = head["run"]
        # The merge base comes from git, never the REST compare endpoint: that spends the shared token budget.
        self.assertNotIn("gh api", run)
        self.assertNotIn("compare/", run)
        self.assertIn('git -C pr-head merge-base "$BASE_SHA" "$HEAD_SHA"', run)
        self.assertIn('--deepen="$deepen"', run)
        self.assertIn('echo "merge_base=$merge_base" >> "$GITHUB_OUTPUT"', run)
        self.assertIn('diff --name-only --diff-filter=ACMRT "$merge_base" "$HEAD_SHA"', run)
        # The registry check reads every workflow and test, so a change that triggers it checks them out.
        self.assertIn("printf '%s/\\n' .github ci tests scripts", run)
        check = steps["Run parity checks and publish agent-preflight Check Run"]
        self.assertEqual(check["env"]["MERGE_BASE"], "${{ steps.head.outputs.merge_base }}")
        self.assertIn('--base "$MERGE_BASE"', check["run"])

    def _sparse_paths(self, changed: list[str]) -> list[str]:
        """The paths the head checkout step's sparse list gives for these changed paths (its bash run)."""
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in doc["jobs"]["preflight"]["steps"]}
        run = steps["Checkout PR head read-only for diff and parity inspection"]["run"]
        block = re.search(r"sparse-checkout init --no-cone\n(.*?\} \| awk [^\n]*?> \"\$RUNNER_TEMP/preflight-sparse\.txt\")", run, re.S)
        self.assertIsNotNone(block, "the sparse list block of the head checkout step")
        tmp = Path(tempfile.mkdtemp(prefix="agent-preflight-sparse-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        (tmp / "changed-paths.txt").write_text("".join(f"{p}\n" for p in changed), encoding="utf-8")
        subprocess.run(["bash", "-euo", "pipefail", "-c", block.group(1)], env={**os.environ, "RUNNER_TEMP": str(tmp)}, check=True)
        return (tmp / "preflight-sparse.txt").read_text(encoding="utf-8").split()

    def test_the_acpmux_protocol_check_gets_every_input_it_reads(self) -> None:
        # check-swift-acpmux-protocol.py scans every Swift source of the app and renders the pane policy;
        # a sparse tree without them names nothing, so each allowlist entry read as "no longer named" and
        # a spec-only change failed acpmux-protocol with an empty list.
        for changed in (
            ["cmux-tui/crates/acpmux/spec/acpmux-protocol.json"],
            ["cmux-tui/crates/cmux-agent-pane-policy/policy.json"],
            ["scripts/ci/swift-acpmux-protocol-allowlist.txt"],
            ["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AcpmuxPaneMethods.swift"],
        ):
            paths = self._sparse_paths(changed)
            for need in (
                "/Packages/macOS/CmuxNext/Sources/",
                "/cmux-tui/crates/cmux-agent-pane-policy/policy.json",
                "/scripts/cmux-next/gen-agent-pane-policy-swift.py",
                "/scripts/ci/swift-acpmux-protocol-allowlist.txt",
            ):
                self.assertIn(need, paths, changed)
        # A change the check does not run for keeps the checkout small.
        self.assertNotIn("/Packages/macOS/CmuxNext/Sources/", self._sparse_paths(["README.md"]))

    def test_the_sandbox_profile_check_gets_every_input_it_reads(self) -> None:
        for changed in ap.SANDBOX_PROFILE, ap.SANDBOX_PROFILE_ID, ap.SANDBOX_PROFILE_PIN:
            paths = self._sparse_paths([changed])
            for need in ap.SANDBOX_PROFILE, ap.SANDBOX_PROFILE_ID, ap.SANDBOX_PROFILE_PIN:
                self.assertIn(f"/{need}", paths, changed)
        self.assertNotIn(f"/{ap.SANDBOX_PROFILE_ID}", self._sparse_paths(["README.md"]))

    def test_trusted_scripts_and_base_come_from_the_base_branch_not_the_events_stale_base_sha(self) -> None:
        # pull_request.base.sha is the base as of the PR's last head push, not the base the merge ref
        # (and so this workflow file) was built from. Run 49663939150 ran #84913's workflow with the
        # scripts of base.sha 26cec0a7, 9 commits before #84913: the old no-godfiles measured the
        # sparse trusted checkout ("cannot change to base/Packages/macOS/CmuxNext") as a parity issue.
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in doc["jobs"]["preflight"]["steps"]}
        trusted = steps["Checkout trusted preflight scripts from base branch"]
        self.assertNotIn("pull_request.base.sha", trusted["with"]["ref"])
        self.assertIn("github.event.pull_request.base.ref", trusted["with"]["ref"])
        meta = steps["Resolve PR base and head"]
        self.assertNotIn("PR_BASE_SHA", meta.get("env") or {})
        self.assertIn('echo "base_sha=$(git -C base rev-parse HEAD)"', meta["run"])

    def test_workflow_permissions_timeout_and_zero_comment_policy(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        doc = yaml.safe_load(text)
        self.assertEqual(doc.get("permissions"), {})
        job = doc["jobs"]["preflight"]
        self.assertIn("timeout-minutes", job)
        self.assertLessEqual(job["timeout-minutes"], 10)
        perms = job.get("permissions") or {}
        self.assertEqual(perms.get("checks"), "write")
        self.assertNotIn("issues", perms)
        self.assertEqual(perms.get("pull-requests"), "read")
        # Never post PR comments.
        self.assertNotIn("issues/${{", text)
        self.assertNotIn("pr comment", text)



class SandboxProfileIdTests(unittest.TestCase):
    """The check on this checkout's own three files, in a copy a test may change."""

    FILES = (ap.SANDBOX_PROFILE, ap.SANDBOX_PROFILE_ID, ap.SANDBOX_PROFILE_PIN)

    def setUp(self) -> None:
        self.repo = Path(tempfile.mkdtemp(prefix="agent-preflight-profile-"))
        self.addCleanup(shutil.rmtree, self.repo, True)
        for rel in self.FILES:
            (self.repo / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / rel, self.repo / rel)

    def _edit(self, rel: str, old: str, new: str) -> None:
        text = (self.repo / rel).read_text(encoding="utf-8")
        self.assertIn(old, text)
        (self.repo / rel).write_text(text.replace(old, new, 1), encoding="utf-8")

    def _check(self, changed: str = ap.SANDBOX_PROFILE) -> dict[str, Any]:
        return ap.check_sandbox_profile_id(self.repo, [changed])

    def test_the_checked_in_value_passes(self) -> None:
        for rel in self.FILES:
            self.assertEqual(self._check(rel)["status"], "pass", self._check(rel))
        self.assertEqual(self._check("README.md")["status"], "skip")

    def test_a_changed_profile_or_env_policy_names_the_value_to_set(self) -> None:
        pinned = ap.SANDBOX_PIN_RE.search((self.repo / ap.SANDBOX_PROFILE_PIN).read_text(encoding="utf-8"))
        for rel, old, new in (
            (ap.SANDBOX_PROFILE, "(version 1)", "(version 1) ; changed"),
            (ap.SANDBOX_PROFILE_ID, 'ENV_POLICY: &str = "', 'ENV_POLICY: &str = "x'),
        ):
            self._edit(rel, old, new)
            out = self._check(rel)
            self.assertEqual(out["status"], "fail")
            (found,) = out["diagnostics"]
            self.assertEqual(found["file"], ap.SANDBOX_PROFILE_PIN)
            self.assertIn("the sandbox profile changed: if that's intended, set this value and give the reason in the PR", found["message"])
            value = found["message"].rsplit(" ", 1)[1]
            # The named value is the one that makes it pass; then back to the pinned one.
            self._edit(ap.SANDBOX_PROFILE_PIN, pinned.group(1), value)
            self.assertEqual(self._check(rel)["status"], "pass")
            self._edit(ap.SANDBOX_PROFILE_PIN, value, pinned.group(1))
            self._edit(rel, new, old)

    def test_the_linux_note_alone_keeps_the_value(self) -> None:
        source = (self.repo / ap.SANDBOX_PROFILE_ID).read_text(encoding="utf-8")
        self._edit(ap.SANDBOX_PROFILE, ap._rust_str(source, "LINUX_PROFILE_NOTE"), "")
        self.assertEqual(self._check()["status"], "pass")

    def test_a_value_it_cannot_read_fails(self) -> None:
        self._edit(ap.SANDBOX_PROFILE_ID, "const ENV_POLICY:", "const ENV_RULES:")
        out = self._check(ap.SANDBOX_PROFILE_ID)
        self.assertEqual(out["status"], "fail")
        self.assertIn("ENV_POLICY", out["diagnostics"][0]["message"])


if __name__ == "__main__":
    unittest.main()
