#!/usr/bin/env python3
"""The webview tests' recent verdicts on feat-cmux-next pushes, and which tests flip on them.

    webviews_test_history.py inputs [--root DIR]
        print the key of HEAD's webview test inputs: the files and folders web_subareas.py routes the
        webview suite on (its REACT_PREFIXES, REACT_EXACT and ALL_SUBAREA_INPUTS), as git has them
    webviews_test_history.py record HISTORY OUT --sha SHA --time EPOCH --inputs KEY RESULTS.json...
        append one push run (its shards' webviews_test_results.py maps) to HISTORY (missing or
        unreadable: an empty one) and write the newest KEEP runs to OUT
    webviews_test_history.py flaky HISTORY [--names NAMES.json]
        print, one a line, the tests and files that passed and failed on the same inputs (two base
        pushes with the same inputs key gave them different verdicts), or that went red, green and red
        again on any inputs, or failed there once while their file's reds came back. With NAMES (a
        {name: passed} map, a head's results), only names among its reds.
    webviews_test_history.py known HISTORY --inputs KEY --names NAMES.json --out BASE.json
        write to BASE the base verdicts the history already holds for NAMES' reds (a head's results):
        a red name whose file ran on a push with the same inputs KEY takes the newest such push's
        verdict, a green one only when at least GREEN_SAMPLES such pushes gave it a verdict. Print, one a line, the files the history cannot answer for,
        which the base must still run
    webviews_test_history.py known-reds HISTORY --before EPOCH --out BASE_REDS.json
        write {"sha", "inputs", "red": [...]} for the newest push no newer than EPOCH (a merge parent's commit
        time): the names whose newest verdict on a push with its inputs is red. No such push writes no file
    webviews_test_history.py base-red-files BASE_REDS.json --names NAMES.json
        print, one a line, NAMES' red files (a shard's first run) whose every red name BASE_REDS holds; an
        unreadable BASE_REDS prints none, so every red file is retried
    webviews_test_history.py early-files BASE_REDS.json --shard I --shard-count K --durations MANIFEST.json
                                         [--only FILES] [--root DIR]
        print, one a line, shard I's share (of K) of the files BASE_REDS names, kept to the FILES list (the
        change's affected files) and to files under DIR; react-apps-base-early runs them on the merge parent
    webviews_test_history.py passed-before OUT_DIR --repo R --branch B --shard I --run-id ID
        write to OUT_DIR the newest PASSED_ARTIFACT list (OUT_DIR/commit, the merge commit it passed at, and
        OUT_DIR/files) that shard I uploaded on pull request branch B in a run other than ID: the files that passed
        at the pull request's previous head, which a newer head's shard need not run again when its change cannot
        reach them (ci-web.yml). Two requests, the list and the download; any failure writes nothing
        [--artifact NAME --max-age-hours H]: the feat-cmux-next post-merge batch's own list (ci-web.yml, NAME
        react-apps-batch-passed-shard, BRANCH feat-cmux-next): files whose last real run (the list's `ran` file, `EPOCH
        FILE` lines) is over H hours old are dropped, so every reused file still runs at least every H hours
    webviews_test_history.py passed-ran PASSED_DIR --before BEFORE_DIR --reused FILE [--now EPOCH]
        write PASSED_DIR/ran: each file in PASSED_DIR/files with the time it last really ran (BEFORE_DIR/ran's for a
        file the run reused, listed in FILE; now for one it ran)
    webviews_test_history.py early-known EARLY_DIR --sha BASE_SHA --replay FILES --known BASE.json
        take into BASE (known's output) the verdicts react-apps-base-early's artifacts in EARLY_DIR hold for the
        FILES list (known's replay list) at BASE_SHA, and rewrite FILES with the files still to replay
    webviews_test_history.py heads SHARDS_DIR (--count K | --matrix JSON) --out DIR
        join the K head shards' (or the matrix's: a pull request runs only the shards webviews_pr_shards.py picks)
        react-apps-head-results-shardI artifacts under SHARDS_DIR into one in DIR (their
        results map, runner and raw logs) for the one react-apps-base-check, and write DIR/shards.json ({file:
        shard}); a missing shard exits 1, an unreadable one leaves the joined results unreadable
    webviews_test_history.py rerun-fits FILES --shards SHARDS.json --cap N
        exit 0 when FILES (the change's reds to re-run alone) is not empty and no head shard holds more than N
        of them, else 1
    webviews_test_history.py held-red-files HISTORY --before EPOCH --hours H [--changed FILE] --out FILES
        write to FILES, one a line, the files red on every push for H hours or more before EPOCH (held_red_files)
    webviews_test_history.py fetch OUT --repo OWNER/REPO --branch BRANCH [--wait-rate-limit SECONDS]
        write to OUT the newest history a push on BRANCH uploaded (the ARTIFACT artifact), or an empty
        one when there is none or it cannot be read; GITHUB_TOKEN reads it (actions: read)
    webviews_test_history.py shared-name --inputs KEY --runner DIR --workflow FILE
        print the artifact name a base check shares its replay under: SHARED_ARTIFACT, the merge parent's inputs KEY and
        the key of the replay's tools (the head's runner copies in DIR and ci-web.yml)
    webviews_test_history.py fetch-shared HISTORY OUT --repo R --name NAME --inputs KEY --run-id ID
        write to OUT the history HISTORY with the base replays other pull requests' runs (not ID) shared at NAME, the
        newest SHARED_KEEP, for known; any failure reads fewer
    webviews_test_history.py fetch-verdict OUT --repo R --sha SHA [--wait SECONDS]
        write into OUT the early-verdict-*.json shards of the base verdict webviews-base-verdict.yml uploaded at SHA
        (VERDICT_ARTIFACT-SHA), for early-known; while its run at SHA is unfinished, wait up to SECONDS for it
    webviews_test_history.py stuck HISTORY [--runs N] [--repo OWNER/REPO] [--summary FILE] [--fail]
        name every file red on each of the last N pushes it ran on (default STUCK_RUNS), with the push it first
        went red on and the last one it passed, grouped by that range: one ::error annotation a range, a table in
        SUMMARY (the job summary), and with --fail exit 1 when any is stuck

Why: a pull request fails only on the webview tests its base replay (react-apps-base-check)
passes, and that replay runs each red file once, alone, on the merge parent. A test that fails
now and then on the base passed there by chance and was charged to the change:
agent-pane-suggested-tasks' sent image (base runs 41075124126 red and 41075808917 green on the same
tree) was a new red on 9 of 40 sampled red pull request runs (2026-10-30). guards_new_reds.py
--flaky keeps such a test a warning.

A flake is a test whose verdict changes while its inputs do not. Most feat-cmux-next pushes change
no webview input (Swift, Rust, docs), so the same inputs run again and again. A verdict that only
follows the code (a break, then its revert: green, red, green) changes its inputs each time, so it
is never called a flake. A red that comes back after a green is one whatever the inputs: a break and
its fix make one red stretch, and a busy day changes the inputs on nearly every push, so a flake may
never run twice on the same ones. So is a red of a test that failed on the base itself while its
file's reds came back after a green: one flake may fail a different test of its file each run. The inputs are the paths the router (web_subareas.py) runs the webview
suite for; a test that reads a file outside them is a router gap, which also skips it on pull requests.
A base red is excused on every pull request (it is red at the base too), and nothing else asked how long it
had been red: on 2026-11-13 react-apps-check had been red on every one of 78 completed push runs since
2026-11-11 16:59 UTC, and model-picker-scaling on 62 recorded pushes in a row, before anyone read the
failures (cmuxterm-hq#10383). `stuck` names such a red after STUCK_RUNS pushes (about 5 h at two runs an
hour), with the commits it went red between, so it becomes someone's while pull requests keep passing it.
Each run stores only what it needs: its inputs key, the files that ran and the names that were red.
A test is green on a run whose file ran and named neither it nor the file as red; a file red
without naming tests (a timeout, a crash) says nothing about that file's tests on that run.
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import datetime
import hashlib
import io
import json
import os
import re
import shutil
from pathlib import Path
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile

# Pushes at the merge parent's inputs that must give a red name a verdict before the history answers it green. One
# green push is one sample of a test that may flap: cmux#41254 (run 43006460063) was charged with a webkit timing test
# on one base sample that passed it. A red needs one (it only excuses, and flaky() names a name those pushes flip on).
GREEN_SAMPLES = 2
KEEP = 120  # push runs kept: several hours of feat-cmux-next pushes, a few MB
# The history itself, uploaded by every push's webviews-test-history job and read by the next push and by each pull
# request's replay. An artifact, not an Actions cache: on 2026-11-08 no push restored the cache the one before it saved
# (runs 42487089305, 42489479972, 42494348690: "Cache not found", "1 push runs"), because the saves went to the Linux
# pool's own cache store, which the next push's restore never read. The history held one run, so nothing ever flipped
# and send-stream-motion was charged to pull requests that touch no agent-session code (#37286, #36911, #38250).
ARTIFACT = "webviews-test-history"
ARTIFACT_FILE = "history.json"
LIST_PAGE = 30  # artifacts listed, newest first: pushes' uploads are a few an hour, kept 3 days
FETCH_TIMEOUT_S = 30
MAX_BYTES = 16 * 1024 * 1024  # KEEP runs are a few MB at most


def load(path: str | Path) -> list[dict]:
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    runs = data.get("runs") if isinstance(data, dict) else None
    if not isinstance(runs, list):
        return []
    return [r for r in runs if isinstance(r, dict) and isinstance(r.get("sha"), str)
            and isinstance(r.get("time"), (int, float)) and isinstance(r.get("files"), list)
            and isinstance(r.get("red"), list) and isinstance(r.get("inputs"), str) and r["inputs"]]


# Read by the webview tests but routed by neither list: the browser tests' font pin.
EXTRA_INPUTS = ("scripts/ci/pin-browser-test-font.sh",)


# Where the webview suite's own code lives: a test, a helper, a bench or a webviews script there may read a repository
# path at runtime (`path.resolve(repo, "Packages/macOS/CmuxNext/Sources")`, `schemas/theme/...json`) that no list
# above routes.
RUNTIME_READERS = ("webviews/test", "webviews/scripts", "webviews/bench")


def runtime_reads(root: str) -> list[str]:
    """Every repository path outside webviews/ that a file under RUNTIME_READERS names, as HEAD has it.

    A test that reads the Swift sources, a schema or a plan's tool turns red when that path changes, so a base push's
    verdict carries to the merge parent only when those paths match too. Names are found by text: a name split over
    several arguments (`join(root, "Packages", "macOS")`) is not seen."""
    tops = subprocess.run(["git", "-C", root, "ls-tree", "--name-only", "HEAD"],
                          check=True, capture_output=True, text=True).stdout.split()
    tops = [t for t in tops if t != "webviews"]
    if not tops:
        return []
    pattern = r"(^|[^A-Za-z0-9_.-])(" + "|".join(re.escape(t) for t in tops) + r")/[A-Za-z0-9_./-]*[A-Za-z0-9_-]"
    found = subprocess.run(["git", "-C", root, "grep", "-h", "-o", "-I", "-E", pattern, "HEAD", "--", *RUNTIME_READERS],
                           capture_output=True, text=True)
    if found.returncode not in (0, 1):
        raise SystemExit(f"webview test history: cannot read runtime reads: {found.stderr.strip()}")
    names = {re.sub(r"^HEAD:", "", line).lstrip("\"'`( =,:").rstrip("/.") for line in found.stdout.splitlines()}
    names = {n[n.index(t):] for n in names for t in tops if t + "/" in n}
    if not names:
        return []
    present = subprocess.run(["git", "-C", root, "ls-tree", "-r", "-t", "--name-only", "HEAD", "--", *sorted(names)],
                             check=True, capture_output=True, text=True).stdout.split("\n")
    return sorted(names & set(present))


def inputs(root: str | Path = ".") -> str:
    """HEAD's webview test inputs key: the git ids of every path the router runs the suite on.

    That is web_subareas.py's lists and the web bundle's routed inputs (web-bundle-key.py --routed: the
    settings schema, the string catalogs, the model catalog, the design scales ...), which webview tests
    import too. react-apps-base-check takes a push's verdicts at this key for the merge parent's
    (known), so a path left out would let a base break through it read as green there."""
    here = Path(__file__).resolve().parent
    sys.path.insert(0, str(here))
    # Every path below is from the repository's top: run from webviews/ (the push shards), a relative listing
    # matched nothing and every push got the empty listing's key.
    root = subprocess.run(["git", "-C", str(root), "rev-parse", "--show-toplevel"],
                          check=True, capture_output=True, text=True).stdout.strip()
    import web_subareas  # noqa: PLC0415
    paths = sorted({p.rstrip("/") for p in (*web_subareas.REACT_PREFIXES, *web_subareas.REACT_EXACT,
                                            *web_subareas.ALL_SUBAREA_INPUTS, *EXTRA_INPUTS)})
    listed = subprocess.run(["git", "-C", str(root), "ls-tree", "HEAD", "--", *paths],
                            check=True, capture_output=True, text=True).stdout
    routed = subprocess.run([sys.executable, str(here.parent / "cmux-next/web-bundle-key.py"), str(root), "--routed"],
                            check=True, capture_output=True, text=True).stdout.split()
    listed += subprocess.run(["git", "-C", str(root), "ls-files", "-s", "--", *routed],
                             check=True, capture_output=True, text=True).stdout
    named = runtime_reads(root)
    if named:
        listed += subprocess.run(["git", "-C", str(root), "ls-tree", "HEAD", "--", *named],
                                 check=True, capture_output=True, text=True).stdout
    if "webviews" not in listed:
        raise SystemExit(f"webview test history: no webview inputs listed under {root}")
    return hashlib.sha256(listed.encode()).hexdigest()[:20]


def results(paths: list[str]) -> dict[str, bool]:
    merged: dict[str, bool] = {}
    for path in paths:
        try:
            found = json.loads(Path(path).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            continue
        if isinstance(found, dict):
            for name, ok in found.items():
                merged[str(name)] = merged.get(str(name), True) and bool(ok)
    return merged


def record(history: list[dict], sha: str, time: float, found: dict[str, bool], key: str,
           attempt: int = 1, keep: int = KEEP) -> list[dict]:
    """The history with this run in it (one per sha and attempt: a re-run of the same push is more evidence), oldest
    first."""
    if not found:
        return history[-keep:]
    run = {
        "sha": sha,
        "attempt": attempt,
        "time": time,
        "inputs": key,
        "files": sorted({name.split(" > ", 1)[0] for name in found}),
        "red": sorted(name for name, ok in found.items() if not ok),
    }
    runs = [r for r in history if (r["sha"], r.get("attempt", 1)) != (sha, attempt)] + [run]
    runs.sort(key=lambda r: (r["time"], r["sha"], r.get("attempt", 1)))
    return runs[-keep:]


def verdicts(runs: list[dict], name: str) -> list[tuple[str, bool]]:
    """NAME's (inputs key, verdict) on each run that says one, oldest first."""
    file = name.split(" > ", 1)[0]
    out = []
    for run in runs:
        if file not in run["files"]:
            continue
        red = set(run["red"])
        if name in red:
            out.append((run["inputs"], False))
        elif name != file and file in red:
            continue  # the file failed without reaching or naming its tests
        else:
            out.append((run["inputs"], True))
    return out


