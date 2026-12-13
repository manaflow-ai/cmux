#!/usr/bin/env python3
"""ci-oops: classify a red CI job and swallow it as an oops (retry, fix, soft-fail), or keep it red.

    oops.py classify --log FILE [--ctx JSON|@FILE]        print the verdict (and its CI_OOPS= line)
    oops.py act --verdict JSON|@FILE [--ctx JSON|@FILE] [--dry-run]
                                                          run the verdict's actor, act_<ACTORS[class]>.py's act(verdict,
                                                          ctx, dry_run), when that file exists, else the outcome is
                                                          "skipped" (no actor yet) or, for a panic, "blocking"
    oops.py replay --runs FILE [--json]                   classify past jobs: FILE is JSON lines, one ctx each (with
                                                          log_tail); prints one verdict per line and the class counts
    oops.py run --repo OWNER/NAME --run-id ID [--attempt N] [--dry-run]
                                                          one run (by hand; the sweep does the same per run): read its
                                                          failed jobs with `gh api`, classify each, act once per class
    oops.py sweep --repo OWNER/NAME [--repo ...] [--state DIR] [--dry-run] ...
                                                          fleet-reconciler-ci-oops.yml's pass: every failed run of the
                                                          last 2 h not judged yet, then the land re-queue (sweep())
    oops.py check-rules                                  every rules/*.json is sound (validate_rules)

Leo, 2026-11-19: "can the compile somehow be able to like not fail itself or whatever? Like, is there a way for us to do
that for like the more minor incidents". Every verdict and outcome prints one `CI_OOPS={json}` line (the ledger part 4
counts) and, under Actions, a row in the job summary. A real red (class c) is logged and stays red: no fix agent is
started from CI (Lawrence, 2026-12-03: "no LLM ever gets called (including evals etc) in CI/CD at ALL"). This tool never fails its own job on an oops: a red job here would
wake someone, and waking no one for an infra red is the point. Rules: rules/*.json (oops_core.py's docstring).
"""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import oops_core as core  # noqa: E402

RULES_DIR = Path(os.environ.get("CI_OOPS_RULES_DIR") or HERE / "rules")


def load_rules(rules_dir: Path = RULES_DIR) -> list[dict]:
    """Every rule of every rules/*.json, in file-name order (a file is a JSON list)."""
    rules: list[dict] = []
    for path in sorted(Path(rules_dir).glob("*.json")):
        data = json.loads(path.read_text())
        if isinstance(data, dict):  # {"_doc": ..., "rules": [...]} is allowed too
            data = data.get("rules") or []
        rules.extend(r for r in data if isinstance(r, dict))
    return rules


def read_json_arg(value: str | None) -> dict:
    if not value:
        return {}
    if value.startswith("@"):
        return json.loads(Path(value[1:]).read_text())
    return json.loads(value)


def now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def emit(record: dict) -> None:
    """The ledger: one CI_OOPS= line on stdout, and a job summary row under Actions."""
    print(core.ledger_line(record), flush=True)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        try:
            with open(summary, "a") as fh:
                fh.write(f"- `{record.get('class')}` `{record.get('rule')}` -> **{record.get('outcome', 'classified')}**"
                         f" {record.get('job') or ''} {record.get('note') or ''}\n")
        except OSError:
            pass


ACTORS = {"infra": "retry", "mechanical": "fixer", "soft": "softfail", "teammate": "teammate"}  # class (or fallthrough) -> act_<name>.py


