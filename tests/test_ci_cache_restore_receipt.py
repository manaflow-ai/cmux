#!/usr/bin/env python3
"""Exercise receipt classification and the real composite's shell wiring."""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import shutil
import tempfile
import unittest

import yaml

_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_SAFE_DUMPER = getattr(yaml, "CSafeDumper", yaml.SafeDumper)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
SPEC = importlib.util.spec_from_file_location("receipt", ROOT / "scripts/ci/cache_restore_receipt.py")
MODULE = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MODULE)
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps as STEPS  # noqa: E402


class CacheRestoreReceiptTests(unittest.TestCase):
    def test_contract_runs_when_its_inspected_files_change(self):
        # The contract is the `cache-receipts` step of the PR pipeline (ci/steps.toml); its `inputs` route it.
        step = STEPS.load().steps["cache-receipts"]
        inspected = [
            ".github/actions/cache-restore/action.yml", ".github/actions/cache-save/action.yml",
            ".github/workflows/ci.yml", ".github/workflows/ci-macos.yml", ".github/workflows/nightly.yml",
            "scripts/check-test-determinism.py",
            "scripts/ci/cache_restore_receipt.py", "tests/test_ci_cache_restore_receipt.py",
            "tests/test_ci_pull_request_caches_are_read_only.py",
            # The table and its runner: a change to the step itself runs it.
            "ci/steps.toml", "scripts/ci/ci_steps.py",
        ]
        self.assertTrue(step.blocks)
        self.assertEqual(step.job, "linux")
        for path in inspected:
            with self.subTest(path=path):
                self.assertTrue(STEPS.routed(step, [path]))
        self.assertFalse(STEPS.routed(step, ["README.md"]))

    def test_contract_uses_runner_python_without_setup_action(self):
        table = STEPS.load()
        step = table.steps["cache-receipts"]
        # The job's setup makes the one venv with the workflow parser; its bin leads the steps' PATH,
        # so the step's `python3` is that Python.
        self.assertIn("scripts/ci/venv-with-packages.sh", table.setup["linux"])
        self.assertIn("PyYAML==6.0.3", table.setup["linux"])
        self.assertIn('"$CI_TOOLS"', table.setup["linux"])
        self.assertNotIn("setup-python", table.setup["linux"])
        commands = [line for line in step.run.splitlines() if line.strip()]
        self.assertEqual(commands, [
            "python3 tests/test_ci_cache_restore_receipt.py",
            "python3 scripts/check-test-determinism.py --roots tests/test_ci_cache_restore_receipt.py --strict",
        ])

    def test_read_only_guard_accepts_receipts_but_rejects_extra_effects(self):
        with tempfile.TemporaryDirectory() as temporary:
            base = Path(temporary) / "base"
            # The guard reads every workflow (it globs .github/workflows), so
            # the fixture carries the whole tree rather than a list that drifts.
            shutil.copytree(ROOT / ".github", base / ".github")
            guard = "tests/test_ci_pull_request_caches_are_read_only.py"
            (base / guard).parent.mkdir(parents=True)
            shutil.copyfile(ROOT / guard, base / guard)
            # The guard reads jobs through tests/workflow_jobs.py, which it imports from its own tree.
            shutil.copyfile(ROOT / "tests/workflow_jobs.py", base / "tests/workflow_jobs.py")
            # workflow_jobs finds each `${{ }}` with scripts/ci/gh_expressions.py.
            (base / "scripts/ci").mkdir(parents=True)
            shutil.copyfile(ROOT / "scripts/ci/gh_expressions.py", base / "scripts/ci/gh_expressions.py")
            # The guard reads nightly.yml's decide script through tests/nightly_workflow_text.py, which puts the
            # step files back inline (cmux#73996 moved them out of nightly.yml, cmux#80506 added scripts/nightly/).
            # The fixture copies every directory that helper names in its guard-inputs line, so a new one is not missed.
            helper = ROOT / "tests/nightly_workflow_text.py"
            shutil.copyfile(helper, base / "tests/nightly_workflow_text.py")
            inputs = next(line for line in helper.read_text().splitlines() if line.startswith("# guard-inputs:"))
            for entry in inputs.split(":", 1)[1].split():
                if entry.endswith("/") and not (base / entry).exists():
                    shutil.copytree(ROOT / entry, base / entry)
            original = (base / ".github/actions/cache-restore/action.yml").read_text()
            original_workflow = (base / ".github/workflows/cmux-tui-build-package.yml").read_text()
            cases = (
                (None, True), ("receipt_command", False), ("overlapping_route", False),
                ("next_writer_or", False), ("next_writer_wrong_branch", False),
                ("next_writer_wrong_bucket", False),
            )

            def run_case(index: int, mutation: str | None, valid: bool):
                fixture = Path(temporary) / f"case-{index}"
                (fixture / "tests").mkdir(parents=True)
                shutil.copyfile(base / guard, fixture / guard)
                for item in (base / "tests").iterdir():
                    if item.name != Path(guard).name:
                        (fixture / "tests" / item.name).symlink_to(item)
                for item in base.iterdir():
                    if item.name not in ("tests", ".github"):
                        (fixture / item.name).symlink_to(item)
                (fixture / ".github/workflows").mkdir(parents=True)
                (fixture / ".github/actions/cache-restore").mkdir(parents=True)
                for item in (base / ".github").iterdir():
                    if item.name not in ("workflows", "actions"):
                        (fixture / ".github" / item.name).symlink_to(item)
                for item in (base / ".github/actions").iterdir():
                    if item.name != "cache-restore":
                        (fixture / ".github/actions" / item.name).symlink_to(item)
                for item in (base / ".github/actions/cache-restore").iterdir():
                    if item.name != "action.yml":
                        (fixture / ".github/actions/cache-restore" / item.name).symlink_to(item)
                for item in (base / ".github/workflows").iterdir():
                    if item.name != "cmux-tui-build-package.yml":
                        (fixture / ".github/workflows" / item.name).symlink_to(item)
                action_path = fixture / ".github/actions/cache-restore/action.yml"
                workflow_path = fixture / ".github/workflows/cmux-tui-build-package.yml"
                action = yaml.load(original, Loader=_SAFE_LOADER)
                workflow_path.write_text(original_workflow)
                if mutation == "receipt_command":
                    action["runs"]["steps"][-1]["run"] += "\necho unexpected-write"
                elif mutation == "overlapping_route":
                    next(step for step in action["runs"]["steps"] if step.get("id") == "warp")["if"] = "always()"
                elif mutation and mutation.startswith("next_writer_"):
                    workflow = yaml.load(original_workflow, Loader=_SAFE_LOADER)
                    job = workflow["jobs"]["cross-build-windows"]
                    environment = workflow_jobs.environment_spec(job)["name"]
                    if mutation == "next_writer_or":
                        changes = {"environment": environment.replace("&& github.event_name", "|| github.event_name")}
                    elif mutation == "next_writer_wrong_branch":
                        changes = {"environment": environment.replace("refs/heads/feat-cmux-next", "refs/heads/main")}
                    else:
                        changes = {"env": {**workflow_jobs.effective_env(None, job), "CI_CACHE_R2_BUCKET": "cmux-ci-cache"}}
                    workflow["jobs"]["cross-build-windows"] = workflow_jobs.copy_job(job, changes)
                    workflow_path.write_text(yaml.dump(workflow, Dumper=_SAFE_DUMPER))
                action_path.write_text(yaml.dump(action, Dumper=_SAFE_DUMPER))
                result = subprocess.run([sys.executable, str(fixture / guard)], capture_output=True, text=True,
                                        stdin=subprocess.DEVNULL, timeout=120)
                return mutation, valid, result

            with ThreadPoolExecutor(max_workers=len(cases)) as pool:
                results = list(pool.map(lambda item: run_case(*item),
                                        ((i, m, v) for i, (m, v) in enumerate(cases))))
            for mutation, valid, result in results:
                with self.subTest(mutation=mutation):
                    self.assertEqual(result.returncode == 0, valid, result.stdout + result.stderr)
                    if mutation and mutation.startswith("next_writer_"):
                        self.assertIn("cmux-tui-build-package.yml cross-build-windows:", result.stdout)
                        if mutation == "next_writer_wrong_bucket":
                            self.assertIn("must write only the cmux-ci-cache-next bucket", result.stdout)
                        else:
                            self.assertIn("must declare environment:", result.stdout)

    def test_all_routes_distinguish_exact_prefix_unavailable_and_error(self):
        for route in ("github", "warp", "r2"):
            for outcome, hit, matched, expected in (
                ("success", "true", "family-exact", "exact"),
                ("success", "false", "family-older", "prefix"),
                ("success", "", "", "miss_or_unavailable"),
                ("success", "false", "", "miss_or_unavailable"),
                ("failure", "true", "family-exact", "error"),
                ("cancelled", "", "", "cancelled"),
            ):
                with self.subTest(route=route, expected=expected):
                    env = {f"CACHE_{route.upper()}_OUTCOME": outcome,
                           f"CACHE_{route.upper()}_HIT": hit,
                           f"CACHE_{route.upper()}_MATCHED": matched,
                           "CACHE_STARTED_NS": "1000000000"}
                    result = MODULE.receipt(env, 3500000000)
                    self.assertEqual(result["result"], expected)
                    self.assertEqual(result["elapsed_seconds"], 2.5)
                    self.assertEqual(result["matched_key"], matched or None)

    def test_missing_ambiguous_and_invalid_clock_evidence_remains_unknown(self):
        for env in ({}, {"CACHE_GITHUB_OUTCOME": "success", "CACHE_R2_OUTCOME": "success"}):
            self.assertEqual(MODULE.receipt(env, 100)["result"], "unknown")
        for started in ("", "not-a-clock", "-1", "101"):
            self.assertIsNone(MODULE.receipt({"CACHE_STARTED_NS": started}, 100)["elapsed_seconds"])

    def test_real_composite_reports_provider_outputs_without_changing_cache_contract(self):
        action = yaml.load((ROOT / ".github/actions/cache-restore/action.yml").read_text(), Loader=_SAFE_LOADER)
        steps = action["runs"]["steps"]
        start = next(step for step in steps if step.get("id") == "receipt-clock")
        report = next(step for step in steps if step.get("id") == "receipt")
        self.assertTrue(start["continue-on-error"])
        self.assertEqual(report["if"], "always()")
        self.assertTrue(report["continue-on-error"])
        self.assertEqual(action["inputs"]["backend"]["default"], "")
        self.assertEqual(action["outputs"]["cache-hit"]["value"],
                         "${{ steps.github.outputs.cache-hit || steps.warp.outputs.cache-hit || steps.r2.outputs.cache-hit }}")
        # Resolve only the expressions present in the real measurement step;
        # external cache actions are simulated at their documented output boundary.
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            env = {**os.environ, "GITHUB_OUTPUT": str(directory / "output"),
                   "GITHUB_STEP_SUMMARY": str(directory / "summary"),
                   "GITHUB_ACTION_PATH": str(ROOT / ".github/actions/cache-restore")}
            subprocess.run(["bash", "-e", "-c", start["run"]], env=env, check=True, stdin=subprocess.DEVNULL, timeout=60)
            timestamp = (directory / "output").read_text().strip().split("=", 1)[1]
            values = {"inputs.backend": "warp", "inputs.key": "xcode-cas-quote'\n```$never_execute",
                      "steps.receipt-clock.outputs.started_ns": timestamp}
            for route in ("github", "warp", "r2"):
                values[f"steps.{route}.outcome"] = "success" if route == "github" else "skipped"
                values[f"steps.{route}.outputs.cache-hit"] = "false" if route == "github" else ""
                values[f"steps.{route}.outputs.cache-matched-key"] = "xcode-cas-prior" if route == "github" else ""
            for name, expression in report["env"].items():
                env[name] = values[expression.removeprefix("${{ ").removesuffix(" }}")]
            output = subprocess.check_output(["bash", "-e", "-c", report["run"]], env=env, text=True, stdin=subprocess.DEVNULL, timeout=60)
            record = json.loads(output.removeprefix("CMUX_CACHE_RESTORE "))
            self.assertEqual(record["action_route"], "github-cache")
            self.assertEqual(record["requested_backend"], "warp")
            self.assertEqual(record["result"], "prefix")
            self.assertEqual(record["key"], values["inputs.key"])
            # This integration case proves clock evidence reaches the receipt.
            # Duration arithmetic is asserted against injected clocks above,
            # never against the scheduling of these real subprocesses.
            self.assertIsInstance(record["elapsed_seconds"], float)
            self.assertIn("physical storage provider", (directory / "summary").read_text())


if __name__ == "__main__":
    unittest.main()
