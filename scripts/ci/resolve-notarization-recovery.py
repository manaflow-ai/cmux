#!/usr/bin/env python3
"""Validate and resolve one downloaded nightly notarization recovery artifact."""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import posixpath
import re
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
from typing import Any, Mapping

_SCRIPT_DIR = str(Path(__file__).resolve().parent)
if _SCRIPT_DIR not in sys.path:
    sys.path.insert(0, _SCRIPT_DIR)
try:
    from ci_process_tree import terminate as _terminate_proc
except ImportError:
    def _terminate_proc(proc: subprocess.Popen) -> None:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except OSError:
            try:
                proc.kill()
            except OSError:
                pass
        try:
            proc.wait(timeout=5)
        except (OSError, subprocess.SubprocessError):
            pass

_DEFAULT_TARFILE_OPEN = tarfile.open


CHANNELS = {
    "nightly": {"prefix": "cmux-nightly-macos", "release_tag": "nightly", "app": "cmux NIGHTLY.app"},
    "rc": {"prefix": "cmux-rc-macos", "release_tag": "rc", "app": "cmux RC.app"},
}
VARIANTS = {"arm64", "x86_64", "universal"}
HEX_SHA256 = re.compile(r"[0-9a-fA-F]{64}\Z")
SHA = re.compile(r"[0-9a-fA-F]{40}\Z")
SUBMISSION_ID = re.compile(r"[A-Za-z0-9._-]+\Z")
BUILD = re.compile(r"[0-9]+\Z")


def _required(manifest: Mapping[str, Any], keys: tuple[str, ...]) -> None:
    missing = [key for key in keys if not manifest.get(key)]
    if missing:
        raise ValueError(f"recovery manifest missing: {', '.join(missing)}")


def validate_manifest(
    manifest: Mapping[str, Any],
    source_run_id: str,
    source_head_sha: str,
    channel: str,
    variant: str,
    run_attempt: str | None = None,
    *,
    strict: bool = False,
) -> dict[str, Any]:
    """Validate one exact DMG recovery artifact."""
    if channel not in CHANNELS or variant not in VARIANTS:
        raise ValueError("unsupported recovery channel or variant")
    if not re.fullmatch(r"[0-9]+\Z", str(source_run_id)):
        raise ValueError("invalid recovery source run id")
    if not SHA.fullmatch(str(source_head_sha)):
        raise ValueError("invalid recovery source head SHA")
    manifest = dict(manifest)
    kind = manifest.get("recovery_kind", "dmg")
    if kind != "dmg":
        raise ValueError("unsupported recovery kind")
    common = (
        "source_run_id", "head_sha", "channel", "variant", "release_tag", "dmg_prefix",
        "build", "dmg_path", "app_path", "app_archive_path", "immutable_path", "submission_id",
    )
    _required(manifest, common)
    _required(manifest, ("state_path", "log_path", "dmg_sha256"))
    if str(manifest["source_run_id"]) != str(source_run_id):
        raise ValueError("recovery source run mismatch")
    if str(manifest["head_sha"]).lower() != str(source_head_sha).lower():
        raise ValueError("recovery head SHA mismatch")
    if manifest["channel"] != channel or manifest["variant"] != variant:
        raise ValueError("recovery channel or variant mismatch")
    identity = CHANNELS[channel]
    if manifest["release_tag"] != identity["release_tag"]:
        raise ValueError("recovery release tag does not match channel")
    if manifest["dmg_prefix"] != identity["prefix"]:
        raise ValueError("recovery DMG prefix does not match channel")
    if not BUILD.fullmatch(str(manifest["build"])):
        raise ValueError("invalid recovery build number")
    expected_dmg = f"{identity['prefix']}-{variant}.dmg"
    expected_immutable = f"{identity['prefix']}-{variant}-{manifest['build']}.dmg"
    if Path(str(manifest["dmg_path"])).name != expected_dmg:
        raise ValueError("recovery DMG name does not match channel and variant")
    if Path(str(manifest["immutable_path"])).name != expected_immutable:
        raise ValueError("recovery immutable DMG name does not match build")
    if Path(str(manifest["app_path"])).name != identity["app"]:
        raise ValueError("recovery app name does not match channel")
    app_parts = PurePosixPath(str(manifest["app_path"]))
    if app_parts.parts[:1] != ("cmux-nightly-notarization-recovery-app",):
        raise ValueError("recovery app path is not in the extracted app directory")
    if manifest["app_archive_path"] != "cmux-nightly-notarization-recovery-app.tar.gz":
        raise ValueError("recovery app archive name is not canonical")
    if manifest["state_path"] != f"{expected_dmg}.notarization.state":
        raise ValueError("recovery state path is not canonical")
    if manifest["log_path"] != f"{expected_dmg}.notarization.log":
        raise ValueError("recovery log path is not canonical")
    if not HEX_SHA256.fullmatch(str(manifest["dmg_sha256"])):
        raise ValueError("invalid recovery DMG SHA-256")
    if not SUBMISSION_ID.fullmatch(str(manifest["submission_id"])):
        raise ValueError("invalid recovery submission id")
    short_sha = str(manifest.get("short_sha", ""))
    if not re.fullmatch(r"[0-9a-fA-F]{7}", short_sha) or not str(manifest["head_sha"]).lower().startswith(short_sha.lower()):
        raise ValueError("invalid recovery short SHA")
    expected_schema = 1
    schema = manifest.get("schema")
    if schema is not None and schema != expected_schema:
        raise ValueError("unsupported recovery manifest schema")
    if strict and schema != expected_schema:
        raise ValueError(f"automatic recovery requires manifest schema {expected_schema}")
    if strict and run_attempt is None:
        raise ValueError("automatic recovery requires source run attempt")
    if "source_run_attempt" in manifest:
        if not re.fullmatch(r"[0-9]+\Z", str(manifest["source_run_attempt"])):
            raise ValueError("invalid recovery source run attempt")
        if run_attempt is not None and str(manifest["source_run_attempt"]) != str(run_attempt):
            raise ValueError("recovery run attempt mismatch")
    elif strict:
        raise ValueError("automatic recovery requires source run attempt")
    if "should_publish" in manifest and not isinstance(manifest["should_publish"], bool):
        raise ValueError("invalid recovery should_publish value")
    if strict and manifest.get("should_publish") is not True:
        raise ValueError("automatic recovery requires should_publish=true")
    return manifest