def flips(found: list[tuple[str, bool]]) -> bool:
    """Whether some inputs gave both verdicts, or the verdicts went red, green and red again."""
    seen: dict[str, set[bool]] = {}
    for key, ok in found:
        seen.setdefault(key, set()).add(ok)
    return any(len(both) == 2 for both in seen.values()) or returns(found)


def returns(found: list[tuple[str, bool]]) -> bool:
    """Whether a red came back after a green, whatever the inputs: two separate red stretches, oldest first.

    A break and its fix make one red stretch (green, red, green), however the inputs change. A test that fails now and
    then makes several, and on a day when most pushes change a webview input no two of its runs share an inputs key."""
    stretches, last = 0, True
    for _, ok in found:
        if not ok and last:
            stretches += 1
        last = ok
    return stretches >= 2


def file_verdicts(runs: list[dict], file: str) -> list[tuple[str, bool]]:
    """FILE's (inputs key, verdict) on each run that named its tests, oldest first: red when it named any of them red."""
    out = []
    for run in runs:
        if file not in run["files"] or file in run["red"]:
            continue  # not run, or failed without naming its tests
        out.append((run["inputs"], not any(name.startswith(f"{file} > ") for name in run["red"])))
    return out


def flaky_name(runs: list[dict], name: str) -> bool:
    """Whether NAME flips on the base (flips), or failed there itself while its file's reds came back after a green.

    The second: one flake can fail a different test of its file on each run. send-stream-motion's send, steer and tools
    share one assertion; on 2026-11-08 each failed now and then on feat-cmux-next, each replay's base run failed a
    sibling and passed the one its head failed, and send (red on one base push) was charged to pull requests that touch
    no agent-session code (#37286, #36911, #38250). A test that never failed on the base stays the change's."""
    found = verdicts(runs, name)
    if flips(found):
        return True
    file = name.split(" > ", 1)[0]
    return name != file and any(not ok for _, ok in found) and returns(file_verdicts(runs, file))


