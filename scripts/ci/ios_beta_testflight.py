#!/usr/bin/env python3
"""cmux β's release candidates: who may cut or promote one, its version and build number, its What to Test
note, the team's group, and the promotion of a tested build to the public.

cmux β is the public TestFlight beta of cmux-next's iPhone app: App Store Connect app 6843544087 "cmux β",
bundle com.cmux.app.beta, built with project.yml's Beta configuration (the AppStore configuration's feature
set and backend under its own identity). Two dispatch-only workflows, never run on push, on a schedule or after
another workflow (Aziz, 2026-12-06: "setup a CI for it but ensure that it only runs on trigger by us since we will
be doing RCs for it"):

- .github/workflows/ios-beta-testflight.yml cuts one release candidate (RC) per dispatch and hands it to the
  team's internal group ("cmux team") only.
- .github/workflows/ios-beta-promote.yml, once the team has checked that build, puts the same build (never a
  rebuild) in the external public-link group ("Public Beta") and submits it for Beta App Review.

How to cut and promote one: cmux-next-ios/verify/public-beta.md.

    ios_beta_testflight.py guard --ref REF --version X.Y.Z --rc N [--branch B]
        (GH_TOKEN; ACTOR, TRIGGERING_ACTOR) The people who start the run may cut an RC: an admin or a maintainer
        of the repository, never a bot. The inputs are well formed, and REF (a 40-hex commit or a tag) names a
        commit on B: feat-cmux-next (the default), or an rc/ branch, which only admins can push (an RC of a commit
        feat-cmux-next does not have yet, or a fix on top of an RC). Writes sha= (the commit) to $GITHUB_OUTPUT.
    ios_beta_testflight.py guard-promote --build-number N
        (GH_TOKEN; ACTOR, TRIGGERING_ACTOR) The same people rule for a promotion, and N is a build number.
    ios_beta_testflight.py people
        (GH_TOKEN; ACTOR, TRIGGERING_ACTOR) The people rule alone: the first step of every job that holds a secret.
        "Re-run failed jobs" keeps a passed guard's result and starts the failed job again as whoever clicked, so
        each such job checks that person itself.
    ios_beta_testflight.py stamp --version X.Y.Z --rc N
        (App Store Connect key, read only) The version is not below the highest one cmux β holds (TestFlight lists
        the highest version first: a lower one would sit under it). Within one version, each RC is above every RC
        already there. Build number <yyyymmddHHMMSS>.<rc> (one second past the newest build if the clock is
        behind it): monotonic, and the RC shows in TestFlight. Writes marketing=, build_number= and
        previous_ref= (the newest processed build's source receipt, the default note's base).
    ios_beta_testflight.py notes --sha SHA --version X.Y.Z --rc N [--base SHA] [--text-file F] --out FILE
        (GH_TOKEN, no secret) The en-US What to Test: the person's text, or by default the Changelog lines of
        the pull requests since the last cmux β build (the INTERNAL
        builder's note rules, scripts/ci/ios_internal_notes.py).
    ios_beta_testflight.py distribute --build-number N --notes FILE --team-group NAME
        (App Store Connect key) After the upload processed: export compliance, What to Test (en-US, set and read
        back), the team's internal group, and an invitation for each of that group's testers App Store Connect has
        not invited yet (it refuses to invite anyone before the app has an installable build, so the first RC is
        what reaches them). Nothing else: never an external group or Beta App Review.
    ios_beta_testflight.py promote --build-number N [--text-file F] --team-group NAME --public-group NAME
        (App Store Connect key) Refuses, changing nothing, unless build N is processed (VALID) and already in the
        team's group with the team able to install it, and the app's Beta App Review setup (test information and
        review contact) is filled in. Then: the build in the external public-link group, its
        What to Test replaced by F's text when given (legacy release metadata removed), and the build
        submitted for Beta App Review; Apple releases it to the group's public link once approved. Never archives,
        signs or uploads.

Credentials: ASC_KEY_ID, ASC_ISSUER_ID and ASC_PRIVATE_KEY_PATH; GH_TOKEN (the cmux-bot App's, minted per job) and
GH_FALLBACK_TOKEN (the run's GITHUB_TOKEN), see gh_api. Prints no secret.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import importlib.util
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

CI = Path(__file__).resolve().parent
sys.path.insert(0, str(CI))


def _load(name: str):
    """A sibling script by path (`python3 -I` puts no folder on the path)."""
    if name in sys.modules:
        return sys.modules[name]
    spec = importlib.util.spec_from_file_location(name, CI / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module  # its dataclasses look their module up by name
    spec.loader.exec_module(module)
    return module


tf = _load("ios_cmux_testflight")  # the App Store Connect client and the processing wait
notes_lib = _load("ios_internal_notes")  # the What to Test rules
job_deadline = _load("job_deadline")  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's end

REPO = "manaflow-ai/cmux"
BRANCH = "feat-cmux-next"
APP_ID = "6843544087"  # App Store Connect "cmux β", com.cmux.app.beta
APP_NAME = "cmux β"
BUNDLE_ID = "com.cmux.app.beta"
TEAM_GROUP = "cmux team"
PUBLIC_GROUP = "Public Beta"
# Who may cut an RC: the repository roles that may also change the admin-only rc/ branches this workflow runs on
# (merge_freeze.py's people-only rule).
ROLES = frozenset({"admin", "maintain"})
VERSION = re.compile(r"^(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,3})\.(0|[1-9]\d{0,3})$")
SHA = re.compile(r"^[0-9a-f]{40}$")
TAG = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._/-]{0,99}$")
# The branches an RC may come from: feat-cmux-next, or an admin-only rc/ branch (ruleset "rc branches: admin only").
RC_BRANCH = re.compile(r"^rc/[A-Za-z0-9][A-Za-z0-9._-]{0,60}(/[A-Za-z0-9][A-Za-z0-9._-]{0,60})?$")
# <yyyymmddHHMMSS>.<rc>: 14 digits, a dot, at most 3 (App Store Connect takes 18 characters).
LANE_BUILD = re.compile(r"^(\d{14})\.([1-9]\d{0,2})$")
# Any build number App Store Connect takes (a promotion may name a build this lane did not stamp).
BUILD_NUMBER = re.compile(r"^\d{1,18}(\.\d{1,18}){0,2}$")
MAX_RC = 999
NOTE_LIMIT = notes_lib.LIMIT
# buildBetaDetail.externalBuildState values that mean the build is already with Beta App Review or past it.
REVIEWED = frozenset({"WAITING_FOR_BETA_REVIEW", "IN_BETA_REVIEW", "BETA_APPROVED", "IN_BETA_TESTING",
                      "READY_FOR_BETA_TESTING"})
# externalBuildState values no submission can move: the build cannot go public.
UNPROMOTABLE = frozenset({"BETA_REJECTED", "EXPIRED", "PROCESSING_EXCEPTION", "PROCESSING"})


def fail(message: str) -> None:
    print(f"::error::{message}", file=sys.stderr)
    raise SystemExit(1)


def parse_version(version: str) -> tuple[int, int, int]:
    match = VERSION.match(version or "")
    if not match:
        raise ValueError(f"marketing version {version!r} is not X.Y.Z")
    return int(match.group(1)), int(match.group(2)), int(match.group(3))


def parse_rc(rc: str) -> int:
    if not re.fullmatch(r"[1-9]\d{0,2}", (rc or "").strip()):
        raise ValueError(f"RC number {rc!r} is not a whole number from 1 to {MAX_RC}")
    return int(rc)


def version_key(version: str) -> tuple[int, ...] | None:
    """A version App Store Connect holds, as a tuple (1.2 is 1.2.0), or None for anything else."""
    if not re.fullmatch(r"\d+(\.\d+){0,2}", version or ""):
        return None
    parts = [int(p) for p in version.split(".")]
    return tuple((parts + [0, 0])[:3])


def _output(**values: str) -> None:
    path = os.environ.get("GITHUB_OUTPUT")
    if path:
        with open(path, "a") as fh:
            for key, value in values.items():
                fh.write(f"{key}={value}\n")


def _summary(line: str) -> None:
    print(line)
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as fh:
            fh.write(line + "\n")


# ---- guard ----

# GitHub reads go on the cmux-bot App's token first (GH_TOKEN, minted by each job: its own hourly quota), then on
# the run's GITHUB_TOKEN (GH_FALLBACK_TOKEN), whose one quota every workflow shares and CI spends in busy hours (run
# 47609659356's guard: 0 of 5000 left for 17 minutes, HTTP 403). A token refused for its quota, or the App's
# refused at all, hands the read to the next token; when every token's quota is spent, the read waits for the
# soonest reset, up to API_WAIT_S, and is never taken for a refusal. A wait that would outlast the job (JOB_END_EPOCH,
# scripts/ci/job_deadline.py) is not started: the step fails at once, naming the reset, instead of the runner
# cancelling it mid-sleep with no verdict (tests/test_ratelimit_waits_honor_deadline.py).
RATE_LIMITED = re.compile(r"rate limit|secondary limit|abuse detection|HTTP 429", re.I)
API_WAIT_S = 30 * 60
API_WAIT_STEP_S = 60


def api_tokens(environ=os.environ) -> list[str]:
    """GH_TOKEN, then GH_FALLBACK_TOKEN: the non-empty ones, each once, in that order ("" lets gh pick)."""
    tokens: list[str] = []
    for name in ("GH_TOKEN", "GH_FALLBACK_TOKEN"):
        token = environ.get(name, "")
        if token and token not in tokens:
            tokens.append(token)
    return tokens or [""]


def _gh_env(token: str) -> dict | None:
    return dict(os.environ, GH_TOKEN=token) if token else None


def api_reset_in(token: str = "", runner=subprocess.run, clock=None) -> float | None:
    """Seconds until TOKEN's spent core REST limit resets; None when it is not spent or GitHub cannot say.
    /rate_limit itself spends no quota."""
    try:
        result = runner(["gh", "api", "rate_limit"], capture_output=True, text=True, timeout=60, env=_gh_env(token))
        core = json.loads(result.stdout or "{}").get("resources", {}).get("core", {})
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if not isinstance(core, dict) or core.get("remaining", 1) > 0 or not isinstance(core.get("reset"), (int, float)):
        return None
    return max(0.0, core["reset"] - (clock or time.time)())


def gh_api(path: str, runner=subprocess.run, sleep=time.sleep, clock=time.monotonic,
           max_wait: float = API_WAIT_S, tokens: list[str] | None = None) -> dict | None:
    """`gh api PATH` as JSON; None for a 404, and for the 422 GitHub answers a commit it does not have. Asks each
    of TOKENS (api_tokens()) in turn while they are refused (403/429); when a refused token's quota was spent,
    waits for the soonest reset (else a minute), up to MAX_WAIT, and asks again. Any other failure raises."""
    tokens = tokens if tokens is not None else api_tokens()
    name = path.split("?")[0]
    deadline = clock() + max_wait
    while True:
        waits: list[float] = []
        for index, token in enumerate(tokens):
            result = runner(["gh", "api", path], capture_output=True, text=True, timeout=60, env=_gh_env(token))
            if result.returncode == 0:
                return json.loads(result.stdout)
            err = result.stderr or ""
            if "HTTP 404" in err or "Not Found" in err or ("HTTP 422" in err and "No commit found" in err):
                return None
            refused = "HTTP 403" in err or "HTTP 429" in err
            reset = api_reset_in(token, runner) if refused else None
            if RATE_LIMITED.search(err) or reset is not None:
                waits.append(reset + 5 if reset is not None else API_WAIT_STEP_S)
            elif not refused or (index + 1 == len(tokens) and not waits):
                raise RuntimeError(f"gh api {name} failed: {err.strip()[-300:]}")
        left = deadline - clock()
        if not waits or left <= 0:
            raise RuntimeError(f"gh api {name} failed: every token's GitHub API limit is spent")
        wait = max(1.0, min(min(waits), left))
        print(f"::warning::GitHub's API limit is spent for this run's tokens; waiting {int(wait)} s "
              f"(up to {int(left)} s more) to read {name}", flush=True)
        job_deadline.sleep(wait, f"gh api {name}", sleep=sleep)


def check_people(logins: list[str], role_of) -> list[str]:
    """Problems with the people who started this run (empty when every one may cut an RC)."""
    unique = list(dict.fromkeys(l for l in logins if l))
    non_bots = [login for login in unique if not login.endswith("[bot]")]
    roles: dict[str, str | None] = {}
    if len(non_bots) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(non_bots))) as pool:
            futs = {login: pool.submit(role_of, login) for login in non_bots}
            for login in non_bots:
                roles[login] = futs[login].result()
    else:
        for login in non_bots:
            roles[login] = role_of(login)
    problems = []
    for login in unique:
        if login.endswith("[bot]"):
            problems.append(f"{login} is a bot; a person cuts each cmux β RC")
            continue
        role = roles.get(login)
        if role not in ROLES:
            problems.append(f"{login} is {role or 'not a collaborator'} on {REPO}; cutting a cmux β RC takes "
                            f"{' or '.join(sorted(ROLES))}")
    if not any(logins):
        problems.append("no actor named")
    return problems


def check_inputs(version: str, rc: str) -> list[str]:
    problems = []
    for check in (lambda: parse_version(version), lambda: parse_rc(rc)):
        try:
            check()
        except ValueError as error:
            problems.append(str(error))
    return problems


def resolve_ref(ref: str, api=gh_api) -> str:
    """The commit REF names: a 40-hex commit, or a tag (annotated or not). Never a branch: a branch moves."""
    ref = (ref or "").strip()
    if SHA.match(ref):
        commit = api(f"repos/{REPO}/commits/{ref}")
        if not commit:
            raise ValueError(f"{ref} is not a commit in {REPO}")
        return commit["sha"]
    if not TAG.match(ref) or ".." in ref:
        raise ValueError(f"{ref!r} is neither a 40-hex commit nor a tag name")
    if not api(f"repos/{REPO}/git/ref/tags/{ref}"):
        raise ValueError(f"{ref!r} is not a tag in {REPO} (give a 40-hex feat-cmux-next commit or a tag)")
    commit = api(f"repos/{REPO}/commits/refs/tags/{ref}")
    if not commit or not SHA.match(commit.get("sha", "")):
        raise ValueError(f"tag {ref!r} names no commit")
    return commit["sha"]


def check_branch(branch: str) -> list[str]:
    if branch == BRANCH or (RC_BRANCH.match(branch or "") and ".." not in branch):
        return []
    return [f"branch {branch!r} is neither {BRANCH} nor an rc/ branch"]


def on_branch(sha: str, branch: str = BRANCH, api=gh_api) -> bool:
    """Whether BRANCH contains SHA (the branch is SHA or ahead of it)."""
    compare = api(f"repos/{REPO}/compare/{sha}...{branch}?per_page=1")
    return bool(compare) and compare.get("status") in ("ahead", "identical") and compare.get("behind_by") == 0


def _role_of(api):
    def role_of(login: str) -> str | None:
        found = api(f"repos/{REPO}/collaborators/{login}/permission")
        return (found or {}).get("role_name")
    return role_of


def _refuse(problems: list[str], what: str) -> int:
    for problem in problems:
        print(f"::error::{problem}", file=sys.stderr)
    print(what, file=sys.stderr)
    return 1


def cmd_guard(ref: str, version: str, rc: str, actors: list[str], api=gh_api, branch: str = BRANCH) -> int:
    problems = check_people(actors, _role_of(api)) + check_inputs(version, rc) + check_branch(branch)
    sha = ""
    if not problems:
        try:
            sha = resolve_ref(ref, api)
        except ValueError as error:
            problems.append(str(error))
        else:
            if not on_branch(sha, branch, api):
                problems.append(f"{sha} is not on {branch}; an RC builds a commit the branch has")
    if problems:
        return _refuse(problems, "Nothing was built or uploaded.")
    _output(sha=sha)
    _summary(f"{APP_NAME} {version} RC {rc} of {branch} {sha} for the team, started by "
             f"{', '.join(dict.fromkeys(a for a in actors if a))}")
    return 0


def cmd_people(actors: list[str], api=gh_api) -> int:
    problems = check_people(actors, _role_of(api))
    if problems:
        return _refuse(problems, "This job read no secret.")
    print(f"started by {', '.join(dict.fromkeys(a for a in actors if a))}: may cut and promote {APP_NAME} RCs")
    return 0


def cmd_guard_promote(number: str, actors: list[str], api=gh_api) -> int:
    problems = check_people(actors, _role_of(api))
    if not BUILD_NUMBER.match((number or "").strip()):
        problems.append(f"build number {number!r} is not a build number (digits, or digits.digits)")
    if problems:
        return _refuse(problems, "Nothing was promoted.")
    _summary(f"{APP_NAME} build {number.strip()} to the public, started by "
             f"{', '.join(dict.fromkeys(a for a in actors if a))}")
    return 0


# ---- stamp ----

def check_record(asc, app_id: str) -> None:
    attrs = asc.get(f"/v1/apps/{app_id}", **{"fields[apps]": "name,bundleId"})["data"]["attributes"]
    if (attrs.get("name"), attrs.get("bundleId")) != (APP_NAME, BUNDLE_ID):
        fail(f"app {app_id} is {attrs.get('name')!r} ({attrs.get('bundleId')}), not {APP_NAME!r} ({BUNDLE_ID})")


def rc_of(build_number: str) -> int | None:
    match = LANE_BUILD.match(build_number or "")
    return int(match.group(2)) if match else None


def plan(version: str, rc: int, store_versions: list[str], trains: dict[str, list[str]], recent: list[str],
         now: dt.datetime) -> tuple[str, str]:
    """(build number, why) for VERSION's RC, or ValueError naming what refuses it.

    STORE_VERSIONS: the record's App Store versions; TRAINS: TestFlight version -> its build numbers; RECENT: the
    record's newest build numbers."""
    want = parse_version(version)
    held = [(version_key(v), v) for v in [*store_versions, *trains]]
    held = [(k, v) for k, v in held if k]
    if held:
        top_key, top = max(held)
        if want < top_key:
            raise ValueError(f"version {version} is below {top}, the highest version on {APP_NAME}: TestFlight would "
                             f"list it under {top}. Cut {top} or above.")
    same = [b for v, builds in trains.items() if version_key(v) == want for b in builds]
    rcs = [r for r in (rc_of(b) for b in same) if r is not None]
    if rcs and rc <= max(rcs):
        raise ValueError(f"{version} already has RC {max(rcs)}; this RC must be above it (RC {max(rcs) + 1})")
    stamp = int(now.astimezone(dt.timezone.utc).strftime("%Y%m%d%H%M%S"))
    heads = [int(m.group(1)) for m in (re.match(r"^(\d+)", b or "") for b in [*recent, *same]) if m]
    if heads and max(heads) >= stamp:
        stamp = max(heads) + 1
    if len(str(stamp)) != 14:
        raise ValueError(f"build number prefix {stamp} is not 14 digits")
    why = (f"{version} is a new version" if not same else f"RC {rc} above {version}'s RC {max(rcs) if rcs else '?'}")
    return f"{stamp}.{rc}", why


