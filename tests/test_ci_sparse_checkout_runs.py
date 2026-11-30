#!/usr/bin/env python3
"""A sparse checkout carries every repository script its job's run steps start.

#67988 had the gesture-conflict step run `python3 -I scripts/ci/ios_sim_run.py` while the job's sparse checkout
held only .github/actions/fleet-client, .gitmodules and scripts/ci/fleet_client_fetch.py: every run that reached
the step failed in about a second with "can't open file ... scripts/ci/ios_sim_run.py" (feat-cmux-next runs
46288636077, 46292420834, 46293452733, 46297667903). tests/test_ci_fleet_client_fetch.py holds one file of this
class (the fetch script); this test holds all of them: for each job, a run step after a root sparse checkout
(no `path:`, no `working-directory:`) that starts `python3 [flags] PATH`, `bash PATH`, `sh PATH` or `./PATH` for a
repository path needs that path inside the checkout's patterns. A spec that is a `${{ }}` expression, or one a
later step widens (`git sparse-checkout set|add`, a write to .git/info/sparse-checkout, prefetch-sparse-checkout.sh),
is not known here, so the job is left out from that point.
"""

from __future__ import annotations

import fnmatch
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def _matches(core: str, path: str) -> bool:
    if core.startswith("/") or "/" in core:
        return fnmatch.fnmatchcase(path, core.lstrip("/")) and path.count("/") == core.lstrip("/").count("/")
    return fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], core)


def _checkout_has(spec, cone: bool, rel: str) -> bool:
    """Whether a sparse-checkout spec (as actions/checkout takes it) brings `rel` into the tree.

    Cone mode: a listed directory brings its whole subtree, and the root's files always come. Non-cone mode: the
    patterns are gitignore-style, the last one that matches the path or a directory above it decides.
    """
    if spec is None:
        return True
    pats = [line.strip() for line in str(spec).splitlines() if line.strip() and not line.strip().startswith("#")]
    if cone:
        dirs = [p.strip("/") for p in pats]
        return "/" not in rel or any(rel == d or rel.startswith(d + "/") for d in dirs)
    parts = rel.split("/")
    prefixes = [("/".join(parts[:i]), i < len(parts)) for i in range(1, len(parts) + 1)]
    keep = False
    for pat in pats:
        neg = pat.startswith("!")
        core = pat[1:] if neg else pat
        dir_only = core.endswith("/")
        core = core.rstrip("/")
        if any(_matches(core, p) and (is_dir or not dir_only) for p, is_dir in prefixes):
            keep = not neg
    return keep

WIDENS = re.compile(r"sparse-checkout\s+(?:set|add|disable)|info/sparse-checkout|prefetch-sparse-checkout")
TOPS = r"(?:scripts|tools|tests|\.github)"
STARTS = re.compile(
    r"(?:^|[\s;&|(])(?:python3?(?:\s+-[A-Za-z]+)*\s+|bash\s+|sh\s+|\./)"
    rf"(?:\$GITHUB_WORKSPACE/|\$\{{GITHUB_WORKSPACE\}}/)?({TOPS}/[\w./-]+)"
)


def started_paths(run: str) -> list[str]:
    """Repository paths a run script starts, comment lines left out."""
    found = []
    for line in run.splitlines():
        if line.lstrip().startswith("#"):
            continue
        found += [m.rstrip(".") for m in STARTS.findall(line)]
    return found


def gaps(workflow: dict) -> list[str]:
    bad = []
    for name, job in ((workflow or {}).get("jobs") or {}).items():
        spec = None
        cone = True
        if (job.get("defaults") or {}).get("run", {}).get("working-directory"):
            continue
        for step in job.get("steps") or []:
            uses = str(step.get("uses", ""))
            if uses.startswith("actions/checkout"):
                w = step.get("with") or {}
                if str(w.get("path", "")).strip("/") in ("", "."):
                    spec = w.get("sparse-checkout")
                    cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                    if spec is not None and "${{" in str(spec):
                        spec = None
                continue
            run = step.get("run")
            if spec is None or not run or step.get("working-directory"):
                continue
            if WIDENS.search(str(run)):
                spec = None
                continue
            for rel in started_paths(str(run)):
                if not _checkout_has(spec, cone, rel):
                    bad.append(f"job {name} step {step.get('name') or '?'!r}: {rel}")
    return bad


