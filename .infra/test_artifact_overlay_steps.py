#!/usr/bin/env python3
"""Inline lay placement, idempotence, and refusal of the retired ci-infra-overlay form (RFD 0284, cmux#82568)."""
from __future__ import annotations

import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402


def duplicate_keys(text: str) -> list[str]:
    """Independent of the writer: each key that occurs twice in one mapping."""
    out, todo = [], [("", yaml.compose(text))]
    while todo:
        where, node = todo.pop()
        if isinstance(node, yaml.MappingNode):
            seen: set[str] = set()
            for k, v in node.value:
                if k.value in seen:
                    out.append(where + k.value)
                seen.add(k.value)
                todo.append((where + k.value + ".", v))
        elif isinstance(node, yaml.SequenceNode):
            todo += [(where, v) for v in node.value]
    return sorted(out)
WF = """name: t
on: [push]
jobs:
  build:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      # read it
      - name: check
        if: github.event_name == 'push'
        run: scripts/ci/check.sh
  later:
    needs: build
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: python3 scripts/ci/other.py
  plain:
    runs-on: x
    steps:
      - run: echo hi
"""


class ArtifactOverlaySteps(unittest.TestCase):
    def run_tool(self, root: Path) -> str:
        return subprocess.run([sys.executable, str(HERE / "artifact_overlay_steps.py"), str(root)], check=True,
                              capture_output=True, text=True, stdin=subprocess.DEVNULL, timeout=300).stdout

    def rewrite(self, root: Path, text: str) -> dict:
        workflows = root / ".github" / "workflows"
        workflows.mkdir(parents=True)
        path = workflows / "t.yml"
        path.write_text(text)
        self.run_tool(root)
        out = path.read_text()
        self.assertEqual(duplicate_keys(out), [])
        self.assertIn("0 workflows, 0 inline lay steps", self.run_tool(root))
        self.assertEqual(path.read_text(), out, "repair must be byte-idempotent")
        return yaml.safe_load(out)

    def execute_readers(self, root: Path, workflow: dict, *, pool: bool = False, push: bool = True) -> None:
        """Execute the generated readers against stale checkout scripts and the inline replacement."""
        pool_cwd = "${{ startsWith(runner.name, 'cmux-runner-pool-') && '.' || '.ci-sparse/compile-route' }}"

        def resolve(value: str) -> str:
            return value.replace(pool_cwd, "." if pool else ".ci-sparse/compile-route")

        def enabled(step: dict) -> bool:
            cond = step.get("if")
            if cond is None:
                return True
            self.assertIn(cond, ("github.event_name == 'push'", "${{ github.event_name == 'push' }}"))
            return push

        for job in workflow["jobs"].values():
            steps = job.get("steps", [])
            readers = [s for s in steps if "scripts/ci/check.sh" in s.get("run", "")]
            for reader in readers:
                cwd = reader.get("working-directory", job.get("defaults", {}).get("run", {}).get(
                    "working-directory", workflow.get("defaults", {}).get("run", {}).get("working-directory", ".")))
                stale = root / resolve(cwd) / "scripts" / "ci" / "check.sh"
                stale.parent.mkdir(parents=True, exist_ok=True)
                stale.write_text("echo 'stale checkout script ran' >&2\nexit 91\n")
            for step in steps:
                if not enabled(step):
                    continue
                if step.get("name") == "Lay ci-stable scripts/ci (RFD 0284)":
                    self.assertEqual(step["uses"], "./.github/actions/ci-infra-lay")
                    target = root / resolve(step["with"]["path"]) / "check.sh"
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text("echo ci-stable-reader-ran\n")
                elif step in readers:
                    cwd = step.get("working-directory", job.get("defaults", {}).get("run", {}).get(
                        "working-directory", workflow.get("defaults", {}).get("run", {}).get("working-directory", ".")))
                    result = subprocess.run(["bash", "-c", step["run"]], cwd=root / resolve(cwd),
                                            capture_output=True, text=True, stdin=subprocess.DEVNULL,
                                            timeout=120)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(result.stdout.strip(), "ci-stable-reader-ran")

    def refuse(self, root: Path, text: str) -> str:
        workflows = root / ".github" / "workflows"
        workflows.mkdir(parents=True, exist_ok=True)
        (workflows / "t.yml").write_text(text)
        r = subprocess.run([sys.executable, str(HERE / "artifact_overlay_steps.py"), str(root)], capture_output=True,
                           text=True, stdin=subprocess.DEVNULL, timeout=300)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("the ci-infra-overlay form is retired", r.stderr)
        self.assertEqual((workflows / "t.yml").read_text(), text, "a workflow in the retired form is left untouched")
        return r.stderr

    def test_refuses_the_retired_overlay_job_its_needs_and_artifact_lays(self) -> None:
        text = """name: t
on: [push]
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
    with:
      name: t
  route:
    needs: ci-infra-overlay
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@abc
        with:
          pattern: ci-infra-overlay-*
          path: scripts/ci
      - name: Lay ci-stable copied tests (RFD 0284)
        uses: actions/download-artifact@abc
        with: {name: ci-infra-tests-run, path: tests}
      - run: bash scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            err = self.refuse(Path(d), text)
            for want in ("t.yml:ci-infra-overlay: the ci-infra-overlay job", "t.yml:route: needs ci-infra-overlay",
                         "(ci-infra-overlay-*)", "(ci-infra-tests-run)"):
                with self.subTest(want=want):
                    self.assertIn(want, err)

    def test_refuses_an_artifact_lay_alone_and_a_needs_result_gate(self) -> None:
        lay_only = WF.replace("      # read it\n", "      - uses: actions/download-artifact@abc\n"
                                                  "        with: {pattern: ci-infra-overlay-*, path: scripts/ci}\n")
        gate_only = WF.replace("    needs: build\n", "    needs: build\n    if: needs.ci-infra-overlay.result == 'success'\n")
        for text in (lay_only, gate_only):
            with self.subTest(text=text), tempfile.TemporaryDirectory() as d:
                self.refuse(Path(d), text)

    def test_sparse_block_before_reader(self) -> None:
        text = """jobs:
  three:
    steps:
      - uses: actions/checkout@abc
        with:
          sparse-checkout: |
            scripts/ci
      - run: scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            jobs = self.rewrite(Path(d), text)["jobs"]
            self.assertEqual(jobs["three"]["steps"][1]["uses"], "./.github/actions/ci-infra-lay")
            self.assertIn(".github/actions/ci-infra-lay", jobs["three"]["steps"][0]["with"]["sparse-checkout"])

    def test_pool_expression_executes_the_overlay_in_both_layouts(self) -> None:
        cwd = "${{ startsWith(runner.name, 'cmux-runner-pool-') && '.' || '.ci-sparse/compile-route' }}"
        text = """name: t
on: [push]
jobs:
  compile:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
        with:
          path: CWD
      - run: bash scripts/ci/check.sh
        working-directory: CWD
""".replace("CWD", cwd)
        for pool in (False, True):
            with self.subTest(pool=pool), tempfile.TemporaryDirectory() as d:
                root = Path(d)
                workflow = self.rewrite(root, text)
                self.assertEqual(workflow["jobs"]["compile"]["steps"][1]["with"]["path"], cwd + "/scripts/ci")
                self.execute_readers(root, workflow, pool=pool)

    def test_effective_run_defaults_and_step_override(self) -> None:
        text = """name: t
on: [push]
defaults:
  run:
    working-directory: workflow-tree
jobs:
  workflow-default:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: bash scripts/ci/check.sh
  job-default:
    runs-on: x
    defaults:
      run:
        working-directory: job-tree
    steps:
      - uses: actions/checkout@abc
      - run: bash scripts/ci/check.sh
      - run: bash scripts/ci/check.sh
        working-directory: step-tree
"""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflow = self.rewrite(root, text)
            self.execute_readers(root, workflow)
            destinations = [s["with"]["path"] for j in workflow["jobs"].values() for s in j.get("steps", [])
                            if s.get("name") == "Lay ci-stable scripts/ci (RFD 0284)"]
            self.assertEqual(destinations, ["workflow-tree/scripts/ci", "job-tree/scripts/ci", "step-tree/scripts/ci"])

    def test_a_conditional_download_does_not_cover_an_unconditional_reader(self) -> None:
        text = """name: t
on: [push]
jobs:
  check:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: bash scripts/ci/check.sh
        if: github.event_name == 'push'
      - run: bash scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflow = self.rewrite(root, text)
            self.execute_readers(root, workflow, push=False)

    def test_a_second_checkout_requires_a_new_download(self) -> None:
        text = """name: t
