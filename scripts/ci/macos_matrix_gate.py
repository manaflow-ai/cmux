#!/usr/bin/env python3
"""The decisions of nightly.yml's macOS VM matrix (scripts/ci/nightly-steps/macos-matrix-gate.sh in the
macos-matrix-nightly job, and the signing job's wait for that job), in one place a test can run on Linux.

  macos_matrix_gate.py majors --images images.json --host-os 27.0.1 [--cached-file FILE]
      Print "MAJORS SKIPPED" (comma-separated, "-" for none): the images.json majors whose host_os_min the
      host meets (and, with FILE, whose pinned digest is in FILE, `tart list --source oci --quiet`), then the
      others.
  macos_matrix_gate.py failed --matrix matrix.json
      Print the majors whose verdict is FAIL (comma-separated, "-" for none): the ones a second attempt
      runs again.
  macos_matrix_gate.py no-verdict --majors 26,27 --reason TEXT
      Print a matrix.json whose rows are NO-VERDICT (a run that left no matrix.json).
  macos_matrix_gate.py merge --out FILE MATRIX.json...
      Write the union of the matrix.json rows to FILE.
  macos_matrix_gate.py verdict --dir DIR --majors 14,15 [--summary FILE]
      Read DIR/attempt-N/matrix.json and print pass, fail or cannot-run for the whole matrix. A major is
      a fail only when its last attempt is a FAIL (a check failed or a crash report); a NO-VERDICT (no
      VM, no image, a harness error) is cannot-run. A fail wins over a cannot-run: a build that failed a
      check on one major is held even when another major could not run. FILE gets a Markdown table.
  macos_matrix_gate.py need-gb --images images.json --major 15
      Print the GB one major's image takes on the host while it runs (its unpacked image and the clone's writes).
  macos_matrix_gate.py await-artifact --name NAME [--name NAME2] --producers JOB[,JOB] --wait-minutes N
      Wait for this run's artifact NAME (the DMG a producer job hands over; NAME2 only once every producer finished
      without NAME). Print `found NAME ID DIGEST` (exit 0), `gone WHY` (exit 3: every producer job finished without
      one) or `timeout WHY` (exit 4).
  macos_matrix_gate.py download-artifact --id ID --out FILE [--digest sha256:HEX]
      Download an artifact's zip, refused unless its SHA-256 is DIGEST. The token goes only to the GitHub API,
      never to the storage host it redirects to.
  macos_matrix_gate.py job-done --job NAME
      Exit 0 when this run attempt's job NAME has finished (the matrix stops early when nobody waits for it).
  macos_matrix_gate.py artifact-consumer-skipped --job NAME
      Exit 0 when one bounded read confirms that this run attempt's only job named NAME was skipped.
  macos_matrix_gate.py await-job --job macos-matrix-nightly --marker STEP --hold-minutes N
      The signing job's wait. Exit 0 only when the job finished with success and its STEP (the pass marker)
      ran; a failure, a cancelled or skipped job, a job that is not in the run, no answer within N minutes,
      or an unreadable API exit 1. It fails closed: a build is published only on a pass. With --daily: a job
      this run skipped because the matrix already ran today (`due` says not due) is not a hold either.
      A job not listed yet is waited for while a job feeding it (a name that starts with "NAME ": the VM legs
      and the retry route of the pool) is listed and not finished, and for the grace after the last one finished.
  macos_matrix_gate.py due --job macos-matrix-nightly [--github-output FILE]
      Print `due WHY` or `not-due WHY`: the matrix runs once a day (Leo, 2026-12-04: "we can just put those like
      in daily or so instead of e ery nightly run"), on the first nightly-next publish run of each UTC day. Not
      due when another nightly.yml run since 00:00Z has a JOB that is running or finished with success or
      failure, or a leg (a job named "JOB leg ...") that did, or any "JOB ..." job (the DMG wait) still running: the
      legs of the first run hold the day from the moment its DMG wait starts, not only once the aggregate runs (Leo,
      2026-12-06: "WHY IS EVERYTHING RUNNING EVERY FUCKING BUILD"; the aggregate alone never showed as running
      while the legs ran, so every run of the day was due). vars.MACOS_MATRIX_EVERY_RUN (any value) makes every run
      due; an unreadable API is not due unless vars.MACOS_MATRIX_BLOCKS is set (then the check runs, as the publish
      waits on it).
  macos_matrix_gate.py retry-route --route JSON --legs DIR
      Print the compact JSON list of {i, major, host, slots, leg} to run again on another host: each routed major whose
      primary leg (DIR/**/leg.json) reported noroom or cannot-run, or reported nothing, and has a fallback host.
      A fail is never run elsewhere. With --github-output FILE: append retry=<that list> and host_<i>=<host>
      (macos-matrix-vm-fallback's runs-on reads host_<i> by its leg's index).
  macos_matrix_gate.py aggregate --images images.json --legs DIR [--summary FILE] [--github-output FILE]
      Print "VERDICT CHECKED" for the whole matrix from the legs: a fallback leg's verdict replaces its
      primary's noroom or cannot-run; pass only when every images.json major passed, fail when one failed, none
      when the rest checked nothing because nobody waited, else cannot-run. CHECKED is the build every passing leg
      checked ("-" when none, cannot-run when legs checked different builds). FILE gets a Markdown table.
      With --github-output (the aggregator job): append verdict= and checked= to it, and exit 1 unless the
      verdict is pass or none.

The GitHub reads use GH_TOKEN, GITHUB_API_URL, GITHUB_REPOSITORY, GITHUB_RUN_ID and GITHUB_RUN_ATTEMPT.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

sys.path.insert(0, str(Path(__file__).resolve().parent))
import deadline_http  # noqa: E402
import gh_http  # noqa: E402
from github_refusal import describe  # noqa: E402

# An image's room on the host beyond its unpacked size: the clone's own writes while the guest runs.
CLONE_GB = 8
# A job not listed yet right after the run queued it is given this long to appear.
MISSING_GRACE_S = 300
# `due` reads at most this many of today's candidate nightly.yml runs.
DUE_MAX_RUNS = 100
DUE_BATCH_SIZE = 4
DAILY_MATRIX_BRANCHES = {"macos-matrix-nightly": "nightly-next"}


def matrix_ran(job: Mapping[str, Any] | None) -> bool:
    """A matrix job that checked (or is checking) a build: running, or finished with success or failure."""
    if job is None:
        return False
    return job.get("status") == "in_progress" or (job.get("status") == "completed"
                                                  and job.get("conclusion") in ("success", "failure"))


def _due_run_eligible(run: Mapping[str, Any], job_name: str, this_run: str) -> bool:
    run_id = run.get("id")
    if run_id is None or str(run_id) == str(this_run):
        return False
    expected_branch = DAILY_MATRIX_BRANCHES.get(job_name)
    if expected_branch:
        branch = run.get("head_branch")
        if branch is not None and branch != "" and branch != expected_branch:
            return False
    return True


def _run_holds_day(run_id: Any, jobs: Iterable[Mapping[str, Any]], job_name: str) -> str | None:
    for job in jobs:
        name = str(job.get("name") or "")
        if (name == job_name or name.startswith(f"{job_name} leg ")) and matrix_ran(job):
            return f"{name} already ran today in run {run_id}"
        if name.startswith(f"{job_name} ") and job.get("status") == "in_progress":
            return f"{name} is running in run {run_id}"
    return None


def due(runs: Iterable[Mapping[str, Any]], jobs_of: Callable[[Any], list], job_name: str,
        this_run: str) -> tuple[bool, str]:
    """(due, why): due unless another of today's runs (RUNS, newest first) has a JOB_NAME that ran.

    The daily matrix runs on the first eligible run of the UTC day, so probing oldest-first in
    bounded batches finds an earlier hit on the first batch instead of scanning every later run.
    """
    candidates: list[Any] = []
    seen: set[str] = set()
    for run in runs:
        if not isinstance(run, Mapping) or not _due_run_eligible(run, job_name, this_run):
            continue
        rid = run.get("id")
        key = str(rid)
        if key in seen:
            continue
        seen.add(key)
        candidates.append(rid)
        if len(candidates) >= DUE_MAX_RUNS:
            break
    # RUNS arrives newest-first from GitHub; check oldest-first because the earliest run of the day ran the matrix.
    candidates.reverse()
    batch_size = max(1, DUE_BATCH_SIZE)
    for start in range(0, len(candidates), batch_size):
        batch = candidates[start:start + batch_size]
        loaded: dict[int, list] = {}
        errors: dict[int, BaseException] = {}
        if len(batch) == 1:
            try:
                loaded[0] = jobs_of(batch[0])
            except (Exception, SystemExit) as exc:  # noqa: BLE001 - consistent with multi-run batch path
                errors[0] = exc
        else:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(batch)) as pool:
                futures = {idx: pool.submit(jobs_of, rid) for idx, rid in enumerate(batch)}
                for idx, fut in futures.items():
                    try:
                        loaded[idx] = fut.result()
                    except (Exception, SystemExit) as exc:  # noqa: BLE001 - raise in batch order if no earlier hit
                        errors[idx] = exc
        for idx, rid in enumerate(batch):
            if idx in errors:
                raise errors[idx]
            why = _run_holds_day(rid, loaded[idx], job_name)
            if why is not None:
                return False, why
    return True, f"no {job_name} ran today yet"


def todays_runs(repo: str, token: str, now: float | None = None, *, branch: str | None = None) -> list:
    day = time.strftime("%Y-%m-%dT00:00:00Z", time.gmtime(time.time() if now is None else now))
    query = f"created=%3E%3D{day}&per_page=100"
    if branch:
        query = f"branch={urllib.parse.quote(branch, safe='')}&{query}"
    data = api(f"repos/{repo}/actions/workflows/nightly.yml/runs?{query}", token)
    runs = data.get("workflow_runs") if isinstance(data, dict) else None
    if not isinstance(runs, list):
        raise RuntimeError("the runs response has no `workflow_runs` list")
    return runs


def latest_jobs(repo: str, token: str) -> Callable[[Any], list]:
    def read(run_id: Any) -> list:
        data = api(f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100", token)
        batch = data.get("jobs") if isinstance(data, dict) else None
        if not isinstance(batch, list):
            raise RuntimeError("the jobs response has no `jobs` list")
        return batch
    return read


def majors(images: Path, host_os: str, cached: list[str] | None) -> tuple[list[str], list[str]]:
    host_major = int(host_os.split(".")[0])
    ok, skipped = [], []
    for image in json.loads(images.read_text())["images"]:
        digest = image["digest"]
        held = cached is None or any(digest in line for line in cached)
        new_enough = host_major >= int(image.get("host_os_min") or 0)
        (ok if held and new_enough else skipped).append(image["major"])
    return ok, skipped


def failed(matrix: Path) -> list[str]:
    rows = json.loads(matrix.read_text())
    return [m for m, row in rows.items() if row.get("verdict") == "FAIL"]


def last_rows(directory: Path, wanted: list[str]) -> dict[str, dict]:
    """Each major's row from the last attempt that ran it."""
    rows: dict[str, dict] = {}
    attempts: list[tuple[int, str, Path]] = []
    try:
        with os.scandir(directory) as entries:
            for entry in entries:
                if entry.name.startswith("attempt-") and entry.is_dir():
                    matrix_path = Path(entry.path) / "matrix.json"
                    if matrix_path.is_file():
                        attempts.append((int(entry.name.split("-")[1]), entry.name, matrix_path))
    except OSError:
        pass
    attempts.sort(key=lambda item: (item[0], item[1]))
    for _, name, attempt in attempts:
        for major, row in json.loads(attempt.read_text()).items():
            rows[major] = {**row, "attempt": name}
    return {m: rows.get(m, {"verdict": "NO-VERDICT", "failure": "never ran"}) for m in wanted}


