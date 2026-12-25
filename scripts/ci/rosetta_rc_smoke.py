#!/usr/bin/env python3
"""Opt-in GUI check of the signed thin Intel RC from Actions run 49401538246.

In an isolated cmux Apple-silicon GUI job, download the unmodified artifact ZIP
with actions:read, then run the check in a separate step without the token:

    gh api repos/manaflow-ai/cmux/actions/artifacts/16837011487/zip > "$RUNNER_TEMP/rc.zip"
    python3 -I scripts/ci/rosetta_rc_smoke.py "$RUNNER_TEMP/rc.zip" --out "$RUNNER_TEMP/rosetta"

Use a new output directory. Exit 0 for a translated pass, 1 for a failed
check, 3 for unavailable infrastructure. No publication job consumes this.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import subprocess
import sys
import tempfile
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import fresh_home_launch_smoke as smoke  # noqa: E402

ZIP_SHA = "2204113f6d79d2ef1d290fcf36aa9b3c341ef4240c527c0833353f4db7bade06"
DMG = "cmux-rc-macos-x86_64-4940153824601.dmg"
DMG_SHA = "1d35f4d432cd7a9b7b16683ac12ace4047d31a83aa2b967250f56f89d035af9e"


def verify(path: Path, expected: str) -> None:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != expected:
        raise ValueError(f"{path.name} SHA-256 mismatch")


def preflight() -> None:
    if (os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("GITHUB_REPOSITORY") != "manaflow-ai/cmux"
            or sys.platform != "darwin" or platform.machine() != "arm64"):
        raise smoke.CannotRun("requires a cmux Apple-silicon Actions runner")
    if smoke.signing_keychains_present():
        raise smoke.CannotRun("signing keychain present")
    if problem := smoke.gui_session_problem():
        raise smoke.CannotRun(problem)
    probe = subprocess.run(["/usr/bin/arch", "-x86_64", "/usr/sbin/sysctl", "-n", "sysctl.proc_translated"],
                           capture_output=True, text=True, timeout=15)
    if probe.returncode or probe.stdout.strip() != "1":
        raise smoke.CannotRun("Rosetta translation unavailable")


def check(archive: Path, out: Path) -> int:
    preflight()
    verify(archive, ZIP_SHA)
    with tempfile.TemporaryDirectory(prefix="rc-intel-") as directory:
        root = Path(directory)
        with zipfile.ZipFile(archive) as bundle:
            dmg = Path(bundle.extract(DMG, root))
        verify(dmg, DMG_SHA)
        subprocess.run(["/usr/bin/xcrun", "stapler", "validate", dmg], timeout=90, check=True)
        app = smoke.copy_app_from_dmg(dmg, root)
        try:
            bundle_id, executable = smoke.bundle_info(app)
            if bundle_id != "com.cmuxterm.app.rc":
                raise ValueError("unexpected bundle identifier")
            if smoke.live_copies(bundle_id):
                raise smoke.CannotRun("another RC is running")
            subprocess.run(["/usr/sbin/spctl", "-a", "--type", "execute", app], timeout=90, check=True)
            binary = app / "Contents" / "MacOS" / executable
            slices = subprocess.check_output(["/usr/bin/lipo", "-archs", binary], text=True, timeout=15)
            if slices.strip() != "x86_64":
                raise ValueError(f"requires thin x86_64, got {slices.strip()}")
            return smoke.main(["--app", str(app), "--seconds", "30", "--out", str(out)])
        finally:
            smoke.forget_apps(root)


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--preflight", action="store_true", help="check the GUI and translation without a download")
    parser.add_argument("archive", type=Path, nargs="?")
    parser.add_argument("--out", type=Path)
    args = parser.parse_args(argv)
    if args.preflight:
        try:
            preflight()
        except (smoke.CannotRun, OSError, subprocess.TimeoutExpired) as error:
            print(f"Rosetta preflight cannot-run: {error}")
            return smoke.CANNOT_RUN
        return smoke.PASS
    if not args.archive or not args.out:
        parser.error("provide the artifact ZIP and --out")
    args.out.mkdir(parents=True, exist_ok=False)
    receipt = dict(run=49401538246, artifact=16837011487, source="2e97f08bd44510a47e37a779a0c1eab7df57d653",
                   expected_sha256=DMG_SHA, target="x86_64 via Rosetta on arm64")
    try:
        status = check(args.archive, args.out)
    except (smoke.CannotRun, OSError, subprocess.TimeoutExpired) as error:
        status, receipt["reason"] = smoke.CANNOT_RUN, str(error)
    except (ValueError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        status, receipt["reason"] = smoke.FAIL, str(error)
    receipt["verdict"] = {smoke.PASS: "pass", smoke.CANNOT_RUN: "cannot-run"}.get(status, "fail")
    if status == smoke.PASS:
        receipt.update(execution="translated", host_arch="arm64", app_arch="x86_64")
    print(json.dumps(receipt), flush=True)
    (args.out / "rosetta.json").write_text(json.dumps(receipt, indent=2) + "\n")
    return status


if __name__ == "__main__":
    sys.exit(main())
