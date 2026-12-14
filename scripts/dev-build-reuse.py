#!/usr/bin/env python3
"""Fast tree-equivalence dev-build reuse and automatic superseding for cmux.

Reads `Contents/Resources/cmux-build-manifest.json` (with `Contents/Info.plist` fallback)
in milliseconds to answer two questions without network calls:

1. **Exact Tree-Equivalence Reuse (`find` / `clone`):**
   Has this exact `(tree_sha, dirty_fingerprint, configuration)` already been built locally?
   If so, APFS `clonefile(2)` clones the existing bundle into the target slot in <1s with
   zero extra physical blocks instead of recompiling.

2. **Automatic Superseding (`superseded` / `reap`):**
   Which older idle dev builds have been superseded — either by a newer build for the same
   `supersede_key` (same PR or branch) OR because their PR/commit is now included in a newer
   base-branch (`feat-cmux-next`) build? Reclaims (`--mode delete`) or transparently APFS-
   compresses (`--mode compress`) them immediately while NEVER touching running PIDs,
   shipped `/Applications/cmux*.app` bundles, `warm-*` slots, `last-app-cli`, or `--keep`.
"""
from __future__ import annotations

import argparse
import ctypes
import ctypes.util
import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional, Sequence, Set, Tuple

CLONE_NOFOLLOW = 0x0001
MANIFEST_REL_PATH = Path("Contents/Resources/cmux-build-manifest.json")
INFO_PLIST_REL_PATH = Path("Contents/Info.plist")

PROTECTED_APP_NAMES = frozenset({
    "cmux.app",
    "cmux NIGHTLY.app",
    "cmux NEXT DEV.app",
    "cmux NEXT.app",
})
DEV_APP_RE = re.compile(r"^cmux DEV(?: .*)?\.app$")
ALL_DEV_APP_RE = re.compile(r"^cmux(?: NEXT)? DEV(?: .*)?\.app$")
PR_BRANCH_RE = re.compile(r"(?:^|[/._-])(?:pr[-_/]?|#)(\d+)(?:$|[/._-])", re.IGNORECASE)
PR_LEADING_NUM_RE = re.compile(r"^(\d{4,7})[-_]")
TAG_IN_CLI_RE = re.compile(r"/cmux-([A-Za-z0-9._-]+)/")
DEV_TAG_IN_APP_RE = re.compile(r"cmux DEV ([A-Za-z0-9._-]+)\.app")

_LIBC: Optional[ctypes.CDLL] = None


def _get_libc() -> Optional[ctypes.CDLL]:
    global _LIBC
    if _LIBC is None and sys.platform == "darwin":
        try:
            _LIBC = ctypes.CDLL(ctypes.util.find_library("c") or "libc.dylib", use_errno=True)
            _LIBC.clonefile.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint32)
            _LIBC.clonefile.restype = ctypes.c_int
        except (OSError, AttributeError):
            _LIBC = None
    return _LIBC


def clone_tree(src: Path, dst: Path) -> bool:
    """Clone directory tree `src` -> `dst` (which must not exist) via APFS clonefile(2) with fallback."""
    if sys.platform == "darwin":
        libc = _get_libc()
        if libc is not None:
            if libc.clonefile(os.fsencode(src), os.fsencode(dst), CLONE_NOFOLLOW) == 0:
                return True
        res = subprocess.run(["/bin/cp", "-cR", str(src), str(dst)], capture_output=True)
        if res.returncode == 0:
            return True
        shutil.rmtree(dst, ignore_errors=True)
    shutil.copytree(src, dst, symlinks=True)
    return True


def _git(repo: Path, *args: str, timeout: float = 10.0) -> Optional[str]:
    try:
        res = subprocess.run(
            ["git", "-C", str(repo), *args],
            capture_output=True, text=True, timeout=timeout,
        )
        if res.returncode == 0:
            return res.stdout
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def _git_bytes(repo: Path, *args: str, timeout: float = 10.0) -> Optional[bytes]:
    try:
        res = subprocess.run(
            ["git", "-C", str(repo), *args],
            capture_output=True, timeout=timeout,
        )
        if res.returncode == 0:
            return res.stdout
    except (OSError, subprocess.SubprocessError):
        pass
    return None


