#!/usr/bin/env python3
"""`cmux ios verify`: prove a pull request's iOS flows on its exact head before review, in minutes, and post the proof.

    cmux ios verify [--pr N] [--workers HOST1,HOST2] [--pair-e2e auto|always|never] [--no-merge-base] [--plan]

1. Base first. When the PR's base has moved past the head, merge it (no conflicts) through GitHub's update-branch
   (`gh pr update-branch N --needs-newer-base cmux/ios-fast`; a pushed base-only merge is held), so the verified head
   holds the base: a merge-combination break (iOS regressions rows 4, 5, 7) fails here, not after landing.
   --no-merge-base skips it. A conflict stops with the files to resolve.
2. Select. cmux-next-ios/FlowSuite/select_flows.py picks the flows the diff can affect (flows.json and flows/).
   None (no changed path is iOS-affecting): no simulator run; the proof is a pass whose one run is that selection,
   so a `cmux/ios-fast` that asked for a proof still turns green (cmux#58097).
3. Run, in parallel, on the simulator fleet: two shards by default, placed by the controller. Explicit --workers
   (or env CMUX_IOS_VERIFY_WORKERS; never the owner's own Macs) selects worker hints, one shard per worker.
   A hint a reservation lease holds (read up front from `cmux-ci lease list`, or the controller's refusal) falls
   to the next named worker, then to unpinned placement; --pin-strict never falls back.
   Each `cmux-ci run --class simulator` runs `test only=KIT ui=UI video` against scripts/ci/cmux-next-ios-sim.sh,
   reusing cached DerivedData, FFI/cargo cache and a slim simulator (--sim-features none); `pair-e2e` (a tagged DEBUG Mac pairs by QR, drops and
   reconnects) when a selected flow has "pair_e2e": true; the flows' `scripts` here. A flow's macOS `swift` tests
   are named as delegated to pr-pipeline's mac job, which runs them on the same head.
4. Compare. Each screenshot is diffed against the newest passing ios-flows proof on a PR merged into the base (the
   last green build's captures). A screen whose changed pixels pass 1% (channel tolerance 16, ios_gate_screen_diff.py's
   threshold) fails the proof unless a `Visual-change: <screen or family/screen or *>: <why>` line in the PR body (its
   grammar) says it is wanted (Leo, 2026-11-27: "i think even y'all didnt even look at sceenshots for those do we have
   that kinda loop?"). Smaller changes, new and missing screens stay evidence. No baseline yet, a size change or an
   unreadable screen judges nothing: missing screenshots never block.
5. Post. The proof record (scripts/ci/proof_record.py, ci/proof-record/) goes on the PR keyed to the head, and the
   PR's `cmux/ios-fast` gate job is rerun so it reads it: the gate needs a passing proof at the current head.

--plan prints the selection and the steps without running anything.

--queue-timeout S stops waiting for a simulator step still in the fleet queue after S seconds (cmux-ci's exit 75):
the step keeps its place, nothing is posted, and this exits QUEUED_EXIT (75). The same command at the same head later
attaches to the same steps (their keys; the controller answers a key with the step it already has, queued, running or
done), so it posts once they ran. A run with a pair-e2e step ignores it: the signed-in session has to follow its step.
"""

from __future__ import annotations

import argparse
import concurrent.futures as cf
import datetime as dt
import hashlib
import json
import math
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
REPO_ROOT = HERE.parent.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(REPO_ROOT / "cmux-next-ios" / "FlowSuite"))
import ios_gate_screen_diff  # noqa: E402
import fleet_config  # noqa: E402
import proof_record  # noqa: E402
import select_flows  # noqa: E402
import pr_head_ref  # noqa: E402  (a missing refs/pull/N/head falls back to the head commit)
from ci_process_tree import run_bounded  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

# The loop runs from the PR's checkout, so a head older than a fix to the loop runs the old loop. Merging the base
# into the head (merge_base_first) brings the fix, but only onto disk; the old code is still the one running and
# posting. cmux#57582's head predated #62103, so its proof named a fleet host and public-body-guard refused it.
# TOOL holds the loop's files as this process loaded them; when the merge changes one, main() re-executes the merged
# loop, which then verifies and posts.
TOOL = (HERE / "ios_verify.py", HERE / "proof_record.py", Path(select_flows.__file__).resolve())
TOOL_LOADED = {f: f.read_bytes() for f in TOOL}
REEXEC_HEAD = "CMUX_IOS_VERIFY_MERGED_HEAD"
# Any checkout runs it, not only one already at the PR's head (merge-flow lane, 2026-11-29; Leo, 02:05Z: "IMPROVE ALL
# OF THEM"). It refused with "this checkout is at X, the PR head is Y" from any other worktree, and a --no-merge-base or
# --plan run there read a head it had never fetched and ran the flows' scripts from the wrong tree. Now the head is
# fetched (refs/pull/N/head) into a detached worktree this loop owns, under the checkout's git dir; the merge-base run
# re-executes there (it merges from that tree), and the others run the flows' scripts there (--scripts-at).
# HEAD_TREE marks the re-executed run, so a tree that still is not at the head stops instead of looping.
HEAD_TREE = "CMUX_IOS_VERIFY_HEAD_TREE"

SUITE = "ios-flows"
SIM_SCRIPT = "scripts/ci/cmux-next-ios-sim.sh"
ARTIFACT = "artifacts/ios-sim/evidence.zip"
DEFAULT_SHARDS = 2
DEFAULT_MAX_UI_PER_SHARD = getattr(select_flows, "MAX_UI_PER_SHARD", 6)
DEFAULT_MAX_KIT_PER_SHARD = getattr(select_flows, "MAX_KIT_PER_SHARD", 25)
PR_PIPELINE_IOS_CHECK = "pr pipeline / ios"


def _env_nonneg_int(name: str, default: int, environ=os.environ) -> int:
    raw = (environ.get(name) or "").strip()
    return int(raw) if raw.isdigit() else default


def skip_kit_if_green_default(environ=os.environ) -> bool:
    return (environ.get("CMUX_IOS_VERIFY_SKIP_KIT_IF_GREEN") or "1").strip() not in ("0", "false", "no", "off")


def ui_products_enabled(environ=os.environ) -> bool:
    """Whether >= 2 warm UI shards build once (`ui-build config=debug`) and share `products=JOB`."""
    return (environ.get("CMUX_IOS_VERIFY_UI_PRODUCTS") or "1").strip().lower() not in ("0", "false", "no", "off")


VALID_ARTIFACT = re.compile(r"^sha256:[0-9a-f]{64}$")
VALID_JOB_ID = re.compile(r"^[0-9a-f]{24}$")
UI_PRODUCTS_REFUSAL = re.compile(r"invalid ci-step:.*(?:ui-build|products=|ui-products)", re.I)
# Host names are read from the fleet registry at run time (scripts/ci/fleet_config.py), never written here: every
# machine name is scrubbed from public proof text, and Leo's own Macs (owner "leo") take no builds.
LEGACY_WORKERS = tuple(sorted(fleet_config.names()))
FORBIDDEN_WORKERS = set(fleet_config.personal_hosts())
GATE_JOB = "ios fast verdict status"
BROKER_ID = re.compile(r"through the broker as (\S+)")
STEP_ID = re.compile(r"\bstep[: ]+([0-9a-f]{8,})\b")
SAME_RATIO = 0.002
XCODE_PINS = REPO_ROOT / "scripts" / "ci" / "xcode-pins.txt"


def xcode_label(pins: Path = XCODE_PINS) -> str | None:
    """The worker label naming the Xcode cmux-next-ios-sim.sh will select: the pin of the newest macOS row in
    xcode-pins.txt (the simulator pool runs the newest macOS). Without it the controller may move a step pinned to a
    warm worker onto any simulator host, and one without that Xcode exits 3 ("no Xcode at ..."): cmux#38805's proof
    went from one worker to a host that advertised simulator but no xcode-27.2."""
    rows = []
    for line in pins.read_text().splitlines() if pins.is_file() else []:
        parts = line.split("#", 1)[0].split()
        if len(parts) == 2 and parts[0].isdigit():
            rows.append((int(parts[0]), parts[1]))
    return f"xcode-{max(rows)[1]}" if rows else None
# Above this a changed screen needs a Visual-change line (ios_gate_screen_diff.CHANGED_RATIO).
FAIL_RATIO = ios_gate_screen_diff.CHANGED_RATIO


def now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


# A gh call that died of a signal or a transient answer is tried again. The proof of cmux#66163 (2026-11-29,
# AppReviewGateUITests green) was lost to one `gh pr view` that died of SIGPIPE (-13, no stderr): the gh shim's
# request to its hub hit a closed socket. A signal death happens before gh answers, so trying again is safe.
GH_TRIES = max(int(os.environ.get("CMUX_IOS_VERIFY_GH_TRIES", "4")), 1)
GH_BACKOFF_S = float(os.environ.get("CMUX_IOS_VERIFY_GH_BACKOFF_S", "5"))

# A pool token (CI_POOL_GH_TOKEN) lives an hour from its mint; a verify run that waits on the Mac queue outlives it,
# and the last `gh pr view` came back "HTTP 401: Bad credentials" after every step passed (job 141654347767,
# 2026-11-30, 96 min). The job's own github.token lives as long as the job, so a 401 is tried once more on it.
GH_FALLBACK_ENV = "IOS_VERIFY_GH_FALLBACK_TOKEN"


def gh_expired(stderr: str) -> bool:
    return "HTTP 401" in stderr or "Bad credentials" in stderr


def sh(*cmd: str, check: bool = True, cwd: Path | None = None, env: dict | None = None) -> str:
    tries = GH_TRIES if cmd and cmd[0] == "gh" else 1
    fallback = os.environ.get(GH_FALLBACK_ENV, "") if cmd and cmd[0] == "gh" else ""
    for i in range(tries):
        p = subprocess.run(cmd, capture_output=True, text=True, cwd=cwd, env=env)
        if p.returncode and fallback and gh_expired(p.stderr):
            base = dict(env if env is not None else os.environ)
            if base.get("GH_TOKEN") != fallback:
                print(f"ios verify: {' '.join(cmd[:3])} got 401 (token expired); trying once on the job's token",
                      file=sys.stderr, flush=True)
                env = {**base, "GH_TOKEN": fallback}
                env.pop("GITHUB_TOKEN", None)
                p = subprocess.run(cmd, capture_output=True, text=True, cwd=cwd, env=env)
            fallback = ""
        if not p.returncode or i + 1 == tries or not proof_record.gh_transient(p.returncode, p.stderr):
            break
        print(f"ios verify: {' '.join(cmd[:3])} failed ({p.returncode}): {p.stderr.strip()[-200:]}; "
              f"trying again ({i + 2}/{tries})", file=sys.stderr, flush=True)
        time.sleep(GH_BACKOFF_S * (i + 1))
    if check and p.returncode:
        raise SystemExit(f"ios verify: {' '.join(cmd[:3])} failed ({p.returncode}): {p.stderr.strip()[-600:]}")
    return p.stdout


def git(*args: str, check: bool = True) -> str:
    return sh("git", "-C", str(REPO_ROOT), *args, check=check).strip()


_ORIG_GIT = git


