#!/usr/bin/env python3
"""scripts/ci/github_token_budget_lint.py lists every step that spends the repository GITHUB_TOKEN and warns,
never fails, on one with no line in .github/github-token-budget.json."""

from __future__ import annotations

import contextlib
import io
import json
import re
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import github_token_budget_lint as lint  # noqa: E402
from github_token_polling import Scripts, _cached_shell_words, shell_words  # noqa: E402
import multiprocessing
import os
import threading
import time

OWN = "${{ github.token }}"


def spends(step: dict, job: dict | None = None, workflow: dict | None = None, scripts: Scripts | None = None) -> bool:
    return lint.step_spends(step, job or {}, workflow or {}, scripts)


class StepDetection(unittest.TestCase):
    def test_shell_queries_share_commands_but_not_mutable_results(self):
        from unittest import mock
        import github_token_polling as poll

        text = 'gh api repos/guard-runtime/example; sleep 3; bash scripts/ci/example.sh'
        with mock.patch.object(poll, "may_run_nested", wraps=poll.may_run_nested) as parse:
            first = poll._runs(text)
            expected = [words[:] for words in first]
            first[0].clear()
            first.clear()
            self.assertTrue(poll.shell_api(text))
            self.assertTrue(poll.shell_sleeps(text))
            self.assertEqual(poll.script_paths(text), ["scripts/ci/example.sh"])
            self.assertEqual(poll._runs(text), expected)
            self.assertEqual(parse.call_count, 1)
            changed = text.replace('gh api', 'echo api').replace('sleep 3', 'echo 3')
            self.assertFalse(poll.shell_api(changed))
            self.assertFalse(poll.shell_sleeps(changed))
            self.assertEqual(parse.call_count, 2)

    def test_shared_commands_keep_unknowns_and_callers_url_scope(self):
        import github_token_polling as poll

        text = 'curl "$GUARD_RUNTIME_ENDPOINT"'
        self.assertTrue(poll.shell_api(text, poll.api_url_pattern({"GUARD_RUNTIME_ENDPOINT"})))
        self.assertFalse(poll.shell_api(text, poll.api_url_pattern(set())))
        self.assertTrue(poll.shell_api(text, poll.api_url_pattern({"GUARD_RUNTIME_ENDPOINT"})))
        unreadable = "bash -c \"$GUARD_RUNTIME_COMMAND\""
        self.assertIn([], poll._runs(unreadable))
        self.assertTrue(poll.shell_api(unreadable))
        self.assertTrue(poll.shell_sleeps(unreadable))

    def test_shared_shell_lexing_reuses_only_exact_text_and_returns_fresh_lists(self):
        _cached_shell_words.cache_clear()
        self.addCleanup(_cached_shell_words.cache_clear)
        original = 'while true; do gh api x; sleep 1; done'
        changed = original.replace('gh api x', 'echo x')
        first = shell_words(original)
        expected = first[:]
        first.clear()
        self.assertEqual(shell_words(original), expected)
        self.assertEqual(_cached_shell_words.cache_info().hits, 1)
        self.assertEqual(_cached_shell_words.cache_info().misses, 1)
        self.assertNotEqual(shell_words(changed), expected)
        self.assertEqual(_cached_shell_words.cache_info().misses, 2)
        self.assertEqual(shell_words(original), expected)
        self.assertTrue(spends({"run": original, "env": {"GH_TOKEN": OWN}}))
        self.assertFalse(spends({"run": changed, "env": {"GH_TOKEN": OWN}}))

    def test_gh_and_curl_with_the_own_token(self):
        self.assertTrue(spends({"run": "gh pr view 1", "env": {"GH_TOKEN": OWN}}))
        self.assertTrue(spends({"run": 'curl -H "Authorization: Bearer $GITHUB_TOKEN" "$GITHUB_API_URL/repos/o/r"',
                                "env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}"}}))
        # The token is set on the job, the call on the step.
        self.assertTrue(spends({"run": "gh api rate_limit"}, {"env": {"GH_TOKEN": OWN}}))

    def test_a_call_through_a_wrapper_path_or_shell_counts(self):
        # Sweep of cmux#40784 F1: read by tests/shell_invocations.py, not a word scan.
        for run in ("env GH_PAGER= gh pr view 1", "/usr/bin/gh pr view 1", "timeout 30 gh api x",
                    "bash -c 'gh api x'", 'x="$(command gh run list)"'):
            with self.subTest(run):
                self.assertTrue(spends({"run": run, "env": {"GH_TOKEN": OWN}}))
        self.assertFalse(spends({"run": "echo gh api x", "env": {"GH_TOKEN": OWN}}))

    def test_another_token_or_no_call_does_not_count(self):
        self.assertFalse(spends({"run": "gh pr view 1", "env": {"GH_TOKEN": "${{ steps.app.outputs.token }}"}}))
        self.assertFalse(spends({"run": "echo hi", "env": {"GH_TOKEN": OWN}}))
        self.assertFalse(spends({"run": "gh pr view 1"}))  # gh has no token at all
        # An inner scope's App token hides the workflow's github.token.
        self.assertFalse(spends({"run": "gh pr view 1", "env": {"GH_TOKEN": "${{ secrets.APP }}"}},
                                {}, {"env": {"GH_TOKEN": OWN}}))

    def test_an_app_token_with_a_github_token_fallback_counts(self):
        self.assertTrue(spends({"run": "gh pr view 1",
                                "env": {"GH_TOKEN": "${{ steps.app.outputs.token || github.token }}"}}))

    def test_a_script_reading_its_own_env_name_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "scripts").mkdir()
            (root / "scripts" / "x.py").write_text(
                "import os, urllib.request\nurllib.request.urlopen('https://api.github.com/rate_limit')\n")
            (root / "scripts" / "quiet.py").write_text("print('no api')\n")
            (root / "scripts" / "alias.py").write_text(
                "import urllib.request\ndef read(path, opener=urllib.request.urlopen):\n    return opener(path)\n")
            scripts = Scripts(root)
            self.assertTrue(spends({"run": "python3 scripts/x.py", "env": {"BUDGET_TOKEN": OWN}}, scripts=scripts))
            self.assertFalse(spends({"run": "python3 scripts/quiet.py", "env": {"BUDGET_TOKEN": OWN}}, scripts=scripts))
            self.assertFalse(spends({"run": "python3 scripts/x.py", "env": {"BUDGET_TOKEN": "${{ secrets.X }}"}},
                                    scripts=scripts))
            # A callable bound to urlopen through a parameter default is an API call too.
            self.assertTrue(spends({"run": "python3 -I scripts/alias.py", "env": {"GH_TOKEN": OWN}}, scripts=scripts))

    def test_python_shell_and_heredocs(self):
        self.assertTrue(spends({"shell": "python", "env": {"GH_TOKEN": OWN},
                                "run": "import subprocess\nsubprocess.run(['gh', 'api', 'x'])\n"}))
        heredoc = "python3 - <<'PY'\nimport subprocess\nsubprocess.run(['gh', 'api', 'x'])\nPY\n"
        self.assertTrue(spends({"run": heredoc, "env": {"GH_TOKEN": OWN}}))
        # A workflow-level `defaults.run.shell: python` makes the step Python too.
        self.assertTrue(spends({"env": {"GH_TOKEN": OWN}, "run": "import subprocess\nsubprocess.run(['gh', 'api', 'x'])\n"},
                               {}, {"defaults": {"run": {"shell": "python"}}}))

    def test_github_script(self):
        script = {"uses": "actions/github-script@v7", "with": {"script": "await github.rest.pulls.get({})"}}
        self.assertTrue(spends(script))
        self.assertTrue(spends({**script, "with": {**script["with"], "github-token": OWN}}))
        self.assertFalse(spends({**script, "with": {**script["with"], "github-token": "${{ steps.app.outputs.token }}"}}))
        self.assertFalse(spends({"uses": "actions/github-script@v7", "with": {"script": "core.info('x')"}}))

    def test_api_calling_actions(self):
        self.assertTrue(spends({"uses": "actions/download-artifact@v4", "with": {"run-id": "1", "github-token": OWN}}))
        self.assertFalse(spends({"uses": "actions/download-artifact@v4", "with": {"name": "x"}}))  # this run's
        self.assertFalse(spends({"uses": "actions/download-artifact@v4",
                                 "with": {"run-id": "1", "github-token": "${{ steps.app.outputs.token }}"}}))
        self.assertTrue(spends({"uses": "dorny/paths-filter@v3", "with": {"filters": "x"}}))
        self.assertFalse(spends({"uses": "dorny/paths-filter@v3", "with": {"token": "${{ secrets.X }}"}}))
        self.assertTrue(spends({"uses": "actions/attest-build-provenance@v2", "with": {"subject-path": "x"}}))
        self.assertTrue(spends({"uses": "manaflow-ai/cla-github-action@v1",
                                "env": {"GITHUB_TOKEN": "${{ secrets.GITHUB_TOKEN }}"}}))
        self.assertFalse(spends({"uses": "actions/checkout@v6"}))
        self.assertFalse(spends({"uses": "actions/upload-artifact@v4"}))