def compute_checkout_dedup_key(repo: Path, configuration: str = "Debug") -> Dict[str, Any]:
    """Compute `(tree_sha, dirty, dirty_fingerprint, dedup_key)` purely locally."""
    repo = repo.resolve()
    head_sha = (_git(repo, "rev-parse", "--verify", "-q", "HEAD") or "").strip()
    tree_sha = (_git(repo, "rev-parse", "--verify", "-q", "HEAD^{tree}") or "").strip()

    status = _git(repo, "status", "--porcelain=v1", "-uall")
    lines = [ln for ln in (status or "").splitlines() if ln.strip()]
    dirty = bool(lines)
    dirty_fp = ""
    if dirty:
        h = hashlib.sha256()
        diff_head = _git_bytes(repo, "diff", "--no-ext-diff", "HEAD")
        if diff_head is not None:
            h.update(b"DIFF_HEAD\0")
            h.update(diff_head)
        else:
            diff_wt = _git_bytes(repo, "diff", "--no-ext-diff") or b""
            diff_idx = _git_bytes(repo, "diff", "--cached", "--no-ext-diff") or b""
            h.update(b"DIFF_WT\0" + diff_wt + b"\0DIFF_IDX\0" + diff_idx)
        untracked = [ln[3:] for ln in lines if ln.startswith("?? ")]
        if untracked:
            h.update(b"\0UNTRACKED\0")
            for rel in sorted(untracked):
                h.update(rel.encode("utf-8", errors="surrogateescape") + b"\0")
                p = repo / rel
                try:
                    st = os.lstat(p)
                    if p.is_symlink():
                        h.update(b"L:" + os.readlink(p).encode("utf-8", errors="surrogateescape") + b"\0")
                    elif p.is_file() and st.st_size <= 8 * 1024 * 1024:
                        h.update(f"F:{st.st_size}:".encode())
                        h.update(p.read_bytes())
                        h.update(b"\0")
                    else:
                        h.update(f"M:{st.st_size}:{st.st_mtime_ns}\0".encode())
                except OSError:
                    h.update(b"MISSING\0")
        dirty_fp = h.hexdigest()[:16]

    cfg = (configuration or "Debug").strip()
    dedup_key = f"{tree_sha[:16]}:{dirty_fp or 'clean'}:{cfg.lower()}" if tree_sha else ""
    return {
        "head_sha": head_sha,
        "tree_sha": tree_sha,
        "dirty": dirty,
        "dirty_fingerprint": dirty_fp,
        "configuration": cfg,
        "dedup_key": dedup_key,
    }


