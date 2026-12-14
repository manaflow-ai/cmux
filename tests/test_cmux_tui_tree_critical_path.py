#!/usr/bin/env python3
"""A feat-cmux-next push reaches a promotable cmux-tui tree in few runner queues.

nightly-next promotes only a commit with a tree-commit marker
(scripts/cmux-next/tree-commit-marker.sh), and every feat-cmux-next commit
changes cmux-tui, so each one builds its own tree. On 2026-10-28 that took
62-95 minutes from push to marker (runs 40781398367, 40775754399,
40774963755), and most of it was not work: every job in the chain waited
for its own Blacksmith runner, 1-15 minutes each, across eight jobs:
tree-preflight, tree-owner-wait, select binary targets, the target builds,
build-ok, publish, publish-tree and mark-tree-commits.

Three of them did nothing a job before or after could not do:
- tree-owner-wait, for a run that already owns its key (the claim granted it
  or no other owner exists), only printed "this run owns the key". The
  preflight now says so itself (owns_key) and the job is skipped.
- build-ok only checked the build and macOS fallback results; publish and
  sentry-dsyms read them directly.
- mark-tree-commits wrote the commit's marker one queue after publish-tree;
  publish-tree now writes this commit's marker once the tree is verified,
  and mark-tree-commits still walks the window behind it.
And the nightly-next tick, which promotes, ran only when the whole run ended
(after Windows, the daemon tests and the macOS cross checks); publish-tree now
asks it as soon as the marker is written.

This test pins each of those, runs tree-preflight's own inspect step for the
owns_key decision, and fails when a job is added back on the path from the
push to this commit's marker: at most PATH_BUDGET runner queues.
"""

import os
import re
import stat
import subprocess
import sys
import tempfile
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "cmux-tui-artifacts.yml")
KEY = "8729cadfd262d8c13cad8f8ad5d7d54ca4984e01"
# coalesce (base-coalesce.yml, a one-job reusable call: #48943 builds one tree per
# 120-minute window), tree-preflight, select binary targets, the target builds,
# publish, publish-tree. A reusable workflow call counts as its callee's own
# serial job depth (queues() reads it).
PATH_BUDGET = 6
FAILURES = []


def _check(ok, message):
    print(("ok: " if ok else "FAIL: ") + message)
    if not ok:
        FAILURES.append(message)


def jobs():
    with open(WORKFLOW, encoding="utf-8") as handle:
        return yaml.safe_load(handle)["jobs"]


def needs(job):
    value = job.get("needs", [])
    return [value] if isinstance(value, str) else list(value)


def evaluate(expression, values, cancelled=False):
    """GitHub's expression subset these `if`s use; an unknown context reads ''."""
    text = str(expression).strip()
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2]
    strings = []

    def keep(match):
        strings.append(match.group(0))
        return f"__S{len(strings) - 1}__"

    text = re.sub(r"'[^']*'", keep, text)
    # needs.*.result: the results of every job this one needs (drop-build-artifacts reads it).
    text = text.replace("needs.*.result", "NEEDS_RESULTS()")
    text = re.sub(r"\b(?:github|needs|inputs|vars|steps|env)(?:\.[A-Za-z0-9_-]+)+",
                  lambda m: f"C({m.group(0)!r})", text)
    text = text.replace("&&", " and ").replace("||", " or ")
    text = re.sub(r"!(?!=)", " not ", text)
    text = text.replace("startsWith(", "starts_with(").replace("contains(", "contains_(")
    for index, literal in enumerate(strings):
        text = text.replace(f"__S{index}__", literal)
    scope = {
        "C": lambda path: values.get(path, ""),
        "starts_with": lambda value, prefix: str(value).startswith(prefix),
        "contains_": lambda haystack, needle: needle in haystack,
        "cancelled": lambda: cancelled,
        "always": lambda: True,
        "NEEDS_RESULTS": lambda: [values.get(f"needs.{n}.result", "") for n in values.get("__needs__", [])],
    }
    has_status = re.search(r"\b(?:always|cancelled|success|failure)\(", text)

    def success():
        return all(values.get(f"needs.{n}.result") == "success" for n in values.get("__needs__", []))

    scope["success"] = success
    result = bool(eval(" ".join(text.split()), {"__builtins__": {}}, scope))
    return result if has_status else (success() and result)


