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
import tempfile
import unittest
from pathlib import Path

import yaml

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
    m = re.fullmatch(r"\$\{\{(.*)\}\}", text, re.S)
    return m.group(1) if m else text


STATUS_FN = re.compile(r"\b(always|cancelled|failure|success)\s*\(")


def decide_step_env() -> dict:
    doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    for step in doc["jobs"]["decide"].get("steps") or []:
        if step.get("id") == "decide":
            return step.get("env") or {}
    return {}


def decide_outputs(ref: str = REF, rc_dry: str = "", prepare_sha: str = "") -> dict:
    env = {k: v for k, v in os.environ.items() if k != "RC_DRY"}
    if rc_dry:
        env["RC_DRY"] = rc_dry
    if prepare_sha:
        env.update(RC_PREPARE_SHA=prepare_sha, RC_VARIANTS="all")
    with tempfile.TemporaryDirectory() as tmp:
        harness = Path(tmp) / "harness.js"
        harness.write_text(HARNESS, encoding="utf-8")
        out = subprocess.run(["node", str(harness), str(DECIDE), ref, "workflow_dispatch"], capture_output=True,
                             text=True, check=True, timeout=120, stdin=subprocess.DEVNULL, env=env)
    result = json.loads(out.stdout.strip().splitlines()[-1])
    assert "__threw" not in result and "__failed" not in result, result
    return result


def analyse(ref: str = REF, rc_dry: str = "", prepare_sha: str = ""):
    doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    jobs = doc["jobs"]
    trigger = doc.get("on", doc.get(True))
    inputs = {k: v.get("default", "" if v.get("type") != "boolean" else False)
              for k, v in ((trigger.get("workflow_dispatch") or {}).get("inputs") or {}).items()}
    if rc_dry:
        assert "rc_dry" in inputs, "nightly.yml has no rc_dry dispatch input"
        inputs["rc_dry"] = rc_dry
    decide = decide_outputs(ref, rc_dry, prepare_sha)
    if prepare_sha:
        inputs.update(rc_dry="prepare:" + prepare_sha, variants="all")
        # The checked-in helper predates preparation. In that checkout only, model the
        # accepted decision to evaluate downstream jobs. The old-helper veto is tested separately.
        if "RC_PREPARE_SHA" not in DECIDE.read_text():
            decide.update(rc_prepare_only="true", should_publish="false", no_publish="true", force="true",
                          variants=json.dumps(["arm64", "x86_64", "universal"]), optional_variants="")
    off: dict[str, bool] = {}

    def make_lookup(job_name):
        def lookup(path: str):
            parts = path.split(".")
            if parts[0] == "github":
                return {"ref": ref, "ref_name": ref[len("refs/heads/"):], "event_name": "workflow_dispatch",
                        "repository": "manaflow-ai/cmux", "repository_owner": "manaflow-ai", "run_attempt": "1",
                        "event.schedule": ""}.get(".".join(parts[1:]), U)
            if path == "env.TRACK" and jobs[job_name].get("env", {}).get("TRACK") == "${{ needs.decide.outputs.track }}":
                return decide["track"]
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
            if not isinstance(value, str) or NIGHTLY_ONLY.search(value):
                bad.append(f"{name}: {value!r}")
        self.assertEqual(bad, [], "on rc-dry/** these jobs can land on a nightly-only runner, whose admission refuses "
                                  "the ref; lead their runs-on with the RC_DRY_POOL clause")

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
        expression = strip_expr(decide_step_env()["RC_DRY"])
        for value, expected in (("intel", "intel"), ("", ""), ("prepare:" + "a" * 40, "")):
            self.assertEqual(Evaluator({"inputs.rc_dry": value}.__getitem__).evaluate(expression), expected)

    def test_cmux_tui_artifacts_reads_the_input_wherever_it_reads_rc_dry_refs(self) -> None:
        # The dry run's cmux-tui tree must build x86_64 too: every rc-dry/ ref test there also takes rc_dry=intel.
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        doc = yaml.safe_load(path.read_text(encoding="utf-8"))
        self.assertIn("rc_dry", (doc.get("on", doc.get(True))["workflow_dispatch"].get("inputs") or {}))
        bare = [n for n, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1)
                if ("'refs/heads/rc-dry/'" in line and not re.search(r"inputs\.rc_dry (?:==|!=) 'intel'", line))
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


@unittest.skipUnless(shutil.which("node"), "node is not installed")
class RcVersionLookingTestLanePublishesNothing(RcDryRunPublishesNothing):
    """A non-semver rc/v* lane is still a dry test lane, not a publishing RC branch."""
    REF = "refs/heads/rc/vtest"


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


