#!/usr/bin/env python3
"""Tesseract OCR for the pr-media privacy gate on Linux, where Apple Vision is missing.

The same contract as pr_media_ocr.swift, so scripts/ci/pr_media_privacy.py
takes either as its OCR tool ($PR_MEDIA_PRIVACY_OCR): `pr_media_ocr_tesseract.py
FILE` prints the text recognized in one image, or in one frame per second (plus
the last) of a GIF or video, with an `@@frame N` line before each frame's text.
Identical frames are read once. Exit 2 when nothing could be read, which the
gate holds like a hit.

Each picture is read twice, as a page (`--psm 3`) and as sparse text
(`--psm 11`): UI screenshots mix paragraphs with scattered labels, and each
mode finds lines the other drops. .github/actions/pr-media-publish installs
tesseract and ffmpeg and points the gate here; main's pr-media-privacy.yml
reads the branch again with Vision after the push.
"""

from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

STILLS = frozenset({".png", ".jpg", ".jpeg", ".webp"})
MOVING = frozenset({".gif", ".mp4", ".mov"})
MODES = ("3", "11")
TIMEOUT = float(os.environ.get("PR_MEDIA_OCR_TIMEOUT_SECONDS", "120"))
# A frame that runs past TIMEOUT is read once more with this much longer bound before the whole file is held as
# unreadable: one dense frame of a 13-clip nightly reel on a shared runner outlasted 120 s and failed the reel after
# 31 min of reading (Finish run 46154524454, 2026-11-28: "nightly-next/4614691423701/reel.mp4: read failed").
RETRY_TIMEOUT = float(os.environ.get("PR_MEDIA_OCR_RETRY_TIMEOUT_SECONDS", "600"))
# The tools parse media from a pull request's run, so they get no secret or token
# from the publishing step; one thread each, since frames already run in parallel.
TOOL_ENV = {key: value for key, value in os.environ.items() if key in {"PATH", "HOME", "LANG", "TMPDIR"}}
TOOL_ENV["OMP_THREAD_LIMIT"] = "1"
# Frames read at once. Not os.cpu_count(): a runner slot sees every thread of its host (96-192 on an owned
# elastic Linux runner) while its unit gets a few cores, so that many tesseracts each ran past TIMEOUT and
# RETRY_TIMEOUT, and the nightly reel was held as unreadable after 22 min of reading on every run
# (publish-nightly-reel, runs 47465865523, 47521015337, 47578022882, 2026-12-05: "could not read reel.mp4
# (TimeoutExpired)"). The count is the cores this process may use, its cgroup's CPU quota, and MAX_WORKERS,
# whichever is least; $PR_MEDIA_OCR_WORKERS overrides.
MAX_WORKERS = 8
CGROUP_ROOT = Path("/sys/fs/cgroup")


def usable_cores() -> int:
    """The cores this process may run on: its CPU affinity, or the machine's count without one."""
    try:
        return max(1, len(os.sched_getaffinity(0)))
    except (AttributeError, OSError):
        return max(1, os.cpu_count() or 1)


def cgroup_cpu_limit(root: Path = CGROUP_ROOT, self_cgroup: Path = Path("/proc/self/cgroup")) -> float | None:
    """The tightest cgroup v2 cpu.max quota (in cores) on this process's cgroup or any parent; None without one."""
    try:
        relative = next((line.split("::", 1)[1].strip() for line in self_cgroup.read_text().splitlines()
                         if line.startswith("0::")), "/")
    except OSError:
        relative = "/"
    folder = root / relative.lstrip("/")
    limits = []
    while True:
        try:
            quota, period = (folder / "cpu.max").read_text().split()[:2]
            if quota != "max" and float(period) > 0:
                limits.append(float(quota) / float(period))
        except (OSError, ValueError):
            pass
        if folder == root or root not in folder.parents:
            break
        folder = folder.parent
    return min(limits) if limits else None


def worker_count(env=os.environ) -> int:
    """How many frames to read at once (see MAX_WORKERS)."""
    override = env.get("PR_MEDIA_OCR_WORKERS", "").strip()
    if override:
        return max(1, int(override))
    count = min(usable_cores(), MAX_WORKERS)
    limit = cgroup_cpu_limit()
    if limit is not None:
        count = min(count, max(1, int(limit)))
    return max(1, count)


def fail(message: str) -> int:
    print(f"pr-media-ocr: {message}", file=sys.stderr)
    return 2


_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")