def newest_beta_ref(asc_json: dict, api=gh_api) -> str | None:
    """Source of the exact newest processed build, kept outside tester-facing notes.

    Older uploads recorded it in the note. New uploads record the resolved source in their archive job's name,
    which outlives Actions artifacts. The run's head_sha is the signer, not the app it built.
    """
    legacy = notes_lib.newest_build_ref(asc_json)
    if legacy:
        return legacy
    builds = asc_json.get("data") or []
    number = builds[0].get("attributes", {}).get("version", "") if builds else ""
    if not LANE_BUILD.fullmatch(number):
        return None
    runs = api(f"repos/{REPO}/actions/workflows/ios-beta-testflight.yml/runs"
               "?event=workflow_dispatch&branch=rc%2Fcnx-ios-builder&per_page=20") or {}
    pattern = re.compile(r"Archive Beta configuration \(unsigned, no secrets\) \| source "
                         + re.escape(number) + r" ([0-9a-f]{40})")
    wf_runs = list(runs.get("workflow_runs", []))

    def _scan_run(run: dict) -> str | None:
        jobs = api(f"repos/{REPO}/actions/runs/{run['id']}/jobs?filter=all&per_page=100") or {}
        for job in jobs.get("jobs", []):
            match = pattern.fullmatch(job.get("name", ""))
            if match:
                return match.group(1)
        return None

    wave_size = 4
    for start in range(0, len(wf_runs), wave_size):
        batch = wf_runs[start:start + wave_size]
        if len(batch) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(batch)) as pool:
                hits = [fut.result() for fut in [pool.submit(_scan_run, run) for run in batch]]
        else:
            hits = [_scan_run(batch[0])]
        for hit in hits:
            if hit:
                return hit
    # This is only the automatic notes baseline. A maintainer can still give --base for older builds.
    return None


