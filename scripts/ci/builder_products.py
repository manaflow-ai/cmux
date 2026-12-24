#!/usr/bin/env python3
"""Keep completed Nightly products and DEV archives on their builder.

An exact kept.txt receipt starts the 24 h grace period. Under pressure even
the last few builds may go after grace, oldest first, only until healthy.
"""
from __future__ import annotations

from contextlib import contextmanager
from datetime import datetime, timezone
import errno
import fcntl
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import time

STAMP = "%Y-%m-%dT%H:%M:%SZ"
ENTRY = re.compile(r"([0-9]+)-([0-9]+)-([A-Za-z0-9_-]+)")
RECEIPT = re.compile(
    r"run=([0-9]+) attempt=([0-9]+) job=([A-Za-z0-9_-]+) build_sha=[0-9a-f]{40} build=[0-9]+ kept=(\S+)\n?"
)
DEV_JOBS = {"cmux-scheme-compile", "dev-landing-compile", "dev-release-fleet"}
FULL = 3


def keep_root() -> Path:
    return Path(os.environ.get("CMUX_NIGHTLY_KEEP_DIR") or Path.home() / ".cmux-nightly-kept")


def owned(path: Path, kind) -> bool:
    info = path.lstat()
    return kind(info.st_mode) and info.st_uid == os.geteuid()