class RcPrepareOnly(unittest.TestCase):
    pin = "a" * 40
    ref = "refs/heads/rc/v2.0.0"

    @classmethod
    def setUpClass(cls):
        cls.jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]

    def step(self, job, step_id):
        return next(step for step in self.jobs[job]["steps"] if step.get("id") == step_id)

    def test_prepare_admission_and_resolved_commit(self):
        admit = self.step("decide", "rc-prepare")
        self.assertEqual(decide_step_env()["RC_PREPARE_SHA"], "${{ steps.rc-prepare.outputs.sha }}")
        self.assertEqual(decide_step_env()["RC_VARIANTS"], "${{ inputs.variants }}")
        env = dict(os.environ, GITHUB_SHA=self.pin, GITHUB_REF=self.ref, GITHUB_REPOSITORY="manaflow-ai/cmux",
                   GITHUB_EVENT_NAME="workflow_dispatch")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "outputs"
            defaults = yaml.safe_load(WORKFLOW.read_text())[True]["workflow_dispatch"]["inputs"]
            defaults = {name: spec.get("default", "") for name, spec in defaults.items()}
            for changes in ({}, {"rc_dry": "prepare:"}, {"rc_dry": "prepare:" + "b" * 40},
                            {"variants": "auto"}, {"probe_mode": "github-token"}, {"fast": True},
                            {"nightly_next_post_publish": "123"}, {"promote_nightly_next_sha": self.pin}):
                inputs = {**defaults, "rc_dry": "prepare:" + self.pin, "variants": "all", **changes}
                result = subprocess.run(["bash", "-e", "-c", admit["run"]], capture_output=True,
                                        env=dict(env, RC_INPUTS=json.dumps(inputs), GITHUB_OUTPUT=str(path)))
                self.assertEqual(result.returncode == 0, not changes, changes)
            self.assertEqual(path.read_text().strip(), "sha=" + self.pin)
        verify = self.step("resolve-nightly-cmux-tui-client", "rc-source")
        self.assertEqual(verify["env"]["BUILD_SHA"], "${{ steps.build.outputs.build_sha }}")
        for actual in ("", "b" * 40, self.pin):
            result = subprocess.run(["bash", "-e", "-c", verify["run"]], capture_output=True,
                                    env=dict(env, BUILD_SHA=actual))
            self.assertEqual(result.returncode == 0, actual == self.pin)

    def test_old_helper_cannot_start_preparation_or_publish(self):
        context = {"inputs.rc_dry": "prepare:" + self.pin, "steps.decide.outputs.should_publish": "true",
                   "steps.decide.outputs.should_build": "true", "steps.decide.outputs.no_publish": "false"}
        for key, expected in (("should_publish", "false"), ("no_publish", "true")):
            condition = strip_expr(self.jobs["decide"]["outputs"][key])
            self.assertEqual(Evaluator(lambda k: context.get(k, "")).evaluate(condition), expected, key)

        contract = self.step("decide", "rc-contract")
        self.assertNotIn("continue-on-error", contract)
        self.assertNotEqual(subprocess.run(["bash", "-e", "-c", contract["run"]], capture_output=True).returncode, 0)
        context.update({"github.sha": self.pin, "steps.decide.outputs.head_sha": self.pin,
                        "steps.decide.outputs.track": "rc"})
        for flag, publish, veto, refuse in (("", "true", "false", True), ("", "false", "true", True),
                                            ("true", "true", "true", True), ("true", "false", "false", True),
                                            ("true", "false", "true", False)):
            context.update({"steps.decide.outputs.rc_prepare_only": flag,
                            "steps.decide.outputs.should_publish": publish, "steps.decide.outputs.no_publish": veto})
            self.assertIs(Evaluator(context.__getitem__).evaluate(strip_expr(contract["if"])), refuse)

    def test_prepare_only_reaches_build_sign_verify_and_run_artifacts(self):
        jobs, off, decision, lookup = analyse(self.ref, prepare_sha=self.pin)
        self.assertEqual(decision["rc_prepare_only"], "true")
        self.assertEqual(decision["optional_variants"], "")
        self.assertEqual(decision["should_publish"], "false")
        self.assertEqual(decision["no_publish"], "true")
        allowed = {"runner-preflight", "nightly-handoff-gate", "decide", "resolve-nightly-ghostty-cli-helper",
                   "build-nightly-ghostty-cli-helper", "build-nightly-inputs", "pick-nightly-build-runner",
                   "build-nightly-app", "build-nightly-remote-daemon", "resolve-nightly-cmux-tui-client",
                   "prepare-nightly-variant-primary", "prepare-nightly-variant", "pack-nightly-dmg-kit",
                   "build-sign-notarize-nightly", "verify-signed-nightly", "verify-final-dmg-nightly",
                   "await-nightly-tree-marker", "nightly-shipping-summary"}
        self.assertEqual(set(jobs) - set(off), allowed)
        required = {"notarize-nightly", "upload-nightly-variant-artifacts", "upload-tested-dmg-digests",
                    "upload-signed-app-for-the-verify-job", "rc-source"}
        for name in allowed:
            skipped = {}

            def step_lookup(key):
                return skipped.get(key, lookup(name)(key))

            for step in jobs[name].get("steps", []):
                value = Evaluator(step_lookup).evaluate(strip_expr(step.get("if", "true")))
                if truthy(value) is False:
                    if "id" in step:
                        skipped[f"steps.{step['id']}.outcome"] = "skipped"
                    continue
                required.discard(step.get("id"))
                if not NOT_A_PUBLISH_STEP.search(step.get("name", "")):
                    self.assertNotRegex(step.get("name", ""), PUBLISH_STEP)
                self.assertNotRegex(step.get("name", ""), r"Sentry|Sparkle appcasts|Mint dispatch token|Prefetch the cmux-tui")
                if step.get("name") == "Bundle the cmux-tui client":
                    self.assertEqual(Evaluator(lookup(name)).evaluate(
                        strip_expr(step["env"]["CMUX_TUI_TREE_SELF_REQUEST_WAIT_SECONDS"])), "0")
                if step.get("uses", "").startswith("actions/upload-artifact@") and name in (
                    "build-sign-notarize-nightly", "verify-signed-nightly", "verify-final-dmg-nightly"
                ):
                    settings = step["with"]
                    self.assertIn("rc_artifact_suffix", settings["name"])
                    if "overwrite" in settings:
                        self.assertIs(Evaluator(lookup(name)).evaluate(strip_expr(settings["overwrite"])), False)
        self.assertFalse(required)
        suffix = self.jobs["decide"]["outputs"]["rc_artifact_suffix"]
        context = {"github.sha": self.pin, "github.run_id": "123", "github.run_attempt": "2"}
        for prepare, expected in (("true", f"-prepare-{self.pin}-123-2"), ("false", "")):
            context["steps.decide.outputs.rc_prepare_only"] = prepare
            self.assertEqual(Evaluator(context.__getitem__).evaluate(strip_expr(suffix)), expected)


