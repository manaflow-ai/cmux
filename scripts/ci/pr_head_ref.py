"""Fetch a pull request's head when GitHub has no refs/pull/N/head: the one place a PR head is fetched.

GitHub can leave an open PR with refs/pull/N/merge and no refs/pull/N/head. Every fetch that names the missing ref then
fails "fatal: couldn't find remote ref refs/pull/N/head", on each retry and on a rerun: cmux run 48388177307 (#78672,
2026-12-09, the hot verify plan, twice), cmux-infra#3595 (2026-12-09, land-judge read it `unreadable` for 40+ min),
and 5 of 9097 open cmux PRs that day. In a fetch of many PR heads one missing ref fails them all.

fetch_pull_heads() runs a caller's own fetch, and when git names a missing refs/pull/N/head it fetches again with that
refspec's source swapped for the head commit (GitHub serves a reachable commit by its full id), or without it when no
head is known. A caller that knows only the PR number passes `repo`: the head is then read from the host's cached PR
read (cached_head: glaeda's daemon cache, else `gh pr view` through the gh shim, which gh_hub and gh_quota answer
from their caches first), once per missing ref, never per fetch. The common case costs nothing: no ls-remote, no
read, one fetch.

tools/pr_head_ref.py is the source; cmux/scripts/ci/pr_head_ref.py is its byte copy for cmux's CI (cmux-infra's cmux/
tree is what cmux CI overlays). Detector: tools/test_pr_head_ref.py fails on any refs/pull/{N}/head written outside
this module unless its line says `pr-head-ref: <why>` (a read, a message), and on a byte copy that drifted.
"""
from __future__ import annotations

import os
import re
import signal
import subprocess
import sys
from pathlib import Path
from typing import Any, Callable, Iterable, Mapping

SHA_RE = re.compile(r"[0-9a-f]{40}")
SPEC_RE = re.compile(r"^(\+?)refs/pull/(\d+)/head(:.*)?$")
MISSING_RE = re.compile(r"couldn't find remote ref refs/pull/(\d+)/head")
TRIES = 8  # git names one missing ref per failure; a batch with more than this many missing is left failed
READ_TIMEOUT_S = 30
REPO_RE = re.compile(r"[\w.-]+/[\w.-]+")


def spec(number: int | str, dest: str = "") -> str:
    """PR NUMBER's head refspec: `+refs/pull/N/head:DEST`, or the bare source with no DEST."""
    n = int(number)
    return f"+refs/pull/{n}/head:{dest}" if dest else f"refs/pull/{n}/head"


def missing(text: str) -> set[int]:
    """The PR numbers whose refs/pull/N/head git said the remote does not have."""
    return {int(n) for n in MISSING_RE.findall(text or "")}


def swap(specs: Iterable[str], gone: set[int], heads: Mapping[int, str] | None) -> list[str]:
    """SPECS with each refs/pull/N/head of GONE fetched by its head commit instead (HEADS[N]), or dropped."""
    out = []
    for item in specs:
        m = SPEC_RE.match(item)
        if not m or int(m[2]) not in gone:
            out.append(item)
            continue
        sha = str((heads or {}).get(int(m[2])) or "").lower()
        if SHA_RE.fullmatch(sha):
            out.append(f"{m[1]}{sha}{m[3] or ''}")
    return out


def repo_of(where: Any) -> str:
    """OWNER/NAME of a GitHub URL (https or ssh), a wt mirror path (.wt-mirrors/OWNER/NAME.git) or OWNER/NAME itself,
    else "" (a local path or a remote name is no GitHub repo to read)."""
    text = str(where or "").strip().rstrip("/")
    if REPO_RE.fullmatch(text) and not text.endswith(".git"):
        return text
    m = (re.search(r"github\.com[:/]+([\w.-]+/[\w.-]+?)(?:\.git)?$", text)
         or re.search(r"\.wt-mirrors/([\w.-]+/[\w.-]+?)\.git$", text))
    return m[1] if m else ""


try:
    import proc_guard  # tools/ has it beside this file; cmux CI's copy (scripts/ci) has none
except ImportError:
    proc_guard = None


def _guard_killpg(pgid: int, sig: int) -> None:
    """Signal the group read_bounded started: through proc_guard when it is beside this file, else with its checks
    inline (a Popen patched by a test holds a mock pid that reads as 1, and killpg(1) is kill(-1))."""
    if proc_guard is not None:
        proc_guard.killpg(pgid, sig)
    elif type(pgid) is int and pgid > 1:
        os.killpg(pgid, sig)


