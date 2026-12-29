#!/usr/bin/env python3
"""Three publication checks for the NEXT nightly, run just before anything is uploaded or a feed changes.

  nightly_publish_guard.py webview-verdict --source own|recovered|run --result R --checked-sha S --build-sha B
                                           [--run-id N] [--repo OWNER/REPO] [--wait-seconds N]
      Whether the build's tree passed the webview checks (check-nightly-webviews in nightly.yml: the pieces of
      webviews' `bun run check` that gate feat-cmux-next, scripts/ci/fast_gate_webviews_checks.py, which include
      the type check). An own build needs this run's job green on the exact build commit; a recovered build needs
      the same job green in the run that built it; run reads it as shelf-verdict does. Prints one line; exits 0 (green) or 3 (refuse: publish nothing).

  nightly_publish_guard.py shelf-verdict --source own|recovered|run --result R --checked-sha S --build-sha B
                                         [--run-id N] [--repo OWNER/REPO] [--wait-seconds N]
      Whether the build's App Store shelf works: every Discover listing installs and shows something
      (check-nightly-app-store-shelf in nightly.yml runs scripts/ci/app-store-shelf-check.sh, the App Store shelf
      workflow's tests, on the exact build commit). own and recovered read it as webview-verdict does; run (the
      one-job publisher, which does not wait on the job) reads the job in this run, --run-id, waiting up to
      --wait-seconds for it to finish. Prints one line; exits 0 (green) or 3 (refuse: publish nothing).

  nightly_publish_guard.py known-bad --repo OWNER/REPO [--sha SHA] [--build N] [--github-output PATH]
                                     [--list-file PATH | --list-ref REF]
      Whether the build's commit holds a listed bad commit without its fix. The list
      (.github/nightly-known-bad.json, {"pairs": [{"bad": SHA, "fix": SHA, "note": ...}]}) is read live from
      feat-cmux-next when the job runs, not when the run was dispatched, so a pair landed while a run builds
      still holds that run's publication. Writes skip=true|false and reason= to --github-output and a line to
      the step summary. Always exits 0: an unreadable list, commit or ancestry publishes with a warning, so a
      GitHub blip never stalls the feed.

2026-11-02: #32056 (fca2e5f4) landed a temporal-dead-zone read in SessionInfo.tsx (TS2448, which `bun run check`
reports), every agent pane showed "could not be drawn", and the NEXT nightly published 50298238a before the fix
#32160 (c8b7f59e) landed; two runs already building that tree could not be stopped.

The shelf check: Leo, 2026-11-16: "if i click install it means it works". The App Store shelf workflow ran only
on pull requests and pushes that touch the shelf's paths, so nothing stopped a nightly from publishing a tree
whose shelf was red (feat-cmux-next's shelf runs failed 2026-11-23 19:39-20:02Z).
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request
from typing import Callable, Optional

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import deadline_http  # noqa: E402
import gh_pages  # noqa: E402
from ci_process_tree import run_bounded  # noqa: E402

_HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)

SHA = re.compile(r"^[0-9a-f]{40}$")
# check-nightly-webviews's name: in nightly.yml and in the jobs a recovered build's run lists.
WEBVIEW_JOB = "nightly webview checks"
# check-nightly-app-store-shelf's name, read the same ways.
SHELF_JOB = "nightly App Store shelf"
LIST_PATH = ".github/nightly-known-bad.json"
LIST_REF = "feat-cmux-next"
GIT_SECONDS = 180


# ---------------------------------------------------------------- webview verdict

def job_verdict(job: str, what: str, source: str, result: str, checked_sha: str, build_sha: str,
                run_jobs_fn: Optional[Callable[[], list]] = None, wait_seconds: int = 0,
                sleep: Callable[[float], None] = time.sleep,
                clock: Callable[[], float] = time.monotonic) -> tuple[bool, str]:
    """(ok, line) for the check job named `job`. run_jobs_fn lists the jobs of the run to read (latest attempt):
    the run that built a recovered build, or (source run) this run, polled until the job completes."""
    if source == "own":
        if result != "success":
            return False, f"the {what} ({job}) are {result or 'missing'} for {build_sha}"
        if checked_sha != build_sha:
            return False, f"the {what} ran on {checked_sha or 'nothing'}, not the build commit {build_sha}"
        return True, f"{what} green on {build_sha}"
    if source in ("recovered", "run"):
        whose = "the recovered build's run" if source == "recovered" else "this run"
        deadline = clock() + (wait_seconds if source == "run" else 0)
        while True:
            try:
                jobs = run_jobs_fn() if run_jobs_fn else []
            except Exception as error:  # noqa: BLE001  (an unreadable run refuses, never publishes unchecked)
                return False, f"{whose}'s {what} could not be read ({error})"
            named = [entry for entry in jobs if entry.get("name") == job]
            if any(entry.get("conclusion") == "success" for entry in named):
                return True, f"{what} green in {whose} for {build_sha}"
            pending = named and all(entry.get("status", "completed") != "completed" for entry in named)
            if not pending or clock() >= deadline:
                seen = ",".join(sorted({str(entry.get("conclusion")) for entry in named})) or "missing"
                if pending:
                    seen = "still running"
                return False, f"{whose} has no green {job} job ({seen}) for {build_sha}"
            sleep(30)
    return False, f"unknown build source '{source}'"


def webview_verdict(source: str, result: str, checked_sha: str, build_sha: str,
                    recovered_jobs: Optional[Callable[[], list]] = None, wait_seconds: int = 0,
                    sleep: Callable[[float], None] = time.sleep,
                    clock: Callable[[], float] = time.monotonic) -> tuple[bool, str]:
    """(ok, line). recovered_jobs lists the jobs of the run that built a recovered build (latest attempt), or this
    run's jobs for source run (NIGHTLY_COMPONENT_GATES=block, where publish-nightly no longer needs the check)."""
    if source not in ("own", "recovered", "run"):
        return False, f"unknown build source '{source}'"
    return job_verdict(WEBVIEW_JOB, "webview checks", source, result, checked_sha, build_sha, recovered_jobs,
                       wait_seconds, sleep, clock)


