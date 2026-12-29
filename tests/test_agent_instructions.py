#!/usr/bin/env python3
"""Tests for scripts/ci/agent_instructions.py: each rule fails a small fixture repository."""
from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock
import multiprocessing
import os
import threading
import time

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/agent_instructions.py"
BASELINE = "scripts/ci/agent-instructions-budget.json"
ROOT_BUDGET = 8192


class CheckAgentInstructions(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def repo(self, files: dict[str, str], baseline: dict[str, int] | None = None) -> Path:
        tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, tmp, ignore_errors=True)
        for path, text in files.items():
            (tmp / path).parent.mkdir(parents=True, exist_ok=True)
            (tmp / path).write_text(text)
        if baseline is not None:
            (tmp / BASELINE).parent.mkdir(parents=True, exist_ok=True)
            (tmp / BASELINE).write_text(json.dumps(baseline))
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(tmp)], check=True)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(tmp), "add", "-A"], check=True)
        return tmp

    def run_check(self, tmp: Path, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), "--root", str(tmp), *args], capture_output=True, text=True,
                              stdin=subprocess.DEVNULL, timeout=300)

    def check(self, files: dict[str, str], baseline: dict[str, int] | None = None) -> subprocess.CompletedProcess:
        return self.run_check(self.repo(files, baseline))

    def fails_with(self, files: dict[str, str], message: str, baseline: dict[str, int] | None = None) -> None:
        r = self.check(files, baseline)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn(message, r.stderr)

    def test_clean_repository_passes(self):
        r = self.check({"CLAUDE.md": "# Repo\n\nRead [the guide](docs/guide.md).\n", "docs/guide.md": "# Guide\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_person_preamble_in_a_plan_fails(self):
        self.fails_with({"CLAUDE.md": "# Repo\n", "plans/x/pointers.md": "# Pointers\n\nLeo's side, updated 2026-10-03. Read STATUS.md first.\n"},
                        "per-person preamble")

    def test_person_preamble_as_a_heading_or_bold_fails(self):
        self.fails_with({"CLAUDE.md": "# Repo\n\n## Aziz's notes:\n"}, "per-person preamble")
        self.fails_with({"CLAUDE.md": "# Repo\n\n**Leo's side**, read this first.\n"}, "per-person preamble")

    def test_a_docs_page_outside_the_scope_is_not_read(self):
        r = self.check({"CLAUDE.md": "# Repo\n", "docs/changelog.md": "Ghostty's side: renders faster.\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_instructions_only_skips_plans(self):
        tmp = self.repo({"CLAUDE.md": "# Repo\n", "plans/x.md": "Leo's side, read this first.\n"})
        self.assertEqual(self.run_check(tmp, "--instructions-only").returncode, 0)
        self.assertEqual(self.run_check(tmp).returncode, 1)

    def test_grow_this_page_directive_fails(self):
        self.fails_with({"CLAUDE.md": "# Repo\n", "plans/a.md": "Start here. If you find something that isn't listed, add a line.\n"},
                        "add a line")

    def test_dated_header_in_an_instruction_file_fails(self):
        self.fails_with({"CLAUDE.md": "# Repo\n", "a/AGENTS.md": "# A\n\nUpdated 2026-11-18.\n"}, "dated 'updated YYYY-MM-DD' header")
        self.fails_with({"CLAUDE.md": "# Repo\n", "skills/a/SKILL.md": "---\nname: a\ndescription: A.\n---\n\nLast updated: 2026-11-18\n"},
                        "dated 'updated YYYY-MM-DD' header")

    def test_dated_header_in_a_results_page_passes(self):
        r = self.check({"CLAUDE.md": "# Repo\n", "docs/results/x.md": "# Result\n\nUpdated 2026-11-18.\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_root_over_budget_fails(self):
        self.fails_with({"CLAUDE.md": "x" * (ROOT_BUDGET + 1)}, f"over the {ROOT_BUDGET}-byte budget")

    def test_nested_file_may_shrink_but_not_grow(self):
        files = {"CLAUDE.md": "# Repo\n", "a/AGENTS.md": "y" * 9000}
        self.assertEqual(self.check(files, {"a/AGENTS.md": 9000}).returncode, 0)
        self.fails_with({**files, "a/AGENTS.md": "y" * 9001}, "grew past its recorded 9000 bytes", {"a/AGENTS.md": 9000})

    def test_update_baseline_lowers_but_never_adds(self):
        tmp = self.repo({"CLAUDE.md": "# Repo\n", "a/AGENTS.md": "y" * 8500, "b/AGENTS.md": "z" * 9000}, {"a/AGENTS.md": 9000})
        r = self.run_check(tmp, "--update-baseline")
        self.assertEqual(r.returncode, 1)
        self.assertIn("b/AGENTS.md: 9000 bytes, over", r.stderr)
        self.assertEqual(json.loads((tmp / BASELINE).read_text()), {"a/AGENTS.md": 8500})

    def test_dead_link_fails_and_code_urls_and_tool_schemes_pass(self):
        files = {"CLAUDE.md": "# Repo\n\nSee [a](docs/a%20b.md \"A\"), `[x](docs/<area>.md)`,\n```\n[y](nope.md)\n```\n"
                              "and [gone](docs/gone.md).\n",
                 "docs/a b.md": "# A\n", ".cursor/rules/main.mdc": "See [CLAUDE.md](mdc:CLAUDE.md).\n"}
        r = self.check(files)
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stderr.count("points at no file"), 1, r.stderr)
        self.assertIn("docs/gone.md points at no file", r.stderr)

    def test_selected_link_pages_pass_without_running_instruction_rules(self):
        tmp = self.repo({
            "CLAUDE.md": "x" * (ROOT_BUDGET + 1),
            "docs/guide.md": "# Guide\nSee [a](a%20b.md#section) and [web](https://example.com).\n"
                             "Example: `[x](missing.md)`\n",
            "docs/a b.md": "# A\n",
            "skills/README.md": "Read [the guide](../docs/guide.md).\n",
        })
        r = self.run_check(tmp, "--check-links", "docs/guide.md", "skills/README.md")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("2 page(s)", r.stdout)

    def test_selected_link_pages_report_missing_links_and_missing_inputs(self):
        tmp = self.repo({"docs/guide.md": "[gone](gone.md)\n"})
        r = self.run_check(tmp, "--check-links", "docs/guide.md", "docs/missing.md")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("docs/guide.md: link to gone.md points at no file", r.stderr)
        self.assertIn("docs/missing.md: cannot read", r.stderr)

    def test_selected_link_pages_require_repository_relative_files(self):
        tmp = self.repo({"docs/guide.md": "# Guide\n"})
        r = self.run_check(tmp, "--check-links", "../outside.md", str(tmp / "docs/guide.md"), "docs")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("../outside.md: expected a repository-relative path", r.stderr)
        self.assertIn(f"{tmp / 'docs/guide.md'}: expected a repository-relative path", r.stderr)
        self.assertIn("docs: cannot read", r.stderr)

    def test_selected_link_pages_cannot_be_combined_with_budget_update(self):
        tmp = self.repo({"docs/guide.md": "# Guide\n"})
        r = self.run_check(tmp, "--check-links", "docs/guide.md", "--update-baseline")
        self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
        self.assertFalse((tmp / BASELINE).exists())

    def test_long_skill_description_fails_and_block_scalars_count_their_text(self):
        self.fails_with({"CLAUDE.md": "# Repo\n", "skills/a/SKILL.md": "---\nname: a\ndescription: " + "w " * 600 + "\n---\n# A\n"},
                        "over the 1024 limit")
        r = self.check({"CLAUDE.md": "# Repo\n", "skills/a/SKILL.md": "---\nname: a\ndescription: >-\n  " + "w" * 1024 + "\n---\n# A\n"})
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_this_repository_passes(self):
        r = self.run_check(ROOT)
        self.assertEqual(r.returncode, 0, r.stderr)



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
    work.sort()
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
        and os.environ.get('TEST_AGENT_INSTRUCTIONS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
