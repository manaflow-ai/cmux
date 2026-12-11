#!/usr/bin/env python3
"""Build npm packages for the cmux TUI launcher and platform binaries."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import shutil
import stat
from pathlib import Path


TARGETS = [
    {
        "rust_target": "aarch64-apple-darwin",
        "package": "cmux-tui-darwin-arm64",
        "os": "darwin",
        "cpu": "arm64",
    },
    {
        "rust_target": "x86_64-apple-darwin",
        "package": "cmux-tui-darwin-x64",
        "os": "darwin",
        "cpu": "x64",
    },
    {
        "rust_target": "x86_64-unknown-linux-musl",
        "package": "cmux-tui-linux-x64",
        "os": "linux",
        "cpu": "x64",
    },
    {
        "rust_target": "aarch64-unknown-linux-musl",
        "package": "cmux-tui-linux-arm64",
        "os": "linux",
        "cpu": "arm64",
    },
    {
        "rust_target": "x86_64-pc-windows-gnu",
        "package": "cmux-tui-win32-x64",
        "os": "win32",
        "cpu": "x64",
        "ext": ".exe",
    },
]

# Every generated package ships the GPL text that the launcher template carries.
LICENSE_SOURCE = Path(__file__).resolve().parents[1] / "npm" / "cmux" / "LICENSE"
# Every platform package ships the third-party notices of its binaries
# (package_notices.py generate: <kind>-<rust target>.md).
NOTICE_FILE = "THIRD_PARTY_LICENSES.md"
# The file name the daemon looks for beside its own executable
# (cmux-tui agent_plugin_config.rs, BUNDLED_SCREEN_DETECTION_FILE).
SCREEN_DETECTION_FILE = "cmux-agent-screen-detection"


def copy_notice(notices_dir: Path, kind: str, rust_target: str, package_dir: Path) -> None:
    source = notices_dir / f"{kind}-{rust_target}.md"
    if not source.is_file():
        raise SystemExit(f"missing third-party notice {source} (package_notices.py generate)")
    shutil.copyfile(source, package_dir / NOTICE_FILE)

RELAY_TARGETS = [
    {**target, "package": target["package"].replace("cmux-tui", "cmux-relay")}
    for target in TARGETS
]

# Rust targets that the SSH bootstrap can install on a remote host, matching
# cmux-remote's ssh_artifacts target table.
SSH_TARGETS = (
    "aarch64-unknown-linux-musl",
    "x86_64-unknown-linux-musl",
    "aarch64-apple-darwin",
    "x86_64-apple-darwin",
)
# Next to bin/cmux-tui, where cmux-remote looks for pinned SSH digests.
SSH_MANIFEST = "bin/cmux-tui-ssh/manifest.json"
BUILD_COMMIT_RE = re.compile(r"^[0-9a-f]{40}(?:[0-9a-f]{24})?$")

VERSION_RE = re.compile(
    r"^(?:[0-9]+\.[0-9]+\.[0-9]+(?:-rc\.[0-9]+)?|[0-9]+\.[0-9]+\.[0-9]+-nightly\.[0-9]{8}\.[0-9]+)$"
)


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Generate cmux TUI npm launcher and platform packages."
    )
    parser.add_argument(
        "--binaries-dir",
        required=True,
        type=Path,
        help=(
            "Directory containing cmux-tui-, cmux-tui-hook- and (macOS, Linux) "
            "cmux-tui-agent-screen-detection-<rust-target> binaries, and "
            "(Linux, Windows) cmux-tui-host-<rust-target>."
        ),
    )
    parser.add_argument(
        "--version",
        required=True,
        help=(
            "Package version in X.Y.Z, X.Y.Z-rc.N, or "
            "X.Y.Z-nightly.YYYYMMDD.N form."
        ),
    )
    parser.add_argument(
        "--out",
        required=True,
        type=Path,
        help="Output directory for generated npm package directories.",
    )
    parser.add_argument(
        "--build-commit",
        required=True,
        help=(
            "Commit stamped into the binaries as CMUX_TUI_BUILD_COMMIT. The SSH "
            "bootstrap accepts the pinned digests only for this build."
        ),
    )
    parser.add_argument(
        "--notices-dir",
        required=True,
        type=Path,
        help="package_notices.py generate output: <kind>-<rust target>.md per platform package.",
    )
    parser.add_argument("--include-windows", action="store_true")
    return parser.parse_args()


def write_json(path: Path, data: dict) -> None:
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")


def copy_executable(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    mode = dst.stat().st_mode
    dst.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def recreate_dir(path: Path) -> None:
    if path.exists():
        if not path.is_dir():
            raise SystemExit(f"{path} exists and is not a directory")
        shutil.rmtree(path)
    path.mkdir(parents=True)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as file:
        for chunk in iter(lambda: file.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def ssh_manifest(binaries_dir: Path, build_commit: str) -> dict:
    """Pin the SHA-256 of every remote cmux-tui this release publishes.

    The SSH bootstrap downloads a remote host's binary from npm and refuses it
    unless it matches the digest pinned here, so the package a user already
    runs locally decides which remote bytes are trusted.
    """

    binaries = {}
    for target in SSH_TARGETS:
        path = binaries_dir / f"cmux-tui-{target}"
        if not path.is_file():
            raise SystemExit(f"missing binary: {path}")
        binaries[f"cmux-tui-{target}"] = sha256_file(path)
    return {"commit": build_commit, "binaries": binaries}


def package_platforms(
    binaries_dir: Path,
    version: str,
    out_dir: Path,
    include_windows: bool,
    build_commit: str,
    notices_dir: Path,
) -> None:
    manifest = ssh_manifest(binaries_dir, build_commit)
    targets = TARGETS if include_windows else [t for t in TARGETS if t["os"] != "win32"]
    relay_targets = RELAY_TARGETS if include_windows else [t for t in RELAY_TARGETS if t["os"] != "win32"]
    for target in targets:
        ext = target.get("ext", "")
        src = binaries_dir / f"cmux-tui-{target['rust_target']}{ext}"
        hook_src = binaries_dir / f"cmux-tui-hook-{target['rust_target']}{ext}"
        if not src.is_file():
            raise SystemExit(f"missing binary: {src}")
        if not hook_src.is_file():
            raise SystemExit(f"missing hook binary: {hook_src}")

        # macOS and Linux packages ship the agent screen-detection plugin as
        # bin/cmux-agent-screen-detection, beside bin/cmux-tui: the daemon runs
        # that exact sibling of its own (symlink-resolved) executable by
        # default. The daemon runs no plugin on Windows.
        detector_src = binaries_dir / f"cmux-tui-agent-screen-detection-{target['rust_target']}"
        if target["os"] != "win32" and not detector_src.is_file():
            raise SystemExit(f"missing agent screen-detection binary: {detector_src}")

        package_dir = out_dir / target["package"]
        recreate_dir(package_dir)
        copy_executable(src, package_dir / "bin" / f"cmux-tui{ext}")
        copy_executable(hook_src, package_dir / "bin" / f"cmux-tui-hook{ext}")
        detector_files: list[str] = []
        if target["os"] != "win32":
            copy_executable(detector_src, package_dir / "bin" / SCREEN_DETECTION_FILE)
            detector_files = [f"bin/{SCREEN_DETECTION_FILE}"]
        # The Windows package also ships cmux-tui-host.exe, the small
        # per-terminal host the daemon spawns instead of re-exec'ing the large
        # cmux-tui.exe, so Defender's per-terminal first-child image scan stays
        # cheap (cx-1vlzr). The Linux packages ship bin/cmux-tui-host too: a
        # Linux daemon runs every terminal host from that exact sibling of its
        # own executable, else from its own large binary, which costs every
        # idle terminal its relocated data (host_exe/linux.rs, CMUX-571).
        host_files: list[str] = []
        if target["os"] in ("win32", "linux"):
            host_src = binaries_dir / f"cmux-tui-host-{target['rust_target']}{ext}"
            if not host_src.is_file():
                raise SystemExit(f"missing host binary: {host_src}")
            copy_executable(host_src, package_dir / "bin" / f"cmux-tui-host{ext}")
            host_files = [f"bin/cmux-tui-host{ext}"]
        shutil.copyfile(LICENSE_SOURCE, package_dir / "LICENSE")
        copy_notice(notices_dir, "cmux-tui", target["rust_target"], package_dir)
        manifest_path = package_dir / SSH_MANIFEST
        manifest_path.parent.mkdir(parents=True)
        write_json(manifest_path, manifest)

        write_json(
            package_dir / "package.json",
            {
                "name": target["package"],
                "version": version,
                "description": (
                    "Prebuilt cmux-tui TUI binary for "
                    f"{target['os']}-{target['cpu']}."
                ),
                "repository": {
                    "type": "git",
                    "url": "git+https://github.com/manaflow-ai/cmux.git",
                    "directory": "cmux-tui/dist",
                },
                "license": "GPL-3.0-or-later",
                "os": [target["os"]],
                "cpu": [target["cpu"]],
                "files": [f"bin/cmux-tui{ext}", f"bin/cmux-tui-hook{ext}", *detector_files, *host_files, SSH_MANIFEST, NOTICE_FILE],
            },
        )

    for target in relay_targets:
        ext = target.get("ext", "")
        src = binaries_dir / f"chatmux-relay-{target['rust_target']}{ext}"
        if not src.is_file():
            raise SystemExit(f"missing relay binary: {src}")
        tui_src = binaries_dir / f"cmux-tui-{target['rust_target']}{ext}"
        if not tui_src.is_file():
            raise SystemExit(f"missing cmux-tui runtime for relay: {tui_src}")
        package_dir = out_dir / target["package"]
        recreate_dir(package_dir)
        copy_executable(src, package_dir / "bin" / f"chatmux-relay{ext}")
        # The machine relay must never silently fall back to a shell when its
        # matching cmux-tui runtime is absent. Keep the exact runtime in the
        # platform package. The launcher resolves this bundled binary from the
        # same platform package, so a separate TUI package is not needed.
        copy_executable(tui_src, package_dir / "bin" / f"cmux-tui{ext}")
        shutil.copyfile(LICENSE_SOURCE, package_dir / "LICENSE")
        copy_notice(notices_dir, "relay", target["rust_target"], package_dir)
        write_json(
            package_dir / "package.json",
            {
                "name": target["package"],
                "version": version,
                "description": f"Prebuilt cmux-relay binary for {target['os']}-{target['cpu']}.",
                "repository": {
                    "type": "git",
                    "url": "git+https://github.com/manaflow-ai/cmux.git",
                    "directory": "cmux-tui/dist",
                },
                "license": "GPL-3.0-or-later",
                "os": [target["os"]],
                "cpu": [target["cpu"]],
                "files": [f"bin/chatmux-relay{ext}", f"bin/cmux-tui{ext}", NOTICE_FILE],
            },
        )


def package_launcher(version: str, out_dir: Path, include_windows: bool) -> None:
    source_dir = Path(__file__).resolve().parents[1] / "npm" / "cmux"
    if not source_dir.is_dir():
        raise SystemExit(f"missing launcher template: {source_dir}")

    launcher_dir = out_dir / "cmux"
    recreate_dir(launcher_dir)
    shutil.copytree(source_dir, launcher_dir, dirs_exist_ok=True)

    package_json_path = launcher_dir / "package.json"
    package_json = json.loads(package_json_path.read_text())
    package_json["version"] = version
    targets = TARGETS if include_windows else [t for t in TARGETS if t["os"] != "win32"]
    relay_targets = RELAY_TARGETS if include_windows else [t for t in RELAY_TARGETS if t["os"] != "win32"]
    package_json["optionalDependencies"] = {target["package"]: version for target in targets}
    write_json(package_json_path, package_json)

    launcher_bin = launcher_dir / "bin" / "cmux.js"
    if launcher_bin.exists():
        launcher_bin.chmod(
            launcher_bin.stat().st_mode
            | stat.S_IXUSR
            | stat.S_IXGRP
            | stat.S_IXOTH
        )

    relay_source = Path(__file__).resolve().parents[1] / "npm" / "cmux-relay"
    relay_dir = out_dir / "cmux-relay"
    recreate_dir(relay_dir)
    shutil.copytree(relay_source, relay_dir, dirs_exist_ok=True)
    relay_json_path = relay_dir / "package.json"
    relay_json = json.loads(relay_json_path.read_text())
    relay_json["version"] = version
    relay_json["optionalDependencies"] = {target["package"]: version for target in relay_targets}
    write_json(relay_json_path, relay_json)
    relay_bin = relay_dir / "bin" / "cmux-relay.js"
    if relay_bin.exists():
        relay_bin.chmod(
            relay_bin.stat().st_mode
            | stat.S_IXUSR
            | stat.S_IXGRP
            | stat.S_IXOTH
        )


def publish_modes(package_dir: Path) -> None:
    """Give every packed path the mode npm publishes, whatever the umask.

    npm pack keeps each file's mode. A builder running under umask 027 wrote
    package.json 0640, and the package contract refused it (packed mode 640
    != 644). Directories get 0755, executables 0755, every other file 0644.
    """

    for path in (package_dir, *package_dir.rglob("*")):
        if path.is_symlink():
            continue
        if path.is_dir():
            path.chmod(0o755)
        elif path.is_file():
            path.chmod(0o755 if path.stat().st_mode & stat.S_IXUSR else 0o644)


def main() -> None:
    args = parse_args()
    if not VERSION_RE.fullmatch(args.version):
        raise SystemExit(
            "--version must match X.Y.Z, X.Y.Z-rc.N, or "
            "X.Y.Z-nightly.YYYYMMDD.N"
        )

    if not BUILD_COMMIT_RE.fullmatch(args.build_commit):
        raise SystemExit("--build-commit must be a full lowercase Git commit ID")

    binaries_dir = args.binaries_dir.resolve()
    out_dir = args.out.resolve()
    if not binaries_dir.is_dir():
        raise SystemExit(f"--binaries-dir is not a directory: {binaries_dir}")
    out_dir.mkdir(parents=True, exist_ok=True)

    package_platforms(
        binaries_dir, args.version, out_dir, args.include_windows, args.build_commit,
        args.notices_dir.resolve(),
    )
    package_launcher(args.version, out_dir, args.include_windows)
    targets = TARGETS if args.include_windows else [t for t in TARGETS if t["os"] != "win32"]
    relay_targets = RELAY_TARGETS if args.include_windows else [t for t in RELAY_TARGETS if t["os"] != "win32"]
    for name in ("cmux", "cmux-relay", *(t["package"] for t in (*targets, *relay_targets))):
        publish_modes(out_dir / name)


if __name__ == "__main__":
    main()