on: [push]
jobs:
  check:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: bash scripts/ci/check.sh
      - uses: actions/checkout@abc
      - run: bash scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            workflow = self.rewrite(Path(d), text)
            downloads = [s for s in workflow["jobs"]["check"]["steps"]
                         if s.get("name") == "Lay ci-stable scripts/ci (RFD 0284)"]
            self.assertEqual(len(downloads), 2)

    def test_nested_checkout_does_not_change_the_default_run_directory(self) -> None:
        text = """name: t
on: [push]
jobs:
  check:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
        with:
          path: nested-checkout
      - run: bash scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflow = self.rewrite(root, text)
            self.assertEqual(workflow["jobs"]["check"]["steps"][1]["with"]["path"], "scripts/ci")
            self.execute_readers(root, workflow)

    def test_many_destinations_remain_executable_and_idempotent(self) -> None:
        """Exercise one long job with many independently rooted readers, without an agent or network."""
        text = "name: t\non: [push]\njobs:\n  check:\n    runs-on: x\n    steps:\n      - uses: actions/checkout@abc\n"
        for n in range(128):
            text += f"      - run: bash scripts/ci/check.sh\n        working-directory: .ci-sparse/reader-{n}\n"
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            start = time.monotonic()
            workflow = self.rewrite(root, text)
            self.execute_readers(root, workflow)
            downloads = [s for s in workflow["jobs"]["check"]["steps"]
                         if s.get("name") == "Lay ci-stable scripts/ci (RFD 0284)"]
            self.assertEqual(len(downloads), 128)
            print(f"duress: 128 distinct cwd readers generated, executed, and rerun idempotently in {time.monotonic() - start:.3f}s")

    def test_a_job_that_already_lays_is_left_as_written(self) -> None:
        text = """name: t
