#!/usr/bin/env python3
"""Hot-overlay non-compiled CmuxNext package resources into a DEV or side-copy app bundle in milliseconds.

    patch-resources.py plan --app APP [--tree DIR] [--json] FILE...
    patch-resources.py apply --app APP [--tree DIR] [--state DIR] [--allow-sealed] [--json] FILE...
    patch-resources.py rollback --app APP [--state DIR] [--allow-sealed] [--json]

Maps edited or newly added verbatim resources under a SwiftPM package's `Sources/<Module>/Resources/`
folder (e.g. `.json`, `.js`, `.css`, `.html`, `.svg`, `.avif`, `.png`, `.wav`, `.txt`, `.sh`, `.dat`,
`.md`, `.icns`) directly into `<APP>/Contents/Resources/<Package>_<Module>.bundle/Contents/Resources/`.
No Swift compile, no xcodebuild, no relink.

Compiled resources (`.xcstrings`, `.xcassets`, `.storyboard`, `.xib`, `.metal`, `.car`, `Contents.json`)
are refused because they require Xcode/asset-catalog compilation.

Safety: refuses to modify `/Applications/cmux NIGHTLY.app`, `/Applications/cmux.app`, or
`/Applications/cmux NEXT.app` unless `--allow-sealed` is explicitly passed. Works out of the box on
tagged DEV builds, `cmux app try` side instances, and isolated temp copies.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import stat
import sys
import tempfile
import time
from pathlib import Path

# Source folder -> SwiftPM bundle prefix inside Contents/Resources/<prefix>_<Module>.bundle
PACKAGE_ROOTS = (
    (re.compile(r"(?:^|/)Packages/macOS/CmuxNext/Sources/([^/]+)/Resources/(.+)$"), "CmuxNext"),
    (re.compile(r"(?:^|/)Packages/Shared/CmuxMessagesLab/Sources/([^/]+)/Resources/(.+)$"), "CmuxMessagesLab"),
    (re.compile(r"(?:^|/)Packages/Shared/CmuxHomeRender/Sources/([^/]+)/Resources/(.+)$"), "CmuxHomeRender"),
    (re.compile(r"(?:^|/)Packages/Shared/CmuxAgentQuestion/Sources/([^/]+)/Resources/(.+)$"), "CmuxAgentQuestion"),
)

# Extensions copied verbatim by SwiftPM `.process("Resources")` / `.copy(...)` that need no build tool.
VERBATIM_EXTS = {
    ".json", ".js", ".mjs", ".css", ".html", ".svg", ".avif", ".png", ".jpg", ".jpeg", ".webp",
    ".wav", ".mp3", ".m4a", ".txt", ".sh", ".dat", ".md", ".icns", ".toml", ".yaml", ".yml",
}

COMPILED_EXTS = {".xcstrings", ".xcassets", ".storyboard", ".xib", ".metal", ".car", ".strings"}

PROTECTED_APPS = {
    "/Applications/cmux NIGHTLY.app",
    "/Applications/cmux.app",
    "/Applications/cmux NEXT.app",
}


def sha256_file(path: Path) -> str:
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def is_protected_app(app: Path) -> bool:
    resolved = str(app.resolve())
    raw = str(app).rstrip("/")
    return raw in PROTECTED_APPS or resolved in PROTECTED_APPS


def default_state_dir(app: Path) -> Path:
    if env := os.environ.get("CMUX_PATCH_RESOURCES_STATE_DIR"):
        return Path(env)
    app_key = hashlib.sha256(str(app.resolve()).encode()).hexdigest()[:16]
    if sys.platform == "darwin":
        return Path.home() / "Library/Caches/cmux-next/patch-resources" / app_key
    return Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "cmux-next/patch-resources" / app_key


def map_resource(path_str: str, app: Path, tree: Path | None = None) -> dict:
    """Map one source resource path to its target inside APP's SwiftPM resource bundle."""
    norm = path_str.replace(os.sep, "/")
    if tree is not None:
        src = (tree / norm) if not os.path.isabs(path_str) else Path(path_str)
    else:
        src = Path(path_str)
    ext = src.suffix.lower()
    if src.name == "Contents.json" or ".xcassets/" in norm or ext in COMPILED_EXTS:
        return {"source": str(src), "ok": False, "reason": f"compiled resource ({src.name or ext}) requires a build"}
    if ext not in VERBATIM_EXTS:
        return {"source": str(src), "ok": False, "reason": f"unsupported resource extension '{ext or '(none)'}'"}
    for pattern, prefix in PACKAGE_ROOTS:
        m = pattern.search(norm)
        if not m:
            continue
        module, rel = m.group(1), m.group(2)
        bundle = app / "Contents/Resources" / f"{prefix}_{module}.bundle"
        if not bundle.is_dir():
            return {
                "source": str(src), "ok": False, "module": module, "bundle": str(bundle),
                "reason": f"resource bundle not found in app ({bundle.name})",
            }
        # macOS SwiftPM bundles use Contents/Resources/ (or top-level fallback in flat bundles).
        contents_res = bundle / "Contents/Resources"
        res_root = contents_res if contents_res.is_dir() else bundle
        # SwiftPM `.process("Resources")` flattens some leaf directories unless `.copy` preserves them.
        # Prefer an existing nested path, else an existing flattened basename, else nested path for new files.
        nested = res_root / rel
        if nested.exists():
            dest, existed = nested, True
        else:
            flat = res_root / Path(rel).name
            if flat != nested and flat.exists():
                dest, existed = flat, True
            else:
                dest, existed = nested, False
        return {
            "source": str(src), "ok": True, "module": module, "bundle": bundle.name,
            "relative": rel, "target": str(dest), "existed": existed,
        }
    return {"source": str(src), "ok": False, "reason": "not under a supported package Resources/ directory"}