def verdict(rows: dict[str, dict]) -> str:
    verdicts = [r.get("verdict") for r in rows.values()]
    if "FAIL" in verdicts:
        return "fail"
    if verdicts and all(v == "PASS" for v in verdicts):
        return "pass"
    return "cannot-run"


def summary(rows: dict[str, dict]) -> str:
    bad = [f"macOS {m} ({r.get('os', '?')}) failed {', '.join(r.get('failed_steps') or []) or r.get('failure') or 'a check'}"
           f"{' with ' + str(r.get('crashes')) + ' crash report(s)' if r.get('crashes') else ''}"
           for m, r in rows.items() if r.get("verdict") == "FAIL"]
    lines = ["; ".join(bad) if bad else "every checked macOS passed", "",
             "| macOS | guest | verdict | failed checks | crashes | attempt |", "| --- | --- | --- | --- | --- | --- |"]
    for m, r in rows.items():
        lines.append(f"| {m} | {r.get('os', '?')} | {r.get('verdict')} | {', '.join(r.get('failed_steps') or []) or r.get('failure') or '-'}"
                     f" | {r.get('crashes', '-')} | {r.get('attempt', '-')} |")
    return "\n".join(lines) + "\n"


def need_gb(images: Path, major: str) -> int:
    """GB the major's image takes on the host while it runs: the measured unpacked size when images.json has it,
    else 1.4 times the compressed size (the measured images unpacked to 1.2 to 1.3 times), else 50; plus the
    clone's writes."""
    data = json.loads(images.read_text())
    image = next(i for i in data["images"] if i["major"] == major)
    measured_kb = (data.get("images_disk_on_host_kb") or {}).get(major)
    if measured_kb:
        size = measured_kb * 1024 / 1e9
    elif image.get("compressed_bytes"):
        size = image["compressed_bytes"] * 1.4 / 1e9
    else:
        size = 50
    return int(size + 0.999) + CLONE_GB


