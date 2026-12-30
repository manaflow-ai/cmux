#!/usr/bin/env python3
"""Replay scripts/ci/affected_tests.py on merged PRs: would it have run every test that failed on them?

    affected_tests_replay.py collect --since 2026-11-04T00:00:00Z --until ... --out failures.json
    affected_tests_replay.py check failures.json --metadata cargo-metadata.json [--json OUT]
    affected_tests_replay.py tap tap-history.json.gz --since 2026-11-04 --out failures.json

tap needs no GitHub quota: it reads base-red-watch's per-commit test outcomes on the base and
keeps each red a merge put there (a pass, then fails at the next two observed commits), one
failure per candidate commit between them, judged against that commit's parent. check counts
such a red caught when the plan of any one candidate runs the test.

collect reads, through `gh api` (glaeda-gh's when it is on PATH), the pull requests merged into
feat-cmux-next in the window, every failed pull_request run of the test workflows on them, the
failed jobs of those runs and each failed job's log, and keeps the tests the log names as red:

  python  a failed step's `python3 tests/test_x.py` (or scripts/**/test_*.py) command
  web     `FAIL test/x.test.ts` (run-webviews-tests.sh's per-file verdict)
  swift   `✘ Test ... at File.swift:N` and `✘ Suite S failed`: the test file, so the target
  rust    nextest's `FAIL [ t] crate::binary test` and `cargo test` panics under `Running ... (crate)`

It needs GitHub quota (one read per failed run and per failed test job), so it is a by-hand
check, not a CI step. check needs only git and python: for each failure it fetches the head the
run tested, plans the PR's change (`git diff merge-base...head`) exactly as `cmux-ci test
--affected` would, and says whether the failing test is in the plan. The cmux-tui crate graph
comes from saved `cargo metadata --no-deps --format-version 1` output (--metadata), so no cargo
runs here; a head whose Cargo.toml files give other members or member edges gets an unknown Rust
verdict instead of one planned on the wrong graph. A failure the plan misses exits 1; each is listed with the PR, head and test, and
whether the same test failed on other PRs in the window too (a base red, which no selection of
the PR's own change can be expected to run).
"""
from __future__ import annotations

import argparse
import collections
from concurrent.futures import ThreadPoolExecutor
import json
import os
import re
import shutil
import subprocess
import sys
import threading
import uuid
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import affected_tests  # noqa: E402
import glaeda_log  # noqa: E402
import cargo_affected  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
REPO = "manaflow-ai/cmux"
BASE_BRANCH = "feat-cmux-next"
# The workflows whose jobs run tests on a pull request.
TEST_WORKFLOWS = ("cmux-next-guards.yml", "cmux-next-fast-gates.yml", "cmux-next.yml", "rust-workspaces.yml",
                  "ci.yml", "cmux-tui-sdks.yml", "cmux-tui.yml", "cmux-tui-spec.yml", "app-platform.yml")
# Failed jobs that only aggregate other jobs or run static checks (no test of their own): their logs
# are not read.
NO_TESTS = ("Web status", "cmux-next checks (god files", "Rust notices", "web lint", "Fail on any red")
STAMP = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
PY_TEST = re.compile(r"((?:[\w.-]+/)*test_[\w-]+\.py)\b")  # an absolute runner path is resolved in check
WEB_FAIL = re.compile(r"^FAIL ((?:test|src)/\S+\.(?:test|spec)\.(?:ts|tsx|js|jsx|mjs))\b")
SWIFT_ISSUE = re.compile(r"^✘ Test .* at ([\w+-]+\.swift):\d+")
SWIFT_SUITE = re.compile(r"^✘ Suite (\w+) failed")
NEXTEST_FAIL = re.compile(r"^\s*(?:FAIL|TIMEOUT|SIGSEGV|SIGABRT) \[[^\]]*\] (?:\(\d+/\d+\) )?([\w-]+)(?:::\S+)? (\S+)")
CARGO_RUNNING = re.compile(r"^\s*Running .*\(target/.*/deps/([\w]+?)-[0-9a-f]{16}\)")
CARGO_FAILED = re.compile(r"^test (\S+) \.\.\. FAILED")