@contextmanager
def locked(root: Path):
    if not owned(root, stat.S_ISDIR):
        raise ValueError(f"unsafe retention root {root}")
    fd = os.open(root / ".retention.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise ValueError("invalid retention lock")
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        yield
    finally:
        os.close(fd)


def inventory(root: Path):
    entries = []
    try:
        with os.scandir(root) as it:
            for entry in it:
                name = ENTRY.fullmatch(entry.name)
                if not name:
                    continue
                path = Path(entry.path)
                try:
                    receipt = path / "kept.txt"
                    if not owned(path, stat.S_ISDIR) or not owned(receipt, stat.S_ISREG):
                        continue
                    with receipt.open(encoding="ascii") as stream:
                        record = RECEIPT.fullmatch(stream.read(512))
                    if not record or record.groups()[:3] != name.groups():
                        continue
                    kept = datetime.strptime(record[4], STAMP).replace(tzinfo=timezone.utc)
                    entries.append((kept.timestamp(), path, name[3] in DEV_JOBS))
                except (ValueError, OSError):
                    continue  # incomplete, unsafe or unrecognized
    except OSError:
        return []
    return sorted(entries)


def reap(root: Path, pressure=None, protect: Path | None = None) -> bool:
    """Under the caller's lock reclaim expired products. Return whether pressure persists."""
    entries = inventory(root)
    if pressure is None:
        count = int(os.environ.get("CMUX_NIGHTLY_KEEP_RUNS") or 3)
        if count < 0:
            raise ValueError("negative product retention count")
        if count:
            nightly = [path for _, path, dev in entries if not dev]
            development = [path for _, path, dev in entries if dev]
            reserved = set(nightly[-count:] + development[-count:])
            entries = [row for row in entries if row[1] not in reserved]
    cutoff = time.time() - 24 * 3600
    for kept, path, _ in entries:
        if kept > cutoff:
            break
        if path == protect:
            continue
        try:
            # Keep modes on shared file inodes intact. Never follow product symlinks.
            stack = [os.fspath(path)]
            while stack:
                directory = stack.pop()
                mode = os.lstat(directory).st_mode
                if stat.S_ISDIR(mode) and not mode & stat.S_IWUSR:
                    os.chmod(directory, mode | stat.S_IWUSR)
                with os.scandir(directory) as it:
                    for child in it:
                        if child.is_dir(follow_symlinks=False):
                            stack.append(child.path)
            shutil.rmtree(path)
            print(f"reclaimed expired builder products in {path}")
        except OSError as error:
            print(f"::warning::Could not reclaim {path}: {error}")
        if pressure is not None and not pressure():
            return False
    return pressure is not None


def reclaim_before_cache_drop(volume: Path, pressure):
    """Try expired products on this filesystem before dropping a live CAS."""
    root = keep_root()
    if not root.is_dir() or os.environ.get("CMUX_NIGHTLY_KEEP") == "off":
        return
    try:
        if root.stat().st_dev == volume.stat().st_dev:
            with locked(root):
                reap(root, pressure)
    except (OSError, ValueError) as error:
        print(f"::warning::Skipping builder product reclaim: {error}")


def low_space(root: Path) -> bool:
    floor = int(os.environ.get("CMUX_NIGHTLY_KEEP_MIN_FREE_GB") or 30)
    try:
        output = subprocess.check_output(["df", "-Pk", str(root)], stderr=subprocess.DEVNULL)
        free = output.splitlines()[1].split()[3]
        return free.isdigit() and int(free) < floor * 1048576
    except (IndexError, OSError, subprocess.CalledProcessError):
        return False  # An uncertain disk reading never authorizes a discard.


def move_nightly(dest: Path) -> bool:
    complete = True
    for name in ("signed", "final-dmg", "nightly-out", "tested"):
        source = Path(name)
        if not source.is_symlink() and not source.exists():
            continue
        if (source.is_symlink() or not source.is_dir()
                or subprocess.run(["mv", name, str(dest / name)]).returncode
                or not (dest / name).is_dir() or source.exists() or source.is_symlink()):
            complete = False
            print(f"::warning::Nightly retention could not confirm {name}; leaving any remaining original in the workspace")
    return complete


def keep_dev(archive: Path, dest: Path):
    """Keep the original upload path and avoid a second allocation on the same volume."""
    target = dest / archive.name
    try:
        os.link(archive, target, follow_symlinks=False)
    except OSError as error:
        # A runner's scratch may live on a separate image. Charge the copy against the floor.
        if error.errno != errno.EXDEV:
            raise
        floor = int(os.environ.get("CMUX_NIGHTLY_KEEP_MIN_FREE_GB") or 30) * 2**30
        if shutil.disk_usage(dest).free < floor + archive.stat().st_size:
            raise OSError("insufficient headroom to copy the DEV zip from another volume") from error
        shutil.copyfile(archive, target, follow_symlinks=False)


def retain(archive: Path | None = None, sha: str = "") -> int:
    if os.environ.get("CMUX_NIGHTLY_KEEP") == "off":
        return 0
    run = os.environ["GITHUB_RUN_ID"]
    attempt = os.environ.get("GITHUB_RUN_ATTEMPT") or "1"
    job = os.environ.get("GITHUB_JOB") or "job"
    root = keep_root()
    key = f"{run}-{attempt}-{job}"
    name = ENTRY.fullmatch(key)
    if not name or name.groups() != (run, attempt, job):
        raise ValueError("invalid builder job identity")
    dest = root / key
    if archive:
        expected = ("cmux-next-dev-release.app.zip" if job == "dev-release-fleet"
                    else f"cmux-next-dev-daily-unsigned-{sha}.app.zip")
        if (job not in DEV_JOBS or archive.name != expected
                or not owned(archive, stat.S_ISREG) or not archive.stat().st_size):
            raise ValueError("missing or unsafe DEV product")
        build = run
    else:
        # BUILD_SHA belongs to the source step. Both cleanup jobs run in the build ref checkout.
        sha = os.environ.get("CMUX_NIGHTLY_PRODUCT_SHA") or os.environ.get("BUILD_SHA")
        if not sha:
            sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
        build = os.environ.get("NIGHTLY_BUILD", "")
    if not re.fullmatch(r"[0-9a-f]{40}", sha) or not re.fullmatch(r"[0-9]+", build):
        raise ValueError("missing or invalid build identity")
    record = f"run={run} attempt={attempt} job={job} build_sha={sha} build={build} kept="
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with locked(root):
        pressured = low_space(root)
        if pressured and reap(root, lambda: low_space(root), protect=dest):
            print("not keeping this job's products: still below CMUX_NIGHTLY_KEEP_MIN_FREE_GB")
            return FULL
        dest.mkdir(mode=0o700)
        if archive:
            try:
                keep_dev(archive, dest)
            except OSError:
                (dest / archive.name).unlink(missing_ok=True)
                dest.rmdir()
                raise
        elif not move_nightly(dest):
            return 0
        receipt = dest / ".kept"
        receipt.write_text(record + datetime.now(timezone.utc).strftime(STAMP) + "\n")
        receipt.replace(dest / "kept.txt")
        print(f"kept this job's products in {dest}")
        if not pressured:
            reap(root)
    return 0


if __name__ == "__main__":
    try:
        if sys.argv[1:] == ["nightly"]:
            sys.exit(retain())
        if len(sys.argv) == 4 and sys.argv[1] == "dev":
            sys.exit(retain(Path(sys.argv[2]), sys.argv[3]))
        sys.exit("usage: builder_products.py nightly | dev ARCHIVE SHA")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"::warning::Builder retention incomplete: {error}. Leaving original products in the workspace")
        sys.exit(1)