on: [push]
jobs:
  report:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - name: Lay ci-stable scripts/ci (RFD 0284)
        id: ci_scripts
        if: ${{ steps.verdict.outputs.valid != 'true' }}
        continue-on-error: true
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - run: python3 "$GITHUB_WORKSPACE/scripts/ci/mint-receipt.py"
        if: ${{ steps.verdict.outputs.valid != 'true' && steps.ci_scripts.outcome == 'success' }}
"""
        with tempfile.TemporaryDirectory() as d:
            workflow = self.rewrite(Path(d), text)
            steps = workflow["jobs"]["report"]["steps"]
            self.assertEqual(len(steps), 3)
            self.assertTrue(steps[1]["continue-on-error"])
            self.assertEqual(steps[1]["id"], "ci_scripts")
            self.assertEqual(steps[1]["uses"], "./.github/actions/ci-infra-lay")
            self.assertIn("steps.verdict.outputs.valid", steps[1]["if"])

    def test_the_retired_reusable_workflow_is_named_and_never_called(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflows = root / ".github" / "workflows"
            workflows.mkdir(parents=True)
            producer = "on: workflow_call\njobs:\n  fetch:\n    runs-on: x\n    steps:\n      - run: echo\n"
            (workflows / "ci-infra-overlay.yml").write_text(producer)
            (workflows / "t.yml").write_text(WF)
            r = subprocess.run([sys.executable, str(HERE / "artifact_overlay_steps.py"), d], capture_output=True,
                               text=True, stdin=subprocess.DEVNULL, timeout=300)
            self.assertEqual(r.returncode, 1)
            self.assertIn("ci-infra-overlay.yml: the retired reusable workflow", r.stderr)
            self.assertEqual((workflows / "ci-infra-overlay.yml").read_text(), producer)
            out = (workflows / "t.yml").read_text()
            self.assertNotIn("ci-infra-overlay", out)
            self.assertEqual(out.count("uses: ./.github/actions/ci-infra-lay"), 2)

    def test_inline_lay_needs_no_artifact_mode_repair(self) -> None:
        text = WF.replace("        run: scripts/ci/check.sh\n",
                          "        working-directory: sub\n        run: scripts/ci/check.sh\n")
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflow = self.rewrite(root, text)
            for job in ("build", "later"):
                steps = workflow["jobs"][job]["steps"]
                at = [i for i, s in enumerate(steps) if s.get("name") == "Lay ci-stable scripts/ci (RFD 0284)"]
                self.assertEqual(len(at), 1, steps)
                lay = steps[at[0]]
                self.assertEqual(lay["uses"], "./.github/actions/ci-infra-lay")
                self.assertNotIn("timeout-minutes", lay)
                self.assertNotIn("Keep ci-stable script modes (RFD 0284)", [s.get("name") for s in steps])

    def test_a_called_and_dispatched_workflow_needs_no_producer(self) -> None:
        text = WF.replace("on: [push]\n", "on:\n  push:\n  workflow_call:\n    secrets:\n"
                          "      CI_INFRA_DEPLOY_KEY:\n        required: false\n")
        with tempfile.TemporaryDirectory() as d:
            workflow = self.rewrite(Path(d), text)
            self.assertNotIn("ci-infra-overlay", workflow["jobs"])
            self.assertNotIn("needs", workflow["jobs"]["build"])

    def test_writes_only_inline_steps_once(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            wf = root / ".github" / "workflows"
            wf.mkdir(parents=True)
            (wf / "t.yml").write_text(WF)
            self.assertIn("1 workflows, 2 inline lay steps", self.run_tool(root))
            out = (wf / "t.yml").read_text()
            self.assertNotIn("  ci-infra-overlay:", out)
            self.assertEqual(out.count("- name: Lay ci-stable scripts/ci (RFD 0284)"), 2)
            self.assertEqual(out.count("uses: ./.github/actions/ci-infra-lay"), 2)
            self.assertNotIn("needs: ci-infra-overlay", out)
            self.assertIn("    needs: build\n", out)
            self.assertIn("if: \"github.event_name == 'push'\"", out)
            self.assertNotIn("CI_INFRA_READ_TOKEN", out.split("ci-infra-overlay.yml")[0])
            self.assertFalse((wf / "ci-infra-overlay.yml").exists())
            self.run_tool(root)
            self.assertEqual((wf / "t.yml").read_text(), out)


    def test_preserves_existing_needs_of_every_shape(self) -> None:
        wf_text = """name: t