def cmd_stamp(version: str, rc: str, app_id: str, asc=None, now: dt.datetime | None = None, newest=None) -> int:
    try:
        number_rc, want_version = parse_rc(rc), parse_version(version)
    except ValueError as error:
        fail(str(error))
    asc = asc or tf.asc_from_env()
    check_record(asc, app_id)
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
        store_fut = pool.submit(asc.get, f"/v1/apps/{app_id}/appStoreVersions", **{
            "filter[platform]": "IOS", "limit": "200", "fields[appStoreVersions]": "versionString"})
        listed_fut = pool.submit(asc.get, "/v1/preReleaseVersions", **{
            "filter[app]": app_id, "filter[platform]": "IOS", "limit": "200",
            "fields[preReleaseVersions]": "version"})
        recent_fut = pool.submit(asc.get, "/v1/builds", **{
            "filter[app]": app_id, "sort": "-uploadedDate", "limit": "50", "fields[builds]": "version"})
        store = [v["attributes"].get("versionString", "") for v in store_fut.result()["data"]]
        listed = listed_fut.result()["data"]
        recent = [b["attributes"].get("version", "") for b in recent_fut.result()["data"]]
    trains: dict[str, list[str]] = {}
    matching_trains: list[str] = []
    for train in listed:
        name = train["attributes"].get("version", "")
        if version_key(name) and version_key(name) >= want_version:
            matching_trains.append(name)
        else:
            trains[name] = []
    if len(matching_trains) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(matching_trains))) as pool:
            tfuts = {
                name: pool.submit(asc.get, "/v1/builds", **{
                    "filter[app]": app_id, "filter[preReleaseVersion.version]": name, "limit": "200",
                    "fields[builds]": "version"})
                for name in matching_trains
            }
            for name in matching_trains:
                trains[name] = [b["attributes"].get("version", "") for b in tfuts[name].result()["data"]]
    else:
        for name in matching_trains:
            trains[name] = [b["attributes"].get("version", "") for b in asc.get("/v1/builds", **{
                "filter[app]": app_id, "filter[preReleaseVersion.version]": name, "limit": "200",
                "fields[builds]": "version"})["data"]]
    try:
        number, why = plan(version, number_rc, store, trains, recent, now or dt.datetime.now(dt.timezone.utc))
    except ValueError as error:
        fail(str(error))
    previous = ""
    try:
        previous = (newest or (lambda: newest_beta_ref(notes_lib.asc_newest_build(app_id, asc.token))))() or ""
    except Exception as error:  # noqa: BLE001 - the note's base only; the note then lists recent changes
        print(f"::warning::could not read the newest cmux β build's commit ({type(error).__name__})")
    _output(marketing=version, build_number=number, previous_ref=previous)
    _summary(f"{APP_NAME} ({BUNDLE_ID}) {version} RC {number_rc}: build {number} ({why}); TestFlight versions: "
             f"{', '.join(sorted(trains, key=lambda v: version_key(v) or ())) or 'none'}; newest build's commit: "
             f"{previous or 'none'}")
    return 0