def safe_path(root: Path, value: str, key: str, *, directory: bool = False) -> Path:
    relative = PurePosixPath(value)
    if relative.is_absolute() or ".." in relative.parts:
        raise ValueError(f"unsafe recovery path for {key}")
    path = (root / Path(*relative.parts)).resolve()
    if root not in path.parents:
        raise ValueError(f"recovery path escapes artifact for {key}")
    if directory and not path.is_dir():
        raise ValueError(f"recovery directory is missing for {key}")
    if not directory and not path.is_file():
        raise ValueError(f"recovery file is missing for {key}")
    return path


def _under(path: PurePosixPath, root: PurePosixPath) -> bool:
    return path == root or root in path.parents


def _decompress_binary() -> str | None:
    if os.environ.get("CMUX_DISABLE_PIGZ") == "1":
        return None
    return shutil.which("pigz") or shutil.which("gzip")


def _validate_recovery_member(member: tarfile.TarInfo, app_root: PurePosixPath) -> None:
    rel = PurePosixPath(member.name)
    if rel.is_absolute() or not rel.parts or rel.parts[0] != app_root.name or ".." in rel.parts:
        raise ValueError(f"unsafe recovery archive member: {member.name}")
    if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
        raise ValueError(f"unsupported recovery archive member type: {member.name}")
    if member.issym() or member.islnk():
        base = rel.parent if member.issym() else PurePosixPath()
        target = PurePosixPath(posixpath.normpath(str(base / member.linkname)))
        if target.is_absolute() or not _under(target, app_root):
            raise ValueError(f"unsafe recovery archive link: {member.name}")


def _extract_member_compat(archive: tarfile.TarFile, member: tarfile.TarInfo, dest: Path) -> None:
    try:
        archive.extract(member, dest, filter="data")
    except TypeError:
        archive.extract(member, dest)


