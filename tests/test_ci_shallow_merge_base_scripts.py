#!/usr/bin/env python3
# test-category: guard why=Shallow CI clones deepen to the merge base before git merge / merge-tree instead of failing with unrelated histories
"""Shallow clones progressively deepen to the merge base before merging PR head onto base.

Covers the cmux-infra CI scripts laid onto ci-infra/stable:
- cmux/scripts/ci/feat-parity-check.sh (required_base + lg_newer_tip + lg_merge)
- cmux/scripts/ci/merged_compile_gate.py (Merger.merge_tree / Merger.make / Merger.conflicts)
- cmux/scripts/ci/ci_receipt.py (merge_worktree)
- cmux/scripts/ci/cmux_next_fast_gates.py (deepen)
"""
from __future__ import annotations

import multiprocessing.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS_CI = ROOT / "cmux" / "scripts" / "ci"
FEAT_PARITY = SCRIPTS_CI / "feat-parity-check.sh"

if str(SCRIPTS_CI) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_CI))
import ci_receipt  # noqa: E402
import cmux_next_fast_gates as fast_gates  # noqa: E402
import merged_compile_gate  # noqa: E402


CI_STEPS_STUB = """\
import sys
TABLE = "t"
def load(table): return table
def controller_land_gates(table, changed): return ["noop"]
if __name__ == "__main__":
    sys.exit(0)
"""


def clean_git_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in list(env):
        if key.startswith("GIT_"):
            env.pop(key, None)
    env["GIT_CONFIG_GLOBAL"] = "/dev/null"
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    return env


_SMB_TPL_ROOT: Path | None = None
_SMB_TPL_CACHE: dict[tuple[int, int, bool], tuple[Path, str, str, str, str]] = {}
_GIT_ENV_ON = False
_GIT_ENV_PATCH = None


def _ensure_smb_tpl(base_commits: int, newer_tip_commits: int, conflict: bool) -> tuple[Path, str, str, str, str]:
    global _SMB_TPL_ROOT
    key = (base_commits, newer_tip_commits, conflict)
    hit = _SMB_TPL_CACHE.get(key)
    if hit is not None and hit[0].is_dir():
        return hit
    if _SMB_TPL_ROOT is None or not _SMB_TPL_ROOT.is_dir():
        root = Path(tempfile.mkdtemp(prefix="smb-tpl-"))
        owner_pid = os.getpid()
        multiprocessing.util.Finalize(
            None, lambda p=root, pid=owner_pid: os.getpid() == pid and shutil.rmtree(p, ignore_errors=True), exitpriority=0
        )
        _SMB_TPL_ROOT = root
    slot = _SMB_TPL_ROOT / f"b{base_commits}_n{newer_tip_commits}_c{int(conflict)}"
    slot.mkdir(parents=True, exist_ok=True)
    res = _build_diverged_origin_uncached(slot, base_commits=base_commits, newer_tip_commits=newer_tip_commits, conflict=conflict)
    git(res[0], "repack", "-adq")
    _SMB_TPL_CACHE[key] = res
    return res


def setUpModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if _GIT_ENV_ON:
        return
    _GIT_ENV_ON = True
    _GIT_ENV_PATCH = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
    _GIT_ENV_PATCH.start()
    for key in ((10, 0, False), (10, 0, True), (28, 3, False)):
        _ensure_smb_tpl(*key)


def tearDownModule():
    global _GIT_ENV_ON, _GIT_ENV_PATCH
    if not _GIT_ENV_ON:
        return
    _GIT_ENV_ON = False
    if _GIT_ENV_PATCH is not None:
        _GIT_ENV_PATCH.stop()
        _GIT_ENV_PATCH = None


def git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess:
    cmd = ["git", "-C", str(cwd), *args] if ("push" in args) else [
        "git", "-C", str(cwd), "-c", "core.hooksPath=/dev/null", "-c", "user.name=t", "-c", "user.email=t@t", *args]
    return subprocess.run(
        cmd,
        check=check,
        capture_output=True,
        text=True,
        env=clean_git_env(),
        timeout=60,
    )