def copy_atomic(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dst.parent, prefix=f".{dst.name}.patch-", delete=False) as tmp:
        tmp_path = Path(tmp.name)
    try:
        shutil.copy2(src, tmp_path)
        if src.suffix.lower() == ".sh":
            mode = tmp_path.stat().st_mode
            tmp_path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        os.replace(tmp_path, dst)
    except BaseException:
        tmp_path.unlink(missing_ok=True)
        raise


def cmd_plan(args) -> int:
    app = Path(args.app)
    tree = Path(args.tree).resolve() if args.tree else None
    items = [map_resource(f, app, tree) for f in args.files]
    ok = [x for x in items if x["ok"]]
    refused = [x for x in items if not x["ok"]]
    out = {"action": "plan", "app": str(app), "ok": bool(ok) and not refused,
           "patchable": ok, "refused": refused}
    if args.json:
        print(json.dumps(out, indent=2))
    else:
        for item in ok:
            print(f"ok: {item['source']} -> {item['target']}")
        for item in refused:
            print(f"refused: {item['source']} ({item['reason']})", file=sys.stderr)
    return 0 if out["ok"] else 3


def cmd_apply(args) -> int:
    t0 = time.monotonic()
    app = Path(args.app)
    if not app.is_dir():
        print(f"patch-resources: app bundle not found: {app}", file=sys.stderr)
        return 1
    if is_protected_app(app) and not args.allow_sealed:
        print(f"patch-resources: refusing to modify protected app {app} (use a DEV/side copy or pass --allow-sealed)",
              file=sys.stderr)
        return 1
    tree = Path(args.tree).resolve() if args.tree else None
    items = [map_resource(f, app, tree) for f in args.files]
    refused = [x for x in items if not x["ok"]]
    for item in items:
        if item["ok"] and not Path(item["source"]).is_file():
            item["ok"] = False
            item["reason"] = "source file does not exist"
            refused.append(item)
    if refused:
        out = {"action": "apply", "app": str(app), "ok": False, "applied": [], "refused": refused,
               "seconds": round(time.monotonic() - t0, 4)}
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            for item in refused:
                print(f"patch-resources: refused {item['source']}: {item['reason']}", file=sys.stderr)
        return 3

    state = Path(args.state) if args.state else default_state_dir(app)
    backup_dir = state / "backup"
    backup_dir.mkdir(parents=True, exist_ok=True)
    undo_entries = []
    applied = []
    for item in items:
        src, dst = Path(item["source"]), Path(item["target"])
        src_sha = sha256_file(src)
        prev_sha = sha256_file(dst) if dst.is_file() else None
        if prev_sha == src_sha:
            applied.append({**item, "sha256": src_sha, "unchanged": True})
            continue
        if prev_sha is not None:
            saved = backup_dir / prev_sha
            if not saved.is_file():
                shutil.copy2(dst, saved)
            undo_entries.append({"target": str(dst), "existed": True, "backup": str(saved), "sha256": prev_sha})
        else:
            undo_entries.append({"target": str(dst), "existed": False, "backup": None, "sha256": None})
        copy_atomic(src, dst)
        applied.append({**item, "sha256": src_sha, "unchanged": False})

    elapsed = round(time.monotonic() - t0, 4)
    receipt = {
        "action": "apply", "app": str(app), "ok": True,
        "applied": applied, "refused": [], "undo": undo_entries, "seconds": elapsed,
    }
    if undo_entries:
        state.mkdir(parents=True, exist_ok=True)
        (state / "last.json").write_text(json.dumps(receipt, indent=2) + "\n")
    if args.json:
        print(json.dumps(receipt, indent=2))
    else:
        moved = sum(1 for a in applied if not a.get("unchanged"))
        print(f"patch-resources: applied {moved} resource(s) ({len(applied) - moved} unchanged) into {app.name} in {elapsed*1000:.1f} ms")
    return 0