# ---- notes ----

def changes(sha: str, base: str | None, commits: list[dict], prs: dict) -> tuple[str | None, dict[str, list[str]]]:
    """(intro, grouped lines) for the default note: ios_internal_notes' rules (a PR's Changelog lines, else its
    title; a commit with no PR, its subject; tests and CI left out)."""
    entries = []
    seen: set[int] = set()
    for commit in commits:
        pr = prs.get(commit["oid"])
        if pr:
            if pr["number"] in seen:
                continue
            seen.add(pr["number"])
            parsed = notes_lib.parse_changelog(pr.get("body"))
            if parsed is None:
                title = notes_lib.subject_entry(pr.get("title") or "")
                entries += [title] if title else []
            else:
                entries += parsed
            continue
        if notes_lib.only_tests(commit.get("files") or []):
            continue
        entry = notes_lib.subject_entry(commit["subject"])
        if entry:
            entries.append(entry)
    groups = notes_lib.group(entries)
    if base is None:
        groups = notes_lib._first_n(groups, notes_lib.UNKNOWN_BASE_LINES)
        return ("The first cmux β build. Recent changes:" if groups else "The first cmux β build."), groups
    if groups:
        return "Changes since the last cmux β build:", groups
    return "No app changes since the last cmux β build.", groups