def held_red_files(runs: list[dict], before: float, hours: float, changed: set[str] | None = None) -> list[dict]:
    """The files red on every push that ran them for at least HOURS before BEFORE (the merge parent's commit time), still
    red on the newest such push and that push no older than HOURS: [{file, first, hours}], oldest red first.

    A pull request's shards skip them (run-webviews-tests.sh, CMUX_WEB_TEST_HELD_REDS) and the batch runs keep running
    them, so their history still says when one goes green. Leo, relayed 2026-11-22 07:18Z: "we need to get rid of the
    notion that we run tests indefinitely after they get created. full stop... vacuously true is as good as waste". On
    2026-11-22 116 of the 187 webview files red on the base had been red over 24 h, one for 143 h. A file the change
    edits (CHANGED, paths under webviews/) still runs: that change may be its fix."""
    if hours <= 0:
        return []
    at = [run for run in runs if run["time"] <= before]
    if not at or at[-1]["time"] < before - hours * 3600:
        return []
    out = []
    for item in stuck(at, 2):
        first = item["first"]
        if before - first["time"] >= hours * 3600 and item["file"] not in (changed or set()):
            out.append({"file": item["file"], "first": first["sha"], "hours": round((before - first["time"]) / 3600, 1)})
    return sorted(out, key=lambda x: (-x["hours"], x["file"]))


# A red name the history has on the last HELD_RED_PUSHES pushes that ran its file, whatever their inputs, the newest no
# older than HELD_RED_AGE_S, is a base red without a replay. Most feat-cmux-next pushes change a webview input, so a push
# at the merge parent's exact key is rare: job 137269052440 (2026-11-22) had 225 head red files, the history answered
# 0 at its key, and 168 replayed for 55 min to the step's cap; 100 of 106 the replay reached failed on the base too.
HELD_RED_PUSHES = 2
HELD_RED_AGE_S = 24 * 3600


def held_red(runs: list[dict], name: str, now: float) -> bool:
    """Whether NAME was red on each of the last HELD_RED_PUSHES pushes that gave it a verdict (any inputs), the newest
    of them no older than HELD_RED_AGE_S before NOW."""
    file = name.split(" > ", 1)[0]
    found: list[tuple[float, bool]] = []
    for run in runs:
        if file not in run["files"]:
            continue
        red = set(run["red"])
        if name in red:
            found.append((run["time"], False))
        elif name != file and file in red:
            continue  # the file failed without reaching or naming its tests
        else:
            found.append((run["time"], True))
    last = found[-HELD_RED_PUSHES:]
    return len(last) == HELD_RED_PUSHES and not any(ok for _, ok in last) and last[-1][0] >= now - HELD_RED_AGE_S


def known(runs: list[dict], key: str, head: dict[str, bool],
          now: float | None = None) -> tuple[dict[str, bool], list[str]]:
    """(the base verdicts the history holds for HEAD's reds on inputs KEY, the files it holds none for).

    react-apps-base-check replays each head red file once on the merge parent. A push with the same
    inputs key ran the same webview tree, so its verdict answers the same question without the replay's
    install, bundle build and browsers (3 to 11 min a shard). A name takes the newest such push's
    verdict, a green one only from GREEN_SAMPLES pushes (flaky() still names a name those pushes flip on). A file with any
    name the history cannot answer runs whole, as before, and its names keep the replay's verdicts. A name no push at
    KEY answers that held red on the base (held_red) is a base red: the replay would only say so again."""
    now = time.time() if now is None else now
    at = [run for run in runs if run["inputs"] == key]
    base: dict[str, bool] = {}
    replay: set[str] = set()
    for name in sorted(name for name, ok in head.items() if not ok):
        found = [ok for _, ok in verdicts(at, name)]
        # The newest such push: one old flake does not excuse a change for the whole window. A green from fewer than
        # GREEN_SAMPLES pushes is one sample: the file replays instead (and replays again while it passes there).
        if found and (not found[-1] or len(found) >= GREEN_SAMPLES):
            base[name] = found[-1]
        elif held_red(runs, name, now):
            base[name] = False
        else:
            replay.add(name.split(" > ", 1)[0])
    return {name: ok for name, ok in base.items() if name.split(" > ", 1)[0] not in replay}, sorted(replay)


def base_run(runs: list[dict], before: float) -> dict | None:
    """The newest push run whose commit is no newer than BEFORE (the merge parent's commit time): the base's nearest
    recorded tree. The merge parent's own push is usually still running when a pull request's shards start (most
    feat-cmux-next pushes change a webview input, so its key is new), so its exact key is rarely recorded yet."""
    found = [run for run in runs if run["time"] <= before]
    return max(found, key=lambda r: (r["time"], r.get("attempt", 1)), default=None)


def known_reds(runs: list[dict], key: str, before: float | None = None) -> list[str]:
    """The names whose newest verdict on a push with inputs KEY (no newer than BEFORE) is red.

    A head shard reads these before its alone retries (run-webviews-tests.sh, CMUX_WEB_TEST_BASE_REDS): a file whose every
    first-run red is among them is red on the base too, so its retry only cost the shard its minutes (a 600 s timeout run
    twice, run 43374261361's shard 2) and react-apps-base-check judges it from the first run. A guess that turns out
    wrong there changes no verdict: the base check replays a red it has no answer for, and re-runs alone on the head
    every red it would charge to the change (the retry skipped here), counting a pass as a flake."""
    at = [run for run in runs if run["inputs"] == key and (before is None or run["time"] <= before)]
    names = sorted({name for run in at for name in run["red"]})
    return [name for name in names if (found := verdicts(at, name)) and not found[-1][1]]


def base_red_files(reds: set[str], head: dict[str, bool]) -> list[str]:
    """HEAD's red files (a shard's first-run results) whose every red name is in REDS (known_reds at the base's inputs).

    A file red on the base as a whole (its bare name: it timed out or failed without naming a test there) covers every
    red its head run names: the head's retry alone could only pass a file the base fails too. Shard 1 of run
    44987019885 had 51 red files and 5 skipped; 29 of the other 46 were red on the base push by file name only (the
    gallery files, accent-glass-invariants-2 and control-contrast-12, among them) and the head named their tests. A wrong
    guess still moves no verdict: react-apps-base-check replays the file on the base and re-runs alone on the head any
    red it would charge to the change."""
    by_file: dict[str, list[str]] = {}
    for name, ok in head.items():
        if not ok:
            by_file.setdefault(name.split(" > ", 1)[0], []).append(name)
    return sorted(file for file, names in by_file.items() if file in reds or all(name in reds for name in names))


EARLY_DEFAULT_S = 60.0  # a base red file the duration manifest has no seconds for


def early_files(reds: list[str], shard: int, count: int, durations: dict[str, float], only: set[str] | None = None,
                root: Path | None = None) -> list[str]:
    """Shard SHARD's (one-based, of COUNT) share of the files REDS names (known_reds: red on the base's newest recorded
    push), for react-apps-base-early to run on the merge parent while the head shards run.

    ONLY (the change's affected files) keeps the files a head shard will run; ROOT (webviews/ at the merge parent) keeps
    the files the base has. Longest first onto the least loaded shard, ties by name, so every shard computes the same
    split; the 600 s base timeout of run 43384458711 gets a shard to itself."""
    files = sorted({str(name).split(" > ", 1)[0] for name in reds})
    files = [f for f in files if (only is None or f in only) and (root is None or (root / f).is_file())]
    loads = [0.0] * count
    mine = []
    for file in sorted(files, key=lambda f: (-durations.get(f, EARLY_DEFAULT_S), f)):
        target = min(range(count), key=lambda i: (loads[i], i))
        loads[target] += durations.get(file, EARLY_DEFAULT_S)
        if target == shard - 1:
            mine.append(file)
    return sorted(mine)


