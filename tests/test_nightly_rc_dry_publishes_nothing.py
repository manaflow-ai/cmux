#!/usr/bin/env python3
"""An RC dry run (rc-dry/<name>) builds the RC app, Intel included, and signs, publishes, tags, uploads to a feed or
promotes nothing.

Leo, 2026-12-10: "make sure it's only for the release candiddate and its workflow an making it good without actually
releasing". decide.cjs reads rc-dry/<name> as the RC track with should_publish false, rc_dry_run true and no
environment. This test runs that decide.cjs in node (GitHub stubbed), then evaluates every nightly.yml job's `if:`
for a dispatch on rc-dry/intel-check with three-valued logic (an unknown value, such as a repository variable or a
job's output, may be either): a job that holds a publishing environment or whose name says it publishes, promotes,
tags, signs or writes deltas or release notes must be off for certain, and so must any step of a job that can run
whose name says it publishes, promotes, tags or writes a feed or appcast. Job outputs of an off job read empty, and a
job whose `if:` has no status function is off when a job it needs is off.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
DECIDE = ROOT / "scripts/ci/nightly-steps/decide.cjs"
REF = "refs/heads/rc-dry/intel-check"
PUBLISH_ENVS = re.compile(r"decide\.outputs\.environment|'release'|release-next|content-signing|nightly-next-promote|pr-media")
PUBLISH_JOB = re.compile(r"publish|promote|tag|sign|deltas|release|notes", re.I)
# A guard that stops a run which can no longer publish is not itself a publish.
NOT_A_PUBLISH_STEP = re.compile(r"^(stop|skip|check|refuse|verify)\b|no longer publish", re.I)
PUBLISH_STEP = re.compile(r"\b(publish|promote|tag|appcast|feed)\b|release asset|github release|upload .*\br2\b", re.I)
# The repository variables the runner choice reads, as set today; every other variable may be anything.
VARS = {"CI_NIGHTLY_ONLY_RUNNER": "glaeda-nightly-only-m4pro"}
# Labels only the nightly-only and signing runners serve: their admission hook takes protected refs alone, so an
# rc-dry/** job routed there is refused at runner-preflight (run 48602701934, 2026-12-10).
NIGHTLY_ONLY = re.compile(r"glaeda-nightly-only|mac-nightly|trusted-next-signing|CI_NIGHTLY_ONLY_RUNNER")
# An rc/<name> branch is admin-only, and the nightly-only admission takes an rc/* push or dispatch of that ref's own
# nightly.yml (cmux-ci scripts/glaeda-nightly-only-admit, rc_nightly_push), so #84044 keeps rc/* control jobs there.
# A signing runner still refuses it and a dry run has nothing to sign, so no job of an rc/<name> dry lane may route to one.
SIGNING_ONLY = re.compile(r"trusted-next-signing")
SIGNING_STEP = re.compile(r"notari[sz]|staple|developer id|signing (identity|certificate)|import .*certificate", re.I)
HARNESS = r"""
const path = require('path');
const [,, file, ref, eventName] = process.argv;
const outputs = {};
const core = { setOutput: (k, v) => { outputs[k] = String(v); }, notice() {}, warning() {}, info() {}, debug() {}, error() {},
  setFailed: (m) => { outputs.__failed = m; },
  summary: new Proxy({}, { get: (t, p) => (p === 'write' ? async () => {} : p === 'then' ? undefined : function () { return core.summary; }) }) };
const fail = async () => { const e = new Error('stub'); e.status = 404; throw e; };
const any = new Proxy(function () {}, { get: (t, p) => (p === 'then' ? undefined : any), apply: () => fail() });
const github = { rest: any, request: fail, paginate: async () => [], graphql: fail };
const context = { ref, eventName, sha: 'a'.repeat(40), repo: { owner: 'o', repo: 'r' }, payload: {}, runId: 1, runAttempt: 1 };
const exec = { getExecOutput: async () => ({ exitCode: 1, stdout: '', stderr: '' }), exec: async () => 1 };
require(path.resolve(file))({ require, __original_require__: require, github, octokit: github, getOctokit: () => github,
  context, core, exec, glob: {}, io: {} }).then(() => console.log(JSON.stringify(outputs)),
  (e) => console.log(JSON.stringify({ ...outputs, __threw: String(e) })));