def shelf_verdict(source: str, result: str, checked_sha: str, build_sha: str,
                  run_jobs_fn: Optional[Callable[[], list]] = None, wait_seconds: int = 0,
                  sleep: Callable[[float], None] = time.sleep,
                  clock: Callable[[], float] = time.monotonic) -> tuple[bool, str]:
    """(ok, line) for the App Store shelf check (check-nightly-app-store-shelf)."""
    return job_verdict(SHELF_JOB, "App Store shelf checks", source, result, checked_sha, build_sha,
                       run_jobs_fn, wait_seconds, sleep, clock)


def run_jobs(repo: str, run_id: str) -> list:
    if not re.fullmatch(r"[0-9]+", run_id or ""):
        raise ValueError(f"no run id ('{run_id}')")
    # One bounded page per call (scripts/ci/gh_pages.py): the gh quota wrapper refuses gh api's paginating flag.
    def fetch(url: str) -> dict:
        out = run_bounded(["gh", "api", url], capture_output=True, text=True, timeout=120)
        if out.returncode != 0:
            raise RuntimeError(out.stderr.strip().replace("\n", " ") or f"gh exited {out.returncode}")
        return {"jobs": json.loads(out.stdout)["jobs"]}
    try:
        jobs = gh_pages.items(fetch, f"repos/{repo}/actions/runs/{run_id}/jobs?filter=latest&per_page=100")
    except gh_pages.PageCapError as error:
        raise RuntimeError(str(error)) from None
    return [{"name": job.get("name"), "status": job.get("status"), "conclusion": job.get("conclusion")}
            for job in jobs]


# ---------------------------------------------------------------- known-bad list

def parse_pairs(text: str) -> list[dict]:
    """The list's pairs. Raises ValueError on anything malformed (the caller publishes with a warning)."""
    data = json.loads(text)
    pairs = data.get("pairs") if isinstance(data, dict) else None
    if not isinstance(pairs, list):
        raise ValueError("no 'pairs' list")
    out = []
    for pair in pairs:
        bad, fix = (pair or {}).get("bad", ""), (pair or {}).get("fix", "")
        if not SHA.match(bad) or not SHA.match(fix):
            raise ValueError(f"pair {pair!r} needs full 40-character 'bad' and 'fix' SHAs")
        out.append({"bad": bad, "fix": fix, "note": str(pair.get("note", ""))})
    return out