class SparseCheckoutsCarryWhatTheyRun(unittest.TestCase):
    def test_every_workflow(self):
        import yaml

        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            bad += [f"{wf.relative_to(ROOT)} {g}" for g in gaps(yaml.safe_load(wf.read_text()))]
        self.assertEqual(bad, [], "add each started script to that job's sparse-checkout patterns")

    def test_the_gesture_shape_is_caught(self):
        wf = {"jobs": {"g": {"steps": [
            {"uses": "actions/checkout@x", "with": {"sparse-checkout": ".github/actions/fleet-client\n",
                                                   "sparse-checkout-cone-mode": False}},
            {"run": "# python3 scripts/ci/in_a_comment.py\npython3 -I scripts/ci/ios_sim_run.py --ref x | tee log"},
        ]}}}
        self.assertEqual(gaps(wf), ["job g step '?': scripts/ci/ios_sim_run.py"])
        wf["jobs"]["g"]["steps"][0]["with"]["sparse-checkout"] += "scripts/ci/ios_sim_run.py\n"
        self.assertEqual(gaps(wf), [])

    def test_full_checkouts_and_other_paths_pass(self):
        wf = {"jobs": {"a": {"steps": [{"uses": "actions/checkout@x"}, {"run": "python3 scripts/x.py"}]},
                       "b": {"steps": [{"uses": "actions/checkout@x", "with": {"path": "sub", "sparse-checkout": "a"}},
                                       {"run": "bash scripts/y.sh"}]}}}
        self.assertEqual(gaps(wf), [])
        wf = {"jobs": {"c": {"steps": [{"uses": "actions/checkout@x", "with": {"sparse-checkout": "/a\n",
                                                                               "sparse-checkout-cone-mode": False}},
                                       {"run": "bash a/prefetch-sparse-checkout.sh < a/list.txt"},
                                       {"run": "python3 scripts/ci/later.py"}]},
                       "d": {"steps": [{"uses": "actions/checkout@x", "with": {"sparse-checkout": "${{ x && 'a' }}"}},
                                       {"run": "python3 scripts/ci/later.py"}]}}}
        self.assertEqual(gaps(wf), [])

    def test_the_spec_reader(self):
        self.assertTrue(_checkout_has("/*\n!/cmux-next-ios/verify/\n", False, "scripts/ci/a.py"))
        self.assertFalse(_checkout_has("/*\n!/cmux-next-ios/verify/\n", False, "cmux-next-ios/verify/x.png"))
        self.assertTrue(_checkout_has("scripts/ci", True, "scripts/ci/a.py"))
        self.assertFalse(_checkout_has("scripts/ci", True, "scripts/b.sh/x"))
        self.assertTrue(_checkout_has("scripts/ci", True, "README.md"))
        self.assertFalse(_checkout_has(".github/actions/fleet-client\nscripts/ci/f.py\n", False, "scripts/ci/g.py"))
        self.assertTrue(_checkout_has("scripts/ios-live\n", False, "scripts/ios-live/ios-live"))

    def test_started_paths(self):
        self.assertEqual(started_paths("echo scripts/ci/a.py is missing"), [])
        self.assertEqual(started_paths("x && ./scripts/ios-live/ios-live lease"), ["scripts/ios-live/ios-live"])
        self.assertEqual(started_paths('bash "$GITHUB_WORKSPACE/scripts/z.sh"'), [])


if __name__ == "__main__":
    unittest.main()