def _fi_data(text: str) -> bytes:
    raw = text.encode("utf-8")
    return f"data {len(raw)}\n".encode("ascii") + raw + b"\n"


def _fi_commit(
    ref: str,
    mark: int,
    msg: str,
    ts: int,
    *,
    parent_mark: int | None = None,
    files: dict[str, str] | None = None,
) -> bytes:
    parts = [
        f"commit {ref}\nmark :{mark}\n".encode("ascii"),
        f"author t <t@t> {ts} +0000\ncommitter t <t@t> {ts} +0000\n".encode("ascii"),
        _fi_data(msg),
    ]
    if parent_mark is not None:
        parts.append(f"from :{parent_mark}\n".encode("ascii"))
    for path, content in (files or {}).items():
        parts.append(f"M 100644 inline {path}\n".encode("ascii"))
        parts.append(_fi_data(content))
    return b"".join(parts)


def build_diverged_origin(
    tmp: Path,
    *,
    base_commits: int = 10,
    newer_tip_commits: int = 0,
    conflict: bool = False,
) -> tuple[Path, str, str, str, str]:
    tpl_origin, fork_sha, head_sha, recorded_sha, tip_sha = _ensure_smb_tpl(
        base_commits, newer_tip_commits, conflict
    )
    origin = tmp / "origin.git"
    shutil.copytree(tpl_origin, origin)
    return origin, fork_sha, head_sha, recorded_sha, tip_sha


def _build_diverged_origin_uncached(
    tmp: Path,
    *,
    base_commits: int = 10,
    newer_tip_commits: int = 0,
    conflict: bool = False,
) -> tuple[Path, str, str, str, str]:
    """Create a bare origin where `pr` forks from `feat-cmux-next`, `recorded` is `base_commits` ahead,
    and `feat-cmux-next` tip is `newer_tip_commits` further ahead of `recorded`.

    Returns (origin_bare_path, fork_sha, head_sha, recorded_sha, tip_sha).
    """
    origin = tmp / "origin.git"
    git(tmp, "init", "-q", "--bare", "-b", "feat-cmux-next", str(origin))
    git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
    git(origin, "config", "uploadpack.allowFilter", "true")

    marks_file = tmp / "fast-import.marks"
    stream: list[bytes] = []
    ts = 1700000000
    mark = 1
    stream.append(
        _fi_commit(
            "refs/heads/feat-cmux-next",
            mark,
            "root",
            ts,
            files={"scripts/ci/ci_steps.py": CI_STEPS_STUB, "shared.txt": "line1\n"},
        )
    )
    for idx in range(1, 60):
        ts += 1
        mark += 1
        stream.append(_fi_commit("refs/heads/feat-cmux-next", mark, f"pre-fork {idx}", ts, parent_mark=mark - 1))
    fork_mark = mark

    ts += 1
    mark += 1
    pr_files = {"shared.txt": "pr conflict\n"} if conflict else {"pr_only.txt": "pr change\n"}
    stream.append(_fi_commit("refs/heads/pr", mark, "pr commit", ts, parent_mark=fork_mark, files=pr_files))
    head_mark = mark
    stream.append(f"reset refs/pull/7/head\nfrom :{head_mark}\n".encode("ascii"))

    parent = fork_mark
    for idx in range(1, base_commits + 1):
        ts += 1
        mark += 1
        bfiles = {"shared.txt": "base conflict\n"} if (idx == base_commits and conflict) else {"base_log.txt": f"base {idx}\n"}
        stream.append(_fi_commit("refs/heads/feat-cmux-next", mark, f"base {idx}", ts, parent_mark=parent, files=bfiles))
        parent = mark
    recorded_mark = parent

    for idx in range(1, newer_tip_commits + 1):
        ts += 1
        mark += 1
        stream.append(
            _fi_commit(
                "refs/heads/feat-cmux-next",
                mark,
                f"newer {idx}",
                ts,
                parent_mark=parent,
                files={"newer_log.txt": f"newer {idx}\n"},
            )
        )
        parent = mark
    tip_mark = parent

    subprocess.run(
        ["git", "-C", str(origin), "-c", "core.hooksPath=/dev/null", "fast-import", "--quiet", f"--export-marks={marks_file}"],
        input=b"".join(stream),
        check=True,
        capture_output=True,
        env=clean_git_env(),
        timeout=60,
    )
    marks: dict[int, str] = {}
    for line in marks_file.read_text(encoding="utf-8").splitlines():
        m_id, sha = line.split()
        marks[int(m_id.lstrip(":"))] = sha
    return origin, marks[fork_mark], marks[head_mark], marks[recorded_mark], marks[tip_mark]