class RcRunnerDependencies(unittest.TestCase):
    def test_dry_run_vetoes_publication_even_when_the_decision_helper_allows_it(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        condition = strip_expr(jobs["decide"]["outputs"]["should_publish"])
        for dry, dry_output, unchanged, expected in (
            ("intel", "false", "false", "false"),
            ("prepare:" + "a" * 40, "false", "false", "false"),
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
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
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
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        condition = strip_expr(jobs["probe-nightly-tag-permission"]["if"])
        for branch in ("rc-dry/intel", "rc/dry/test", "rc/tui-reuse-x86-64-only"):
            context = {"github.ref": f"refs/heads/{branch}", "github.event_name": "workflow_dispatch",
                       "inputs.probe_mode": "github-token"}
            self.assertIs(Evaluator(lambda key: context.get(key, "")).evaluate(condition), False, branch)

    def test_every_runner_reading_the_decision_depends_on_decide(self) -> None:
        jobs = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]
        for name, job in jobs.items():
            runner = job.get("runs-on") or job.get("with", {}).get("runs-on")
            if "needs.decide.outputs.rc_dry_run" in str(runner):
                needs = job.get("needs", [])
                self.assertIn("decide", [needs] if isinstance(needs, str) else needs, name)


class RcTuiDispatchConcurrencyTests(unittest.TestCase):
    def test_dry_tree_build_never_advances_a_channel(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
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
        jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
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
        jobs = yaml.safe_load(path.read_text(encoding="utf-8"))["jobs"]
        context = {"github.ref": "refs/heads/lane/example", "github.event_name": "workflow_dispatch",
                   "github.repository": "manaflow-ai/cmux", "inputs.rc_dry": "",
                   "needs.verify-publish.result": "success", "needs.build.result": "success"}
        for name in ("point-mac-live-channel", "publish-try-mac-live"):
            context["inputs.mac_live_only"] = name == "publish-try-mac-live"
            self.assertIs(Evaluator(context.get).evaluate(strip_expr(jobs[name]["if"])), True, name)

    def test_intel_dry_dispatch_has_its_own_workflow_group(self) -> None:
        path = ROOT / ".github/workflows/cmux-tui-artifacts.yml"
        concurrency = yaml.safe_load(path.read_text(encoding="utf-8"))["concurrency"]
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
