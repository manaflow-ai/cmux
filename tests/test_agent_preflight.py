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
import tempfile
import unittest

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

    def test_unread_github_context_never_passes_and_never_reads_as_needs_fix(self) -> None:
        # The workflow token's installation rate limit answered 403 (run 49667471072): no PR meta,
        # no other checks. Before: PASS "ready to land". Now: BLOCKED, named as infra.
        sha = "a" * 40
        err = "HTTP 403: API rate limit exceeded for installation."
        blocked = ap.evaluate_merge_readiness(
            head_sha=sha, parity_failed=False, pr_meta=None, check_runs=None, statuses=None, context_error=err,
        )
        self.assertEqual(blocked["verdict"], "BLOCKED")
        self.assertFalse(blocked["ready"])
        self.assertIn(ap.CONTEXT_UNAVAILABLE_HOLD, blocked["holds"])
        action = ap.choose_next_action(
            verdict="BLOCKED", pr_number=7, head_sha=sha, diagnostics=[], autofix_files=[], merge_readiness=blocked,
        )
        self.assertIn("not a finding of this PR", action)
        self.assertIn(err, action)
        # A parity failure is still the PR's own finding.
        nf = ap.evaluate_merge_readiness(
            head_sha=sha, parity_failed=True, pr_meta=None, check_runs=None, statuses=None, context_error=err,
        )
        self.assertEqual(nf["verdict"], "NEEDS_FIX")

    def test_describe_context_error_names_rate_limit(self) -> None:
        import email.message
        import io
        import urllib.error

        headers = email.message.Message()
        headers["x-ratelimit-remaining"] = "0"
        headers["x-ratelimit-reset"] = "1797375963"
        body = io.BytesIO(b'{"message": "API rate limit exceeded for installation. If you reach out..."}')
        exc = urllib.error.HTTPError("https://api.github.com/x", 403, "Forbidden", headers, body)
        detail = ap.describe_context_error(exc)
        self.assertIn("HTTP 403", detail)
        self.assertIn("API rate limit exceeded for installation", detail)
        self.assertIn("remaining 0", detail)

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


class AgentPreflightWorkflowContractTests(unittest.TestCase):
    def test_workflow_fetches_the_head_to_its_merge_base_and_judges_from_it(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in doc["jobs"]["preflight"]["steps"]}
        head = steps["Checkout PR head read-only for diff and parity inspection"]
        self.assertEqual(head.get("id"), "head")
        run = head["run"]
        self.assertIn("compare/${BASE_SHA}...${HEAD_SHA}", run)
        self.assertIn('--depth="$((ahead + 1))"', run)
        self.assertIn('echo "merge_base=$merge_base" >> "$GITHUB_OUTPUT"', run)
        self.assertIn('diff --name-only --diff-filter=ACMRT "$merge_base" "$HEAD_SHA"', run)
        # The registry check reads every workflow and test, so a change that triggers it checks them out.
        self.assertIn("printf '%s/\\n' .github ci tests scripts", run)
        check = steps["Run parity checks and publish agent-preflight Check Run"]
        self.assertEqual(check["env"]["MERGE_BASE"], "${{ steps.head.outputs.merge_base }}")
        self.assertIn('--base "$MERGE_BASE"', check["run"])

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


if __name__ == "__main__":
    unittest.main()
