"""Where the fast-gate scratch worktrees live, and how a killed run's are found again.

ci_receipt.py, cmux_next_fast_gates.py and fast_gate_webviews_checks.py each make a git worktree of the base
(0.5 to 2 GB each: ci-receipt-*, fast-gates-base-*, fast-gate-webviews-base-*). They used to sit in $TMPDIR, which on a
lane VM is a per-session acpmux folder on the small root disk while checkouts are on the big volume, and each run's
sweep only looked in its own session's $TMPDIR: a run killed by SIGKILL, OOM or a timeout left its holder where no
later run (another session) ever looked. On one Linux host, 2026-12-01 04:00-05:00Z: the 96 GB root disk hit 100% twice in an hour.

So the scratch is now under the repo's git common dir (same volume as the checkout, shared by every session using it),
unless CMUX_CI_SCRATCH names a folder; inside GitHub Actions nothing changes ($TMPDIR). The sweep looks in that folder and
in $TMPDIR (holders left by older versions). SIGTERM runs the cleanup (finally blocks) instead of killing the run.

Who is alive is judged by a lock, not a pid. A holder's owner holds an flock on its .owner-lock for the holder's life
(the kernel drops it when the owner dies, however it dies); the sweep removes a holder only if it can take that lock.
A pid cannot be judged across PID namespaces, and Claude Code's sandboxed Bash runs each command in its own (`echo $$`
prints 2 there): os.kill(pid, 0) from one namespace said ProcessLookupError for another's live owner, and the sweep
deleted its worktree mid-gate (2026-12-01: two `git push`es' web lint, crash ratchet, crash-class rules and fixit-lint
red with FileNotFoundError under .../cmux-ci-scratch/ci-receipt-*/merge and `getcwd() failed`). An flock is on the
file's inode, so it holds across namespaces on the one filesystem. Holders made before the lock (only .owner-pid, or
with a .owner-ns that names another namespace or boot) are judged by the pid only when made in the sweeper's own PID
namespace and boot; else they stay until older than STALE_SECONDS.
"""
from __future__ import annotations

import errno
import fcntl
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
OWNER_PID = ".owner-pid"
OWNER_LOCK = ".owner-lock"
OWNER_NS = ".owner-ns"

# The owner's lock descriptors, held open for the process's life (closing one would release its holder's lock).
_HELD: dict[str, int] = {}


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


def namespace_id() -> str:
    """This process's PID namespace and boot ("pid:[4026531836] <boot id>"); a pid means something only within both."""
    try:
        ns = os.readlink("/proc/self/ns/pid")
    except OSError:
        ns = "?"
    try:
        boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()
    except OSError:
        boot = "?"
    return f"{ns} {boot}"


def claim(holder: Path | str) -> Path:
    """Make this process HOLDER's owner: an flock on HOLDER/.owner-lock held until the process exits (the lock is
    taken on a temp name and then renamed in, so a sweep never sees an unlocked .owner-lock of a live owner), and
    .owner-pid / .owner-ns for holders judged by older sweeps and for people reading the folder."""
    holder = Path(holder)
    pending = holder / f"{OWNER_LOCK}.{os.getpid()}"
    try:
        fd = os.open(pending, os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o644)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            os.write(fd, f"{os.getpid()} {namespace_id()}\n".encode())
            os.rename(pending, holder / OWNER_LOCK)
        except OSError:
            os.close(fd)
            pending.unlink(missing_ok=True)
        else:
            _HELD[str(holder / OWNER_LOCK)] = fd
    except OSError:
        pass  # no lock on this filesystem: .owner-ns below still keeps a sweep in another namespace off it
    (holder / OWNER_NS).write_text(namespace_id())
    (holder / OWNER_PID).write_text(str(os.getpid()))
    return holder


def make_holder(prefix: str, repo: Path | str | None = None) -> Path:
    """A new PREFIX* folder in the scratch root that names its owner (claim())."""
    return claim(Path(tempfile.mkdtemp(prefix=prefix, dir=scratch_root(repo))))


def owner_gone(holder: Path | str, grace_seconds: float = 600.0, stale_seconds: float = STALE_SECONDS) -> bool:
    """Whether HOLDER's owner is gone, so the holder can be removed. Its .owner-lock is free: gone; held: alive.
    With no lock (holders of older versions): the pid in .owner-pid is believed only if .owner-ns names this
    process's PID namespace and boot (another boot: gone); otherwise it stays until older than stale_seconds. With
    no .owner-pid either (one still being made): gone once older than grace_seconds."""
    holder = Path(holder)
    try:
        fd = os.open(holder / OWNER_LOCK, os.O_RDONLY | os.O_CLOEXEC)
    except OSError:
        fd = None
    if fd is not None:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except OSError as error:
            if error.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
                return False
        finally:
            os.close(fd)
    try:
        age = time.time() - holder.stat().st_mtime
    except OSError:
        return False
    try:
        owner = int((holder / OWNER_PID).read_text().strip())
    except (OSError, ValueError):
        return age > grace_seconds
    try:
        recorded = (holder / OWNER_NS).read_text().strip()
    except OSError:
        recorded = ""
    mine = namespace_id()
    if recorded and recorded.split(" ")[-1] != mine.split(" ")[-1] and "?" not in (recorded + mine):
        return True  # made before this boot: its owner is gone
    if recorded != mine or "?" in mine:
        return age > stale_seconds  # another PID namespace (or unknown): its pid means nothing here
    try:
        os.kill(owner, 0)
    except ProcessLookupError:
        return True
    except OSError:
        return False
    return False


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
    """Remove PREFIX* holders whose owner is gone (owner_gone()), in the scratch root and in the temp folder; then
    `git worktree prune`."""
    roots = {scratch_root(repo), Path(tempfile.gettempdir())}
    removed = 0
    for root in roots:
        try:
            entries = [p for p in root.iterdir() if p.name.startswith(prefix) and p.is_dir() and not p.is_symlink()]
        except OSError:
            continue
        for holder in entries:
            if owner_gone(holder, grace_seconds, stale_seconds):
                shutil.rmtree(holder, ignore_errors=True)
                removed += 1
    if removed:
        subprocess.run(["git", "-C", str(repo or Path.cwd()), "worktree", "prune"], capture_output=True, check=False)
    return removed
