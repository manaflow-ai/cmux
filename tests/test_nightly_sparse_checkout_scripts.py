#!/usr/bin/env python3
"""Every script a nightly.yml step calls is in the tree its job checked out.

Run 48679416459 (2026-12-10) died in decide at "Read the Node pins": bash exit 127 on
scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh. #79754 swapped the fetched ci-infra overlay
(which laid the whole scripts/ci over the job's tree) for one that only copies the in-tree
scripts/ci, and decide's "NEXT decision helper" checkout is a non-cone sparse checkout into the
workspace root that listed only the files decide used before the inline bodies moved into scripts.
"""
import re
from pathlib import Path

import yaml

CALL = re.compile(r"(?<![\w./$-])((?:\./)?scripts/ci/[\w./-]+\.(?:sh|py|cjs|mjs|js|ts))")


def covered(path, patterns, cone):
    rel = path.removeprefix("./")
    for pat in patterns:
        if pat.startswith("!"):
            continue
        if cone:
            d = pat.strip("/")
            if rel.startswith(d + "/") or "/" not in rel:
                return True
        else:
            p = "/" + rel
            if (pat.endswith("/") and p.startswith(pat)) or p == pat:
                return True
    return False


def gaps(workflow_text):
    doc = yaml.safe_load(workflow_text)
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        sparse = None
        for i, step in enumerate(job.get("steps") or []):
            uses = str(step.get("uses", ""))
            w = step.get("with") or {}
            if uses.startswith("actions/checkout@") and not w.get("path"):
                spec = w.get("sparse-checkout")
                if spec:
                    cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                    sparse = ([l.strip() for l in str(spec).splitlines() if l.strip()], cone)
                else:
                    sparse = None
                continue
            if sparse is None:
                continue
            run = str(step.get("run", ""))
            if "codeload.github.com" in run:
                # A fetched cmux-infra overlay lays the whole scripts/ci tree over the checkout.
                sparse = None
                continue
            body = run + "\n" + str(w.get("script", ""))
            for call in CALL.findall(body):
                if not covered(call, *sparse):
                    out.append((name, step.get("name") or step.get("id") or str(i), call))
    return out



import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"


class SparseCheckoutCarriesItsScripts(unittest.TestCase):
    def test_every_called_ci_script_is_in_the_job_checkout(self):
        self.assertEqual(gaps(NIGHTLY.read_text()), [],
                         "a step calls a scripts/ci file its job's sparse checkout leaves out; add it "
                         "(or /scripts/ci/) to that checkout's sparse-checkout list")

    def test_every_called_ci_script_exists_at_this_commit(self):
        text = NIGHTLY.read_text()
        missing = sorted({c.removeprefix("./") for c in CALL.findall(text)
                          if not (ROOT / c.removeprefix("./")).exists()})
        self.assertEqual(missing, [], "nightly.yml calls scripts/ci files this commit does not have")

    def test_the_detector_catches_run_48679416459(self):
        broken = """
jobs:
  decide:
    steps:
      - uses: actions/checkout@x
        with:
          sparse-checkout: |
            /scripts/ci/nightly-steps/decide.cjs
          sparse-checkout-cone-mode: false
      - name: Read the Node pins
        run: bash scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh
"""
        self.assertEqual(gaps(broken), [("decide", "Read the Node pins",
                                         "scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh")])
        fetched = broken.replace("      - name: Read the Node pins",
                                 "      - run: curl https://codeload.github.com/x\n      - name: Read the Node pins")
        self.assertEqual(gaps(fetched), [])


if __name__ == "__main__":
    unittest.main()