def gh(*args: str) -> str:
    tool = ["glaeda-gh", "gh"] if shutil.which("glaeda-gh") else ["gh"]
    env = {**os.environ, "GLAEDA_GH_SWEEP_OK": "1"}  # a replay reads every failed run's jobs on purpose
    return subprocess.run([*tool, *args], check=True, capture_output=True, text=True, env=env).stdout


def cached_gh(cache: Path, key: str, *args: str) -> str | None:
    """gh api through an on-disk cache, so a collect that stops partway resumes without re-reading.
    None when the read fails (a log GitHub expired, a run deleted, the quota): that run is skipped."""
    path = cache / key
    if path.is_file():
        return path.read_text()
    try:
        text = gh(*args)
    except subprocess.CalledProcessError as error:
        print(f"collect: skipped {key}: {(error.stderr or '').strip()[:160]}", file=sys.stderr)
        return None
    tmp = cache / f".{key}.{threading.get_ident()}.{uuid.uuid4().hex[:8]}.tmp"
    try:
        tmp.write_text(text)
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)
    return text


def clean(line: str) -> str:
    return ANSI.sub("", STAMP.sub("", line.rstrip("\n")))


def steps(log: str) -> list[tuple[str, list[str], bool]]:
    """The log as (group header, lines, failed) per `##[group]` step."""
    out, header, lines = [], "", []
    for raw in log.splitlines():
        line = clean(raw)
        if line.startswith("##[group]"):
            if header or lines:
                out.append((header, lines, any("##[error]" in x for x in lines)))
            header, lines = line[len("##[group]"):], []
        else:
            lines.append(line)
    out.append((header, lines, any("##[error]" in x for x in lines)))
    return out


def failures_in_log(log: str) -> list[dict]:
    found: dict[tuple[str, str], dict] = {}

    def add(kind, test, detail=""):
        found.setdefault((kind, test), {"kind": kind, "test": test, "detail": detail})

    crate = ""
    for header, lines, failed in steps(log):
        for line in lines:
            if line.startswith("failed: workflow-guard"):  # run_ci_guards.py's summary of red guard steps
                for name in line[len("failed: "):].split("; "):
                    add("guard", name.strip())
            m = WEB_FAIL.match(line)
            if m:
                add("web", m.group(1))
            m = SWIFT_ISSUE.match(line)
            if m:
                add("swift-file", m.group(1))
            m = SWIFT_SUITE.match(line)
            if m:
                add("swift-suite", m.group(1))
            m = NEXTEST_FAIL.match(line)
            if m:
                add("rust", m.group(1), m.group(2))
            m = CARGO_RUNNING.match(line)
            if m:
                crate = m.group(1)
            m = CARGO_FAILED.match(line)
            if m and crate:
                add("rust", crate.replace("_", "-"), m.group(1))
        if failed:
            # A red Python test shows as a traceback through its own file (unittest's FAIL and ERROR
            # print one), or as `FAILED (` from a step that runs exactly one test file. Guard output
            # that only names a test path (the registry check) is not a red test.
            framed = {m for line in lines if line.lstrip().startswith('File "') for m in PY_TEST.findall(line)}
            ran = set(PY_TEST.findall(header)) | {m for line in lines[:40] if "python3" in line for m in PY_TEST.findall(line)}
            if not framed and len(ran) == 1 and any(line.startswith(("FAILED (", "FAIL:", "ERROR:")) for line in lines):
                framed = ran
            for name in sorted(framed):
                add("python", name, header[:120])
    return list(found.values())


def created_range(since: str, until: str) -> str:
    """The runs search's `created` qualifier. GitHub answers a range whose end is not a date (the
    open default `9999`) with no runs at all, so an open window is `>=SINCE`."""
    return f"{since}..{until}" if re.fullmatch(r"\d{4}-\d\d-\d\d(T[\d:]+Z)?", until) else f">={since}"