def simulate(all_jobs, base):
    """Which jobs run for these preflight outputs, every job that runs succeeding."""
    values = dict(base)
    results = {}
    pending = dict(all_jobs)
    while pending:
        progressed = False
        for name, job in list(pending.items()):
            if any(n not in results for n in needs(job)):
                continue
            values["__needs__"] = needs(job)
            if name == "tree-preflight":
                ran = True
            else:
                ran = evaluate(job.get("if", "true"), values) if "if" in job else all(
                    results[n] == "success" for n in needs(job))
            results[name] = "success" if ran else "skipped"
            values[f"needs.{name}.result"] = results[name]
            del pending[name]
            progressed = True
        if not progressed:
            raise SystemExit(f"FAIL: cycle or unknown need among {sorted(pending)}")
    return results


class _CalleeValues(dict):
    """Context values for a callee's `if`s: the caller's inputs, every callee job succeeding, outputs 'true'."""

    def get(self, path, default=""):
        if path.startswith("needs.") and ".outputs." in path:
            return "true"
        return super().get(path, default)


def queues(job):
    """Serial runner queues a job costs: 1, or for a local reusable call the longest chain of the callee's
    jobs that its `with:` inputs let run (build-package.yml: plan-build then the builds, 2; base-coalesce.yml: 1)."""
    uses = job.get("uses")
    if not uses:
        return 1
    with open(os.path.join(ROOT, uses.split("@")[0]), encoding="utf-8") as handle:
        callee_workflow = yaml.safe_load(handle)
    callee = callee_workflow["jobs"]
    declared = (callee_workflow.get(True) or callee_workflow.get("on"))["workflow_call"].get("inputs", {})
    # The push this test is about: a feat-cmux-next push (base-coalesce.yml's coalesce runs only on it).
    values = _CalleeValues({"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next"})
    values.update({f"inputs.{name}": spec.get("default", "") for name, spec in declared.items()})
    values.update({f"inputs.{name}": value for name, value in (job.get("with") or {}).items()})
    depth = {}
    pending = dict(callee)
    while pending:
        for name, entry in list(pending.items()):
            if any(n not in depth for n in needs(entry)):
                continue
            values["__needs__"] = needs(entry)
            for n in needs(entry):
                values[f"needs.{n}.result"] = "success" if depth[n] else "skipped"
            ran = evaluate(entry["if"], values) if "if" in entry else all(depth[n] for n in needs(entry))
            depth[name] = (1 + max((depth[n] for n in needs(entry)), default=0)) if ran else 0
            del pending[name]
    return max(depth.values())


def longest_path(all_jobs, results, target):
    memo = {}

    def depth(name):
        if name not in memo:
            ran = [n for n in needs(all_jobs[name]) if results.get(n) == "success"]
            memo[name] = queues(all_jobs[name]) + max((depth(n) for n in ran), default=0)
        return memo[name]

    return depth(target)


FAKE_CURL = r"""#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
url = next(a for a in args if a.startswith("http"))
out = args[args.index("-o") + 1] if "-o" in args else None
def emit(body):
    if out and out != "/dev/null":
        open(out, "w").write(body)
    else:
        sys.stdout.write(body)
if "audience=cmux-ci-tree-claim" in url:
    emit(json.dumps({"value": "oidc"}))
    sys.exit(0)
if url.endswith("/tree-claim"):
    owner = os.environ["FAKE_CLAIM_OWNER"]
    emit(json.dumps({"owner_run_id": int(owner), "granted": owner == os.environ["RUN_ID"]}))
    if "-w" in args:
        sys.stdout.write("200")
    sys.exit(0)
url = url.split("?")[0]
if "/actions/" in url:
    emit("{}")
    sys.exit(0)
name = url.rsplit("/", 1)[1]
if os.environ.get("FAKE_PUBLISHED") != "1":
    sys.exit(22)
if name == "daemon-tests.json" and os.environ.get("FAKE_MARKER") != "1":
    sys.exit(22)
key = url.split("/tree/")[1].split("/")[0] if "/tree/" in url else ""
names = ["cmux-tui-aarch64-apple-darwin", "cmux-tui-app-host-aarch64-apple-darwin", "cmux-tui-cloud-server-aarch64-apple-darwin"]
if name == "completion.json":
    emit(json.dumps({"key": key, "binaries": {n: "a" * 64 for n in names}}))
elif name == "source.json":
    emit(json.dumps({"daemonTests": "separate", "run": ""}))
elif name.endswith(".sha256"):
    emit("a" * 64 + "  x\n")
"""