def read_manifest(app_path: Path) -> Optional[Dict[str, Any]]:
    """Read `Contents/Resources/cmux-build-manifest.json` with `Info.plist` fallback."""
    app_path = app_path.expanduser()
    mf = app_path / MANIFEST_REL_PATH
    if mf.is_file():
        try:
            data = json.loads(mf.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("manifest_source", "manifest")
                data.setdefault("app_path", str(app_path))
                return data
        except (OSError, ValueError):
            pass

    pf = app_path / INFO_PLIST_REL_PATH
    if not pf.is_file():
        return None
    try:
        with open(pf, "rb") as fh:
            info = plistlib.load(fh)
    except (OSError, ValueError, plistlib.InvalidFileException):
        return None

    commit = str(info.get("CMUXCommit") or "")
    branch = str(info.get("CMUXBranch") or "")
    built_at = str(info.get("CMUXBuildTime") or "")
    dirty = bool(info.get("CMUXCommitDirty", False))
    ls_env = info.get("LSEnvironment") if isinstance(info.get("LSEnvironment"), dict) else {}
    tag = str(ls_env.get("CMUX_TAG") or "")
    if not tag and app_path.name.startswith("cmux DEV ") and app_path.name.endswith(".app"):
        tag = app_path.name[len("cmux DEV "):-len(".app")]

    prs_raw = str(info.get("CMUXIncludedPRs") or "")
    included_prs = [{"number": int(m.group(1)), "title": "", "sha": "", "source": "plist"}
                    for m in re.finditer(r"#?(\d+)", prs_raw)]

    active_pr: Optional[int] = None
    if branch:
        m = PR_BRANCH_RE.search(branch) or PR_LEADING_NUM_RE.match(branch.rsplit("/", 1)[-1])
        if m:
            active_pr = int(m.group(1))
    if active_pr is not None:
        supersede_key = f"pr:{active_pr}"
    elif branch and branch not in ("detached", "feat-cmux-next", "main"):
        supersede_key = f"branch:{branch}"
    elif tag:
        supersede_key = f"tag:{tag}"
    else:
        supersede_key = ""

    return {
        "schema": 0,
        "manifest_source": "info_plist_fallback",
        "app_path": str(app_path),
        "branch": branch or "(unknown)",
        "head_sha": commit,
        "short_sha": commit[:7] if commit else "?",
        "tree_sha": "",
        "base_ref": "",
        "base_sha": "",
        "ahead_count": 0,
        "active_pr": active_pr,
        "included_prs": included_prs,
        "dirty": dirty,
        "dirty_fingerprint": "",
        "built_at": built_at,
        "built_on": "",
        "tag": tag,
        "configuration": "Debug",
        "dedup_key": "",
        "supersede_key": supersede_key,
        "summary": f"{branch or '(unknown)'} @ {commit[:7] or '?'}{'*' if dirty else ''}",
    }


# ---- Safety probes (fail-closed) --------------------------------------------

def snapshot_running_processes() -> Optional[List[Tuple[int, str, str]]]:
    try:
        cmds_out = subprocess.run(
            ["/bin/ps", "-axww", "-o", "pid=,command="],
            capture_output=True, text=True, check=True, timeout=15,
        ).stdout
        comms_out = subprocess.run(
            ["/bin/ps", "-axww", "-o", "pid=,comm="],
            capture_output=True, text=True, check=True, timeout=15,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    comms: Dict[int, str] = {}
    for line in comms_out.splitlines():
        parts = line.strip().split(None, 1)
        if parts and parts[0].isdigit():
            comms[int(parts[0])] = parts[1] if len(parts) > 1 else ""
    rows: List[Tuple[int, str, str]] = []
    for line in cmds_out.splitlines():
        parts = line.strip().split(None, 1)
        if not parts or not parts[0].isdigit():
            continue
        pid = int(parts[0])
        rows.append((pid, comms.get(pid, ""), parts[1] if len(parts) > 1 else ""))
    return rows


def _sanitize_bundle_tag(tag: str) -> str:
    return re.sub(r"[^a-z0-9]+", ".", tag.lower()).strip(".") or "agent"


def _tag_from_dev_app_name(name: str) -> Optional[str]:
    if name.startswith("cmux DEV ") and name.endswith(".app"):
        return name[len("cmux DEV "):-len(".app")]
    return None


def bundle_is_running(
    bundle: Path,
    processes: Sequence[Tuple[int, str, str]],
    *,
    tag: Optional[str] = None,
    check_lsof: bool = True,
) -> bool:
    own_pid = os.getpid()
    raw = str(bundle).rstrip("/")
    prefixes: Set[str] = {raw + "/"}
    main_flags: Set[str] = {f"--main-bundle-path={raw}"}
    try:
        resolved = str(bundle.resolve()).rstrip("/")
        prefixes.add(resolved + "/")
        main_flags.add(f"--main-bundle-path={resolved}")
    except OSError:
        pass

    tag_marker = f"/cmux DEV {tag}.app/" if tag else None
    owner_marker = f"--owner com.cmuxterm.app.debug.{_sanitize_bundle_tag(tag)}:" if tag else None

    for pid, comm, cmd in processes:
        if pid == own_pid:
            continue
        for pref in prefixes:
            if pref in comm or pref in cmd:
                return True
        for flag in main_flags:
            if flag in cmd:
                return True
        if tag_marker and (tag_marker in comm or tag_marker in cmd):
            return True
        if owner_marker and owner_marker in cmd:
            return True

    if check_lsof and sys.platform == "darwin":
        macos_dir = bundle / "Contents/MacOS"
        if macos_dir.is_dir():
            try:
                res = subprocess.run(
                    ["/usr/sbin/lsof", "-nP", "+d", str(macos_dir)],
                    capture_output=True, text=True, timeout=5,
                )
                if res.returncode == 0 and len(res.stdout.strip().splitlines()) > 1:
                    return True
            except (OSError, subprocess.SubprocessError):
                pass
    return False


def is_protected_bundle(path: Path) -> bool:
    name = path.name
    if name in PROTECTED_APP_NAMES:
        return True
    lower = name.lower()
    if "warm-" in lower or lower.startswith("warm"):
        return True
    try:
        resolved = str(path.resolve())
    except OSError:
        resolved = str(path)
    if resolved.startswith("/Applications/"):
        return True
    return False


def active_cli_pointers(home: Path) -> Tuple[Set[str], Set[str]]:
    tags: Set[str] = set()
    paths: Set[str] = set()
    for pointer in (
        home / "Library/Application Support/cmux-next/last-app-cli",
        home / "Library/Application Support/cmux/last-app-cli",
        Path("/tmp/cmux-last-cli-path"),
    ):
        try:
            if not pointer.is_file() or pointer.is_symlink():
                continue
            lines = pointer.read_text(encoding="utf-8", errors="replace").splitlines()
            if not lines or not lines[0].strip():
                continue
            line = lines[0].strip()
            paths.add(line)
            m = TAG_IN_CLI_RE.search(line)
            if m:
                tags.add(m.group(1))
            m2 = DEV_TAG_IN_APP_RE.search(line)
            if m2:
                tags.add(m2.group(1))
        except OSError:
            continue
    return tags, paths


def _matches_pointer(bundle: Path, pointer_paths: Set[str]) -> bool:
    raw = str(bundle).rstrip("/") + "/"
    try:
        resolved = str(bundle.resolve()).rstrip("/") + "/"
    except OSError:
        resolved = raw
    return any(p.startswith(raw) or p.startswith(resolved) for p in pointer_paths)


def discover_dev_bundles(home: Path, *, include_derived: bool = True, include_system: bool = False) -> List[Path]:
    found: List[Path] = []
    seen: Set[str] = set()

    def add(p: Path) -> None:
        if p.is_symlink() or not p.is_dir():
            return
        key = str(p.resolve())
        if key not in seen:
            seen.add(key)
            found.append(p)

    user_apps = home / "Applications"
    if user_apps.is_dir():
        for entry in sorted(user_apps.iterdir()):
            if DEV_APP_RE.match(entry.name) and not is_protected_bundle(entry):
                add(entry)

    if include_system:
        sys_dev = Path("/Applications/cmux NEXT DEV.app")
        if sys_dev.is_dir():
            add(sys_dev)

    if include_derived:
        derived = home / "Library/Developer/Xcode/DerivedData"
        if derived.is_dir():
            for d in sorted(derived.glob("cmux-*")):
                if d.is_symlink() or not d.is_dir():
                    continue
                if "warm-" in d.name.lower():
                    continue
                for cfg in ("Debug", "Release"):
                    cfg_dir = d / "Build/Products" / cfg
                    if not cfg_dir.is_dir():
                        continue
                    for app in sorted(cfg_dir.glob("*.app")):
                        if not app.name.startswith(".") and not is_protected_bundle(app):
                            add(app)
    return found


def _bundle_has_executable(bundle: Path) -> bool:
    macos = bundle / "Contents/MacOS"
    if not macos.is_dir():
        return False
    for entry in macos.iterdir():
        if entry.is_file() and os.access(entry, os.X_OK):
            return True
    return False


def _codesign_verify(bundle: Path) -> bool:
    if sys.platform != "darwin":
        return True
    try:
        res = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--strict", str(bundle)],
            capture_output=True, text=True, timeout=60,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def _sort_ts(manifest: Dict[str, Any], path: Path) -> str:
    ts = str(manifest.get("built_at") or "")
    if ts:
        return ts
    try:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(path.stat().st_mtime))
    except OSError:
        return ""


def _dir_allocated_bytes(path: Path) -> int:
    total = 0
    for root, _dirs, files in os.walk(path, followlinks=False):
        for name in files:
            try:
                total += os.lstat(os.path.join(root, name)).st_blocks * 512
            except OSError:
                pass
    return total


# ---- 1. Exact Tree-Equivalence Reuse ----------------------------------------

@dataclass
class ReuseMatch:
    reusable: bool
    dedup_key: str
    tree_sha: str
    dirty: bool
    dirty_fingerprint: str
    configuration: str
    source_app: Optional[str] = None
    reason: str = ""
    elapsed_ms: float = 0.0
    manifest: Optional[Dict[str, Any]] = None


def find_reusable_build(
    repo: Path,
    *,
    home: Optional[Path] = None,
    configuration: str = "Debug",
    candidates: Optional[Sequence[Path]] = None,
    verify_codesign: bool = True,
    codesign_fn: Callable[[Path], bool] = _codesign_verify,
) -> ReuseMatch:
    """Return an existing local dev bundle matching the checkout's exact `(tree_sha, dirty_fingerprint, configuration)`."""
    t0 = time.monotonic()
    info = compute_checkout_dedup_key(repo, configuration=configuration)
    want_key = info["dedup_key"]
    if not want_key or not info["tree_sha"]:
        return ReuseMatch(
            reusable=False,
            dedup_key="",
            tree_sha="",
            dirty=info["dirty"],
            dirty_fingerprint=info["dirty_fingerprint"],
            configuration=info["configuration"],
            reason="checkout has no valid git HEAD^{tree}",
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
        )

    apps = list(candidates) if candidates is not None else discover_dev_bundles(
        home or Path.home(), include_derived=True, include_system=True,
    )

    matches: List[Tuple[str, Path, Dict[str, Any]]] = []
    for app in apps:
        m = read_manifest(app)
        if not m:
            continue
        if m.get("dedup_key") != want_key:
            continue
        if m.get("tree_sha") != info["tree_sha"]:
            continue
        if bool(m.get("dirty")) != info["dirty"]:
            continue
        if str(m.get("dirty_fingerprint") or "") != info["dirty_fingerprint"]:
            continue
        if not _bundle_has_executable(app):
            continue
        matches.append((_sort_ts(m, app), app, m))

    # Prefer newest matching bundle
    matches.sort(key=lambda item: item[0], reverse=True)
    for _ts, app, m in matches:
        if verify_codesign and not codesign_fn(app):
            continue
        return ReuseMatch(
            reusable=True,
            dedup_key=want_key,
            tree_sha=info["tree_sha"],
            dirty=info["dirty"],
            dirty_fingerprint=info["dirty_fingerprint"],
            configuration=info["configuration"],
            source_app=str(app),
            reason="exact (tree_sha, dirty_fingerprint, configuration) match",
            elapsed_ms=(time.monotonic() - t0) * 1000.0,
            manifest=m,
        )

    return ReuseMatch(
        reusable=False,
        dedup_key=want_key,
        tree_sha=info["tree_sha"],
        dirty=info["dirty"],
        dirty_fingerprint=info["dirty_fingerprint"],
        configuration=info["configuration"],
        reason="no existing local dev bundle matches exact tree & dirty fingerprint",
        elapsed_ms=(time.monotonic() - t0) * 1000.0,
    )


def clone_reusable_build(
    source_app: Path,
    dest_app: Path,
    *,
    tag: Optional[str] = None,
    bundle_id: Optional[str] = None,
    app_name: Optional[str] = None,
    resign: bool = True,
    processes: Optional[Sequence[Tuple[int, str, str]]] = None,
    check_lsof: bool = True,
) -> Dict[str, Any]:
    """APFS-clone `source_app` into `dest_app`, optionally re-stamping tag/identity and ad-hoc signing."""
    t0 = time.monotonic()
    source_app = source_app.expanduser().resolve()
    dest_app = dest_app.expanduser()

    if is_protected_bundle(dest_app):
        raise RuntimeError(f"refusing to overwrite protected bundle {dest_app}")

    if processes is None:
        processes = snapshot_running_processes()
    if processes is None:
        raise RuntimeError("could not enumerate running processes (ps failed); refusing to mutate destination")
    if dest_app.exists() and bundle_is_running(dest_app, processes, tag=tag or _tag_from_dev_app_name(dest_app.name), check_lsof=check_lsof):
        raise RuntimeError(f"destination bundle is currently running: {dest_app}")

    dest_app.parent.mkdir(parents=True, exist_ok=True)
    stage_dir = Path(tempfile.mkdtemp(prefix=".cmux-reuse-", dir=str(dest_app.parent)))
    staged_app = stage_dir / dest_app.name
    backup_app = dest_app.parent / f".cmux-reuse-old-{os.getpid()}-{dest_app.name}"
    try:
        clone_tree(source_app, staged_app)
        plist_path = staged_app / INFO_PLIST_REL_PATH
        now_iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
        mutated_bundle = False

        if plist_path.is_file():
            with open(plist_path, "rb") as fh:
                plist = plistlib.load(fh)
            if app_name:
                plist["CFBundleName"] = app_name
                plist["CFBundleDisplayName"] = app_name
                mutated_bundle = True
            if bundle_id:
                plist["CFBundleIdentifier"] = bundle_id
                mutated_bundle = True
            if tag:
                env = plist.get("LSEnvironment")
                if not isinstance(env, dict):
                    env = {}
                env["CMUX_TAG"] = tag
                plist["LSEnvironment"] = env
                mutated_bundle = True
            plist["CMUXBuildTime"] = now_iso
            mutated_bundle = True
            with open(plist_path, "wb") as fh:
                plistlib.dump(plist, fh)

        m = read_manifest(staged_app)
        if m is not None:
            m["built_at"] = now_iso
            m["reused_from"] = str(source_app)
            if tag:
                m["tag"] = tag
            m.pop("manifest_source", None)
            m.pop("app_path", None)
            mf_path = staged_app / MANIFEST_REL_PATH
            mf_path.parent.mkdir(parents=True, exist_ok=True)
            mf_path.write_text(json.dumps(m, indent=2) + "\n", encoding="utf-8")
            mutated_bundle = True

        # Re-sign ONLY the outer app bundle (no --deep) so APFS-cloned nested frameworks keep shared extents!
        if resign and mutated_bundle and sys.platform == "darwin":
            subprocess.run(
                ["/usr/bin/codesign", "--force", "--sign", "-", "--timestamp=none", str(staged_app)],
                check=True, capture_output=True, text=True, timeout=60,
            )

        if backup_app.exists():
            shutil.rmtree(backup_app, ignore_errors=True)
        had_dest = dest_app.exists()
        if had_dest:
            os.rename(dest_app, backup_app)
        try:
            os.rename(staged_app, dest_app)
        except OSError:
            if had_dest and backup_app.exists():
                os.rename(backup_app, dest_app)
            raise
        if backup_app.exists():
            shutil.rmtree(backup_app, ignore_errors=True)

        return {
            "ok": True,
            "source_app": str(source_app),
            "dest_app": str(dest_app),
            "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 2),
        }
    finally:
        shutil.rmtree(stage_dir, ignore_errors=True)


# ---- 2. Automatic Superseding Detection & Reaping ---------------------------

@dataclass
class SupersededEntry:
    app_path: str
    superseded_by: str
    reason: str  # "same_stream" | "merged_into_base"
    detail: str
    bytes: int
    action: str = "plan"  # "plan" | "deleted" | "compressed" | "skipped_*" | "failed"
    skip_reason: str = ""


@dataclass
class SupersedeReport:
    apply: bool
    mode: str  # "delete" | "compress"
    scanned_bundles: int = 0
    superseded: List[SupersededEntry] = field(default_factory=list)
    reclaimable_bytes: int = 0
    reclaimed_bytes: int = 0
    elapsed_ms: float = 0.0
    aborted_reason: Optional[str] = None


def _is_git_ancestor(repo: Optional[Path], older_sha: str, newer_sha: str) -> bool:
    if repo is None or not older_sha or not newer_sha or older_sha == newer_sha:
        return False
    try:
        res = subprocess.run(
            ["git", "-C", str(repo), "merge-base", "--is-ancestor", older_sha, newer_sha],
            capture_output=True, timeout=5,
        )
        return res.returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def _pr_numbers(manifest: Dict[str, Any], *, sources: Optional[Set[str]] = None) -> Set[int]:
    out: Set[int] = set()
    active = manifest.get("active_pr")
    if isinstance(active, int) and active > 0 and (sources is None or "active" in sources):
        out.add(active)
    for item in manifest.get("included_prs") or []:
        if not isinstance(item, dict):
            continue
        num = item.get("number")
        src = str(item.get("source") or "")
        if isinstance(num, int) and num > 0:
            if sources is None or src in sources:
                out.add(num)
    return out


def find_and_reap_superseded(
    home: Path,
    *,
    repo: Optional[Path] = None,
    candidates: Optional[Sequence[Path]] = None,
    apply: bool = False,
    mode: str = "delete",
    keep_names: Sequence[str] = (),
    processes: Optional[Sequence[Tuple[int, str, str]]] = None,
    check_lsof: bool = True,
    compress_fn: Optional[Callable[[Path], Tuple[bool, int, int, str]]] = None,
) -> SupersedeReport:
    """Identify and optionally delete/compress superseded idle dev builds."""
    t0 = time.monotonic()
    report = SupersedeReport(apply=apply, mode=mode)

    if processes is None:
        processes = snapshot_running_processes()
    if processes is None:
        report.aborted_reason = "could not enumerate running processes (ps failed); refusing to reap superseded builds"
        report.elapsed_ms = (time.monotonic() - t0) * 1000.0
        return report

    apps = list(candidates) if candidates is not None else discover_dev_bundles(
        home, include_derived=True, include_system=False,
    )
    active_tags, active_paths = active_cli_pointers(home)
    keep_set = set(keep_names)

    items: List[Tuple[str, Path, Dict[str, Any]]] = []
    for app in apps:
        if not app.is_dir() or app.is_symlink():
            continue
        m = read_manifest(app)
        if m is None:
            continue
        items.append((_sort_ts(m, app), app, m))

    # Newest first so index 0 for any supersede_key or base stream is the winner.
    items.sort(key=lambda it: it[0], reverse=True)
    report.scanned_bundles = len(items)

    newest_by_key: Dict[str, Tuple[Path, Dict[str, Any]]] = {}
    base_builds: List[Tuple[str, Path, Dict[str, Any], Set[int]]] = []

    # First pass: collect newest base-branch builds (and shipped NIGHTLY/NEXT DEV if present with manifest).
    for ts, app, m in items:
        sk = str(m.get("supersede_key") or "")
        if sk.startswith("base:"):
            base_builds.append((ts, app, m, _pr_numbers(m)))

    for ts, app, m in items:
        sk = str(m.get("supersede_key") or "")
        superseded_by: Optional[Path] = None
        reason = ""
        detail = ""

        # Rule 1: Same-stream supersede (same pr:N, branch:X, tag:T, or base:B)
        if sk and not sk.startswith("app:"):
            if sk in newest_by_key:
                winner_app, winner_m = newest_by_key[sk]
                superseded_by = winner_app
                reason = "same_stream"
                detail = f"newer build on {sk} ({winner_m.get('short_sha', '?')})"
            else:
                newest_by_key[sk] = (app, m)

        # Rule 2: Feature/PR build merged into a newer base-branch build
        if superseded_by is None and sk and not sk.startswith("base:") and not bool(m.get("dirty")):
            own_prs = _pr_numbers(m, sources={"active", "branch"})
            head_sha = str(m.get("head_sha") or "")
            for base_ts, base_app, base_m, base_prs in base_builds:
                if base_app == app or (base_ts and ts and base_ts < ts):
                    continue
                matched_prs = sorted(own_prs & base_prs)
                if matched_prs:
                    superseded_by = base_app
                    reason = "merged_into_base"
                    detail = f"PR {', '.join(f'#{n}' for n in matched_prs)} included in {base_app.name} ({base_m.get('short_sha', '?')})"
                    break
                if head_sha and _is_git_ancestor(repo, head_sha, str(base_m.get("head_sha") or "")):
                    superseded_by = base_app
                    reason = "merged_into_base"
                    detail = f"commit {head_sha[:7]} is an ancestor of {base_app.name} ({base_m.get('short_sha', '?')})"
                    break

        if superseded_by is None:
            continue

        size = _dir_allocated_bytes(app)
        entry = SupersededEntry(
            app_path=str(app),
            superseded_by=str(superseded_by),
            reason=reason,
            detail=detail,
            bytes=size,
        )

        # Safety vetoes (never mutate protected, running, active, or pinned bundles).
        tag = str(m.get("tag") or "") or _tag_from_dev_app_name(app.name)
        skip_reasons: List[str] = []
        if is_protected_bundle(app):
            skip_reasons.append("protected")
        if bundle_is_running(app, processes, tag=tag, check_lsof=check_lsof):
            skip_reasons.append("app running")
        if _matches_pointer(app, active_paths) or (tag and tag in active_tags):
            skip_reasons.append("active (last-app-cli)")
        if app.name in keep_set or (tag and tag in keep_set):
            skip_reasons.append("--keep")

        if skip_reasons:
            entry.action = "skipped_protected"
            entry.skip_reason = ", ".join(skip_reasons)
            report.superseded.append(entry)
            continue

        report.reclaimable_bytes += size
        if not apply:
            entry.action = f"would_{mode}"
            report.superseded.append(entry)
            continue

        if mode == "delete":
            try:
                shutil.rmtree(app)
                entry.action = "deleted"
                report.reclaimed_bytes += size
            except OSError as exc:
                entry.action = "failed"
                entry.skip_reason = str(exc)
        elif mode == "compress":
            ok, before_b, after_b, err = _compress_bundle(app, compress_fn=compress_fn)
            if ok:
                entry.action = "compressed"
                report.reclaimed_bytes += max(0, before_b - after_b)
            else:
                entry.action = "failed"
                entry.skip_reason = err
        report.superseded.append(entry)

    report.elapsed_ms = (time.monotonic() - t0) * 1000.0
    return report


def _compress_bundle(
    bundle: Path,
    *,
    compress_fn: Optional[Callable[[Path], Tuple[bool, int, int, str]]] = None,
) -> Tuple[bool, int, int, str]:
    if compress_fn is not None:
        return compress_fn(bundle)
    if sys.platform != "darwin":
        return False, 0, 0, "APFS transparent compression requires macOS"
    before = _dir_allocated_bytes(bundle)
    st = bundle.stat()
    orig_signed = _codesign_verify(bundle)
    stage = Path(tempfile.mkdtemp(prefix=".cmux-supersedecmp-", dir=str(bundle.parent)))
    staged_app = stage / bundle.name
    backup = bundle.parent / f".cmux-supersedecmp-old-{os.getpid()}-{bundle.name}"
    try:
        subprocess.run(
            ["/usr/bin/ditto", "--hfsCompression", "--noclone", str(bundle), str(staged_app)],
            check=True, capture_output=True, text=True, timeout=600,
        )
        after = _dir_allocated_bytes(staged_app)
        if orig_signed and not _codesign_verify(staged_app):
            return False, before, after, "codesign verification failed after compression"
        try:
            os.utime(staged_app, ns=(st.st_atime_ns, st.st_mtime_ns))
        except OSError:
            pass
        if backup.exists():
            shutil.rmtree(backup, ignore_errors=True)
        os.rename(bundle, backup)
        try:
            os.rename(staged_app, bundle)
        except OSError:
            os.rename(backup, bundle)
            raise
        shutil.rmtree(backup, ignore_errors=True)
        return True, before, after, ""
    except (OSError, subprocess.SubprocessError) as exc:
        return False, before, before, str(exc)
    finally:
        shutil.rmtree(stage, ignore_errors=True)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Fast tree-equivalence dev-build reuse and automatic superseding.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_find = sub.add_parser("find", help="Find an existing local dev build matching this checkout's exact tree.")
    p_find.add_argument("--repo", type=Path, default=Path.cwd())
    p_find.add_argument("--home", type=Path, default=Path.home())
    p_find.add_argument("--configuration", default="Debug")
    p_find.add_argument("--no-verify-codesign", action="store_true")
    p_find.add_argument("--json", action="store_true")

    p_clone = sub.add_parser("clone", help="APFS-clone a reusable dev build into a destination path.")
    p_clone.add_argument("--source", type=Path, required=True)
    p_clone.add_argument("--dest", type=Path, required=True)
    p_clone.add_argument("--tag", default=None)
    p_clone.add_argument("--bundle-id", default=None)
    p_clone.add_argument("--app-name", default=None)
    p_clone.add_argument("--no-resign", action="store_true")
    p_clone.add_argument("--json", action="store_true")

    p_sup = sub.add_parser("superseded", help="List or reap superseded idle dev builds.")
    p_sup.add_argument("--home", type=Path, default=Path.home())
    p_sup.add_argument("--repo", type=Path, default=None, help="Optional git repo for commit ancestry checks.")
    p_sup.add_argument("--mode", choices=("delete", "compress"), default="delete")
    p_sup.add_argument("--keep", action="append", default=[])
    p_sup.add_argument("--apply", action="store_true")
    p_sup.add_argument("--json", action="store_true")

    args = parser.parse_args(list(sys.argv[1:] if argv is None else argv))

    if args.command == "find":
        res = find_reusable_build(
            args.repo,
            home=args.home.expanduser(),
            configuration=args.configuration,
            verify_codesign=not args.no_verify_codesign,
        )
        if args.json:
            print(json.dumps(asdict(res), indent=2))
        elif res.reusable:
            print(f"REUSABLE ({res.elapsed_ms:.1f} ms): {res.source_app} [{res.dedup_key}]")
        else:
            print(f"MISS ({res.elapsed_ms:.1f} ms): {res.reason} [{res.dedup_key}]")
        return 0 if res.reusable else 1

    if args.command == "clone":
        res = clone_reusable_build(
            args.source,
            args.dest,
            tag=args.tag,
            bundle_id=args.bundle_id,
            app_name=args.app_name,
            resign=not args.no_resign,
        )
        if args.json:
            print(json.dumps(res, indent=2))
        else:
            print(f"CLONED ({res['elapsed_ms']:.1f} ms): {res['source_app']} -> {res['dest_app']}")
        return 0

    if args.command == "superseded":
        rep = find_and_reap_superseded(
            args.home.expanduser(),
            repo=args.repo,
            apply=args.apply,
            mode=args.mode,
            keep_names=args.keep,
        )
        if args.json:
            print(json.dumps(asdict(rep), indent=2))
        else:
            verb = "APPLY" if rep.apply else "DRY-RUN"
            print(f"dev-build-supersede ({verb}; mode={rep.mode}, scanned={rep.scanned_bundles}, {rep.elapsed_ms:.1f} ms)")
            if rep.aborted_reason:
                print(f"  aborted: {rep.aborted_reason}")
                return 1
            if not rep.superseded:
                print("  no superseded dev builds found.")
            for e in rep.superseded:
                extra = f" ({e.skip_reason})" if e.skip_reason else ""
                print(f"  [{e.action}] {e.app_path} <- {e.detail}{extra}")
        return 1 if rep.aborted_reason else 0

    return 2


if __name__ == "__main__":
    sys.exit(main())
