"""pr-router.yml lints a change to .github/ on every head, whatever its tier.

cmux#75631 put timeout-minutes on a job that calls a reusable workflow: actionlint syntax-check, and GitHub starts no
run of that file. The only lint (scripts/ci/workflow_start_lint.py) ran in cmux-next-guards.yml, which the router
starts on the full tier, and that head was cheap, so it merged and every cmux-tui-artifacts.yml push run failed.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
ROUTER = (ROOT / ".github/workflows/pr-router.yml").read_text()
NAME = "A change to a workflow adds no actionlint syntax finding"


class RouterLintsEveryWorkflowChange(unittest.TestCase):
    def step(self) -> str:
        i = ROUTER.index("- name: " + NAME)
        return ROUTER[i:ROUTER.index("\n      - name:", i + 1)]

    def test_step_runs_the_lint_with_no_tier_or_route_condition(self):
        step = self.step()
        self.assertNotRegex(step, r"(?m)^        if:", "a tier or route condition lets a cheap head skip it")
        self.assertIn("scripts/ci/workflow_start_lint.py", step)
        self.assertIn("install-actionlint.sh", step)

    def test_the_sparse_checkout_carries_what_the_step_runs(self):
        block = ROUTER[:ROUTER.index("- name: " + NAME)]
        block = block[block.rindex("sparse-checkout: |"):]
        for need in ("scripts/ci/workflow_start_lint.py", "scripts/ci/install-actionlint.sh", ".github/workflows/",
                     ".github/actionlint.yaml"):
            self.assertIn(need, block)

    def test_the_step_sits_in_the_job_that_runs_on_every_head(self):
        before = ROUTER[:ROUTER.index("- name: " + NAME)]
        job = re.findall(r"(?m)^  ([a-z-]+):\n", before)[-1]
        self.assertEqual(job, "route")


if __name__ == "__main__":
    unittest.main()