def collect(since: str, until: str, out: Path, max_runs: int, runs_since: str = "") -> int:
    prs = []
    for page in range(1, 6):
        batch = json.loads(gh("api", f"repos/{REPO}/pulls?state=closed&base={BASE_BRANCH}&sort=updated&direction=desc&per_page=100&page={page}"))
        prs += [p for p in batch if p.get("merged_at") and since <= p["merged_at"] <= until]
        if len(batch) < 100 or (batch and batch[-1]["updated_at"] < since):
            break
    by_branch = {p["head"]["ref"]: p["number"] for p in prs}
    numbers = set(by_branch.values())
    print(f"collect: {len(prs)} PRs merged {since}..{until}", file=sys.stderr)
    cache = out.parent / (out.stem + ".cache")
    cache.mkdir(parents=True, exist_ok=True)
    failures, runs_read = [], 0
    for workflow in TEST_WORKFLOWS:
        runs_in_workflow = 0
        for page in range(1, 11):
            data = json.loads(gh("api", f"repos/{REPO}/actions/workflows/{workflow}/runs?status=failure&event=pull_request"
                                        f"&created={created_range(runs_since or since, until)}&per_page=100&page={page}"))
            eligible_runs: list[tuple[dict, int]] = []
            for run in data.get("workflow_runs", []):
                pr = by_branch.get(run["head_branch"]) or next(iter({p["number"] for p in run.get("pull_requests") or []} & numbers), None)
                if not pr or runs_in_workflow >= max_runs:
                    continue
                runs_read += 1
                runs_in_workflow += 1
                eligible_runs.append((run, pr))

            def _read_run_jobs(item: tuple[dict, int]) -> list[dict]:
                run, _ = item
                text = cached_gh(cache, f"jobs-{run['id']}.json", "api", f"repos/{REPO}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100")
                return json.loads(text)["jobs"] if text else []

            if len(eligible_runs) > 1:
                with ThreadPoolExecutor(max_workers=min(6, len(eligible_runs))) as pool:
                    run_jobs_list = list(pool.map(_read_run_jobs, eligible_runs))
            else:
                run_jobs_list = [_read_run_jobs(item) for item in eligible_runs]

            failed_job_items: list[tuple[dict, int, dict]] = []
            for (run, pr), jobs in zip(eligible_runs, run_jobs_list):
                for job in jobs:
                    if job["conclusion"] != "failure" or any(x in job["name"] for x in NO_TESTS):
                        continue
                    failed_job_items.append((run, pr, job))

            def _read_job_log(item: tuple[dict, int, dict]) -> str | None:
                _, _, job = item
                # this host's glaeda-gh keeps failed jobs' logs: no API read for one its daemon saw
                log = glaeda_log.cached_job_log(REPO, job["id"])
                if log is None:
                    log = cached_gh(cache, f"log-{job['id']}.txt", "api", "--allow-escape-sequences",
                                    f"repos/{REPO}/actions/jobs/{job['id']}/logs")
                return log

            if len(failed_job_items) > 1:
                with ThreadPoolExecutor(max_workers=min(6, len(failed_job_items))) as pool:
                    logs = list(pool.map(_read_job_log, failed_job_items))
            else:
                logs = [_read_job_log(item) for item in failed_job_items]

            for (run, pr, job), log in zip(failed_job_items, logs):
                if log is None:
                    continue
                for f in failures_in_log(log):
                    failures.append({**f, "pr": pr, "head": run["head_sha"], "workflow": workflow,
                                     "job": job["name"], "job_id": job["id"], "run_id": run["id"]})
            if len(data.get("workflow_runs", [])) < 100:
                break
    out.write_text(json.dumps({"since": since, "until": until, "prs": sorted(numbers), "failures": failures}, indent=1))
    print(f"collect: {len(failures)} failed tests from {runs_read} failed runs -> {out}", file=sys.stderr)
    return 0


TAP_UNITTEST = re.compile(r"^(test\w+) \(")  # unittest's "test_x (__main__.Class.test_x)"
TAP_PR = re.compile(r"\(#(\d+)\)\s*$")


