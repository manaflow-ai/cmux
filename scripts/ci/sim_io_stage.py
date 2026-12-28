"""Stage `xcrun simctl io` outputs on the macOS boot volume when the target sits off-boot.

CoreSimulatorService runs outside the step shell and macOS TCC
(SystemPolicyRemovableVolumes) can deny it writes onto external/ephemeral
volumes mounted under /Volumes/* with EPERM (NSCocoaErrorDomain 513). Staging
the capture under CMUX_CI_SIM_SET_ROOT (or /tmp on the boot volume) and moving
it as the step user avoids the deny while keeping outputs in the caller's path.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile


def _boot_devs() -> set[int]:
    devs: set[int] = set()
    for root in ("/", "/System/Volumes/Data"):
        try:
            devs.add(os.stat(root).st_dev)
        except OSError:
            pass
    return devs


def path_on_boot_volume(path: str | os.PathLike[str]) -> bool:
    """Return True when path resolves onto the macOS boot/Data volume (or on non-macOS)."""
    if sys.platform != "darwin":
        return True
    boot = _boot_devs()
    if not boot:
        return True
    p = os.path.abspath(os.fspath(path) or ".")
    while p and not os.path.exists(p):
        parent = os.path.dirname(p)
        if parent == p:
            break
        p = parent
    try:
        return os.stat(p).st_dev in boot
    except OSError:
        return False


def sim_io_root() -> str:
    """Return a boot-volume directory suitable for staging simctl io outputs."""
    for cand in (os.environ.get("CMUX_CI_SIM_SET_ROOT") or "", os.environ.get("TMPDIR") or "", "/tmp"):
        cand = cand.strip()
        if cand and path_on_boot_volume(cand):
            return cand
    return "/tmp"


def screenshot(simctl, udid: str, dest: str | os.PathLike[str], extra=(), *, run_fn=None):
    """Run `simctl io UDID screenshot`, staging on the boot volume when dest is off-boot."""
    if run_fn is None:
        run_fn = lambda cmd: subprocess.run(cmd, capture_output=True)
    dest_str = os.fspath(dest)
    dest_dir = os.path.dirname(dest_str) or "."
    if path_on_boot_volume(dest_dir):
        return run_fn(list(simctl) + ["io", udid, "screenshot", *extra, dest_str])
    root = sim_io_root()
    os.makedirs(root, exist_ok=True)
    stage_dir = tempfile.mkdtemp(prefix="cmux-sim-io-", dir=root)
    _, ext = os.path.splitext(os.path.basename(dest_str))
    stage = os.path.join(stage_dir, f"capture{ext}")
    try:
        res = run_fn(list(simctl) + ["io", udid, "screenshot", *extra, stage])
        if os.path.isfile(stage):
            os.makedirs(dest_dir, exist_ok=True)
            shutil.move(stage, dest_str)
        return res
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)


def record_start(simctl, udid: str, dest: str | os.PathLike[str], extra=(), **popen_kwargs):
    """Start `simctl io UDID recordVideo`, staging on the boot volume when dest is off-boot."""
    dest_str = os.fspath(dest)
    dest_dir = os.path.dirname(dest_str) or "."
    if path_on_boot_volume(dest_dir):
        rec = subprocess.Popen(list(simctl) + ["io", udid, "recordVideo", *extra, dest_str], **popen_kwargs)
        return rec, None, dest_str
    root = sim_io_root()
    os.makedirs(root, exist_ok=True)
    stage_dir = tempfile.mkdtemp(prefix="cmux-sim-rec-", dir=root)
    stage = os.path.join(stage_dir, os.path.basename(dest_str) or "recording.mp4")
    rec = subprocess.Popen(list(simctl) + ["io", udid, "recordVideo", *extra, stage], **popen_kwargs)
    return rec, stage_dir, stage


def record_finish(dest: str | os.PathLike[str], stage_dir: str | None, stage_path: str | None) -> None:
    """Move a staged recordVideo output to dest and remove its boot-volume staging directory."""
    if not stage_dir:
        return
    try:
        if stage_path and os.path.isfile(stage_path):
            dest_str = os.fspath(dest)
            os.makedirs(os.path.dirname(dest_str) or ".", exist_ok=True)
            shutil.move(stage_path, dest_str)
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)