def decide(pairs: list[dict], contains: Callable[[str], Optional[bool]], sha: str) -> tuple[bool, str, list[str]]:
    """(skip, reason, warnings). contains(commit) says whether commit is in sha's history (None: unknown)."""
    bad_cache: dict[str, Optional[bool]] = {}
    unique_bads = list(dict.fromkeys(pair["bad"] for pair in pairs))
    if len(unique_bads) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(6, len(unique_bads))) as pool:
            futs = {commit: pool.submit(contains, commit) for commit in unique_bads}
            for commit in unique_bads:
                bad_cache[commit] = futs[commit].result()
    fix_cache: dict[str, Optional[bool]] = {}
    warnings = []
    for pair in pairs:
        bad = pair["bad"]
        has_bad = bad_cache[bad] if bad in bad_cache else contains(bad)
        bad_cache[bad] = has_bad
        if has_bad is None:
            warnings.append(f"could not tell whether {sha} contains {bad}; not held for it")
            continue
        if not has_bad:
            continue
        fix = pair["fix"]
        if fix not in fix_cache:
            fix_cache[fix] = contains(fix)
        has_fix = fix_cache[fix]
        if has_fix is None:
            warnings.append(f"{sha} contains {bad}, and whether it has the fix {fix} is unknown; not held for it")
            continue
        if not has_fix:
            note = f" ({pair['note']})" if pair["note"] else ""
            return True, f"{sha} contains known-bad {bad[:12]} without its fix {fix[:12]}{note}", warnings
    return False, f"{sha} holds no listed bad commit without its fix", warnings


def _repo_matches(git_dir: str, repo: str) -> bool:
    try:
        out = subprocess.run(["git", "-C", git_dir, "config", "--get", "remote.origin.url"],
                             capture_output=True, text=True, timeout=10, start_new_session=True)
    except (subprocess.SubprocessError, OSError):
        return False
    if out.returncode != 0:
        return False
    url = out.stdout.strip().rstrip("/")
    if url.endswith(".git"):
        url = url[:-4]
    return url.endswith(f"/{repo}") or url.endswith(f":{repo}")


def local_list(repo: str, ref: str, path: str) -> Optional[str]:
    """Read path at ref from a local non-shallow git mirror (NIGHTLY_KNOWN_BAD_GIT_DIRS) before calling gh.

    When NIGHTLY_KNOWN_BAD_GIT_DIRS is unset, default directories are read only when their origin URL
    matches repo, so tests with a synthetic --repo continue exercising the gh fallback.
    """
    explicit = "NIGHTLY_KNOWN_BAD_GIT_DIRS" in os.environ
    for git_dir in _known_bad_git_dirs():
        if not git_dir or not os.path.isdir(git_dir):
            continue
        if not explicit and not _repo_matches(git_dir, repo):
            continue
        try:
            shallow = subprocess.run(["git", "-C", git_dir, "rev-parse", "--is-shallow-repository"],
                                     capture_output=True, text=True, timeout=30, start_new_session=True)
            if shallow.returncode != 0 or shallow.stdout.strip() != "false":
                continue
            for spec in (f"refs/heads/{ref}:{path}", f"refs/remotes/origin/{ref}:{path}", f"{ref}:{path}"):
                shown = subprocess.run(["git", "-C", git_dir, "show", spec],
                                       capture_output=True, text=True, timeout=30, start_new_session=True)
                if shown.returncode == 0:
                    return shown.stdout
        except (subprocess.SubprocessError, OSError):
            continue
    return None


def read_list(repo: str, ref: str, path: str) -> str:
    local = local_list(repo, ref, path)
    if local is not None:
        return local
    out = run_bounded(["gh", "api", "-H", "Accept: application/vnd.github.raw",
                          f"repos/{repo}/contents/{path}?ref={ref}"], capture_output=True, text=True, timeout=60)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip().replace("\n", " ") or f"gh exited {out.returncode}")
    return out.stdout