def tap_regressions(rows: list[dict], order: list[str]) -> list[dict]:
    """Reds a merge put on the base, from per-commit test outcomes (base-red-watch's tap history:
    [{"workflow", "job", "test", "events": {sha: {"outcome": "pass"|"fail"}}}]) and the base's
    first-parent commits, oldest first. A regression is a pass at one observed commit followed by
    fails at the next two observed commits: one red between greens is a flake, not a change's red.
    Its candidates are the commits after the pass up to the first fail; one of them made the red."""
    index = {sha: i for i, sha in enumerate(order)}
    found = []
    for row in rows:
        seen = sorted((index[sha], e["outcome"]) for sha, e in row.get("events", {}).items()
                      if sha in index and e.get("outcome") in ("pass", "fail"))
        for (i, a), (j, b), (_, c) in zip(seen, seen[1:], seen[2:]):
            if a == "pass" and b == "fail" and c == "fail":
                found.append({"workflow": row["workflow"], "job": row["job"], "test": row["test"],
                              "pass": order[i], "fail": order[j], "candidates": order[i + 1:j + 1]})
    return found


def tap_kind(workflow: str, job: str, test: str) -> tuple[str, str]:
    """The replay kind and test name of a tap row. cmux-next web's react-apps-check runs webviews/
    test files and its Web tests job runs web/'s; rust workspaces' jobs are named by the workspace."""
    name = test.split(" > ", 1)[0]
    if workflow == "rust workspaces":
        return "rust", test
    if job == "react-apps-check":
        return "web", name
    if job == "Web tests":
        return "web-app", "web/" + name
    if m := TAP_UNITTEST.match(test):
        return "python-name", m.group(1)
    return "unknown", test


def _batch_subjects(shas: list[str]) -> dict[str, str]:
    unique = list(dict.fromkeys(shas))
    if not unique:
        return {}
    if git is _DEFAULT_GIT and len(unique) > 1:
        proc = subprocess.run(
            ["git", "-C", str(ROOT), "log", "--no-walk", "--format=%H%x09%s", *unique],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            found: dict[str, str] = {}
            for line in proc.stdout.splitlines():
                h, sep, subj = line.partition("\t")
                if sep:
                    found[h] = subj.strip()
            if len(found) == len(unique):
                return found
    return {sha: git("log", "-1", "--format=%s", sha).stdout.strip() for sha in unique}


def tap_failures(history: dict, order: list[str]) -> dict:
    """check's input from tap regressions: one failure per candidate commit, judged against its parent."""
    regs = tap_regressions(list(history["tests"].values()), order)
    parsed_regs = [(group, reg, *tap_kind(reg["workflow"], reg["job"], reg["test"])) for group, reg in enumerate(regs)]
    all_shas = [sha for _, reg, _, _ in parsed_regs for sha in reg["candidates"]]
    grep_queries = list(dict.fromkeys(
        (test, sha)
        for _, reg, kind, test in parsed_regs
        if kind == "python-name"
        for sha in reg["candidates"]
    ))

    def _grep_one(item: tuple[str, str]) -> tuple[tuple[str, str], str]:
        test_name, sha = item
        hits = git("grep", "-l", "-E", rf"def {test_name}\(", sha, "--", "tests", "scripts", check=False).stdout.split()
        return item, (hits[0].split(":", 1)[1] if hits else test_name)

    subjects = _batch_subjects(all_shas)
    if len(grep_queries) > 1:
        with ThreadPoolExecutor(max_workers=min(8, len(grep_queries))) as pool:
            grep_map = dict(pool.map(_grep_one, grep_queries))
    else:
        grep_map = dict(_grep_one(q) for q in grep_queries)

    failures = []
    for group, reg, kind, test in parsed_regs:
        for sha in reg["candidates"]:
            subject = subjects[sha]
            pr = int(m.group(1)) if (m := TAP_PR.search(subject)) else 0
            name = grep_map[(test, sha)] if kind == "python-name" else test
            failures.append({"kind": "python" if kind == "python-name" else kind, "test": name, "pr": pr,
                             "head": sha, "base": f"{sha}^1", "group": group, "candidates": len(reg["candidates"]),
                             "workflow": "rust-workspaces.yml" if reg["workflow"] == "rust workspaces" else reg["workflow"],
                             "job": reg["job"], "tap_test": reg["test"]})
    return {"prs": sorted({f["pr"] for f in failures}), "failures": failures}


def tap(history_path: Path, since: str, out: Path) -> int:
    import gzip
    with (gzip.open if history_path.suffix == ".gz" else open)(history_path, "rt") as f:
        history = json.load(f)
    affected_tests.refresh_base(ROOT, f"origin/{BASE_BRANCH}")
    order = git("rev-list", "--first-parent", "--reverse", f"--since={since}", f"origin/{BASE_BRANCH}").stdout.split()
    data = tap_failures(history, order)
    groups = {f["group"] for f in data["failures"]}
    out.write_text(json.dumps(data, indent=1))
    print(f"tap: {len(groups)} regressions, {len(data['failures'])} candidate commits -> {out}", file=sys.stderr)
    return 0


def git(*args: str, check=True) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True, check=check)


