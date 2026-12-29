#!/usr/bin/env python3
"""Hand the cmux-next web bundles and third-party notices from Linux to the Mac build.

  nightly_inputs.py pack-web DIR --source-key KEY    (Linux, after build-web-bundles.sh --force)
  nightly_inputs.py install-web DIR                  (Mac, before xcodebuild)
  nightly_inputs.py pack-notices DIR [--notices F]   (Linux, after generate-third-party-notices.sh; F: a file outside the checkout)
  nightly_inputs.py install-notices DIR              (Mac, after xcodebuild)
  nightly_inputs.py bundle-notices APP               (Mac: put THIRD_PARTY_LICENSES.md into APP)

nightly.yml's build-nightly-inputs job builds both on Linux beside
build-nightly-app, from the commit `decide` checked out, with the same commands
the Mac ran. Neither depends on the build host: the bundles are JavaScript built
by bun and node (cmux-next.yml's DEV builds already ship bundles built on Linux)
and the notices come from `cargo tree --target <apple triple>` and Cargo.lock.

The Mac never waits for them. An install that finds no hand-off, or one that
does not match this checkout, exits 3 and the step builds here as before:
  - web bundles: the tar's sha256, and the source key (web-bundle-key.py
    --source, every input the bundles are built from) equal to this checkout's.
  - notices: the file's sha256, and the commit it was generated at equal to this
    checkout's HEAD (the notices link first-party sources at that commit).
Any other exit status is an error.

The notices reach the app after xcodebuild: the Release build copies the
committed THIRD_PARTY_LICENSES.md, and bundle-notices replaces exactly that
copy (Contents/Resources/THIRD_PARTY_LICENSES.md, which must still equal the
committed file) with this tree's notices, as the build copied them before.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
# Every path build-web-bundles.sh --from requires (its PANE, PAGES, ACTIVITY,
# APP, the palette ranker and the inspector page). The inspector page stays
# committed, but --from compares the handed-off copy with it (#25755), so a
# hand-off without it is refused and every nightly-next built the bundles again.
WEB_OUTPUTS = (
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane",
    "Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages",
    "Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity",
    "Resources/markdown-viewer/webviews-app",
    "Native/OptChat/optchat-chief/inspector/index.html",
)
WEB_TAR, WEB_RECORD = "web-bundles.tar", "web-bundles.json"
NOTICES, NOTICES_RECORD = "THIRD_PARTY_LICENSES.md", "notices.json"
APP_NOTICES = "Contents/Resources/THIRD_PARTY_LICENSES.md"
NOT_USABLE = 3


class NotUsable(Exception):
    pass


class _HashingWriter:
    def __init__(self, target) -> None:
        self._target = target
        self._digest = hashlib.sha256()
        self.size = 0

    def write(self, data: bytes) -> int:
        written = self._target.write(data)
        if written:
            self._digest.update(memoryview(data)[:written])
            self.size += written
        return written

    def flush(self) -> None:
        self._target.flush()

    def tell(self) -> int:
        return self.size

    def hexdigest(self) -> str:
        return self._digest.hexdigest()


def sha256(path: Path) -> str:
    with path.open("rb") as handle:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(handle, "sha256").hexdigest()
        digest = hashlib.sha256()
        for block in iter(lambda: handle.read(1 << 20), b""):
            digest.update(block)
        return digest.hexdigest()


def _copy_and_sha256(src: Path, dst: Path) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    with src.open("rb") as inp, dst.open("wb") as out:
        for block in iter(lambda: inp.read(1 << 20), b""):
            out.write(block)
            digest.update(block)
            size += len(block)
    return digest.hexdigest(), size


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], check=True, capture_output=True, text=True).stdout.strip()


def head() -> str:
    return git("rev-parse", "HEAD")


def write_record(path: Path, record: dict) -> None:
    path.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")


def read_record(directory: Path, name: str, payload: str) -> dict:
    record_path, payload_path = directory / name, directory / payload
    if not record_path.is_file() or not payload_path.is_file():
        raise NotUsable(f"no hand-off in {directory}")
    record = json.loads(record_path.read_text())
    if sha256(payload_path) != record.get("sha256"):
        raise NotUsable(f"{payload} does not match the sha256 its record names")
    return record


def pack_web(out: Path, source_key: str) -> None:
    out.mkdir(parents=True, exist_ok=True)
    for relative in WEB_OUTPUTS:
        if not (ROOT / relative).exists():
            raise SystemExit(f"error: the web bundle build left no {relative}")
    with ThreadPoolExecutor(max_workers=1) as pool:
        head_fut = pool.submit(head)
        with (out / WEB_TAR).open("wb") as raw_out:
            writer = _HashingWriter(raw_out)
            with tarfile.open(fileobj=writer, mode="w|", format=tarfile.PAX_FORMAT) as archive:
                for relative in WEB_OUTPUTS:
                    archive.add(ROOT / relative, arcname=relative)
        commit = head_fut.result()
    write_record(out / WEB_RECORD, {"commit": commit, "source_key": source_key, "sha256": writer.hexdigest()})
    print(f"packed the web bundles of source key {source_key[:12]} ({writer.size} bytes)")


def safe_members(archive: tarfile.TarFile):
    for member in archive.getmembers():
        name = member.name
        inside = any(name == output or name.startswith(output + "/") for output in WEB_OUTPUTS)
        if name.startswith("/") or ".." in Path(name).parts or not inside:
            raise NotUsable(f"refusing archive member {name!r}")
        if not (member.isfile() or member.isdir()):
            raise NotUsable(f"refusing archive member {name!r}: not a file or directory")
        yield member


def install_web(directory: Path) -> None:
    if not (directory / WEB_RECORD).is_file() or not (directory / WEB_TAR).is_file():
        raise NotUsable(f"no hand-off in {directory}")
    def _source_key() -> str:
        return subprocess.run(
            [sys.executable, str(ROOT / "scripts/cmux-next/web-bundle-key.py"), str(ROOT), "--source"],
            check=True,
            capture_output=True,
            text=True,
        ).stdout.strip()
    with ThreadPoolExecutor(max_workers=2) as pool:
        rec_fut = pool.submit(read_record, directory, WEB_RECORD, WEB_TAR)
        key_fut = pool.submit(_source_key)
        record = rec_fut.result()
        here = key_fut.result()
    if record.get("source_key") != here:
        raise NotUsable(f"built for source key {str(record.get('source_key'))[:12]} (commit "
                        f"{str(record.get('commit'))[:11]}), this checkout is {here[:12]}")
    with tempfile.TemporaryDirectory(prefix="nightly-web-bundles-") as staged:
        with tarfile.open(directory / WEB_TAR) as archive:
            archive.extractall(staged, members=list(safe_members(archive)))
        subprocess.run([str(ROOT / "scripts/cmux-next/build-web-bundles.sh"), "--from", staged], check=True)
    print(f"installed the web bundles built by build-nightly-inputs at {str(record.get('commit'))[:11]} (source key {here[:12]})")


def pack_notices(out: Path, source: Path | None = None) -> None:
    out.mkdir(parents=True, exist_ok=True)
    with ThreadPoolExecutor(max_workers=1) as pool:
        head_fut = pool.submit(head)
        digest, size = _copy_and_sha256(source or ROOT / NOTICES, out / NOTICES)
        commit = head_fut.result()
    write_record(out / NOTICES_RECORD, {"commit": commit, "sha256": digest})
    print(f"packed THIRD_PARTY_LICENSES.md ({size} bytes)")


def install_notices(directory: Path) -> None:
    if not (directory / NOTICES_RECORD).is_file() or not (directory / NOTICES).is_file():
        raise NotUsable(f"no hand-off in {directory}")
    with ThreadPoolExecutor(max_workers=2) as pool:
        rec_fut = pool.submit(read_record, directory, NOTICES_RECORD, NOTICES)
        head_fut = pool.submit(head)
        record = rec_fut.result()
        commit = head_fut.result()
    if record.get("commit") != commit:
        raise NotUsable(f"generated at {str(record.get('commit'))[:11]}, this checkout is {commit[:11]}")
    shutil.copyfile(directory / NOTICES, ROOT / NOTICES)
    print(f"took the handed-off THIRD_PARTY_LICENSES.md (build-nightly-inputs, or nightly-next-one in the background) at {commit[:11]}")


def bundle_notices(app: Path) -> None:
    bundled = app / APP_NOTICES
    if not bundled.is_file():
        raise SystemExit(f"error: {bundled} is missing: the Release build did not copy {NOTICES}")
    with ThreadPoolExecutor(max_workers=2) as pool:
        committed_fut = pool.submit(
            lambda: subprocess.run(
                ["git", "-C", str(ROOT), "show", f"HEAD:{NOTICES}"],
                check=True,
                capture_output=True,
            ).stdout
        )
        bundled_bytes = bundled.read_bytes()
        committed = committed_fut.result()
    if bundled_bytes != committed:
        raise SystemExit(f"error: {bundled} is not the committed {NOTICES} the Release build copies; refusing to replace it")
    digest, size = _copy_and_sha256(ROOT / NOTICES, bundled)
    os.chmod(bundled, 0o644)
    print(f"bundled this tree's {NOTICES} ({size} bytes, sha256 {digest[:12]})")


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    pack = commands.add_parser("pack-web")
    pack.add_argument("dir", type=Path)
    pack.add_argument("--source-key", required=True)
    for name in ("install-web", "install-notices"):
        commands.add_parser(name).add_argument("dir", type=Path)
    pack_notices_parser = commands.add_parser("pack-notices")
    pack_notices_parser.add_argument("dir", type=Path)
    # nightly-next-one's background run generates outside the checkout (app-third-party-notices.sh generate).
    pack_notices_parser.add_argument("--notices", type=Path, help="pack this file instead of the checkout's")
    commands.add_parser("bundle-notices").add_argument("app", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.command == "pack-web":
            pack_web(args.dir, args.source_key)
        elif args.command == "install-web":
            install_web(args.dir)
        elif args.command == "pack-notices":
            pack_notices(args.dir, args.notices)
        elif args.command == "install-notices":
            install_notices(args.dir)
        else:
            bundle_notices(args.app)
    except NotUsable as reason:
        print(f"the build-nightly-inputs hand-off is not usable here: {reason}")
        return NOT_USABLE
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