class Lint(unittest.TestCase):
    def tree(self, workflow: str, budget: dict) -> tuple[Path, Path]:
        holder = tempfile.TemporaryDirectory()
        self.addCleanup(holder.cleanup)
        tmp = Path(holder.name)
        (tmp / ".github" / "workflows").mkdir(parents=True)
        (tmp / ".github" / "workflows" / "w.yml").write_text(textwrap.dedent(workflow))
        (tmp / ".github" / "github-token-budget.json").write_text(json.dumps({"steps": budget}))
        return tmp / ".github" / "workflows", tmp / ".github" / "github-token-budget.json"

    WORKFLOW = """
        on: push
        jobs:
          a:
            runs-on: ubuntu-24.04
            env:
              GH_TOKEN: ${{ github.token }}
            steps:
              - name: Read the PR
                run: gh pr view 1
              - name: New reader
                run: gh run list
              - name: Quiet
                run: echo hi
        """

    def run_main(self, workflows: Path, budget: Path) -> tuple[int, str]:
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            code = lint.main(["--workflows", str(workflows), "--budget", str(budget)])
        return code, out.getvalue()

    def test_an_unbudgeted_step_warns_and_never_fails(self):
        workflows, budget = self.tree(self.WORKFLOW, {"w.yml: Read the PR": "one read", "w.yml: Gone": "old"})
        self.assertEqual(lint.spending_steps(workflows), ["w.yml: New reader", "w.yml: Read the PR"])
        code, out = self.run_main(workflows, budget)
        self.assertEqual(code, 0)
        warnings = [line for line in out.splitlines() if line.startswith("::warning")]
        self.assertEqual(len(warnings), 1, out)
        self.assertTrue(warnings[0].startswith("::warning file=.github/workflows/w.yml,title=GITHUB_TOKEN budget::"
                                               "w.yml: New reader calls the GitHub API"))
        self.assertIn("github-token-budget.json", warnings[0])
        self.assertIn("no longer spends the token (drop its line from", out)
        self.assertIn("w.yml: Gone", out)

    def test_a_fully_budgeted_tree_is_quiet(self):
        workflows, budget = self.tree(self.WORKFLOW, {"w.yml: Read the PR": "x", "w.yml: New reader": "y"})
        code, out = self.run_main(workflows, budget)
        self.assertEqual(code, 0)
        self.assertNotIn("::warning", out)

    def test_a_broken_budget_file_warns_and_exits_zero(self):
        workflows, budget = self.tree(self.WORKFLOW, {})
        budget.write_text("{not json")
        code, out = self.run_main(workflows, budget)
        self.assertEqual(code, 0)
        self.assertIn("::warning title=GITHUB_TOKEN budget::the budget lint could not run", out)
        self.assertEqual(len([l for l in out.splitlines() if "could not run" in l]), 1)


    def test_fast_token_env_short_circuit_and_prefilter_match_unfiltered_scan(self):
        """Differential equivalence: env short-circuit + CSafeLoader + prefilter match full scan on
        no-token steps, own-token polling/spending steps, and unterminated expressions."""
        from unittest import mock
        import yaml
        import github_token_polling as poll
        with tempfile.TemporaryDirectory() as tmp:
            wf = Path(tmp) / ".github" / "workflows"
            wf.mkdir(parents=True)
            (wf / "noop.yml").write_text(
                "name: noop\njobs:\n  j:\n    steps:\n      - name: Plain\n        run: |\n"
                "          for i in 1 2; do gh api repos/o/r; sleep 1; done\n",
                encoding="utf-8",
            )
            (wf / "poll.yml").write_text(
                "name: poll\njobs:\n  j:\n    steps:\n      - name: Poll\n        env:\n"
                "          GH_TOKEN: ${{ github.token }}\n        run: |\n"
                "          for i in 1 2; do gh api repos/o/r; sleep 1; done\n",
                encoding="utf-8",
            )
            (wf / "unterm.yml").write_text(
                "name: unterm\njobs:\n  j:\n    steps:\n      - name: Unterm\n        env:\n"
                "          GH_TOKEN: \"${{ broken\"\n        run: |\n"
                "          for i in 1 2; do gh api repos/o/r; sleep 1; done\n",
                encoding="utf-8",
            )
            fast_poll = poll.polling_steps(wf)
            fast_spend = lint.spending_steps(wf)
            with mock.patch.object(poll, "_workflow_may_poll_own_token", return_value=True), \
                 mock.patch.object(poll, "env_can_use_own_token", return_value=True), \
                 mock.patch.object(lint, "_env_may_hand_own_token", return_value=True), \
                 mock.patch.object(yaml, "safe_load", wraps=yaml.safe_load):
                ref_poll = poll.polling_steps(wf)
                ref_spend = lint.spending_steps(wf)
            self.assertEqual(fast_poll, ref_poll)
            self.assertEqual(fast_spend, ref_spend)
            self.assertEqual(sorted(fast_poll), ["poll.yml: Poll", "unterm.yml: Unterm"])
            self.assertEqual(fast_spend, ["poll.yml: Poll", "unterm.yml: Unterm"])