def _sha256_file(path: Path) -> str:
    if _HAS_FILE_DIGEST:
        with path.open("rb") as handle:
            return hashlib.file_digest(handle, "sha256").hexdigest()
    h = hashlib.sha256()
    buf = bytearray(256 << 10)
    view = memoryview(buf)
    with path.open("rb") as handle:
        while True:
            n = handle.readinto(buf)
            if not n:
                break
            h.update(view[:n])
    return h.hexdigest()


def read_picture(path: Path, *, parallel_modes: bool = False) -> list[str]:
    """Lines tesseract reads in one picture, both modes, in first-seen order."""
    # On stdin: Leptonica rewrites a /tmp path to its own temp folder and then misses the file.
    data = path.read_bytes()

    def _run_mode(mode: str) -> list[str]:
        try:
            done = run_bounded(["tesseract", "stdin", "stdout", "--psm", mode], input=data,
                               capture_output=True, timeout=TIMEOUT, env=TOOL_ENV)
        except subprocess.TimeoutExpired:
            print(f"pr-media-ocr: {path.name} --psm {mode} ran past {TIMEOUT:g} s; reading it again with "
                  f"{RETRY_TIMEOUT:g} s", file=sys.stderr, flush=True)
            done = run_bounded(["tesseract", "stdin", "stdout", "--psm", mode], input=data,
                               capture_output=True, timeout=RETRY_TIMEOUT, env=TOOL_ENV)
        if done.returncode != 0:
            raise RuntimeError(f"tesseract exited {done.returncode}")
        text = done.stdout.decode("utf-8", errors="replace")
        return [line.strip() for line in text.splitlines() if line.strip()]

    if parallel_modes and len(MODES) > 1:
        with ThreadPoolExecutor(max_workers=len(MODES)) as pool:
            batches = [fut.result() for fut in [pool.submit(_run_mode, mode) for mode in MODES]]
    else:
        batches = [_run_mode(mode) for mode in MODES]
    lines: list[str] = []
    for batch in batches:
        lines.extend(batch)
    return list(dict.fromkeys(lines))


def frames(media: Path, into: Path) -> list[Path]:
    """One PNG per second plus the last frame, identical frames dropped."""
    run = ["ffmpeg", "-nostdin", "-v", "error", "-y"]
    with ThreadPoolExecutor(max_workers=2) as pool:
        fps_fut = pool.submit(
            run_bounded, [*run, "-i", str(media), "-vf", "fps=1", str(into / "%05d.png")],
            check=True, capture_output=True, timeout=600, env=TOOL_ENV,
        )
        # The last frame: -update keeps overwriting one file, so it ends as the final frame.
        last_fut = pool.submit(
            run_bounded, [*run, "-i", str(media), "-update", "1", str(into / "last.png")],
            capture_output=True, timeout=600, env=TOOL_ENV,
        )
        fps_fut.result()
        last_fut.result()
    ordered = sorted(into.glob("*.png"), key=lambda path: (path.stem == "last", path.name))
    if len(ordered) > 1:
        with ThreadPoolExecutor(max_workers=min(worker_count(), len(ordered))) as pool:
            digests = list(pool.map(_sha256_file, ordered))
    else:
        digests = [_sha256_file(path) for path in ordered]
    seen: set[str] = set()
    distinct = []
    for path, digest in zip(ordered, digests):
        if digest not in seen:
            seen.add(digest)
            distinct.append(path)
    return distinct


def main(argv: list[str]) -> int:
    if len(argv) != 1:
        return fail("usage: pr_media_ocr_tesseract.py FILE")
    media = Path(argv[0])
    if not media.is_file():
        return fail(f"not a file: {media.name}")
    if not shutil.which("tesseract"):
        return fail("tesseract is not installed")
    suffix = media.suffix.lower()
    try:
        if suffix in STILLS:
            print("\n".join(read_picture(media, parallel_modes=worker_count() > 1)))
            return 0
        if suffix not in MOVING:
            return fail(f"not an image or video: {media.name}")
        if not shutil.which("ffmpeg"):
            return fail("ffmpeg is not installed")
        with tempfile.TemporaryDirectory(prefix="pr-media-ocr-") as scratch:
            pictures = frames(media, Path(scratch))
            if not pictures:
                return fail(f"no readable frames in {media.name}")
            with ThreadPoolExecutor(max_workers=worker_count()) as pool:
                for index, lines in enumerate(pool.map(read_picture, pictures)):
                    print(f"@@frame {index}")
                    if lines:
                        print("\n".join(lines))
        return 0
    except (OSError, RuntimeError, ValueError, subprocess.SubprocessError) as error:
        return fail(f"could not read {media.name} ({type(error).__name__})")


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