class FeatParityShallowMergeBaseTests(unittest.TestCase):
    def _run_land_gates(self, work: Path, recorded: str) -> subprocess.CompletedProcess:
        env = dict(clean_git_env(), CMUX_CI_STEP_KEY="test")
        return subprocess.run(
            ["bash", str(FEAT_PARITY), "land-gates", recorded],
            cwd=work,
            env=env,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def test_land_gates_newer_tip_depth25_retruncation_recovers_and_merges_cleanly(self) -> None:
        """Exact repro of #88482 / #88514: PR 28 commits behind recorded base, base moved 3 commits ahead.

        required_base fetches recorded at --depth=50 (finds merge base), then lg_newer_tip fetches the moved
        tip at --depth=25 (re-truncating .git/shallow above the merge base 31 commits back). Without deepening
        before git merge, both lg_merge "$now" and fallback lg_merge "$tip" fail with
        `fatal: refusing to merge unrelated histories` and falsely blame a clean PR.
        """
        with tempfile.TemporaryDirectory(prefix="shallow-parity-retrunc-") as d:
            tmp = Path(d)
            origin, fork, head, recorded, _tip = build_diverged_origin(
                tmp, base_commits=28, newer_tip_commits=3, conflict=False
            )
            work = tmp / "pool"
            git(tmp, "init", "-q", str(work))
            git(work, "remote", "add", "origin", origin.as_uri())
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=1", "origin", head)
            git(work, "checkout", "-q", "--detach", "FETCH_HEAD")

            res = self._run_land_gates(work, recorded)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(f"base: {fork} (merge base of {recorded})", res.stdout)
            self.assertIn("feat-parity-check: green", res.stdout)
            self.assertNotIn("unrelated histories", res.stderr)

    def test_land_gates_shallow_depth2_clean_pr_deepens_and_merges(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-parity-d2-") as d:
            tmp = Path(d)
            origin, fork, head, recorded, _tip = build_diverged_origin(
                tmp, base_commits=10, newer_tip_commits=0, conflict=False
            )
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "pr", origin.as_uri(), str(work))
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=2", "origin", "feat-cmux-next")
            self.assertEqual(git(work, "rev-parse", "--is-shallow-repository").stdout.strip(), "true")
            self.assertNotEqual(git(work, "merge-base", recorded, head, check=False).returncode, 0)

            res = self._run_land_gates(work, recorded)
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn(f"base: {fork} (merge base of {recorded})", res.stdout)
            self.assertIn("feat-parity-check: green", res.stdout)
            self.assertNotIn("unrelated histories", res.stderr)

    def test_land_gates_shallow_depth2_real_conflict_still_fails_fast(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-parity-conflict-") as d:
            tmp = Path(d)
            origin, _fork, head, recorded, _tip = build_diverged_origin(
                tmp, base_commits=28, newer_tip_commits=3, conflict=True
            )
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "pr", origin.as_uri(), str(work))
            git(work, "fetch", "--no-recurse-submodules", "-q", "--no-tags", "--depth=2", "origin", "feat-cmux-next")

            res = self._run_land_gates(work, recorded)
            self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
            self.assertIn(f"error: {head} does not merge cleanly into {recorded}; update the branch", res.stderr)
            self.assertNotIn("unrelated histories", res.stderr)


class MergedCompileGateShallowTests(unittest.TestCase):
    def test_merger_make_shallow_depth2_clean_pr_deepens_and_creates_merge(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-mcg-") as d:
            tmp = Path(d)
            origin, _fork, head, _recorded, tip = build_diverged_origin(tmp, base_commits=10, conflict=False)
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "feat-cmux-next", origin.as_uri(), str(work))
            git(work, "config", "user.name", "t")
            git(work, "config", "user.email", "t@t")

            merger = merged_compile_gate.Merger(str(work))
            commit = merger.make(7, "feat-cmux-next", tip, head)
            self.assertRegex(commit, r"^[0-9a-f]{40}$")
            parents = git(work, "rev-list", "--parents", "-n", "1", commit).stdout.split()[1:]
            self.assertEqual(parents, [tip, head])

    def test_merger_make_shallow_depth2_conflicting_pr_still_raises_conflict(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-mcg-conflict-") as d:
            tmp = Path(d)
            origin, _fork, head, _recorded, tip = build_diverged_origin(tmp, base_commits=10, conflict=True)
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "feat-cmux-next", origin.as_uri(), str(work))

            merger = merged_compile_gate.Merger(str(work))
            with self.assertRaises(merged_compile_gate.Conflict):
                merger.make(7, "feat-cmux-next", tip, head)


class CiReceiptAndFastGatesShallowTests(unittest.TestCase):
    def test_ci_receipt_merge_worktree_shallow_depth2_local_unpushed_pr(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-receipt-") as d:
            tmp = Path(d)
            origin, _fork, _head, _recorded, tip = build_diverged_origin(tmp, base_commits=10, conflict=False)
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "pr", origin.as_uri(), str(work))
            (work / "local_only.txt").write_text("local\n")
            git(work, "add", "local_only.txt")
            git(work, "commit", "-qm", "local unpushed commit")
            local_head = git(work, "rev-parse", "HEAD").stdout.strip()

            into = tmp / "merged"
            base = ci_receipt.merge_worktree(work, "origin", local_head, into)
            self.assertEqual(base, tip)
            self.assertTrue((into / "local_only.txt").is_file())
            self.assertTrue((into / "base_log.txt").is_file())

    def test_ci_receipt_merge_worktree_shallow_depth2_conflicting_pr_fails(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-receipt-conflict-") as d:
            tmp = Path(d)
            origin, _fork, head, _recorded, _tip = build_diverged_origin(tmp, base_commits=10, conflict=True)
            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=2", "--branch", "pr", origin.as_uri(), str(work))
            into = tmp / "merged"

            with self.assertRaises(SystemExit) as ctx:
                ci_receipt.merge_worktree(work, "origin", head, into)
            msg = str(ctx.exception)
            self.assertIn("does not merge cleanly into feat-cmux-next", msg)
            self.assertNotIn("unrelated histories", msg)

    def test_fast_gates_deepen_skips_unshallow_once_repo_is_complete(self) -> None:
        with tempfile.TemporaryDirectory(prefix="shallow-fg-complete-") as d:
            tmp = Path(d)
            origin = tmp / "origin.git"
            seed = tmp / "seed"
            git(tmp, "init", "-q", "--bare", "-b", "feat-cmux-next", str(origin))
            git(origin, "config", "uploadpack.allowAnySHA1InWant", "true")
            git(origin, "config", "uploadpack.allowFilter", "true")
            git(tmp, "clone", "-q", origin.as_uri(), str(seed))
            git(seed, "checkout", "-q", "-b", "feat-cmux-next")
            for i in range(4):
                (seed / "a.txt").write_text(f"{i}\n")
                git(seed, "add", "a.txt")
                git(seed, "commit", "-qm", f"a {i}")
            base = git(seed, "rev-parse", "HEAD").stdout.strip()
            git(seed, "push", "-q", "origin", "feat-cmux-next")
            git(seed, "checkout", "-q", "--orphan", "orphan")
            git(seed, "rm", "-rf", "-q", ".")
            (seed / "o.txt").write_text("orphan\n")
            git(seed, "add", "o.txt")
            git(seed, "commit", "-qm", "orphan")
            orphan = git(seed, "rev-parse", "HEAD").stdout.strip()
            git(seed, "push", "-q", "origin", "orphan")

            work = tmp / "work"
            git(tmp, "clone", "-q", "--no-local", "--depth=1", "--branch", "feat-cmux-next", origin.as_uri(), str(work))
            git(work, "fetch", "--no-recurse-submodules", "-q", "--depth=1", "origin", orphan)
            fast_gates.deepen(work, "origin", [base, orphan], orphan, base)
            self.assertEqual(git(work, "rev-parse", "--is-shallow-repository").stdout.strip(), "false")

    def test_ci_receipt_discover_fetches_remaining_pages_concurrently(self) -> None:
        import json as _json
        import threading as _threading
        import urllib.parse as _urlparse

        head = "a" * 40
        repo = "o/r"
        barrier = _threading.Barrier(2, timeout=5.0)

        def filler(prefix: int, count: int) -> list[dict]:
            return [{"id": prefix + i, "display_title": f"tests {repo}@{'b' * 40}"} for i in range(count)]

        pages = {
            1: {"total_count": 250, "workflow_runs": [
                {"id": 900, "display_title": f"fast-checks tests {repo}@{head}"},
                *filler(1000, 99),
            ]},
            2: {"total_count": 250, "workflow_runs": [
                {"id": 800, "display_title": f"fast-checks tests {repo}@{head}"},
                *filler(2000, 99),
            ]},
            3: {"total_count": 250, "workflow_runs": [
                {"id": 700, "display_title": f"fast-checks tests {repo}@{head}"},
            ]},
        }

        def fetch(path: str) -> bytes:
            if "/pulls/" in path:
                return _json.dumps([{"sha": head, "commit": {"committer": {"date": "2026-12-29T10:00:00Z"}}}]).encode()
            page = int(_urlparse.parse_qs(_urlparse.urlparse(path).query)["page"][0])
            if page in (2, 3):
                barrier.wait()
            return _json.dumps(pages[page]).encode()

        found = ci_receipt.discover(fetch, repo, 42, head)
        self.assertEqual(found, ["700", "800", "900"])



def _run_pool_case(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    result = unittest.TestResult()
    cls(method_name).run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), r) for t, r in result.skipped],
    )