def read_bounded(argv: list[str], timeout: float, env: Mapping[str, str]) -> str:
    """ARGV's stdout, as subprocess.run(capture_output=True, text=True) reads it, but a timeout stops the command's
    whole session, not only the process it started (cmux#41752 review F1). Inline, not ci_process_tree.run_bounded:
    this file is byte-identical in tools/, which has no ci_process_tree beside it."""
    process = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=dict(env),
                               start_new_session=True)
    try:
        return process.communicate(timeout=timeout)[0]
    except BaseException:
        try:
            _guard_killpg(process.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        raise


def remote_repo(cwd: Any, remote: str = "origin") -> str:
    """OWNER/NAME that REMOTE (a name or a URL) of the repo at CWD fetches from, else ""."""
    if repo_of(remote) and ("/" in str(remote)):
        return repo_of(remote)
    try:
        # without the caller's GIT_* (a hook's GIT_DIR outranks -C), keeping config isolation (git_env.KEEP, inline:
        # cmux CI's copy has no git_env beside it)
        env = {k: v for k, v in os.environ.items()
               if not k.startswith("GIT_") or k in ("GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM")}
        url = read_bounded(["git", "-C", str(cwd), "remote", "get-url", remote], 10, env).strip()
    except (OSError, subprocess.SubprocessError):
        url = ""
    return repo_of(url) or repo_of(Path(str(cwd)).resolve())


def cached_head(repo: str, number: int) -> str:
    """PR NUMBER's head sha from the host's cached PR read, or "": glaeda's daemon cache (gh_glaeda_reads, no
    request) when it sits beside this file, else `gh pr view` through the gh shim, which gh_hub and gh_quota answer
    from their caches before any request. Only a missing ref asks, so this is one read per missing ref."""
    args = ["pr", "view", str(int(number)), "-R", repo, "--json", "headRefOid", "--jq", ".headRefOid"]
    here = str(Path(__file__).resolve().parent)
    try:
        if here not in sys.path:
            sys.path.append(here)
        import gh_glaeda_reads  # noqa: PLC0415  (tools/ only: cmux CI's copy has none and asks gh)
        got = gh_glaeda_reads.answer(args)
        sha = got[0].decode().strip().lower() if got and got[2] == 0 else ""
        if SHA_RE.fullmatch(sha):
            return sha
    except Exception:  # noqa: BLE001  (absent or unanswered: gh answers)
        pass
    try:
        out = read_bounded(["gh", *args], READ_TIMEOUT_S, {**os.environ, "GH_PROMPT_DISABLED": "1"}).strip().lower()
    except (OSError, subprocess.SubprocessError):
        return ""
    return out if SHA_RE.fullmatch(out) else ""


RESOLVE: Callable[[str, int], str] = cached_head  # tests swap it


def _known(gone: set[int], heads: Mapping[int, str] | None, repo: Any) -> Mapping[int, str] | None:
    """HEADS, with each of GONE it has no sha for read from REPO's cached PR read (repo may be a callable)."""
    need = [n for n in sorted(gone) if not SHA_RE.fullmatch(str((heads or {}).get(n) or "").lower())]
    if not need or not repo:
        return heads
    name = repo() if callable(repo) else repo
    if not REPO_RE.fullmatch(str(name or "")):
        return heads
    known = dict(heads or {})
    for n in need:
        sha = RESOLVE(name, n)
        if sha:
            known[n] = sha
    return known


def _text(result: Any) -> str:
    if isinstance(result, subprocess.CompletedProcess):
        return f"{result.stderr or ''}\n{result.stdout or ''}" if result.returncode else ""
    if isinstance(result, tuple) and result and isinstance(result[0], int):
        return " ".join(str(x) for x in result[1:]) if result[0] else ""
    if isinstance(result, str):
        return result
    return ""


def fetch_pull_heads(fetch: Callable[[list[str]], Any], specs: Iterable[str],
                     heads: Mapping[int, str] | None = None, tries: int = TRIES, repo: Any = "") -> Any:
    """FETCH(specs) as the caller runs it, again with each refs/pull/N/head git says is missing swapped (swap()).

    FETCH returns a CompletedProcess, an (rc, ...) tuple whose later items hold git's stderr, or a str that is the
    failure ("" on success), or raises with git's stderr in the message; the last one's answer is returned (or
    raised). A fetch whose refspecs would end up empty is not run: the first failure stands. REPO (OWNER/NAME, or a
    callable giving it, run only when needed) reads the head of a missing ref HEADS has no sha for (cached_head)."""
    specs = list(specs)
    for _ in range(max(1, tries)):
        error: BaseException | None = None
        try:
            result = fetch(specs)
            text = _text(result)
        except (Exception, SystemExit) as caught:  # noqa: BLE001 - re-raised below unless it names a missing ref
            error, result = caught, None
            text = " ".join(str(x or "") for x in (caught, getattr(caught, "stderr", ""), getattr(caught, "output", "")))
        gone = missing(text)
        if gone:
            heads = _known(gone, heads, repo)
        retry = swap(specs, gone, heads) if gone else specs
        if not gone or retry == specs or not retry:
            if error is not None:
                raise error
            return result
        specs = retry
    if error is not None:
        raise error
    return result