def inspect_script():
    steps = jobs()["tree-preflight"]["steps"]
    return next(s["run"] for s in steps if s.get("id") == "inspect")


def preflight(ref="refs/heads/feat-cmux-next", **fake):
    sha = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True, check=True).stdout.strip()
    with tempfile.TemporaryDirectory() as tmp:
        bin_dir = os.path.join(tmp, "bin")
        os.makedirs(bin_dir)
        curl = os.path.join(bin_dir, "curl")
        with open(curl, "w") as handle:
            handle.write(FAKE_CURL)
        os.chmod(curl, os.stat(curl).st_mode | stat.S_IXUSR)
        output = os.path.join(tmp, "out")
        open(output, "w").close()
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", EVENT_NAME="push", REF=ref, SHA=sha,
                   SOURCE_COMMIT=sha, REPOSITORY="manaflow-ai/cmux", SERVER_URL="https://github.invalid",
                   API_URL="https://api.github.invalid", RUN_ID="5", GITHUB_RUN_ID="5", GH_TOKEN="x",
                   GITHUB_OUTPUT=output, RUNNER_TEMP=tmp, ELECTION_DEADLINE_SECONDS="5",
                   ACTIONS_ID_TOKEN_REQUEST_URL="https://token.invalid/?x=1",
                   ACTIONS_ID_TOKEN_REQUEST_TOKEN="t", FAKE_CLAIM_OWNER="5", STALE="false",
                   GIT_TERMINAL_PROMPT="0")
        env.update(fake)
        result = subprocess.run(["bash", "-e", "-c", inspect_script()], cwd=ROOT, env=env,
                                capture_output=True, text=True, timeout=180)
        outputs = dict(line.split("=", 1) for line in open(output).read().splitlines() if "=" in line)
        return result, outputs


def preflight_values(**outputs):
    base = {"key": KEY, "legacy_key": KEY, "run_macos": "true", "tree_ready": "false", "daemon_tests": "true",
            "daemon_tested": "true", "daemon_marker": "false", "stale": "false", "superseded": "false",
            "owner_run_id": "", "owns_key": "true", "darwin_builder": "linux"}
    base.update(outputs)
    values = {f"needs.tree-preflight.outputs.{k}": v for k, v in base.items()}
    values.update({"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
                   "github.repository": "manaflow-ai/cmux", "github.repository_owner": "manaflow-ai",
                   "needs.tree-preflight.result": "success",
                   "needs.cmux-next-daemon-tests.outputs.key": KEY})
    return values


