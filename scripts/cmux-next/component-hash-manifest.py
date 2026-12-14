#!/usr/bin/env python3
"""Compute and compare deterministic component-layer SHA-256 manifests for cmux NEXT .app bundles.

    component-hash-manifest.py generate --app APP [--output FILE] [--build BUILD] [--commit SHA]
    component-hash-manifest.py classify --installed APP_OR_JSON --incoming APP_OR_JSON [--unverified] [--json]

Computes canonical SHA-256 digests of the three runtime layers inside a built .app bundle:
  1. native_app_sha256       — Swift/AppKit executable, Frameworks (incl. CmuxNextApp, CEF, FFI dylibs),
                               Helpers, PlugIns, Ghostty/native bin helpers, Assets.car, non-webview bundles.
  2. webviews_bundle_sha256  — Bundled webview outputs (pages, agent-pane, agent-activity, webviews-app).
  3. acpmux_bin_sha256       — Bundled acpmux/cmux daemon binary (+ daemon-capabilities.json, cloud bridge).

The canonical framing matches `UpdateComponentManifest` in `CmuxNextUpdater` byte-for-byte.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import stat
import sys
from pathlib import Path
from typing import Iterable

SCHEMA_VERSION = 1
BUNDLE_MANIFEST_REL_PATH = "Contents/Resources/cmux-component-manifest.json"
HEX64_RE = re.compile(r"^[0-9a-f]{64}$")

WEBVIEWS_ROOTS: tuple[str, ...] = (
    "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages",
    "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane",
    "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity",
    "Contents/Resources/markdown-viewer/webviews-app",
)

WEBVIEWS_BUNDLE_SUBTREES: tuple[str, ...] = WEBVIEWS_ROOTS[:3]

NATIVE_TOP_DIRS: tuple[str, ...] = (
    "Contents/MacOS",
    "Contents/Frameworks",
    "Contents/Helpers",
    "Contents/PlugIns",
)

ACPMUX_EXCLUDED_BIN_NAMES: frozenset[str] = frozenset({
    "acpmux",
    "cmux",
    "cmux-tui",
    "cmux-cloud-v2-bridge",
    "daemon-capabilities.json",
})

SKIPPED_COMPONENT_NAMES: frozenset[str] = frozenset({
    ".DS_Store",
    "_CodeSignature",
    "CodeResources",
})

READ_CHUNK_BYTES = 1 << 20


class ManifestError(RuntimeError):
    """Raised when an app bundle violates manifest safety invariants (e.g. symlink escape)."""


def _utf8_sort_key(text: str) -> bytes:
    return text.encode("utf-8")


def _update_regular_file(hasher: "hashlib._Hash", rel_path: str, file_path: Path) -> None:
    size = file_path.stat().st_size
    hasher.update(b"F\x00" + rel_path.encode("utf-8") + b"\x00" + str(size).encode("ascii") + b"\x00")
    with open(file_path, "rb") as fh:
        while True:
            chunk = fh.read(READ_CHUNK_BYTES)
            if not chunk:
                break
            hasher.update(chunk)


def _update_symlink(hasher: "hashlib._Hash", rel_path: str, target: str) -> None:
    hasher.update(b"L\x00" + rel_path.encode("utf-8") + b"\x00" + target.encode("utf-8") + b"\x00")


def _update_marker(hasher: "hashlib._Hash", kind: bytes, rel_path: str) -> None:
    hasher.update(kind + b"\x00" + rel_path.encode("utf-8") + b"\x00")


def _is_within_root(root_resolved: Path, candidate: Path) -> bool:
    try:
        candidate.resolve().relative_to(root_resolved)
        return True
    except ValueError:
        return False


def _collect_tree_entries(
    app_root: Path,
    rel_dir: str,
    *,
    allow_symlinks: bool,
    excluded_prefixes: tuple[str, ...] = (),
) -> list[tuple[str, str, Path]]:
    """Collect sorted (kind, rel_path, full_path) entries under app_root / rel_dir.

    kind is 'F' for regular file or 'L' for symlink. Never follows directory symlinks.
    """
    base = app_root / rel_dir
    entries: list[tuple[str, str, Path]] = []

    def walk(current: Path, current_rel: str) -> None:
        try:
            names = sorted(os.listdir(current), key=_utf8_sort_key)
        except OSError as exc:
            raise ManifestError(f"cannot list {current_rel}: {exc}") from exc
        for name in names:
            if name in SKIPPED_COMPONENT_NAMES:
                continue
            child_rel = f"{current_rel}/{name}"
            if any(child_rel == p or child_rel.startswith(p + "/") for p in excluded_prefixes):
                continue
            child = current / name
            st = os.lstat(child)
            mode = st.st_mode
            if stat.S_ISLNK(mode):
                if not allow_symlinks:
                    raise ManifestError(f"symlink not allowed in webviews layer: {child_rel}")
                entries.append(("L", child_rel, child))
            elif stat.S_ISDIR(mode):
                walk(child, child_rel)
            elif stat.S_ISREG(mode):
                entries.append(("F", child_rel, child))
            else:
                raise ManifestError(f"unsupported file type in bundle: {child_rel}")

    walk(base, rel_dir)
    entries.sort(key=lambda item: _utf8_sort_key(item[1]))
    return entries


def hash_webviews_layer(app_root: Path) -> str:
    hasher = hashlib.sha256()
    for rel_root in WEBVIEWS_ROOTS:
        root_path = app_root / rel_root
        try:
            st = os.lstat(root_path)
        except FileNotFoundError:
            _update_marker(hasher, b"M", rel_root)
            continue
        if stat.S_ISLNK(st.st_mode):
            raise ManifestError(f"symlink not allowed as webviews root: {rel_root}")
        if not stat.S_ISDIR(st.st_mode):
            raise ManifestError(f"webviews root is not a directory: {rel_root}")
        entries = _collect_tree_entries(app_root, rel_root, allow_symlinks=False)
        if not entries:
            _update_marker(hasher, b"E", rel_root)
            continue
        for _, rel_path, full_path in entries:
            _update_regular_file(hasher, rel_path, full_path)
    return hasher.hexdigest()


def hash_acpmux_layer(app_root: Path) -> str:
    hasher = hashlib.sha256()
    app_resolved = app_root.resolve()
    bin_dir = app_root / "Contents/Resources/bin"

    # Primary daemon binary: resolve Contents/Resources/bin/acpmux (typically symlink -> cmux), else cmux.
    primary: Path | None = None
    for candidate_name in ("acpmux", "cmux"):
        cand = bin_dir / candidate_name
        if os.path.lexists(cand):
            primary = cand
            break

    if primary is None:
        _update_marker(hasher, b"M", "Contents/Resources/bin/acpmux")
    else:
        if not _is_within_root(app_resolved, primary):
            raise ManifestError("acpmux symlink escapes app bundle")
        resolved = primary.resolve()
        if not resolved.is_file():
            raise ManifestError(f"acpmux target is not a regular file: {primary}")
        _update_regular_file(hasher, "Contents/Resources/bin/acpmux", resolved)

    # Daemon capability descriptor.
    caps_rel = "Contents/Resources/bin/daemon-capabilities.json"
    caps_path = app_root / caps_rel
    if os.path.lexists(caps_path):
        if os.path.islink(caps_path):
            raise ManifestError(f"symlink not allowed for {caps_rel}")
        if not caps_path.is_file():
            raise ManifestError(f"{caps_rel} is not a regular file")
        _update_regular_file(hasher, caps_rel, caps_path)
    else:
        _update_marker(hasher, b"M", caps_rel)

    # Cloud v2 bridge: either a standalone binary or a relative symlink to cmux.
    bridge_rel = "Contents/Resources/bin/cmux-cloud-v2-bridge"
    bridge_path = app_root / bridge_rel
    if os.path.lexists(bridge_path):
        if os.path.islink(bridge_path):
            if not _is_within_root(app_resolved, bridge_path):
                raise ManifestError(f"symlink escapes app bundle: {bridge_rel}")
            _update_symlink(hasher, bridge_rel, os.readlink(bridge_path))
        elif bridge_path.is_file():
            _update_regular_file(hasher, bridge_rel, bridge_path)
        else:
            raise ManifestError(f"{bridge_rel} is not a regular file")
    else:
        _update_marker(hasher, b"M", bridge_rel)

    return hasher.hexdigest()


def _is_acpmux_bin_entry(name: str, full_path: Path) -> bool:
    if name in ACPMUX_EXCLUDED_BIN_NAMES:
        return True
    if name.endswith(".version") or name.endswith(".version.json"):
        return True
    if os.path.islink(full_path):
        target = os.readlink(full_path)
        if target in ("cmux", "./cmux"):
            return True
    return False


def hash_native_layer(app_root: Path) -> str:
    hasher = hashlib.sha256()
    for rel_dir in NATIVE_TOP_DIRS:
        dir_path = app_root / rel_dir
        if not os.path.lexists(dir_path):
            _update_marker(hasher, b"M", rel_dir)
            continue
        if os.path.islink(dir_path):
            _update_symlink(hasher, rel_dir, os.readlink(dir_path))
            continue
        if not dir_path.is_dir():
            raise ManifestError(f"expected directory at {rel_dir}")
        entries = _collect_tree_entries(app_root, rel_dir, allow_symlinks=True)
        if not entries:
            _update_marker(hasher, b"E", rel_dir)
            continue
        for kind, rel_path, full_path in entries:
            if kind == "F":
                _update_regular_file(hasher, rel_path, full_path)
            else:
                _update_symlink(hasher, rel_path, os.readlink(full_path))

    # Compiled asset catalog.
    assets_rel = "Contents/Resources/Assets.car"
    assets_path = app_root / assets_rel
    if os.path.lexists(assets_path) and not os.path.islink(assets_path) and assets_path.is_file():
        _update_regular_file(hasher, assets_rel, assets_path)
    else:
        _update_marker(hasher, b"M", assets_rel)

    # Non-acpmux native binaries under Contents/Resources/bin (ghostty, optchat-chief, helpers, etc.).
    bin_rel = "Contents/Resources/bin"
    bin_path = app_root / bin_rel
    if not bin_path.is_dir() or os.path.islink(bin_path):
        _update_marker(hasher, b"M", bin_rel)
    else:
        bin_entries: list[tuple[str, str, Path]] = []
        for name in sorted(os.listdir(bin_path), key=_utf8_sort_key):
            if name in SKIPPED_COMPONENT_NAMES:
                continue
            child = bin_path / name
            if _is_acpmux_bin_entry(name, child):
                continue
            child_rel = f"{bin_rel}/{name}"
            st = os.lstat(child)
            if stat.S_ISLNK(st.st_mode):
                bin_entries.append(("L", child_rel, child))
            elif stat.S_ISREG(st.st_mode):
                bin_entries.append(("F", child_rel, child))
            elif stat.S_ISDIR(st.st_mode):
                bin_entries.extend(_collect_tree_entries(app_root, child_rel, allow_symlinks=True))
        bin_entries.sort(key=lambda item: _utf8_sort_key(item[1]))
        if not bin_entries:
            _update_marker(hasher, b"E", bin_rel)
        else:
            for kind, rel_path, full_path in bin_entries:
                if kind == "F":
                    _update_regular_file(hasher, rel_path, full_path)
                else:
                    _update_symlink(hasher, rel_path, os.readlink(full_path))

    # Non-webview SwiftPM resource bundles (e.g. compiled .xcstrings, design assets, icons).
    res_path = app_root / "Contents/Resources"
    bundle_entries: list[tuple[str, str, Path]] = []
    if res_path.is_dir() and not os.path.islink(res_path):
        for name in sorted(os.listdir(res_path), key=_utf8_sort_key):
            if not name.endswith(".bundle"):
                continue
            child = res_path / name
            if os.path.islink(child) or not child.is_dir():
                continue
            bundle_entries.extend(
                _collect_tree_entries(
                    app_root,
                    f"Contents/Resources/{name}",
                    allow_symlinks=True,
                    excluded_prefixes=WEBVIEWS_BUNDLE_SUBTREES,
                )
            )
    bundle_entries.sort(key=lambda item: _utf8_sort_key(item[1]))
    if not bundle_entries:
        _update_marker(hasher, b"E", "Contents/Resources/*.bundle")
    else:
        for kind, rel_path, full_path in bundle_entries:
            if kind == "F":
                _update_regular_file(hasher, rel_path, full_path)
            else:
                _update_symlink(hasher, rel_path, os.readlink(full_path))

    return hasher.hexdigest()


def _read_info_plist_build(app_root: Path) -> str | None:
    plist_path = app_root / "Contents/Info.plist"
    if not plist_path.is_file():
        return None
    try:
        with open(plist_path, "rb") as fh:
            info = plistlib.load(fh)
        val = info.get("CFBundleVersion")
        return str(val) if val is not None else None
    except Exception:
        return None


def generate_manifest(app_root: Path, *, build: str | None = None, commit: str | None = None) -> dict:
    if not app_root.is_dir():
        raise ManifestError(f"app bundle not found: {app_root}")
    manifest: dict = {
        "schema": SCHEMA_VERSION,
        "native_app_sha256": hash_native_layer(app_root),
        "webviews_bundle_sha256": hash_webviews_layer(app_root),
        "acpmux_bin_sha256": hash_acpmux_layer(app_root),
    }
    resolved_build = build if build is not None else _read_info_plist_build(app_root)
    if resolved_build:
        manifest["build"] = resolved_build
    if commit:
        manifest["commit"] = commit
    return manifest


def _is_valid_manifest(obj: object) -> bool:
    if not isinstance(obj, dict):
        return False
    if obj.get("schema") != SCHEMA_VERSION:
        return False
    for key in ("native_app_sha256", "webviews_bundle_sha256", "acpmux_bin_sha256"):
        val = obj.get(key)
        if not isinstance(val, str) or not HEX64_RE.match(val):
            return False
    return True


def classify_manifests(
    installed: dict | None,
    incoming: dict | None,
    *,
    signature_verified: bool = True,
) -> dict:
    if not signature_verified:
        return {
            "kind": "full_restart_required",
            "requires_app_restart": True,
            "can_hot_swap_webviews": False,
            "native_changed": True,
            "webviews_changed": True,
            "daemon_changed": True,
            "reason": "incoming update signature not verified",
        }
    if installed is None or incoming is None:
        return {
            "kind": "full_restart_required",
            "requires_app_restart": True,
            "can_hot_swap_webviews": False,
            "native_changed": True,
            "webviews_changed": True,
            "daemon_changed": True,
            "reason": "missing component manifest",
        }
    if not _is_valid_manifest(installed) or not _is_valid_manifest(incoming):
        return {
            "kind": "full_restart_required",
            "requires_app_restart": True,
            "can_hot_swap_webviews": False,
            "native_changed": True,
            "webviews_changed": True,
            "daemon_changed": True,
            "reason": "invalid component digest or schema",
        }

    native_changed = installed["native_app_sha256"] != incoming["native_app_sha256"]
    webviews_changed = installed["webviews_bundle_sha256"] != incoming["webviews_bundle_sha256"]
    daemon_changed = installed["acpmux_bin_sha256"] != incoming["acpmux_bin_sha256"]

    if native_changed:
        kind = "full_restart_required"
        reason = "native app binary/framework digest changed"
    elif webviews_changed and daemon_changed:
        kind = "webviews_and_daemon"
        reason = "native app unchanged; webviews and acpmux daemon changed"
    elif webviews_changed:
        kind = "webviews_only"
        reason = "native app and acpmux daemon unchanged; only webviews changed"
    elif daemon_changed:
        kind = "daemon_only"
        reason = "native app and webviews unchanged; only acpmux daemon changed"
    else:
        kind = "unchanged"
        reason = "all runtime component digests match"

    return {
        "kind": kind,
        "requires_app_restart": kind == "full_restart_required",
        "can_hot_swap_webviews": kind in ("webviews_only", "webviews_and_daemon"),
        "native_changed": native_changed,
        "webviews_changed": webviews_changed,
        "daemon_changed": daemon_changed,
        "reason": reason,
    }


def _load_manifest_or_app(path: Path) -> dict | None:
    if path.is_file():
        try:
            return json.loads(path.read_text(encoding="utf-8"))
        except Exception:
            return None
    if path.is_dir():
        embedded = path / BUNDLE_MANIFEST_REL_PATH
        if embedded.is_file():
            try:
                loaded = json.loads(embedded.read_text(encoding="utf-8"))
                if _is_valid_manifest(loaded):
                    return loaded
            except Exception:
                pass
        return generate_manifest(path)
    return None


def main(argv: Iterable[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Compute and classify cmux NEXT component-hash manifests.")
    sub = parser.add_subparsers(dest="cmd", required=True)

    gen = sub.add_parser("generate", help="Compute component manifest for an .app bundle.")
    gen.add_argument("--app", required=True, help="Path to built .app bundle")
    gen.add_argument("--output", help="Write JSON manifest to FILE instead of stdout")
    gen.add_argument("--build", help="Override CFBundleVersion build string")
    gen.add_argument("--commit", help="Git commit SHA to record in manifest")

    cls = sub.add_parser("classify", help="Compare installed vs incoming manifests or .app bundles.")
    cls.add_argument("--installed", required=True, help="Installed .app bundle or manifest JSON")
    cls.add_argument("--incoming", required=True, help="Incoming .app bundle or manifest JSON")
    cls.add_argument("--unverified", action="store_true", help="Mark incoming release as signature-unverified")
    cls.add_argument("--json", action="store_true", help="Print full JSON classification")

    args = parser.parse_args(list(argv) if argv is not None else None)
    try:
        if args.cmd == "generate":
            manifest = generate_manifest(Path(args.app), build=args.build, commit=args.commit)
            text = json.dumps(manifest, indent=2, sort_keys=True) + "\n"
            if args.output:
                out_path = Path(args.output)
                out_path.parent.mkdir(parents=True, exist_ok=True)
                tmp = out_path.with_name(f".{out_path.name}.tmp-{os.getpid()}")
                tmp.write_text(text, encoding="utf-8")
                os.replace(tmp, out_path)
            else:
                sys.stdout.write(text)
            return 0

        installed = _load_manifest_or_app(Path(args.installed))
        incoming = _load_manifest_or_app(Path(args.incoming))
        result = classify_manifests(installed, incoming, signature_verified=not args.unverified)
        if args.json:
            print(json.dumps(result, indent=2, sort_keys=True))
        else:
            print(result["kind"])
        return 0
    except ManifestError as exc:
        print(f"component-hash-manifest: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
