#!/usr/bin/env python3
"""Reuse an earlier nightly's Ghostty CLI helper when its inputs are unchanged.

The helper needs an SDK 15 Xcode (Zig 0.15.2 cannot link it on macOS 26), and
Zig cannot link it on Linux without a macOS SDK. Its bytes depend only on the
Ghostty gitlink (which also pins the Zig version through build.zig.zon), the
build script and the Zig version script. So a nightly whose build commit has
the same inputs as an earlier nightly's build commit takes that nightly's
helper artifact instead of waiting for a Mac.

A source is an unexpired `cmux-nightly-ghostty-cli-helper` artifact from a
nightly.yml run of this repository on main or nightly-next. Its build commit
comes from the log of the job that uploaded it, inside that job's time window.
Only a stripped helper counts: a build job whose strip step succeeded (its
`ghostty-cli-helper-build=<sha>` line, or its `git checkout --force <sha>`),
or a resolver's `ghostty-cli-helper-stripped-build=<sha>` line.
The artifact is downloaded by ID, checked against GitHub's SHA256 digest,
unpacked safely and must be a Mach-O with exactly the architectures this run
ships.

The input key reads the gitlink and blob ids from the checkout's own git when it
holds the commit, and asks the contents API only for one it lacks.

Writes hit, key, source_run and source_build_sha to GITHUB_OUTPUT. A miss is
not an error: the workflow builds the helper on a Mac. Any failure to ask GitHub
(a 403, a timeout, an unexpected answer) is a miss, with exit 0.

Tokens: GH_TOKEN, then each of GH_TOKEN_SPARES (space-separated) in order. The nightly gives it its own goblin
App token first (secrets.NIGHTLY_HELPER_LOOKUP_TOKEN, leo-workspace machines/gh-app-roles.json
push.actions_secrets), then github.token, so the lookup does not spend the repository hour every other nightly job
spends. A refused call (403, 429) waits until the limit's reset (Retry-After or X-RateLimit-Reset,
download-run-artifact.py retry_wait), bounded by CMUX_ARTIFACT_RETRY_BUDGET_SECONDS (the workflow sets it); a lookup
still refused at that bound moves to the next token, and after the last it is a miss.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import importlib.util
import math
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402
import deadline_http  # noqa: E402
import resident_release_helpers as resident  # noqa: E402

_LOG_POOL = deadline_http.ConnectionPool(max_per_host=4)

spec = importlib.util.spec_from_file_location("artifact_download", Path(__file__).with_name("download-run-artifact.py"))
download = importlib.util.module_from_spec(spec)
spec.loader.exec_module(download)
spec = importlib.util.spec_from_file_location("unsigned_resume", Path(__file__).with_name("resume-unsigned-nightly.py"))
resume = importlib.util.module_from_spec(spec)
spec.loader.exec_module(resume)

ARTIFACT = "cmux-nightly-ghostty-cli-helper"
SCHEMA = "ghostty-cli-helper-reuse-v1"
INPUT_FILES = ("scripts/build-ghostty-cli-helper.sh", "scripts/ghostty-zig-version.sh")
TRUSTED_BRANCHES = {"main", "nightly-next"}
TRUSTED_EVENTS = {"push", "workflow_dispatch", "schedule"}
TRUSTED_WORKFLOW_PATH = ".github/workflows/nightly.yml"
MAX_CANDIDATES = 15
FIND_BATCH_SIZE = 4
SHA = re.compile(r"[0-9a-f]{40}")
CPU = {0x0100000C: "arm64", 0x01000007: "x86_64"}


def git_tree_ids(sha: str, *, allow_fetch: bool = True) -> dict[str, tuple[str, str]] | None:
    """{path: (type, object id)} of the helper's inputs at sha from the local clone, or None.

    The object ids are the ones the contents API returns (a gitlink's commit,
    a file's blob), so the key is the same either way; this read costs no REST
    core budget, which 15 candidates x 3 contents reads used to spend down to
    a 403 (nightly run 45776501690). A commit the shallow, sparse checkout
    lacks is fetched without blobs first; None leaves the key to the API.
    """
    paths = ("ghostty", *INPUT_FILES)

    def ls_tree() -> subprocess.CompletedProcess:
        return subprocess.run(["git", "ls-tree", "-z", sha, "--", *paths], capture_output=True, text=True)

    try:
        listed = ls_tree()
        if listed.returncode != 0 and allow_fetch:
            # --depth=1 only in a checkout that is already shallow (tests/test_ci_no_shallow_dev_fetch.py).
            shallow = run_bounded(["git", "rev-parse", "--is-shallow-repository"],
                                     capture_output=True, text=True, timeout=30).stdout.strip() == "true"
            run_bounded(["git", "fetch", "--quiet", "--no-tags", *(["--depth=1"] if shallow else []),
                            "--filter=blob:none", "origin", sha],
                           capture_output=True, text=True, timeout=120)
            listed = ls_tree()
    except (OSError, subprocess.SubprocessError):
        return None
    if listed.returncode != 0:
        return None
    ids = {}
    for entry in listed.stdout.split("\0"):
        if not entry:
            continue
        meta, _, path = entry.partition("\t")
        _mode, kind, oid = meta.split(" ")
        ids[path] = (kind, oid)
    return ids


def local_input_key(sha: str, *, allow_fetch: bool = True) -> str | None:
    """Compute the ghostty-cli-helper-reuse-v1 input digest from local git only, or None."""
    ids = git_tree_ids(sha, allow_fetch=allow_fetch)
    if ids is None:
        return None
    ghostty = ids.get("ghostty")
    if not ghostty or ghostty[0] != "commit" or not SHA.fullmatch(ghostty[1]):
        raise SystemExit(f"ghostty is not a submodule at {sha}")
    lines = [SCHEMA, f"ghostty={ghostty[1]}"]
    for path in INPUT_FILES:
        blob = ids.get(path)
        if not blob or blob[0] != "blob" or not SHA.fullmatch(blob[1]):
            raise SystemExit(f"{path} is missing at {sha}")
        lines.append(f"{path}={blob[1]}")
    return hashlib.sha256("\n".join(lines).encode()).hexdigest()


def resolve_resident(
    build_sha: str,
    out: Path,
    archs: set[str],
    *,
    env: dict[str, str] | None = None,
    roots: list[Path] | None = None,
    required_format: str | None = "unstripped",
) -> tuple[str, resident.ResolveResult]:
    """Check the local toolchain-baked resident slot before touching GitHub."""
    search_roots = resident.resident_roots(env=env) if roots is None else [Path(r) for r in roots]
    if not any((r / resident.GHOSTTY_SCHEMA).is_dir() for r in search_roots):
        return "", resident.ResolveResult(hit=False, reason="absent")
    try:
        key = local_input_key(build_sha, allow_fetch=False)
    except SystemExit:
        return "", resident.ResolveResult(hit=False, reason="no_local_git")
    if not key:
        return "", resident.ResolveResult(hit=False, reason="no_local_git")
    res = resident.resolve_ghostty_helper(
        key,
        out / "ghostty",
        expected_archs=archs,
        roots=roots,
        required_format=required_format,
        env=env,
    )
    return key, res


def input_key(repo: str, sha: str, token: str) -> str:
    """Hash of everything the helper's bytes depend on at commit sha."""
    local_key = local_input_key(sha)
    if local_key is not None:
        return local_key
    quote = urllib.parse.quote
    with concurrent.futures.ThreadPoolExecutor(max_workers=1 + len(INPUT_FILES)) as pool:
        ghostty_fut = pool.submit(download.api_json, f"/repos/{repo}/contents/ghostty?ref={sha}", token)
        blob_futs = [
            (path, pool.submit(download.api_json, f"/repos/{repo}/contents/{quote(path)}?ref={sha}", token))
            for path in INPUT_FILES
        ]
        ghostty = ghostty_fut.result()
        blobs = [(path, fut.result()) for path, fut in blob_futs]
    if ghostty.get("type") != "submodule" or not SHA.fullmatch(ghostty.get("sha", "")):
        raise SystemExit(f"ghostty is not a submodule at {sha}")
    lines = [SCHEMA, f"ghostty={ghostty['sha']}"]
    for path, blob in blobs:
        if blob.get("type") != "file" or not SHA.fullmatch(blob.get("sha", "")):
            raise SystemExit(f"{path} is missing at {sha}")
        lines.append(f"{path}={blob['sha']}")
    return hashlib.sha256("\n".join(lines).encode()).hexdigest()


def macho_archs(path: Path) -> set[str]:
    # Fat header needs at most 8 + 20 * 4 = 88 bytes; thin Mach-O header needs 8 bytes.
    with path.open("rb") as fh:
        data = fh.read(4096)
    if len(data) < 8:
        return set()
    if data[:4] == b"\xca\xfe\xba\xbe":
        count = struct.unpack(">I", data[4:8])[0]
        if count > 4 or len(data) < 8 + 20 * count:
            return set()
        types = [struct.unpack(">I", data[8 + 20 * i:12 + 20 * i])[0] for i in range(count)]
    elif data[:4] == b"\xcf\xfa\xed\xfe":
        types = [struct.unpack("<I", data[4:8])[0]]
    else:
        return set()
    if any(cpu not in CPU for cpu in types) or len(set(types)) != len(types):
        return set()
    return {CPU[cpu] for cpu in types}


PRODUCERS = ("build-nightly-ghostty-cli-helper", "resolve-nightly-ghostty-cli-helper")
MARKER = re.compile(r"ghostty-cli-helper-build=([0-9a-f]{40})\b")
# The shipped helper is stripped in the build job (#25885), so only a stripped
# helper may be reused: a build job whose strip step succeeded, or a resolver
# that reused one and says so with this marker.
STRIP_STEP = "Strip the Ghostty CLI helper"
STRIPPED_MARKER = re.compile(r"ghostty-cli-helper-stripped-build=([0-9a-f]{40})\b")
CHECKOUT = re.compile(r"git checkout --progress --force ([0-9a-f]{40})\b")


def job_log(repo: str, job_id: int, token: str) -> str:
    def call() -> str:
        opener = urllib.request.build_opener(download.NoRedirect)
        req = urllib.request.Request(f"{download.API}/repos/{repo}/actions/jobs/{job_id}/logs",
                                     headers={"Authorization": f"Bearer {token}"})
        try:
            opener.open(req, timeout=60)
        except urllib.error.HTTPError as error:
            if error.code in (301, 302, 303, 307, 308) and error.headers.get("Location"):
                try:
                    _, raw, _ = _LOG_POOL.request(error.headers["Location"], 60, follow_redirects=True, raise_errors=True)
                    return raw.decode("utf-8", "replace")
                except urllib.error.HTTPError as missing:
                    if missing.code == 404:  # a live job's log is not a blob yet
                        return ""
                    raise
            if error.code == 404:
                return ""
            raise
        raise SystemExit("job log did not redirect to blob storage")

    return download.with_retries(call, f"job {job_id} log")


def trusted_run(run: dict, repo: str) -> bool:
    return (run.get("path") == TRUSTED_WORKFLOW_PATH and run.get("event") in TRUSTED_EVENTS and
            run.get("head_branch") in TRUSTED_BRANCHES and
            run.get("repository", {}).get("full_name") == repo and
            run.get("head_repository", {}).get("full_name") == repo)


def producer_build_sha(artifact: dict, jobs: list[dict], read_log) -> str | None:
    """The build commit of the job that uploaded artifact, or None."""
    created = artifact.get("created_at", "")
    for job in jobs:
        if (job.get("name") not in PRODUCERS or not job.get("started_at") or
                not job["started_at"] <= created <= (job.get("completed_at") or "9999")):
            continue
        if job["name"] == PRODUCERS[0]:
            if not any(step.get("name") == STRIP_STEP and step.get("conclusion") == "success"
                       for step in job.get("steps", [])):
                return None
            log = read_log(job["id"])
            shas = set(MARKER.findall(log)) or set(CHECKOUT.findall(log))
        else:
            shas = set(STRIPPED_MARKER.findall(read_log(job["id"])))
        return shas.pop() if len(shas) == 1 else None
    return None


def _candidate_branch_allowed(artifact: dict) -> bool:
    workflow_run = artifact.get("workflow_run")
    if workflow_run is None:
        return True
    if not isinstance(workflow_run, dict):
        return False
    branch = workflow_run.get("head_branch")
    if branch is None or branch == "":
        return True
    return isinstance(branch, str) and branch in TRUSTED_BRANCHES


def candidates(repo: str, token: str) -> list[dict]:
    listed = download.api_json(f"/repos/{repo}/actions/artifacts?name={ARTIFACT}&per_page=50", token)
    usable = [a for a in listed.get("artifacts", []) if a.get("name") == ARTIFACT and not a.get("expired") and
              re.fullmatch(r"sha256:[0-9a-f]{64}", a.get("digest") or "") and _candidate_branch_allowed(a)]
    return sorted(usable, key=lambda a: a.get("created_at", ""), reverse=True)[:MAX_CANDIDATES]


def _load_trusted_run_jobs(repo: str, run_id: int, token: str) -> list[dict] | None:
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        run_fut = pool.submit(download.api_json, f"/repos/{repo}/actions/runs/{run_id}", token)
        jobs1_fut = pool.submit(download.api_json, f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100&page=1", token)
        run = run_fut.result()
        if not trusted_run(run, repo):
            return None
        first = jobs1_fut.result()
    jobs = list(first.get("jobs", []))
    total = int(first.get("total_count", 0) or 0)
    if len(jobs) < total:
        last_page = min(3, math.ceil(total / 100))
        pages = list(range(2, last_page + 1))
        if len(pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(pages)) as pool:
                rest = list(pool.map(
                    lambda p: download.api_json(f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100&page={p}", token),
                    pages,
                ))
        else:
            rest = [
                download.api_json(f"/repos/{repo}/actions/runs/{run_id}/jobs?per_page=100&page={pages[0]}", token)
            ] if pages else []
        for listed in rest:
            jobs += listed.get("jobs", [])
            if len(jobs) >= listed.get("total_count", total):
                break
    return jobs


def _artifact_run_id(artifact: dict) -> int | None:
    workflow_run = artifact.get("workflow_run")
    if not isinstance(workflow_run, dict):
        return None
    return workflow_run.get("id") or None


def find(repo: str, build_sha: str, token: str, accept) -> tuple[str, dict | None, str]:
    """The newest trusted helper with this build's inputs that accept() takes."""
    with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
        key_fut = pool.submit(input_key, repo, build_sha, token)
        cand_fut = pool.submit(candidates, repo, token)
        key = key_fut.result()
        items = cand_fut.result()
    keys = {build_sha: key}
    run_jobs: dict[int, list[dict] | None] = {}
    batch_size = max(1, FIND_BATCH_SIZE)
    for start in range(0, len(items), batch_size):
        batch = items[start:start + batch_size]
        need: list[int] = []
        for artifact in batch:
            run_id = _artifact_run_id(artifact)
            if run_id and run_id not in run_jobs and run_id not in need:
                need.append(run_id)
        errors: dict[int, BaseException] = {}
        if len(need) == 1:
            rid = need[0]
            try:
                run_jobs[rid] = _load_trusted_run_jobs(repo, rid, token)
            except (Exception, SystemExit) as exc:  # noqa: BLE001 - evaluate earlier cached candidates first
                errors[rid] = exc
        elif len(need) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(need)) as pool:
                futures = {rid: pool.submit(_load_trusted_run_jobs, repo, rid, token) for rid in need}
                for rid, fut in futures.items():
                    try:
                        run_jobs[rid] = fut.result()
                    except (Exception, SystemExit) as exc:  # noqa: BLE001 - re-raise in newest-first order below
                        errors[rid] = exc
        for artifact in batch:
            run_id = _artifact_run_id(artifact)
            if not run_id:
                continue
            if run_id in errors:
                raise errors[run_id]
            jobs = run_jobs.get(run_id)
            if jobs is None:
                continue
            sha = producer_build_sha(artifact, jobs, lambda job_id: job_log(repo, job_id, token))
            if sha is None:
                continue
            if sha not in keys:
                keys[sha] = input_key(repo, sha, token)
            if keys[sha] == key and accept(artifact):
                return key, artifact, sha
    return key, None, ""


def fetch(artifact: dict, token: str, out: Path, archs: set[str]) -> bool:
    """Download, verify and install one candidate; False when it does not fit."""
    with tempfile.TemporaryDirectory() as tmp:
        archive = str(Path(tmp) / "helper.zip")
        download.download(artifact, token, archive, 8)
        download.verify(archive, artifact)
        unpacked = Path(tmp) / "unpacked"
        resume.extract(archive, unpacked)
        helper = unpacked / "ghostty"
        if not helper.is_file() or helper.is_symlink():
            print(f"artifact {artifact.get('id')} has no ghostty helper; skipping")
            return False
        found = macho_archs(helper)
        if found != archs:
            print(f"artifact {artifact.get('id')} has architectures {sorted(found)}, not {sorted(archs)}; skipping")
            return False
        out.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(helper, out / "ghostty")
        (out / "ghostty").chmod(0o755)
        return True


def lookup_tokens(env) -> list[str]:
    """GH_TOKEN, then GH_TOKEN_SPARES in order: each once, empty ones left out."""
    tokens: list[str] = []
    for token in [env.get("GH_TOKEN", ""), *env.get("GH_TOKEN_SPARES", "").split()]:
        token = token.strip()
        if token and token not in tokens:
            tokens.append(token)
    if not tokens:
        raise SystemExit("no GH_TOKEN")
    return tokens


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--build-sha", required=True)
    parser.add_argument("--archs", required=True, help="space-separated: arm64, or arm64 x86_64")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--resident-only", action="store_true",
                        help="Check only the local resident release-helper slot (no GitHub API calls)")
    parser.add_argument("--resident-format", default="unstripped",
                        help="Required resident helper format (unstripped, stripped, or any)")
    args = parser.parse_args()
    if not SHA.fullmatch(args.build_sha):
        raise SystemExit("invalid build sha")
    archs = set(args.archs.split())
    if archs not in ({"arm64"}, {"arm64", "x86_64"}):
        raise SystemExit(f"unsupported architectures: {args.archs}")
    req_fmt = None if args.resident_format == "any" else args.resident_format
    resident_key, resident_res = resolve_resident(
        args.build_sha, args.out, archs, env=os.environ, required_format=req_fmt
    )
    if resident_res.hit:
        outputs = {
            "hit": "true",
            "key": resident_key,
            "source_run": "",
            "source_build_sha": args.build_sha,
            "source": "resident",
        }
        print(
            f"helper input key {resident_key}: reusing verified resident helper "
            f"({resident_res.root}, sha256={resident_res.binary_sha256})"
        )
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            for name, value in outputs.items():
                output.write(f"{name}={value}\n")
        return
    if resident_res.reason not in ("absent", "no_local_git"):
        print(f"resident helper rejected ({resident_res.reason}); falling back")
    if args.resident_only:
        outputs = {"hit": "false", "key": resident_key, "source_run": "", "source_build_sha": "", "source": "miss"}
        print(f"helper input key {resident_key}: no verified resident helper ({resident_res.reason})")
        with open(os.environ["GITHUB_OUTPUT"], "a") as output:
            for name, value in outputs.items():
                output.write(f"{name}={value}\n")
        return
    repo = os.environ["GITHUB_REPOSITORY"]
    tokens = lookup_tokens(os.environ)
    key, artifact, sha = "", None, ""
    for number, token in enumerate(tokens, 1):
        # Each token gets its own wait bound: the shared deadline is of one token's refusals.
        download.retry_deadline = None
        try:
            key, artifact, sha = find(repo, args.build_sha, token, lambda a, t=token: fetch(a, t, args.out, archs))
            break
        except (Exception, SystemExit) as error:  # noqa: BLE001  any failure to ask GitHub is a miss: build the helper
            refused = isinstance(error, urllib.error.HTTPError) and error.code in (403, 429)
            more = number < len(tokens)
            print(f"helper lookup failed on token {number} of {len(tokens)} ({type(error).__name__}: {error})"
                  + ("; trying the next token" if refused and more else "; building"))
            key, artifact, sha = "", None, ""
            if not (refused and more):
                break
    outputs = {"hit": "false", "key": key, "source_run": "", "source_build_sha": ""}
    if artifact is not None:
        outputs.update(hit="true", source_run=str(artifact["workflow_run"]["id"]), source_build_sha=sha)
    print(f"helper input key {key}: " + (f"reusing run {outputs['source_run']} (build {sha})"
                                          if outputs["hit"] == "true" else "no earlier helper; building"))
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        for name, value in outputs.items():
            output.write(f"{name}={value}\n")


if __name__ == "__main__":
    sys.exit(main())