def cmd_rollback(args) -> int:
    t0 = time.monotonic()
    app = Path(args.app)
    if is_protected_app(app) and not args.allow_sealed:
        print(f"patch-resources: refusing to modify protected app {app} (pass --allow-sealed to override)", file=sys.stderr)
        return 1
    state = Path(args.state) if args.state else default_state_dir(app)
    last = state / "last.json"
    if not last.is_file():
        out = {"action": "rollback", "app": str(app), "ok": False, "reason": "no resource patch to roll back",
               "seconds": round(time.monotonic() - t0, 4)}
        if args.json:
            print(json.dumps(out, indent=2))
        else:
            print("patch-resources: no resource patch to roll back", file=sys.stderr)
        return 3
    receipt = json.loads(last.read_text())
    restored = []
    for entry in reversed(receipt.get("undo", [])):
        dst = Path(entry["target"])
        if entry["existed"]:
            copy_atomic(Path(entry["backup"]), dst)
            restored.append({"target": str(dst), "action": "restored", "sha256": entry["sha256"]})
        else:
            dst.unlink(missing_ok=True)
            restored.append({"target": str(dst), "action": "removed"})
    last.unlink(missing_ok=True)
    elapsed = round(time.monotonic() - t0, 4)
    out = {"action": "rollback", "app": str(app), "ok": True, "restored": restored, "seconds": elapsed}
    if args.json:
        print(json.dumps(out, indent=2))
    else:
        print(f"patch-resources: rolled back {len(restored)} resource(s) in {app.name} in {elapsed*1000:.1f} ms")
    return 0


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("plan", "apply"):
        p = sub.add_parser(name)
        p.add_argument("--app", required=True, help="target .app bundle")
        p.add_argument("--tree", help="checkout root for relative FILE paths")
        p.add_argument("--json", action="store_true")
        if name == "apply":
            p.add_argument("--state", help="state/backup directory for rollback")
            p.add_argument("--allow-sealed", action="store_true")
        p.add_argument("files", nargs="+")
    rb = sub.add_parser("rollback")
    rb.add_argument("--app", required=True, help="target .app bundle")
    rb.add_argument("--state", help="state/backup directory for rollback")
    rb.add_argument("--allow-sealed", action="store_true")
    rb.add_argument("--json", action="store_true")

    args = parser.parse_args(argv)
    if args.cmd == "plan":
        return cmd_plan(args)
    if args.cmd == "apply":
        return cmd_apply(args)
    return cmd_rollback(args)


if __name__ == "__main__":
    sys.exit(main())