def extract_app_archive(root: Path, archive_path: Path, app_relative: str) -> None:
    """Safely extract the signed app, allowing links that stay inside the app."""
    app_rel = PurePosixPath(app_relative)
    app_root = PurePosixPath(app_rel.parts[-1])
    destination = root / Path(*app_rel.parts[:-1])
    destination.mkdir(parents=True, exist_ok=True)
    decompressor = _decompress_binary() if tarfile.open is _DEFAULT_TARFILE_OPEN else None
    if decompressor:
        stage = Path(tempfile.mkdtemp(prefix=".recovery-app-stage-", dir=str(destination)))
        try:
            proc = subprocess.Popen(
                [decompressor, "-dc", str(archive_path)],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
            )
            assert proc.stdout is not None
            count = 0
            try:
                with tarfile.open(fileobj=proc.stdout, mode="r|") as archive:
                    for member in archive:
                        count += 1
                        _validate_recovery_member(member, app_root)
                        _extract_member_compat(archive, member, stage)
            except BaseException:
                _terminate_proc(proc)
                try:
                    proc.stdout.close()
                except OSError:
                    pass
                if proc.stderr:
                    try:
                        proc.stderr.close()
                    except OSError:
                        pass
                raise
            try:
                while proc.stdout.read(65536):
                    pass
            except OSError:
                pass
            finally:
                proc.stdout.close()
            stderr = proc.stderr.read().decode("utf-8", errors="replace").strip() if proc.stderr else ""
            if proc.stderr:
                proc.stderr.close()
            if proc.wait() != 0:
                raise tarfile.ReadError(f"{decompressor} failed: {stderr}")
            if count == 0:
                raise ValueError("recovery app archive is empty")
            staged_app = stage / app_root.name
            if not (staged_app / "Contents").is_dir():
                raise ValueError("recovered app archive did not produce an app bundle")
            final_app = destination / app_root.name
            if final_app.is_dir() and not final_app.is_symlink():
                shutil.rmtree(final_app)
            elif final_app.exists() or final_app.is_symlink():
                final_app.unlink()
            shutil.move(str(staged_app), str(final_app))
        finally:
            shutil.rmtree(stage, ignore_errors=True)
        return

    with tarfile.open(archive_path, "r:gz") as archive:
        members = archive.getmembers()
        if not members:
            raise ValueError("recovery app archive is empty")
        for member in members:
            _validate_recovery_member(member, app_root)
        if {PurePosixPath(member.name).parts[0] for member in members} != {app_root.name}:
            raise ValueError("recovery app archive contains multiple roots")
        try:
            archive.extractall(destination, filter="data")
        except TypeError:
            # Xcode's bundled Python 3.9 lacks tarfile's filter parameter; the
            # member and link checks above provide the same traversal guard.
            archive.extractall(destination)
    app_path = root / Path(*app_rel.parts)
    if not (app_path / "Contents").is_dir():
        raise ValueError("recovered app archive did not produce an app bundle")


def resolve_state(manifest: Mapping[str, Any], manifest_path: Path) -> Path:
    """Bind a saved Apple submission to the validated source manifest."""
    root = manifest_path.parent.resolve()
    state_path = safe_path(root, str(manifest["state_path"]), "state_path")
    state = {}
    for line in state_path.read_text(encoding="utf-8").splitlines():
        key, separator, value = line.partition("=")
        if not separator or not key or key in state:
            raise ValueError("invalid or duplicate notarization state line")
        state[key] = value
    if state.get("submission_id") != manifest["submission_id"]:
        raise ValueError("notarization state does not match recovery manifest")
    if state.get("dmg_sha256", "").lower() != str(manifest["dmg_sha256"]).lower():
        raise ValueError("notarization state does not match recovery manifest")
    # A DMG around the stapled app whose upload failed every retry is
    # recorded as unsubmitted: it can only reach its 6 h fallback.
    unsubmitted = state.get("stapled_app") == "true" and state.get("submission_id") == "unsubmitted"
    if state.get("submit_exit", "0") != "0" and not unsubmitted:
        raise ValueError("notarization submit exited nonzero")
    return state_path


def _sha256_file(path: Path) -> str:
    with path.open("rb") as source:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(source, "sha256").hexdigest()
        digest = hashlib.sha256()
        buf = bytearray(1024 * 1024)
        view = memoryview(buf)
        while True:
            n = source.readinto(buf)
            if not n:
                break
            digest.update(view[:n])
        return digest.hexdigest()


