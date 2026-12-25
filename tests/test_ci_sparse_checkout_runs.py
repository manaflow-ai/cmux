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

A local composite action (`uses: ./.github/actions/X`) counts too: a file its action.yml reaches outside its own
directory (`$GITHUB_ACTION_PATH/../../../PATH`, `${{ github.action_path }}/../../../PATH`) has to be in the checkout,
unless its step is continue-on-error or tests the file first (`-f "$...`). #37466 had setup-cmux-tui-rust run
scripts/ci/keep-job-zig-first.sh, which the web bundle publish's cas job never checked out: every run on a runner
without ~/.cargo/bin on PATH failed with exit 127 (job 144694430485).
"""

from __future__ import annotations

import fnmatch
import re
import unittest
from pathlib import Path

def _safe_load_yaml(stream):
    import yaml  # noqa: PLC0415

    return yaml.load(stream, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))

ROOT = Path(__file__).resolve().parents[1]


def _matches(core: str, path: str) -> bool:
    if core.startswith("/") or "/" in core:
        return fnmatch.fnmatchcase(path, core.lstrip("/")) and path.count("/") == core.lstrip("/").count("/")
    return fnmatch.fnmatchcase(path.rsplit("/", 1)[-1], core)


def _checkout_has(spec, cone: bool, rel: str) -> bool:
    """Whether a sparse-checkout spec (as actions/checkout takes it) brings `rel` into the tree.

    Cone mode: a listed directory brings its whole subtree, and the files sitting directly in the root and in each
    directory above a listed one come too (`scripts/ci` brings `scripts/select-ci-xcode.sh`, git-sparse-checkout(1)
    "parent patterns"; #85024's rc-rosetta-smoke was refused for a file it had). Non-cone mode: the
    patterns are gitignore-style, the last one that matches the path or a directory above it decides.
    """
    if spec is None:
        return True
    pats = [line.strip() for line in str(spec).splitlines() if line.strip() and not line.strip().startswith("#")]
    if cone:
        dirs = [p.strip("/") for p in pats]
        parent = rel.rsplit("/", 1)[0] if "/" in rel else ""
        return (
            not parent
            or any(rel == d or rel.startswith(d + "/") for d in dirs)
            or any(d == parent or d.startswith(parent + "/") for d in dirs)
        )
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


ACTION_REF = re.compile(
    r"(?:\$GITHUB_ACTION_PATH|\$\{GITHUB_ACTION_PATH\}|\$\{\{\s*github\.action_path\s*\}\})/\.\./\.\./\.\./([\w./-]+)"
)


def action_needs(action: str, root: Path = ROOT, seen: tuple[str, ...] = ()) -> list[str]:
    """Repository files a local composite action (and the local actions it uses) needs outside its directory."""

    path = root / action / "action.yml"
    if action in seen or not path.exists():
        return []
    found = []
    for step in ((_safe_load_yaml(path.read_text()) or {}).get("runs") or {}).get("steps") or []:
        uses = str(step.get("uses", ""))
        if uses.startswith("./"):
            inner = uses[2:].rstrip("/")
            found += [f"{inner}/action.yml"] + action_needs(inner, root, seen + (action,))
        if str(step.get("continue-on-error", "")).lower() == "true":
            continue
        text = "\n".join([str(step.get("run", ""))] + [str(v) for v in (step.get("env") or {}).values()])
        if re.search(r'-f\s+"\$', text):
            continue
        found += [m.rstrip(".") for m in ACTION_REF.findall(text)]
    return found


def gaps(workflow: dict, root: Path = ROOT) -> list[str]:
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
            if spec is not None and uses.startswith("./.github/actions/"):
                for rel in action_needs(uses[2:].rstrip("/"), root):
                    if not _checkout_has(spec, cone, rel):
                        bad.append(f"job {name} step {step.get('name') or uses!r}: {rel} (used by {uses})")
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

        bad = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            bad += [f"{wf.relative_to(ROOT)} {g}" for g in gaps(_safe_load_yaml(wf.read_text()))]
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

    def test_a_local_actions_outside_file_is_caught(self):
        import tempfile

        with tempfile.TemporaryDirectory() as tmp:
            act = Path(tmp) / ".github/actions/rust"
            act.mkdir(parents=True)
            act.joinpath("action.yml").write_text(
                "runs:\n  using: composite\n  steps:\n"
                "    - shell: bash\n      env:\n"
                "        K: ${{ github.action_path }}/../../../scripts/ci/keep.sh\n"
                '      run: bash "$K"\n'
                "    - shell: bash\n      run: |\n"
                '        s="$GITHUB_ACTION_PATH/../../../scripts/ci/opt.sh"\n'
                '        [[ ! -f "$s" ]] || bash "$s"\n'
                "    - shell: bash\n      continue-on-error: true\n"
                '      run: bash "$GITHUB_ACTION_PATH/../../../scripts/ci/soft.sh"\n'
            )
            wf = {"jobs": {"cas": {"steps": [
                {"uses": "actions/checkout@x", "with": {"sparse-checkout": "/.github/actions/rust/\n",
                                                       "sparse-checkout-cone-mode": False}},
                {"uses": "./.github/actions/rust"},
            ]}}}
            self.assertEqual(gaps(wf, Path(tmp)),
                             ["job cas step './.github/actions/rust': scripts/ci/keep.sh (used by ./.github/actions/rust)"])
            wf["jobs"]["cas"]["steps"][0]["with"]["sparse-checkout"] += "/scripts/ci/keep.sh\n"
            self.assertEqual(gaps(wf, Path(tmp)), [])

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
        self.assertTrue(_checkout_has("scripts/ci", True, "scripts/select-ci-xcode.sh"))
        self.assertFalse(_checkout_has("scripts/ci", True, "scripts/other/x.sh"))
        self.assertFalse(_checkout_has("scripts/ci", True, "tools/x.sh"))
        self.assertFalse(_checkout_has(".github/actions/fleet-client\nscripts/ci/f.py\n", False, "scripts/ci/g.py"))
        self.assertTrue(_checkout_has("scripts/ios-live\n", False, "scripts/ios-live/ios-live"))

    def test_started_paths(self):
        self.assertEqual(started_paths("echo scripts/ci/a.py is missing"), [])
        self.assertEqual(started_paths("x && ./scripts/ios-live/ios-live lease"), ["scripts/ios-live/ios-live"])
        self.assertEqual(started_paths('bash "$GITHUB_WORKSPACE/scripts/z.sh"'), [])


if __name__ == "__main__":
    unittest.main()