def read_failure(err: BaseException) -> tuple[str, bool]:
    """(GitHub's reason, whether it is a spent rate-limit bucket). A spent bucket comes back at its reset, so a wait
    rides it out up to its own deadline instead of counting it toward max_errors."""
    why = describe(err)
    spent = (isinstance(err, urllib.error.HTTPError) and err.code in (403, 429)
             and ("rate limit" in why.lower() or "X-RateLimit-Remaining=0" in why))
    return why, spent


def newest(jobs: Iterable[Mapping[str, Any]], name: str) -> Mapping[str, Any] | None:
    found = [j for j in jobs if j.get("name") == name]
    return max(found, key=lambda j: j.get("id") or 0) if found else None


def await_job(fetch: Callable[[], list], job_name: str, marker: str, hold_s: float, *,
              clock: Callable[[], float] = time.monotonic, sleep: Callable[[float], None] = time.sleep,
              interval_s: float = 60, max_errors: int = 5, grace_s: float = MISSING_GRACE_S) -> tuple[bool, str]:
    """(passed, why) for the matrix job of this run attempt, read every interval for at most hold_s.

    Only a finished job with conclusion success whose `marker` step succeeded is a pass. Everything else
    holds the build: a failure; a cancelled, skipped or timed-out job; a job missing from the run; no
    answer within hold_s; max_errors failed reads in a row (a spent rate-limit bucket is waited out instead).
    The aggregating job is listed only once the jobs it needs finished, so a missing job is waited for while a job
    feeding it ("JOB_NAME ...", the pool's VM legs) runs, and for grace_s after the last one was seen running.
    """
    start = clock()
    missing_since = start
    errors = 0
    why = "never looked"
    while True:
        try:
            jobs = fetch()
            errors = 0
        except Exception as err:  # noqa: BLE001 - an unreadable API holds the build
            reason, spent = read_failure(err)
            errors += 0 if spent else 1
            why = f"could not read the run's jobs ({reason})"
            if errors >= max_errors or clock() - start >= hold_s:
                return False, why
            sleep(interval_s)
            continue
        elapsed = clock() - start
        job = newest(jobs, job_name)
        feeders = [j for j in jobs if str(j.get("name") or "").startswith(f"{job_name} ")
                   and j.get("status") != "completed"]
        if job is None and feeders:
            missing_since = clock()
            why = f"{job_name} waits for {len(feeders)} of its legs ({int(elapsed // 60)} min)"
        elif job is None:
            if clock() - missing_since >= min(grace_s, hold_s):
                return False, f"{job_name} is not in this run attempt"
            why = f"{job_name} is not listed yet"
        elif job.get("status") == "completed":
            conclusion = str(job.get("conclusion") or "unknown")
            marked = any(s.get("name") == marker and s.get("conclusion") == "success"
                         for s in job.get("steps") or [] if isinstance(s, Mapping))
            if conclusion == "success" and marked:
                return True, f"{job_name} passed ({marker!r} ran)"
            if conclusion == "success":
                return False, f"{job_name} finished without a verdict on this build ({marker!r} did not run)"
            return False, f"{job_name} finished: {conclusion}"
        else:
            state = "running" if job.get("status") == "in_progress" else "waiting for its runner"
            why = f"{job_name} is {state} ({int(elapsed // 60)} min)"
        if elapsed >= hold_s:
            return False, f"no verdict within {int(hold_s // 60)} min: {why}"
        sleep(max(1.0, min(interval_s, hold_s - elapsed)))


