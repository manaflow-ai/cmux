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


class AgentPreflightRateLimitTests(unittest.TestCase):
    def test_rate_limit_waits_for_the_reset_and_other_errors_do_not(self) -> None:
        exhausted = {"X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1100"}
        self.assertEqual(ap.rate_limit_delay(403, exhausted, 1000.0), 101.0)
        self.assertEqual(ap.rate_limit_delay(429, {"Retry-After": "7"}, 1000.0), 8.0)
        # A plain permission 403 (budget left) and any other status are real answers, not waits.
        self.assertIsNone(ap.rate_limit_delay(403, {"X-RateLimit-Remaining": "4000"}, 1000.0))
        self.assertIsNone(ap.rate_limit_delay(404, exhausted, 1000.0))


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