def early_known(early: list[dict], base_sha: str, replay: list[str],
                known: dict[str, bool]) -> tuple[dict[str, bool], list[str]]:
    """(KNOWN with the early base runs' verdicts for REPLAY's files, the files still to replay).

    react-apps-base-early ran the base's recorded red files once each, alone, on this merge parent, with the head's
    runner, while the head shards ran: the run react-apps-base-check's replay would make after them (run 43384458711:
    up to 10 such files, 12.8 min, after the head shards' 17.9). A file takes those verdicts only when an early run on
    BASE_SHA listed it and wrote a result for it; anything else (no artifact, another sha, a file it did not reach)
    replays as before."""
    results: dict[str, bool] = {}
    ran: set[str] = set()
    for item in early:
        if not isinstance(item, dict) or item.get("sha") != base_sha or len(base_sha) != 40:
            continue
        files, found = item.get("files"), item.get("results")
        if not isinstance(files, list) or not isinstance(found, dict):
            continue
        ran.update(str(f) for f in files)
        results.update({str(name): bool(ok) for name, ok in found.items() if isinstance(ok, bool)})
    by_file: dict[str, dict[str, bool]] = {}
    for name, ok in results.items():
        by_file.setdefault(name.split(" > ", 1)[0], {})[name] = ok
    out, left = dict(known), []
    for file in replay:
        if file in ran and by_file.get(file):
            out.update(by_file[file])
        else:
            left.append(file)
    return out, left


def flaky_only(replay: list[str], flaky_names: set[str], head: dict[str, bool]) -> tuple[list[str], list[str]]:
    """(the files still to replay, the files whose every red head name is flaky on the base).

    guards_new_reds.py never charges a red name the flaky list holds to the change, whatever the base replay says, so a
    file whose head reds are all on it needs no replay: run 43442029204's base check replayed 4 such files (1.7 min of
    base install, bundles and browsers, then 3.4 min) after the head shards' 18.4 min, and every one only warned. A file
    with any red the list does not hold, or with none the head names, replays as before."""
    left, dropped = [], []
    for file in replay:
        reds = [name for name, ok in head.items() if not ok and name.split(" > ", 1)[0] == file]
        (dropped if reds and all(name in flaky_names for name in reds) else left).append(file)
    return left, dropped


HEAD_ARTIFACT = "react-apps-head-results-shard{}"
HEAD_RESULTS = "webviews-head-results.json"


def head_shard_dir(shards: Path, shard: int, picked: int) -> Path:
    """Where SHARD's downloaded artifact is: its own folder, named after it, except that actions/download-artifact
    extracts a lone artifact into the download root itself (`isSingleArtifactDownload || mergeMultiple ||
    artifacts.length === 1` in its download-artifact.ts, pinned 37930b1c). A pull request web-subarea-scope gave one
    shard downloads exactly one artifact, so it has no such folder: #48267 and #50979, both Swift-only, were refused
    on 2026-11-22 with "react-apps-head-results-shard1 has no webviews-head-results.json" while shard 1 had uploaded
    its 165 files and the download verified its digest. A folder of the shard's own name still wins wherever one
    exists, so nothing a run with several shards reads changes."""
    here = shards / HEAD_ARTIFACT.format(shard)
    if picked == 1 and not (here / HEAD_RESULTS).is_file() and (shards / HEAD_RESULTS).is_file():
        return shards
    return here


def join_heads(shards: Path, count: "int | list[int]", out: Path) -> str | None:
    """Join the COUNT head shards' artifacts under SHARDS into OUT, for the one react-apps-base-check that judges them
    all (it was one job a head shard, 12 jobs for what run 43409592440 answered in 0.3 to 0.9 min each). Their result
    maps and raw logs are disjoint (a test file runs in one shard; a log is named by its file), and every shard copies
    the same runner from the head. None when joined; else why not (a shard's artifact is missing: the job then fails,
    as a missing download failed it). An unreadable shard map writes unreadable joined results, which the base check
    reads as it read one shard's unreadable results."""
    joined: dict | None = {}
    where: dict[str, int] = {}
    out.mkdir(parents=True, exist_ok=True)
    picked = list(range(1, count + 1) if isinstance(count, int) else count)
    for shard in picked:
        here = head_shard_dir(shards, shard, len(picked))
        if not (here / HEAD_RESULTS).is_file():
            return f"{HEAD_ARTIFACT.format(shard)} has no {HEAD_RESULTS}"
        try:
            found = json.loads((here / HEAD_RESULTS).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            found = None
        if not isinstance(found, dict):
            joined = None
        elif joined is not None:
            joined.update(found)
            for name in found:
                where.setdefault(str(name).split(" > ", 1)[0], shard)
        if (here / "runner").is_dir() and not (out / "runner").is_dir():
            shutil.copytree(here / "runner", out / "runner")
        logs = here / "raw-logs"
        if logs.is_dir():
            (out / "raw-logs").mkdir(exist_ok=True)
            for log in sorted(logs.iterdir()):
                if not log.is_file():
                    continue
                target = out / "raw-logs" / log.name
                if log.name in ("summary", "first-summary"):
                    with target.open("ab") as listed:
                        listed.write(log.read_bytes())
                else:
                    shutil.copyfile(log, target)
    (out / HEAD_RESULTS).write_text("unreadable\n" if joined is None else json.dumps(joined, indent=1, sort_keys=True) + "\n",
                                    encoding="utf-8")
    (out / "shards.json").write_text(json.dumps(where, sort_keys=True) + "\n", encoding="utf-8")
    return None


def rerun_fits(files: list[str], where: dict[str, int], cap: int) -> bool:
    """Whether the change's reds may be re-run alone on the head: at least one, and at most CAP from any one head shard
    (the cap the per-shard base checks each held; the files no shard names count together, as one shard)."""
    if not files:
        return False
    counts: dict[object, int] = {}
    for file in files:
        shard = where.get(file, "unnamed")
        counts[shard] = counts.get(shard, 0) + 1
    return max(counts.values()) <= cap


def flaky(runs: list[dict], names: list[str] | None = None) -> list[str]:
    if names is None:
        names = sorted({name for run in runs for name in run["red"]})
    return sorted(name for name in names if flaky_name(runs, name))


STUCK_RUNS = 10  # pushes in a row a file may stay red before it is named: about 5 h of coalesced runs
STUCK_TESTS_SHOWN = 5  # red tests named a file; the rest are counted
STUCK_NOTES = 9  # ::error annotations at most, one a range (GitHub shows 10 a step); one more counts the rest


def file_red(run: dict, file: str) -> bool | None:
    """FILE's verdict on RUN: None when it did not run, False when it or any of its tests was red."""
    if file not in run["files"]:
        return None
    return not (file in run["red"] or any(name.startswith(f"{file} > ") for name in run["red"]))


def stuck(runs: list[dict], streak: int = STUCK_RUNS) -> list[dict]:
    """The files red on each of the last STREAK pushes they ran on, newest run's reds only, by file.

    Each: file, reds (the pushes in a row it was red, back to its last green or the history's start), first (the
    oldest of those pushes), green (the push before it, its last pass; None when the history holds none), tests
    (its red names on the newest push). A flake is never stuck: one green ends the stretch."""
    if not runs:
        return []
    newest = runs[-1]
    files = sorted({name.split(" > ", 1)[0] for name in newest["red"]})
    out = []
    for file in files:
        reds, first, green = 0, None, None
        for run in reversed(runs):
            ok = file_red(run, file)
            if ok is None:
                continue
            if ok:
                green = run
                break
            reds, first = reds + 1, run
        if reds >= streak:
            tests = sorted(name for name in newest["red"] if name.startswith(f"{file} > "))
            out.append({"file": file, "reds": reds, "first": first, "green": green, "tests": tests})
    return out


def _when(run: dict) -> str:
    import datetime  # noqa: PLC0415
    return datetime.datetime.fromtimestamp(run["time"], datetime.timezone.utc).strftime("%Y-%m-%d %H:%MZ")


def stuck_report(found: list[dict], runs: list[dict], streak: int, repo: str = "") -> tuple[list[str], str]:
    """(the ::error annotations, one a first-red range; the Markdown summary) for stuck()'s FOUND."""
    url = f"https://github.com/{repo}" if repo else ""
    groups: dict[tuple[str, str], list[dict]] = {}
    for item in found:
        groups.setdefault((item["first"]["sha"], item["green"]["sha"] if item["green"] else ""), []).append(item)
    notes, rows = [], []
    for (first, green), items in sorted(groups.items(), key=lambda kv: kv[1][0]["first"]["time"]):
        start = items[0]["first"]
        since = f"since {first[:12]} ({_when(start)})"
        if green:
            span = f"last green {green[:12]} ({_when(items[0]['green'])})"
            commits = f"{url}/compare/{green}...{first}" if url else f"{green}..{first}"
        else:
            span = f"no green in the {len(runs)} pushes recorded (since {_when(runs[0])})"
            commits = f"{url}/commit/{first}" if url else first
        names = ", ".join(i["file"] for i in items)
        most = max(i["reds"] for i in items)
        notes.append(f"::error title=Webview base red for {most} pushes::{len(items)} webview test file(s) red on "
                     f"every feat-cmux-next push {since}, {span}; pull requests excuse them as base reds, so they "
                     f"are nobody's until fixed. Went red in: {commits}. Files: {names}")
        for item in items:
            shown = "<br>".join(t.split(" > ", 1)[1] for t in item["tests"][:STUCK_TESTS_SHOWN])
            more = len(item["tests"]) - STUCK_TESTS_SHOWN
            if more > 0:
                shown += f"<br>and {more} more"
            went = f"[{green[:12]}...{first[:12]}]({commits})" if url and green else commits
            rows.append(f"| `{item['file']}` | {item['reds']} | {first[:12]} ({_when(item['first'])}) | "
                        f"{green[:12] if green else 'none recorded'} | {went} | {shown or '(the file failed)'} |")
    if len(notes) > STUCK_NOTES:
        rest = len(notes) - STUCK_NOTES
        notes = notes[:STUCK_NOTES] + [f"::error title=Webview base reds::{rest} more range(s) of stuck webview base "
                                       "reds; the job summary lists every file"]
    if not found:
        return [], f"### Webview base reds\n\nNo webview test file is red on the last {streak} pushes it ran on.\n"
    summary = (f"### Webview base reds stuck for {streak}+ pushes\n\n"
               f"{len(found)} file(s) red on every push since they went red. Pull requests excuse them as base reds; "
               "each range below is where one went red.\n\n"
               "| File | Red pushes in a row | First red | Last green | Went red in | Red tests now |\n"
               "| --- | --- | --- | --- | --- | --- |\n" + "\n".join(rows) + "\n")
    return notes, summary


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):  # the download's storage URL is fetched without the token
        return None