def compose(version: str, rc: int, sha: str, text: str | None, intro: str | None = None,
            groups: dict[str, list[str]] | None = None) -> str:
    if text and text.strip():
        note = text.strip()
        while notes_lib.ui_len(note) > NOTE_LIMIT:
            note = note[:-1]
        return note
    return notes_lib.format_note(intro or "Thank you for testing cmux β.", None, groups or {}, NOTE_LIMIT)


def cmd_notes(sha: str, version: str, rc: str, base: str | None, text: str | None, repo: str, out: Path) -> int:
    number_rc = parse_rc(rc)
    sha = notes_lib.resolve(repo, sha) or sys.exit(f"notes: {sha} is not a commit here")
    if text and text.strip():
        note = compose(version, number_rc, sha, text)
    else:
        resolved = notes_lib.resolve(repo, base)
        resolved = resolved if resolved and resolved != sha else None
        prefixes = notes_lib.app_prefixes(repo, sha)
        if resolved:
            commits = notes_lib.app_commits(repo, [f"{resolved}..{sha}"], prefixes)
        else:
            commits = notes_lib.app_commits(repo, [sha], prefixes, limit=notes_lib.UNKNOWN_BASE_COMMITS)
        try:
            prs = notes_lib.fetch_prs(commits)
        except (subprocess.CalledProcessError, json.JSONDecodeError, OSError) as error:
            print(f"notes: PR lookup failed ({type(error).__name__}); using commit subjects", file=sys.stderr)
            prs = {}
        intro, groups = changes(sha, resolved, commits, prs)
        note = compose(version, number_rc, sha, None, intro, groups)
    out.write_text(note)
    print(note)
    print(f"\n[{notes_lib.ui_len(note)} of {NOTE_LIMIT} characters]", file=sys.stderr)
    return 0


# ---- distribute ----

def _pick_group(groups: list[dict], app_id: str, name: str, *, internal: bool) -> dict:
    group = next((g for g in groups if g["attributes"].get("name") == name), None)
    if group is None:
        fail(f"{APP_NAME} ({app_id}) has no TestFlight group named {name!r}")
    if group["attributes"].get("isInternalGroup") is not internal:
        fail(f"TestFlight group {name!r} is {'external' if internal else 'internal'}; it must be "
             f"{'internal' if internal else 'external'}")
    return group


def group_named(asc, app_id: str, name: str, *, internal: bool) -> dict:
    groups = asc.get(f"/v1/apps/{app_id}/betaGroups", **{
        "limit": "200", "fields[betaGroups]": "name,isInternalGroup,hasAccessToAllBuilds,publicLinkEnabled,publicLink"})["data"]
    return _pick_group(groups, app_id, name, internal=internal)