def _batch_object_ids(specs: list[str]) -> list[str] | None:
    """Resolve many `rev:path` specs in one `git cat-file --batch-check` call instead of N `git rev-parse` forks."""
    if not specs:
        return []
    proc = subprocess.run(
        ["git", "-C", str(REPO_ROOT), "cat-file", "--batch-check=\t%(objectname)"],
        input="\n".join(specs) + "\n",
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    lines = proc.stdout.splitlines()
    if len(lines) != len(specs):
        return None
    return [line[1:] if line.startswith("\t") else "" for line in lines]


def gh_json(*args: str):
    return json.loads(sh("gh", *args) or "null")


def workers_from(spec: str) -> list[str]:
    """SPEC's named workers, each checked against Leo's own Macs (FORBIDDEN_WORKERS, the registry's owner "leo").
    Fails closed: with no registry read (a CI runner has none) the set is empty, and a named worker cannot be told from
    one of Leo's GUI Macs, so it is refused; no names (automatic placement) needs no registry. cmux#79266 (2026-12-10):
    CI read an empty set and passed one of his Macs. Detector: tests/test_ios_verify_forbidden.py."""
    out = [w.strip() for w in spec.split(",") if w.strip()]
    if out and not FORBIDDEN_WORKERS:
        raise SystemExit(f"ios verify: no fleet registry was read (FLEET_REGISTRY or the ws-sync deploy copy), so "
                         f"{', '.join(out)} cannot be told from Leo's GUI Macs, which take no builds; set "
                         "FLEET_REGISTRY, or name no workers for automatic placement")
    bad = [w for w in out if w.split(".")[0] in FORBIDDEN_WORKERS]
    if bad:
        raise SystemExit(f"ios verify: {', '.join(bad)} take no builds (Leo's GUI Macs); pick fleet minis")
    return out


# ---------- plan ----------

def step_label(words: list[str]) -> str:
    """Concise human label for one simulator command's words (keeps step names and PR summaries bounded)."""
    if not words:
        return ""
    if words[0] != "test":
        return " ".join(words)
    parts = []
    for word in words[1:]:
        if word.startswith("only="):
            count = sum(1 for x in word[5:].split(",") if x)
            parts.append(f"{count} kit")
        elif word.startswith("ui="):
            count = sum(1 for x in word[3:].split(",") if x)
            parts.append(f"{count} ui")
        elif word not in ("video", "slim"):
            parts.append(word)
    return ", ".join(parts) if parts else "test"


def pr_pipeline_ios_green(repo: str, head: str) -> bool:
    """True when `pr pipeline / ios` already completed with `success` on HEAD (judging the newest non-skipped run).
    Fails closed (False) when unread, pending, skipped-only, or red, so kit tests still run."""
    try:
        q = urllib.parse.quote(PR_PIPELINE_IOS_CHECK, safe="")
        data = gh_json("api", f"repos/{repo}/commits/{head}/check-runs?check_name={q}&per_page=100")
    except (SystemExit, ValueError, TypeError):
        return False
    runs = [r for r in ((data or {}).get("check_runs") or [])
            if isinstance(r, dict) and r.get("name") == PR_PIPELINE_IOS_CHECK
            and r.get("status") == "completed" and r.get("conclusion") != "skipped"]
    if not runs:
        return False
    latest = max(runs, key=lambda r: (str(r.get("completed_at") or ""), int(r.get("id") or 0)))
    return latest.get("conclusion") == "success"


def plan(selection: dict, flows: list[dict], workers: list[str], pair: str, slim: bool = False, *,
         shards: int | None = None,
         max_ui_per_shard: int | None = DEFAULT_MAX_UI_PER_SHARD,
         max_kit_per_shard: int | None = DEFAULT_MAX_KIT_PER_SHARD,
         skip_kit: bool = False) -> list[dict]:
    """Plan automatic fleet shards, or one shard per explicit worker, plus pair-e2e when it applies. SLIM (the head's
    simulator script takes `slim`) asks the test steps for an artifact without the app zip and the full video.
    When many UI or kit suites are selected, shards scale up to keep each shard within max_ui_per_shard /
    max_kit_per_shard so no shard hits the step timeout. With skip_kit=True, `only=` is omitted so
    cmux-next-ios-sim.sh runs only the UI suites."""
    steps = []
    min_shards = max(1, shards) if shards is not None else (len(workers) if workers else DEFAULT_SHARDS)
    effective = {**selection, "kit": []} if skip_kit else selection
    target_shards = min_shards
    if max_ui_per_shard and max_ui_per_shard > 0 and effective.get("ui"):
        target_shards = max(target_shards, math.ceil(len(effective["ui"]) / max_ui_per_shard))
    if max_kit_per_shard and max_kit_per_shard > 0 and effective.get("kit"):
        target_shards = max(target_shards, math.ceil(len(effective["kit"]) / max_kit_per_shard))
    placements = workers or [None] * target_shards
    if effective["ios"]:
        try:
            lines = select_flows.sim_args(effective, target_shards,
                                          max_ui_per_shard=max_ui_per_shard,
                                          max_kit_per_shard=max_kit_per_shard)
        except TypeError:
            lines = select_flows.sim_args(effective, target_shards)
    else:
        lines = []
    for i, line in enumerate(lines):
        words = line.split()
        if words[0] == "test":
            words.append("video")
            if slim:
                words.append("slim")
        steps.append({"name": f"sim {i + 1}/{len(lines)}: {step_label(words)}", "mode": words[0], "args": words,
                      "worker": placements[i % len(placements)]})
    if pair == "never":
        steps = [s for s in steps if s["mode"] != "pair-e2e"]
    chosen = {f["id"] for f in flows if f["id"] in selection["flows"]}
    wants_pair = any(f.get("pair_e2e") for f in flows if f["id"] in chosen)
    has_pair = any(s["mode"] == "pair-e2e" for s in steps)  # sim_args already names it (with its words)
    if selection["ios"] and not has_pair and (pair == "always" or (pair == "auto" and wants_pair)):
        steps.append({"name": "pair-e2e: tagged Mac pairs, drops, reconnects", "mode": "pair-e2e",
                      "args": ["pair-e2e"], "worker": placements[len(steps) % len(placements)]})
    return steps


def delegated(selection: dict, kit_note: str | None = None) -> list[dict]:
    rows = [{"name": f"swift {s['package']} {s['filter']}", "result": "skipped", "mode": "delegated",
             "note": "delegated: pr pipeline / mac runs it on this head"} for s in selection.get("swift", [])]
    if kit_note and selection.get("kit"):
        rows.append({"name": f"kit ({len(selection['kit'])} suites)", "result": "skipped", "mode": "delegated",
                     "note": kit_note})
    return rows



def test_runs(runs: list[dict]) -> list[dict]:
    """The simulator test runs whose evidence post_proof reads. A run without a mode (a delegated swift row
    before it carried one) is not a test: r["mode"] raised KeyError after every shard passed (cmux#66329)."""
    return [r for r in runs if r.get("mode") == "test" and (r.get("step") or r.get("evidence"))]

# ---------- run ----------

def sign_in(step: dict) -> str | None:
    """The `cmux-ci run --sign-in` profile a step needs. pair-e2e signs both apps in to the dev Cloud; with no
    session it falls back to CMUX_UITEST_STACK_EMAIL/PASSWORD or ~/.secrets/cmuxterm-dev.env, which fleet Macs
    do not hold, so an unsigned pair-e2e exits 1 at pairing ("DEBUG dev credential: set ...") after a
    45-minute Mac build (#59658 attempt 7, step 9c79c4ec8782598d8441941a).
    The session is minted on the submitting machine (cmux-ci's signin_session), so this signs in only where that
    machine holds the agent account. main() stops before any step when a pair-e2e would go unsigned
    (unsigned_pair), so no Mac build is spent on a step that can only fail at pairing; the automatic run
    (cmux-next-ios-verify-auto.yml) holds the account from the repository's CMUX_DOGFOOD_STACK_* pair."""
    if step["mode"] != "pair-e2e":
        return None
    return "agent" if has_agent_account() else None


AGENT_KEYS = ("CMUX_UITEST_STACK_EMAIL", "CMUX_UITEST_STACK_PASSWORD")
AGENT_FILES = (".secrets/cmuxterm-dev.env", ".secrets/cmux.env")  # cmux-ci signin_session.SECRET_FILES


def has_agent_account(environ=os.environ, home: str | None = None) -> bool:
    """Whether `cmux-ci run --sign-in agent` can mint a session here: both agent keys in the environment, or in
    one of the secrets files it reads. Reads names only; never returns a value."""
    if all(environ.get(k) for k in AGENT_KEYS):
        return True
    for rel in AGENT_FILES:
        try:
            text = (Path(home or Path.home()) / rel).read_text()
        except OSError:
            continue
        names = {line.split("=", 1)[0].strip().removeprefix("export ").strip()
                 for line in text.splitlines() if "=" in line and line.split("=", 1)[1].strip()}
        if all(k in names for k in AGENT_KEYS):
            return True
    return False


UNSIGNED_EXIT = 3  # main(): a pair-e2e would go unsigned; nothing ran and nothing is posted
QUEUED_EXIT = 75  # main(): a step was still queued at IOS_VERIFY_QUEUE_TIMEOUT_S; it keeps its place, nothing is posted
# cmux-ci run exits 75 when --queue-timeout passes before the step leaves the queue. Over 12 h to 01:24Z 11-29, 39
# auto runs held a mac-gateway runner to the 150 min job timeout waiting on the simulator class (p90 queue wait
# 273-295 min), 4657 runner-minutes; no run that verified anything took over 60 min. A queued step is no verdict:
# a failing record would turn the cmux/ios-fast gate red for a head nothing judged, so the gate stays pending.


DETACHED_EXIT = 76  # main(): every unfinished step was left in the fleet queue detached; nothing is posted yet
# Over 23:10-03:10Z on 11-29, 46 of 197 auto runs held a mac-gateway runner to the 150 min job timeout waiting on the
# simulator class (cmux-ci: class simulator p90 queue wait 315 min over 24 h); the 60 min IOS_VERIFY_QUEUE_TIMEOUT_S
# bound still spent ~14k runner-min/day verifying nothing. With IOS_VERIFY_DETACH=1 a step goes `cmux-ci run
# --report-check NAME --detach`: the client exits once the controller has it, and the controller posts check run
# NAME (REPORT_CHECK_PREFIX) on the head when the step ends. That check_run completed event dispatches this verify
# again (cmux-next-ios-verify-auto.yml#resume, on main: check_run runs only the default branch's workflows), which finds
# the finished step by its key and posts the record. A queued step with a report check survives the orphan sweep
# (cmuxterm-hq build-fleet/cmd/controller/orphan_drop.go), so nothing waits on a runner meanwhile.
REPORT_CHECK_PREFIX = "cmux ios verify step"
REPORT_CHECK_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9 ._()/:+-]{0,99}$")  # ci-client.py, report_check.go
DONE_STATES = {"done"}
DEAD_STATES = {"cancelled", "canceled", "failed", "error", "lost", "superseded", "dropped", "expired"}
RESUBMITS = 3  # a step cancelled under its key (a superseded or dropped queue place) is sent again at most this often


STALE_TOOLING_EXIT = 4  # main(): --no-merge-base on a head older than a fix to the simulator tooling it would run
# The simulator steps run at --ref HEAD (cmux-ci run takes one ref), so cmux-next-ios-sim.sh and the pair harness are
# the head's copies even when this loop is the base's (cmux-next-ios-verify-auto.yml). cmux#62242 at 964d43e3 forked
# before cmux#65147: a 71 min Mac app build, then pair-e2e failed at its credential, a fix the base already had.
STEP_TOOLING = (SIM_SCRIPT, "scripts/ci/cmux_next_pair_e2e.py")  # what a simulator step runs at --ref HEAD
LOOP_TOOLING = ("scripts/ci/ios_verify.py", "scripts/ci/proof_record.py")  # what this loop runs, wherever it runs from
SIM_TOOLING = STEP_TOOLING + LOOP_TOOLING
# The loop's own files count only when the loop is the head's copy (a run from the head checkout, no --scripts-at).
# With --scripts-at the loop runs from this checkout (feat-cmux-next in cmux-next-ios-verify-auto.yml), so a base
# change to ios_verify.py or proof_record.py is already in what runs. Counting them anyway refused #54206 eight times
# in a day (runs 46250980788, 46255168145, 46260121483, 46274049238): the base changes ios_verify.py about hourly,
# so a PR could never merge the base fast enough, and each refusal ended green with nothing re-requested.


def tooling_for(scripts_at: Path | None) -> tuple[str, ...]:
    """The tooling files whose head copy this run would execute: the steps' always, the loop's only from the head."""
    return STEP_TOOLING if scripts_at is not None else SIM_TOOLING


def stale_tooling(head: str, base_ref: str, files: tuple[str, ...] = SIM_TOOLING) -> list[str]:
    """The simulator tooling files the base changed after HEAD forked that HEAD's copy still lacks: a run at HEAD
    would spend Mac hours on the old harness. A file the head already carries as the base has it does not count."""
    fork = git("merge-base", base_ref, head, check=False)
    if not fork:
        return []
    changed = git("diff", "--name-only", fork, base_ref, "--", *files, check=False).split()
    if len(changed) > 1 and git is _ORIG_GIT:
        specs = [f"{head}:{f}" for f in changed] + [f"{base_ref}:{f}" for f in changed]
        ids = _batch_object_ids(specs)
        if ids is not None:
            half = len(changed)
            return [f for i, f in enumerate(changed) if ids[i] != ids[half + i]]
    return [f for f in changed
            if git("rev-parse", "-q", "--verify", f"{head}:{f}", check=False)
            != git("rev-parse", "-q", "--verify", f"{base_ref}:{f}", check=False)]


def head_edited(head: str, base_ref: str, files: list[str]) -> list[str]:
    """Of FILES, the ones HEAD itself changed since it forked from BASE_REF: a harness edit of the PR's own that the
    base also changed, so running either copy tests something the merge will not have."""
    fork = git("merge-base", base_ref, head, check=False)
    if not fork:
        return list(files)
    if len(files) > 1 and git is _ORIG_GIT:
        specs = [f"{head}:{f}" for f in files] + [f"{fork}:{f}" for f in files]
        ids = _batch_object_ids(specs)
        if ids is not None:
            half = len(files)
            return [f for i, f in enumerate(files) if ids[i] != ids[half + i]]
    return [f for f in files
            if git("rev-parse", "-q", "--verify", f"{head}:{f}", check=False)
            != git("rev-parse", "-q", "--verify", f"{fork}:{f}", check=False)]


# The automatic run (--scripts-at) goes on past base-only step tooling changes. Refusing them made a merge-the-base
# treadmill: feat-cmux-next changes cmux-next-ios-sim.sh several times a day (#67715 merged at 15:14Z, one minute after
# #54206 merged the base at ae42bdcb, which its verify then refused as well), so a PR could rarely reach a verify. The
# head carries the harness as it forked; a fail on a fix the base has since gained is a red record its owner reads,
# and that costs one run where the refusal cost the PR every run. A head that edited a step file the base also changed
# still refuses: its copy and the base's differ in ways the merge decides.
def auto_tolerates(head: str, base_ref: str, stale: list[str]) -> bool:
    return SCRIPTS_AT is not None and bool(stale) and not head_edited(head, base_ref, stale)


def unsigned_pair(steps: list[dict], reused: dict) -> list[str]:
    """The pair-e2e steps this run would send unsigned (not read back with --from-step). Each builds the Mac app
    (45-60 min on a fleet Mac) and then exits 1 at pairing, so a proof with one can only fail: cmux#59658 attempt 7
    and cmux#56372 (step bc44f3331ab09c7100d021ea) each spent a Mac build and hours of simulator queue to learn it."""
    return [s["name"] for s in steps if s["mode"] == "pair-e2e" and s["name"] not in reused and not sign_in(s)]


def step_key(step: dict, head: str, pr: int, strict: bool = False, attempt: str = "1") -> str:
    """Identify one simulator submission by its work, keeping its head and shard visible in fleet logs.

    The worker is part of the key only under --pin-strict, where the host is the evidence: the same work
    sent to two workers is one step, and the fleet's idempotency key dedupes it instead of
    queueing it twice (ios-sim-queue red, 11-27: pairs c71f2d2b1a45/dc356492a3bf, 7f3a4f1e9b47/45c3414ad5f8).
    The digest leaves the head out (the key's full-sha head field carries it), so a newer head's step matches the older
    queued one "commits aside" and cmux-ci's supersede replaces it rather than queueing both."""
    shard = step["name"].split(":", 1)[0].replace(" ", "").replace("/", "of")
    work = [SIM_SCRIPT, ARTIFACT, step["args"], strict, attempt]
    if step.get("inputs"):
        work.append(sorted(step["inputs"].items()))
    if sign_in(step):  # a signed-in step is new work: never reuse the unsigned step that failed on its credential
        work.append(f"sign-in={sign_in(step)}")
    workload = json.dumps(work, separators=(",", ":"))
    digest = hashlib.sha256(workload.encode()).hexdigest()[:32]
    pinned = f"-{step['worker']}" if strict else ""
    return f"ios-verify-{pr}-{head}-{step['mode']}-{shard}{pinned}-{digest}"


def stream(cmd: list[str], tag: str, env: dict | None = None, timeout: float | None = None) -> tuple[int, str]:
    """Run CMD, echo each line to stderr as "[TAG] line" while it runs, and return its exit code and output. A
    capture-only run printed nothing until the step ended, so a step waiting in the fleet queue (a pinned worker busy
    with a runner job) looked hung: two proofs sat silent for 90 min and ended at the caller's timeout, exit 124.
    With TIMEOUT (seconds), CMD's whole process group is killed at it and the exit is 124."""
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, bufsize=1,
                         env=env, cwd=REPO_ROOT if env is not None else None, start_new_session=timeout is not None)
    cut = []
    timer = None
    if timeout is not None:
        def kill() -> None:
            cut.append(True)
            try:
                os.killpg(p.pid, 9)
            except (ProcessLookupError, PermissionError):
                pass
        timer = threading.Timer(max(timeout, 0), kill)
        timer.daemon = True
        timer.start()
    lines = []
    try:
        for line in p.stdout:
            lines.append(line)
            print(f"[{tag}] {line}", end="", file=sys.stderr, flush=True)
        code = p.wait()
    finally:
        if timer is not None:
            timer.cancel()
    return (124 if cut else code), "".join(lines)


# The controller refuses a step pinned (--target-worker) to a host a fleet registry reservation lease holds for another
# account: "fleet registry reservation lease-...: nothing is moved to or tested on it ... omit target_worker so the job
# places on the rest of the fleet". A worker hint was then a FAIL unrelated to the PR (cmux/ios-fast red on a lease).
LEASE_REFUSAL = re.compile(r"reservation lease|omit target_worker", re.I)
# A controller older than `slim` refuses the step before it runs: `invalid ci-step: ... got "slim"` (2026-11-29,
# cmux#63286's proof: every shard refused, the verify failed with nothing run).
SLIM_REFUSAL = re.compile(r'invalid ci-step:.*got "slim"')


