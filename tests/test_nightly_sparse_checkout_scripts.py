#!/usr/bin/env python3
"""Every script a nightly.yml step calls is in the tree its job checked out.

Run 48679416459 (2026-12-10) died in decide at "Read the Node pins": bash exit 127 on
scripts/ci/nightly-steps/inline-01-read-the-node-pins.sh. #79754 swapped the fetched ci-infra overlay
(which laid the whole scripts/ci over the job's tree) for one that only copies the in-tree
scripts/ci, and decide's "NEXT decision helper" checkout is a non-cone sparse checkout into the
workspace root that listed only the files decide used before the inline bodies moved into scripts.
"""
import os
import re
import tempfile
from pathlib import Path

import yaml

CALL = re.compile(r"(?<![\w./$-])((?:\./)?scripts/ci/[\w./-]+\.(?:sh|py|cjs|mjs|js|ts))")


def ci_infra_stable_scripts(wanted):
    """The WANTED scripts/ci paths that ci-infra/stable (or the 40-hex CI_INFRA_PIN, as CI resolves it) has: the
    overlay CI lays over scripts/ci. Empty when nothing is wanted or the fetch fails, so a miss stays a miss."""
    if not wanted:
        return set()
    pin = os.environ.get("CI_INFRA_PIN", "")
    ref = pin if re.fullmatch(r"[0-9a-f]{40}", pin) else "ci-infra/stable"
    env = {**os.environ, "GIT_TERMINAL_PROMPT": "0", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    env.pop("BASH_ENV", None)
    with tempfile.TemporaryDirectory(prefix="ci-infra-stable-") as tmp:
        try:
            subprocess.run(["git", "init", "-q", "--bare", tmp], env=env, check=True, capture_output=True)
            subprocess.run(["git", "-C", tmp, "fetch", "-q", "--no-tags", "--depth", "1", "--filter=blob:none",
                            "https://github.com/manaflow-ai/cmux.git", ref], env=env, check=True,
                           capture_output=True, timeout=120)
            names = subprocess.run(["git", "-C", tmp, "ls-tree", "-r", "--name-only", "FETCH_HEAD", "--",
                                    "scripts/ci/"], env=env, check=True, capture_output=True, text=True).stdout
        except (subprocess.SubprocessError, OSError):
            return set()
    return set(wanted) & set(names.splitlines())


def covered(path, patterns, cone):
    """Whether git's own sparse-checkout keeps PATH under PATTERNS (cone or non-cone, `!` negations and
    `/*` included), read from a one-file scratch repository so the scan matches what the runner gets."""
    rel = path.removeprefix("./")
    with tempfile.TemporaryDirectory(prefix="nightly-sparse-") as tmp:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        env.pop("BASH_ENV", None)

        def git(*args, **kw):
            return subprocess.run(["git", *args], cwd=tmp, env=env, capture_output=True, text=True, check=True,
                                  **kw).stdout

        git("init", "-q")
        f = Path(tmp) / rel
        f.parent.mkdir(parents=True, exist_ok=True)
        f.write_text("x\n")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
        git("sparse-checkout", "set", "--cone" if cone else "--no-cone", "--stdin",
            input="\n".join(patterns) + "\n")
        return not any(line.startswith("S ") for line in git("ls-files", "-t").splitlines())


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
            if "codeload.github.com" in run or str(step.get("name", "")).startswith((
                "Run cmux-infra's CI scripts at ci-stable",
                "Lay ci-stable ",
            )):
                # A fetched cmux-infra overlay lays the whole scripts/ci tree over the checkout.
                sparse = None
                continue
            body = run + "\n" + str(w.get("script", ""))
            for call in CALL.findall(body):
                if not covered(call, *sparse):
                    out.append((name, step.get("name") or step.get("id") or str(i), call))
    return out




# A step on the published path that starts scripts/ci/X with no tree under it (run 48690744238,
# build-nightly-app's inline-04 ran before any checkout on the warm path).
import itertools
import sys
sys.path.insert(0, str(Path(__file__).resolve().parent))
from fork_runner_routing import parse_expression

STATUS = {"always": "true", "success": "true", "cancelled": "false", "failure": "false"}
AXES = {
    # A fresh build (an unsigned-resume run restores its tree from artifacts, not modelled).
    "inputs.nightly_next_unsigned_run": [""],
    # Every manaflow-ai nightly job runs on our own runners (hosted labels are fork fallbacks).
    "runner.environment": ["self-hosted"],
    # The path NIGHTLY publishes on: nightly-next on its own ref (classic and RC tracks are not modelled).
    "needs.decide.outputs.track": ["nightly-next"],
    "github.ref": ["refs/heads/nightly-next"],
    "github.event_name": ["push", "schedule", "workflow_dispatch"],
}
SCENARIOS = [ctx for ctx in (dict(zip(AXES, v)) for v in itertools.product(*AXES.values()))
             # nightly-next runs only on its own ref; classic and RC never on it.
             if (ctx["needs.decide.outputs.track"] == "nightly-next") == (ctx["github.ref"] == "refs/heads/nightly-next")]


UNKNOWN = object()


def value(node, ctx):
    kind = node[0]
    if kind == "literal":
        v = node[1]
        if v.startswith("'"):
            return v[1:-1].replace("''", "'")
        return {"true": True, "false": False, "null": None}.get(v, v)
    if kind == "ref":
        return ctx[node[1]] if node[1] in ctx else UNKNOWN
    return truth(node, ctx)


def truth(node, ctx):
    """True, False, or None when the outcome hangs on something this scan does not model."""
    kind = node[0]
    if kind in ("and", "or"):
        seen_unknown = False
        for child in node[1]:
            t = truth(child, ctx)
            if t is None:
                seen_unknown = True
            elif t == (kind == "or"):
                return t
        return None if seen_unknown else kind == "and"
    if kind == "not":
        t = truth(node[1], ctx)
        return None if t is None else not t
    if kind == "cmp":
        a, b = value(node[2], ctx), value(node[3], ctx)
        if a is UNKNOWN or b is UNKNOWN or node[1] not in ("==", "!="):
            return None
        return (str(a).lower() == str(b).lower()) == (node[1] == "==")
    if kind == "literal":
        v = value(node, ctx)
        return None if v is UNKNOWN else bool(v)
    if kind == "ref":
        v = value(node, ctx)
        return None if v is UNKNOWN else bool(v)
    return None


def runs(cond, ctx):
    """None when the condition cannot be read (treated as maybe)."""
    if cond is None or cond == "":
        return True
    if isinstance(cond, bool):
        return cond
    src = str(cond).strip()
    if src.startswith("${{") and src.endswith("}}"):
        src = src[3:-2]
    src = re.sub(r"\b(always|success|cancelled|failure)\(\)", lambda m: STATUS[m.group(1)], src)
    try:
        return truth(parse_expression(src), ctx)
    except Exception:
        return None


def lays_root_scripts(step):
    """A run step that writes scripts/ci into the workspace root (an unpacked tarball, a mirror archive)."""
    name, run = str(step.get("name", "")), str(step.get("run", ""))
    return "scripts/ci" in name and "GITHUB_WORKSPACE" in run and ("tar -x" in run or " archive " in run)


def norm(d):
    d = str(d or "").strip()
    for prefix in ("${{ github.workspace }}", "$GITHUB_WORKSPACE"):
        d = d.removeprefix(prefix)
    return d.strip("/").removeprefix("./") or "."


def is_root_checkout(step, cwd="."):
    if lays_root_scripts(step):
        return cwd == "."
    w = step.get("with") or {}
    if norm(w.get("path")) != cwd:
        return False
    uses = str(step.get("uses", ""))
    if uses.startswith("actions/checkout@") or uses.startswith("./.github/actions/mirror-checkout"):
        return True
    return bool(re.match(r"(?i)^check ?out\b", str(step.get("name", "")))) and "run" in step


def no_tree(workflow_text):
    """(job, step, script, scenario) for a step that starts a scripts/ci file on a path where no root checkout ran."""
    doc = yaml.safe_load(workflow_text)
    out = []
    for name, job in (doc.get("jobs") or {}).items():
        steps = job.get("steps") or []
        default_cwd = ((job.get("defaults") or {}).get("run") or {}).get("working-directory")
        for i, step in enumerate(steps):
            cwd = norm(step.get("working-directory") or default_cwd)
            if is_root_checkout(step):
                continue
            body = str(step.get("run", "")) + "\n" + str((step.get("with") or {}).get("script", ""))
            # A call behind its own existence check (`[ -f X ]`) is guarded.
            calls = [c for c in CALL.findall(body) if f"-f {c}" not in body and f'-f "{c}"' not in body]
            if not calls:
                continue
            for ctx in SCENARIOS:
                if runs(job.get("if"), ctx) is False or runs(step.get("if"), ctx) is False:
                    continue
                if any(is_root_checkout(s, cwd) and runs(s.get("if"), ctx) is not False for s in steps[:i]):
                    continue
                out.append((name, step.get("name") or step.get("id") or str(i), calls[0],
                            {k: v for k, v in ctx.items()}))
                break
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
        # cmux tracks no scripts/ci (RFD 0284 step 3): CI lays ci-stable's before this runs; locally
        # scripts/ci-infra-overlay does. tests/test_ci_scripts_from_overlay.py checks every workflow's lay.
        if not (ROOT / "scripts" / "ci" / "_vendor").is_dir():
            self.skipTest("scripts/ci not laid (scripts/ci-infra-overlay)")
        text = NIGHTLY.read_text()
        missing = sorted({c.removeprefix("./") for c in CALL.findall(text)
                          if not (ROOT / c.removeprefix("./")).exists()})
        # nightly.yml runs with ci-infra/stable's scripts/ci laid over the commit (RFD 0284); a check that runs on
        # the bare commit (changed-tests.yml's first attempt) reads that overlay's tree instead of laying it.
        missing = [m for m in missing if m not in ci_infra_stable_scripts(missing)]
        self.assertEqual(missing, [], "nightly.yml calls scripts/ci files neither this commit nor ci-infra/stable has")

    def test_every_called_ci_script_has_a_tree_on_the_published_path(self):
        self.assertEqual([g[:3] for g in no_tree(NIGHTLY.read_text())], [],
                         "a step starts a scripts/ci file on a nightly-next path where no checkout put one under it; "
                         "call it from the tree the job has (.publish-tooling/...) or make the step self-contained")

    def test_the_no_tree_detector_catches_run_48690744238(self):
        broken = """
jobs:
  build-nightly-app:
    steps:
      - name: Checkout build ref
        if: runner.environment != 'self-hosted'
        uses: actions/checkout@x
      - name: Bring the mirror-checkout action
        if: runner.environment == 'self-hosted' && needs.decide.outputs.track == 'nightly-next'
        run: bash scripts/ci/nightly-steps/inline-04-bring-the-mirror-checkout-acti.sh
      - name: Checkout publication tooling
        uses: actions/checkout@x
        with:
          path: .publish-tooling
      - name: From the tooling tree
        run: bash .publish-tooling/scripts/ci/nightly-steps/x.sh
"""
        self.assertEqual([g[:3] for g in no_tree(broken)], [(
            "build-nightly-app", "Bring the mirror-checkout action",
            "scripts/ci/nightly-steps/inline-04-bring-the-mirror-checkout-acti.sh")])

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

    def test_non_cone_patterns_read_as_git_reads_them(self):
        # shadow-release-publisher: the whole tree but one directory.
        whole = ["/*", "!/cmux-next-ios/verify/"]
        self.assertTrue(covered("scripts/ci/shadow_release_publisher.py", whole, False))
        self.assertFalse(covered("cmux-next-ios/verify/x.sh", whole, False))
        self.assertFalse(covered("scripts/ci/b.py", ["/scripts/ci/a.py"], False))
        self.assertTrue(covered("scripts/ci/b.py", ["/scripts/ci/"], False))
        self.assertFalse(covered("scripts/ci/b.py", ["/scripts/ci/", "!/scripts/ci/b.py"], False))


if __name__ == "__main__":
    unittest.main()