# A leg that could not check on its host (no room under the floor, no VM slot, no image, a VM that did not boot, a
# runner that died): another host may take it. A fail is the build's, and a none means nobody waited.
RETRYABLE = ("noroom", "cannot-run")


def read_legs(directory: Path) -> list[dict]:
    """Every leg.json under directory (one per downloaded leg artifact)."""
    found: list[Path] = []
    if directory.is_dir():
        stack = [str(directory)]
        while stack:
            cur = stack.pop()
            try:
                with os.scandir(cur) as entries:
                    for entry in entries:
                        if entry.name == "leg.json" and entry.is_file():
                            found.append(Path(entry.path))
                        elif entry.is_dir(follow_symlinks=False):
                            stack.append(entry.path)
            except OSError:
                continue
    found.sort()
    legs = []
    for path in found:
        try:
            leg = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(leg, dict) and leg.get("major"):
            legs.append(leg)
    return legs


def leg_of(legs: list[dict], major: str, kind: str) -> dict | None:
    found = [leg for leg in legs if str(leg.get("major")) == major and leg.get("leg", "primary") == kind]
    return found[-1] if found else None


def retry_route(route: list[dict], legs: list[dict]) -> list[dict]:
    """[{i, major, host, slots, leg: fallback}] for each routed major whose primary leg could not check on its host
    (or never reported) and that has a fallback label: the matrix of nightly.yml macos-matrix-vm-fallback, which
    runs the primary legs' steps."""
    out = []
    for entry in route:
        major, fallback = str(entry.get("major")), str(entry.get("fallback") or "")
        primary = leg_of(legs, major, "primary")
        if fallback and (primary is None or primary.get("verdict") in RETRYABLE):
            out.append({"i": len(out), "major": major, "host": fallback,
                        "slots": int(entry.get("fallback_slots") or 1), "leg": "fallback"})
    return out


# Leo, 2026-12-05: never hold a nightly on macOS 14 or on Intel. A major below this one, or an Intel (x86_64) image,
# still runs and reports (its row, a red leg, an ::error line and the report_only_failed output), but only current
# macOS on Apple Silicon decides whether the build is published.
BLOCKING_MAJOR_MIN = 15
INTEL_ARCHES = ("x86_64", "intel", "amd64", "x64")