def _get(url: str, token: str | None) -> tuple[int, dict, bytes]:
    """One GET: (status, headers, body). A redirect is returned, not followed."""
    headers = {"Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28",
               "User-Agent": "cmux-webviews-test-history"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    opener = urllib.request.build_opener(_NoRedirect)
    try:
        with opener.open(urllib.request.Request(url, headers=headers), timeout=FETCH_TIMEOUT_S) as reply:
            return reply.status, dict(reply.headers), reply.read(MAX_BYTES + 1)
    except urllib.error.HTTPError as error:
        return error.code, dict(error.headers or {}), b""


def newest(listing: object, branch: str) -> dict | None:
    """The newest unexpired ARTIFACT that a run of this repository on BRANCH uploaded. A fork's run is never one: its
    branch may share the name, and a history it wrote would excuse reds."""
    best = None
    items = listing.get("artifacts") if isinstance(listing, dict) else None
    for item in items if isinstance(items, list) else []:
        if not isinstance(item, dict):
            continue
        run = item.get("workflow_run") if isinstance(item.get("workflow_run"), dict) else {}
        if (item.get("name") != ARTIFACT or item.get("expired") or run.get("head_branch") != branch
                or not run.get("repository_id") or run.get("head_repository_id") != run.get("repository_id")):
            continue
        if best is None or str(item.get("created_at") or "") > str(best.get("created_at") or ""):
            best = item
    return best


def rate_wait(status: int, headers: dict | None, now: float) -> float | None:
    """Seconds until a rate-limited answer (403 or 429 with no requests left, or a Retry-After) may be tried again, or
    None when STATUS is not a rate limit."""
    if status not in (403, 429):
        return None
    found = {k.lower(): v for k, v in (headers or {}).items()}
    try:
        if found.get("retry-after"):
            return max(0.0, float(found["retry-after"]))
        if found.get("x-ratelimit-remaining") == "0" and found.get("x-ratelimit-reset"):
            return max(0.0, float(found["x-ratelimit-reset"]) - now) + RATE_WAIT_SLACK_S
    except ValueError:
        return None
    return None


RATE_WAIT_SLACK_S = 5  # past the reset second, so the retry is not early by the clocks' skew


def fetch(repo: str, branch: str, token: str | None, get=_get, wait: float = 0,
          sleep=time.sleep, clock=time.time) -> tuple[list[dict], str, bool]:
    """(the newest history a push on BRANCH uploaded, what was read, whether it was read): two requests, the list and
    the download. Any failure is an empty history that says why and was not read; a missing history only means no
    flakes, and counts as read. A rate-limited list whose reset is at most WAIT seconds away is listed once more after
    it: the history job's 403 (the repository's token quota spent) saved no history from 2026-11-21 22:21Z, so every pull
    request's base check read a day-old one (ticks 45026611875 and 45037396919, 2026-11-22)."""
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    query = urllib.parse.urlencode({"name": ARTIFACT, "per_page": LIST_PAGE})
    try:
        status, headers, body = get(f"{api}/repos/{repo}/actions/artifacts?{query}", token)
        delay = rate_wait(status, headers, clock())
        if delay is not None and delay <= wait:
            print(f"webview test history: the artifact list is rate limited; listing again in {delay:.0f} s", flush=True)
            job_deadline.sleep(delay, "GitHub read (rate limit)", sleep=sleep)
            status, headers, body = get(f"{api}/repos/{repo}/actions/artifacts?{query}", token)
        if status != 200:
            left = {k.lower(): v for k, v in (headers or {}).items()}.get("x-ratelimit-remaining")
            quota = f" (rate limit remaining {left})" if left is not None else ""
            return [], f"listing the {ARTIFACT} artifacts answered {status}{quota}", False
        found = newest(json.loads(body), branch)
        if found is None:
            return [], f"no {ARTIFACT} artifact from a push on {branch}", True
        status, headers, body = get(str(found.get("archive_download_url") or ""), token)
        if status in (301, 302, 303, 307, 308):
            location = headers.get("Location") or headers.get("location") or ""
            status, _, body = get(location, None) if location.startswith("https://") else (status, {}, b"")
        if status != 200:
            return [], f"downloading {ARTIFACT} {found.get('id')} answered {status}", False
        if len(body) > MAX_BYTES:
            return [], f"{ARTIFACT} {found.get('id')} is over {MAX_BYTES} bytes", False
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            info = archive.getinfo(ARTIFACT_FILE)
            if info.file_size > MAX_BYTES:
                return [], f"{ARTIFACT} {found.get('id')}'s {ARTIFACT_FILE} is over {MAX_BYTES} bytes", False
            data = json.loads(archive.read(info))
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        return [], f"reading the {ARTIFACT} artifact failed: {error}", False
    runs = data.get("runs") if isinstance(data, dict) else None
    if not isinstance(runs, list):
        return [], f"{ARTIFACT} {found.get('id')} holds no runs", False
    run = found.get("workflow_run") or {}
    return runs, f"{ARTIFACT} {found.get('id')} from run {run.get('id')} ({str(run.get('head_sha') or '')[:12]})", True


# A pull request shard's passes, uploaded as they come (also when a newer head cancels its run), for the same shard at
# the next head. An artifact, not a cache: a cache a pull request saves is read by that ref alone and fills the store
# (tests/test_ci_no_run_scoped_cache_keys.py).
PASSED_ARTIFACT = "react-apps-passed-shard"
PASSED_PAGE = 100  # the newest uploads of one shard's name, every pull request's: about two hours of runs


# The post-merge batch's own list (react-apps-check-shard on feat-cmux-next, a workflow_dispatch with inputs.sha): a name
# of its own, so the pull requests' uploads (about 100 every two hours) do not push its few a day off the listing's page.
BATCH_PASSED_ARTIFACT = "react-apps-batch-passed-shard"


def _ran_times(text: str) -> dict:
    """A `ran` file's {file: epoch}; a malformed line says nothing."""
    out = {}
    for line in text.splitlines():
        stamp, _, file = line.strip().partition(" ")
        if stamp.isdigit() and file:
            out[file] = int(stamp)
    return out


def passed_before(repo: str, branch: str, shard: int, run_id: int, out: Path, get=_get,
                  artifact: str = PASSED_ARTIFACT, max_age_hours: float = 0, now: float | None = None) -> str:
    """Write the newest list shard SHARD uploaded on BRANCH in a run other than RUN_ID to OUT (commit, files); say what
    was read. Only this repository's runs: a fork's branch may share the name. Any failure writes nothing.

    MAX_AGE_HOURS > 0 (the batch's list) keeps only the files whose last real run, in the list's `ran` file, is that
    recent, and writes their times to OUT/ran: a file no change reaches would otherwise be carried from list to list
    and never run on the base again. A list with no `ran` file dates every file at the artifact's creation."""
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    name = f"{artifact}{shard}"
    query = urllib.parse.urlencode({"name": name, "per_page": PASSED_PAGE})
    token = os.environ.get("GITHUB_TOKEN")
    try:
        status, _, body = get(f"{api}/repos/{repo}/actions/artifacts?{query}", token)
        if status != 200:
            return f"listing the {name} artifacts answered {status}"
        listing = json.loads(body)
        best = None
        items = listing.get("artifacts") if isinstance(listing, dict) else None
        for item in items if isinstance(items, list) else []:
            run = item.get("workflow_run") if isinstance(item, dict) and isinstance(item.get("workflow_run"), dict) else {}
            if (item.get("name") != name or item.get("expired") or run.get("head_branch") != branch
                    or run.get("id") == run_id or not run.get("repository_id")
                    or run.get("head_repository_id") != run.get("repository_id")):
                continue
            if best is None or str(item.get("created_at") or "") > str(best.get("created_at") or ""):
                best = item
        if best is None:
            return f"no {name} artifact from an earlier run on {branch}"
        status, headers, body = get(str(best.get("archive_download_url") or ""), token)
        if status in (301, 302, 303, 307, 308):
            location = headers.get("Location") or headers.get("location") or ""
            status, _, body = get(location, None) if location.startswith("https://") else (status, {}, b"")
        if status != 200 or len(body) > MAX_BYTES:
            return f"downloading {name} {best.get('id')} answered {status}"
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            commit = archive.read("commit").decode().strip()
            files = archive.read("files").decode()
            ran_text = archive.read("ran").decode() if "ran" in archive.namelist() else None
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        return f"reading the {name} artifact failed: {error}"
    if not re.fullmatch(r"[0-9a-f]{40}", commit):
        return f"{name} {best.get('id')} names no commit"
    aged = ""
    ran_out = None
    if max_age_hours > 0:
        now = time.time() if now is None else now
        try:
            created = datetime.datetime.strptime(str(best.get("created_at") or ""), "%Y-%m-%dT%H:%M:%SZ").replace(
                tzinfo=datetime.timezone.utc).timestamp()
        except ValueError:
            created = 0
        ran = _ran_times(ran_text) if ran_text is not None else {}
        listed = [line.strip() for line in files.splitlines() if line.strip()]
        kept = [f for f in listed if ran.get(f, created if ran_text is None else 0) >= now - max_age_hours * 3600]
        aged = f", {len(listed) - len(kept)} last ran over {max_age_hours:g} h ago and run again"
        files = "".join(f + "\n" for f in kept)
        ran_out = "".join(f"{int(ran.get(f, created))} {f}\n" for f in kept)
    out.mkdir(parents=True, exist_ok=True)
    (out / "files").write_text(files, encoding="utf-8")
    if ran_out is not None:
        (out / "ran").write_text(ran_out, encoding="utf-8")
    (out / "commit").write_text(commit + "\n", encoding="utf-8")
    run = best.get("workflow_run") or {}
    return f"{name} {best.get('id')} from run {run.get('id')} at {commit[:12]}: {len(files.splitlines())} files{aged}"


def passed_ran(passed: Path, before: Path, reused: Path | None, now: float | None = None) -> int:
    """Write PASSED/ran (`EPOCH FILE` lines) for PASSED/files: a reused file keeps BEFORE/ran's time, any other file
    ran now. Returns the lines written; a missing list writes none."""
    now = int(time.time() if now is None else now)
    try:
        listed = [line.strip() for line in (passed / "files").read_text(encoding="utf-8").splitlines() if line.strip()]
    except OSError:
        return 0
    try:
        carried = set(line.strip() for line in reused.read_text(encoding="utf-8").splitlines()) if reused else set()
    except OSError:
        carried = set()
    try:
        old = _ran_times((before / "ran").read_text(encoding="utf-8"))
    except OSError:
        old = {}
    seen = set()
    lines = []
    for file in listed:
        if file in seen:
            continue
        seen.add(file)
        lines.append(f"{old.get(file, now) if file in carried else now} {file}\n")
    (passed / "ran").write_text("".join(lines), encoding="utf-8")
    return len(lines)


# A pull request's base replay, shared with every other pull request at the same base. react-apps-base-check replays its
# head reds on the merge parent; on a busy day several pull requests share a merge parent's webview inputs (feat-cmux-next
# 2026-11-22: 803 first-parent commits, 165 inputs keys, a key's life 4.5 min at the median and 16 min weighted by time),
# and each replayed the same base reds alone: cmux#50132's base check spent 16.3 of its 30 min there (run 45020212584,
# 21 files; the push history answered none). Each base check uploads its replay as a one-run history named by the
# inputs key and the replay's tools; the next one at that name reads it, and `known` answers from it as from a push at
# that key (a red from the newest run, a green from GREEN_SAMPLES runs). The tools key holds the head's runner copies and
# ci-web.yml: a pull request that changes how the replay runs writes and reads only its own name, so it can never answer
# for another. An artifact, not a cache: a cache a pull request saves is read by that ref alone.
SHARED_ARTIFACT = "webviews-base-replay"
SHARED_KEEP = 4  # the newest uploads at one name read: past two, more reds are no new answer


def tools_key(runner: str | Path, workflow: str | Path) -> str:
    """The key of what runs the replay: every file in RUNNER (the head's runner copies) and WORKFLOW (ci-web.yml)."""
    digest = hashlib.sha256()
    for path in sorted(Path(runner).iterdir()) if Path(runner).is_dir() else []:
        if path.is_file():
            digest.update(path.name.encode() + b"\0" + path.read_bytes() + b"\0")
    digest.update(b"workflow\0" + Path(workflow).read_bytes())
    return digest.hexdigest()[:20]


def shared_name(key: str, tools: str) -> str:
    return f"{SHARED_ARTIFACT}-{key}-{tools}"


def shared_items(listing: object, name: str, run_id: int) -> list[dict]:
    """The newest SHARED_KEEP unexpired NAME artifacts this repository's runs uploaded, other than run RUN_ID's (a fork's
    run is never one: what it wrote would excuse reds)."""
    items = listing.get("artifacts") if isinstance(listing, dict) else None
    found = []
    for item in items if isinstance(items, list) else []:
        run = item.get("workflow_run") if isinstance(item, dict) and isinstance(item.get("workflow_run"), dict) else {}
        if (item.get("name") != name or item.get("expired") or run.get("id") == run_id or not run.get("repository_id")
                or run.get("head_repository_id") != run.get("repository_id")):
            continue
        found.append(item)
    found.sort(key=lambda i: str(i.get("created_at") or ""), reverse=True)
    return found[:SHARED_KEEP]


def fetch_shared(repo: str, name: str, key: str, run_id: int, token: str | None, get=_get) -> tuple[list[dict], str]:
    """(the runs other pull requests' base checks shared at NAME, whose inputs are KEY; what was read). Any failure
    reads fewer runs and says why: a file with no answer replays as before."""
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    query = urllib.parse.urlencode({"name": name, "per_page": LIST_PAGE})
    try:
        status, _, body = get(f"{api}/repos/{repo}/actions/artifacts?{query}", token)
        if status != 200:
            return [], f"listing {name} answered {status}"
        items = shared_items(json.loads(body), name, run_id)
    except (OSError, ValueError) as error:
        return [], f"listing {name} failed: {error}"
    runs, notes = [], []
    for item in items:
        try:
            status, headers, body = get(str(item.get("archive_download_url") or ""), token)
            if status in (301, 302, 303, 307, 308):
                location = headers.get("Location") or headers.get("location") or ""
                status, _, body = get(location, None) if location.startswith("https://") else (status, {}, b"")
            if status != 200 or len(body) > MAX_BYTES:
                notes.append(f"{item.get('id')} answered {status}")
                continue
            with zipfile.ZipFile(io.BytesIO(body)) as archive:
                data = json.loads(archive.read(ARTIFACT_FILE))
        except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
            notes.append(f"{item.get('id')} unread: {error}")
            continue
        got = data.get("runs") if isinstance(data, dict) else None
        for run in got if isinstance(got, list) else []:
            if (isinstance(run, dict) and run.get("inputs") == key and isinstance(run.get("sha"), str)
                    and isinstance(run.get("time"), (int, float)) and isinstance(run.get("files"), list)
                    and isinstance(run.get("red"), list)):
                runs.append(run)
    said = f"{len(runs)} shared base replays from {len(items)} {name} artifacts"
    return runs, said + (f" ({'; '.join(notes)})" if notes else "")


# The base verdict: webviews-base-verdict.yml replays the base's red files once per feat-cmux-next push, sharded across
# runners, and uploads them as early-verdict-SHARD.json ({sha, files, results}, react-apps-base-early's format) in one
# artifact named for the push's sha. Every pull request on that merge parent reads it into early-known instead of
# replaying the same files one at a time on 4 vCPU (cmux#78091, job 148134040905: 15 base red files, 26 min, 6 never
# reached). A missing verdict only leaves its files to replay, as before.
VERDICT_ARTIFACT = "webviews-base-verdict"
VERDICT_WORKFLOW = "webviews-base-verdict.yml"
VERDICT_POLL_S = 30


def verdict_name(sha: str) -> str:
    return f"{VERDICT_ARTIFACT}-{sha}"


def verdict_pending(repo: str, sha: str, token: str | None, get=_get) -> bool:
    """Whether a webviews-base-verdict run at SHA is still unfinished (queued or running)."""
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    query = urllib.parse.urlencode({"head_sha": sha, "per_page": 5})
    try:
        status, _, body = get(f"{api}/repos/{repo}/actions/workflows/{VERDICT_WORKFLOW}/runs?{query}", token)
        runs = json.loads(body).get("workflow_runs") if status == 200 else None
    except (OSError, ValueError, AttributeError):
        return False
    return any(isinstance(r, dict) and r.get("status") != "completed" for r in runs if isinstance(runs, list)) \
        if isinstance(runs, list) else False


def fetch_verdict(repo: str, sha: str, out: Path, token: str | None, wait: float = 0, get=_get,
                  sleep=time.sleep, clock=time.time) -> tuple[int, str]:
    """(shard files written to OUT, what was read): the newest same-repository VERDICT_ARTIFACT at SHA, its
    early-verdict-*.json files written into OUT (react-apps-base-check's base-early folder). While none is uploaded and a
    verdict run at SHA is unfinished, it lists again every VERDICT_POLL_S up to WAIT seconds. Any failure writes nothing
    and says why: the files then replay."""
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        return 0, f"{sha!r} is not a commit sha"
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com")
    name = verdict_name(sha)
    query = urllib.parse.urlencode({"name": name, "per_page": LIST_PAGE})
    deadline = clock() + max(0.0, wait)
    waited = False
    while True:
        try:
            status, _, body = get(f"{api}/repos/{repo}/actions/artifacts?{query}", token)
            if status != 200:
                return 0, f"listing {name} answered {status}"
            items = shared_items(json.loads(body), name, 0)
        except (OSError, ValueError) as error:
            return 0, f"listing {name} failed: {error}"
        if items:
            break
        if clock() >= deadline or not verdict_pending(repo, sha, token, get):
            return 0, f"no {name} artifact" + (" after waiting for its run" if waited else "")
        waited = True
        print(f"webview base verdict: its run at {sha[:12]} is unfinished; listing again in {VERDICT_POLL_S} s", flush=True)
        sleep(min(VERDICT_POLL_S, max(1.0, deadline - clock())))
    item = items[0]
    try:
        status, headers, body = get(str(item.get("archive_download_url") or ""), token)
        if status in (301, 302, 303, 307, 308):
            location = headers.get("Location") or headers.get("location") or ""
            status, _, body = get(location, None) if location.startswith("https://") else (status, {}, b"")
        if status != 200 or len(body) > MAX_BYTES:
            return 0, f"downloading {name} {item.get('id')} answered {status}"
        written = 0
        out.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(io.BytesIO(body)) as archive:
            for info in archive.infolist():
                base = Path(info.filename).name
                if not re.fullmatch(r"early-verdict-[0-9]+\.json", base) or info.file_size > MAX_BYTES:
                    continue
                data = json.loads(archive.read(info))
                if not isinstance(data, dict) or data.get("sha") != sha:
                    continue
                (out / base).write_text(json.dumps(data, sort_keys=True), encoding="utf-8")
                written += 1
    except (OSError, ValueError, KeyError, zipfile.BadZipFile) as error:
        return 0, f"reading {name} failed: {error}"
    run = item.get("workflow_run") or {}
    return written, f"{written} verdict shards from {name} {item.get('id')} (run {run.get('id')})"


def with_shared(history: list[dict], shared: list[dict]) -> list[dict]:
    """HISTORY with the SHARED runs, oldest first (one per sha and attempt, as record keeps them)."""
    seen = {(r["sha"], r.get("attempt", 1), r["time"]) for r in history}
    runs = history + [r for r in shared if (r["sha"], r.get("attempt", 1), r["time"]) not in seen]
    runs.sort(key=lambda r: (r["time"], r["sha"], r.get("attempt", 1)))
    return runs


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    keyed = sub.add_parser("inputs")
    keyed.add_argument("--root", default=".")
    rec = sub.add_parser("record")
    rec.add_argument("history")
    rec.add_argument("out")
    rec.add_argument("--sha", required=True)
    rec.add_argument("--time", type=float, required=True)
    rec.add_argument("--inputs", required=True)
    rec.add_argument("--attempt", type=int, default=1)
    rec.add_argument("results", nargs="+")
    fl = sub.add_parser("flaky")
    fl.add_argument("history")
    fl.add_argument("--names")
    kn = sub.add_parser("known")
    kn.add_argument("history")
    kn.add_argument("--inputs", required=True)
    kn.add_argument("--names", required=True)
    kn.add_argument("--out", required=True)
    kr = sub.add_parser("known-reds")
    kr.add_argument("history")
    kr.add_argument("--before", type=float, required=True)
    kr.add_argument("--out", required=True)
    br = sub.add_parser("base-red-files")
    br.add_argument("base_reds")
    br.add_argument("--names", required=True)
    ef = sub.add_parser("early-files")
    ef.add_argument("base_reds")
    ef.add_argument("--shard", type=int, required=True)
    ef.add_argument("--shard-count", type=int, required=True)
    ef.add_argument("--durations", required=True)
    ef.add_argument("--only")
    ef.add_argument("--root")
    ek = sub.add_parser("early-known")
    ek.add_argument("early_dir")
    ek.add_argument("--sha", required=True)
    ek.add_argument("--replay", required=True)
    ek.add_argument("--known", required=True)
    fo = sub.add_parser("flaky-only")
    fo.add_argument("flaky")
    fo.add_argument("--replay", required=True)
    fo.add_argument("--names", required=True)
    hd = sub.add_parser("heads")
    hd.add_argument("shards")
    hd_count = hd.add_mutually_exclusive_group(required=True)
    hd_count.add_argument("--count", type=int)
    hd_count.add_argument("--matrix", help="the shard matrix JSON ([{\"shard\": I, ...}, ...]) of the shards that ran")
    hd.add_argument("--out", required=True)
    rf = sub.add_parser("rerun-fits")
    rf.add_argument("files")
    rf.add_argument("--shards", required=True)
    rf.add_argument("--cap", type=int, required=True)
    hr = sub.add_parser("held-red-files")
    hr.add_argument("history")
    hr.add_argument("--before", type=float, required=True)
    hr.add_argument("--hours", type=float, required=True)
    hr.add_argument("--changed", help="a file of the change's paths under webviews/, one a line")
    hr.add_argument("--out", required=True)
    fe = sub.add_parser("fetch")
    fe.add_argument("out")
    fe.add_argument("--repo", required=True)
    fe.add_argument("--branch", required=True)
    fe.add_argument("--need-read", action="store_true",
                    help="exit 1 when the history could not be read (a missing one is fine): a push then saves none")
    fe.add_argument("--wait-rate-limit", type=float, default=0, metavar="SECONDS",
                    help="list once more after a rate limit that resets within SECONDS (default 0: no wait)")
    pb = sub.add_parser("passed-before")
    pb.add_argument("out")
    pb.add_argument("--repo", required=True)
    pb.add_argument("--branch", required=True)
    pb.add_argument("--shard", type=int, required=True)
    pb.add_argument("--run-id", type=int, required=True)
    pb.add_argument("--artifact", default=PASSED_ARTIFACT)
    pb.add_argument("--max-age-hours", type=float, default=0)
    pr = sub.add_parser("passed-ran")
    pr.add_argument("passed")
    pr.add_argument("--before", required=True)
    pr.add_argument("--reused", default="")
    pr.add_argument("--now", type=float, default=None)
    sn = sub.add_parser("shared-name")
    sn.add_argument("--inputs", required=True)
    sn.add_argument("--runner", required=True)
    sn.add_argument("--workflow", required=True)
    fs = sub.add_parser("fetch-shared")
    fs.add_argument("history")
    fs.add_argument("out")
    fs.add_argument("--repo", required=True)
    fs.add_argument("--name", required=True)
    fs.add_argument("--inputs", required=True)
    fs.add_argument("--run-id", type=int, required=True)
    fv = sub.add_parser("fetch-verdict")
    fv.add_argument("out")
    fv.add_argument("--repo", required=True)
    fv.add_argument("--sha", required=True)
    fv.add_argument("--wait", type=float, default=0, help="seconds to wait for an unfinished verdict run at SHA")
    st = sub.add_parser("stuck")
    st.add_argument("history")
    st.add_argument("--runs", type=int, default=STUCK_RUNS)
    st.add_argument("--repo", default="")
    st.add_argument("--summary")
    st.add_argument("--fail", action="store_true", help="exit 1 when a file is stuck")
    args = parser.parse_args(argv)
    if args.command == "stuck":
        runs = load(args.history)
        found = stuck(runs, max(1, args.runs))
        notes, summary = stuck_report(found, runs, max(1, args.runs), args.repo)
        for note in notes:
            print(note)
        print(summary)
        if args.summary:
            with open(args.summary, "a", encoding="utf-8") as handle:
                handle.write(summary)
        return 1 if args.fail and found else 0
    if args.command == "shared-name":
        print(shared_name(args.inputs, tools_key(args.runner, args.workflow)))
        return 0
    if args.command == "fetch-verdict":
        written, said = fetch_verdict(args.repo, args.sha, Path(args.out), os.environ.get("GITHUB_TOKEN"), args.wait)
        print(f"webview base verdict: {said}")
        return 0
    if args.command == "fetch-shared":
        shared, said = fetch_shared(args.repo, args.name, args.inputs, args.run_id, os.environ.get("GITHUB_TOKEN"))
        runs = with_shared(load(args.history), shared)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps({"runs": runs}, separators=(",", ":")) + "\n", encoding="utf-8")
        print(f"webview test history: {said}")
        return 0
    if args.command == "passed-before":
        said = passed_before(args.repo, args.branch, args.shard, args.run_id, Path(args.out),
                             artifact=args.artifact, max_age_hours=args.max_age_hours)
        print(f"files passed at the previous head: {said}")
        return 0
    if args.command == "passed-ran":
        written = passed_ran(Path(args.passed), Path(args.before), Path(args.reused) if args.reused else None, args.now)
        print(f"dated {written} passed files")
        return 0
    if args.command == "held-red-files":
        changed = set()
        if args.changed:
            try:
                changed = {line.strip() for line in Path(args.changed).read_text(encoding="utf-8").splitlines() if line.strip()}
            except OSError:
                changed = set()
        found = held_red_files(load(args.history), args.before, args.hours, changed)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text("".join(item["file"] + "\n" for item in found), encoding="utf-8")
        print(f"webview test history: {len(found)} files red on the base for {args.hours:g} h or more; pull request "
              "shards skip them, batch runs keep them (CMUX_WEB_TEST_HELD_RED_HOURS=0 runs them)")
        for item in found:
            print(f"  HELD RED {item['file']} since {item['first'][:12]} ({item['hours']} h)")
        return 0
    if args.command == "fetch":
        found, said, read = fetch(args.repo, args.branch, os.environ.get("GITHUB_TOKEN"), wait=args.wait_rate_limit)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps({"runs": found}, separators=(",", ":")) + "\n", encoding="utf-8")
        print(f"webview test history: {len(found)} push runs ({said})")
        return 1 if args.need_read and not read else 0
    if args.command == "inputs":
        print(inputs(args.root))
        return 0
    if args.command == "known-reds":
        runs = load(args.history)
        run = base_run(runs, args.before)
        if run is None:
            print("webview test history: no push at or before the base; every red file is retried")
            return 0
        reds = known_reds(runs, run["inputs"], args.before)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps({"sha": run["sha"], "inputs": run["inputs"], "red": reds}, indent=1) + "\n",
                                  encoding="utf-8")
        print(f"webview test history: {len(reds)} names red on the base's push {run['sha'][:12]} (inputs {run['inputs']})")
        return 0
    if args.command == "base-red-files":
        try:
            data = json.loads(Path(args.base_reds).read_text(encoding="utf-8"))
            reds = data["red"] if isinstance(data, dict) and isinstance(data.get("inputs"), str) and data["inputs"] else None
        except (OSError, ValueError, KeyError):
            reds = None
        if not isinstance(reds, list):
            return 0
        for file in base_red_files({str(name) for name in reds}, results([args.names])):
            print(file)
        return 0
    if args.command == "early-files":
        try:
            data = json.loads(Path(args.base_reds).read_text(encoding="utf-8"))
            reds = data["red"] if isinstance(data, dict) and isinstance(data.get("inputs"), str) and data["inputs"] else None
        except (OSError, ValueError, KeyError):
            reds = None
        if not isinstance(reds, list) or not 1 <= args.shard <= args.shard_count:
            return 0
        try:
            durations = json.loads(Path(args.durations).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            durations = {}
        durations = {str(k): float(v) for k, v in durations.items() if isinstance(v, (int, float)) and not isinstance(v, bool)
                     and 0 <= v < 86400} if isinstance(durations, dict) else {}
        only = None
        if args.only:
            only = {line.strip() for line in Path(args.only).read_text(encoding="utf-8").splitlines() if line.strip()}
        for file in early_files(reds, args.shard, args.shard_count, durations, only, Path(args.root) if args.root else None):
            print(file)
        return 0
    if args.command == "heads":
        ran: "int | list[int]" = args.count
        if args.matrix is not None:
            try:
                ran = sorted({int(entry["shard"]) for entry in json.loads(args.matrix)})
            except (ValueError, TypeError, KeyError):
                print(f"::error title=Webview head results::the shard matrix {args.matrix!r} is unreadable")
                return 1
            if not ran:
                print("::error title=Webview head results::the shard matrix names no shard")
                return 1
        why = join_heads(Path(args.shards), ran, Path(args.out))
        if why:
            print(f"::error title=Webview head results::{why}: that head shard published no results to judge")
            return 1
        return 0
    if args.command == "rerun-fits":
        try:
            files = [line.strip() for line in Path(args.files).read_text(encoding="utf-8").splitlines() if line.strip()]
        except OSError:
            files = []
        try:
            where = json.loads(Path(args.shards).read_text(encoding="utf-8"))
        except (OSError, ValueError):
            where = {}
        if not isinstance(where, dict):
            where = {}
        return 0 if rerun_fits(files, where, args.cap) else 1
    if args.command == "early-known":
        # Any failure leaves BASE and FILES as they were: every file in FILES still replays.
        early = []
        for path in sorted(Path(args.early_dir).glob("early-*.json")) if Path(args.early_dir).is_dir() else []:
            try:
                early.append(json.loads(path.read_text(encoding="utf-8")))
            except (OSError, ValueError):
                continue
        replay_path, known_path = Path(args.replay), Path(args.known)
        replay = [line for line in replay_path.read_text(encoding="utf-8").splitlines() if line]
        known_now = json.loads(known_path.read_text(encoding="utf-8"))
        if not isinstance(known_now, dict):
            return 1
        merged, left = early_known(early, args.sha, replay, known_now)
        print(f"react-apps-base-early answers for {len(replay) - len(left)} of {len(replay)} files to replay")
        known_path.write_text(json.dumps(merged, sort_keys=True) + "\n", encoding="utf-8")
        replay_path.write_text("".join(f"{file}\n" for file in left), encoding="utf-8")
        return 0
    if args.command == "flaky-only":
        # Any failure leaves FILES as it was: every file in it still replays.
        replay_path = Path(args.replay)
        replay = [line for line in replay_path.read_text(encoding="utf-8").splitlines() if line]
        names = {line.strip() for line in Path(args.flaky).read_text(encoding="utf-8").splitlines() if line.strip()}
        left, dropped = flaky_only(replay, names, results([args.names]))
        print(f"{len(dropped)} of {len(replay)} files to replay hold only reds flaky on the base: they only warn, unreplayed")
        replay_path.write_text("".join(f"{file}\n" for file in left), encoding="utf-8")
        return 0
    if args.command == "known":
        base, replay = known(load(args.history), args.inputs, results([args.names]))
        Path(args.out).write_text(json.dumps(base, sort_keys=True) + "\n", encoding="utf-8")
        for file in replay:
            print(file)
        return 0
    if args.command == "record":
        if not args.inputs.strip():
            print("webview test history: no inputs key; nothing recorded", file=sys.stderr)
            return 1
        runs = record(load(args.history), args.sha, args.time, results(args.results), args.inputs, args.attempt)
        Path(args.out).parent.mkdir(parents=True, exist_ok=True)
        Path(args.out).write_text(json.dumps({"runs": runs}, separators=(",", ":")) + "\n", encoding="utf-8")
        print(f"webview test history: {len(runs)} push runs")
        return 0
    names = None
    if args.names:
        names = sorted(name for name, ok in results([args.names]).items() if not ok)
    for name in flaky(load(args.history), names):
        print(name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