"""


class Unknown:
    def __repr__(self) -> str:
        return "?"


U = Unknown()
TOKEN = re.compile(r"\s*(?:(?P<str>'(?:[^']|'')*')|(?P<num>-?\d+(?:\.\d+)?)|(?P<op>==|!=|<=|>=|&&|\|\||[!()<>,\[\]])|(?P<id>[A-Za-z_][A-Za-z0-9_\-]*(?:\.[A-Za-z_*][A-Za-z0-9_\-]*)*))")


def tokenize(text: str) -> list[tuple[str, str]]:
    out, pos = [], 0
    text = text.strip()
    while pos < len(text):
        m = TOKEN.match(text, pos)
        if not m or m.end() == pos:
            raise ValueError(f"cannot tokenize at {text[pos:pos + 30]!r}")
        kind = m.lastgroup
        out.append((kind, m.group(kind)))
        pos = m.end()
        while pos < len(text) and text[pos].isspace():
            pos += 1
    return out


def truthy(v):
    if v is U:
        return U
    return v not in (None, False, "", 0)


def k_not(v):
    t = truthy(v)
    return U if t is U else not t


def k_and(a, b):
    ta, tb = truthy(a), truthy(b)
    if ta is False:
        return a
    if ta is U:
        return False if tb is False else U
    return b


def k_or(a, b):
    ta, tb = truthy(a), truthy(b)
    if ta is True:
        return a
    if ta is U:
        return U
    return b


def eq(a, b):
    if a is U or b is U:
        return U
    if isinstance(a, str) and isinstance(b, str):
        return a.lower() == b.lower()
    if isinstance(a, bool) or isinstance(b, bool):
        return truthy(a) == truthy(b) if not (isinstance(a, str) or isinstance(b, str)) else str(a).lower() == str(b).lower()
    return a == b


class Evaluator:
    def __init__(self, lookup):
        self.lookup = lookup

    def evaluate(self, text: str):
        self.toks, self.i = tokenize(text), 0
        v = self.or_()
        if self.i != len(self.toks):
            raise ValueError(f"trailing tokens in {text!r}")
        return v

    def peek(self):
        return self.toks[self.i] if self.i < len(self.toks) else (None, None)

    def take(self, value=None):
        tok = self.peek()
        if value is not None and tok[1] != value:
            raise ValueError(f"expected {value}, got {tok}")
        self.i += 1
        return tok

    def or_(self):
        v = self.and_()
        while self.peek()[1] == "||":
            self.take()
            v = k_or(v, self.and_())
        return v

    def and_(self):
        v = self.cmp()
        while self.peek()[1] == "&&":
            self.take()
            v = k_and(v, self.cmp())
        return v

    def cmp(self):
        v = self.unary()
        while self.peek()[1] in ("==", "!=", "<", ">", "<=", ">="):
            op = self.take()[1]
            w = self.unary()
            if op == "==":
                v = eq(v, w)
            elif op == "!=":
                r = eq(v, w)
                v = U if r is U else not r
            else:
                v = U
        return v

    def unary(self):
        if self.peek()[1] == "!":
            self.take()
            return k_not(self.unary())
        return self.primary()

    def primary(self):
        kind, val = self.take()
        if val == "(":
            v = self.or_()
            self.take(")")
            return self.index(v)
        if kind == "str":
            return val[1:-1].replace("''", "'")
        if kind == "num":
            return float(val)
        if kind == "id":
            if val in ("true", "false"):
                return val == "true"
            if val == "null":
                return None
            if self.peek()[1] == "(":
                self.take()
                args = []
                while self.peek()[1] != ")":
                    args.append(self.or_())
                    if self.peek()[1] == ",":
                        self.take()
                self.take(")")
                return self.index(self.call(val, args))
            return self.index(self.lookup(val))
        raise ValueError(f"unexpected {val!r}")

    def index(self, v):
        while self.peek()[1] == "[" or (self.peek()[0] == "id" and False):
            self.take("[")
            self.or_()
            self.take("]")
            v = U
        return v

    def call(self, name, args):
        name = name.lower()
        if name in ("always", "success", "failure"):
            return {"always": True, "success": U, "failure": U}[name]
        if name == "cancelled":
            return False
        if any(a is U for a in args):
            return U
        if name == "startswith":
            return str(args[0]).lower().startswith(str(args[1]).lower())
        if name == "endswith":
            return str(args[0]).lower().endswith(str(args[1]).lower())
        if name == "contains":
            hay = args[0]
            if isinstance(hay, list):
                return any(eq(x, args[1]) is True for x in hay)
            return str(args[1]).lower() in str(hay).lower()
        if name == "fromjson":
            try:
                return json.loads(args[0])
            except (TypeError, ValueError):
                return U
        if name == "format":
            s = str(args[0])
            for n, a in enumerate(args[1:]):
                s = s.replace("{%d}" % n, str(a))
            return s
        return U


def strip_expr(value) -> str:
    text = str(value).strip()
    m = gh_expressions.STRIPPED.fullmatch(text)
    return m.group(1) if m else text


STATUS_FN = re.compile(r"\b(always|cancelled|failure|success)\s*\(")


def decide_step_env() -> dict:
    doc = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))
    for step in doc["jobs"]["decide"].get("steps") or []:
        if step.get("id") == "decide":
            return step.get("env") or {}
    return {}


def decide_outputs(ref: str = REF, rc_dry: str = "", **env_overrides) -> dict:
    env = {k: v for k, v in os.environ.items() if k != "RC_DRY"}
    env.update(env_overrides)
    if rc_dry:
        env["RC_DRY"] = rc_dry
    with tempfile.TemporaryDirectory() as tmp:
        harness = Path(tmp) / "harness.js"
        harness.write_text(HARNESS, encoding="utf-8")
        out = subprocess.run(["node", str(harness), str(DECIDE), ref, "workflow_dispatch"], capture_output=True,
                             text=True, check=True, timeout=120, stdin=subprocess.DEVNULL, env=env)
    result = json.loads(out.stdout.strip().splitlines()[-1])
    assert "__threw" not in result and "__failed" not in result, result
    return result


def prepare_pin(jobs, ref, inputs):
    step = next(s for s in jobs["decide"]["steps"] if s.get("id") == "prepare")
    if not Evaluator(lambda key: inputs[key.removeprefix("inputs.")]).evaluate(step["if"]):
        return ""
    assert strip_expr(step["env"]["DISPATCH"]).strip() == "toJSON(inputs)"
    with tempfile.TemporaryDirectory() as tmp:
        output = Path(tmp) / "output"
        subprocess.run(["bash", "-e", "-c", step["run"]], check=True, capture_output=True, timeout=5,
                       env={**os.environ, "GITHUB_EVENT_NAME": "workflow_dispatch", "GITHUB_REF": ref,
                            "GITHUB_SHA": "a" * 40, "GITHUB_OUTPUT": str(output), "DISPATCH": json.dumps(inputs)})
        return output.read_text().strip().removeprefix("pin=")


def analyse(ref: str = REF, rc_dry: str = "", variants: str = "auto"):
    doc = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))
    jobs = doc["jobs"]
    trigger = doc.get("on", doc.get(True))
    inputs = {k: v.get("default", "" if v.get("type") != "boolean" else False)
              for k, v in ((trigger.get("workflow_dispatch") or {}).get("inputs") or {}).items()}
    if rc_dry:
        assert "rc_dry" in inputs, "nightly.yml has no rc_dry dispatch input"
        inputs["rc_dry"] = rc_dry
    inputs["variants"] = variants
    job = jobs["decide"]
    pin = prepare_pin(jobs, ref, inputs)
    context = {"steps.prepare.outputs.pin": pin, "github.event_name": "workflow_dispatch",
               "github.event.inputs.force": "false", **{f"inputs.{k}": v for k, v in inputs.items()}}
    env = next(s["env"] for s in job["steps"] if s.get("id") == "decide")
    evaluate = Evaluator(context.__getitem__).evaluate
    decide = decide_outputs(ref, **{k: evaluate(strip_expr(env[k])) for k in ("RC_DRY", "FORCE_BUILD", "RC_VARIANTS", "RC_PREPARE_SHA")})
    context.update({f"steps.decide.outputs.{k}": v for k, v in decide.items()})
    context.update({"steps.app-input-digest.outputs.skip_unchanged": "false", "steps.saved-data.outcome": "skipped"})
    for key in ("should_publish", "no_publish", "should_build", "optional_variants", "rc_prepare"):
        decide[key] = evaluate(strip_expr(job["outputs"][key]))
    off: dict[str, bool] = {}

    def make_lookup(job_name):
        def lookup(path: str):
            parts = path.split(".")
            if parts[0] == "github":
                return {"ref": ref, "ref_name": ref[len("refs/heads/"):], "event_name": "workflow_dispatch",
                        "repository": "manaflow-ai/cmux", "repository_owner": "manaflow-ai", "run_attempt": "1",
                        "event.schedule": ""}.get(".".join(parts[1:]), U)
            if parts[0] == "inputs" and len(parts) == 2:
                return inputs.get(parts[1], "")
            if parts[0] == "vars" and len(parts) == 2:
                return VARS.get(parts[1], U)
            if parts[0] == "needs" and len(parts) >= 3:
                need = parts[1]
                if need == "decide":
                    if parts[2] == "result":
                        return "success"
                    if parts[2] == "outputs" and len(parts) == 4:
                        return decide.get(parts[3], "")
                if off.get(need) is True:
                    return "skipped" if parts[2] == "result" else ""
                return U
            return U
        return lookup

    for _ in range(len(jobs) + 1):
        changed = False
        for name, job in jobs.items():
            if off.get(name) is True:
                continue
            cond = job.get("if")
            needs = job.get("needs") or []
            needs = [needs] if isinstance(needs, str) else needs
            value = True if cond is None else Evaluator(make_lookup(name)).evaluate(strip_expr(cond))
            is_off = truthy(value) is False
            if not is_off and (cond is None or not STATUS_FN.search(str(cond))):
                is_off = any(off.get(n) is True for n in needs)
            if is_off:
                off[name] = True
                changed = True
        if not changed:
            break
    return jobs, off, decide, make_lookup


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcDryRunPublishesNothing(unittest.TestCase):
    REF = REF
    RC_DRY = ""
    # The labels whose admission refuses this ref: every nightly-only label for rc-dry/** and an rc_dry input.
    REFUSING_LABELS = NIGHTLY_ONLY

    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs, cls.off, cls.decide, lookup_for = analyse(cls.REF, cls.RC_DRY)
        cls.lookup_for = staticmethod(lookup_for)

    def test_decide_reads_rc_dry_as_the_rc_build_that_publishes_nothing(self) -> None:
        self.assertEqual(self.decide["track"], "rc")
        self.assertEqual(self.decide["rc_dry_run"], "true")
        self.assertEqual(self.decide["should_publish"], "false")
        self.assertEqual(self.decide["environment"], "")
        self.assertIn("x86_64", json.loads(self.decide["variants"]))

    def test_no_publishing_job_runs(self) -> None:
        running = []
        for name, job in self.jobs.items():
            env = json.dumps(job.get("environment"))
            if (PUBLISH_ENVS.search(env) or PUBLISH_JOB.search(name)) and not self.off.get(name):
                running.append(name)
        self.assertEqual(running, [], "these jobs can sign, publish, tag or promote on rc-dry/**; gate them on "
                                      "needs.decide.outputs.rc_dry_run != 'true' (or should_publish)")

    def test_no_publishing_step_runs_in_a_running_job(self) -> None:
        running = []
        for name, job in self.jobs.items():
            if self.off.get(name):
                continue
            for step in job.get("steps") or []:
                step_name = str(step.get("name", ""))
                if not PUBLISH_STEP.search(step_name) or NOT_A_PUBLISH_STEP.search(step_name):
                    continue
                cond = step.get("if")
                lookup_job = name

                def lookup(path, _job=lookup_job):
                    parts = path.split(".")
                    if parts[0] == "needs" and len(parts) >= 3 and parts[1] == "decide":
                        return "success" if parts[2] == "result" else self.decide.get(parts[3], "") if len(parts) == 4 else U
                    if parts[0] == "github":
                        return {"ref": self.REF, "event_name": "workflow_dispatch"}.get(".".join(parts[1:]), U)
                    if parts[0] == "needs" and len(parts) >= 3 and self.off.get(parts[1]):
                        return "skipped" if parts[2] == "result" else ""
                    return U
                value = True if cond is None else Evaluator(lookup).evaluate(strip_expr(cond))
                if truthy(value) is not False:
                    running.append(f"{name}: {step.get('name')}")
        self.assertEqual(running, [], "these publish steps can run on rc-dry/**")

    def test_rc_dry_never_routes_to_the_nightly_only_pool(self) -> None:
        bad = []
        for name, job in self.jobs.items():
            if self.off.get(name):
                continue
            runs_on = job.get("runs-on")
            if isinstance(runs_on, dict):
                runs_on = runs_on.get("group") or runs_on.get("labels")
            text = json.dumps(runs_on)
            if not NIGHTLY_ONLY.search(text):
                continue  # names no nightly-only label and reads no variable that does
            value = Evaluator(self.lookup_for(name)).evaluate(strip_expr(runs_on)) if isinstance(runs_on, str) else U
            if not isinstance(value, str) or self.REFUSING_LABELS.search(value):
                bad.append(f"{name}: {value!r}")
        self.assertEqual(bad, [], f"on {self.REF} these jobs can land on a runner whose admission refuses the ref "
                                  "(or on an unknown one); lead their runs-on with the RC_DRY_POOL clause")

    def test_no_signing_step_runs(self) -> None:
        running = []
        for name, job in self.jobs.items():
            if self.off.get(name):
                continue
            for step in job.get("steps") or []:
                step_name = str(step.get("name", ""))
                if not SIGNING_STEP.search(step_name):
                    continue
                cond = step.get("if")
                value = True if cond is None else Evaluator(self.lookup_for(name)).evaluate(strip_expr(cond))
                if truthy(value) is not False:
                    running.append(f"{name}: {step_name}")
        self.assertEqual(running, [], "these signing or notarizing steps can run on rc-dry/**")

    def test_the_rc_build_itself_still_runs(self) -> None:
        for name in ("decide", "build-nightly-app", "prepare-nightly-variant"):
            self.assertFalse(self.off.get(name), f"{name} is off on rc-dry/**: the dry run would build nothing")


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcDryInputOnFeatCmuxNextPublishesNothing(RcDryRunPublishesNothing):
    """rc-intel-dry-run.yml dispatches nightly.yml on feat-cmux-next with rc_dry=intel: moving an rc-dry/ ref to the
    tip needs the workflows scope (the tip changes .github/workflows), which the App token must not get."""
    REF = "refs/heads/feat-cmux-next"
    RC_DRY = "intel"

    def test_decide_step_passes_the_input(self) -> None:
        context = {"inputs.rc_dry": "intel", "steps.prepare.outputs.pin": ""}
        self.assertEqual(Evaluator(context.get).evaluate(strip_expr(decide_step_env()["RC_DRY"])), "intel")

    def test_cmux_tui_artifacts_reads_the_input_wherever_it_reads_rc_dry_refs(self) -> None:
        # The dry run must build x86_64 too: every rc-dry/ ref test there also takes rc_dry=intel. The publishing jobs
        # pair the ref with no_publish instead: rc_dry=intel alone is a release prepare, which publishes.
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        doc = _safe_load_yaml(path.read_text(encoding="utf-8"))
        self.assertIn("rc_dry", (doc.get("on", doc.get(True))["workflow_dispatch"].get("inputs") or {}))
        bare = [n for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
                if ("'refs/heads/rc-dry/'" in line and not re.search(r"inputs\.rc_dry (?:==|!=) 'intel'|!inputs\.no_publish\b", line))
                or ("refs/heads/rc-dry/*" in line and "RC_DRY" not in line)]
        self.assertEqual(bare, [], "these cmux-tui-artifacts.yml lines read rc-dry/ refs but not the rc_dry input")


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcDryInputOnPinnedBranchPublishesNothing(RcDryRunPublishesNothing):
    REF = "refs/heads/lane/intel-rc-dry-proof"
    RC_DRY = "intel"


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcTestLanePublishesNothing(RcDryRunPublishesNothing):
    """An rc/<name> that is not a version (rc/tui-reuse-x86-64-only, a test lane merged up from feat-cmux-next) publishes
    nothing: only rc/vX.Y.Z publishes the RC channel (run 48807410905, 2026-12-11, could have replaced 2.0.1's feed)."""
    REF = "refs/heads/rc/tui-reuse-x86-64-only"
    REFUSING_LABELS = SIGNING_ONLY


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcVersionLookingTestLanePublishesNothing(RcDryRunPublishesNothing):
    """A non-semver rc/v* lane is still a dry test lane, not a publishing RC branch."""
    REF = "refs/heads/rc/vtest"
    REFUSING_LABELS = SIGNING_ONLY


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcVersionBranchStillPublishes(unittest.TestCase):
    def test_intel_dry_input_takes_precedence_over_a_publishing_ref(self) -> None:
        for branch in ("main", "nightly-next", "rc/v2.0.1"):
            with self.subTest(branch=branch):
                out = decide_outputs(f"refs/heads/{branch}", "intel")
                self.assertEqual(out["track"], "rc")
                self.assertEqual(out["rc_dry_run"], "true")
                self.assertEqual(out["should_publish"], "false")
                self.assertEqual(out["environment"], "")
                self.assertIn("x86_64", json.loads(out["variants"]))

    def test_rc_version_branches_publish_the_rc_channel(self) -> None:
        for ref in ("refs/heads/rc/v2.0.1", "refs/heads/rc/v2.1.0-beta.1"):
            with self.subTest(ref=ref):
                out = decide_outputs(ref)
                self.assertEqual(out["track"], "rc")
                self.assertEqual(out["rc_dry_run"], "false")
                self.assertEqual(out["environment"], "release")


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcPreparation(unittest.TestCase):
    REF = "refs/heads/rc/v2.0.1"
    PIN = "a" * 40
    TREE_PUBLICATION_STEPS = ("Prefetch the cmux-tui client while the tree publishes", "Mint dispatch token")

    def test_pinned_rc_signs_and_verifies_without_publication(self):
        jobs, off, decision, lookup = analyse(self.REF, "prepare:" + self.PIN, "all")
        self.assertEqual(decision["rc_prepare"], self.PIN)
        self.assertEqual(strip_expr(decide_step_env()["RC_PREPARE_SHA"]).strip(), "steps.prepare.outputs.pin")
        self.assertEqual(decision["should_build"], "true")
        self.assertEqual(decision["should_publish"], "false")
        self.assertEqual(decision["no_publish"], "true")
        self.assertEqual(decision["environment"], "release")
        self.assertEqual(decision["optional_variants"], "")
        self.assertCountEqual(json.loads(decision["variants"]), ["arm64", "x86_64", "universal"])
        signer = "build-sign-notarize-nightly"
        verifier = "verify-final-dmg-nightly"
        for name in ("build-nightly-app", "prepare-nightly-variant-primary", signer, "verify-signed-nightly", verifier):
            self.assertFalse(off.get(name), name)
        # Keep this a closed set. Even a new writer with an innocuous name must be unreachable.
        allowed = {
            "runner-preflight", "nightly-handoff-gate", "decide", "pick-nightly-build-runner",
            "resolve-nightly-ghostty-cli-helper", "build-nightly-ghostty-cli-helper", "build-nightly-inputs",
            "build-nightly-app", "build-nightly-remote-daemon",
            "resolve-nightly-cmux-tui-client", "prepare-nightly-variant-primary", "prepare-nightly-variant",
            "pack-nightly-dmg-kit", signer, "verify-signed-nightly", verifier, "await-nightly-tree-marker",
            "nightly-shipping-summary",
        }
        self.assertEqual(set(jobs) - set(off) - allowed, set())
        for name, job in jobs.items():
            if off.get(name):
                continue
            for step in job.get("steps", []):
                title = step.get("name", "")
                if "Sentry" in title or (PUBLISH_STEP.search(title) and not NOT_A_PUBLISH_STEP.search(title)):
                    self.assertIs(truthy(Evaluator(lookup(name)).evaluate(strip_expr(step.get("if", "true")))),
                                  False, (name, title))
        for name, step_id in ((signer, "notarize-nightly"), (signer, "upload-nightly-variant-artifacts"),
                              (verifier, "upload-tested-dmg-digests")):
            step = next(s for s in jobs[name]["steps"] if s.get("id") == step_id)
            self.assertIsNot(truthy(Evaluator(lookup(name)).evaluate(strip_expr(step["if"]))), False, step_id)
            if "with" in step:
                self.assertIn("github.sha", step["with"]["name"])
                self.assertIn("github.run_attempt", step["with"]["name"])

    def test_preparation_cannot_request_a_tree_publication(self):
        jobs, _, _, lookup = analyse(self.REF, "prepare:" + self.PIN, "all")
        name = "build-nightly-app"
        evaluate = Evaluator(lookup(name)).evaluate
        steps = jobs[name]["steps"]
        for title in self.TREE_PUBLICATION_STEPS:
            step = next(s for s in steps if s.get("name") == title)
            self.assertIs(truthy(evaluate(strip_expr(step["if"]))), False, title)
        bundle = next(s for s in steps if s.get("id") == "install_client")
        self.assertIsNot(truthy(evaluate(strip_expr(bundle["if"]))), False)

    def test_a_run_without_preparation_can_still_request_a_tree_publication(self):
        # The guard is keyed on rc_prepare alone: a nightly that prepares nothing keeps both steps.
        jobs, _, _, lookup = analyse(self.REF, "", "all")
        name = "build-nightly-app"
        evaluate = Evaluator(lookup(name)).evaluate
        steps = jobs[name]["steps"]
        for title in self.TREE_PUBLICATION_STEPS:
            step = next(s for s in steps if s.get("name") == title)
            self.assertIsNot(truthy(evaluate(strip_expr(step["if"]))), False, title)

    def test_bundle_keeps_exact_reads_and_local_builds_but_fails_on_missing_inputs(self):
        for pin in (self.PIN, ""):
            jobs, _, _, _ = analyse(self.REF, "prepare:" + pin if pin else "", "all")
            name = "build-nightly-app"
            steps = jobs[name]["steps"]
            bundle = next(s for s in steps if s.get("id") == "install_client")
            context = {"env.NIGHTLY_TREE_MATCH": "on", "needs.decide.outputs.rc_prepare": pin}
            evaluate = Evaluator(context.__getitem__).evaluate
            env = bundle["env"]
            self.assertEqual(evaluate(strip_expr(env["CMUX_TUI_TREE_CLIENT_FALLBACK"])), "off")
            context["env.NIGHTLY_TREE_MATCH"] = "off"
            self.assertIn("app-bundle-cmux-tui-client.sh", bundle["run"])
            self.assertFalse(bundle.get("continue-on-error", False))
            for key, default in (("SELF_REQUEST_WAIT_SECONDS", ""), ("BUNDLE_WAIT_BUDGET_SECONDS", ""),
                                 ("LIVE_PRODUCER_BUDGET_SECONDS", ""), ("BUNDLE_FALLBACK_SEARCH_SECONDS", "120"),
                                 ("CLIENT_FALLBACK", "on")):
                expected = ("off" if key == "CLIENT_FALLBACK" else "0") if pin else default
                self.assertEqual(evaluate(strip_expr(env["CMUX_TUI_TREE_" + key])), expected, key)
        report = next(s for s in steps if s.get("name") == "Report missing RC preparation tree")
        self.assertIn("steps.install_client.outcome == 'failure'", report["if"])
        error = subprocess.run(["bash", "-e", "-c", report["run"]], env={"RC_PIN": self.PIN, "TREE_KEY": "b" * 40},
                               text=True, capture_output=True, timeout=5)
        self.assertNotEqual(error.returncode, 0)
        self.assertIn("b" * 40, error.stderr)
        self.assertIn(self.PIN, error.stderr)

    def test_verifier_retry_downloads_each_signers_original_attempt(self):
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        signer = jobs["build-sign-notarize-nightly"]
        verify = jobs["verify-final-dmg-nightly"]["steps"]
        upload = next(s["with"]["name"] for s in signer["steps"] if s.get("id") == "upload-nightly-variant-artifacts")
        ranged = next(s["env"]["ARTIFACT"] for s in verify if s.get("id") == "fetch-final-dmg")
        download = next(s["with"]["name"] for s in verify if s.get("name") == "Download final DMG")
        alias = next(s for s in signer["steps"] if s.get("id") == "rc-dmg-alias")
        for variant, attempt in (("arm64", "1"), ("x86_64", "2"), ("universal", "1")):
            with self.subTest(variant=variant), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                controls = root / ".nightly-signing-control/scripts"
                controls.mkdir(parents=True)
                (controls / "nightly").symlink_to(ROOT / "scripts/nightly")
                for suffix in ("", "-123"):
                    (root / f"cmux-rc-macos-{variant}{suffix}.dmg").write_bytes(b"fixture")
                output = root / "output"
                subprocess.run(["bash", "-e", "-c", alias["run"]], cwd=tmp, check=True, timeout=5,
                               env={**os.environ, "GITHUB_OUTPUT": str(output), "GITHUB_RUN_ATTEMPT": attempt,
                                    "CHANNEL_DMG_PREFIX": "cmux-rc-macos", "NIGHTLY_VARIANT": variant, "NIGHTLY_BUILD": "123"})
                context = {f"steps.rc-dmg-alias.outputs.{k}": v for k, v in
                           (line.split("=", 1) for line in output.read_text().splitlines())}
                producer = Evaluator(context.__getitem__).evaluate(strip_expr(signer["outputs"][variant]))
                context.update({"github.sha": self.PIN, "matrix.variant": variant, "github.run_attempt": attempt,
                                "needs.decide.outputs.rc_prepare": self.PIN,
                                f"needs.build-sign-notarize-nightly.outputs.{variant}": producer})

                def render(template):
                    def replace(match):
                        expression = match[1].replace("[matrix.variant]", "." + variant)
                        return Evaluator(context.__getitem__).evaluate(expression)
                    return gh_expressions.EXPRESSION.sub(replace, template)

                original = render(upload)
                self.assertEqual(original, f"cmux-nightly-variant-{variant}-{self.PIN}-{attempt}")
                context["github.run_attempt"] = "3"
                self.assertEqual(render(ranged), original)
                self.assertEqual(render(download), original)
                context["needs.decide.outputs.rc_prepare"] = ""
                self.assertEqual(render(download), f"cmux-nightly-variant-{variant}")

    def test_resolver_must_build_the_pinned_commit(self):
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        step = next(s for s in jobs["resolve-nightly-cmux-tui-client"]["steps"] if s.get("id") == "build")
        pin = Evaluator({"needs.decide.outputs.rc_prepare": self.PIN}.get).evaluate(strip_expr(step["env"]["RC_PIN"]))
        with tempfile.TemporaryDirectory() as tmp:
            for source, choice in (("", "arm64"), (self.PIN, "arm64"), ("b" * 40, "arm64"), ("", "all")):
                output = Path(tmp) / ("output-" + source + choice)
                result = subprocess.run(["bash", "-e", "-c", step["run"]], cwd=ROOT, timeout=5, capture_output=True,
                                        env={**os.environ, "GITHUB_OUTPUT": str(output), "GITHUB_STEP_SUMMARY": os.devnull,
                                             "TIP_SHA": self.PIN, "SOURCE_COMMIT": source, "RC_PIN": pin,
                                             "RC_SELECTION": choice, "RC_MATRIX": '["arm64"]',
                                             "SHOULD_PUBLISH": "false", "FORCE_BUILD": "true"})
                if (source and source != self.PIN) or choice == "all":
                    self.assertNotEqual(result.returncode, 0)
                    self.assertFalse(output.exists())
                else:
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn("build_sha=" + self.PIN, output.read_text().splitlines())

    def test_invalid_pin_ref_and_mixed_modes_fail(self):
        jobs = _safe_load_yaml(WORKFLOW.read_text())["jobs"]
        for ref, options in ((self.REF, {"rc_dry": "prepare:" + "b" * 40}), (self.REF, {"rc_dry": "prepare:"}),
                             (REF, {}), ("refs/heads/main", {}), (self.REF, {"build_only": True}),
                             (self.REF, {"fast": True}), (self.REF, {"probe_mode": "github-token"}),
                             (self.REF, {"variants": "auto"}), (self.REF, {"variants": "split"})):
            with self.subTest(ref=ref, options=options), self.assertRaises(subprocess.CalledProcessError):
                prepare_pin(jobs, ref, {"rc_dry": "prepare:" + self.PIN, "variants": "all", **options})

    def test_normal_rc_can_still_publish_all_variants(self):
        _, off, decision, _ = analyse(self.REF, variants="all")
        self.assertEqual(decision["should_publish"], "true")
        self.assertEqual(decision["no_publish"], "false")
        self.assertCountEqual(json.loads(decision["variants"]), ["arm64", "x86_64", "universal"])
        for name in ("build-sign-notarize-nightly", "verify-final-dmg-nightly", "publish-nightly"):
            self.assertFalse(off.get(name), name)


class RcRunnerDependencies(unittest.TestCase):
    def test_dry_run_vetoes_publication_even_when_the_decision_helper_allows_it(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        condition = strip_expr(jobs["decide"]["outputs"]["should_publish"])
        for dry, dry_output, unchanged, expected in (
            ("intel", "false", "false", "false"),
            ("", "true", "false", "false"),
            ("", "false", "true", "false"),
            ("", "false", "false", "true"),
        ):
            with self.subTest(dry=dry, dry_output=dry_output, unchanged=unchanged):
                context = {"inputs.rc_dry": dry, "steps.decide.outputs.rc_dry_run": dry_output,
                           "steps.app-input-digest.outputs.skip_unchanged": unchanged,
                           "steps.decide.outputs.should_publish": "true"}
                self.assertEqual(Evaluator(context.__getitem__).evaluate(condition), expected)

    def test_dry_dispatch_cannot_enter_an_alternate_publication_mode(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name, branch, option, value in (
            ("promote-nightly-next", "main", "promote_nightly_next_sha", "a" * 40),
            ("probe-nightly-tag-permission", "feat-cmux-next", "probe_mode", "github-token"),
            ("published-build", "nightly-next", "nightly_next_post_publish", "123"),
            ("restore-historical-notes", "nightly-next", "nightly_next_restore_notes", "123"),
        ):
            context = {"github.ref": f"refs/heads/{branch}", "github.event_name": "workflow_dispatch",
                       "github.repository": "manaflow-ai/cmux", "inputs.verify_xcode_27_2": False,
                       "inputs.nightly_next_restore_notes": "", f"inputs.{option}": value,
                       "needs.decide.outputs.should_publish": "false"}
            for dry in ("", "intel", "prepare:" + "a" * 40):
                with self.subTest(job=name, dry=dry):
                    context["inputs.rc_dry"] = dry
                    for job in (name, "runner-preflight", "decide"):
                        actual = Evaluator(lambda key: context.get(key, "")).evaluate(strip_expr(jobs[job]["if"]))
                        self.assertIs(actual, not dry if job == name else bool(dry), job)

    def test_dry_refs_cannot_probe_tag_writes(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        condition = strip_expr(jobs["probe-nightly-tag-permission"]["if"])
        for branch in ("rc-dry/intel", "rc/dry/test", "rc/tui-reuse-x86-64-only"):
            context = {"github.ref": f"refs/heads/{branch}", "github.event_name": "workflow_dispatch",
                       "inputs.probe_mode": "github-token"}
            self.assertIs(Evaluator(lambda key: context.get(key, "")).evaluate(condition), False, branch)

    def test_every_runner_reading_the_decision_depends_on_decide(self) -> None:
        jobs = _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name, job in jobs.items():
            runner = job.get("runs-on") or job.get("with", {}).get("runs-on")
            if "needs.decide.outputs.rc_dry_run" in str(runner):
                needs = job.get("needs", [])
                self.assertIn("decide", [needs] if isinstance(needs, str) else needs, name)


class RcTuiDispatchConcurrencyTests(unittest.TestCase):
    def test_dry_tree_build_never_advances_a_channel(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        jobs = _safe_load_yaml(path.read_text(encoding="utf-8"))["jobs"]
        gates = {name: jobs[name]["if"] for name in (
            "request-team-signed-tree", "keep-feat-channel", "point-feat-channel", "point-windows-channel",
            "mark-tree-commits", "point-mac-live-channel", "publish-try-mac-live", "request-nightly-next",
        )}
        for job, step_name in (("publish-tree", "Mark this commit's tree as ready for nightly-next"),
                               ("publish-tree-tested", "Point the feat-cmux-next channel at this tree")):
            gates[step_name] = next(step["if"] for step in jobs[job]["steps"] if step.get("name") == step_name)
        for branch, event, dry in (("feat-cmux-next", "workflow_dispatch", "intel"),
                                   ("lane/example", "workflow_dispatch", "intel"),
                                   ("rc-dry/intel-check", "workflow_dispatch", ""),
                                   ("rc-dry/intel-check", "push", ""), ("rc/dry/test", "push", ""),
                                   ("rc/tui-reuse-x86-64-only", "push", ""), ("rc/v2-test", "workflow_dispatch", ""),
                                   ("rc/v2.0.1", "workflow_dispatch", "intel")):
            context = {"github.ref": f"refs/heads/{branch}", "github.event_name": event, "inputs.rc_dry": dry,
                       "needs.tree-preflight.outputs.rc_version_ref": "true" if branch == "rc/v2.0.1" else "",
                       "github.repository": "manaflow-ai/cmux"}
            for name, condition in gates.items():
                with self.subTest(branch=branch, event=event, gate=name):
                    self.assertIs(Evaluator(lambda key: context.get(key, U)).evaluate(strip_expr(condition)), False)

    def test_rc_channel_gates_follow_the_versioned_branch_decision(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        jobs = _safe_load_yaml(path.read_text(encoding="utf-8"))["jobs"]
        preflight = jobs["tree-preflight"]
        self.assertEqual(preflight["outputs"]["rc_version_ref"], "${{ steps.rc-version.outputs.versioned }}")
        script = next(step["run"] for step in preflight["steps"] if step.get("id") == "rc-version")
        for branch in ("rc/v2.0.1", "rc/v2.1.0-beta.1", "rc/v2-test", "rc/dry/test", "rc/test"):
            ref = f"refs/heads/{branch}"
            with self.subTest(branch=branch), tempfile.NamedTemporaryFile() as output:
                subprocess.run(["bash", "-euc", script], check=True,
                               env={**os.environ, "GITHUB_REF": ref, "GITHUB_OUTPUT": output.name})
                versioned = output.read().decode().strip().removeprefix("versioned=")
                publish = decide_outputs(ref)["should_publish"] == "true"
                self.assertEqual(versioned == "true", publish)
                context = {"github.ref": ref, "github.event_name": "push", "inputs.rc_dry": "",
                           "github.repository": "manaflow-ai/cmux", "needs.tree-preflight.result": "success",
                           "needs.tree-preflight.outputs.rc_version_ref": versioned,
                           "needs.verify-publish.result": "success", "needs.publish-tree-tested.result": "success"}
                for name in ("point-mac-live-channel", "request-nightly-next"):
                    self.assertIn("tree-preflight", jobs[name]["needs"])
                    self.assertIs(Evaluator(context.get).evaluate(strip_expr(jobs[name]["if"])), publish, name)

    def test_normal_dispatch_can_still_publish_mac_live(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        jobs = _safe_load_yaml(path.read_text(encoding="utf-8"))["jobs"]
        context = {"github.ref": "refs/heads/lane/example", "github.event_name": "workflow_dispatch",
                   "github.repository": "manaflow-ai/cmux", "inputs.rc_dry": "",
                   "needs.verify-publish.result": "success", "needs.build.result": "success"}
        for name in ("point-mac-live-channel", "publish-try-mac-live"):
            context["inputs.mac_live_only"] = name == "publish-try-mac-live"
            self.assertIs(Evaluator(context.get).evaluate(strip_expr(jobs[name]["if"])), True, name)

    def test_intel_dry_dispatch_has_its_own_workflow_group(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        concurrency = _safe_load_yaml(path.read_text(encoding="utf-8"))["concurrency"]
        self.assertIs(concurrency["cancel-in-progress"], False)
        prefix, expression = concurrency["group"].split("${{", 1)
        self.assertEqual(prefix, "cmux-tui-artifacts-")
        self.assertTrue(expression.endswith("}}"))
        sha = "a" * 40
        other_sha = "b" * 40
        cases = (
            ("feat-cmux-next", "workflow_dispatch", "intel", sha, f"rc-dry-dispatch-{sha}"),
            ("feat-cmux-next", "workflow_dispatch", "intel", other_sha, f"rc-dry-dispatch-{other_sha}"),
            ("feat-cmux-next", "workflow_dispatch", "", sha, f"sha-{sha}"),
            ("rc-dry/intel-check", "workflow_dispatch", "", sha, f"rc-dry-dispatch-{sha}"),
            ("feat-cmux-next", "push", "", sha, f"push-{sha}"),
            ("nightly-next", "push", "", sha, f"nightly-push-{sha}"),
            ("rc/v2.0.0", "push", "", sha, f"rc-push-{sha}"),
            ("rc-dry/intel-check", "push", "", sha, f"rc-push-{sha}"),
            ("main", "push", "", sha, "main"),
            ("main", "workflow_dispatch", "", sha, "main"),
            ("lane/example", "push", "", sha, "ref-refs/heads/lane/example"),
            ("lane/example", "workflow_dispatch", "", sha, f"sha-{sha}"),
        )
        for branch, event, rc_dry, source_sha, expected in cases:
            with self.subTest(branch=branch, event=event, rc_dry=rc_dry, sha=source_sha):
                context = {
                    "github.ref": f"refs/heads/{branch}",
                    "github.event_name": event,
                    "github.sha": source_sha,
                    "inputs.rc_dry": rc_dry,
                }
                self.assertEqual(Evaluator(context.get).evaluate(expression[:-2]), expected)


class UniversalPublisherWaitTests(unittest.TestCase):
    def test_only_terminal_build_failure_stops_an_active_publisher(self) -> None:
        script = (ROOT / "scripts/cmux-next/pin-cmux-tui.sh").read_text(encoding="utf-8")
        match = re.search(r"(?ms)^universal_artifacts_wait_state\(\) \{\n.*?^\}", script)
        self.assertIsNotNone(match, "universal resolver needs a job-level terminal verdict")
        for outer, progress, expected in (
            ("active", "failed build x86_64: https://example.invalid/job/1",
             "ended failed build x86_64: https://example.invalid/job/1"),
            ("active", "building", "active"),
            ("active", "rebuilding", "active"),
            ("active", "stalled runner", "active"),
            ("active", "unknown", "active"),
            ("unknown", "failed stale read", "unknown"),
            ("ended failure: https://example.invalid/run/1", "unknown",
             "ended failure: https://example.invalid/run/1"),
        ):
            with self.subTest(outer=outer, progress=progress):
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c",
                     'artifacts_runs_state() { printf "%s\\n" "$OUTER"; }\n'
                     + 'artifacts_run_progress() { printf "%s\\n" "$PROGRESS"; }\n'
                     + match.group(0) + "\nuniversal_artifacts_wait_state fixture"],
                    env={**os.environ, "OUTER": outer, "PROGRESS": progress},
                    text=True, capture_output=True, check=True, timeout=5,
                )
                self.assertEqual(result.stdout.strip(), expected)


    def test_real_progress_keeps_retries_and_reports_terminal_fallback_failure(self) -> None:
        import json
        import tempfile

        script = (ROOT / "scripts/cmux-next/pin-cmux-tui.sh").read_text(encoding="utf-8")
        match = re.search(r"(?ms)^artifacts_run_progress\(\) \{\n.*?^\}", script)
        self.assertIsNotNone(match)
        old_stamp = "2026-01-01T00:00:00Z"
        intel_red = {"name": "build / build x86_64-apple-darwin", "conclusion": "failure", "status": "completed"}
        planner_red = {"name": "plan the macOS fallback build", "conclusion": "failure", "status": "completed"}
        planner_wait = {"name": "plan the macOS fallback build", "status": "queued", "created_at": old_stamp}
        intel_wait = {"name": intel_red["name"], "status": "queued", "created_at": old_stamp}
        intel_planner_red = {**planner_red, "name": "plan the Intel macOS fallback build"}
        intel_planner_wait = {**planner_wait, "name": "plan the Intel macOS fallback build"}
        def run(id, attempt):
            return {"id": id, "run_attempt": attempt, "status": "in_progress", "created_at": old_stamp}

        fixtures = [
            ([(run(1, 3), [intel_red, planner_red])],
             "failed plan the macOS fallback build (the last attempt):"),
            ([(run(1, 2), [intel_red, planner_red])], "rebuilding"),
            ([(run(1, 3), [intel_red, planner_wait])], "stalled plan the macOS fallback build"),
            ([(run(1, 3), [intel_red, planner_red]), (run(2, 1), [intel_wait])],
             "stalled build / build x86_64-apple-darwin"),
            # Independent Intel fallback (#80405) must have the same terminal and queued semantics.
            ([(run(1, 3), [intel_red, intel_planner_red])],
             "failed plan the Intel macOS fallback build (the last attempt):"),
            ([(run(1, 2), [intel_red, intel_planner_red])], "rebuilding"),
            ([(run(1, 3), [intel_red, intel_planner_wait])], "stalled plan the Intel macOS fallback build"),
            ([(run(1, 3), [intel_red, intel_planner_red]), (run(2, 1), [intel_wait])],
             "stalled build / build x86_64-apple-darwin"),
        ]
        for runs, expected in fixtures:
            with self.subTest(expected=expected), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp)
                (path / "runs").write_text(json.dumps({"workflow_runs": [r for r, _ in runs]}))
                for r, jobs in runs:
                    (path / str(r["id"])).write_text(json.dumps({"jobs": jobs}))
                api_stub = (
                    'github_get() { case "$1" in */workflows/*) cat "$FIXTURE/runs";; '
                    '*/runs/1/jobs*) cat "$FIXTURE/1";; */runs/2/jobs*) cat "$FIXTURE/2";; '
                    '*) return 1;; esac; }\n'
                )
                runner = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", api_stub + match.group(0) + "\nartifacts_run_progress fixture"],
                    env={**os.environ, "FIXTURE": tmp}, cwd=ROOT / "scripts/cmux-next",
                    text=True, capture_output=True, check=True, timeout=5,
                )
                self.assertTrue(runner.stdout.startswith(expected), runner.stdout)


if __name__ == "__main__":
    unittest.main()
