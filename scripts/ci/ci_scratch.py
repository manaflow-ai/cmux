"""Where the fast-gate scratch worktrees live, and how a killed run's are found again.

ci_receipt.py, cmux_next_fast_gates.py and fast_gate_webviews_checks.py each make a git worktree of the base
(0.5 to 2 GB each: ci-receipt-*, fast-gates-base-*, fast-gate-webviews-base-*). They used to sit in $TMPDIR, which on a
lane VM is a per-session acpmux folder on the small root disk while checkouts are on the big volume, and each run's
sweep only looked in its own session's $TMPDIR: a run killed by SIGKILL, OOM or a timeout left its holder where no
later run (another session) ever looked. On one Linux host, 2026-12-01 04:00-05:00Z: the 96 GB root disk hit 100% twice in an hour.

So the scratch is now under the repo's git common dir (same volume as the checkout, shared by every session using it),
unless CMUX_CI_SCRATCH names a folder; inside GitHub Actions nothing changes ($TMPDIR). The sweep looks in that folder and
in $TMPDIR (holders left by older versions). SIGTERM runs the cleanup (finally blocks) instead of killing the run.
"""
from __future__ import annotations

import os
import shutil
import signal
import subprocess
import tempfile
import time
from pathlib import Path
import sys  # noqa: E402
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

SCRATCH_ENV = "CMUX_CI_SCRATCH"
SCRATCH_DIRNAME = "cmux-ci-scratch"
STALE_SECONDS = 2 * 3600.0


def scratch_root(repo: Path | str | None = None) -> Path:
    """The folder holders are made in: $CMUX_CI_SCRATCH, else <git common dir>/cmux-ci-scratch (not in GitHub
    Actions), else the temp folder."""
    named = os.environ.get(SCRATCH_ENV)
    if named:
        root = Path(named)
    elif os.environ.get("GITHUB_ACTIONS") == "true":
        return Path(tempfile.gettempdir())
    else:
        try:
            out = run_bounded(["git", "-C", str(repo or Path.cwd()), "rev-parse", "--path-format=absolute",
                                  "--git-common-dir"], capture_output=True, text=True, check=False, timeout=30)
        except (OSError, subprocess.SubprocessError):
            return Path(tempfile.gettempdir())
        if out.returncode != 0 or not out.stdout.strip():
            return Path(tempfile.gettempdir())
        root = Path(out.stdout.strip()) / SCRATCH_DIRNAME
    try:
        root.mkdir(parents=True, exist_ok=True)
    except OSError:
        return Path(tempfile.gettempdir())
    return root


def make_holder(prefix: str, repo: Path | str | None = None) -> Path:
    """A new PREFIX* folder in the scratch root that names its owner (.owner-pid)."""
    holder = Path(tempfile.mkdtemp(prefix=prefix, dir=scratch_root(repo)))
    (holder / ".owner-pid").write_text(str(os.getpid()))
    return holder


def term_runs_cleanup() -> None:
    """SIGTERM (a timeout, `wt push`'s group kill, a cancelled job) and SIGHUP (a closed session or terminal) raise
    SystemExit so finally blocks remove the worktrees; Python's default for both dies with no cleanup. Only from the
    main thread; a no-op elsewhere. SIGKILL still leaks: sweep() below."""
    for number in (signal.SIGTERM, signal.SIGHUP):
        try:
            signal.signal(number, lambda signo, _frame: (_ for _ in ()).throw(SystemExit(128 + signo)))
        except ValueError:
            return


def sweep(prefix: str, repo: Path | str | None = None, grace_seconds: float = 600.0,
          stale_seconds: float = STALE_SECONDS) -> int:
    """Remove PREFIX* holders whose owner process is gone (and, with no .owner-pid, older than grace_seconds), in the
    scratch root and in the temp folder; then `git worktree prune`. A holder whose owner is alive stays unless it is
    older than stale_seconds and that pid is not a python process of ours (pid reuse)."""
    roots = {scratch_root(repo), Path(tempfile.gettempdir())}
    removed = 0
    for root in roots:
        try:
            entries = [p for p in root.iterdir() if p.name.startswith(prefix) and p.is_dir() and not p.is_symlink()]
        except OSError:
            continue
        for holder in entries:
            try:
                owner = int((holder / ".owner-pid").read_text().strip())
                try:
                    os.kill(owner, 0)
                    dead = False
                except ProcessLookupError:
                    dead = True
                except OSError:
                    dead = False
            except (OSError, ValueError):
                try:
                    dead = time.time() - holder.stat().st_mtime > grace_seconds
                except OSError:
                    continue
            if dead:
                shutil.rmtree(holder, ignore_errors=True)
                removed += 1
    if removed:
        subprocess.run(["git", "-C", str(repo or Path.cwd()), "worktree", "prune"], capture_output=True, check=False)
    return removed