def resolve_files(manifest: Mapping[str, Any], manifest_path: Path, *, extract_app: bool = False) -> dict[str, Path | str]:
    root = manifest_path.parent.resolve()
    kind = manifest.get("recovery_kind", "dmg")
    files = {key: safe_path(root, str(manifest[key]), key) for key in ("state_path", "dmg_path", "log_path", "app_archive_path")}
    if extract_app:
        with ThreadPoolExecutor(max_workers=3) as pool:
            f_extract = pool.submit(extract_app_archive, root, files["app_archive_path"], str(manifest["app_path"]))
            f_sha = pool.submit(_sha256_file, files["dmg_path"])
            f_state = pool.submit(resolve_state, manifest, manifest_path)
            f_extract.result()
            dmg_sha = f_sha.result()
            state_err = None
            try:
                f_state.result()
            except Exception as err:  # noqa: BLE001
                state_err = err
        app = safe_path(root, str(manifest["app_path"]), "app_path", directory=True)
        if not (app / "Contents").is_dir():
            raise ValueError("recovery app is not a bundle")
        if dmg_sha.lower() != str(manifest["dmg_sha256"]).lower():
            raise ValueError("recovery DMG SHA-256 mismatch")
        if state_err is not None:
            raise state_err
    else:
        app = safe_path(root, str(manifest["app_path"]), "app_path", directory=True)
        if not (app / "Contents").is_dir():
            raise ValueError("recovery app is not a bundle")
        if _sha256_file(files["dmg_path"]).lower() != str(manifest["dmg_sha256"]).lower():
            raise ValueError("recovery DMG SHA-256 mismatch")
        resolve_state(manifest, manifest_path)
    return {
        "RECOVERY_KIND": kind, "STATE_FILE": files["state_path"], "DMG_RELEASE": files["dmg_path"],
        "EVIDENCE_FILE": files["log_path"], "APP_PATH": app,
        "IMMUTABLE_NAME": Path(str(manifest["immutable_path"])).name,
        "ALIAS_NAME": f"{manifest['dmg_prefix']}-{manifest['variant']}.dmg",
        "DMG_PREFIX": manifest["dmg_prefix"], "RELEASE_TAG": manifest["release_tag"],
        "BUILD": manifest["build"],
    }

def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("manifest", type=Path)
    parser.add_argument("source_run_id")
    parser.add_argument("source_head_sha")
    parser.add_argument("channel", choices=tuple(CHANNELS))
    parser.add_argument("variant", choices=tuple(VARIANTS))
    parser.add_argument(
        "--source-run-attempt", "--run-attempt", dest="run_attempt",
        help="exact GitHub Actions run attempt that created the recovery artifact",
    )
    parser.add_argument(
        "--metadata-only", action="store_true",
        help="validate manifest and saved state for polling without reading DMG or app bytes",
    )
    parser.add_argument("--strict", action="store_true")
    parser.add_argument(
        "--published", action="store_true",
        help="require strict current-schema metadata marked for publication",
    )
    parser.add_argument("--extract-app", action="store_true")
    args = parser.parse_args()
    if args.metadata_only and args.extract_app:
        parser.error("--metadata-only cannot extract the app")
    manifest_path = args.manifest.resolve()
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    strict = args.strict or args.published
    if args.published and manifest.get("should_publish") is not True:
        raise ValueError("published recovery requires should_publish=true")
    validated = validate_manifest(
        manifest,
        args.source_run_id,
        args.source_head_sha,
        args.channel,
        args.variant,
        args.run_attempt,
        strict=strict,
    )
    if args.metadata_only:
        state_path = resolve_state(validated, manifest_path)
        for key in ("source_run_id", "source_run_attempt", "head_sha", "channel", "variant", "release_tag", "dmg_prefix", "build", "should_publish"):
            if key in validated:
                print(f"{key}={validated[key]}")
        print(f"RECOVERY_KIND={validated.get('recovery_kind', 'dmg')}")
        print(f"STATE_FILE={state_path}")
        return 0
    values = resolve_files(validated, manifest_path, extract_app=args.extract_app)
    for key, value in values.items():
        print(f"{key}={value}")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (OSError, ValueError, json.JSONDecodeError, tarfile.TarError) as error:
        raise SystemExit(str(error))