class Repository(unittest.TestCase):
    def test_the_budget_file_parses_and_every_line_has_a_reason(self):
        budget = lint.load_budget(lint.BUDGET)
        self.assertTrue(budget)
        for key, reason in budget.items():
            with self.subTest(key=key):
                self.assertRegex(key, r"^[\w.-]+\.ya?ml: .+")
                self.assertTrue(reason.strip())

    def test_every_polling_step_is_also_a_spending_step(self):
        from github_token_polling import polling_steps
        found = set(lint.spending_steps(lint.WORKFLOWS))
        self.assertEqual([k for k in polling_steps(lint.WORKFLOWS) if k not in found], [])

    def test_the_checks_job_runs_the_lint_warn_only(self):
        # The checks job's slow commands live in scripts/ci/cmux-next-slow-checks.txt (#59284, the 512,000-byte
        # workflow limit): the lint is one line of a `[group]` there, and the step that waits for that group is
        # continue-on-error, so the lint warns and never turns the checks job red.
        import yaml
        groups: dict[str, list[str]] = {}
        name = None
        for line in (ROOT / "scripts" / "ci" / "cmux-next-slow-checks.txt").read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            if line.startswith("[") and line.endswith("]"):
                name = line[1:-1]
                groups.setdefault(name, [])
            elif name is not None:
                groups[name].append(line)
        found = [g for g, commands in groups.items() if any("github_token_budget_lint.py" in c for c in commands)]
        self.assertEqual(len(found), 1, found)
        self.assertIn("python3 tests/test_ci_github_token_budget.py", groups[found[0]])
        workflow = yaml.load((ROOT / ".github" / "workflows" / "cmux-next.yml").read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        waits = [s for s in workflow["jobs"]["checks"]["steps"]
                 if re.search(rf"run-checks-concurrently\.sh --wait \S+ {re.escape(found[0])}\s*$", str(s.get("run", "")))]
        self.assertEqual(len(waits), 1, found[0])
        self.assertIs(waits[0].get("continue-on-error"), True)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    method_prio = {name: idx for idx, name in enumerate(('test_every_polling_step_is_also_a_spending_step', 'test_fast_token_env_short_circuit_and_prefilter_match_unfiltered_scan', 'test_the_checks_job_runs_the_lint_warn_only'))}
    work.sort(key=lambda item: (method_prio.get(item[1], 99), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_GITHUB_TOKEN_BUDGET_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