def ensure_whats_new(asc, build_id: str, note: str) -> None:
    """The build's en-US What to Test is NOTE: made or updated, then read back."""
    def localization() -> dict | None:
        found = asc.get(f"/v1/builds/{build_id}/betaBuildLocalizations", **{
            "limit": "50", "fields[betaBuildLocalizations]": "locale,whatsNew"})["data"]
        return next((l for l in found if l["attributes"].get("locale") == "en-US"), None)

    current = localization()
    if current is None:
        asc.call("POST", "/v1/betaBuildLocalizations", {"data": {
            "type": "betaBuildLocalizations", "attributes": {"locale": "en-US", "whatsNew": note},
            "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
    elif (current["attributes"].get("whatsNew") or "").strip() != note.strip():
        asc.call("PATCH", f"/v1/betaBuildLocalizations/{current['id']}", {"data": {
            "type": "betaBuildLocalizations", "id": current["id"], "attributes": {"whatsNew": note}}})
    after = localization()
    if not after or (after["attributes"].get("whatsNew") or "").strip() != note.strip():
        fail("the build's en-US What to Test did not read back as written")


def add_to_group(asc, group: dict, build_id: str, number: str) -> str:
    if group["attributes"].get("hasAccessToAllBuilds") is True:
        return "automatic distribution"
    asc.call("POST", f"/v1/betaGroups/{group['id']}/relationships/builds", {"data": [{"type": "builds", "id": build_id}]})
    linked = asc.get(f"/v1/betaGroups/{group['id']}/relationships/builds", limit="200")["data"]
    if not any(link.get("id") == build_id for link in linked):
        fail(f"build {number} is not in TestFlight group {group['attributes'].get('name')!r} after the add")
    return "added to the group"


def invite_team(asc, app_id: str, group: dict) -> tuple[int, int, int]:
    """Invites each tester of GROUP that App Store Connect lists as NOT_INVITED: (invited, failed, already).
    Reads no email and prints none (this repository's run logs are public)."""
    testers = asc.get(f"/v1/betaGroups/{group['id']}/betaTesters", **{
        "limit": "200", "fields[betaTesters]": "state"})["data"]
    pending = [tester for tester in testers if tester["attributes"].get("state") == "NOT_INVITED"]

    def _invite_one(tester: dict) -> tuple[bool, str | None]:
        try:
            asc.call("POST", "/v1/betaTesterInvitations", {"data": {
                "type": "betaTesterInvitations", "relationships": {
                    "app": {"data": {"type": "apps", "id": app_id}},
                    "betaTester": {"data": {"type": "betaTesters", "id": tester["id"]}}}}})
            return True, None
        except RuntimeError as error:  # one tester's refusal never stops the others
            return False, f"::warning::could not invite tester {tester['id']} of {group['attributes'].get('name')!r}: {error}"

    if len(pending) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(pending))) as pool:
            outcomes = [fut.result() for fut in [pool.submit(_invite_one, tester) for tester in pending]]
    else:
        outcomes = [_invite_one(tester) for tester in pending]
    invited = failed = 0
    for ok, warn in outcomes:
        if ok:
            invited += 1
        else:
            failed += 1
            if warn:
                print(warn)
    return invited, failed, len(testers) - invited - failed


def cmd_distribute(app_id: str, number: str, note_file: Path, team_group: str, asc=None, wait_seconds: int = 900,
                   sleep=time.sleep) -> int:
    """The RC's own upload, team only: export compliance, What to Test and the team's internal group."""
    if not LANE_BUILD.match(number or ""):
        fail(f"build number {number!r} is not this lane's (<yyyymmddHHMMSS>.<rc>)")
    note = note_file.read_text().strip() if note_file.is_file() else ""
    if not note:
        fail(f"no What to Test note in {note_file}")
    asc = asc or tf.asc_from_env()
    check_record(asc, app_id)
    team = group_named(asc, app_id, team_group, internal=True)
    build = tf.find_build(asc, app_id, number, wait_seconds, sleep=sleep)
    build_id = build["id"]
    # Export compliance: Info.plist's ITSAppUsesNonExemptEncryption=false answers it on processing; a build left
    # without an answer is set here, never left in "Missing Compliance".
    if build["attributes"].get("usesNonExemptEncryption") is None:
        asc.call("PATCH", f"/v1/builds/{build_id}", {"data": {
            "type": "builds", "id": build_id, "attributes": {"usesNonExemptEncryption": False}}})
    compliance = asc.get(f"/v1/builds/{build_id}", **{"fields[builds]": "usesNonExemptEncryption"})["data"]["attributes"]
    if compliance.get("usesNonExemptEncryption") is not False:
        fail(f"build {number}: usesNonExemptEncryption reads {compliance.get('usesNonExemptEncryption')!r}, not false")
    ensure_whats_new(asc, build_id, note)
    how = add_to_group(asc, team, build_id, number)
    deadline = time.monotonic() + 180
    while True:
        detail = asc.get(f"/v1/builds/{build_id}/buildBetaDetail")["data"]["attributes"]
        if detail.get("internalBuildState") in tf.TESTABLE:
            break
        if time.monotonic() >= deadline:
            fail(f"build {number}: internal TestFlight state {detail.get('internalBuildState')!r}, not testable")
        sleep(10)
    invited, failed, already = invite_team(asc, app_id, team)
    _output(build_id=build_id)
    _summary(f"build {number} ({build_id}): usesNonExemptEncryption false; What to Test set; team group "
             f"{team_group!r} ({how}); internal state {detail.get('internalBuildState')}; testers invited now "
             f"{invited}, already invited {already}{f', NOT INVITED {failed} (see the warnings)' if failed else ''}. "
             f"Public: not yet (ios-beta-promote.yml -f build_number={number}, once the team has checked it)")
    return 0


# ---- promote ----

def build_by_number(asc, app_id: str, number: str) -> dict | None:
    data = asc.get("/v1/builds", **{"filter[app]": app_id, "filter[version]": number, "limit": "5",
                                    "fields[builds]": "version,processingState,usesNonExemptEncryption,expired"})["data"]
    return next((b for b in data if b["attributes"].get("version") == number), None)


def in_group(asc, group: dict, build_id: str, internal_state: str | None) -> bool:
    """Whether the build is in GROUP: linked to it, or (a group that gets every build) installable by its testers."""
    linked = asc.get(f"/v1/betaGroups/{group['id']}/relationships/builds", limit="200")["data"]
    if any(link.get("id") == build_id for link in linked):
        return True
    return group["attributes"].get("hasAccessToAllBuilds") is True and internal_state in tf.TESTABLE


def promoted_note(current: str, text: str | None) -> str:
    """Use replacement copy, or remove the old generator's metadata from an existing note."""
    note = (text if text and text.strip() else current or "").strip()
    note = re.sub(r"^cmux β \d+\.\d+\.\d+ RC \d+, feat-cmux-next [0-9a-f]{7,40}\.\s*", "", note)
    note = re.sub(r"^(Changes since|No app changes since) the last cmux β build \([0-9a-f]{7,40}\)([:.])",
                  r"\1 the last cmux β build\2", note)
    while notes_lib.ui_len(note) > NOTE_LIMIT:
        note = note[:-1]
    return note


def review_setup_problems(asc, app_id: str) -> list[str]:
    """What Beta App Review needs on the app that is missing: en-US test information (description, feedback
    email) and the review contact, plus the demo account's name when one is required. Reads presence only: the
    demo account's password is never requested."""
    problems = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        locs_fut = pool.submit(asc.get, f"/v1/apps/{app_id}/betaAppLocalizations", **{
            "limit": "50", "fields[betaAppLocalizations]": "locale,description,feedbackEmail"})
        detail_fut = pool.submit(asc.get, f"/v1/apps/{app_id}/betaAppReviewDetail", **{
            "fields[betaAppReviewDetails]": "contactFirstName,contactLastName,contactPhone,contactEmail,"
                                            "demoAccountRequired,demoAccountName"})
        locs = locs_fut.result()["data"]
        detail = detail_fut.result()["data"]["attributes"]
    en = next((l["attributes"] for l in locs if l["attributes"].get("locale") == "en-US"), None)
    if en is None:
        problems.append(f"{APP_NAME} has no en-US TestFlight test information (Beta App Description, feedback email)")
    else:
        problems += [f"{APP_NAME}'s en-US TestFlight test information has no {label}"
                     for key, label in (("description", "Beta App Description"), ("feedbackEmail", "feedback email"))
                     if not (en.get(key) or "").strip()]
    missing = [key for key in ("contactFirstName", "contactLastName", "contactPhone", "contactEmail")
               if not (detail.get(key) or "").strip()]
    if detail.get("demoAccountRequired") and not (detail.get("demoAccountName") or "").strip():
        missing.append("demoAccountName")
    if missing:
        problems.append(f"{APP_NAME}'s Beta App Review information is missing {', '.join(missing)}")
    return problems


def promote_problems(build: dict | None, number: str, detail: dict, team_has_it: bool, note: str,
                     team_group: str) -> list[str]:
    """Why build NUMBER cannot go public yet (empty when it can). Read before anything changes."""
    if build is None:
        return [f"{APP_NAME} has no build {number}"]
    problems = []
    state = build["attributes"].get("processingState")
    if state != "VALID":
        problems.append(f"build {number} is {state or 'not processed'}, not VALID (processed)")
    if build["attributes"].get("expired"):
        problems.append(f"build {number} has expired")
    if not team_has_it:
        problems.append(f"build {number} is not in {team_group!r} (internal state "
                        f"{detail.get('internalBuildState')!r}): the team checks each build before the public gets it")
    if detail.get("externalBuildState") in UNPROMOTABLE:
        problems.append(f"build {number}'s external state is {detail.get('externalBuildState')}; cut a new RC")
    if not note.strip():
        problems.append(f"build {number} has no en-US What to Test; give what_to_test")
    return problems


def cmd_promote(app_id: str, number: str, text: str | None, team_group: str, public_group: str, asc=None,
                wait_seconds: int = 90, sleep=time.sleep) -> int:
    number = (number or "").strip()
    if not BUILD_NUMBER.match(number):
        fail(f"build number {number!r} is not a build number")
    asc = asc or tf.asc_from_env()
    check_record(asc, app_id)
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        groups_fut = pool.submit(asc.get, f"/v1/apps/{app_id}/betaGroups", **{
            "limit": "200", "fields[betaGroups]": "name,isInternalGroup,hasAccessToAllBuilds,publicLinkEnabled,publicLink"})
        build_fut = pool.submit(build_by_number, asc, app_id, number)
        groups = groups_fut.result()["data"]
        build = build_fut.result()
    team = _pick_group(groups, app_id, team_group, internal=True)
    public = _pick_group(groups, app_id, public_group, internal=False)
    detail: dict = {}
    current = ""
    team_has_it = False
    if build is not None:
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            detail_fut = pool.submit(asc.get, f"/v1/builds/{build['id']}/buildBetaDetail")
            linked_fut = pool.submit(asc.get, f"/v1/betaGroups/{team['id']}/relationships/builds", limit="200")
            locs_fut = pool.submit(asc.get, f"/v1/builds/{build['id']}/betaBuildLocalizations", **{
                "limit": "50", "fields[betaBuildLocalizations]": "locale,whatsNew"})
            setup_fut = pool.submit(review_setup_problems, asc, app_id)
            detail = detail_fut.result()["data"]["attributes"]
            linked = linked_fut.result()["data"]
            found = locs_fut.result()["data"]
            setup_problems = setup_fut.result()
        team_has_it = (any(link.get("id") == build["id"] for link in linked)
                       or (team["attributes"].get("hasAccessToAllBuilds") is True
                           and detail.get("internalBuildState") in tf.TESTABLE))
        current = next((l["attributes"].get("whatsNew") or "" for l in found if l["attributes"].get("locale") == "en-US"), "")
    else:
        setup_problems = review_setup_problems(asc, app_id)
    note = promoted_note(current, text)
    problems = promote_problems(build, number, detail, team_has_it, note, team_group) + setup_problems
    if problems:
        return _refuse(problems, "Nothing was changed.")
    build_id = build["id"]
    public_how = add_to_group(asc, public, build_id, number)
    if note.strip() != current.strip():
        ensure_whats_new(asc, build_id, note)

    def external_state() -> str | None:
        return asc.get(f"/v1/builds/{build_id}/buildBetaDetail")["data"]["attributes"].get("externalBuildState")

    # Read again now that the build is in an external group: that is what moves it to READY_FOR_BETA_SUBMISSION.
    state = external_state()
    if state not in REVIEWED:
        try:
            asc.call("POST", "/v1/betaAppReviewSubmissions", {"data": {
                "type": "betaAppReviewSubmissions",
                "relationships": {"build": {"data": {"type": "builds", "id": build_id}}}}})
        except RuntimeError as error:  # a submission already there (409) reads as its state below
            print(f"::warning::the Beta App Review submission answered: {error}; reading the build's state")
        deadline = time.monotonic() + wait_seconds
        while (state := external_state()) not in REVIEWED and time.monotonic() < deadline:
            sleep(10)
    if state not in REVIEWED:
        fail(f"build {number}: external state {state!r} after the Beta App Review submission; it is in "
             f"{public_group!r}, so dispatch the promotion again once App Store Connect shows why")
    link = public["attributes"].get("publicLink") or "no public link"
    _output(build_id=build_id, external_state=state or "")
    _summary(f"build {number} ({build_id}), in {team_group!r}: public group {public_group!r} ({public_how}); What to "
             f"Test {'replaced' if note.strip() != current.strip() else 'kept'}; external state {state}. Apple "
             f"releases it to {link} once Beta App Review approves it.")
    return 0


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    g = sub.add_parser("guard")
    g.add_argument("--ref", required=True)
    g.add_argument("--version", required=True)
    g.add_argument("--rc", required=True)
    g.add_argument("--branch", default=BRANCH)
    gp = sub.add_parser("guard-promote")
    gp.add_argument("--build-number", required=True)
    sub.add_parser("people")
    s = sub.add_parser("stamp")
    s.add_argument("--version", required=True)
    s.add_argument("--rc", required=True)
    s.add_argument("--app-id", default=APP_ID)
    n = sub.add_parser("notes")
    n.add_argument("--sha", required=True)
    n.add_argument("--version", required=True)
    n.add_argument("--rc", required=True)
    n.add_argument("--base", default="")
    n.add_argument("--text-file", type=Path)
    n.add_argument("--repo", default=".")
    n.add_argument("--out", type=Path, required=True)
    d = sub.add_parser("distribute")
    d.add_argument("--build-number", required=True)
    d.add_argument("--notes", type=Path, required=True)
    d.add_argument("--team-group", default=TEAM_GROUP)
    d.add_argument("--app-id", default=APP_ID)
    d.add_argument("--wait-seconds", type=int, default=900)
    pr = sub.add_parser("promote")
    pr.add_argument("--build-number", required=True)
    pr.add_argument("--text-file", type=Path)
    pr.add_argument("--team-group", default=TEAM_GROUP)
    pr.add_argument("--public-group", default=PUBLIC_GROUP)
    pr.add_argument("--app-id", default=APP_ID)
    args = ap.parse_args(argv)
    if not os.environ.get("GH_TOKEN") and os.environ.get("GH_FALLBACK_TOKEN"):
        # The job's App token mint failed: every gh call (ios_internal_notes' too) reads on the run token.
        os.environ["GH_TOKEN"] = os.environ["GH_FALLBACK_TOKEN"]
    actors = [os.environ.get("ACTOR", ""), os.environ.get("TRIGGERING_ACTOR", "")]
    if args.cmd == "guard":
        return cmd_guard(args.ref, args.version, args.rc, actors, branch=args.branch)
    if args.cmd == "guard-promote":
        return cmd_guard_promote(args.build_number, actors)
    if args.cmd == "people":
        return cmd_people(actors)
    if args.cmd == "stamp":
        return cmd_stamp(args.version, args.rc, args.app_id)
    if args.cmd == "notes":
        text = args.text_file.read_text() if args.text_file and args.text_file.is_file() else None
        return cmd_notes(args.sha, args.version, args.rc, args.base or None, text, args.repo, args.out)
    if args.cmd == "promote":
        text = args.text_file.read_text() if args.text_file and args.text_file.is_file() else None
        return cmd_promote(args.app_id, args.build_number, text, args.team_group, args.public_group)
    return cmd_distribute(args.app_id, args.build_number, args.notes, args.team_group, wait_seconds=args.wait_seconds)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