def ensure_commit(sha: str, pr: int) -> bool:
    if git("cat-file", "-e", f"{sha}^{{commit}}", check=False).returncode == 0:
        return True
    git("fetch", "--quiet", "--no-tags", "origin", sha, check=False)
    if git("cat-file", "-e", f"{sha}^{{commit}}", check=False).returncode == 0:
        return True
    # pr-head-ref: after its fetch of the head by id; a miss is tolerated
    git("fetch", "--quiet", "--no-tags", "origin", f"refs/pull/{pr}/head", check=False)
    return git("cat-file", "-e", f"{sha}^{{commit}}", check=False).returncode == 0


def tree_files(head: str) -> list[str]:
    return git("ls-tree", "-r", "--name-only", head).stdout.splitlines()


def swift_target_of(files: list[str], name: str, kind: str) -> set[tuple[str, str]]:
    """(package, test target) for a test file name, or for a suite declared in a test file of that name."""
    out = set()
    for path in files:
        parts = path.split("/")
        if "Tests" not in parts or not path.endswith(".swift"):
            continue
        i = parts.index("Tests")
        if i + 1 >= len(parts):
            continue
        hit = parts[-1] == name if kind == "swift-file" else parts[-1].startswith(name.removesuffix("Tests"))
        if hit:
            out.add(("/".join(parts[:i]), parts[i + 1]))
    return out


DEP_TABLES = ("dependencies", "dev-dependencies", "build-dependencies")


def meta_graph(meta: dict) -> dict[str, set[str]]:
    """Workspace member -> the members it depends on, from saved cargo metadata."""
    ids = set(meta["workspace_members"])
    members = {pkg["name"]: pkg for pkg in meta["packages"] if pkg["id"] in ids}
    return {name: {d["name"] for d in pkg["dependencies"] if d["name"] in members} for name, pkg in members.items()}


def _git_show_many(specs: list[str]) -> dict[str, str | None] | None:
    """Read many `<ref>:<path>` blobs in one `git cat-file --batch` call."""
    unique = list(dict.fromkeys(specs))
    if not unique:
        return {}
    if any("\n" in s or "\r" in s for s in unique):
        return None
    payload = "".join(f"{s}\n" for s in unique).encode("utf-8")
    proc = subprocess.run(["git", "-C", str(ROOT), "cat-file", "--batch"], input=payload, capture_output=True)
    if proc.returncode != 0:
        return None
    stdout = proc.stdout
    pos = 0
    n = len(stdout)
    obj_types = (b"blob", b"tree", b"commit", b"tag")
    out: dict[str, str | None] = {}
    for spec in unique:
        if pos >= n:
            out[spec] = None
            continue
        nl = stdout.find(b"\n", pos)
        if nl < 0:
            out[spec] = None
            pos = n
            continue
        header = stdout[pos:nl]
        pos = nl + 1
        parts = header.split(b" ")
        if len(parts) == 3 and parts[1] in obj_types and parts[2].isdigit():
            size = int(parts[2])
            body = stdout[pos:pos + size]
            pos += size + 1
            out[spec] = body.decode("utf-8", errors="replace") if parts[1] == b"blob" else None
        else:
            out[spec] = None
    return out


_DEFAULT_GIT = git