def _maybe_run_parallel():
    import multiprocessing as mp  # noqa: PLC0415
    import os as _os  # noqa: PLC0415
    import sys as _sys  # noqa: PLC0415
    import time as _time  # noqa: PLC0415
    if (
        len(_sys.argv) > 1
        or _os.environ.get("TEST_CI_SHALLOW_MERGE_BASE_SCRIPTS_SERIAL") == "1"
        or _sys.platform == "win32"
    ):
        return
    loader = unittest.defaultTestLoader
    items = []
    for name, obj in sorted(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if (
                obj.setUpClass.__func__ is not unittest.TestCase.setUpClass.__func__
                or obj.tearDownClass.__func__ is not unittest.TestCase.tearDownClass.__func__
            ):
                return
            for m in loader.getTestCaseNames(obj):
                items.append((name, m))
    workers = min(8, _os.cpu_count() or 1, len(items))
    if workers <= 1:
        return
    t0 = _time.monotonic()
    setUpModule()
    try:
        ctx = mp.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            rows = list(pool.imap_unordered(_run_pool_case, items, chunksize=1))
    finally:
        tearDownModule()
    dt = _time.monotonic() - t0
    total = sum(r[2] for r in rows)
    fails = [f for r in rows for f in r[3]]
    errs = [e for r in rows for e in r[4]]
    skips = [s for r in rows for s in r[5]]
    for label, tb in fails + errs:
        _sys.stderr.write(f"FAIL/ERROR: {label}\n{tb}\n")
    _sys.stderr.write(f"Ran {total} tests in {dt:.3f}s\n\n")
    if fails or errs:
        _sys.stderr.write(f"FAILED (failures={len(fails)}, errors={len(errs)})\n")
        _sys.exit(1)
    suffix = f" (skipped={len(skips)})" if skips else ""
    _sys.stderr.write(f"OK{suffix}\n")
    _sys.exit(0)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