def build_commit(repo: str, build: str) -> str:
    """A build's commit: the head of its signed release notes, else the head of the nightly-next run that made it
    (build = run id + two-digit attempt), as nightly-next-legacy-requirement.sh resolves it."""
    base = os.environ.get("NOTES_BASE", "")
    if base:
        try:
            _, raw, _ = _HTTP_POOL.request(f"{base}/{build}.json", 30.0, follow_redirects=True, raise_errors=True)
            notes = json.loads(raw)
            if str(notes.get("build")) == build and SHA.match(str(notes.get("head", ""))):
                return notes["head"]
        except Exception:  # noqa: BLE001  (falls back to the run)
            pass
    out = run_bounded(["gh", "api", f"repos/{repo}/actions/runs/{build[:-2]}", "--jq",
                          '"\\(.head_sha) \\(.head_branch) \\(.path)"'], capture_output=True, text=True, timeout=60)
    parts = out.stdout.split() if out.returncode == 0 else []
    if len(parts) == 3 and SHA.match(parts[0]) and parts[1] == "nightly-next" and parts[2] == ".github/workflows/nightly.yml":
        return parts[0]
    raise RuntimeError(f"build {build}'s commit is unreadable")


def _known_bad_git_dirs() -> list[str]:
    default = f"/Users/Shared/cmux-build-fleet/git/cmux.git:{os.environ.get('GITHUB_WORKSPACE', '')}"
    return os.environ.get("NIGHTLY_KNOWN_BAD_GIT_DIRS", default).split(":")


def local_history(commits: list[str]) -> Optional[str]:
    """The first local repository (NIGHTLY_KNOWN_BAD_GIT_DIRS, colon-separated; default the host's mirror, then
    the job's checkout) that is not shallow and holds every commit, else None. A shallow one could call a
    listed commit absent, so it is never used."""
    for path in _known_bad_git_dirs():
        if not path or not os.path.isdir(path):
            continue
        try:
            shallow = run_bounded(["git", "-C", path, "rev-parse", "--is-shallow-repository"],
                                     capture_output=True, text=True, timeout=30)
            if shallow.returncode != 0 or shallow.stdout.strip() != "false":
                continue
            present = run_bounded(["git", "-C", path, "cat-file", "--batch-check"],
                                     input="".join(f"{c}^{{commit}}\n" for c in sorted(set(commits))),
                                     capture_output=True, text=True, timeout=30)
        except (subprocess.SubprocessError, OSError):
            continue
        if present.returncode == 0 and "missing" not in present.stdout:
            return path
    return None


class Ancestry:
    """Whether a commit is in sha's history, from the commit graph alone (a treeless fetch, no API call), else
    GitHub's compare API. None when neither can tell."""

    def __init__(self, repo: str, sha: str, commits: list[str]):
        self.repo, self.sha, self.dir, self.owned = repo, sha, None, False
        # A local full history that already holds every commit answers at once. Run 46228924625's treeless
        # github.com fetch took 151 s on the nightly's critical path; the host's mirror needs no fetch.
        self.dir = local_history([sha, *commits])
        if self.dir:
            return
        url = os.environ.get("NIGHTLY_KNOWN_BAD_GIT_URL", f"https://github.com/{repo}.git")
        if not url:
            return
        holder = tempfile.mkdtemp(prefix="nightly-known-bad-")
        try:
            run_bounded(["git", "init", "-q", "--bare", holder], check=True, capture_output=True, timeout=30)
            run_bounded(["git", "-C", holder, "-c", "protocol.version=2", "fetch", "-q", "--no-tags", "--filter=tree:0",
                            url, sha, *sorted(set(commits))], check=True, capture_output=True, timeout=GIT_SECONDS)
            self.dir, self.owned = holder, True
        except (subprocess.SubprocessError, OSError):
            shutil.rmtree(holder, ignore_errors=True)

    def __call__(self, commit: str) -> Optional[bool]:
        if commit == self.sha:
            return True
        if self.dir:
            rc = run_bounded(["git", "-C", self.dir, "merge-base", "--is-ancestor", commit, self.sha],
                                capture_output=True, timeout=60).returncode
            if rc in (0, 1):
                return rc == 0
        out = run_bounded(["gh", "api", f"repos/{self.repo}/compare/{commit}...{self.sha}", "--jq", ".status"],
                             capture_output=True, text=True, timeout=120)
        status = out.stdout.strip() if out.returncode == 0 else ""
        return {"ahead": True, "identical": True, "behind": False, "diverged": False}.get(status)

    def close(self) -> None:
        if self.dir and self.owned:
            shutil.rmtree(self.dir, ignore_errors=True)