def short(host: str | None) -> str:
    return (host or "").split(".")[0]


def leased_hosts() -> set[str]:
    """Short names of the hosts an active fleet lease holds (`cmux-ci lease list --json --active`), or an empty set
    when the controller cannot say: the refusal check in run_step still catches a lease this read missed."""
    try:
        p = run_bounded(["cmux-ci", "lease", "list", "--json", "--active"], capture_output=True, text=True,
                           timeout=60)
        rows = (json.loads(p.stdout or "{}").get("leases") or []) if p.returncode == 0 else []
    except (OSError, subprocess.SubprocessError, ValueError, AttributeError):
        return set()
    return {short(h) for r in rows if isinstance(r, dict) for h in (r.get("hosts") or []) if h}


def placements_for(step: dict, workers: list[str], strict: bool, leased: set[str]) -> list[str | None]:
    """Where STEP may run, in order. Under --pin-strict, only its named worker (the host is the evidence). Otherwise
    its worker hint, then the other named workers, skipping any a lease holds, then unpinned fleet placement."""
    if strict or not step["worker"]:
        return [step["worker"]]
    order = [step["worker"], *(w for w in workers if w != step["worker"])]
    return [w for w in order if short(w) not in leased] + [None]


# Slot route (Leo, 2026-11-29, on the iOS dev loop: "IMPROVE ALL OF THEM"). The fleet `simulator` queue waited 215 min p50
# for a `test` step over the day to 02:09Z 11-29 (319 steps, 14 min p50 run), while the ios-live slots on the same
# Macs sat free: a slot lease is the admission, with no fleet queue. `--via slot` (or auto, the default) runs each
# `test` shard as `ios-live test` on a slot of its own, warm, and falls back to the fleet when no slot is free or
# the slot's tooling fails before the test ran. pair-e2e (two signed-in apps) and pinned runs stay on the fleet.
IOS_LIVE = REPO_ROOT / "scripts" / "ios-live" / "ios-live"
SLOT_DONE = re.compile(r"^ios-live: test (\S+) exit (\d+); waited (\S+) s for the slot, ran (\S+) s; .*evidence: (\S+)$", re.M)
SLOT_HOST = re.compile(r"^ios-live: test \S+ on (\S+?)/\S+ at ", re.M)


def via_mode(arg: str | None, environ=os.environ) -> str:
    v = (arg or environ.get("CMUX_IOS_VERIFY_VIA") or "auto").strip()
    return v if v in ("auto", "slot", "fleet") else "auto"


# A slot test streamed with no bound: when it hung or ran long, the verify job held its mac-gateway runner to the
# 150 min timeout and was cancelled with no record (run 46294030573, 11-29 18:15-20:44Z; cmux ios verify jobs were
# 61 of the 261 runner-h/day cancelled after start in 18-21Z 11-29). A slot test runs 14 min p50. Now it stops at
# SLOT_TEST_S, or IOS_VERIFY_SLOT_LEAVE_S before the job's deadline (JOB_END_EPOCH), whichever is first; the lease
# is dropped and the shard goes to the fleet, which detaches under IOS_VERIFY_DETACH instead of holding the runner.
SLOT_TEST_S = int(os.environ.get("IOS_VERIFY_SLOT_TEST_S") or 2700)
# A slot step's exits that are no verdict on the change, as the build-fleet controller reads a simulator step's
# (sim_stop_on_red.go simNoVerdictExits): 69 and 75 the script's own (75: SwiftPM never resolved, or a full disk,
# scripts/ci/ios_sim_enospc.py), 124 a timeout, 137 and 143 a kill. Such a shard goes to the fleet, never "fail".
# scripts/ci/ios_sim_run.py SLOT_NO_VERDICT is the same set.
SLOT_NO_VERDICT = {69, 75, 124, 137, 143}
SLOT_LEAVE_S = int(os.environ.get("IOS_VERIFY_SLOT_LEAVE_S") or 600)


def slot_bound(now: float | None = None) -> int:
    """Seconds a slot test may run: SLOT_TEST_S, cut to SLOT_LEAVE_S before JOB_END_EPOCH when that is set."""
    bound = SLOT_TEST_S
    end = (os.environ.get("JOB_END_EPOCH") or "").strip()
    if end.isdigit():
        bound = min(bound, int(end) - int(time.time() if now is None else now) - SLOT_LEAVE_S)
    return bound


def slot_owner(step: dict, pr: int, attempt: str) -> str:
    digest = hashlib.sha256(step["name"].encode()).hexdigest()[:8]
    return f"ios-verify/{pr}/{digest}/{attempt}"