def load_actor(cls: str, actors_dir: Path = HERE, attr: str = "act"):
    path = Path(actors_dir) / f"act_{ACTORS.get(cls, cls)}.py"
    if not path.is_file():
        return None
    spec = importlib.util.spec_from_file_location(f"ci_oops_act_{cls}", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return getattr(mod, attr, None)


NO_AGENT_NOTE = "no fix agent in CI (no LLM in CI/CD): the red stays for its owner"


def act(verdict: dict, ctx: dict, dry_run: bool, actors_dir: Path = HERE) -> dict:
    """The outcome of VERDICT's actor, never an exception: an actor that raises gives up (and stays red). A real red
    (class c) has no actor: it is logged and stays red (NO_AGENT_NOTE)."""
    cls = verdict.get("class")
    if cls == "panic" or not verdict.get("swallow"):
        return {"outcome": "blocking", "note": "not swallowed: stays red as today"}
    if cls == "real":
        return {"outcome": "skipped", "note": NO_AGENT_NOTE}
    fn = load_actor(cls, actors_dir)
    if fn is None:
        return {"outcome": "skipped", "note": f"no act_{ACTORS.get(cls, cls)}.py yet"}
    try:
        got = fn(verdict, ctx, dry_run)
    except Exception as err:  # an actor's bug must not turn the oops job red
        return {"outcome": "gave_up", "note": f"act_{ACTORS.get(cls, cls)} raised {err.__class__.__name__}: {err}"[:300]}
    return got if isinstance(got, dict) and got.get("outcome") else {"outcome": "gave_up", "note": f"act_{cls} answered {got!r}"[:300]}


def _load_json(path: Path) -> dict:
    try:
        got = json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return {}
    return got if isinstance(got, dict) else {}


def record_for(verdict: dict, ctx: dict, outcome: dict | None = None) -> dict:
    rec = {"v": core.CI_OOPS_VERSION, "repo": ctx.get("repo"), "workflow": ctx.get("workflow"), "job": ctx.get("job"),
           "job_id": ctx.get("job_id"), "run_id": ctx.get("run_id"), "run_attempt": ctx.get("run_attempt"),
           "head_sha": ctx.get("head_sha"), "pr": ctx.get("pr"), "class": verdict.get("class"),
           "rule": verdict.get("rule"), "fixer": verdict.get("fixer"), "swallow": verdict.get("swallow"),
           "evidence": verdict.get("evidence"), "red_at": ctx.get("red_at"), "at": now_iso()}
    if ctx.get("base_red") is True:
        rec["base_red_why"] = ctx.get("base_red_why")  # the evidence a soft.base_red (or a same-red panic) rests on
    if outcome:
        rec.update(outcome)
    return rec


# ---- GitHub reads for `run` (gh api; GH_TOKEN is the caller's) ----

def gh_json(path: str, method: str = "GET", runner=subprocess.run):
    args = ["gh", "api", "-X", method, path]
    got = runner(args, capture_output=True, text=True, timeout=120)
    if got.returncode != 0:
        raise RuntimeError(f"gh api {method} {path}: {(got.stderr or got.stdout).strip()[:300]}")
    return json.loads(got.stdout) if got.stdout.strip() else {}


def gh_text(path: str, runner=subprocess.run) -> str:
    """A job log. A newer gh refuses its colours without --allow-escape-sequences; an older gh does not know the flag
    and says `unknown flag` before its help, so it is asked again without it
    (docs/handbook/gh-refuses-an-escape-coded-body.md)."""
    for args in (["gh", "api", "--allow-escape-sequences", path], ["gh", "api", path]):
        got = runner(args, capture_output=True, text=True, errors="replace", timeout=180)
        if got.returncode == 0 or "unknown flag" not in (got.stderr or ""):
            break
    if got.returncode != 0:
        raise RuntimeError(f"gh api {path}: {(got.stderr or got.stdout).strip()[:300]}")
    return got.stdout


def own_branch(head_ref: str, author: str | None, authors=None) -> bool:
    """A lane PR: its branch is lane/* and its author is an agent login (agent-authors.json), when the list is known."""
    if not str(head_ref or "").startswith("lane/"):
        return False
    if authors is None:
        return True
    return str(author or "").lower() in authors


def our_identities():
    """tools/fleet-reconcilers/our_identities.py (leo-workspace's, byte for byte): the one list of who is us, loaded by
    its path under its own name, so no same-named module here shadows it."""
    path = HERE.parent / "fleet-reconcilers" / "our_identities.py"
    spec = importlib.util.spec_from_file_location("ci_oops_our_identities", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def load_authors():
    """The agent author logins (our_identities.agent_logins: leo-workspace machines/agent-authors.json, or the copy
    OUR_IDENTITIES_MACHINES names in Actions), or None when there is no such file to read."""
    ids = our_identities()
    if "AGENT_AUTHORS" not in os.environ and not ids.AGENT_AUTHORS.is_file():
        return None
    return ids.agent_logins()


BASE_RED_STATE = os.environ.get("CI_OOPS_BASE_RED_STATE")  # a pulled reconciler-state/base-red-watch folder


def base_reds(state_dir=None) -> dict | None:
    """base-red-watch's current.json `base` ({`workflow / job` or `workflow / job › check`: {"sha", "url", "steps"}}),
    what is red on cmux's base right now, or None when it is not here (then every ctx's base_red is None: unknown)."""
    folder = state_dir or BASE_RED_STATE
    if not folder:
        return None
    try:
        got = json.loads((Path(folder) / "current.json").read_text()).get("base")
    except (OSError, ValueError, AttributeError):
        return None
    return got if isinstance(got, dict) else None


# Repositories base-red-watch does not read: their base red is main's own newest finished push run of the same workflow
# (base_run_red). cmuxterm-hq's lane PRs share main's reds (polling-guard, Skills docs, 2026-11-23: hq#20371), and
# without this every one of them read as the PR's own red and went to a fix agent.
BASE_RUN_REPOS = ("manaflow-ai/cmuxterm-hq",)
# main's runs of one workflow read in one call (GitHub's most); cancelled (superseded) and skipped ones are passed over.
# 100, not 30: main's Polling guard runs are cancelled by the next push nearly every time (29 of its 30 newest on
# 2026-11-23 07:30Z), so 30 often held no finished run and its red read unknown, then went to fix agents.
BASE_RUN_PAGE = 100


def base_run_red(ctx: dict, get_json, cache: dict | None = None) -> tuple[bool | None, str]:
    """(base_red, why) for CTX from main's newest push run of the same workflow that passed or failed: True when that
    run's job of the same name failed, False when the run or that job passed, None when unknown (no such run or job in
    the last BASE_RUN_PAGE, an unreadable answer, a run of main itself, a base other than main). One runs call per
    workflow a pass (CACHE), one jobs call more when main's run is red."""
    repo, wid = ctx.get("repo"), ctx.get("workflow_id")
    if not wid or ctx.get("base_ref") not in (None, "main") or ctx.get("head_ref") in (None, "main"):
        return None, ""
    cache = {} if cache is None else cache
    key = (repo, wid)
    if key not in cache:
        try:
            runs = get_json(f"repos/{repo}/actions/workflows/{wid}/runs?branch=main&event=push&status=completed"
                            f"&per_page={BASE_RUN_PAGE}").get("workflow_runs") or []
            run = next((r for r in runs if r.get("conclusion") in ("success", "failure")), None)
            jobs = []
            if run and run.get("conclusion") == "failure":
                jobs = get_json(f"repos/{repo}/actions/runs/{run['id']}/attempts/{run.get('run_attempt') or 1}"
                                f"/jobs?per_page=100").get("jobs") or []
        except Exception:  # noqa: BLE001  unknown, never a guess
            run, jobs = None, []
        cache[key] = (run, jobs)
    run, jobs = cache[key]
    if not run:
        return None, ""
    if run.get("conclusion") == "success":
        return False, ""
    job = next((j for j in jobs if j.get("name") == ctx.get("job")), None)
    if job is None:
        return None, ""
    if job.get("conclusion") != "failure":
        return False, ""
    return True, (f"{ctx.get('workflow')} / {ctx.get('job')} red on base {str(run.get('head_sha') or '')[:10]} "
                  f"{run.get('html_url') or ''}").strip()


def base_red_of(ctx: dict, base: dict | None, get_json=None, cache: dict | None = None) -> tuple[bool | None, str]:
    """(base_red, why) for CTX: True when the base's newest run of its `workflow / job` is red, False when base-red-watch
    names no such red, None when there is no evidence or the PR's base is not the one base-red-watch reads (main).
    A BASE_RUN_REPOS repository is judged from main's own runs instead (base_run_red), when GET_JSON is given."""
    if ctx.get("repo") in BASE_RUN_REPOS:
        return base_run_red(ctx, get_json, cache) if get_json else (None, "")
    if base is None or ctx.get("repo") != "manaflow-ai/cmux" or ctx.get("base_ref") not in (None, "main"):
        return None, ""
    key = f"{ctx.get('workflow')} / {ctx.get('job')}"
    hit = base.get(key) or next((v for k, v in base.items() if k.startswith(key + " › ")), None)
    if not hit:
        return False, ""
    return True, f"{key} red on base {str(hit.get('sha') or '')[:10]} {hit.get('url') or ''}".strip()


class _Reads:
    """act_softfail's Io shape (get(path, raw)) over a caller's GET_JSON and GET_TEXT (tests, `run` by hand)."""

    def __init__(self, get_json, get_text):
        self.get_json, self.get_text = get_json, get_text

    def get(self, path: str, raw: bool = False):
        return self.get_text(path) if raw else self.get_json(path)


_UNREAD = object()


class SoftFacts:
    """What class d (soft) reads on a red, once a sweep: the base's required contexts per (repo, base)
    (act_softfail.required_contexts: its rulesets plus branch protection) and tap_flakes' tap-tests.json
    (act_softfail.HEALTH), so oops_core.classify can say soft.not_required and soft.flaky (hq#14474 built both, but
    every ctx had `required` None and no `flaky`, so neither fired). An unreadable read is kept and not retried this
    sweep: `required` stays None (unknown: no soft verdict, no merge block), `flaky` False. READS counts the reads."""

    def __init__(self, io=None):
        self._io = io
        self.required: dict[tuple, set | None] = {}
        self.snapshot = _UNREAD
        self.reads = {"required": 0, "flakes": 0}

    @classmethod
    def for_reads(cls, get_json, get_text) -> "SoftFacts":
        # tap-tests.json is ~5 MB: the contents API sends it only raw, which act_softfail's own Io asks for
        return cls(None if get_json is gh_json else _Reads(get_json, get_text))

    @staticmethod
    def softfail():
        import act_softfail  # noqa: PLC0415  (HERE is on sys.path)
        return act_softfail

    def io(self):
        if self._io is None:
            self._io = self.softfail().Io()
        return self._io

    def required_of(self, ctx: dict) -> bool | None:
        repo, base = ctx.get("repo"), ctx.get("base_ref")
        if not repo or not base or not ctx.get("job"):
            return None  # no PR base (a push run): nothing requires or excuses it
        key = (repo, base)
        if key not in self.required:
            self.reads["required"] += 1
            try:
                self.required[key] = self.softfail().required_contexts(repo, base, self.io())
            except Exception:  # noqa: BLE001  unknown, never a guess
                self.required[key] = None
        contexts = self.required[key]
        return None if contexts is None else self.softfail().job_required(ctx["job"], contexts)

    def flaky_of(self, ctx: dict) -> bool:
        sf = self.softfail()
        if not sf.failing_tests(ctx.get("log_tail") or ""):
            return False  # a red no test line names is never flaky: no read
        if self.snapshot is _UNREAD:
            self.reads["flakes"] += 1
            try:
                self.snapshot = sf.read_json_file(self.io(), sf.HEALTH)
            except Exception:  # noqa: BLE001
                self.snapshot = None
        if not self.snapshot:
            return False
        got = sf.soft_reason({**ctx, "required": True}, self.snapshot)
        return bool(got and got.get("why") == "flaky")


def no_failed_step(job: dict) -> bool:
    """A failed job no step of which failed: its runner was lost or shut down mid-step (the step is left in_progress
    or cancelled, "Complete runner" pending), or it was refused before it started. RUNNER_LOST_WHY."""
    return job.get("conclusion") == "failure" and not any(
        (s or {}).get("conclusion") == "failure" for s in job.get("steps") or [])


def run_contexts(repo: str, run_id: int, attempt: int | None = None, get_json=gh_json, get_text=gh_text,
                 facts: SoftFacts | None = None) -> tuple[dict, list[dict]]:
    """The run and one ctx per failed job of ATTEMPT (default the run's latest), each with its log's tail."""
    run = get_json(f"repos/{repo}/actions/runs/{run_id}")
    attempt = attempt or run.get("run_attempt") or 1
    jobs = get_json(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100").get("jobs") or []
    prs = run.get("pull_requests") or []
    pr = prs[0] if prs else {}
    authors = load_authors()
    base = base_reds()
    main_runs: dict = {}
    author = (run.get("actor") or {}).get("login")
    facts = SoftFacts.for_reads(get_json, get_text) if facts is None else facts
    out = []
    for job in jobs:
        if job.get("conclusion") != "failure":
            continue
        unread = False
        try:
            log = get_text(f"repos/{repo}/actions/jobs/{job['id']}/logs")
        except RuntimeError as err:
            log, unread = f"ci-oops: job log unreadable: {err}", True
        if not job.get("steps") or not job.get("runner_name") or unread or no_failed_step(job):
            # A job refused before it started has no log; GitHub says why in its check run's annotation ("The job was
            # not started because recent account payments have failed ..."). One read, only for such a job.
            # RUNNER_LOST_WHY: a job whose runner died mid-step (cmux 141592943938 on cmux-oneshot-w2a-0205-7a2c,
            # 141556230862 on a pool runner, 2026-11-30) has steps and a runner_name, no failed step and no log: GitHub
            # keeps none, and says "The self-hosted runner lost communication with the server" only in the
            # annotation. Without that read infra.runner_lost never matched it, and it stayed red for hours.
            try:
                notes = get_json(f"repos/{repo}/check-runs/{job['id']}/annotations")
                log += "\n" + "\n".join(str(n.get("message") or "") for n in notes if isinstance(n, dict))
            except Exception:  # noqa: BLE001  the steps alone still say no step ran
                pass
        ctx = {"repo": repo, "workflow": run.get("name"), "workflow_path": run.get("path"),
               "workflow_id": run.get("workflow_id"), "job": job.get("name"),
               "job_id": job.get("id"), "run_id": run_id, "run_attempt": attempt, "head_sha": run.get("head_sha"),
               "head_ref": run.get("head_branch"), "base_ref": ((pr.get("base") or {}).get("ref")),
               "event": run.get("event"), "pr": pr.get("number"), "pr_author": author,
               "own_branch": own_branch(run.get("head_branch"), author, authors), "required": None,
               "runner_name": job.get("runner_name"), "labels": job.get("labels") or [],
               "steps": [{"name": s.get("name"), "conclusion": s.get("conclusion"), "number": s.get("number")}
                         for s in job.get("steps") or []],
               "red_at": job.get("completed_at"), "log_tail": "\n".join(log.splitlines()[-core.LOG_TAIL_LINES:])}
        # main's runs are read only for a lane PR's red: anything else is no class c's whatever the base says
        ctx["base_red"], ctx["base_red_why"] = base_red_of(ctx, base, get_json if ctx["own_branch"] else None, main_runs)
        ctx["required"] = facts.required_of(ctx)
        ctx["flaky"] = facts.flaky_of(ctx) if ctx["required"] is not False else False
        out.append(ctx)
    return run, out


FAILURE_LINE = re.compile(r"##\[error\]|\berror\b|\bfail(?:ed|ure)?\b|panicked|assert", re.I)
RUNNER_TAIL = re.compile(r"Process completed with exit code|^Cleaning up orphan processes|^Post job cleanup|"
                         r"^##\[(?:group|endgroup)\]|^Run '/(?:opt/)?[\w./-]*\.sh'|^shell: ", re.I)


def quote_failure(verdict: dict, ctx: dict) -> dict:
    """A real.own_branch verdict (no rule named the red) with, as its evidence, the line a fix agent's brief should
    quote: the last line that reads as a failure and is not the runner's epilogue (exit code, cleanup, a post-job
    hook), else the last non-epilogue line. The core quotes the log's last line, which handed every agent started
    2026-11-24 "Cleaning up orphan processes" (hq run 45343887570). Done here, not in the vendored core block."""
    if verdict.get("rule") != "real.own_branch":
        return verdict
    kept = [ln.strip() for ln in core.log_lines(ctx.get("log_tail")) if ln.strip() and not RUNNER_TAIL.search(ln.strip())]
    hit = next((ln for ln in reversed(kept) if FAILURE_LINE.search(ln)), None)
    return {**verdict, "evidence": (hit or (kept[-1] if kept else verdict.get("evidence") or ""))[:core.EVIDENCE_MAX]}


def excuse_base_red(verdict: dict, ctx: dict) -> dict:
    """A real red that the base has too (ctx base_red True: the same `workflow / job` red on main's newest run) is the
    base's red, not the PR's: class soft (d, `soft.base_red`), never a fix agent sent to repair main from every lane PR.
    Panics (a base that does not compile) keep their class."""
    if verdict.get("class") != "real" or ctx.get("base_red") is not True:
        return verdict
    return core.verdict("soft", "soft.base_red", verdict.get("evidence") or "", None,
                        f"the base's red, not this PR's: {ctx.get('base_red_why') or 'the same job is red on main'}")


def act_on_run(repo: str, run_id: int, attempt: int | None, dry_run: bool, rules=None, get_json=gh_json,
               get_text=gh_text, actors_dir: Path = HERE, facts: SoftFacts | None = None) -> list[dict]:
    """Classify every failed job of the run, then act once per class: the actor gets the first job's verdict and a ctx
    with `class_jobs` (every job id of that class) and `all_failed` (whether that class is every failed job)."""
    rules = load_rules() if rules is None else rules
    run, ctxs = run_contexts(repo, run_id, attempt, get_json, get_text, facts)
    verdicts = [(excuse_base_red(quote_failure(core.classify(c, rules), c), c), c) for c in ctxs]
    records = []
    for v, c in verdicts:
        rec = record_for(v, c, {"outcome": "classified"})
        emit(rec)
        records.append(rec)
    done = set()
    for v, c in verdicts:
        cls = v["class"]
        if cls in done:
            continue
        done.add(cls)
        same = [cc for vv, cc in verdicts if vv["class"] == cls]
        ctx = {**c, "class_jobs": [cc["job_id"] for cc in same], "class_job_names": [cc["job"] for cc in same],
               "all_failed": len(same) == len(verdicts), "run": {k: run.get(k) for k in ("status", "conclusion", "run_attempt", "head_sha", "event", "name", "path")}}
        outcome = act(v, ctx, dry_run, actors_dir)
        rec = record_for(v, ctx, outcome)
        rec["jobs"] = ctx["class_job_names"]
        emit(rec)
        records.append(rec)
        if outcome.get("fallthrough") == "real" and cls != "real":
            # An actor that could not swallow it (a fixer that did not fix): logged as a real red that stays red (1c).
            real = excuse_base_red(dict(v, **{"class": "real", "rule": f"{v.get('rule')}>real",
                                              "swallow": core.SWALLOW["real"]}), ctx)
            got = act(real, ctx, dry_run, actors_dir)
            rec = record_for(real, ctx, got)
            rec["jobs"] = ctx["class_job_names"]
            emit(rec)
            records.append(rec)
        elif outcome.get("fallthrough") == "teammate":
            # A fix for a teammate's PR (core-team.json) is never pushed: act_teammate (part 2) hands it over as
            # suggestions or a PR onto their branch. The fixer's outcome carries the unified diff as "patch".
            fn = load_actor("teammate", actors_dir)
            handed = dict(v, patch=outcome.get("patch") or v.get("patch"))
            if fn is None:
                got = {"outcome": "skipped", "note": "no act_teammate.py yet"}
            else:
                try:
                    got = fn(handed, ctx, dry_run)
                except Exception as err:  # noqa: BLE001  never a red job
                    got = {"outcome": "gave_up", "note": f"act_teammate raised {err.__class__.__name__}: {err}"[:300]}
            rec = record_for(dict(v, rule=f"{v.get('rule')}>teammate"), ctx, got)
            rec["jobs"] = ctx["class_job_names"]
            emit(rec)
            records.append(rec)
    if not ctxs:
        emit({"v": core.CI_OOPS_VERSION, "repo": repo, "run_id": run_id, "outcome": "skipped",
              "note": "no failed job in this attempt", "at": now_iso()})
    return records


SOFT_TITLE = "warnings (soft)"  # 0b's annotation title on a green job whose warnings it let pass (cmux#47358)


def soft_contexts(repo: str, run: dict, get_json=gh_json) -> list[dict]:
    """One ctx per job of a green PR RUN with a SOFT_TITLE annotation: the head's check runs (one call), then the
    annotations of only those with any (annotations_count). Each ctx carries the annotation's text as its log and the
    CI_OOPS fields 0b printed (rule, fixer) when its message holds the CI_OOPS= line."""
    sha = run.get("head_sha")
    checks = get_json(f"repos/{repo}/commits/{sha}/check-runs?per_page=100&filter=latest").get("check_runs") or []
    out = []
    for check in checks:
        if not ((check.get("output") or {}).get("annotations_count") or 0):
            continue
        notes = [n for n in get_json(f"repos/{repo}/check-runs/{check['id']}/annotations") or []
                 if isinstance(n, dict) and str(n.get("title") or "").startswith(SOFT_TITLE)]
        if not notes:
            continue
        text = "\n".join(str(n.get("message") or "") for n in notes)
        marked = core.log_lines(text)
        fields = {}
        for line in marked:
            if line.startswith("CI_OOPS="):
                try:
                    fields = json.loads(line.split("=", 1)[1])
                except ValueError:
                    pass
        prs = run.get("pull_requests") or []
        out.append({"repo": repo, "workflow": run.get("name"), "job": check.get("name"), "job_id": check.get("id"),
                    "run_id": run.get("id"), "run_attempt": run.get("run_attempt"), "head_sha": sha,
                    "head_ref": run.get("head_branch"), "pr": (prs[0] if prs else {}).get("number"),
                    "own_branch": own_branch(run.get("head_branch"), (run.get("actor") or {}).get("login"), load_authors()),
                    "required": None, "green": True, "log_tail": text,
                    "soft": {"rule": fields.get("rule") or "soft.warnings_as_errors", "fixer": fields.get("fixer")}})
    return out


def soft_sweep(repo: str, seen: dict, since: str, max_runs: int, dry_run: bool, get_json=gh_json, now=None,
               actors_dir: Path = HERE) -> int:
    """Green PR runs since SINCE with 0b's soft-warning annotations: each job's warning goes to the soft class's
    actor (act_softfail; its fixer, when 0b named one, is in the verdict for act_fixer to take). Marked in SEEN as
    `soft:RUN:ATTEMPT`. One list call, one check-runs call per new run, annotation reads only where any exist."""
    now = now or dt.datetime.now(dt.timezone.utc)
    runs = get_json(f"repos/{repo}/actions/runs?status=success&event=pull_request&per_page=50&created=%3E%3D{since}"
                    ).get("workflow_runs") or []
    done = 0
    for run in sorted(runs, key=lambda r: r.get("updated_at") or "")[:max_runs * 4]:
        key = f"soft:{run.get('id')}:{run.get('run_attempt') or 1}"
        if key in seen or done >= max_runs:
            continue
        seen[key] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
        try:
            ctxs = soft_contexts(repo, run, get_json)
        except Exception as err:  # noqa: BLE001
            emit({"v": core.CI_OOPS_VERSION, "repo": repo, "run_id": run.get("id"), "outcome": "skipped",
                  "note": f"soft unread: {err.__class__.__name__}: {err}"[:300], "at": now_iso()})
            continue
        done += 1
        for ctx in ctxs:
            v = core.verdict("soft", ctx["soft"]["rule"], core.log_lines(ctx["log_tail"])[-1][:core.EVIDENCE_MAX]
                             if ctx["log_tail"] else "", ctx["soft"]["fixer"], "warnings a green job let pass (0b)")
            outcome = act(v, {**ctx, "class_jobs": [ctx["job_id"]], "all_failed": False}, dry_run, actors_dir)
            emit(record_for(v, ctx, outcome))
    return done


SWEEP_SEEN_KEEP_H = 48
LANDED_NAME = "landed.json"  # "repo#pr|run id" -> when its land notice went out (or its PR was already merged)
LANDED_KEEP_DAYS = 14
OUTBOX_SOURCE = "ci-oops"  # tools/fleet-reconcilers/outbox_relay.py SOURCES delivers its tells


def requeue_lands(repo: str, retried: dict, state_dir, get_json=gh_json, now=None) -> list[str]:
    """For each PR whose infra red this sweep re-ran (RETRIED, kept on the state branch): once that re-run attempt is
    green at the same head, one `tell` in the outbox (the relay delivers it to the coordinator) asking to re-queue its
    land, since merge_hold stopped it as own_red (hq#14387, hq#14433, 2026-11-19); the entry is then dropped. A re-run
    that went red again, or a PR whose head moved, is dropped too. Unreadable: kept for the next pass."""
    done = []
    now = now or dt.datetime.now(dt.timezone.utc)
    stamp = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    landed_path = Path(state_dir) / LANDED_NAME if state_dir else None
    sent = _load_json(landed_path) if landed_path else {}
    keep = (now - dt.timedelta(days=LANDED_KEEP_DAYS)).strftime("%Y-%m-%dT%H:%M:%SZ")
    sent = {k: v for k, v in sent.items() if str(v) >= keep}
    for key in sorted(k for k in retried if k.startswith(repo + "#")):
        entry = retried[key]
        try:
            run = get_json(f"repos/{repo}/actions/runs/{entry['run']}")
        except Exception:  # noqa: BLE001
            continue
        if run.get("status") != "completed" or int(run.get("run_attempt") or 1) < int(entry.get("attempt") or 2):
            continue
        retried.pop(key)
        if run.get("conclusion") != "success" or (entry.get("head") and run.get("head_sha") != entry["head"]):
            continue
        sent_key = f"{key}|{entry['run']}"
        if sent_key in sent:  # one notice per (PR, run id): the same green re-run is never told twice
            continue
        try:  # a land already done is handled: a merged or closed PR needs no re-queue
            pr = get_json(f"repos/{repo}/pulls/{key.split('#', 1)[1]}")
            if pr.get("merged") or pr.get("merged_at") or pr.get("state") == "closed":
                sent[sent_key] = stamp
                continue
        except Exception:  # noqa: BLE001  unreadable: tell once rather than never
            pass
        sent[sent_key] = stamp
        text = (f"ci-oops: {key} run {entry['run']} went green on re-run after an infra red ({entry.get('rule')}); "
                f"re-queue its land: glaeda-gh land {key}")
        print("CI_OOPS_LAND=" + json.dumps({"pr": key, "run": entry["run"], "head": entry.get("head")}), flush=True)
        if state_dir:
            sys.path.insert(0, str(HERE.parent / "fleet-reconcilers"))
            try:
                import outbox  # noqa: PLC0415
                outbox.tell(Path(state_dir).parent, OUTBOX_SOURCE, text, now)
            except Exception as err:  # noqa: BLE001  the CI_OOPS_LAND line still says it
                print(f"::warning::ci-oops outbox: {err.__class__.__name__}: {err}"[:300], flush=True)
        done.append(key)
    if landed_path:
        try:
            landed_path.parent.mkdir(parents=True, exist_ok=True)
            landed_path.write_text(json.dumps(sent, indent=1, sort_keys=True) + "\n")
        except OSError as err:  # noqa: BLE001
            print(f"::warning::ci-oops landed.json: {err}"[:300], flush=True)
    return done


EMPTY_RUNS_PER_CAP = 3  # EMPTY_RUNS_WHY (sweep)


def sweep(repo: str, state_dir: Path | None, since_min: int, settle_min: int, max_runs: int, dry_run: bool,
          skip_workflows=(), get_json=gh_json, get_text=gh_text, now=None, actors_dir: Path = HERE,
          soft_runs: int = 0, facts: SoftFacts | None = None, lost_scan: int = 0) -> dict:
    """The reconciler's pass: every failed run of REPO created in the last SINCE_MIN minutes, finished at least
    SETTLE_MIN ago (its jobs' logs are whole by then; act_retry caps the attempts itself), whose
    workflow is not in SKIP_WORKFLOWS, and whose run_id:attempt is not in STATE_DIR/seen.json, is run through
    act_on_run, push runs then oldest first, at most MAX_RUNS a pass. Two list calls (every failed run, then the failed push runs the
    first page missed: PUSH_LIST_WHY), then the per-run reads act_on_run makes."""
    import act_retry  # noqa: PLC0415  (the cap lives with the actor)
    now = now or dt.datetime.now(dt.timezone.utc)
    seen_path = Path(state_dir) / "seen.json" if state_dir else None
    seen = {}
    if seen_path and seen_path.is_file():
        try:
            seen = json.loads(seen_path.read_text())
        except ValueError:
            seen = {}
    cutoff = now - dt.timedelta(hours=SWEEP_SEEN_KEEP_H)
    seen = {k: v for k, v in seen.items() if str(v) >= cutoff.strftime("%Y-%m-%dT%H:%M:%SZ")}
    retried_path = Path(state_dir) / "retried.json" if state_dir else Path("/nonexistent/retried.json")
    try:
        retried = json.loads(retried_path.read_text()) if retried_path.is_file() else {}
    except ValueError:
        retried = {}
    retried = {k: v for k, v in retried.items() if isinstance(v, dict) and str(v.get("at")) >= cutoff.strftime("%Y-%m-%dT%H:%M:%SZ")}
    since = (now - dt.timedelta(minutes=since_min)).strftime("%Y-%m-%dT%H:%M:%SZ")
    runs = get_json(f"repos/{repo}/actions/runs?status=failure&per_page=100&created=%3E%3D{since}").get("workflow_runs") or []
    # PUSH_LIST_WHY: that one page is the newest 100 failed runs by creation, about 15 minutes of cmux's reds (1,162
    # failed runs created 02:40-04:42Z on 2026-11-27; the page then spanned 04:27-04:41Z), so a run that took longer
    # than that to fail was never listed and never re-run. cmux backend.yml push run 45939025757 (the cloud deploy,
    # created 04:16:59Z) lost both runners of its spot pool VM to a preemption at 04:28:08Z ("The runner has received a
    # shutdown signal" on both within 50 ms) and stayed red at attempt 1, though runner_pool.py and pool_capacity.py
    # count on ci-oops re-running exactly that (infra.runner_shutdown). Failed push runs (base branches: deploys and
    # base suites) are about 40 an hour, so a second page lists every one of them across SINCE_MIN.
    have = {r.get("id") for r in runs}
    runs += [r for r in get_json(f"repos/{repo}/actions/runs?status=failure&event=push&per_page=100"
                                  f"&created=%3E%3D{since}").get("workflow_runs") or [] if r.get("id") not in have]
    skip = {s.lower() for s in skip_workflows}
    picked, why_not = [], {"seen": 0, "settling": 0, "skipped_workflow": 0, "protected": 0, "schedule": 0}
    # PUSH_FIRST_WHY: MAX_RUNS a pass, oldest first, left base reds behind PR reds: the 10:23Z pass on 2026-11-28
    # picked 101 cmux runs and acted on 12 (89 deferred), so cmux-tui artifacts push run 46132247802 (the NEXT
    # nightly's tree for its commit; both its Mac and daemon-test runners got "The runner has received a shutdown
    # signal" at 10:15Z) aged out of SINCE_MIN at attempt 1 and the nightly fell back to an older tree. Push runs (base
    # branches: deploys, base suites, nightly trees, about 40 an hour) go first; a PR's next push re-runs it anyway.
    for run in sorted(runs, key=lambda r: (r.get("event") != "push", r.get("updated_at") or "")):
        key = f"{run.get('id')}:{run.get('run_attempt') or 1}"
        name = str(run.get("name") or "")
        if key in seen:
            why_not["seen"] += 1
        elif run.get("event") == "schedule":  # its next tick runs it again anyway
            why_not["schedule"] += 1
        elif name.lower() in skip:
            why_not["skipped_workflow"] += 1
        elif act_retry.PROTECTED.search(f"{name} {run.get('path') or ''}"):
            why_not["protected"] += 1
        elif (run.get("updated_at") or "") > (now - dt.timedelta(minutes=settle_min)).strftime("%Y-%m-%dT%H:%M:%SZ"):
            why_not["settling"] += 1
        else:
            picked.append(run)
    acted = []
    # one required read per base, one tap-tests.json read, a pass (main shares FACTS across the pass's repos)
    facts = SoftFacts.for_reads(get_json, get_text) if facts is None else facts
    # LOST_FIRST_WHY: MAX_RUNS a pass left a lost runner's red behind 25-117 deferred runs a pass (cmux, 2026-11-29/30),
    # so ci-oops, which has infra.runner_lost, re-ran none of the 5 lost-runner reds of that day; a person or
    # ci-watch did, 30 min to 5 h later (141390965425 spec checks on a pool runner: 15:23Z red, 20:40Z green). Past the cap,
    # up to LOST_SCAN deferred runs a pass have their job list read (one read each, once per run attempt:
    # seen "scan:" keys); a run with a failed job no step of which failed is acted on now, ahead of the cap. Its
    # verdict is still the rules': act_retry re-runs only that job (class_jobs) when another job of the run is real.
    jobs_read: dict = {}

    def get_cached(path):  # the scan's job list is the one act_on_run reads next
        return jobs_read.pop(path) if path in jobs_read else get_json(path)

    first, lost = picked[:max_runs], []
    for run in picked[max_runs:]:
        if lost_scan <= 0:
            break
        key = f"{run['id']}:{run.get('run_attempt') or 1}"
        if f"scan:{key}" in seen:
            continue
        lost_scan -= 1
        path = f"repos/{repo}/actions/runs/{run['id']}/attempts/{run.get('run_attempt') or 1}/jobs?per_page=100"
        try:
            got = get_json(path)
        except Exception:  # noqa: BLE001  unread: the cap reaches it in time, or the next pass scans it again
            continue
        if any(no_failed_step(j) for j in got.get("jobs") or []):
            jobs_read[path] = got
            lost.append(run)
        else:
            seen[f"scan:{key}"] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
    why_not["lost_first"] = len(lost)
    # EMPTY_RUNS_WHY: a listed failed run whose attempt has no failed job (a re-run under way, a cancelled or superseded
    # attempt) was one of MAX_RUNS a pass though nothing is acted on, so a pass of such runs left the real reds
    # deferred. hq, 2026-12-11 01:04Z: 12 such runs filled the cap (125 picked, 112 deferred), so Shell syntax lint run
    # 48676194649 (hq#54132, "no machine took the job within 600 s ... re-run as infra", red at 00:16Z) was never
    # re-run by ci-oops; ci-watch re-ran it at 01:39Z. Such runs no longer fill the cap: the next picked run takes the
    # slot, at most EMPTY_RUNS_PER_CAP x MAX_RUNS of them a pass (each costs its run and jobs reads).
    extra = [r for r in picked[max_runs:] if r not in lost]
    empty_left, filled, n_first = EMPTY_RUNS_PER_CAP * max_runs, 0, len(first)
    queue = first + lost
    done = 0
    while done < len(queue) or (extra and filled < max_runs and empty_left > 0):
        if done >= len(queue):
            queue.append(extra.pop(0))
        run, in_cap = queue[done], done < n_first or done >= n_first + len(lost)
        done += 1
        key = f"{run['id']}:{run.get('run_attempt') or 1}"
        try:
            recs = act_on_run(repo, int(run["id"]), int(run.get("run_attempt") or 1), dry_run, None, get_cached,
                              get_text, actors_dir, facts)
            acted.append({"run": run["id"], "outcomes": sorted({r.get("outcome") for r in recs})})
        except Exception as err:  # one unreadable run never ends the pass
            emit({"v": core.CI_OOPS_VERSION, "repo": repo, "run_id": run["id"], "outcome": "skipped",
                  "note": f"unread: {err.__class__.__name__}: {err}"[:300], "at": now_iso()})
            recs = []
        if in_cap:
            if recs:
                filled += 1
            else:
                empty_left -= 1
        if any(r.get("pending") for r in recs):  # an actor asked for this red again next pass (act_fixer: busy)
            why_not.setdefault("pending", 0)
            why_not["pending"] += 1
            continue
        seen[key] = now.strftime("%Y-%m-%dT%H:%M:%SZ")
        for rec in recs:
            if rec.get("outcome") == "retried" and rec.get("pr") and not rec.get("dry_run"):
                retried[f"{repo}#{rec['pr']}"] = {"run": rec.get("run_id"), "attempt": int(rec.get("run_attempt") or 1) + 1,
                                                  "head": rec.get("head_sha"), "rule": rec.get("rule"),
                                                  "at": now.strftime("%Y-%m-%dT%H:%M:%SZ")}
    landed = requeue_lands(repo, retried, state_dir, get_json, now)
    soft = 0
    if soft_runs:
        try:
            soft = soft_sweep(repo, seen, since, soft_runs, dry_run, get_json, now, actors_dir)
        except Exception as err:  # noqa: BLE001  the listing failed: the next pass reads it again
            print(f"::warning::ci-oops soft sweep {repo}: {err.__class__.__name__}: {err}"[:300], flush=True)
    if seen_path:
        seen_path.parent.mkdir(parents=True, exist_ok=True)
        seen_path.write_text(json.dumps(seen, indent=1, sort_keys=True) + "\n")
        retried_path.write_text(json.dumps(retried, indent=1, sort_keys=True) + "\n")
    summary = {"repo": repo, "listed": len(runs), "picked": len(picked), "acted": len(acted),
               "deferred": max(0, len(picked) - len(queue)), "left": why_not, "lands_requeued": landed, "soft_runs": soft,
               "soft_reads": facts.reads}
    print("CI_OOPS_SWEEP=" + json.dumps(summary, sort_keys=True), flush=True)
    return summary


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("classify")
    p.add_argument("--log")
    p.add_argument("--ctx")
    p = sub.add_parser("act")
    p.add_argument("--verdict", required=True)
    p.add_argument("--ctx")
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("replay")
    p.add_argument("--runs", required=True)
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("run")
    p.add_argument("--repo", required=True)
    p.add_argument("--run-id", type=int, required=True)
    p.add_argument("--attempt", type=int)
    p.add_argument("--dry-run", action="store_true")
    p = sub.add_parser("sweep")
    p.add_argument("--repo", action="append", required=True)
    p.add_argument("--state")
    p.add_argument("--since-min", type=int, default=120)
    p.add_argument("--settle-min", type=int, default=5)
    p.add_argument("--max-runs", type=int, default=12)
    p.add_argument("--skip-workflow", action="append", default=[])
    p.add_argument("--lost-scan", type=int, default=60,
                   help="deferred runs past --max-runs a pass reads the jobs of, to act on a lost runner's red now")
    p.add_argument("--soft-runs", type=int, default=0, help="green PR runs a pass reads for soft warnings (0b)")
    p.add_argument("--dry-run", action="store_true")
    sub.add_parser("check-rules")
    a = ap.parse_args(argv)

    if a.cmd == "sweep":
        facts = SoftFacts()
        for repo in a.repo:
            try:
                sweep(repo, Path(a.state) / repo.replace("/", "__") if a.state else None, a.since_min, a.settle_min,
                      a.max_runs, a.dry_run, a.skip_workflow, soft_runs=a.soft_runs,
                      facts=facts, lost_scan=a.lost_scan)
            except Exception as err:  # an unreadable listing: logged, never red; the next pass reads it again
                print(f"::warning::ci-oops sweep {repo}: {err.__class__.__name__}: {err}"[:400], flush=True)
        return 0

    if a.cmd == "check-rules":
        problems = core.validate_rules(load_rules())
        for line in problems:
            print(line)
        print(f"{len(load_rules())} rules, {len(problems)} problems")
        return 1 if problems else 0
    if a.cmd == "classify":
        ctx = read_json_arg(a.ctx)
        if a.log:
            ctx["log_tail"] = Path(a.log).read_text(errors="replace")
        v = core.classify(ctx, load_rules())
        print(json.dumps(v))
        emit(record_for(v, ctx, {"outcome": "classified"}))
        return 0
    if a.cmd == "act":
        v, ctx = read_json_arg(a.verdict), read_json_arg(a.ctx)
        outcome = act(v, ctx, a.dry_run)
        emit(record_for(v, ctx, outcome))
        return 0
    if a.cmd == "replay":
        rules, counts = load_rules(), {}
        for line in Path(a.runs).read_text().splitlines():
            if not line.strip():
                continue
            ctx = json.loads(line)
            v = core.classify(ctx, rules)
            counts[v["class"]] = counts.get(v["class"], 0) + 1
            row = {"run_id": ctx.get("run_id"), "job": ctx.get("job"), **v}
            print(json.dumps(row) if a.json else f"{v['class']:<10} {v['rule']:<28} {ctx.get('run_id')} {ctx.get('job')}: {v['evidence'][:100]}")
        print(json.dumps({"counts": counts}))
        return 0
    if a.cmd == "run":
        try:
            act_on_run(a.repo, a.run_id, a.attempt, a.dry_run)
        except Exception as err:  # unreadable run: logged, never red (the sweep picks it up again)
            emit({"v": core.CI_OOPS_VERSION, "repo": a.repo, "run_id": a.run_id, "outcome": "skipped",
                  "note": f"unread: {err.__class__.__name__}: {err}"[:300], "at": now_iso()})
        return 0
    return 2


if __name__ == "__main__":
    # Under the cmux-bot pool's floor this pass spends nothing and keeps its last state (app_budget.PASSES).
    sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "fleet-reconcilers"))
    try:
        import app_budget  # noqa: E402
    except ImportError:  # a checkout without it runs the pass as before
        app_budget = None
    if app_budget and app_budget.skip_pass("ci-oops", sys.argv[1:]):
        sys.exit(0)
    sys.exit(main())
