#!/usr/bin/env python3
"""A later actions/checkout into a sparse workspace must widen the sparse set, in every workflow job.

actions/checkout keeps the sparse-checkout config an earlier checkout of the same path wrote when the later one
gives no sparse-checkout input, so the "full" checkout materializes only the first step's paths. A test that reads a
fixture outside them dies with FileNotFoundError: changed-tests.yml's "Checkout the full tree for changed tests"
did this (#77541 red on tests/fixtures/test_reds/*.log; #77847 widened it to "/*"). This test derives the check
from the workflows themselves, so the next job that repeats the shape fails on the pull request that adds it.

A later checkout passes when it sets sparse-checkout itself ("/*" for the whole tree), when a run step between
them removes the workspace's .git (a fresh clone), or when its `if` is the negation of the sparse step's `if` (only
one of them runs). MUTUALLY_EXCLUSIVE names the pairs whose conditions exclude each other in a form this test does
not parse, each with why.
"""
import re
import sys
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import gh_expressions  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"

# (workflow file, job, later checkout's step name): why the sparse step and this one never both run.
MUTUALLY_EXCLUSIVE = {
    ("cmux-next-web-bundle-publish.yml", "build", "Check out the whole tree"):
        "its if (inputs.pr || inputs.ref || NEXT_WEB_BUNDLE_SPARSE == '0') is the De Morgan negation of the sparse step's",
}

RESETS_GIT = re.compile(r"\brm\s+-[a-z]*r[a-z]*f?[a-z]*\s+[^\n;&|]*\.git\b|find \. -mindepth 1 -maxdepth 1 -exec rm -rf")


def condition(step):
    text = str(step.get("if") or "").strip()
    m = gh_expressions.STRIPPED.fullmatch(text)
    return re.sub(r"\s+", " ", m.group(1) if m else text).strip()


def negates(a, b):
    if not a or not b:
        return False
    return b in (f"!({a})", f"! ({a})") or a in (f"!({b})", f"! ({b})")


def is_checkout(step):
    return str(step.get("uses", "")).startswith("actions/checkout@")


def path_of(step):
    return str((step.get("with") or {}).get("path") or ".").strip("/") or "."


def findings(workflows=WORKFLOWS):
    out = []
    for workflow in sorted(workflows.glob("*.y*ml")):
        data = _safe_load_yaml(workflow.read_text(encoding="utf-8")) or {}
        for job_name, job in (data.get("jobs") or {}).items():
            sparse = {}  # checkout path -> the step that left it sparse
            for step in (job or {}).get("steps") or []:
                if RESETS_GIT.search(str(step.get("run") or "")):
                    sparse.clear()
                if not is_checkout(step):
                    continue
                where = path_of(step)
                if (step.get("with") or {}).get("sparse-checkout"):
                    sparse[where] = step
                    continue
                earlier = sparse.get(where)
                if earlier is None:
                    continue
                name = str(step.get("name") or step.get("uses"))
                if negates(condition(earlier), condition(step)):
                    continue
                if (workflow.name, job_name, name) in MUTUALLY_EXCLUSIVE:
                    continue
                out.append(
                    f"{workflow.name} job {job_name}: checkout {name!r} (path {where}) follows the sparse checkout "
                    f"{earlier.get('name')!r} without a sparse-checkout input, so it keeps that sparse set. "
                    "Give it sparse-checkout-cone-mode: false and sparse-checkout: /* (or the paths it needs)."
                )
    return out


class CheckoutWidensSparse(unittest.TestCase):
    def test_no_checkout_keeps_an_earlier_sparse_set(self):
        self.assertEqual(findings(), [])

    def test_exclusions_still_exist(self):
        for workflow, job, name in MUTUALLY_EXCLUSIVE:
            data = _safe_load_yaml((WORKFLOWS / workflow).read_text(encoding="utf-8"))
            names = [s.get("name") for s in data["jobs"][job]["steps"]]
            self.assertIn(name, names, f"stale MUTUALLY_EXCLUSIVE entry {workflow} {job} {name}")

    def test_it_catches_the_changed_tests_shape(self):
        # The pre-#77847 changed-tests.yml: a full checkout after the sparse routing checkout, no sparse input.
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "x.yml").write_text(
                "jobs:\n  run:\n    steps:\n"
                "      - name: Checkout routing inputs\n        uses: actions/checkout@v6\n"
                "        with:\n          sparse-checkout: |\n            /tests/**/*.py\n"
                "      - name: Checkout the full tree\n        if: steps.c.outputs.full == 'true'\n"
                "        uses: actions/checkout@v6\n        with:\n          fetch-depth: 2\n"
            )
            self.assertEqual(len(findings(Path(tmp))), 1)
            text = (Path(tmp) / "x.yml").read_text() + "          sparse-checkout: |\n            /*\n"
            (Path(tmp) / "x.yml").write_text(text)
            self.assertEqual(findings(Path(tmp)), [])

    def test_negated_condition_and_reset_pass(self):
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "x.yml").write_text(
                "jobs:\n  a:\n    steps:\n"
                "      - name: s\n        if: ${{ vars.X != '0' }}\n        uses: actions/checkout@v6\n"
                "        with:\n          sparse-checkout: /a/\n"
                "      - name: f\n        if: ${{ !(vars.X != '0') }}\n        uses: actions/checkout@v6\n"
                "  b:\n    steps:\n"
                "      - name: s\n        uses: actions/checkout@v6\n        with:\n          sparse-checkout: /a/\n"
                "      - run: rm -rf \"$GITHUB_WORKSPACE/.git\"\n"
                "      - name: retry\n        uses: actions/checkout@v6\n"
            )
            self.assertEqual(findings(Path(tmp)), [])


if __name__ == "__main__":
    sys.exit(unittest.main())