def main():
    all_jobs = jobs()

    # 1. tree-preflight's own decision.
    result, out = preflight()
    _check(result.returncode == 0 and out.get("owns_key") == "true" and out.get("owner_run_id") == "",
           f"a push whose claim names this run owns its key ({result.returncode}, {out.get('owns_key')}, "
           f"{out.get('owner_run_id')!r}, {result.stderr.strip()[-300:]})")
    result, out = preflight(FAKE_CLAIM_OWNER="3")
    _check(result.returncode == 0 and out.get("owns_key") == "false" and out.get("owner_run_id") == "3",
           f"a push whose key another run claimed asks tree-owner-wait ({out.get('owns_key')}, {out.get('owner_run_id')!r})")
    result, out = preflight(FAKE_PUBLISHED="1")
    _check(result.returncode == 0 and out.get("daemon_tested") == "false" and out.get("owns_key") == "false",
           f"a published tree without its daemon-tests marker still goes to tree-owner-wait to be tested "
           f"({out.get('daemon_tested')}, {out.get('owns_key')})")
    result, out = preflight(FAKE_PUBLISHED="1", FAKE_MARKER="1")
    _check(result.returncode == 0 and out.get("owns_key") == "true" and out.get("run_macos") == "false",
           f"a published, tested tree needs no owner check and builds nothing ({out.get('owns_key')}, {out.get('run_macos')})")
    result, out = preflight(STALE="true")
    _check(result.returncode == 0 and out.get("owns_key") == "false",
           f"a superseded push never owns its key ({out.get('owns_key')})")
    result, out = preflight(ref="refs/heads/main")
    _check(result.returncode == 0 and out.get("owns_key") == "true",
           f"a main push owns its build ({out.get('owns_key')})")

    # 2. The jobs that read tree-owner-wait's takeover start without it when the preflight owns the key,
    # and wait for it otherwise.
    owner_wait = all_jobs["tree-owner-wait"]
    owns = preflight_values()
    _check(not evaluate(owner_wait["if"], dict(owns, __needs__=needs(owner_wait))),
           "tree-owner-wait is skipped for a run that owns its key")
    deferring = preflight_values(owns_key="false", owner_run_id="3")
    _check(evaluate(owner_wait["if"], dict(deferring, __needs__=needs(owner_wait))),
           "tree-owner-wait runs when another run owns the key")
    # build-windows runs only on a dispatch with include_windows; no push builds Windows.
    windows = all_jobs["build-windows"]
    _check(not evaluate(windows["if"], dict(owns, **{"needs.tree-owner-wait.result": "skipped",
                                                    "inputs.include_windows": True, "__needs__": needs(windows)})),
           "build-windows never runs on a push")
    _check(not evaluate(windows["if"], dict(owns, **{"github.event_name": "workflow_dispatch",
                                                    "needs.tree-owner-wait.result": "skipped",
                                                    "inputs.include_windows": False, "__needs__": needs(windows)})),
           "build-windows does not run on a dispatch without include_windows")
    windows_dispatch = {"github.event_name": "workflow_dispatch", "inputs.include_windows": True}
    for name in ("build", "build-windows", "cmux-next-daemon-tests"):
        job = all_jobs[name]
        extra = windows_dispatch if name == "build-windows" else {}
        skipped = dict(owns, **extra, **{"needs.tree-owner-wait.result": "skipped", "__needs__": needs(job)})
        _check(evaluate(job["if"], skipped), f"{name} starts without tree-owner-wait when the run owns its key")
        for takeover, result, expected in (("true", "success", True), ("false", "success", False), ("", "failure", False)):
            values = dict(deferring, **extra, **{"needs.tree-owner-wait.result": result,
                                        "needs.tree-owner-wait.outputs.takeover": takeover, "__needs__": needs(job)})
            _check(evaluate(job["if"], values) == expected,
                   f"{name} with tree-owner-wait {result}, takeover {takeover or '-'}: {'runs' if expected else 'skipped'}")
        _check(not evaluate(job["if"], dict(skipped, **{"needs.tree-preflight.result": "failure",
                                                        "needs.tree-preflight.outputs.run_macos": ""})),
               f"{name} never runs after a failed tree-preflight")
    for name, job in all_jobs.items():
        if "tree-owner-wait" in needs(job) and "needs.tree-owner-wait.outputs.takeover == 'true'" in str(job.get("if", "")):
            _check("needs.tree-preflight.outputs.owns_key == 'true'" in str(job["if"]),
                   f"{name} reads takeover as tree-owner-wait's or the preflight's owns_key")

    # 3. No build-ok hop: publish reads the build results itself.
    _check("build-ok" not in all_jobs, "no build-ok job between the build and publish")
    publish = all_jobs["publish"]
    base = dict(owns, **{"__needs__": needs(publish), "needs.build-linux.result": "success",
                         "needs.build-darwin-fallback.result": "skipped",
                         "needs.darwin-fallback-plan.result": "skipped"})
    for build, fallback, recovered, expected in (("success", "skipped", "", True), ("failure", "success", "false", True),
                                                 ("failure", "skipped", "true", True), ("failure", "failure", "false", False),
                                                 ("failure", "skipped", "", False), ("skipped", "skipped", "", False)):
        values = dict(base, **{"needs.build.result": build, "needs.build-darwin-fallback.result": fallback,
                               "needs.darwin-fallback-plan.outputs.recovered": recovered})
        _check(evaluate(publish["if"], values) == expected,
               f"publish with build {build}, fallback {fallback}, recovered {recovered or '-'}: {'runs' if expected else 'skipped'}")
        _check(evaluate(all_jobs["sentry-dsyms"]["if"], values) == expected,
               f"sentry-dsyms with build {build}, fallback {fallback}: {'runs' if expected else 'skipped'}")
    # MUSL_BUILT_ONCE: the Linux targets build once, fat, in build-linux; `build` builds only macOS.
    # LINUX_CALL_FOR_CHANNEL: the early channel point needs build-linux, not the macOS legs.
    # LOST_LINUX_LEG_RETRIED_IN_RUN (#72187): build-linux-retry builds again only the legs build-linux lost
    # (linux-retry-plan's target_set, planned only after build-linux failed), so each shipped target still
    # comes out of one build; the retry passes every other input build-linux does (the same lto and release profile),
    # except linux_fat_runner: the retry never asks for a one-shot fat runner (tests/test_ci_tui_fat_legs_never_one_shot.py),
    # and cold_linux_x64_reroute: only build-linux hands a cold owned x86_64 leg to the retry, which itself builds
    # (#78031; Leo: "keep improving things").
    calls = [n for n, j in all_jobs.items() if j.get("uses", "").endswith("cmux-tui-build-package.yml")]
    linux_calls = [n for n in calls if "linux" in str(all_jobs[n].get("with", {}).get("target_set", ""))
                   and "machine_channel" not in str(all_jobs[n].get("with", {}).get("target_set", ""))]
    _check(linux_calls == ["build-linux", "build-linux-retry"],
           f"the shipped musl targets build once, in build-linux, and only its lost legs again ({linux_calls})")
    retry_plan = all_jobs["linux-retry-plan"]
    _check(all_jobs["build-linux-retry"]["with"]["target_set"] == "${{ needs.linux-retry-plan.outputs.target_set }}"
           and "build-linux" in needs(retry_plan) and "needs.build-linux.result == 'failure'" in str(retry_plan["if"]),
           "build-linux-retry builds only the legs linux-retry-plan found build-linux lost")
    linux_with, retry_with = all_jobs["build-linux"]["with"], all_jobs["build-linux-retry"]["with"]
    differs = sorted(key for key in set(linux_with) | set(retry_with)
                     if key not in ("target_set", "linux_retry_now", "linux_fat_runner", "cold_linux_x64_reroute")
                     and linux_with.get(key) != retry_with.get(key))
    _check(not differs, f"build-linux-retry builds what build-linux builds, but for target_set and its runner (differs: {differs})")
    _check("cold_linux_x64_reroute" not in retry_with,
           "build-linux-retry never hands its own leg on again (no cold_linux_x64_reroute)")
    _check(all_jobs["build-linux"]["with"]["lto"] == all_jobs["build"]["with"]["lto"],
           "build-linux builds the shipped (fat) profile")
    # MACHINE_CHANNEL_THIN: the channel's thin legs and points are cmux-machine-channel.yml's, outside the
    # coalesce window (cmux#54889 waited 75 of 97 min for it); its points wait for those legs only.
    _check(not {"build-machine-channel", "build-machine-channel-x86_64", "point-machine-channel-early",
                "point-machine-channel-early-linux"} & set(all_jobs), "no thin machine-channel job waits in this workflow")
    channel = yaml.safe_load(Path(ROOT, ".github/workflows/cmux-machine-channel.yml").read_text())
    # LINUX_X86_64_FIRST: the x86_64 point waits for the x86_64 leg alone, not the aarch64 one.
    # `plan` (does the channel need this commit) runs before either leg, so it adds no wait.
    # TWIN_BUILD: a push an earlier push builds takes that run's artifacts through plan's one look (TWIN_NO_WAITER).
    # NO_SELF_WAITER: this run's x86_64 point needs its build job, not a runner polling for its upload.
    _check(needs(channel["jobs"]["point-x86_64"]) == ["plan", "build-x86_64"],
           f"its x86_64 point waits for the thin x86_64 leg only ({needs(channel['jobs']['point-x86_64'])})")
    _check(needs(channel["jobs"]["point-linux"]) == ["plan", "build-x86_64", "build-aarch64", "point-x86_64"],
           f"its Linux point waits for both thin legs ({needs(channel['jobs']['point-linux'])})")
    # A pull request head (PR_HEAD_FAST_LANE) is superseded by its newer head; a push never cancels.
    _check("coalesce" not in channel["jobs"]
           and channel["concurrency"]["cancel-in-progress"] in (False, "${{ github.event_name == 'pull_request' }}"),
           "no coalesce window, and a push never cancels")
    # MACHINE_CHANNEL_STAGE_GROUPS: a push is never one run-wide group (the next build waited about 15 min for the
    # last run's journey verdict, p50 45.7 min on 2026-11-26); each target's build, the plan and the channel
    # writers each keep one running and one pending job per ref, never cancelling a started one.
    _check("github.run_id" in channel["concurrency"]["group"],
           f"a push run holds no run-wide group ({channel['concurrency']['group']})")
    for job, stage in (("plan", "plan"), ("build-x86_64", "build-x86_64"), ("build-aarch64", "build-aarch64")):
        group = channel["jobs"][job].get("concurrency") or {}
        _check(str(group.get("group", "")).startswith(f"cmux-machine-channel-{stage}-")
               and "github.ref" in str(group.get("group", "")) and group.get("cancel-in-progress") is False,
               f"{job} waits in its own per-ref group {stage}, never cancelling ({group})")
    # NO_RUN_CANCEL: the channel writers hold no job-level group (a replaced pending point cancelled its whole run);
    # the point script's compare-and-swap keeps them apart (tests/test_cmux_machine_channel_no_run_cancel.py).
    for job in ("point-x86_64", "point-linux"):
        _check("concurrency" not in channel["jobs"][job],
               f"{job} holds no per-ref group that could cancel its run ({channel['jobs'][job].get('concurrency')})")
    for build_linux, expected in (("success", True), ("failure", False), ("cancelled", False)):
        values = dict(base, **{"needs.build-linux.result": build_linux, "needs.build.result": "success"})
        _check(evaluate(publish["if"], values) == expected,
               f"publish with build-linux {build_linux}: {'runs' if expected else 'skipped'}")

    # 3b. FALLBACK_AFTER_TIMEOUT: the macOS fallback is planned after a build that its timeout cancelled
    # (2026-11-13, run 43346255778: the leg on an owned Mac ended `cancelled`, the plan read only `failure`,
    # and the tree was never published), and it builds on the builder the first build did not use.
    plan = all_jobs["darwin-fallback-plan"]
    planned = {"__needs__": needs(plan),
               "needs.tree-preflight.outputs.darwin_builder": "linux"}
    for build, expected in (("failure", True), ("cancelled", True), ("success", False), ("skipped", False)):
        _check(evaluate(plan["if"], dict(planned, **{"needs.build.result": build})) == expected,
               f"darwin-fallback-plan after build {build}: {'runs' if expected else 'skipped'}")
    _check(not evaluate(plan["if"], dict(planned, **{"needs.build.result": "cancelled"}), cancelled=True),
           "darwin-fallback-plan plans nothing in a cancelled run")
    # The Linux targets build in `build` too (fat, #41963), so a cancelled build may lack them: the plan's own
    # step checks build's Linux artifacts and plans nothing when one is missing.
    plan_steps = "\n".join(step.get("run", "") for step in plan.get("steps", []))
    _check("the $linux build failed too" in plan_steps and 'echo "target_set=" >> "$GITHUB_OUTPUT"' in plan_steps,
           "darwin-fallback-plan plans nothing when the Linux targets failed too")
    _check(not evaluate(plan["if"], dict(planned, **{"needs.build.result": "cancelled",
                                                     "needs.tree-preflight.outputs.darwin_builder": "mac"})),
           "darwin-fallback-plan plans nothing when the committed builder is mac (no second builder)")
    fallback = all_jobs["build-darwin-fallback"]
    # FALLBACK_RETRIES_LOST_LEGS_ON_LINUX: the plan names the builder, a Mac unless every failed leg
    # never reached its link (then Linux, once, on attempt 1).
    _check(fallback["with"]["darwin_builder"] == "${{ needs.darwin-fallback-plan.outputs.builder }}"
           and "builder=mac\n" in plan_steps and 'echo "builder=$builder" >> "$GITHUB_OUTPUT"' in plan_steps,
           "missing macOS targets from the Linux cross build are rebuilt on a Mac")
    _check(fallback["with"]["target_set"] == "${{ needs.darwin-fallback-plan.outputs.target_set }}",
           "the fallback builds only the macOS targets the plan found missing")
    plan_step = next(s for s in plan["steps"] if s.get("id") == "plan")
    # The job's env carries it to every step (a step's own env would win).
    _check(plan_step["env"].get("BUILD_RESULT", (plan.get("env") or {}).get("BUILD_RESULT")) == "${{ needs.build.result }}",
           "the plan's annotation reports the cross build's result")

    # 4. publish-tree writes this commit's marker on feat-cmux-next, and only on its first (unix) pass.
    tree_steps = all_jobs["publish-tree"]["steps"]
    marks = [s for s in tree_steps if "tree-commit-marker.sh write" in str(s.get("run", ""))]
    _check(len(marks) == 1, f"publish-tree writes the tree-commit marker ({len(marks)} steps)")
    if marks:
        mark = marks[0]
        _check(mark.get("continue-on-error") is True, "a failed marker write in publish-tree never fails the publish")
        _check(tree_steps.index(mark) > next(i for i, s in enumerate(tree_steps) if s.get("name") == "Verify the tree publication"),
               "the marker is written after the tree publication is verified")
        for ref, event, publish_pass, expected in (("refs/heads/feat-cmux-next", "push", "unix", True),
                                                   ("refs/heads/feat-cmux-next", "workflow_dispatch", "unix", True),
                                                   ("refs/heads/feat-cmux-next", "push", "windows", False),
                                                   ("refs/heads/main", "push", "unix", False),
                                                   ("refs/heads/codex/lane", "push", "unix", False)):
            values = {"github.ref": ref, "github.event_name": event, "github.repository": "manaflow-ai/cmux",
                      "env.CMUX_TUI_PUBLISH_PASS": publish_pass, "steps.verify-tree-key.outcome": "success",
                      "__needs__": []}
            _check(evaluate(mark["if"], values) == expected,
                   f"{event} {ref} ({publish_pass} pass): {'writes' if expected else 'no'} marker in publish-tree")
    _check("mark-tree-commits" in all_jobs, "mark-tree-commits still marks the window and backfills")
    asks = [s for s in tree_steps if "nightly-next-tick.yml" in str(s.get("run", ""))]
    _check(len(asks) == 1 and marks and tree_steps.index(asks[0]) > tree_steps.index(marks[0])
           and asks[0].get("continue-on-error") is True and "--ref main" in asks[0]["run"],
           "publish-tree asks main's nightly-next tick once this commit is marked, never failing the publish")
    if asks:
        for ref, publish_pass, expected in (("refs/heads/feat-cmux-next", "unix", True),
                                            ("refs/heads/feat-cmux-next", "windows", False),
                                            ("refs/heads/main", "unix", False)):
            values = {"github.ref": ref, "github.event_name": "push", "github.repository": "manaflow-ai/cmux",
                      "env.CMUX_TUI_PUBLISH_PASS": publish_pass, "steps.verify-tree-key.outcome": "success",
                      "__needs__": []}
            _check(evaluate(asks[0]["if"], values) == expected,
                   f"{ref} ({publish_pass} pass): {'asks' if expected else 'does not ask'} the tick")

    # 5. The whole path, simulated: a feat-cmux-next push that owns a new key.
    results = simulate(all_jobs, owns)
    ran = sorted(n for n, r in results.items() if r == "success")
    for name in ("tree-preflight", "build", "publish", "publish-tree", "mark-tree-commits"):
        _check(results.get(name) == "success", f"{name} runs for a feat-cmux-next push that owns a new key ({ran})")
    _check(results.get("tree-owner-wait") == "skipped", "tree-owner-wait does not run on that push")
    path = longest_path(all_jobs, results, "publish-tree")
    _check(path <= PATH_BUDGET,
           f"push to this commit's tree-commit marker: {path} runner queues (budget {PATH_BUDGET}); "
           "fold a new job into one on the path instead of adding a queue")

    if FAILURES:
        print(f"{len(FAILURES)} failure(s)")
        return 1
    print(f"PASS: a feat-cmux-next push reaches its tree-commit marker in {path} runner queues")
    return 0


if __name__ == "__main__":
    sys.exit(main())