def blocks_publish(major: str, arch: str = "") -> bool:
    """True when this macOS image's verdict may hold the nightly: macOS 15 or newer on Apple Silicon."""
    if str(arch or "").lower() in INTEL_ARCHES:
        return False
    try:
        return int(str(major).split(".")[0]) >= BLOCKING_MAJOR_MIN
    except ValueError:
        return True


def aggregate(majors_wanted: list[str], legs: list[dict],
              arches: Mapping[str, str] | None = None) -> tuple[str, str, list[dict]]:
    """(verdict, checked, rows): one row per wanted major, the leg that decides it. Only the rows that block
    publishing (blocks_publish) decide the verdict; the others carry report_only and never hold the build."""
    arches = arches or {}
    rows = []
    for major in majors_wanted:
        primary, fallback = leg_of(legs, major, "primary"), leg_of(legs, major, "fallback")
        if fallback is not None and (primary is None or primary.get("verdict") in RETRYABLE):
            row = {**fallback, "after": f"{(primary or {}).get('host') or 'no leg'}: "
                                        f"{(primary or {}).get('verdict') or 'no report'}"}
        elif primary is not None:
            row = dict(primary)
        else:
            row = {"verdict": "cannot-run", "reason": "no leg reported a verdict"}
        row = {"major": major, **{k: v for k, v in row.items() if k != "major"}}
        if not blocks_publish(major, arches.get(major, "")):
            row["report_only"] = True
        rows.append(row)
    gating = [r for r in rows if not r.get("report_only")]
    verdicts = [r.get("verdict") for r in gating]
    checked = sorted({str(r.get("checked") or "") for r in gating if r.get("verdict") == "pass"} - {""})
    if "fail" in verdicts:
        return "fail", ",".join(checked) or "-", rows
    if gating and all(v == "pass" for v in verdicts):
        if len(checked) != 1:
            for r in gating:
                r["reason"] = f"the legs checked different builds ({', '.join(checked) or 'none named'})"
            return "cannot-run", "-", rows
        return "pass", checked[0], rows
    if gating and all(v in ("pass", "none") for v in verdicts) and "none" in verdicts:
        return "none", "-", rows
    return "cannot-run", "-", rows


def aggregate_summary(verdict_: str, rows: list[dict]) -> str:
    lines = [f"### macOS matrix: {verdict_}", "", "| macOS | host | leg | verdict | seconds | reason |",
             "| --- | --- | --- | --- | --- | --- |"]
    for r in rows:
        reason = str(r.get("reason") or "-").replace("|", "/")
        if r.get("after"):
            reason = f"{reason} (after {r['after']})"
        if r.get("report_only"):
            reason = f"{reason} (report-only: never holds the nightly)"
        lines.append(f"| {r['major']} | {r.get('host') or '-'} | {r.get('leg') or '-'} | {r.get('verdict')} "
                     f"| {r.get('seconds', '-')} | {reason} |")
    return "\n".join(lines) + "\n"


def producers_done(jobs: Iterable[Mapping[str, Any]], producers: list[str]) -> bool:
    """True when each producer (a job name, or the start of a matrix job's name) is listed and all are finished."""
    jobs = list(jobs)
    for name in producers:
        found = [j for j in jobs if str(j.get("name") or "").startswith(name)]
        if not found or any(j.get("status") != "completed" for j in found):
            return False
    return True


def await_artifact(fetch_artifacts: Callable[[], list], fetch_jobs: Callable[[], list], names: list[str],
                   producers: list[str], wait_s: float, *, clock: Callable[[], float] = time.monotonic,
                   sleep: Callable[[float], None] = time.sleep, interval_s: float = 60,
                   jobs_every: int = 3, max_errors: int = 10) -> tuple[str, str]:
    """("found", "NAME ID [sha256:DIGEST]"); ("gone", why) once every producer finished without one; or ("timeout", why).

    `names` in the order publication prefers them (publish-select-build.sh takes the run's own build over a
    recovered one): the first is taken as soon as it is there; a later one only once every producer finished, so the
    matrix never checks a build that publication would pass over."""
    def look(final: bool) -> str | None:
        artifacts = [a for a in fetch_artifacts() if not a.get("expired")]
        for rank, name in enumerate(names):
            found = [a for a in artifacts if a.get("name") == name]
            if found and (rank == 0 or final):
                one = max(found, key=lambda a: a.get("id") or 0)
                return f"{name} {one['id']} {one.get('digest') or ''}".strip()
        return None

    start = clock()
    errors = 0
    polls = 0
    why = "never looked"
    wanted = " or ".join(names)
    while True:
        try:
            found = look(final=False)
            if found:
                return "found", found
            if polls % jobs_every == 0 and producers_done(fetch_jobs(), producers):
                found = look(final=True)  # every producer is done: any handed-over build, by preference
                if found:
                    return "found", found
                return "gone", f"{', '.join(producers)} finished without handing over {wanted}"
            errors = 0
            why = f"{wanted} is not handed over yet"
        except Exception as err:  # noqa: BLE001 - keep waiting through a few failed reads
            reason, spent = read_failure(err)
            errors += 0 if spent else 1
            why = f"could not read the run ({reason})"
            if errors >= max_errors:
                return "timeout", why
        polls += 1
        elapsed = clock() - start
        if elapsed >= wait_s:
            return "timeout", f"no {wanted} within {int(wait_s // 60)} min: {why}"
        sleep(max(1.0, min(interval_s, wait_s - elapsed)))