def head_graph(head: str, ws: str = cargo_affected.WORKSPACE) -> dict[str, set[str]] | None:
    """The same graph read from the head's own Cargo.toml files (no cargo), or None when they do not parse."""
    def toml_at(path: str) -> dict | None:
        out = git("show", f"{head}:{path}", check=False)
        try:
            return tomllib.loads(out.stdout) if out.returncode == 0 else None
        except tomllib.TOMLDecodeError:
            return None

    root = toml_at(f"{ws}/Cargo.toml")
    if root is None:
        return None
    workspace = root.get("workspace", {})
    shared = workspace.get("dependencies", {})
    manifests = {".": root} if "package" in root else {}
    members = list(workspace.get("members", []))
    batched = (
        _git_show_many([f"{head}:{ws}/{member}/Cargo.toml" for member in members])
        if git is _DEFAULT_GIT and len(members) > 1
        else None
    )
    for member in members:
        if batched is not None:
            text = batched.get(f"{head}:{ws}/{member}/Cargo.toml")
            try:
                manifests[member] = tomllib.loads(text) if text is not None else None
            except tomllib.TOMLDecodeError:
                manifests[member] = None
        else:
            manifests[member] = toml_at(f"{ws}/{member}/Cargo.toml")
    if any(m is None or "package" not in m for m in manifests.values()):
        return None

    def deps(manifest: dict) -> set[str]:
        tables = [manifest] + list(manifest.get("target", {}).values())
        names = set()
        for table in tables:
            for kind in DEP_TABLES:
                for key, spec in table.get(kind, {}).items():
                    spec = spec if isinstance(spec, dict) else {}
                    if spec.get("workspace"):
                        base = shared.get(key, {})
                        spec = base if isinstance(base, dict) else {}
                    names.add(spec.get("package", key))
        return names

    names = {m["package"]["name"] for m in manifests.values()}
    return {m["package"]["name"]: deps(m) & names for m in manifests.values()}


def replay_worktree() -> Path:
    """One detached worktree under .build, moved from head to head (its own, never the caller's checkout)."""
    wt = ROOT / ".build" / "affected-replay"
    if not (wt / ".git").exists():
        git("worktree", "add", "--detach", "--quiet", str(wt), "HEAD")
    return wt


def selected(plan: dict) -> dict:
    sel = {"all": plan["all"], "python": set(), "web": set(), "swift": set(), "rust": False, "guards": False, "native": set(), "rust_all": False, "web_app": False}
    for unit in plan["units"]:
        argv = unit["argv"]
        if unit["kind"] == "guards":
            sel["guards"] = True
        elif unit["kind"] == "python" and "affected" in argv:  # python-extra: bash -c SCRIPT affected FILE...
            sel["python"] |= set(argv[argv.index("affected") + 1:])
        elif unit["kind"] == "python":
            sel["python"] |= {argv[i + 1] for i, a in enumerate(argv) if a == "--path"}
            if "--path" not in argv:
                sel["python"].add("*")
        elif unit["kind"] == "web":
            listed = [a for a in argv if a.startswith("CMUX_WEB_TEST_FILES=")]
            for a in listed:
                sel["web"] |= set(a.split("=", 1)[1].splitlines())
            if not listed:
                sel["web"].add("*")  # the whole-lane step
        elif unit["kind"] == "swift":
            args = [a.removeprefix("--arg=") for a in argv if a.startswith("--arg=")]
            sel["swift"] |= {(args[1], t) for t in args[2].split(",")}
        elif unit["kind"] == "rust":
            sel["rust"] = True
        elif unit["kind"] == "native":
            sel["native"].add(unit["why"])
        elif unit["kind"] == "web-app":
            sel["web_app"] = True
    return sel


RUST_WORKSPACE_AGGREGATES = ("plan (changed Cargo workspaces)", "rust workspaces")


def rust_workspace_job(failure: dict) -> str:
    """The workspace root a rust-workspaces.yml matrix job tested (its job name), or ""."""
    job = failure.get("job", "").strip()
    if failure.get("workflow") != "rust-workspaces.yml" or not job or job in RUST_WORKSPACE_AGGREGATES:
        return ""
    return job.split()[0].rstrip("/")


RUNNER_CHECKOUT = re.compile(r"^(?:.*/)?_work/[^/]+/[^/]+/")  # home/runner/_work/cmux/cmux/tests/x.py


def head_metadata(wt: Path) -> dict | None:
    """The worktree's own cmux-tui crate graph, or None when cargo is absent or refuses the manifests."""
    if not shutil.which("cargo"):
        return None
    try:
        return cargo_affected.cargo_metadata(wt, cargo_affected.WORKSPACE)
    except (subprocess.CalledProcessError, json.JSONDecodeError):
        return None