on:
  schedule:
    - cron: "0 * * * *"
jobs:
  unit:
    runs-on: x
    steps:
      - run: echo
  scalar:
    needs: unit
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: python3 scripts/ci/a.py
  flow:
    needs: [unit]
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: python3 scripts/ci/b.py
  block:
    runs-on: x
    steps:
      - uses: actions/checkout@abc
      - run: python3 scripts/ci/c.py
    needs:
      - unit
"""
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / ".github" / "workflows"
            wf.mkdir(parents=True)
            (wf / "t.yml").write_text(wf_text)
            self.run_tool(Path(d))
            out = (wf / "t.yml").read_text()
            self.assertEqual(out.count("needs:"), 3, out)
            self.assertIn("    needs: unit\n    runs-on: x\n    steps:", out)
            self.assertIn("    needs:\n      - unit\n", out)
            self.assertEqual(duplicate_keys(out), [])

    def test_adds_missing_test_lay_and_only_widens_sparse_readers(self) -> None:
        text = """jobs:
  unit:
    steps:
      - uses: actions/checkout@v4
        with:
          sparse-checkout: scripts/ci
      - run: python3 scripts/ci/changed_test_files.py --run
      - run: python3 scripts/ci/changed_test_files.py --run
  plain:
    steps:
      - uses: actions/checkout@v4
        with: {sparse-checkout: docs}
      - run: echo docs
  covered:
    steps:
      - uses: actions/checkout@v4
        with: {sparse-checkout: .github}
      - uses: ./.github/actions/ci-infra-lay
        with: {path: scripts/ci, pin: abc}
      - run: bash scripts/ci/check.sh
"""
        with tempfile.TemporaryDirectory() as d:
            jobs = self.rewrite(Path(d), text)["jobs"]
            steps = jobs["unit"]["steps"]
            self.assertEqual(len(steps), 5)
            self.assertEqual(steps[0]["with"]["sparse-checkout"].splitlines(),
                             ["scripts/ci", ".github/actions/ci-infra-lay"])
            self.assertEqual(steps[1]["with"], {"path": "scripts/ci"})
            self.assertEqual(steps[2]["with"], {"path": "tests", "what": "tests"})
            self.assertEqual(jobs["plain"]["steps"][0]["with"]["sparse-checkout"], "docs")
            self.assertEqual(jobs["covered"]["steps"][0]["with"]["sparse-checkout"], ".github")
            self.assertEqual(jobs["covered"]["steps"][1]["with"]["pin"], "abc")

    def test_a_lay_at_the_root_beside_a_backend_reader_is_not_moved(self) -> None:
        # A run step in backend/ that calls "$GITHUB_WORKSPACE/scripts/ci/x.sh" reads the root copy, so a job that
        # already lays moves and adds nothing (backend deploy jobs had lost the root lay, cmux#81601).
        text = """jobs:
  deploy:
    runs-on: x
    defaults:
      run:
        working-directory: backend
    steps:
      - uses: actions/checkout@abc
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - run: bash "$GITHUB_WORKSPACE/scripts/ci/deploy.sh"
"""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            workflows = root / ".github" / "workflows"
            workflows.mkdir(parents=True)
            (workflows / "t.yml").write_text(text)
            self.assertIn("0 workflows, 0 inline lay steps", self.run_tool(root))
            self.assertEqual((workflows / "t.yml").read_text(), text)

    def test_refuses_to_write_a_duplicate_key(self) -> None:
        """Any other duplicate key in a workflow it touches fails the run instead of being written."""
        with tempfile.TemporaryDirectory() as d:
            wf = Path(d) / ".github" / "workflows"
            wf.mkdir(parents=True)
            (wf / "t.yml").write_text(WF.replace("  plain:\n    runs-on: x\n", "  plain:\n    runs-on: x\n    runs-on: y\n"))
            r = subprocess.run([sys.executable, str(HERE / "artifact_overlay_steps.py"), d], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("duplicate keys ['jobs.plain.runs-on']", r.stderr)


if __name__ == "__main__":
    unittest.main()