def _request(url: str, token: str = "") -> urllib.request.Request:
    headers = {"Accept": "application/vnd.github+json", "User-Agent": "cmux-macos-matrix/1",
               "X-GitHub-Api-Version": "2022-11-28"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    return urllib.request.Request(url, headers=headers)


def api_base() -> str:
    return os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")


def api(path: str, token: str, *, timeout: float = 30) -> Any:
    if not token:
        raise RuntimeError("no GH_TOKEN")
    _, body, _ = gh_http.request(_request(f"{api_base()}/{path}", token), timeout, raise_errors=True)
    return json.loads(body)


def _paged_list(fetch_page: Callable[[int], Any], key: str, max_pages: int) -> list:
    data = fetch_page(1)
    first = data.get(key) if isinstance(data, dict) else None
    if not isinstance(first, list):
        raise RuntimeError(f"the {key} response has no `{key}` list")
    found: list = list(first)
    if len(first) < 100 or max_pages <= 1:
        return found
    total_count = data.get("total_count")
    if isinstance(total_count, int) and total_count > 100:
        last_page = min(max_pages, (total_count + 99) // 100)
        rest_pages = list(range(2, last_page + 1))
        if len(rest_pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(rest_pages))) as pool:
                rest = list(pool.map(fetch_page, rest_pages))
        else:
            rest = [fetch_page(p) for p in rest_pages]
        for page_data in rest:
            batch = page_data.get(key) if isinstance(page_data, dict) else None
            if not isinstance(batch, list):
                raise RuntimeError(f"the {key} response has no `{key}` list")
            found.extend(batch)
            if len(batch) < 100:
                break
        return found
    for page in range(2, max_pages + 1):
        page_data = fetch_page(page)
        batch = page_data.get(key) if isinstance(page_data, dict) else None
        if not isinstance(batch, list):
            raise RuntimeError(f"the {key} response has no `{key}` list")
        found.extend(batch)
        if len(batch) < 100:
            break
    return found


def run_jobs(repo: str, token: str, run_id: str, attempt: str) -> Callable[[], list]:
    def read() -> list:
        return _paged_list(
            lambda page: api(f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100&page={page}", token),
            "jobs",
            5,
        )
    return read


def read_tokens(token: str, spares: Iterable[str] = ()) -> list[str]:
    """Pool tokens (GH_TOKEN_SPARES) first, then GH_TOKEN last, deduplicated and non-empty."""
    ordered: list[str] = []
    for candidate in (*spares, token):
        if candidate and candidate not in ordered:
            ordered.append(candidate)
    return ordered


def artifact_consumer_skipped(repo: str, token: str, run_id: str, attempt: str, name: str, *,
                              spares: Iterable[str] = ()) -> bool:
    """Skip the handoff only on one unambiguous terminal job from the exact attempt."""
    if not run_id.isdecimal() or not attempt.isdecimal() or int(attempt) < 1:
        return False
    tokens = read_tokens(token, spares)
    if not tokens:
        return False
    path = f"repos/{repo}/actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100"
    data = None
    for index, candidate in enumerate(tokens):
        try:
            data = api(path, candidate, timeout=5)
            break
        except urllib.error.HTTPError as error:
            if error.code in (401, 403, 429) and index + 1 < len(tokens):
                continue
            return False
        except Exception:  # noqa: BLE001 - an unknown job state keeps the upload
            return False
    if data is None:
        return False
    jobs = data.get("jobs") if isinstance(data, dict) else None
    # A later page can contain another row with the same name. Keep the upload if this one read is incomplete.
    if not isinstance(jobs, list) or data.get("total_count") != len(jobs):
        return False
    if any(not isinstance(job, dict) or not isinstance(job.get("name"), str) for job in jobs):
        return False
    matching = [job for job in jobs if job["name"] == name]
    if len(matching) != 1:
        return False
    job = matching[0]
    # The attempt-specific route supplies the scope even when a job row omits run_attempt.
    run_attempt = int(attempt)
    return (
        job.get("run_id") == int(run_id)
        and job.get("run_attempt", run_attempt) == run_attempt
        and job.get("status") == "completed"
        and job.get("conclusion") == "skipped"
    )


def run_artifacts(repo: str, token: str, run_id: str) -> Callable[[], list]:
    def read() -> list:
        return _paged_list(
            lambda page: api(f"repos/{repo}/actions/runs/{run_id}/artifacts?per_page=100&page={page}", token),
            "artifacts",
            3,
        )
    return read


def download_artifact(repo: str, token: str, artifact_id: str, out: Path, digest: str = "") -> None:
    """The artifact's zip: the API answers with a redirect to signed storage, which is fetched without the token.
    With `digest` (the artifact's sha256:HEX), a zip with any other SHA-256 is refused."""
    if not token:
        raise RuntimeError("no GH_TOKEN")
    url = f"{api_base()}/repos/{repo}/actions/artifacts/{artifact_id}/zip"
    status, body, headers = gh_http.request(_request(url, token), 30, follow_redirects=False)
    location = headers.get("Location") if status in (301, 302, 303, 307, 308) else None
    if not location:
        if status >= 400:
            raise urllib.error.HTTPError(url, status, body.decode("utf-8", "replace")[:300], headers, None)
        raise RuntimeError("the artifact API answered without a redirect")
    part = out.with_name(out.name + ".part")
    sha = hashlib.sha256()
    # The signed storage URL, without the token: the whole zip within 30 min, and 120 s of silence ends it.
    with deadline_http.stream(_request(location), 1800, stall=120, raise_errors=True) as resp, part.open("wb") as fh:
        while chunk := resp.read(1 << 20):
            sha.update(chunk)
            fh.write(chunk)
    if digest and digest.removeprefix("sha256:") != sha.hexdigest():
        part.unlink()
        raise RuntimeError(f"the artifact's SHA-256 is {sha.hexdigest()}, not {digest}")
    part.replace(out)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("majors")
    p.add_argument("--images", type=Path, required=True)
    p.add_argument("--host-os", required=True)
    p.add_argument("--cached-file", type=Path)
    p = sub.add_parser("failed")
    p.add_argument("--matrix", type=Path, required=True)
    p = sub.add_parser("no-verdict")
    p.add_argument("--majors", required=True)
    p.add_argument("--reason", required=True)
    p = sub.add_parser("merge")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("matrices", type=Path, nargs="+")
    p = sub.add_parser("verdict")
    p.add_argument("--dir", type=Path, required=True)
    p.add_argument("--majors", required=True)
    p.add_argument("--summary", type=Path)
    p = sub.add_parser("need-gb")
    p.add_argument("--images", type=Path, required=True)
    p.add_argument("--major", required=True)
    p = sub.add_parser("retry-route")
    p.add_argument("--route", required=True)
    p.add_argument("--legs", type=Path, required=True)
    p.add_argument("--github-output", type=Path)
    p = sub.add_parser("aggregate")
    p.add_argument("--images", type=Path, required=True)
    p.add_argument("--legs", type=Path, required=True)
    p.add_argument("--summary", type=Path)
    p.add_argument("--github-output", type=Path)
    for command in ("await-artifact", "download-artifact", "job-done", "artifact-consumer-skipped", "await-job", "due"):
        p = sub.add_parser(command)
        p.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux"))
        p.add_argument("--run-id", default=os.environ.get("GITHUB_RUN_ID", ""))
        p.add_argument("--attempt", default=os.environ.get(
            "GITHUB_RUN_ATTEMPT", "" if command == "artifact-consumer-skipped" else "1"))
        if command == "await-artifact":
            p.add_argument("--name", action="append", required=True, help="repeat in order of preference")
            p.add_argument("--producers", required=True)
            p.add_argument("--wait-minutes", type=float, required=True)
        elif command == "download-artifact":
            p.add_argument("--id", required=True)
            p.add_argument("--out", type=Path, required=True)
            p.add_argument("--digest", default="")
        else:
            p.add_argument("--job", required=True)
        if command == "await-job":
            p.add_argument("--marker", required=True)
            p.add_argument("--hold-minutes", type=float, required=True)
            p.add_argument("--daily", action="store_true", help="a job skipped as not due today is no hold")
        if command == "due":
            p.add_argument("--github-output", type=Path)
    args = parser.parse_args(argv)
    token = os.environ.get("GH_TOKEN", "")
    if args.command == "majors":
        cached = args.cached_file.read_text().splitlines() if args.cached_file else None
        ok, skipped = majors(args.images, args.host_os, cached)
        print(",".join(ok) or "-", ",".join(skipped) or "-")
    elif args.command == "no-verdict":
        print(json.dumps({m: {"verdict": "NO-VERDICT", "failure": args.reason} for m in args.majors.split(",") if m}))
    elif args.command == "merge":
        rows: dict = {}
        for path in args.matrices:
            rows.update(json.loads(path.read_text()))
        args.out.write_text(json.dumps(rows, indent=1))
    elif args.command == "failed":
        print(",".join(failed(args.matrix)) or "-")
    elif args.command == "need-gb":
        print(need_gb(args.images, args.major))
    elif args.command == "retry-route":
        retry = retry_route(json.loads(args.route or "[]"), read_legs(args.legs))
        print(json.dumps(retry, separators=(",", ":")))
        if args.github_output:
            with args.github_output.open("a", encoding="utf-8") as out:
                out.write(f"retry={json.dumps(retry, separators=(',', ':'))}\n"
                          + "".join(f"host_{r['i']}={r['host']}\n" for r in retry))
    elif args.command == "aggregate":
        images_ = json.loads(args.images.read_text())["images"]
        wanted = [str(i["major"]) for i in images_]
        arches = {str(i["major"]): str(i.get("arch") or "") for i in images_}
        verdict_, checked, rows = aggregate(wanted, read_legs(args.legs), arches)
        report_failed = [r["major"] for r in rows if r.get("report_only") and r.get("verdict") != "pass"]
        for r in rows:
            if r["major"] in report_failed:
                print(f"::error title=macOS matrix (report-only)::macOS {r['major']} is {r.get('verdict')}: "
                      f"{r.get('reason') or 'see the job summary'}; it never holds the nightly")
        if args.summary:
            with args.summary.open("a", encoding="utf-8") as out:
                out.write(aggregate_summary(verdict_, rows))
        print(verdict_, checked)
        if args.github_output:
            with args.github_output.open("a", encoding="utf-8") as out:
                out.write(f"verdict={verdict_}\n" + (f"checked={checked}\n" if checked != "-" else "")
                          + f"report_only_failed={','.join(report_failed)}\n")
            if verdict_ not in ("pass", "none"):
                print(f"::error title=nightly-next macOS matrix::the macOS matrix is {verdict_} (the job summary's "
                      "table); the build is not published")
                return 1
    elif args.command == "await-artifact":
        state, value = await_artifact(run_artifacts(args.repo, token, args.run_id),
                                      run_jobs(args.repo, token, args.run_id, args.attempt), args.name,
                                      [p for p in args.producers.split(",") if p], args.wait_minutes * 60)
        print(state, value)
        return {"found": 0, "gone": 3}.get(state, 4)
    elif args.command == "download-artifact":
        download_artifact(args.repo, token, args.id, args.out, args.digest)
    elif args.command == "artifact-consumer-skipped":
        spares = (os.environ.get("GH_TOKEN_SPARES") or "").split()
        return 0 if artifact_consumer_skipped(args.repo, token, args.run_id, args.attempt, args.job, spares=spares) else 1
    elif args.command == "job-done":
        try:
            job = newest(run_jobs(args.repo, token, args.run_id, args.attempt)(), args.job)
        except Exception:  # noqa: BLE001 - unknown: the matrix goes on
            return 1
        return 0 if job is not None and job.get("status") == "completed" else 1
    elif args.command == "due":
        if os.environ.get("MACOS_MATRIX_EVERY_RUN"):
            is_due, why = True, "vars.MACOS_MATRIX_EVERY_RUN is set"
        else:
            try:
                is_due, why = due(todays_runs(args.repo, token, branch=DAILY_MATRIX_BRANCHES.get(args.job)), latest_jobs(args.repo, token), args.job,
                                  args.run_id)
            except Exception as err:  # noqa: BLE001 - unknown: not due, unless the publish waits on the matrix
                blocks = bool(os.environ.get("MACOS_MATRIX_BLOCKS"))
                is_due, why = blocks, (f"today's runs could not be read ({read_failure(err)[0]}); "
                                       + ("running it (vars.MACOS_MATRIX_BLOCKS is set)" if blocks
                                          else "skipped: an unreadable API never runs the matrix on every build"))
        print(("due " if is_due else "not-due ") + why)
        if args.github_output:
            with args.github_output.open("a", encoding="utf-8") as out:
                out.write(f"due={'true' if is_due else 'false'}\n")
    elif args.command == "await-job":
        passed, why = await_job(run_jobs(args.repo, token, args.run_id, args.attempt), args.job, args.marker,
                                args.hold_minutes * 60)
        if not passed and args.daily and why.endswith("finished: skipped"):
            try:
                is_due, due_why = due(todays_runs(args.repo, token, branch=DAILY_MATRIX_BRANCHES.get(args.job)), latest_jobs(args.repo, token), args.job,
                                      args.run_id)
            except Exception as err:  # noqa: BLE001 - unknown: the skip holds the build, as before
                is_due, due_why = True, f"today's runs could not be read ({read_failure(err)[0]})"
            if not is_due:
                passed, why = True, f"{args.job} is not due in this run: {due_why}"
        if passed:
            print(f"::notice title=nightly-next macOS matrix::{why}")
            return 0
        print(f"::error title=nightly-next macOS matrix::{why}; this build is not published")
        if os.environ.get("GITHUB_STEP_SUMMARY"):
            with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as out:
                out.write(f"## macOS matrix: not published\n\n{why}. See the {args.job} job of this run.\n")
        return 1
    else:
        rows = last_rows(args.dir, [m for m in args.majors.split(",") if m])
        if args.summary:
            args.summary.write_text(summary(rows))
        print(verdict(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