def known_bad(args: argparse.Namespace) -> tuple[bool, str, list[str]]:
    need_build = not SHA.match(args.sha or "")
    sha = args.sha
    build_err: Exception | None = None
    if not args.list_file and need_build:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
            list_fut = pool.submit(read_list, args.repo, args.list_ref, LIST_PATH)
            build_fut = pool.submit(build_commit, args.repo, args.build or "")
            try:
                text = list_fut.result()
                pairs = parse_pairs(text)
            except Exception as error:  # noqa: BLE001
                return False, "the known-bad list is unreadable; published unchecked", [f"known-bad list unreadable: {error}"]
            if not pairs:
                return False, "the known-bad list is empty", []
            try:
                sha = build_fut.result()
            except Exception as error:  # noqa: BLE001
                build_err = error
    else:
        try:
            text = open(args.list_file, encoding="utf-8").read() if args.list_file else read_list(args.repo, args.list_ref, LIST_PATH)
            pairs = parse_pairs(text)
        except Exception as error:  # noqa: BLE001
            return False, "the known-bad list is unreadable; published unchecked", [f"known-bad list unreadable: {error}"]
        if not pairs:
            return False, "the known-bad list is empty", []
        if need_build:
            try:
                sha = build_commit(args.repo, args.build or "")
            except Exception as error:  # noqa: BLE001
                build_err = error
    if build_err is not None:
        return False, "the build's commit is unreadable; published unchecked", [str(build_err)]
    ancestry = Ancestry(args.repo, sha, [c for pair in pairs for c in (pair["bad"], pair["fix"])])
    try:
        return decide(pairs, ancestry, sha)
    finally:
        ancestry.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    web = sub.add_parser("webview-verdict")
    web.add_argument("--source", required=True)
    web.add_argument("--result", default="")
    web.add_argument("--checked-sha", default="")
    web.add_argument("--build-sha", required=True)
    web.add_argument("--run-id", default="")
    web.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    web.add_argument("--wait-seconds", type=int, default=0)
    shelf = sub.add_parser("shelf-verdict")
    shelf.add_argument("--source", required=True)
    shelf.add_argument("--result", default="")
    shelf.add_argument("--checked-sha", default="")
    shelf.add_argument("--build-sha", required=True)
    shelf.add_argument("--run-id", default="")
    shelf.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    shelf.add_argument("--wait-seconds", type=int, default=0)
    bad = sub.add_parser("known-bad")
    bad.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY", ""))
    bad.add_argument("--sha", default="")
    bad.add_argument("--build", default="")
    bad.add_argument("--list-file", default=os.environ.get("NIGHTLY_KNOWN_BAD_LIST_FILE", ""))
    bad.add_argument("--list-ref", default=LIST_REF)
    bad.add_argument("--github-output", default="")
    args = parser.parse_args(argv)

    if args.command == "webview-verdict":
        ok, line = webview_verdict(args.source, args.result, args.checked_sha, args.build_sha,
                                   lambda: run_jobs(args.repo, args.run_id), args.wait_seconds)
        print(line)
        return 0 if ok else 3
    if args.command == "shelf-verdict":
        ok, line = shelf_verdict(args.source, args.result, args.checked_sha, args.build_sha,
                                 lambda: run_jobs(args.repo, args.run_id), args.wait_seconds)
        print(line)
        return 0 if ok else 3

    skip, reason, warnings = known_bad(args)
    for warning in warnings:
        print(f"::warning title=Nightly known-bad check::{warning}")
    print(f"known-bad: {'skip' if skip else 'publish'}: {reason}")
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as out:
            out.write(f"skip={'true' if skip else 'false'}\nreason={reason}\n")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary and (skip or warnings):
        with open(summary, "a", encoding="utf-8") as out:
            out.write(f"- {'held, not published' if skip else 'known-bad check'}: {reason}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