def check(path: Path, metadata: Path, out: Path | None, per_head_metadata: bool = False) -> int:
    data = json.loads(path.read_text())
    for f in data["failures"]:
        if f["kind"] == "python":
            f["test"] = RUNNER_CHECKOUT.sub("", f["test"])
    meta = json.loads(metadata.read_text())
    lanes = affected_tests.python_lane_tests(ROOT)
    # A head that merged a base newer than this clone's copy would plan that base's files as the PR's own.
    affected_tests.refresh_base(ROOT, f"origin/{BASE_BRANCH}")
    plans: dict[str, dict] = {}
    seen_on = collections.defaultdict(set)
    for f in data["failures"]:
        seen_on[(f["kind"], f["test"])].add(f["pr"])
    rows = []
    for f in data["failures"]:
        head, pr = f["head"], f["pr"]
        row = {**f, "verdict": "", "why": ""}
        rows.append(row)
        if not ensure_commit(head, pr):
            row.update(verdict="unknown", why="head not fetchable")
            continue
        key = (f.get("base", ""), head)
        if key not in plans:
            # A failure on a base commit (tap) names its parent; a PR head plans from where it meets the base.
            base = f.get("base") or git("merge-base", head, f"origin/{BASE_BRANCH}", check=False).stdout.strip()
            files = sorted({x for x in git("diff", "--name-only", "--no-renames", f"{base}...{head}").stdout.splitlines() if x})
            # The plan reads the tree's maps (tests, imports, registries) at the head: from a worktree of it.
            # head_graph(head) reads git objects directly and can overlap with checkout + affected_tests.plan().
            wt = replay_worktree()
            with ThreadPoolExecutor(max_workers=2) as pool:
                f_graph = pool.submit(head_graph, head)
                subprocess.run(["git", "-C", str(wt), "checkout", "--quiet", "--force", "--detach", head], check=True)
                plan = affected_tests.plan(wt, base, head, files, 4, False)
                computed_graph = f_graph.result()
            # The saved metadata is one commit's crate graph: a head with other members or edges would
            # be planned against the wrong graph, so its Rust verdicts are unknown, unless
            # --metadata-per-head reads the head's own (`cargo metadata --no-deps` compiles nothing).
            head_meta = meta
            same_graph = computed_graph == meta_graph(meta)
            if not same_graph and per_head_metadata:
                head_meta = head_metadata(wt)
                same_graph = head_meta is not None
            crates = cargo_affected.plan(wt, head_meta or meta, files)
            plans[key] = {"plan": plan, "sel": selected(plan), "crates": crates, "files": files,
                           "tree": None, "same_graph": same_graph}
        p = plans[key]
        sel, plan = p["sel"], p["plan"]
        kind, test = f["kind"], f["test"]
        workspace = rust_workspace_job(f)
        if workspace:
            # A Cargo workspace beside cmux-tui (rust-workspaces.yml's matrix job is named by its root): only a
            # native unit for it runs it, an every-suite plan included (that plan once listed no such unit).
            manifest = workspace + "/Cargo.toml"
            hit, why = manifest in sel["native"], f"workspace {manifest}"
        elif kind == "web-app":
            hit, why = sel["web_app"], "web/'s suite"
        elif sel["all"]:
            hit, why = True, "every suite (" + "; ".join(plan["reasons"][:2]) + ")"
        elif kind == "python":
            if p["tree"] is None:
                p["tree"] = tree_files(head)
            # A traceback names the runner's absolute path: take the tracked file it ends with.
            test = max((t for t in p["tree"] if test == t or test.endswith("/" + t)), key=len, default=test)
            row["test"] = test
            lane = lanes.get(test, "")
            if "guard_tests" not in p:
                p["guard_tests"] = affected_tests.guard_tests(replay_worktree())
            hit = test in sel["python"] or "*" in sel["python"] or (sel["guards"] and test in p["guard_tests"])
            why = f"lane {lane or 'unregistered'}" + (" (listed as not run)" if any(n["what"] == test for n in plan["not_run"]) else "")
        elif kind == "guard":
            hit, why = sel["guards"], "the ci-guards.yml guards"
        elif kind == "web":
            hit, why = test in sel["web"] or "*" in sel["web"], f"{len(sel['web'])} web files selected"
        elif kind in ("swift-file", "swift-suite"):
            if p["tree"] is None:
                p["tree"] = tree_files(head)
            targets = swift_target_of(p["tree"], test, kind)
            hit = bool(targets) and bool(targets & sel["swift"])
            why = f"targets {sorted(t for _, t in targets)[:3]} vs {len(sel['swift'])} selected"
        elif kind == "rust" and not p["same_graph"]:
            row.update(verdict="unknown", why="the head's crate graph differs from --metadata's")
            continue
        elif kind == "rust":
            c = p["crates"]
            hit = sel["rust"] and (c.workspace or test in c.crates)
            why = "workspace" if c.workspace else f"{len(c.crates)} crates selected"
        else:
            hit, why = False, "unknown kind"
        row.update(verdict="selected" if hit else "MISSED", why=why, also_failed_on=len(seen_on[(kind, test)]))
    missed = [r for r in rows if r["verdict"] == "MISSED"]
    groups = collections.defaultdict(list)
    for r in rows:
        if "group" in r:
            groups[r["group"]].append(r)
    if groups:
        # A tap regression's red came from one of its candidate commits: it is caught when the plan of
        # any one of them runs the test (exact when it has one candidate); the innocent ones' misses are no miss.
        missed = [g[0] for g in groups.values() if not any(r["verdict"] in ("selected", "unknown") for r in g)]
        exact = [g for g in groups.values() if g[0]["candidates"] == 1]
        print(f"replay: {len(groups)} base regressions ({len(exact)} with one candidate commit), "
              f"{len(groups) - len(missed)} caught by a candidate's plan, {len(missed)} missed")
    own = [r for r in missed if r["also_failed_on"] <= 1]
    heads = len(plans)
    full = sum(1 for p in plans.values() if p["plan"]["all"])
    print(f"replay: {len(data['prs'])} merged PRs, {len(rows)} failed tests on {heads} heads; "
          f"{len(rows) - len(missed) - sum(r['verdict'] == 'unknown' for r in rows)} selected, {len(missed)} missed "
          f"({len(own)} seen on this PR only); {full} of {heads} heads planned every suite")
    for r in missed:
        print(f"  MISSED #{r['pr']} {r['head'][:12]} {r['kind']} {r['test']} ({r['why']}; failed on {r['also_failed_on']} PRs) "
              f"job {r['job']}")
    if out:
        summary = {"prs": len(data["prs"]), "failures": len(rows), "missed": len(missed), "missed_own": len(own),
                   "heads": heads, "heads_all": full,
                   "units_per_head": {f"{b}...{h}" if b else h: len(p["plan"]["units"]) for (b, h), p in plans.items()}, "rows": rows}
        out.write_text(json.dumps(summary, indent=1, default=str))
    return 1 if missed else 0


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0], epilog=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("collect")
    c.add_argument("--since", required=True)
    c.add_argument("--until", default="9999")
    c.add_argument("--out", type=Path, required=True)
    c.add_argument("--max-runs", type=int, default=400, help="failed runs read per workflow")
    c.add_argument("--runs-since", default="", help="read runs created from here (a PR fails before it merges); default --since")
    k = sub.add_parser("check")
    k.add_argument("failures", type=Path)
    k.add_argument("--metadata", type=Path, required=True)
    k.add_argument("--json", type=Path)
    k.add_argument("--metadata-per-head", action="store_true",
                   help="a head whose crate graph differs from --metadata's: read its own with `cargo metadata --no-deps`")
    t = sub.add_parser("tap", help="check's input from base-red-watch's per-commit test outcomes (no GitHub reads)")
    t.add_argument("history", type=Path, help="tap-history.json(.gz)")
    t.add_argument("--since", required=True, help="first-parent commits of the base from here")
    t.add_argument("--out", type=Path, required=True)
    args = parser.parse_args(argv)
    if args.cmd == "collect":
        return collect(args.since, args.until, args.out, args.max_runs, args.runs_since)
    if args.cmd == "tap":
        return tap(args.history, args.since, args.out)
    return check(args.failures, args.metadata, args.json, args.metadata_per_head)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