def slot_step(step: dict, head: str, pr: int, attempt: str = "1") -> dict | None:
    """STEP run as `ios-live test` on a slot of its own, or None when it could not run there (no free slot, a slot
    tooling failure before the test ran): the caller then sends it to the fleet."""
    # test and build (the plan's only modes a slot takes; pair-e2e needs two signed-in apps, the fleet's).
    if step["mode"] not in ("test", "build") or not IOS_LIVE.is_file():
        return None
    env = {**os.environ, "IOS_LIVE_OWNER": slot_owner(step, pr, attempt)}
    bound = slot_bound()
    if bound < 60:
        print(f"ios verify: {step['name']}: {bound} s left before the job's deadline, too little for a slot test; "
              "the fleet runs it", file=sys.stderr, flush=True)
        return None
    t0 = time.monotonic()
    try:
        take = run_bounded([str(IOS_LIVE), "lease", "take", "120"], cwd=REPO_ROOT, env=env,
                              capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as e:
        print(f"ios verify: {step['name']}: no ios-live slot ({e}); the fleet runs it", file=sys.stderr, flush=True)
        return None
    if take.returncode:
        print(f"ios verify: {step['name']}: no free ios-live slot ({take.stderr.strip()[-200:]}); the fleet runs it",
              file=sys.stderr, flush=True)
        return None
    try:
        code, text = stream([str(IOS_LIVE), "test", "--ref", head, *step["args"]], step["name"], env=env,
                            timeout=bound)
    finally:
        # A lease drop that hangs or fails must not throw away the test that already ran: the lease ends at its
        # own expiry (lease take MIN), so a failed drop only holds the slot until then (cmux#71236).
        try:
            run_bounded([str(IOS_LIVE), "lease", "drop"], cwd=REPO_ROOT, env=env, capture_output=True, timeout=300)
        except (OSError, subprocess.TimeoutExpired) as e:
            print(f"ios verify: {step['name']}: dropping the ios-live lease failed ({e}); it expires on its own",
                  file=sys.stderr, flush=True)
    if code == 124 and not SLOT_DONE.search(text):
        print(f"ios verify: {step['name']}: the slot test ran past its {bound} s bound and was stopped; the fleet "
              "runs it", file=sys.stderr, flush=True)
        return None
    done = SLOT_DONE.search(text)
    if not done:
        print(f"ios verify: {step['name']}: the slot gave no result (exit {code}); the fleet runs it",
              file=sys.stderr, flush=True)
        return None
    host = SLOT_HOST.search(text)
    rc = int(done.group(2))
    if rc in SLOT_NO_VERDICT:
        print(f"ios verify: {step['name']}: the slot's step gave no verdict (exit {rc}: a host fault such as a full "
              "disk); the fleet runs it", file=sys.stderr, flush=True)
        return None
    evidence = REPO_ROOT / done.group(5) / "evidence.zip"
    return {"name": step["name"], "mode": step["mode"], "worker": host.group(1) if host else None,
            "args": step["args"], "step": None, "route": "ios-live slot", "run_id": done.group(1),
            "evidence": str(evidence) if evidence.is_file() else None,
            "result": "pass" if rc == 0 else "fail", "exit": rc, "seconds": round(time.monotonic() - t0),
            "slot_wait_s": done.group(3), "run_s": done.group(4), "tail": text.strip()[-400:]}


def run_step(step: dict, head: str, pr: int, strict: bool, attempt: str = "1",
             workers: list[str] | None = None, leased: set[str] | None = None, queue_s: int | None = None,
             via: str = "fleet") -> dict:
    """Run STEP on the first placement the controller takes. A placement refused for a reservation lease (and only
    that refusal) moves to the next; under --pin-strict the refusal is the result. VIA slot or auto first tries an
    ios-live slot (slot_step), unless the run is pinned."""
    if via in ("slot", "auto") and not strict and not step["worker"] and not step.get("inputs"):
        run = slot_step(step, head, pr, attempt)
        if run is not None:
            return run
    refused = []
    for where in placements_for(step, workers or [], strict, leased or set()):
        # A fallback gets its own key: off --pin-strict the key leaves the worker out, so the refused step's key
        # would dedupe the retry back onto the refusal.
        tries = attempt if not refused else f"{attempt}-fallback{len(refused)}"
        run = dispatch_step({**step, "worker": where}, head, pr, strict, tries, queue_s)
        if run["result"] in ("fail", "error") and step.get("inputs") and UI_PRODUCTS_REFUSAL.search(run["tail"]):
            print(f"ios verify: {step['name']}: the controller refused shared ui-products; sending it to build locally",
                  file=sys.stderr, flush=True)
            step = {k: v for k, v in step.items() if k != "inputs"}
            step["args"] = strip_ui_products(step["args"])
            run = dispatch_step({**step, "worker": where}, head, pr, strict, f"{tries}-noproducts", queue_s)
        if run["result"] == "fail" and "slim" in step["args"] and SLIM_REFUSAL.search(run["tail"]):
            # The head's script takes `slim` but the live controller's ci-step check does not yet (it validates the
            # words before any Mac runs): the same step without it packs a bigger artifact and is the same work.
            print(f"ios verify: {step['name']}: the controller does not take `slim` yet; sending it without",
                  file=sys.stderr, flush=True)
            step = {**step, "args": unslim(step["args"])}
            run = dispatch_step({**step, "worker": where}, head, pr, strict, f"{tries}-noslim", queue_s)
        if strict or where is None or run["result"] in ("pass", "queued", "detached") or not LEASE_REFUSAL.search(run["tail"]):
            run["refused_workers"] = refused
            return run
        print(f"ios verify: {step['name']}: {where} is held by a reservation lease; trying the next placement",
              file=sys.stderr, flush=True)
        refused.append(where)
    return run


# A signed-in pair-e2e step had no bound: its client must follow it (cmux-ci --sign-in), so it was never parked, and
# it held a mac-gateway runner to the 150 min job timeout. Run 46305556466 (cmux#64126, 11-29 20:16-22:46Z): 75 min
# in the simulator queue, a 9 min build, then 62 min with no output after app launch, cancelled with nothing posted.
# Cancelled `cmux ios verify` jobs were 4,835 runner-min/day (NOW, 11-29 22:30Z). Now the step's run stops at
# SIGNED_RUN_S from its claim (cmux-ci --timeout; compile excluded), and with IOS_VERIFY_SIGNED_QUEUE_S its queue wait
# is bounded too: past it the step is cancelled and this exits QUEUED_EXIT, so the next run re-sends it.
SIGNED_RUN_S = int(os.environ.get("IOS_VERIFY_SIGNED_RUN_S") or 2700)
# An unsigned test step declared no run time, so the controller held it to 3x the simulator class p90 (674 s, floor
# 10 min): cmux#80154's steps 18b1fde770a6fe00f0c717b1 and eca86a1e passed their kit tests (27/27, 7/7) and were
# cancelled in the UI suite at 34m0s on a fleet Mac, past that 33m42s bound. A declared --timeout raises the measured
# bound to itself (compile excluded), so a kit+UI+video run gets the time it needs and still stops at a hang.
TEST_RUN_S = int(os.environ.get("IOS_VERIFY_TEST_RUN_S") or 3600)


def signed_queue_s(environ=os.environ) -> int:
    """Seconds a signed-in step may wait in the fleet queue (IOS_VERIFY_SIGNED_QUEUE_S); unset: no bound, as before."""
    raw = (environ.get("IOS_VERIFY_SIGNED_QUEUE_S") or "").strip()
    return int(raw) if raw.isdigit() else 0


def queue_timeout(environ=os.environ) -> int | None:
    """Seconds a step may wait in the fleet queue (IOS_VERIFY_QUEUE_TIMEOUT_S); unset or not a positive int: no
    bound, the client waits as it always did."""
    raw = (environ.get("IOS_VERIFY_QUEUE_TIMEOUT_S") or "").strip()
    return int(raw) if raw.isdigit() and int(raw) > 0 else None


def step_queue_bound(steps: list[dict], reused: dict, flag: int | None, environ=os.environ) -> int:
    """Seconds an unsigned step may wait in the fleet queue before it parks (0: no bound).

    No signed-in step: --queue-timeout, else IOS_VERIFY_QUEUE_TIMEOUT_S. A signed-in pair-e2e step needs this client
    to follow it until the worker takes its session (cmux-ci --sign-in) and waits to signed_queue_bound, not this
    bound (dispatch_step), so its run keeps the others waiting longer than the short flag, but still to
    IOS_VERIFY_QUEUE_TIMEOUT_S, never unbounded: run 46229212428
    (11-29 05:27Z) held a gateway Mac 150 min to its timeout-minutes, cancelled with nothing posted, while one unsigned
    shard sat 130 min in the fleet queue and the signed step had already been refused at 05:28. Parked, the head's
    next run reuses each step that ran by its key.
    """
    fallback = queue_timeout(environ) or 0
    if any(sign_in(s) for s in steps if s["name"] not in reused):
        return fallback
    return fallback if flag is None else max(flag, 0)


# #69034's IOS_VERIFY_SIGNED_QUEUE_S is a fixed wait; a verify step that starts late in its job (a slot try, the base
# merge, a rate-limit wait) could still be taken too late to finish: job 141518316374 was taken after 102 min and cut
# 36 min into its test at the 150 min timeout-minutes. The wait is also clamped to SIGNED_RUN_S plus SIGNED_BUILD_S
# (the build, which --timeout does not count) before the job's deadline (JOB_END_EPOCH).
SIGNED_BUILD_S = int(os.environ.get("IOS_VERIFY_SIGNED_BUILD_S") or 900)


def signed_queue_bound(now: float | None = None, environ=os.environ) -> int | None:
    """Seconds a signed-in step may wait in the fleet queue: signed_queue_s, clamped to leave SIGNED_RUN_S and
    SIGNED_BUILD_S before JOB_END_EPOCH (0 or less: no time to run it in this job). None: neither is set, no bound."""
    fixed = signed_queue_s(environ) or None
    end = (environ.get("JOB_END_EPOCH") or "").strip()
    if not end.isdigit():
        return fixed
    left = int(end) - int(time.time() if now is None else now) - SIGNED_RUN_S - SIGNED_BUILD_S
    return left if fixed is None else min(fixed, left)


# A signed step waited its whole bound and was cancelled whenever the simulator queue ran longer than it: the
# cancel drops its queue place, so the requeue's next run starts at the back again. 11-30 (1,000 runs, ~4.3 h): 30
# runs held a mac-gateway runner ~62 min each (1,952 of 3,138 dispatched runner-min) and parked with nothing posted,
# while the controller reported a 16,649 s simulator p90 queue wait. When that p90 is over SIGNED_P90_FACTOR times
# the bound the step is not sent and the run parks at once (QUEUED_EXIT); an unread status sends it as before.
# IOS_VERIFY_SIGNED_P90_PARK=1 (the auto workflow) turns it on; a hand run sends as it always did.
SIGNED_P90_FACTOR = float(os.environ.get("IOS_VERIFY_SIGNED_P90_FACTOR") or 2)
FLEET_CONTROLLER = fleet_config.controller()  # scripts/ci/fleet_config.py: read from private config at run time, never written here


def controller_url(environ=os.environ) -> str:
    """The fleet controller: FLEET_CONTROLLER, CMUX_CI_CONTROLLER, the fleet client's client.json, else the fleet's."""
    for name in ("FLEET_CONTROLLER", "CMUX_FLEET_CONTROLLER", "CMUX_CI_CONTROLLER"):
        if (environ.get(name) or "").strip():
            return environ[name].strip().rstrip("/")
    try:
        config = Path.home() / ".local/share/cmux-fleet-client/client.json"
        found = str(json.loads(config.read_text()).get("controller") or "").strip()
    except (OSError, ValueError, AttributeError):
        found = ""
    return (found or FLEET_CONTROLLER).rstrip("/")


def simulator_p90(read=None, environ=os.environ) -> float | None:
    """The controller's simulator-class p90 queue wait in seconds (/v1/status), or None when unread."""
    url = f"{controller_url(environ)}/v1/status"
    try:
        if read is None:
            import deadline_http  # HERE is on sys.path
            body = deadline_http.request(url, 10, raise_errors=True)[1]
        else:
            body = read(url)
        value = float(json.loads(body)["step_queue_wait_p90_seconds"]["simulator"])
    except Exception:
        return None
    return value if value >= 0 and value != float("inf") else None


def signed_queue_futile(bound: int | None, p90: float | None) -> bool:
    """True when the simulator queue's p90 wait is over SIGNED_P90_FACTOR times a signed step's queue bound."""
    return bool(bound and bound > 0 and p90 is not None and p90 > SIGNED_P90_FACTOR * bound)


def signed_key_fresh(step: dict, head: str, pr: int, strict: bool, attempt: str) -> bool:
    """True when the controller holds no step under this signed key (a send would start at the back of the queue);
    False when it does or the head's jobs are unread."""
    jobs = head_jobs(head)
    return jobs is not None and not keyed_job(jobs, step_key(step, head, pr, strict, attempt))


def cancel_step(step_id: str, why: str) -> bool:
    """`cmux-ci cancel STEP_ID`; True when the controller took it."""
    try:
        p = run_bounded(["cmux-ci", "cancel", step_id, "--reason", f"cmux ios verify: {why}"],
                           capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.SubprocessError):
        return False
    print(f"ios verify: cancelled step {step_id} ({why})" if p.returncode == 0 else
          f"ios verify: could not cancel step {step_id} ({why}): {(p.stderr or p.stdout).strip()[-200:]}",
          file=sys.stderr, flush=True)
    return p.returncode == 0


def signed_attempt(step: dict, head: str, pr: int, strict: bool, attempt: str) -> str | None:
    """The attempt a signed-in STEP is sent under, or None when every key is spent.

    The controller answers a key with the step it already has, cancelled or done (main.go existingStep and
    archivedStep), so a signed step this verify cancelled at its bound, or one orphaned when a job was cancelled,
    would come back under its old key as a fail. A key whose step finished after the worker took its session
    (sign_in_taken) is the verdict and is kept. One still queued or running has no client attached (this run is the
    only verify of this head: the workflow's concurrency group cancels the older one), so it can only build and fail
    without its session: it is cancelled, and the next key is used. A head whose jobs are unread keeps ATTEMPT."""
    jobs = head_jobs(head)
    if jobs is None:
        return attempt
    for n in range(RESUBMITS + 1):
        tries = attempt if n == 0 else f"{attempt}-signed{n}"
        job = keyed_job(jobs, step_key(step, head, pr, strict, tries))
        if not job:
            return tries
        state = str(job.get("state") or "")
        if state in DONE_STATES | DEAD_STATES:
            if job.get("sign_in_taken") and state not in ("cancelled", "canceled", "superseded", "dropped", "expired"):
                return tries
            continue
        if job.get("sign_in_taken"):
            return tries  # it holds its session: following it again needs none, and its exit is the verdict
        cancel_step(str(job.get("id")), f"signed step {state or 'open'} with no client attached")
    return None


def detach_on(environ=os.environ) -> bool:
    """IOS_VERIFY_DETACH=1: steps without --sign-in go detached (DETACHED_EXIT); unset: the client waits as before."""
    return (environ.get("IOS_VERIFY_DETACH") or "").strip() == "1"


_DETACH_CLIENT: list[bool] = []


def client_detaches() -> bool:
    """Whether this cmux-ci takes `run --detach` (an older gateway client does not: it then waits as before)."""
    if not _DETACH_CLIENT:
        try:
            p = run_bounded(["cmux-ci", "run", "--help"], capture_output=True, text=True, timeout=60)
            _DETACH_CLIENT.append(p.returncode == 0 and "--detach" in p.stdout and "--report-check" in p.stdout)
        except (OSError, subprocess.SubprocessError):
            _DETACH_CLIENT.append(False)
    return _DETACH_CLIENT[0]


def report_check_name(step: dict) -> str:
    """The check run the controller posts for STEP: REPORT_CHECK_PREFIX and the step's name, in the allowed set."""
    tail = re.sub(r"[^A-Za-z0-9 ._()/:+-]+", "-", step["name"]).strip(" -")
    name = f"{REPORT_CHECK_PREFIX} {tail}"[:100].rstrip()
    return name if REPORT_CHECK_NAME.fullmatch(name) else REPORT_CHECK_PREFIX


def head_jobs(head: str) -> list[dict] | None:
    """Every fleet job on HEAD, hot and archived (`cmux-ci status --ref`, one small read), or None when unread."""
    try:
        p = run_bounded(["cmux-ci", "status", "--ref", head], capture_output=True, text=True, timeout=120)
        jobs = json.loads(p.stdout) if p.returncode == 0 else None
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    if isinstance(jobs, dict):
        jobs = jobs.get("jobs")
    return [j for j in jobs if isinstance(j, dict)] if isinstance(jobs, list) else None


def keyed_job(jobs: list[dict], key: str) -> dict | None:
    """The newest job sent under step key KEY."""
    mine = [j for j in jobs if j.get("step_key") == key]
    return max(mine, key=lambda j: str(j.get("created_at") or "")) if mine else None


def step_result(step: dict, job: dict, result: str, tail: str) -> dict:
    return {"name": step["name"], "mode": step["mode"], "worker": job.get("worker") or step["worker"],
            "args": step["args"], "step": job.get("id"), "result": result, "exit": job.get("exit_code"),
            "seconds": 0, "tail": tail}


def detached_step(step: dict, head: str, pr: int, strict: bool, attempt: str, jobs: list[dict]) -> dict:
    """STEP without a runner waiting on it. Its job at this key that finished is its verdict; one still queued or
    running stays detached (a resumed verify re-sends nothing); none, or only a cancelled one, is sent detached."""
    for n in range(RESUBMITS + 1):
        tries = attempt if n == 0 else f"{attempt}-resubmit{n}"
        key = step_key(step, head, pr, strict, tries)
        job = keyed_job(jobs, key)
        state = str((job or {}).get("state") or "")
        if job and state in DONE_STATES:
            ok = job.get("exit_code") == 0
            return step_result(step, job, "pass" if ok else "fail",
                               f"read from finished step {job.get('id')} ({state}, exit {job.get('exit_code')})")
        if job and state not in DEAD_STATES:
            print(f"ios verify: {step['name']}: step {job.get('id')} is {state or 'open'} in the fleet; detached, its "
                  f"check run carries the verdict", file=sys.stderr, flush=True)
            return step_result(step, job, "detached", f"step {job.get('id')} still {state or 'open'}")
        if not job:
            return dispatch_step(step, head, pr, strict, tries, detach=True)
    return step_result(step, job or {}, "fail", f"cancelled {RESUBMITS + 1} times under its key; not sent again")


def dispatch_step(step: dict, head: str, pr: int, strict: bool, attempt: str = "1",
                  queue_s: int | None = None, detach: bool = False) -> dict:
    if not detach and detach_on() and not sign_in(step) and client_detaches():
        jobs = head_jobs(head)
        if jobs is not None:
            return detached_step(step, head, pr, strict, attempt, jobs)
    signed_wait = None
    if sign_in(step) and not detach:
        signed_wait = signed_queue_bound()
        tries = signed_attempt(step, head, pr, strict, attempt) if signed_wait is not None else attempt
        p90 = (simulator_p90() if os.environ.get("IOS_VERIFY_SIGNED_P90_PARK") == "1" and tries is not None
               and signed_wait and signed_wait > 0 else None)
        # A key the controller already holds (a verdict, a session the worker took) is read, never parked.
        futile = signed_queue_futile(signed_wait, p90) and signed_key_fresh(step, head, pr, strict, tries)
        if tries is None or futile or (signed_wait is not None and signed_wait <= 0):
            why = (f"its keys are spent ({RESUBMITS + 1} sent)" if tries is None else
                   f"the simulator queue's p90 wait is {int(p90)} s, over {SIGNED_P90_FACTOR:g}x its {signed_wait} s "
                   "bound" if futile else
                   f"the job's deadline leaves under the {SIGNED_RUN_S + SIGNED_BUILD_S} s it builds and runs")
            if tries is None:
                return step_result(step, {}, "error", f"signed step not sent: {why}")
            print(f"ios verify: {step['name']}: not sent, {why}; parked for the next run", file=sys.stderr, flush=True)
            return step_result(step, {}, "queued", f"signed step not sent: {why}")
        attempt = tries
    cmd = ["cmux-ci", "run", "--class", "simulator", "--script", SIM_SCRIPT, "--ref", head,
           "--key", step_key(step, head, pr, strict, attempt)]
    if step["mode"] != "ui-build":
        cmd += ["--sim-features", "none"]
    cmd += ["--artifact", ARTIFACT, "--priority", "agent",
            "--reason", f"cmux ios verify #{pr}"]
    for in_name, in_val in sorted((step.get("inputs") or {}).items()):
        cmd += ["--input", f"{in_name}={in_val}"]
    label = xcode_label()
    if label:
        cmd += ["--label", label]
    if step["worker"]:
        cmd += ["--target-worker", step["worker"]]
    if strict:
        cmd.append("--pin-strict")
    if sign_in(step):
        cmd += ["--sign-in", sign_in(step)]
    elif step["mode"] == "pair-e2e":
        print(f"ios verify: {step['name']}: no agent account on this machine, so the step goes unsigned and fails "
              "at pairing on a fleet Mac with no dev credential; run it from a machine with "
              "~/.secrets/cmuxterm-dev.env (CMUX_UITEST_STACK_EMAIL/_PASSWORD)", file=sys.stderr, flush=True)
    for a in step["args"]:
        cmd += ["--arg", a]
    wait = None if detach else queue_timeout() if queue_s is None else max(queue_s, 0)
    if detach:
        cmd += ["--report-check", report_check_name(step), "--detach"]
    elif sign_in(step):
        wait = signed_wait or 0
        if wait:
            cmd += ["--queue-timeout", str(wait)]
    elif wait:
        cmd += ["--queue-timeout", str(wait)]
    else:
        wait = 0
    cmd += ["--timeout", str(SIGNED_RUN_S if sign_in(step) else TEST_RUN_S)]
    t0 = time.monotonic()
    # CMUX_CI_PR names the PR to cmux-ci: where the controller is out of reach (a 429, a Freestyle lane) its broker
    # route runs the PR's head only with the number, and a detached checkout of the head has no branch to read it
    # from (2026-11-29: cmux#66373's proof, attempt r3, refused "not a commit of main" on all four steps).
    # One submission per step: two merges each kept their own stream() call here, so every step was sent twice.
    code, text = stream(cmd, step["name"], {**os.environ, "CMUX_CI_PR": str(pr)})
    receipt = detach_receipt(text) if detach and code == 0 else None
    m = BROKER_ID.search(text) or STEP_ID.search(text)
    sid = (receipt or {}).get("id") or (m.group(1) if m else None)
    run = {"name": step["name"], "mode": step["mode"], "worker": step["worker"], "args": step["args"],
           "step": sid,
           # A controller without check runs makes a --detach client wait for the step instead: its exit is then
           # the step's verdict, as without --detach.
           "result": "detached" if receipt else
                     "queued" if wait and code == QUEUED_EXIT else run_result(code, bool(sid)),
           "exit": code, "seconds": round(time.monotonic() - t0), "tail": text.strip()[-400:]}
    if run["result"] == "error":
        run["reason"] = not_run_reason(text)
    if run["result"] == "queued" and sign_in(step) and sid:
        # Its sign-in session is delivered only by this client, so a signed step left queued would later run
        # unsigned and fail at pairing: drop it; the head's next run sends it again.
        run_bounded(["cmux-ci", "cancel", sid, "--reason", "cmux ios verify: signed step past its queue bound"],
                       capture_output=True, text=True, timeout=120)
    return run


def run_result(code: int, placed: bool) -> str:
    """pass on exit 0. A non-zero exit with no step id is `error`: the controller never took the step (placement,
    dispatch, budget or auth refused), so nothing ran on a simulator. Only a placed step's non-zero exit is `fail`.
    Before, both were `fail`: cmux#65607's two proofs posted "AppReviewGateUITests failed" after 24 s and 58 s
    with no step, and its lane read a test red that never ran (as did #62242, #59863, #38805, #62661)."""
    if code == 0:
        return "pass"
    return "fail" if placed else "error"


def not_run_reason(text: str) -> str:
    """The last meaningful line of a step the controller never took, for the record (hosts are scrubbed later)."""
    lines = [ln.strip() for ln in text.splitlines() if ln.strip()]
    return (lines[-1] if lines else "cmux-ci run exited with no output")[:200]


def detach_receipt(text: str) -> dict | None:
    """The `{"id", "log_url", "report_check"}` line `cmux-ci run --detach` prints once the step is handed off."""
    for line in reversed(text.splitlines()):
        line = line.strip()
        if line.startswith("{") and '"report_check"' in line:
            try:
                got = json.loads(line)
            except ValueError:
                continue
            if isinstance(got, dict) and got.get("id") and isinstance(got.get("report_check"), dict):
                return got
    return None


def finished_step(step: dict, head: str, ids: list[str]) -> dict | None:
    """STEP's result read from a simulator step that already ran (--from-step), or None when no ID ran this work.

    A proof whose poster died after its step finished (cmux#38805: 12/12 green on a cloud Mac, then the caller's
    timeout, exit 124) could not be posted again: re-sending the step answered HTTP 409 "step_key already names a
    different step" once the controller had dropped the pin, and a changed key queues the whole run again. Each ID is
    read with `cmux-ci status`. It counts only when it ran this tool's script at HEAD with STEP's args, so another
    head's or another shard's pass is never borrowed."""
    for sid in ids:
        p = run_bounded(["cmux-ci", "status", sid], capture_output=True, text=True, timeout=120)
        try:
            job = json.loads(p.stdout) if p.returncode == 0 else {}
        except ValueError:
            job = {}
        if job.get("ref") != head or job.get("script") != SIM_SCRIPT or strip_ui_products(unslim(job.get("args")) or []) != strip_ui_products(unslim(step["args"]) or []):
            continue
        ok = job.get("state") == "done" and job.get("exit_code") == 0
        return {"name": step["name"], "mode": step["mode"], "worker": job.get("worker") or step["worker"],
                "args": step["args"], "step": sid, "result": "pass" if ok else "fail",
                "exit": job.get("exit_code"), "seconds": 0, "tail": f"read from finished step {sid} ({job.get('state')})"}
    return None


def unslim(args) -> list | None:
    """ARGS without `slim`: it changes only what the artifact packs, so a step run with or without it is this work."""
    return [a for a in args if a != "slim"] if isinstance(args, list) else args


def head_takes_slim(head: str) -> bool:
    """Whether HEAD's simulator script takes `slim` (a head forked before it would exit 2 on the unknown word)."""
    return "slim) ui_slim=1" in git("show", f"{head}:{SIM_SCRIPT}", check=False)


def head_takes_ui_products(head: str) -> bool:
    """Whether HEAD's simulator script supports `ui-build` and `test ui=... products=JOB`."""
    body = git("show", f"{head}:{SIM_SCRIPT}", check=False)
    return '"$mode" == ui-build' in body and "products=*)" in body


def is_warm_ui_step(step: dict) -> bool:
    """True when STEP is a plain warm UI test shard eligible for shared `ui-build config=debug` products."""
    if step.get("mode") != "test":
        return False
    args = step.get("args") or []
    if not args or args[0] != "test":
        return False
    has_ui = False
    for word in args[1:]:
        if word.startswith("ui="):
            suites = [s for s in word[3:].split(",") if s]
            if not suites:
                return False
            for suite in suites:
                cls = suite[len("CmuxMobileAppUITests/"):] if suite.startswith("CmuxMobileAppUITests/") else suite
                cls = cls.split("/", 1)[0]
                if cls.endswith("ColdUITests") or cls.endswith("ColdLiveUITests"):
                    return False
            has_ui = True
        elif word in ("video", "slim", "config=debug"):
            continue
        else:
            return False
    return has_ui


def with_ui_products(args: list[str], build_id: str) -> list[str]:
    """Add `config=debug` (if absent) and `products=BUILD_ID` to a warm UI test shard's args."""
    out = [a for a in args if not a.startswith("products=")]
    if "config=debug" not in out:
        out.append("config=debug")
    out.append(f"products={build_id}")
    return out


def strip_ui_products(args: list[str]) -> list[str]:
    """Drop `products=...` and its paired `config=debug` when falling back to a local build."""
    return [a for a in args if not a.startswith("products=") and a != "config=debug"]


def job_artifact(step_id: str | None) -> str | None:
    """Read a finished step's artifact digest (`sha256:<64 hex>`) from `cmux-ci status`."""
    if not step_id or not VALID_JOB_ID.fullmatch(step_id):
        return None
    try:
        p = run_bounded(["cmux-ci", "status", step_id], capture_output=True, text=True, timeout=120)
        job = json.loads(p.stdout) if p.returncode == 0 else {}
    except (OSError, subprocess.SubprocessError, ValueError):
        return None
    art = str((job or {}).get("artifact") or "").strip()
    return art if VALID_ARTIFACT.fullmatch(art) else None


def resolve_ui_products(
    steps: list[dict],
    reused: dict,
    head: str,
    pr: int,
    attempt: str,
    queue_s: int | None,
    via: str,
) -> tuple[list[dict], dict | None]:
    """Build UI test products once (`ui-build config=debug`) when >= 2 warm UI shards are un-reused.

    Returns (rewritten_steps, build_run). When `build_run` is None, every shard builds locally as before.
    When `build_run["result"]` is `detached`, `queued`, or `fail`, the caller stops before dispatching the
    dependent shards (under `IOS_VERIFY_DETACH=1`, `ui-build`'s check run resumes verify once done).
    """
    if not ui_products_enabled() or via == "slot":
        return steps, None
    eligible = [i for i, s in enumerate(steps) if s["name"] not in reused and is_warm_ui_step(s)]
    if len(eligible) < 2 or not head_takes_ui_products(head):
        return steps, None
    build_step = {
        "name": "ui-build: debug",
        "mode": "ui-build",
        "args": ["ui-build", "config=debug"],
        "worker": None,
    }
    build_run = dispatch_step(build_step, head, pr, strict=False, attempt=attempt, queue_s=queue_s)
    res = build_run.get("result")
    if res in ("detached", "queued", "fail"):
        return steps, build_run
    if res != "pass":
        print(f"ios verify: ui-build did not produce shared products ({res}: {str(build_run.get('tail') or '')[-160:]}); "
              "falling back to per-shard builds", file=sys.stderr, flush=True)
        return steps, None
    build_id = str(build_run.get("step") or "").strip()
    art = job_artifact(build_id)
    if not VALID_JOB_ID.fullmatch(build_id) or not art:
        print(f"ios verify: ui-build {build_id or '?'} finished with no valid artifact digest; "
              "falling back to per-shard builds", file=sys.stderr, flush=True)
        return steps, None
    print(f"ios verify: sharing ui-build {build_id} ({art[:19]}) across {len(eligible)} warm UI shards",
          file=sys.stderr, flush=True)
    rewritten = list(steps)
    for i in eligible:
        s = rewritten[i]
        rewritten[i] = {
            **s,
            "args": with_ui_products(s["args"], build_id),
            "inputs": {"ui-products": art},
        }
    return rewritten, build_run


# Where a flow's `scripts` run, and with which environment. By default the checkout this tool runs from (a person's
# head checkout). --scripts-at puts them in another tree: the automatic run (.github/workflows/cmux-next-ios-verify-
# auto.yml) runs this tool from the protected branch, so the head's scripts run in a worktree of the head, with no
# token in their environment (SCRUBBED): head code never sees the token that posts the record.
SCRUBBED = ("GH_TOKEN", "GITHUB_TOKEN", "TOKENS", "GH_TOKEN_SPARES", "CI_POOL_GH_TOKEN", "CI_POOL_GH_TOKEN_SPARES",
            "CMUX_IOS_VERIFY_POST_TOKEN", "IOS_VERIFY_GH_FALLBACK_TOKEN", "ACTIONS_RUNTIME_TOKEN", "ACTIONS_ID_TOKEN_REQUEST_TOKEN", *AGENT_KEYS)
SCRIPTS_AT: Path | None = None


def manifest_toolchain(argv: list[str], cwd: Path) -> str | None:
    """The channel pinned by the rust-toolchain.toml nearest a cargo command's --manifest-path, or None.

    rustup reads rust-toolchain.toml from the working directory only, not from the manifest's directory. flows.json's
    `cargo check --manifest-path cmux-next-ios/rust/Cargo.toml` runs at the repo root, where no toolchain file is, so
    on a host with no rustup default it failed before compiling ("no default is configured"; cmux#69693's proof on a
    lane VM, 2026-11-30), a red unrelated to the PR. The script now runs on the toolchain its crate pins."""
    if not argv or Path(argv[0]).name != "cargo":
        return None
    manifest = next((a.split("=", 1)[1] for a in argv if a.startswith("--manifest-path=")), None)
    if manifest is None and "--manifest-path" in argv[:-1]:
        manifest = argv[argv.index("--manifest-path") + 1]
    if manifest is None:
        return None
    d = (cwd / manifest).resolve().parent
    for parent in (d, *d.parents):
        for name in ("rust-toolchain.toml", "rust-toolchain"):
            f = parent / name
            if f.is_file():
                text = f.read_text(errors="replace")
                m = re.search(r'^\s*channel\s*=\s*"([^"]+)"', text, re.M)
                if m:
                    return m.group(1)
                line = text.strip().splitlines()[0].strip() if text.strip() else ""
                return line if line and "=" not in line and "[" not in line else None
        if parent == cwd.resolve():
            break
    return None


def run_script(script: str) -> dict:
    t0 = time.monotonic()
    cwd, env = REPO_ROOT, None
    if SCRIPTS_AT is not None:
        cwd, env = SCRIPTS_AT, {k: v for k, v in os.environ.items() if k not in SCRUBBED}
    argv = shlex.split(script)
    toolchain = manifest_toolchain(argv, Path(cwd))
    if toolchain and not (env if env is not None else os.environ).get("RUSTUP_TOOLCHAIN"):
        env = {**(env if env is not None else os.environ), "RUSTUP_TOOLCHAIN": toolchain}
    try:
        p = subprocess.run(argv, capture_output=True, text=True, cwd=cwd, env=env)
    except FileNotFoundError as e:
        # A tool this machine lacks (cargo on a Linux runner without Rust) cannot judge the script: skipped, as a
        # macOS-only helper's exit 2 is, never a pass. pr-pipeline's own jobs build the same code.
        p = subprocess.CompletedProcess(script, 2, "", f"skipped: {e.filename} only where it is installed")
    # exit 2 from a macOS-only helper on Linux (tagged-sim.sh: "xcrun not found") is skipped, not passed.
    result = "pass" if p.returncode == 0 else ("skipped" if p.returncode == 2 and "only" in p.stderr else "fail")
    return {"name": f"script: {script}", "mode": "script", "worker": os.uname().nodename, "args": [script],
            "result": result, "exit": p.returncode, "seconds": round(time.monotonic() - t0),
            "tail": (p.stdout + p.stderr).strip()[-400:]}


# ---------- captures ----------

# An artifact read is bounded by progress, not by a fixed total. The fixed 240 s dropped the screens of cmux#66163's
# proof (2026-11-29): its test step's evidence.zip held the app zip and the full video, 500+ MB, and the lane VM's
# proxy route reads ~0.5 MB/s, so a read that was moving all along was cut at 240 s. Steps now run `slim` (no app
# zip, no full video), and a read stops only when no byte came for FETCH_STALL_S or it passed FETCH_TIMEOUT_S.
FETCH_STALL_S = int(os.environ.get("CMUX_IOS_VERIFY_FETCH_STALL_S", "180"))
FETCH_TIMEOUT_S = int(os.environ.get("CMUX_IOS_VERIFY_FETCH_TIMEOUT_S", "2700"))
FETCH_POLL_S = 5.0


def extract(z: Path, into: Path) -> list[Path]:
    """The screenshots and video in evidence zip Z, extracted under INTO."""
    with zipfile.ZipFile(z) as zf:
        for n in zf.namelist():
            if n.endswith((".png", ".mp4")) and ".." not in n and not n.startswith("/"):
                zf.extract(n, into)
    return sorted(p for p in into.rglob("*") if p.suffix in (".png", ".mp4"))


def extract_read(z: Path, into: Path) -> tuple[list[Path], str | None]:
    """extract() for a slot's local evidence zip, in fetch_read's shape: the files, and why none were read."""
    try:
        return extract(z, into), None
    except (zipfile.BadZipFile, OSError) as e:
        return [], f"evidence.zip unreadable: {e}"


def bytes_in(d: Path) -> int:
    """Bytes in D's files: the client downloads into D (its .fleet-download-* temp file, then evidence.zip)."""
    total = 0
    for f in d.iterdir():
        try:
            total += f.stat().st_size if f.is_file() else 0
        except OSError:
            pass
    return total


FETCH_TRIES = 3
FETCH_RETRY_WAIT_S = float(os.environ.get("CMUX_IOS_VERIFY_FETCH_RETRY_WAIT_S", "60"))


def fetch_read(step_id: str, into: Path, timeout: int | None = None,
               stall: int | None = None) -> tuple[list[Path], str | None]:
    """STEP_ID's screenshots and video, and why none were read (None when they were).

    The read stops when no byte arrived for STALL seconds or it ran past TIMEOUT; the verdict comes from the steps,
    not the pictures, so an unread artifact costs the screen diff, never the post, and the record says so. A read
    the client gave up on (a controller 503 mid-resume ended one at 566 MB, 2026-11-29) is tried again while time
    is left."""
    bound = FETCH_TIMEOUT_S if timeout is None else timeout
    deadline = time.monotonic() + bound
    first = None
    for i in range(FETCH_TRIES):
        got, why = read_once(step_id, into, max(int(deadline - time.monotonic()), 1), stall)
        if not why:
            return got, why
        first = first or why
        if not why.startswith("cmux-ci artifact exited") or deadline - time.monotonic() < 30 \
                or i + 1 == FETCH_TRIES:
            # A retry that stalls says less than the error that ended the first read (#66163's comment,
            # 2026-11-29, said "still reading after 57 s at 0.0 MB" for a controller outage): name both.
            return got, why if why == first else f"{first}; read again: {why}"
        # A controller outage fails every read at once (2026-11-29: three tries spent in seconds), so wait
        # out a short one before the next try, leaving the rest of the bound to the read.
        wait = min(FETCH_RETRY_WAIT_S * (i + 1), max(deadline - time.monotonic() - 30, 0) / 2)
        print(f"ios verify: artifact of step {step_id}: {why}; reading again in {wait:.0f} s "
              f"({i + 2}/{FETCH_TRIES})", file=sys.stderr, flush=True)
        time.sleep(max(wait, FETCH_POLL_S))
    return got, why


def read_once(step_id: str, into: Path, timeout: int | None, stall: int | None) -> tuple[list[Path], str | None]:
    into.mkdir(parents=True, exist_ok=True)
    z = into / "evidence.zip"
    bound = FETCH_TIMEOUT_S if timeout is None else timeout
    quiet = FETCH_STALL_S if stall is None else stall
    log = into.parent / f".{into.name}-artifact.log"
    t0 = last_t = time.monotonic()
    last_n, why = -1, None
    with open(log, "wb") as err:
        p = subprocess.Popen(["cmux-ci", "artifact", step_id, str(z)], stdout=subprocess.DEVNULL, stderr=err,
                             start_new_session=True)
        while p.poll() is None:
            try:
                p.wait(timeout=FETCH_POLL_S)
                break
            except subprocess.TimeoutExpired:
                pass
            t, n = time.monotonic(), bytes_in(into)
            if n != last_n:
                last_n, last_t = n, t
            if t - last_t >= quiet:
                why = f"no byte for {quiet} s at {n / 1e6:.1f} MB"
            elif t - t0 >= bound:
                why = f"still reading after {bound} s at {n / 1e6:.1f} MB"
            if why:
                try:
                    os.killpg(p.pid, 9)
                except OSError:
                    p.kill()
                p.wait()
                break
    tail = log.read_text(errors="replace").strip().splitlines()[-1:] if log.exists() else []
    log.unlink(missing_ok=True)
    if why is None and (p.returncode or not z.is_file()):
        why = f"cmux-ci artifact exited {p.returncode}" + (f": {tail[0][-200:]}" if tail else "")
    if why is None:
        try:
            with zipfile.ZipFile(z) as zf:
                for n in zf.namelist():
                    if n.endswith((".png", ".mp4")) and ".." not in n and not n.startswith("/"):
                        zf.extract(n, into)
        except (zipfile.BadZipFile, OSError) as e:
            why = f"evidence.zip unreadable: {e}"
    if why:
        for f in into.glob(".fleet-download-*"):
            f.unlink(missing_ok=True)
        z.unlink(missing_ok=True)
        safe_print(f"ios verify: artifact of step {step_id} not read ({why}); its screens are left out and the record "
                   "says so", file=sys.stderr, flush=True)
        return [], why
    return sorted(p for p in into.rglob("*") if p.suffix in (".png", ".mp4")), None


def fetch(step_id: str, into: Path, timeout: int | None = None) -> list[Path]:
    return fetch_read(step_id, into, timeout)[0]


def diff_ratio(a: Path, b: Path) -> float | None:
    try:
        from PIL import Image, ImageChops
    except ImportError:
        # No Pillow: the gate's stdlib decoder; a size change or an unreadable file is not judged.
        d = ios_gate_screen_diff.diff_images(a.read_bytes(), b.read_bytes())
        return None if d.note else round(d.ratio, 4)
    with Image.open(a) as x, Image.open(b) as y:
        if x.size != y.size:
            return None  # another device or scale: not comparable, so not judged
        d = ImageChops.difference(x.convert("RGB"), y.convert("RGB")).convert("L").point(lambda v: 255 if v > 16 else 0)
        return round(sum(1 for v in d.getdata() if v) / (x.size[0] * x.size[1]), 4)


def compare(shots: list[Path], base: dict[str, Path], body: str = "") -> list[dict]:
    """Each screen's verdict against BASE. A changed screen over FAIL_RATIO is marked `unjustified` unless a
    Visual-change line in BODY covers it (then it carries the `why`); its family is the folder it was captured in."""
    lines = ios_gate_screen_diff.justifications(body)
    out = []
    for s in shots:
        rec = {"name": s.name, "sha256": hashlib.sha256(s.read_bytes()).hexdigest()}
        b = base.get(s.name)
        if not base:
            rec["verdict"] = "unbaselined"
        elif b is None:
            rec["verdict"] = "new"
        else:
            r = diff_ratio(s, b)
            rec["diff_ratio"] = r
            rec["verdict"] = "same" if r is not None and r <= SAME_RATIO else "changed"
            if r is not None and r > FAIL_RATIO:
                why = ios_gate_screen_diff.justify(s.parent.name, s.name, lines)
                if why:
                    rec["why"] = why
                else:
                    rec["unjustified"] = True
        out.append(rec)
    for name in sorted(set(base) - {s.name for s in shots}):
        out.append({"name": name, "verdict": "missing"})
    return out


NIGHTLY_TAG = os.environ.get("CMUX_IOS_VERIFY_NIGHTLY_TAG", "nightly-next")


def search_prs(repo: str, q: str) -> list[dict]:
    """Issue search for REPO. On a lane VM the broker refuses `gh pr list --search`; `lane-gh call search_issues` is
    its route. Elsewhere, `gh api search/issues`. Each item: number and pull_request.merged_at."""
    if shutil.which("lane-gh"):
        out = sh("lane-gh", "call", "search_issues", repo, json.dumps({"q": q, "per_page": 30}), "--field", "items",
                 check=False)
        try:
            return json.loads(out) if out.strip().startswith("[") else []
        except ValueError:
            return []
    got = gh_json("api", "-X", "GET", "search/issues", "-f", f"q=repo:{repo} {q}", "-f", "per_page=30")
    return (got or {}).get("items") or []


def nightly_sha() -> str | None:
    """The commit the NIGHTLY Leo runs was built from: the NIGHTLY_TAG tag (fetched fresh)."""
    git("fetch", "-q", "--no-recurse-submodules", "--no-tags", "origin", f"+refs/tags/{NIGHTLY_TAG}:refs/tags/{NIGHTLY_TAG}", check=False)
    return git("rev-parse", "-q", "--verify", f"refs/tags/{NIGHTLY_TAG}^{{commit}}", check=False) or None


def in_nightly(sha: str | None, nightly: str | None) -> bool:
    if not (sha and nightly):
        return False
    git("fetch", "-q", "--no-recurse-submodules", "--no-tags", "origin", sha, check=False)
    return subprocess.run(["git", "-C", str(REPO_ROOT), "merge-base", "--is-ancestor", sha, nightly]).returncode == 0


BASELINE_S = int(os.environ.get("CMUX_IOS_VERIFY_BASELINE_S", "1500"))


def baseline(repo: str, base_ref: str, work: Path, budget: int | None = None,
             notes: list[str] | None = None) -> tuple[dict | None, dict[str, Path]]:
    """The screens to diff against: the newest passing ios-flows proof on a PR merged into BASE_REF whose merge commit
    is in the NIGHTLY (NIGHTLY_TAG), so a diff reads as against NIGHTLY. With none in the NIGHTLY yet, the newest
    merged proof, labelled source "merged" so Tier 1 can tell; none at all is no baseline. The reads share BUDGET
    seconds (BASELINE_S); past it the best found so far is the baseline, with `unread` saying why."""
    deadline = time.monotonic() + (BASELINE_S if budget is None else budget)
    nightly = nightly_sha()
    try:
        items = search_prs(repo, f"is:pr is:merged base:{base_ref} \"{proof_record.KIND} {SUITE}\" in:comments")
    except SystemExit:
        return None, {}
    fallback: tuple[dict | None, dict[str, Path]] = (None, {})
    for item in items[:15]:
        number = item["number"]
        left = int(deadline - time.monotonic())
        if left <= 0:
            if notes is not None:
                notes.append(f"the baseline search ran out of its {BASELINE_S if budget is None else budget} s "
                             f"at #{number}")
            break
        try:
            merge = (gh_json("api", f"repos/{repo}/pulls/{number}") or {}).get("merge_commit_sha")
            # `or []`: an empty answer (the lane broker's, on a busy minute) parses to None, and iterating it
            # crashed the poster after every step had passed (cmux#65567 attempt 2, 12/12 green, no proof posted).
            comments = gh_json("api", f"repos/{repo}/issues/{number}/comments?per_page=100") or []
        except SystemExit:
            continue
        nightly_hit = in_nightly(merge, nightly)
        if fallback[0] and not nightly_hit:
            continue
        recs = [r for c in comments if proof_record.trusted(c, proof_record.DEFAULT_BOTS.split(","))
                for r in [proof_record.parse(c.get("body") or "")] if r and r["verdict"] == "pass"]
        for r in reversed(recs):
            run = next((x for x in r["runs"] if x.get("step") and x.get("mode") == "test"), None)
            got, why = fetch_read(run["step"], work / f"base-{number}", timeout=left) if run else ([], None)
            shots = [s for s in got if s.suffix == ".png"]
            if why and notes is not None:
                notes.append(f"#{number}'s step {run['step']}: {why}")
            if not shots:
                continue
            meta = {"source": "nightly" if nightly_hit else "merged", "nightly_tag": NIGHTLY_TAG,
                    "nightly_sha": nightly, "pr": number, "sha": r["head_sha"], "merge_commit": merge,
                    "step": run["step"]}
            if nightly_hit:
                return meta, {s.name: s for s in shots}
            fallback = (meta, {s.name: s for s in shots})
            break
    return fallback


def visual(captures: list[dict], base_meta: dict | None, video: str | None) -> dict:
    """What Tier 1 (land-judge, visual changes) checks: real-sim screens diffed against the last green build."""
    changed = [c["name"] for c in captures if c["verdict"] in ("changed", "new", "missing")]
    return {"screens": sum(1 for c in captures if c["verdict"] != "missing"), "baselined": base_meta is not None,
            "baseline_source": (base_meta or {}).get("source", "none"),
            "changed": changed, "unjustified": unjustified(captures),
            "video": bool(video), "diffed": base_meta is not None and bool(captures)}


def unjustified(captures: list[dict]) -> list[str]:
    return [c["name"] for c in captures if c.get("unjustified")]


def verdict(runs: list[dict], captures: list[dict]) -> str:
    """fail when a run failed or a screen changed past FAIL_RATIO with no Visual-change line; else pass."""
    if any(r["result"] in ("fail", "error") for r in runs) or unjustified(captures):
        return "fail"
    return "pass"


# ---------- PR ----------

def pr_view(pr: str | None, repo: str | None) -> dict:
    args = ["pr", "view"] + ([pr] if pr else []) + ["--json",
            "number,headRefName,headRefOid,baseRefName,url,isCrossRepository,body"]
    if repo:
        args += ["--repo", repo]
    view = gh_json(*args)
    if not view:
        # An empty answer (quota, or the lane broker on a busy minute) parses to None; post_proof read
        # view["headRefOid"] and crashed after every step had passed. Stop with a retry note instead.
        raise SystemExit(f"ios verify: gh pr view {pr or '(current branch)'} printed nothing (quota or broker busy); nothing ran, retry")
    return view


def fetch_pr(number, head: str, *refs: str) -> None:
    """Fetch REFS and PR NUMBER's head (HEAD by its id when GitHub has no refs/pull/N/head, which failed the whole
    fetch, base included). A failure is left to the caller's check that HEAD arrived."""
    pr_head_ref.fetch_pull_heads(
        lambda specs: subprocess.run(["git", "-C", str(REPO_ROOT), "fetch", "-q", "--no-recurse-submodules", "origin",
                                      *specs], capture_output=True, text=True),
        [*refs, pr_head_ref.spec(number)], {int(number): head})


def fetch_head(view: dict) -> str:
    """Fetch the PR's base and head (refs/pull/N/head: any checkout of the repo has it, whatever branch it is on)."""
    fetch_pr(view["number"], view["headRefOid"], view["baseRefName"])
    oid = view["headRefOid"]
    if not git("cat-file", "-t", f"{oid}^{{commit}}", check=False):
        git("fetch", "-q", "--no-recurse-submodules", "origin", oid)  # a head not yet under refs/pull: GitHub serves a reachable commit by id
    return oid


def head_tree(view: dict) -> Path:
    """A detached worktree at the PR's head, made or moved there; this checkout itself when it is at the head."""
    oid = fetch_head(view)
    if git("rev-parse", "HEAD", check=False) == oid:
        return REPO_ROOT
    common = Path(git("rev-parse", "--path-format=absolute", "--git-common-dir"))
    tree = common / "cmux-ios-verify" / f"pr-{view['number']}"
    git("worktree", "prune", check=False)
    if (tree / ".git").exists():
        sh("git", "-C", str(tree), "checkout", "-q", "--force", "--detach", oid)
        sh("git", "-C", str(tree), "clean", "-qfd", check=False)
    else:
        git("worktree", "add", "-q", "--force", "--detach", str(tree), oid)
    print(f"ios verify: this checkout is not at #{view['number']}'s head; using a worktree there: {tree}",
          file=sys.stderr)
    return tree


def run_in_head_tree(view: dict, argv: list[str]) -> None:
    """Re-execute the loop from a worktree at the PR's head, so it merges the base in and verifies that head."""
    if os.environ.get(HEAD_TREE):
        raise SystemExit(f"ios verify: the head worktree {REPO_ROOT} is not at {view['headRefOid'][:10]}")
    tree = head_tree(view)
    script = tree / "scripts" / "ci" / "ios_verify.py"
    if not script.is_file():
        raise SystemExit(f"ios verify: #{view['number']}'s head {view['headRefOid'][:10]} has no scripts/ci/ios_verify.py;"
                         " merge the base into it first")
    pinned = argv if "--pr" in argv or any(x.startswith("--pr=") for x in argv) else ["--pr", str(view["number"]), *argv]
    os.chdir(tree)
    os.execve(sys.executable, [sys.executable, "-I", str(script), *pinned], {**os.environ, HEAD_TREE: "1"})


def merge_base_first(view: dict, argv: list[str] | None = None) -> tuple[str, bool]:
    """Merge the moved base into the checked-out head, then into the PR on GitHub (base_update); returns (head,
    merged). A checkout at another commit re-executes the loop from a worktree at the head (run_in_head_tree)."""
    fetch_head(view)
    git("fetch", "-q", "--no-recurse-submodules", "origin", view["headRefName"], check=False)
    head = git("rev-parse", "HEAD")
    if head != view["headRefOid"]:
        run_in_head_tree(view, sys.argv[1:] if argv is None else argv)
    base = f"origin/{view['baseRefName']}"
    if subprocess.run(["git", "-C", str(REPO_ROOT), "merge-base", "--is-ancestor", base, head]).returncode == 0:
        return head, False
    p = subprocess.run(["git", "-C", str(REPO_ROOT), "merge", "--no-edit", "-q", base], capture_output=True, text=True)
    if p.returncode:
        files = git("diff", "--name-only", "--diff-filter=U", check=False)
        git("merge", "--abort", check=False)
        raise SystemExit(f"ios verify: merging {base} conflicts in:\n{files}\nresolve, push, rerun "
                         "(or --no-merge-base to verify the head as it is)")
    new = base_update(view, head)
    git("reset", "-q", "--keep", new)  # the local merge's tree, as GitHub made it: the head this run verifies
    return new, True


# The base merge goes up through GitHub's update-branch, not a push from here (web-react-checks-reds, 2026-11-29, on
# cmux#66243). The wt-push hook holds a push that adds only a clean base merge ("all this push adds ... is 1 clean
# merge(s) of feat-cmux-next ... keep the merge local"), so the default run stopped with exit 1, and the way around it,
# --no-merge-base, refuses with STALE_TOOLING_EXIT once the base has changed ios_verify.py: neither form could run. The
# hook names the base merge a check may ask for: `gh pr update-branch N --needs-newer-base CHECK`, pinned to the head.
# The local merge still runs first, so a conflict stops with its files and the merged loop is on disk for reexec; then
# GitHub merges the base and this checkout moves to the head it made. Detector: tests/test_ci_ios_verify_base_update.py
BASE_UPDATE_NEED = "cmux/ios-fast"
BASE_UPDATE_WAIT_S = 180


def run_gh(*args: str) -> tuple[int, str]:
    p = subprocess.run(["gh", *args], capture_output=True, text=True, stdin=subprocess.DEVNULL)
    return p.returncode, (p.stdout + p.stderr).strip()


def base_update(view: dict, head: str) -> str:
    """Merge the base into the PR on GitHub, pinned to HEAD, and return the head it makes. A gh without lane-gh's
    flags (GitHub's own, no gh-quota shim in front) gets the REST update-branch with expected_head_sha."""
    repo = view["url"].split("github.com/")[1].rsplit("/pull/", 1)[0]
    number = str(view["number"])
    code, out = run_gh("pr", "update-branch", number, "-R", repo, "--needs-newer-base", BASE_UPDATE_NEED,
                       "--match-head-commit", head)
    if code and "unknown flag" in out:
        code, out = run_gh("api", "-X", "PUT", f"repos/{repo}/pulls/{number}/update-branch",
                           "-f", f"expected_head_sha={head}")
    if code:
        git("reset", "-q", "--keep", head, check=False)  # drop the local merge: none of it went up
        raise SystemExit(f"ios verify: the base merge was refused ({' '.join(out.split())[-400:]}); nothing ran and "
                         "nothing was posted. Merge the base into the PR another way, or run with --no-merge-base "
                         "--stale-tooling-ok to verify the head as it is")
    deadline = time.monotonic() + BASE_UPDATE_WAIT_S
    while (new := pr_view(number, repo)["headRefOid"]) == head:
        if time.monotonic() > deadline:
            raise SystemExit(f"ios verify: GitHub took the base merge but #{number}'s head is still {head[:10]} after "
                             f"{BASE_UPDATE_WAIT_S} s; rerun once it moves")
        time.sleep(5)
    fetch_pr(number, new)
    if not git("cat-file", "-t", f"{new}^{{commit}}", check=False):
        git("fetch", "-q", "--no-recurse-submodules", "origin", new)
    if subprocess.run(["git", "-C", str(REPO_ROOT), "merge-base", "--is-ancestor", head, new]).returncode:
        raise SystemExit(f"ios verify: #{number}'s head moved to {new[:10]}, which does not hold {head[:10]}; "
                         "someone pushed meanwhile, rerun")
    return new


def pushed_at(repo: str, sha: str) -> str:
    try:
        c = gh_json("api", f"repos/{repo}/commits/{sha}")
        return c["commit"]["committer"]["date"]
    except (SystemExit, KeyError, TypeError):
        return now()


def rerun_gate(repo: str, sha: str) -> str:
    """Rerun the PR's `cmux/ios-fast` job at SHA so it reads the proof; a job not run yet reads it when it runs."""
    try:
        runs = gh_json("api", f"repos/{repo}/actions/workflows/pr-router.yml/runs?head_sha={sha}&per_page=5")
        for run in (runs or {}).get("workflow_runs", []):
            jobs = gh_json("api", f"repos/{repo}/actions/runs/{run['id']}/jobs?per_page=100")
            for j in (jobs or {}).get("jobs", []):
                if j["name"] == GATE_JOB and j.get("status") == "completed" and j.get("conclusion") != "skipped":
                    how = proof_record.rerun_gate_job(repo, run["id"], j["id"])
                    return f"reran {GATE_JOB} (job {j['id']}; {how})"
    except subprocess.CalledProcessError as e:
        return f"gate not rerun: {e}: {e.stderr or ''}".rstrip(": ")
    except SystemExit as e:
        return f"gate not rerun: {e}"
    return "gate job has not run yet: it reads the proof when it does"


NO_FLOWS_RUN = "select_flows: no iOS-affecting path"


def no_flows_run(changed: list[str]) -> dict:
    """The one run of a proof whose selection (select_flows.select over the whole tree) found nothing iOS-affecting:
    the selection itself, passed, with how many changed paths it read."""
    return {"name": NO_FLOWS_RUN, "result": "pass", "mode": "select", "paths": len(changed), "seconds": 0}


def public_run_name(run: dict) -> str:
    """Do not repeat long selectors in the summary, JSON and missing-artifact notices."""
    name = run["name"]
    if run.get("mode") == "test" and run.get("args"):
        label = re.fullmatch(r"(sim \d+/\d+: test) (?:only|ui)=.*", name)
        if label:
            return label[1]
    return name


def public_runs(runs: list[dict]) -> list[dict]:
    """RUNS as the posted record holds them: no output tail and no worker. The record is PR text, and a public repo's
    PR text names no fleet host (public-body-guard refused the proof on cmux#61688 for naming two); no gate reads the
    worker, and the step id still leads to it. The worker stays in this run's stderr."""
    posted = [{k: v for k, v in r.items() if k not in ("tail", "worker", "refused_workers", "evidence")} for r in runs]
    for run in posted:
        run["name"] = public_run_name(run)
    return posted


def scrub_hosts(body: str, hosts: list[str]) -> str:
    """BODY with every fleet host in HOSTS (and its short name) said as `a fleet worker`. The posted proof is PR text,
    and a public repo's PR text names no fleet host (public-body-guard refused it on cmux#61688, #57488, #57672): this
    covers any field a host reaches, not only the run worker public_runs drops. The gate reads no host."""
    names = {n for h in hosts if h for n in (h, h.split(".")[0]) if len(n) >= 3}
    for n in sorted(names, key=len, reverse=True):
        body = re.sub(rf"(?<![\w.-]){re.escape(n)}(?![\w-])", "a fleet worker", body)
    return TAILNET_ADDR.sub("a fleet host", body)


# A tailnet (CGNAT 100.64.0.0/10) address, with an optional scheme and port: cmux-ci's own errors name the controller
# that way ("the queue at http://<controller>/status"), and a baseline-read error quoted into the proof made
# public-body-guard refuse it on cmux#66329 (1266a3385b, 11-29), after both shards had passed.
TAILNET_ADDR = re.compile(r"(?:https?://)?(?<![\d.])100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])(?:\.\d{1,3}){2}(?::\d+)?(?:/\S*)?(?![\d.])")


VISUAL_DIFF_START = "<!-- cmux-ios-visual-diff:start -->"
VISUAL_DIFF_END = "<!-- cmux-ios-visual-diff:end -->"
VISUAL_DIFF_URL = re.compile(r"https://github\.com/[^\s]+#issuecomment-\d+")


def visual_diff_line(record: dict, proof_url: str | None) -> str | None:
    """A claim only for a passing proof with measured comparisons against NIGHTLY."""
    baseline = record.get("baseline") or {}
    captures = record.get("captures") or []
    if record.get("verdict") != "pass" or baseline.get("source") != "nightly" or not captures:
        return None
    if (not re.fullmatch(r"[0-9a-f]{40}", str(baseline.get("nightly_sha") or ""))
            or proof_record.problems(record) or not proof_url or not VISUAL_DIFF_URL.fullmatch(proof_url)):
        return None
    if not all(c.get("verdict") in ("same", "changed")
               and type(c.get("diff_ratio")) in (int, float) and 0 <= c["diff_ratio"] <= 1 for c in captures):
        return None
    changed = sum(c["verdict"] == "changed" for c in captures)
    return (f"Visual-diff: {proof_url} ({changed} changed, {len(captures) - changed} unchanged "
            f"vs NIGHTLY at `{baseline.get('nightly_sha', '')[:10]}`; head `{record['head_sha']}`)")


def visual_diff_body(body: str, line: str | None) -> str:
    """Replace only our prepended block; keep user text and the final footer intact."""
    block = re.compile(rf"(?ms)^{re.escape(VISUAL_DIFF_START)}\n.*?^{re.escape(VISUAL_DIFF_END)}\n?")
    clean = block.sub("", body)
    if not line:
        return clean
    return f"{VISUAL_DIFF_START}\n{line}\n{VISUAL_DIFF_END}\n" + clean


def post_env() -> dict | None:
    """The environment of the two writes (the comment, the PR body edit). The automatic run reads on the CI pool's
    tokens, which are read-only, so GitHub refused every post ("Resource not accessible by integration (addComment)",
    run 46250069353, 2026-11-29); its workflow mints a cmux-bot token that may write pull requests and issues and
    hands it over as CMUX_IOS_VERIFY_POST_TOKEN, for these writes only. Unset: the writes use GH_TOKEN, as reads do."""
    token = os.environ.get("CMUX_IOS_VERIFY_POST_TOKEN")
    return {**os.environ, "GH_TOKEN": token} if token else None


def post_proof(repo: str, number: int, head: str, record: dict, body: str, work: Path) -> bool:
    """Check the head before publishing and again before updating its current body."""
    current = pr_view(str(number), repo)
    if current["headRefOid"] != head:
        return False
    comment = work / "comment.md"
    comment.write_text(body)
    output = sh("gh", "pr", "comment", str(number), "--repo", repo, "--body-file", str(comment), env=post_env())
    urls = VISUAL_DIFF_URL.findall(output)
    proof_url = urls[-1] if urls else None
    current = pr_view(str(number), repo)
    if current["headRefOid"] != head:
        return False
    original = current.get("body") or ""
    updated = visual_diff_body(original, visual_diff_line(record, proof_url))
    if updated != original:
        description = work / "pr-body.md"
        description.write_text(updated)
        sh("gh", "pr", "edit", str(number), "--repo", repo, "--body-file", str(description), env=post_env())
    return True


# A proof that could not be posted is kept, never dropped: its comment and record go to SPOOL, `--repost DIR` posts
# it, and every later run of this tool on the machine posts what it finds there first (while the head still matches).
SPOOL = Path(os.environ.get("CMUX_IOS_VERIFY_SPOOL") or Path.home() / ".cache" / "cmux-ios-verify" / "unposted")
SPOOLED_EXIT = 5  # main(): the proof is ready but posting failed; it is kept in SPOOL and the repost command printed


# The run's work folder (tempfile.mkdtemp, "ios-verify-*" in the caller's TMPDIR) holds the fetched step artifacts,
# baseline screenshots and the posted comment.md: nothing reads it once main returns (a proof that could not post is
# copied to SPOOL first, and --from-step fetches again). Kept, it stayed until the session's TMPDIR was swept, hours
# after (2026-11-29: 16.6 GiB of ios-verify-* folders in one lane VM's session TMPDIRs whose only read was
# comment.md; 13.8 GiB in another's the same day). CMUX_IOS_VERIFY_KEEP_WORK=1 keeps it
# (its path is printed) for a look at what a run fetched.
KEEP_WORK_ENV = "CMUX_IOS_VERIFY_KEEP_WORK"


def drop_work(work: Path) -> None:
    """Remove the run's WORK folder, or name it and keep it when KEEP_WORK_ENV is set."""
    if os.environ.get(KEEP_WORK_ENV, "") not in ("", "0"):
        print(f"ios verify: work folder kept ({KEEP_WORK_ENV}): {work}", file=sys.stderr, flush=True)
        return
    shutil.rmtree(work, ignore_errors=True)


def spool(repo: str, number: int, head: str, record: dict, body: str) -> Path:
    d = SPOOL / f"{repo.replace('/', '-')}-{number}-{head[:12]}"
    d.mkdir(parents=True, exist_ok=True)
    (d / "comment.md").write_text(body)
    (d / "post.json").write_text(json.dumps({"repo": repo, "pr": number, "head": head, "record": record}, indent=1))
    return d


def repost(d: Path) -> str:
    """Post the spooled proof in D: "posted", "stale" (the PR head moved; nothing to post), or raise SystemExit."""
    meta = json.loads((d / "post.json").read_text())
    ok = post_proof(meta["repo"], meta["pr"], meta["head"], meta["record"], (d / "comment.md").read_text(), d)
    for f in ("comment.md", "post.json", "pr-body.md"):
        (d / f).unlink(missing_ok=True)
    d.rmdir()
    return "posted" if ok else "stale"


def flush_spool() -> None:
    """Post every spooled proof; one that still fails stays for the next run."""
    for d in sorted(SPOOL.glob("*/")) if SPOOL.is_dir() else []:
        if not (d / "post.json").is_file():
            continue
        try:
            print(f"ios verify: spooled proof {d.name}: {repost(d)}", file=sys.stderr, flush=True)
        except (SystemExit, OSError, ValueError, KeyError) as e:
            print(f"ios verify: spooled proof {d.name} still not posted: {e}", file=sys.stderr, flush=True)


def unread_md(record: dict) -> list[str]:
    out = []
    for u in record.get("unread") or []:
        out.append(f"Screens not read from {u['what']}: {u['why']}." +
                   (f" Post them with `{u['rerun']}`." if u.get("rerun") else ""))
    return out


def summary_md(record: dict) -> str:
    t = record["timing"]
    lines = [f"**`cmux ios verify`** at `{record['head_sha'][:10]}`: **{record['verdict']}**"
             f" ({len(record['selection']['flows'])} flows, push to proof {t.get('push_to_proof_s')} s)", "",
             "| run | result | s |", "|---|---|---|"]
    for r in record["runs"]:
        lines.append(f"| {r['name']} | {r['result']} | {r.get('seconds', '')} |")
    changed = [c["name"] for c in record.get("captures", []) if c["verdict"] in ("changed", "new", "missing")]
    b = record.get("baseline")
    lines += ["", f"Screens: {len(record.get('captures', []))}, " +
              (f"vs #{b['pr']} at `{b['sha'][:10]}`: {len(changed)} differ" + (f" ({', '.join(changed[:8])})" if changed else "")
               if b else "no baseline yet (no passing proof merged into the base)")]
    lines += unread_md(record)
    bad = unjustified(record.get("captures", []))
    if bad:
        lines.append(f"**{len(bad)} screens changed over {FAIL_RATIO:.0%} with no `Visual-change:` line** "
                     f"({', '.join(bad[:8])}): fix them, or add `Visual-change: <screen>: <why>` to the PR body and rerun.")
    if record.get("merged_base"):
        lines.append(f"The base was merged into the head first ({record['base_sha'][:10]}).")
    return "\n".join(lines)


def tool_changed() -> bool:
    """Whether the loop's files on disk differ from the ones this process loaded."""
    return any(not f.exists() or f.read_bytes() != TOOL_LOADED[f] for f in TOOL)


def reexec(head: str, argv: list[str]) -> None:
    """Run the merged loop in place of this one, at HEAD (already merged and pushed), so the merged code posts."""
    print(f"ios verify: merging the base changed the loop; running the merged loop at {head[:10]}", file=sys.stderr)
    os.execve(sys.executable, [sys.executable, "-I", str(HERE / "ios_verify.py"), *argv],
              {**os.environ, REEXEC_HEAD: head})


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0], epilog=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--pr")
    ap.add_argument("--repo")
    ap.add_argument("--workers", default=os.environ.get("CMUX_IOS_VERIFY_WORKERS", ""),
                    help="comma-separated worker hints; by default the fleet places at least two shards")
    ap.add_argument("--shards", type=int, default=None,
                    help=f"minimum simulator shard count (default: {DEFAULT_SHARDS}, or len(--workers)); "
                         "scales higher when suites exceed --max-ui-per-shard / --max-kit-per-shard")
    ap.add_argument("--max-ui-per-shard", type=int,
                    default=_env_nonneg_int("CMUX_IOS_VERIFY_MAX_UI_PER_SHARD", DEFAULT_MAX_UI_PER_SHARD),
                    help="cap UI test suites per simulator shard (0 disables; default "
                         f"{DEFAULT_MAX_UI_PER_SHARD})")
    ap.add_argument("--max-kit-per-shard", type=int,
                    default=_env_nonneg_int("CMUX_IOS_VERIFY_MAX_KIT_PER_SHARD", DEFAULT_MAX_KIT_PER_SHARD),
                    help="cap kit test suites per simulator shard (0 disables; default "
                         f"{DEFAULT_MAX_KIT_PER_SHARD})")
    ap.add_argument("--skip-kit-if-green", action=argparse.BooleanOptionalAction,
                    default=skip_kit_if_green_default(),
                    help="skip CmuxMobileKit simulator re-runs when `pr pipeline / ios` already succeeded on this "
                         "exact head (default: on; --no-skip-kit-if-green forces kit re-runs)")
    ap.add_argument("--ui-only", action="store_true",
                    help="skip CmuxMobileKit tests and run only UI suites (fast Visual-diff run)")
    ap.add_argument("--pair-e2e", choices=("auto", "always", "never"), default="auto",
                    help="run pair-e2e when selected (auto), always, or omit it (never; e.g. for Visual-diff on a "
                    "host without agent account credentials)")
    ap.add_argument("--no-merge-base", action="store_true")
    ap.add_argument("--stale-tooling-ok", action="store_true",
                    help="with --no-merge-base, run even when the base has newer simulator tooling than the head")
    ap.add_argument("--pin-strict", action="store_true", help="never fall back off the named workers")
    ap.add_argument("--attempt", default="1", help="use a new attempt ID to rerun an identical failed simulator step")
    ap.add_argument("--from-step", action="append", default=[], metavar="ID",
                    help="post from this finished simulator step instead of running it again (repeatable)")
    ap.add_argument("--via", choices=("auto", "slot", "fleet"), default=None,
                    help="where test shards run: an ios-live slot (no fleet queue), the fleet, or auto (default; env "
                    "CMUX_IOS_VERIFY_VIA): a slot, else the fleet")
    ap.add_argument("--queue-timeout", type=int, default=None,
                    metavar="S", help="stop waiting for a step still queued after S seconds; it keeps its place, "
                    f"nothing is posted, exit {QUEUED_EXIT} (default: IOS_VERIFY_QUEUE_TIMEOUT_S, unset: wait without limit)")
    ap.add_argument("--queued-out", metavar="PATH", help=f"on exit {QUEUED_EXIT}, write the queued step ids here, "
                    "joined by '.' (the workflow's parked key)")
    ap.add_argument("--repost", metavar="DIR", help=f"post a proof kept after its post failed (exit {SPOOLED_EXIT} "
                    "printed DIR) and exit")
    ap.add_argument("--plan", action="store_true")
    ap.add_argument("--no-post", action="store_true")
    ap.add_argument("--out", help="write the record here too")
    ap.add_argument("--scripts-at", help="run the flows' scripts in this tree (a head worktree), with no token in "
                    "their environment")
    a = ap.parse_args(argv)
    if a.repost:
        print(f"ios verify: {repost(Path(a.repost))}", file=sys.stderr)
        return 0
    if not (a.plan or a.no_post):
        flush_spool()
    global SCRIPTS_AT
    if a.scripts_at:
        SCRIPTS_AT = Path(a.scripts_at).resolve()
    t_start = time.monotonic()
    workers = workers_from(a.workers)
    if a.pin_strict and not workers:
        ap.error("--pin-strict requires --workers or CMUX_IOS_VERIFY_WORKERS")
    view = pr_view(a.pr, a.repo)
    repo = a.repo or view["url"].split("github.com/")[1].rsplit("/pull/", 1)[0]
    merged = False
    if os.environ.get(REEXEC_HEAD):
        head, merged = os.environ[REEXEC_HEAD], True
    elif a.no_merge_base or a.plan:
        head = fetch_head(view)
        if SCRIPTS_AT is None and not a.plan and git("rev-parse", "HEAD", check=False) != head:
            SCRIPTS_AT = head_tree(view)
    else:
        head, merged = merge_base_first(view, argv)
        if merged and tool_changed():
            reexec(head, sys.argv[1:] if argv is None else argv)
    base_sha = git("merge-base", f"origin/{view['baseRefName']}", head)
    manifest = select_flows.load_manifest()
    changed = select_flows.changed_from_git(base_sha, head)
    selection = select_flows.select(manifest, changed, edited=select_flows.edited_flows(manifest, base_sha, head))
    kit_note: str | None = None
    if selection["ios"] and selection["kit"]:
        if a.ui_only:
            kit_note = "skipped: --ui-only"
        elif a.skip_kit_if_green and pr_pipeline_ios_green(repo, head):
            kit_note = f"delegated: {PR_PIPELINE_IOS_CHECK} already passed on this head"
            print(f"ios verify: {PR_PIPELINE_IOS_CHECK} already passed on {head[:10]}; "
                  f"skipping {len(selection['kit'])} redundant CmuxMobileKit suites", file=sys.stderr, flush=True)
    steps = plan(selection, manifest["flows"], workers, a.pair_e2e, slim=head_takes_slim(head),
                 shards=a.shards, max_ui_per_shard=a.max_ui_per_shard,
                 max_kit_per_shard=a.max_kit_per_shard, skip_kit=bool(kit_note))
    if a.plan:
        print(json.dumps({"head": head, "ios": selection["ios"], "flows": selection["flows"],
                          "steps": steps, "scripts": selection["scripts"],
                          "delegated": delegated(selection, kit_note=kit_note)}, indent=1))
        if not selection["ios"]:
            print("not iOS-affecting: the proof is a no-flows pass (no simulator run)", file=sys.stderr)
        return 0
    work = Path(tempfile.mkdtemp(prefix="ios-verify-"))
    try:
        if not selection["ios"]:
            # The gate (scripts/ci/ios_fast_verdict.py plan) asks for a proof when a changed path routes to the iOS step,
            # read from a sparse checkout; this selection reads the whole tree and can find no flow to run (cmux#58097:
            # .github/workflows/test-ios.yml and scripts/ci/ios_app_package_paths.py). Returning without a record left
            # `cmux/ios-fast` pending with no way out, as cmux#62950 was for the gate's own files: post the selection's
            # answer as the proof instead, a pass with one run, so the gate reads it.
            runs = [no_flows_run(changed)]
            video, base_meta, captures, unread = None, None, [], []
        else:
            reused = {}
            for s in steps if a.from_step else []:
                got = finished_step(s, head, a.from_step)
                if got is None:
                    raise SystemExit(f"ios verify: no --from-step ran {s['name']} at {head[:12]}")
                reused[s["name"]] = got
            stale = [] if merged or a.stale_tooling_ok or not steps else stale_tooling(head, f"origin/{view['baseRefName']}",
                                                                                        tooling_for(SCRIPTS_AT))
            if stale and auto_tolerates(head, f"origin/{view['baseRefName']}", stale):
                print(f"ios verify: {view['baseRefName']} changed {', '.join(stale)} after {head[:12]} forked and the head "
                      "never edited them: running the head's copy (a fail on a base-only harness fix merges the base)",
                      file=sys.stderr, flush=True)
                stale = []
            if stale:
                print(f"ios verify: base-merge first: {view['baseRefName']} changed {', '.join(stale)} after {head[:12]} "
                      "forked, and the simulator steps run the head's copy, so this run would test the old harness and can "
                      "fail on a fix the base already has. Nothing ran and nothing was posted. Run it without "
                      "--no-merge-base (or merge the base into the PR), or pass --stale-tooling-ok to run it anyway",
                      file=sys.stderr, flush=True)
                return STALE_TOOLING_EXIT
            if a.pair_e2e == "never" and any(f.get("pair_e2e") for f in manifest["flows"] if f["id"] in selection["flows"]):
                print("ios verify: --pair-e2e never: skipping pair-e2e (pair-e2e is omitted, not proved)",
                      file=sys.stderr, flush=True)
            unsigned = unsigned_pair(steps, reused)
            if unsigned:
                print(f"ios verify: {', '.join(unsigned)} needs the agent account to sign both apps in, and this machine "
                      f"has none ({'/'.join(AGENT_KEYS)} in the environment, or ~/{AGENT_FILES[0]}); an unsigned step "
                      "builds the Mac app and then fails at pairing. Nothing ran and nothing was posted. Run this from a "
                      "machine with the account (a coordinator Mac), dispatch cmux-next-ios-verify-auto.yml (which holds "
                      "the secrets): "
                      f"`gh workflow run cmux-next-ios-verify-auto.yml -R {repo} --ref {view['baseRefName']} "
                      f"-f pr={view['number']} -f sha={head}`, or pass `--pair-e2e never` to run only the simulator "
                      "test shards (e.g. for a Visual-diff without pair-e2e; pair-e2e is omitted, not proved)",
                      file=sys.stderr, flush=True)
                return UNSIGNED_EXIT
            leased = set() if a.pin_strict or not workers or reused else leased_hosts()
            queue_s = step_queue_bound(steps, reused, a.queue_timeout)
            via = via_mode(a.via)
            steps, build_run = resolve_ui_products(steps, reused, head, int(view["number"]), a.attempt, queue_s, via)
            if build_run and build_run.get("result") in ("detached", "queued", "fail"):
                runs = [build_run]
            else:
                with cf.ThreadPoolExecutor(max_workers=len(steps) + len(selection["scripts"]) or 1) as pool:
                    futs = [pool.submit(lambda r: r, reused[s["name"]]) if s["name"] in reused else
                            pool.submit(run_step, s, head, int(view["number"]), a.pin_strict, a.attempt, workers, leased,
                                        queue_s, via)
                            for s in steps]
                    futs += [pool.submit(run_script, s) for s in selection["scripts"]]
                    runs = [f.result() for f in futs]
                if build_run:
                    runs = [build_run, *runs]
            queued = [r for r in runs if r.get("result") == "queued"]
            if queued:
                for r in queued:
                    print(f"ios verify: {r['name']}: step {r.get('step') or '?'} still in the fleet queue after "
                          f"{queue_s} s; it keeps its place", file=sys.stderr, flush=True)
                print(f"ios verify: nothing posted at {head[:10]}; the same command at this head attaches to the same "
                      "steps and posts once they ran", file=sys.stderr, flush=True)
                if a.queued_out:
                    Path(a.queued_out).write_text(".".join(sorted({str(r["step"]) for r in queued if r.get("step")})))
                return QUEUED_EXIT
            runs += delegated(selection, kit_note=kit_note)
            detached = [r["name"] for r in runs if r.get("result") == "detached"]
            if detached:
                print(f"ios verify: {', '.join(detached)} detached in the fleet queue; each step's check run "
                      f"\"{REPORT_CHECK_PREFIX} ...\" dispatches this verify again when it ends, which posts the record. "
                      "No verdict yet, nothing posted: cmux/ios-fast stays pending", file=sys.stderr, flush=True)
                return DETACHED_EXIT
            queued = [r["name"] for r in runs if r.get("result") == "queued"]
            if queued:
                print(f"ios verify: {', '.join(queued)} still queued for a simulator worker after {queue_timeout()} s; the "
                      "step keeps its place and a rerun at this head picks it up by its key. No verdict, nothing posted: "
                      "cmux/ios-fast stays pending", file=sys.stderr, flush=True)
                return QUEUED_EXIT
            shots, video, unread, base_notes = [], None, [], []
            tests = test_runs(runs)
            if not tests:
                base_meta, captures = None, []
            else:
                # The head's reads and the baseline's run at once: each is network-bound, and in turn they added up.
                with cf.ThreadPoolExecutor(max_workers=len(tests) + 1) as pool:
                    base_fut = pool.submit(baseline, repo, view["baseRefName"], work, None, base_notes)
                    reads = [(r, pool.submit(fetch_read, r["step"], work / r["step"]) if r.get("step")
                              else pool.submit(extract_read, Path(r["evidence"]), work / f"slot-{r['run_id']}"))
                             for r in tests]
                    again = (f"python3 scripts/ci/ios_verify.py --pr {view['number']} --repo {repo} --no-merge-base " +
                             " ".join(f"--from-step {r['step']}" for r in runs if r.get("step")))
                    for r, f in reads:
                        got, why = f.result()
                        if why:
                            unread.append({"what": f"step {r.get('step') or 'slot-' + str(r['run_id'])} ({public_run_name(r)})", "why": why, "rerun": again})
                        shots += [p for p in got if p.suffix == ".png"]
                        video = video or next((str(p.relative_to(work)) for p in got if p.name == "ui-video-small.mp4"), None)
                    base_meta, base_shots = base_fut.result()
                unread += [{"what": "the baseline", "why": n} for n in base_notes]
                captures = compare(shots, base_shots, view.get("body") or "")
        proof_at = now()
        pushed = pushed_at(repo, head)
        p2p = int((dt.datetime.fromisoformat(proof_at.replace("Z", "+00:00"))
                   - dt.datetime.fromisoformat(pushed.replace("Z", "+00:00"))).total_seconds())
        record = {
            "kind": proof_record.KIND, "version": proof_record.VERSION, "suite": SUITE, "repo": repo,
            "pr": int(view["number"]), "head_sha": head, "base_ref": view["baseRefName"], "base_sha": base_sha,
            "merged_base": merged,
            "selection": {k: selection[k] for k in ("flows", "kit", "ui", "swift", "scripts", "compile")},
            "runs": public_runs(runs),
            "captures": captures, "baseline": base_meta, "video": video, "unread": unread,
            "visual": visual(captures, base_meta, video),
            "verdict": verdict(runs, captures),
            "timing": {"pushed_at": pushed, "proof_at": proof_at, "push_to_proof_s": p2p,
                       "verify_s": round(time.monotonic() - t_start)},
            "tool": "scripts/ci/ios_verify.py@" + git("rev-parse", "--short=12", "HEAD", check=False),
        }
        for name in unjustified(captures):
            print(f"FAIL {name}: changed over {FAIL_RATIO:.0%} of pixels vs the baseline, no Visual-change line", file=sys.stderr)
        for r in runs:
            if r["result"] in ("fail", "error"):
                print(f"FAIL {r['name']} on {r.get('worker', '?')}:\n{r.get('tail', '')}\n", file=sys.stderr)
        body = scrub_hosts(proof_record.render(record, summary_md(record)),
                           [*workers, *LEGACY_WORKERS, *FORBIDDEN_WORKERS, os.uname().nodename,
                            *(r.get("worker") or "" for r in runs),
                            *(w for r in runs for w in r.get("refused_workers") or [])])
        if a.out:
            Path(a.out).write_text(json.dumps(record, indent=1))
        if not a.no_post:
            try:
                posted = post_proof(repo, view["number"], head, record, body, work)
            except SystemExit as e:
                kept = spool(repo, int(view["number"]), head, record, body)
                print(f"{e}\nios verify: {record['verdict']} at {head[:10]}, not posted; the proof is kept in {kept}. "
                      f"Post it with: python3 scripts/ci/ios_verify.py --repost {kept} (the next run of this tool here "
                      "posts it too)", file=sys.stderr, flush=True)
                return SPOOLED_EXIT
            if not posted:
                print("ios verify: PR head moved; proof was not applied to the new head", file=sys.stderr)
                return 1
            print(rerun_gate(repo, head), file=sys.stderr)
        else:
            print(body)
        print(f"ios verify: {record['verdict']} at {head[:10]} in {record['timing']['verify_s']} s "
              f"(push to proof {p2p} s)", file=sys.stderr)
        return 0 if record["verdict"] == "pass" else 1
    finally:
        drop_work(work)


if __name__ == "__main__":
    sys.exit(main())
