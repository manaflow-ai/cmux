#!/usr/bin/env python3
"""Fail-closed base-replay verdict cache for scripts/ci/new_red_only.sh.

Deduplicates base-commit replays across concurrent pull requests at the same
base SHA: once one PR runs a check on base_sha and records a clean verdict
(base_rc, normalized red_lines, per-file timings), subsequent PRs at the same
base_sha with the exact same overlay, command, narrowed test set, and platform
fingerprint skip both base worktree checkout and base test execution.

Soundness invariants (fail-closed):
- Keyed by:
    1. base_sha (40-char commit hex)
    2. overlay/script content digest (new_red_only.sh + this helper + active
       overlay: ci-stable, land-gate overlay, or GitHub Actions dirty overlay)
    3. check command digest (canonicalized step class, argv, exit-only mode)
    4. narrowed test IDs digest (exact head_failed_paths set when narrowed, or
       changed-paths digest when un-narrowed or when a referenced test/script
       depends on guard_delta / CI_PATHS_FILE / CMUX_GUARDS_BASE_SHA)
    5. platform / arch / Python major.minor fingerprint
- Only clean, completed base replays are written (never timed-out exit 124,
  signal-killed >= 128, budget-truncated runs, or truncated tee output).
- Any lookup, parse, validation, TTL, or transport error transparently falls
  back to the normal base replay.
- Kill switch: CMUX_NEW_RED_ONLY_BASE_CACHE=0 disables all cache I/O.

Storage tiers:
- L1: local prismd Action Cache over AF_UNIX ($PRISM_DAEMON_SOCKET, or
  $CMUX_PRISMD_SOCKET / /run/cmux-prismd/prismd.sock when unset), with
  X-Prism-TTL-Seconds: 86400 and strict <0.25s socket timeout.
- L2: persistent host shared cache
  ($CMUX_CI_SHARED_CACHE_DIR/new-red-only-base-cache/ when writable), with
  atomic tmp+rename writes and bounded entry count / age self-pruning.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
import platform
import re
import secrets
import socket
import stat
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Mapping, Sequence

CACHE_SCHEMA = 1
TTL_SECONDS = 86400
CLOCK_SKEW_TOLERANCE_S = 300
PRISM_AC_SCOPE = "new-red-only-base"
PRISM_AC_MAX_BYTES = 64 * 1024
PRISM_TIMEOUT_S = 0.25
DISK_MAX_BYTES = 2 * 1024 * 1024
DISK_MAX_ENTRIES = 512
STALE_TMP_AGE_S = 600
DEFAULT_PRISMD_SOCKET = "/run/cmux-prismd/prismd.sock"
CACHE_SUBDIR = "new-red-only-base-cache"

_SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_PYTHON_READER_RE = re.compile(r"^python-tests-reading-changes(?:-[0-9]+)?$")
_HEADER_RE = re.compile(r"^==> (\S+) (ok|FAILED \(exit -?\d+\)) in [0-9.]+s$")
_TIMING_RE = re.compile(r"^==> (\S+) (?:ok|FAILED.*) in ([0-9.]+)s$")
_SUMMARY_HEADER_RE = re.compile(r"^==> \d+ tests in [0-9.]+s ")
_FAILED_SUMMARY_RE = re.compile(r"^FAILED: (\S+) \(exit -?\d+\)$")
_RED_LINE_RE = re.compile(r"^red: ")
_TEST_ID_RE = re.compile(
    r"^(?:(FAIL|ERROR): |(FAILED|ERROR) [^ ]+::|not ok [0-9]+|FAILED:? [^ ]+ \(exit -?[0-9]+\)$)"
)
_TIMEOUT_FOOTER_RE = re.compile(r"^run_python_test_lane: killed after [0-9]+s timeout$")
_TRACEBACK_RE = re.compile(r"^Traceback \(most recent call last\):$")
_ASSERTION_ERROR_RE = re.compile(r"^AssertionError(?:: |$)")
_BUDGET_SKIP_RE = re.compile(r"^not run \(past the budget\): ", re.M)
_DIFF_SENSITIVE_MARKERS = ("guard_delta", "CI_PATHS_FILE", "CMUX_GUARDS_BASE_SHA")
_HEAD_SHA_MARKER = "CMUX_GUARDS_HEAD_SHA"
# Exact boolean-only idiom used by tests/test_ci_workflow_file_size.py:
# its base replay checks only whether CMUX_GUARDS_HEAD_SHA is non-empty, not the SHA itself.
_HEAD_SHA_BOOL_ONLY_RE = re.compile(
    r"""if\s+\(?os\.environ\.get\(\s*["']CMUX_GUARDS_HEAD_SHA["']\s*\)"""
)


def cache_enabled(env: Mapping[str, str] | None = None) -> bool:
    source = os.environ if env is None else env
    raw = source.get("CMUX_NEW_RED_ONLY_BASE_CACHE", "1").strip().lower()
    return raw not in ("0", "false", "off", "no")


def is_python_reader(step_name: str) -> bool:
    return bool(_PYTHON_READER_RE.fullmatch(step_name))


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_json(obj: Any) -> str:
    encoded = json.dumps(obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return sha256_bytes(encoded)


def extract_head_failed_paths(head_out: Path) -> list[str] | None:
    """Mirror python_tests_reading_changes.head_failed_paths(), returning sorted paths or None."""
    try:
        text = head_out.read_bytes().decode("utf-8", errors="replace")
    except OSError:
        return None
    failed: set[str] = set()
    summary_failed: set[str] = set()
    seen_headers: set[str] = set()
    red_paths: set[str] = set()
    test_id_paths: set[str] = set()
    traceback_paths: set[str] = set()
    structured_failure_paths: set[str] = set()
    current_path: str | None = None
    in_summary = False
    summary_count = 0
    for line in text.split("\n"):
        if _SUMMARY_HEADER_RE.match(line):
            summary_count += 1
            if summary_count > 1:
                return None
            current_path = None
            in_summary = True
            continue
        header = _HEADER_RE.match(line)
        if header:
            path = header.group(1)
            if path in seen_headers or in_summary:
                return None
            seen_headers.add(path)
            current_path = path
            if header.group(2) != "ok":
                failed.add(path)
            continue
        if in_summary:
            summary = _FAILED_SUMMARY_RE.match(line)
            if summary:
                path = summary.group(1)
                failed.add(path)
                summary_failed.add(path)
                continue
        if _RED_LINE_RE.match(line):
            if current_path is None:
                return None
            red_paths.add(current_path)
        elif _TEST_ID_RE.match(line):
            if current_path is None:
                return None
            test_id_paths.add(current_path)
        elif current_path is not None and current_path in failed and "\r" not in line:
            if _TIMEOUT_FOOTER_RE.match(line):
                structured_failure_paths.add(current_path)
            elif _TRACEBACK_RE.match(line):
                traceback_paths.add(current_path)
            elif current_path in traceback_paths and _ASSERTION_ERROR_RE.match(line):
                structured_failure_paths.add(current_path)
    if summary_count != 1 or not failed:
        return None
    if red_paths:
        return sorted(failed | red_paths)
    if test_id_paths:
        return sorted(failed | test_id_paths)
    if structured_failure_paths & summary_failed:
        return sorted(failed)
    return None


def extract_base_timings(text: str) -> dict[str, float]:
    """Extract max per-file duration from run_python_test_lane headers in base output."""
    timings: dict[str, float] = {}
    for line in text.splitlines():
        m = _TIMING_RE.match(line)
        if not m:
            continue
        path = m.group(1)
        try:
            secs = float(m.group(2))
        except ValueError:
            continue
        if secs < 0.0:
            continue
        prev = timings.get(path)
        if prev is None or secs > prev:
            timings[path] = secs
    return timings


def _digest_one_file(path_str: str) -> bytes:
    file_digest = getattr(hashlib, "file_digest", None)
    with open(path_str, "rb") as fh:
        if file_digest is not None:
            return file_digest(fh, "sha256").digest()
        h = hashlib.sha256()
        for chunk in iter(lambda: fh.read(262144), b""):
            h.update(chunk)
        return h.digest()


def _hash_tree(root: Path, subpaths: Sequence[str] | None = None) -> str | None:
    """Deterministic SHA-256 of directory contents (paths, modes, file bytes).

    Fails closed (returns None) on symlinks, missing roots, special files, or `.git` entries.
    """
    try:
        if not root.is_dir() or root.is_symlink():
            return None
        targets: list[tuple[Path, str]] = []
        if subpaths is None:
            targets.append((root, "."))
        else:
            for rel in subpaths:
                cand = root / rel
                if cand.is_symlink():
                    return None
                if cand.exists():
                    targets.append((cand, rel))
        entries: list[tuple[str, bytes, int, str]] = []
        for start_path, start_rel in targets:
            st = os.lstat(start_path)
            stack: list[tuple[str, str, int, bool]] = [(os.fspath(start_path), start_rel, st.st_mode, False)]
            while stack:
                path_str, rel_posix, mode, has_git = stack.pop()
                if has_git:
                    return None
                if stat.S_ISDIR(mode):
                    kind = b"d"
                    prefix = "" if rel_posix == "." else rel_posix + "/"
                    with os.scandir(path_str) as children:
                        child_rows = [
                            (e.name, e.path, e.stat(follow_symlinks=False).st_mode)
                            for e in children
                            if e.name != "__pycache__" and not e.name.endswith((".pyc", ".pyo"))
                        ]
                    child_rows.sort(key=lambda item: os.fsencode(item[0]), reverse=True)
                    for cname, cpath, cmode in child_rows:
                        stack.append((cpath, f"{prefix}{cname}", cmode, cname == ".git"))
                elif stat.S_ISREG(mode):
                    kind = b"f"
                else:
                    return None
                entries.append((rel_posix, kind, mode, path_str))

        reg_indices = [i for i, (_rel, kind, _m, _p) in enumerate(entries) if kind == b"f"]
        digests: dict[int, bytes] = {}
        if len(reg_indices) >= 16:
            workers = min(8, os.cpu_count() or 4)
            with ThreadPoolExecutor(max_workers=workers) as pool:
                for idx, dig in zip(reg_indices, pool.map(_digest_one_file, (entries[i][3] for i in reg_indices))):
                    digests[idx] = dig
        else:
            for idx in reg_indices:
                digests[idx] = _digest_one_file(entries[idx][3])

        hasher = hashlib.sha256()
        for idx, (rel_posix, kind, mode, _path_str) in enumerate(entries):
            hasher.update(os.fsencode(rel_posix))
            hasher.update(b"\x00")
            hasher.update(kind)
            hasher.update(stat.S_IMODE(mode).to_bytes(2, "big"))
            if kind == b"f":
                hasher.update(digests[idx])
        return hasher.hexdigest()
    except (OSError, RuntimeError):
        return None


# Closed `scripts/ci/*` script sets for self-contained commands wrapped by `new_red_only.sh`
# that never read `tests/` or `staged/`. Unlisted commands (including `python-tests-reading-changes`
# and `shell-guards-reading-changes`) fail safe to hashing the full overlay tree.
_SCOPED_COMMAND_OVERLAY_COMMON = (
    "scripts/ci/new_red_only.sh",
    "scripts/ci/new_red_only_base_cache.py",
    "scripts/ci/ci_process_tree.py",
    "scripts/ci/safe_log.py",
    "scripts/ci/ci_scratch.py",
    "scripts/ci/hashlib.sh",
)
_SCOPED_COMMAND_OVERLAY_MAP: dict[str, tuple[str, ...]] = {
    "scripts/ci/fast_gate_webviews_checks.py": (
        "scripts/ci/fast_gate_webviews_checks.py",
        "scripts/ci/webviews_affected.py",
        "scripts/ci/web-bundle-matrix.sh",
        "scripts/ci/ensure-web-bundles.sh",
    ),
    "scripts/ci/fast_gate_cargo_locks.py": (
        "scripts/ci/fast_gate_cargo_locks.py",
    ),
    "scripts/ci/react-apps-check-fleet.sh": (
        "scripts/ci/react-apps-check-fleet.sh",
        "scripts/ci/fast_gate_webviews_checks.py",
        "scripts/ci/run-webviews-tests.sh",
        "scripts/ci/webviews_prism_cache.py",
        "scripts/ci/webviews_affected.py",
        "scripts/ci/focused_tests.py",
        "scripts/ci/webviews_test_results.py",
        "scripts/ci/webviews_test_shards.py",
        "scripts/ci/react_doctor_gate.py",
        "scripts/ci/ensure-web-bundles.sh",
    ),
    "scripts/ci/webviews-tests-new-reds.sh": (
        "scripts/ci/webviews-tests-new-reds.sh",
        "scripts/ci/run-webviews-tests.sh",
        "scripts/ci/webviews_prism_cache.py",
        "scripts/ci/webviews_affected.py",
        "scripts/ci/focused_tests.py",
        "scripts/ci/webviews_test_results.py",
        "scripts/ci/webviews_test_shards.py",
        "scripts/ci/ensure-web-bundles.sh",
    ),
    "scripts/ci/lint-ios-conventions-diff.sh": (
        "scripts/ci/lint-ios-conventions-diff.sh",
    ),
}


def _command_scoped_overlay_paths(argv: Sequence[str], *, python_reader: bool) -> tuple[str, ...] | None:
    if python_reader or not argv:
        return None
    for tok in argv:
        norm = tok.lstrip("./")
        if norm in _SCOPED_COMMAND_OVERLAY_MAP:
            return tuple(sorted(set(_SCOPED_COMMAND_OVERLAY_COMMON) | set(_SCOPED_COMMAND_OVERLAY_MAP[norm])))
    return None


def _is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def compute_overlay_digest(
    cwd: Path,
    env: Mapping[str, str],
    *,
    relevant_paths: Sequence[str] | None = None,
) -> tuple[str, str] | None:
    """Compute (overlay_mode, overlay_digest) matching new_red_only.sh's lay_base_overlay()."""
    ci_stable = (env.get("CMUX_CI_STABLE_ROOT") or "").strip()
    land_wt = (env.get("CMUX_LAND_GATE_WORKTREE") or "").strip()
    try:
        cwd_real = os.path.realpath(str(cwd))
    except OSError:
        return None

    if ci_stable and land_wt and land_wt == cwd_real:
        stable_path = Path(ci_stable)
        if not all((stable_path / rel).is_dir() for rel in ("scripts/ci", "tests")):
            return None
        if relevant_paths is not None:
            scoped_subpaths = tuple(sorted(set(relevant_paths) | {"scripts/ci/staged_tests.py", "infra-only.txt"}))
            digest = _hash_tree(stable_path, scoped_subpaths)
        else:
            # staged_tests.overlay also reads infra-only.txt to exclude paths.
            digest = _hash_tree(stable_path, ("scripts/ci", "tests", "staged", "infra-only.txt"))
        return ("ci_stable", digest) if digest is not None else None

    land_overlay = (env.get("CMUX_LAND_GATE_CI_OVERLAY") or "").strip()
    if land_overlay:
        overlay_path = Path(land_overlay)
        if relevant_paths is not None:
            # CMUX_LAND_GATE_CI_OVERLAY is copied onto scripts/ci/; strip leading scripts/ci/ prefix.
            rel_subpaths = tuple(
                sorted(
                    p[len("scripts/ci/"):]
                    for p in relevant_paths
                    if p.startswith("scripts/ci/")
                )
            )
            digest = _hash_tree(overlay_path, rel_subpaths)
        else:
            digest = _hash_tree(overlay_path)
        return ("land_gate_overlay", digest) if digest is not None else None

    if env.get("GITHUB_ACTIONS") == "true":
        try:
            procs = [
                subprocess.Popen(cmd, cwd=str(cwd), stdout=subprocess.PIPE, stderr=subprocess.PIPE)
                for cmd in (
                    ["git", "diff", "-z", "--name-only", "--diff-filter=d", "HEAD", "--", "scripts/ci", "tests"],
                    ["git", "ls-files", "-z", "-o", "--exclude-standard", "--", "scripts/ci", "tests"],
                )
            ]
            paths: set[str] = set()
            for proc in procs:
                stdout, _stderr = proc.communicate(timeout=10)
                if proc.returncode != 0:
                    return None
                for raw in stdout.split(b"\x00"):
                    if raw:
                        paths.add(os.fsdecode(raw))
            verified_parents: set[str] = set()
            cwd_str = os.fspath(cwd)
            reg_items: list[tuple[str, int, str]] = []
            relevant_set = None if relevant_paths is None else frozenset(relevant_paths)
            for rel in sorted(paths):
                if _is_pycache_rel(rel):
                    continue
                fpath_str = os.path.join(cwd_str, rel)
                # lay_base_overlay uses shutil.copy2 (including the source mode,
                # and following symlinks). Never key a copied symlink as absent;
                # its target may be outside the known overlay, even through a parent.
                parent_rel = os.path.dirname(rel)
                if parent_rel not in verified_parents:
                    parent_path = os.path.join(cwd_str, parent_rel) if parent_rel else cwd_str
                    expected_parent = os.path.join(cwd_real, parent_rel) if parent_rel else cwd_real
                    if os.path.realpath(parent_path) != expected_parent:
                        return None
                    verified_parents.add(parent_rel)
                mode = os.lstat(fpath_str).st_mode
                if stat.S_ISLNK(mode):
                    return None
                if stat.S_ISDIR(mode):
                    continue
                if not stat.S_ISREG(mode):
                    return None
                if relevant_set is not None and rel not in relevant_set:
                    continue
                reg_items.append((rel, mode, fpath_str))
            if len(reg_items) >= 16:
                workers = min(8, os.cpu_count() or 4)
                with ThreadPoolExecutor(max_workers=workers) as pool:
                    file_digests = list(pool.map(_digest_one_file, (p for _r, _m, p in reg_items)))
            else:
                file_digests = [_digest_one_file(p) for _r, _m, p in reg_items]
            hasher = hashlib.sha256()
            for (rel, mode, _p), content_digest in zip(reg_items, file_digests):
                # A path ends at NUL; fixed-width mode and content digest delimit
                # each record even when the original file contains binary NULs.
                hasher.update(os.fsencode(rel))
                hasher.update(b"\x00")
                hasher.update(stat.S_IMODE(mode).to_bytes(2, "big"))
                hasher.update(content_digest)
            return ("gha_overlay", hasher.hexdigest())
        except (subprocess.SubprocessError, OSError, RuntimeError):
            return None

    return ("none", "")


def _file_sensitivity(path: Path) -> str:
    """Classify whether a test/script file depends on diff/head context.

    Returns:
      'none'  - pure tree check (depends only on base tree + overlay)
      'paths' - reads guard_delta / CI_PATHS_FILE / CMUX_GUARDS_BASE_SHA
      'head'  - reads CMUX_GUARDS_HEAD_SHA directly (non-boolean usage)
    """
    try:
        text = path.read_bytes().decode("utf-8", errors="replace")
    except OSError:
        return "head"
    if _HEAD_SHA_MARKER in text:
        # Allow only the purely boolean presence check (e.g. test_ci_workflow_file_size.py).
        lines_with_marker = [ln for ln in text.splitlines() if _HEAD_SHA_MARKER in ln and not ln.lstrip().startswith("#")]
        if any(not _HEAD_SHA_BOOL_ONLY_RE.search(ln) for ln in lines_with_marker):
            return "head"
    for marker in _DIFF_SENSITIVE_MARKERS:
        if marker in text:
            return "paths"
    return "none"


def _command_sensitivity(
    argv: Sequence[str],
    cwd: Path,
    *,
    python_reader: bool,
    narrowed_tests: Sequence[str] | None,
    overlay_roots: Sequence[Path] = (),
) -> str:
    """Inspect command args / referenced scripts for diff or head-SHA sensitivity."""
    def _resolve_file(rel: str) -> Path | None:
        for root in overlay_roots:
            cand = root / rel
            if cand.is_file():
                return cand
        cand = cwd / rel
        return cand if cand.is_file() else None

    if python_reader and narrowed_tests:
        sensitivity = "none"
        for rel in narrowed_tests:
            target = _resolve_file(rel)
            if target is None:
                return "head"
            s = _file_sensitivity(target)
            if s == "head":
                return "head"
            if s == "paths":
                sensitivity = "paths"
        return sensitivity

    # Check inline code arguments (-c / -e) for env-var references.
    for i, arg in enumerate(argv):
        if arg in ("-c", "-e") and i + 1 < len(argv):
            code = argv[i + 1]
            if _HEAD_SHA_MARKER in code:
                return "head"
            if any(m in code for m in _DIFF_SENSITIVE_MARKERS):
                return "paths"

    # Check any existing script/test files named in argv.
    sensitivity = "none"
    for arg in argv:
        if arg.startswith("-"):
            continue
        candidate = _resolve_file(arg)
        if candidate is not None:
            s = _file_sensitivity(candidate)
            if s == "head":
                return "head"
            if s == "paths":
                sensitivity = "paths"
    return sensitivity


def _read_changed_paths(cwd: Path, base_sha: str, head_sha: str, env: Mapping[str, str], argv: Sequence[str]) -> list[str] | None:
    """Read changed paths from --paths-file, $CI_PATHS_FILE, or git diff base..head."""
    paths_file = ""
    for i, arg in enumerate(argv):
        if arg == "--paths-file" and i + 1 < len(argv):
            paths_file = argv[i + 1]
            break
        if arg.startswith("--paths-file="):
            paths_file = arg.split("=", 1)[1]
            break
    if not paths_file:
        paths_file = (env.get("CI_PATHS_FILE") or "").strip()
    if paths_file:
        p = Path(paths_file)
        if p.is_file():
            try:
                return sorted({ln.strip() for ln in p.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()})
            except OSError:
                return None
    if not (_SHA40_RE.fullmatch(base_sha) and _SHA40_RE.fullmatch(head_sha)):
        return None
    try:
        proc = subprocess.run(
            ["git", "diff", "--name-only", f"{base_sha}..{head_sha}"],
            cwd=str(cwd),
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if proc.returncode != 0:
            return None
        return sorted({ln.strip() for ln in proc.stdout.splitlines() if ln.strip()})
    except (subprocess.SubprocessError, OSError):
        return None


def _canonical_argv(argv: Sequence[str], *, strip_reader_routing_flags: bool) -> list[str]:
    if not strip_reader_routing_flags:
        return list(argv)
    out: list[str] = []
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg in ("--shard", "--paths-file"):
            i += 2
            continue
        if arg.startswith("--shard=") or arg.startswith("--paths-file="):
            i += 1
            continue
        out.append(arg)
        i += 1
    return out


def platform_fingerprint(env: Mapping[str, str] | None = None) -> dict[str, str]:
    source = os.environ if env is None else env
    return {
        "platform": sys.platform,
        "machine": platform.machine(),
        "python": f"{sys.version_info.major}.{sys.version_info.minor}",
        "runner_os": (source.get("RUNNER_OS") or "").strip(),
        "runner_arch": (source.get("RUNNER_ARCH") or "").strip(),
    }


def compute_cache_key(
    *,
    base_sha: str,
    head_sha: str,
    step_name: str,
    argv: Sequence[str],
    wrapper_path: Path,
    head_out_path: Path | None,
    cwd: Path,
    env: Mapping[str, str] | None = None,
    platform_fp: Mapping[str, str] | None = None,
) -> tuple[str, dict[str, str]] | None:
    """Compute a 64-hex fail-closed cache key and component summary, or None if uncacheable."""
    source = os.environ if env is None else env
    if not _SHA40_RE.fullmatch(base_sha):
        return None
    if not argv:
        return None

    try:
        wrapper_digest = sha256_bytes(wrapper_path.read_bytes())
        helper_digest = sha256_bytes(Path(__file__).read_bytes())
    except OSError:
        return None

    py_reader = is_python_reader(step_name)
    scoped_overlay_paths = _command_scoped_overlay_paths(argv, python_reader=py_reader)
    overlay = compute_overlay_digest(cwd, source, relevant_paths=scoped_overlay_paths)
    if overlay is None:
        return None
    overlay_mode, overlay_digest = overlay

    script_and_overlay_digest = sha256_json({
        "wrapper": wrapper_digest,
        "helper": helper_digest,
        "overlay_mode": overlay_mode,
        "overlay_digest": overlay_digest,
    })
    exit_only = bool((source.get("NEW_RED_ONLY_EXIT_ONLY") or "").strip())
    narrowed_tests = extract_head_failed_paths(head_out_path) if (py_reader and head_out_path is not None) else None

    overlay_roots: list[Path] = []
    if overlay_mode == "ci_stable":
        overlay_roots.append(Path((source.get("CMUX_CI_STABLE_ROOT") or "").strip()))
    sensitivity = _command_sensitivity(
        argv,
        cwd,
        python_reader=py_reader,
        narrowed_tests=narrowed_tests,
        overlay_roots=overlay_roots,
    )

    if py_reader and narrowed_tests:
        if sensitivity == "head":
            if not _SHA40_RE.fullmatch(head_sha):
                return None
            narrowed_payload: dict[str, Any] = {
                "mode": "narrowed+head",
                "tests": narrowed_tests,
                "head_sha": head_sha,
            }
        elif sensitivity == "paths":
            changed_paths = _read_changed_paths(cwd, base_sha, head_sha, source, argv)
            if changed_paths is None:
                return None
            narrowed_payload = {
                "mode": "narrowed+paths",
                "tests": narrowed_tests,
                "changed_paths": changed_paths,
            }
        else:
            narrowed_payload = {"mode": "narrowed", "tests": narrowed_tests}
    elif py_reader:
        # Un-narrowed python_reader depends on changed_paths and covered tests.
        changed_paths = _read_changed_paths(cwd, base_sha, head_sha, source, argv)
        if changed_paths is None:
            return None
        covered_raw = (source.get("CI_COVERED_PYTHON_TESTS") or "").strip()
        covered: list[str] = []
        if covered_raw and source.get("CMUX_DEDUP_COVERED_TESTS", "1") != "0":
            cp = Path(covered_raw)
            if cp.is_file():
                try:
                    covered = sorted({ln.strip() for ln in cp.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()})
                except OSError:
                    return None
        narrowed_payload = {
            "mode": "un-narrowed",
            "changed_paths": changed_paths,
            "covered": covered,
        }
        if sensitivity == "head":
            if not _SHA40_RE.fullmatch(head_sha):
                return None
            narrowed_payload["head_sha"] = head_sha
    else:
        if sensitivity == "head":
            if not _SHA40_RE.fullmatch(head_sha):
                return None
            narrowed_payload = {"mode": "command+head", "head_sha": head_sha}
        elif sensitivity == "paths":
            changed_paths = _read_changed_paths(cwd, base_sha, head_sha, source, argv)
            if changed_paths is None:
                return None
            narrowed_payload = {"mode": "command+paths", "changed_paths": changed_paths}
        else:
            narrowed_payload = {"mode": "command"}

    narrowed_digest = sha256_json(narrowed_payload)

    can_share_shards = bool(py_reader and narrowed_tests and sensitivity == "none")
    step_class = "python-tests-reading-changes" if can_share_shards else step_name
    canon_argv = _canonical_argv(argv, strip_reader_routing_flags=can_share_shards)
    command_payload: dict[str, Any] = {
        "step_class": step_class,
        "python_reader": py_reader,
        "exit_only": exit_only,
        "argv": canon_argv,
    }
    if py_reader and not can_share_shards:
        command_payload["event_is_pr"] = source.get("GITHUB_EVENT_NAME", "pull_request") == "pull_request"
    command_digest = sha256_json(command_payload)

    fp = dict(platform_fingerprint(source) if platform_fp is None else platform_fp)
    fp_digest = sha256_json(fp)

    components = {
        "schema": str(CACHE_SCHEMA),
        "base_sha": base_sha,
        "overlay_script": script_and_overlay_digest,
        "command": command_digest,
        "narrowed_tests": narrowed_digest,
        "platform": fp_digest,
    }
    key = sha256_json(components)
    return key, components


def resolve_disk_cache_dir(env: Mapping[str, str] | None = None, *, create: bool = False) -> Path | None:
    source = os.environ if env is None else env
    explicit = (source.get("CMUX_NEW_RED_ONLY_BASE_CACHE_DIR") or "").strip()
    if explicit:
        cache_dir = Path(explicit)
    else:
        if "CMUX_CI_SHARED_CACHE_DIR" in source:
            shared = (source.get("CMUX_CI_SHARED_CACHE_DIR") or "").strip()
        else:
            shared = (source.get("CI_SHARED_CACHE_DIR") or "").strip()
        if shared:
            shared_path = Path(shared)
            if not shared_path.is_dir():
                return None
            cache_dir = shared_path / CACHE_SUBDIR
        else:
            # L3 fallback for runners without a host shared cache (e.g. pool-step-overflow / Blacksmith):
            # reuse ci_steps.py's job-scoped NEW_RED_ONLY_BASE_CACHE directory so concurrent steps,
            # shards, and retries share base verdicts instead of skipping with reason=unconfigured.
            job_base = (source.get("NEW_RED_ONLY_BASE_CACHE") or "").strip()
            if not job_base:
                return None
            job_base_path = Path(job_base)
            if job_base_path.is_symlink() or not job_base_path.is_dir():
                return None
            cache_dir = job_base_path / "verdict-cache"
    if cache_dir.is_symlink():
        return None
    if create:
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
        except OSError:
            return None
    if not cache_dir.is_dir():
        return None
    if not os.access(str(cache_dir), os.R_OK | os.W_OK):
        return None
    return cache_dir


def resolve_prism_socket(env: Mapping[str, str] | None = None) -> str | None:
    """Resolve prismd AF_UNIX socket respecting Rule #0 (Yield-If-Set)."""
    source = os.environ if env is None else env
    if "PRISM_DAEMON_SOCKET" in source:
        sock_path = source["PRISM_DAEMON_SOCKET"].strip()
    else:
        sock_path = (source.get("CMUX_PRISMD_SOCKET") or "").strip() or DEFAULT_PRISMD_SOCKET
    if not sock_path:
        return None
    try:
        st = os.stat(sock_path)
    except OSError:
        return None
    if not stat.S_ISSOCK(st.st_mode):
        return None
    return sock_path


def validate_entry(
    raw: bytes,
    *,
    expected_key: str,
    expected_base_sha: str,
    now: float | None = None,
    ttl_seconds: int = TTL_SECONDS,
) -> dict[str, Any] | None:
    """Strictly validate a cached verdict JSON payload (fail-closed)."""
    if not raw or len(raw) > DISK_MAX_BYTES:
        return None
    try:
        obj = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        return None
    if not isinstance(obj, dict):
        return None
    if type(obj.get("schema")) is not int or obj["schema"] != CACHE_SCHEMA:
        return None
    if obj.get("cache_key") != expected_key:
        return None
    if obj.get("base_sha") != expected_base_sha:
        return None
    base_rc = obj.get("base_rc")
    if type(base_rc) is not int or base_rc < 0 or base_rc >= 128 or base_rc == 124:
        return None
    red_lines = obj.get("red_lines")
    if not isinstance(red_lines, list) or not all(isinstance(line, str) for line in red_lines):
        return None
    timings = obj.get("timings")
    if not isinstance(timings, dict):
        return None
    clean_timings: dict[str, float] = {}
    for k, v in timings.items():
        if not isinstance(k, str) or not k or any(ch.isspace() for ch in k):
            return None
        if isinstance(v, bool) or not isinstance(v, (int, float)) or v < 0:
            return None
        clean_timings[k] = float(v)
    created_at = obj.get("created_at")
    if type(created_at) is not int:
        return None
    ts_now = time.time() if now is None else now
    if created_at > ts_now + CLOCK_SKEW_TOLERANCE_S:
        return None
    if ts_now - created_at > ttl_seconds:
        return None
    return {
        "schema": CACHE_SCHEMA,
        "cache_key": expected_key,
        "base_sha": expected_base_sha,
        "base_rc": base_rc,
        "red_lines": red_lines,
        "timings": clean_timings,
        "created_at": created_at,
    }


def _decode_chunked(data: bytes, max_bytes: int) -> bytes | None:
    out = bytearray()
    pos = 0
    n = len(data)
    while True:
        crlf = data.find(b"\r\n", pos)
        if crlf == -1:
            return None
        size_line = data[pos:crlf].split(b";", 1)[0].strip()
        try:
            chunk_len = int(size_line, 16)
        except ValueError:
            return None
        if chunk_len < 0:
            return None
        pos = crlf + 2
        if chunk_len == 0:
            return bytes(out)
        if len(out) + chunk_len > max_bytes or pos + chunk_len + 2 > n:
            return None
        out.extend(data[pos : pos + chunk_len])
        pos += chunk_len
        if data[pos : pos + 2] != b"\r\n":
            return None
        pos += 2


def _prism_http_request(
    sock_path: str,
    method: str,
    path: str,
    *,
    body: bytes | None = None,
    headers: Mapping[str, str] | None = None,
    timeout: float = PRISM_TIMEOUT_S,
    max_response_bytes: int = PRISM_AC_MAX_BYTES + 8192,
) -> tuple[int, bytes] | None:
    """Bounded HTTP/1.1 request over AF_UNIX to prismd."""
    deadline = time.monotonic() + max(0.01, timeout)
    req_lines = [f"{method} {path} HTTP/1.1", "Host: localhost", "Connection: close"]
    if headers:
        for k, v in headers.items():
            req_lines.append(f"{k}: {v}")
    payload = body if body is not None else b""
    if body is not None:
        req_lines.append(f"Content-Length: {len(payload)}")
    raw_req = ("\r\n".join(req_lines) + "\r\n\r\n").encode("ascii") + payload

    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return None
        sock.settimeout(remaining)
        sock.connect(sock_path)
        view = memoryview(raw_req)
        sent = 0
        while sent < len(raw_req):
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            sock.settimeout(remaining)
            n = sock.send(view[sent:])
            if n <= 0:
                return None
            sent += n
        chunks: list[bytes] = []
        total = 0
        while total <= max_response_bytes:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                return None
            sock.settimeout(remaining)
            chunk = sock.recv(8192)
            if not chunk:
                break
            chunks.append(chunk)
            total += len(chunk)
        if total > max_response_bytes:
            return None
    except (OSError, TimeoutError):
        return None
    finally:
        try:
            sock.close()
        except OSError:
            pass

    raw_resp = b"".join(chunks)
    head, sep, rest = raw_resp.partition(b"\r\n\r\n")
    if not sep:
        return None
    header_lines = head.split(b"\r\n")
    if not header_lines:
        return None
    parts = header_lines[0].decode("latin1", "replace").split(" ", 2)
    if len(parts) < 2 or not parts[1].isdigit():
        return None
    status = int(parts[1])
    resp_headers: dict[str, str] = {}
    for hline in header_lines[1:]:
        if b":" in hline:
            k, v = hline.split(b":", 1)
            resp_headers[k.decode("latin1", "replace").strip().lower()] = v.decode("latin1", "replace").strip()

    if resp_headers.get("transfer-encoding", "").lower() == "chunked":
        decoded = _decode_chunked(rest, PRISM_AC_MAX_BYTES)
        if decoded is None:
            return None
        return status, decoded
    if "content-length" in resp_headers:
        try:
            clen = int(resp_headers["content-length"])
        except ValueError:
            return None
        if clen < 0 or clen > PRISM_AC_MAX_BYTES or len(rest) < clen:
            return None
        return status, rest[:clen]
    if len(rest) > PRISM_AC_MAX_BYTES:
        return None
    return status, rest


def prism_get(
    sock_path: str,
    cache_key: str,
    *,
    expected_base_sha: str,
    timeout: float = PRISM_TIMEOUT_S,
    now: float | None = None,
    ttl_seconds: int = TTL_SECONDS,
) -> dict[str, Any] | None:
    if not _HEX64_RE.fullmatch(cache_key):
        return None
    resp = _prism_http_request(
        sock_path,
        "GET",
        f"/v1/ac/{PRISM_AC_SCOPE}/{cache_key}",
        timeout=timeout,
    )
    if resp is None:
        return None
    status, body = resp
    if status != 200:
        return None
    return validate_entry(
        body,
        expected_key=cache_key,
        expected_base_sha=expected_base_sha,
        now=now,
        ttl_seconds=ttl_seconds,
    )


def prism_put(
    sock_path: str,
    cache_key: str,
    payload: bytes,
    *,
    ttl_seconds: int = TTL_SECONDS,
    timeout: float = PRISM_TIMEOUT_S,
) -> bool:
    if not _HEX64_RE.fullmatch(cache_key):
        return False
    if not payload or len(payload) > PRISM_AC_MAX_BYTES:
        return False
    resp = _prism_http_request(
        sock_path,
        "PUT",
        f"/v1/ac/{PRISM_AC_SCOPE}/{cache_key}",
        body=payload,
        headers={
            "Content-Type": "application/json",
            "X-Prism-TTL-Seconds": str(int(ttl_seconds)),
        },
        timeout=timeout,
    )
    return resp is not None and resp[0] in (200, 201, 204)


def disk_get(
    cache_dir: Path,
    cache_key: str,
    *,
    expected_base_sha: str,
    now: float | None = None,
    ttl_seconds: int = TTL_SECONDS,
) -> dict[str, Any] | None:
    if not _HEX64_RE.fullmatch(cache_key):
        return None
    entry_path = cache_dir / f"{cache_key}.json"
    try:
        if entry_path.is_symlink() or not entry_path.is_file():
            return None
        st = entry_path.stat()
        if st.st_size <= 0 or st.st_size > DISK_MAX_BYTES:
            entry_path.unlink(missing_ok=True)
            return None
        raw = entry_path.read_bytes()
    except OSError:
        return None
    entry = validate_entry(
        raw,
        expected_key=cache_key,
        expected_base_sha=expected_base_sha,
        now=now,
        ttl_seconds=ttl_seconds,
    )
    if entry is None:
        try:
            entry_path.unlink(missing_ok=True)
        except OSError:
            pass
        return None
    try:
        os.utime(entry_path, None)
    except OSError:
        pass
    return entry


def prune_disk_cache(
    cache_dir: Path,
    *,
    max_entries: int = DISK_MAX_ENTRIES,
    ttl_seconds: int = TTL_SECONDS,
    stale_tmp_age_s: int = STALE_TMP_AGE_S,
    now: float | None = None,
) -> int:
    """Prune expired entries, stale tmp files, and surplus oldest entries."""
    ts_now = time.time() if now is None else now
    removed = 0
    live_entries: list[tuple[float, Path]] = []
    try:
        with os.scandir(cache_dir) as it:
            for dirent in it:
                name = dirent.name
                fpath = Path(dirent.path)
                try:
                    st = dirent.stat(follow_symlinks=False)
                except OSError:
                    continue
                if name.startswith(".tmp."):
                    if ts_now - st.st_mtime > stale_tmp_age_s:
                        try:
                            fpath.unlink(missing_ok=True)
                            removed += 1
                        except OSError:
                            pass
                    continue
                if not name.endswith(".json") or not stat.S_ISREG(st.st_mode):
                    continue
                if ts_now - st.st_mtime > ttl_seconds:
                    try:
                        fpath.unlink(missing_ok=True)
                        removed += 1
                    except OSError:
                        pass
                    continue
                live_entries.append((st.st_mtime, fpath))
    except OSError:
        return removed

    if max_entries >= 0 and len(live_entries) > max_entries:
        live_entries.sort(key=lambda item: item[0])
        surplus = len(live_entries) - max_entries
        for _, fpath in live_entries[:surplus]:
            try:
                fpath.unlink(missing_ok=True)
                removed += 1
            except OSError:
                pass
    return removed


def disk_put(
    cache_dir: Path,
    cache_key: str,
    payload: bytes,
    *,
    max_entries: int = DISK_MAX_ENTRIES,
    ttl_seconds: int = TTL_SECONDS,
) -> bool:
    if not _HEX64_RE.fullmatch(cache_key):
        return False
    if not payload or len(payload) > DISK_MAX_BYTES:
        return False
    final_path = cache_dir / f"{cache_key}.json"
    tmp_path = cache_dir / f".tmp.{cache_key[:12]}.{os.getpid()}.{secrets.token_hex(4)}"
    try:
        fd = os.open(str(tmp_path), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        try:
            fh = os.fdopen(fd, "wb")
        except Exception:
            os.close(fd)
            raise
        with fh:
            fh.write(payload)
            fh.flush()
        os.replace(str(tmp_path), str(final_path))
    except OSError:
        try:
            tmp_path.unlink(missing_ok=True)
        except OSError:
            pass
        return False
    prune_disk_cache(cache_dir, max_entries=max_entries, ttl_seconds=ttl_seconds)
    return True


def build_entry_payload(
    *,
    cache_key: str,
    base_sha: str,
    step_name: str,
    base_rc: int,
    red_lines: list[str],
    timings: dict[str, float],
    now: float | None = None,
) -> bytes | None:
    if not _HEX64_RE.fullmatch(cache_key) or not _SHA40_RE.fullmatch(base_sha):
        return None
    if type(base_rc) is not int or base_rc < 0 or base_rc >= 128 or base_rc == 124:
        return None
    payload_obj = {
        "schema": CACHE_SCHEMA,
        "cache_key": cache_key,
        "base_sha": base_sha,
        "step_name": step_name,
        "base_rc": base_rc,
        "red_lines": red_lines,
        "timings": timings,
        "created_at": int(time.time() if now is None else now),
    }
    raw = json.dumps(payload_obj, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(raw) > DISK_MAX_BYTES:
        return None
    return raw


def _write_meta(meta_path: Path, fields: Mapping[str, str]) -> None:
    lines = [f"{k}={v}\n" for k, v in fields.items()]
    meta_path.write_text("".join(lines), encoding="utf-8")


def _cmd_lookup(args: argparse.Namespace) -> int:
    started = time.monotonic()
    meta_path = Path(args.meta_file)
    if not cache_enabled():
        _write_meta(meta_path, {"status": "DISABLED"})
        return 0

    prism_sock = resolve_prism_socket()
    disk_dir = resolve_disk_cache_dir(create=False)
    # Also check whether disk cache can be created on write later (so we compute key on MISS).
    disk_writable_later = disk_dir is not None or resolve_disk_cache_dir(create=True) is not None
    backends: list[str] = []
    if prism_sock:
        backends.append("prismd")
    if disk_writable_later:
        backends.append("disk")
    if not backends:
        _write_meta(meta_path, {"status": "UNCONFIGURED"})
        print(f"[new-red-only] base-cache SKIP (reason=unconfigured base={args.base_sha[:12]})")
        return 0

    cwd = Path(args.cwd)
    head_out_path = Path(args.head_out) if args.head_out else None
    key_result = compute_cache_key(
        base_sha=args.base_sha,
        head_sha=args.head_sha or "",
        step_name=args.step_name,
        argv=args.cmd,
        wrapper_path=Path(args.wrapper),
        head_out_path=head_out_path,
        cwd=cwd,
    )
    if key_result is None:
        _write_meta(meta_path, {"status": "UNCACHEABLE"})
        print(f"[new-red-only] base-cache SKIP (reason=uncacheable base={args.base_sha[:12]})")
        return 0

    cache_key, _ = key_result
    hit_entry: dict[str, Any] | None = None
    hit_source = ""

    if prism_sock:
        hit_entry = prism_get(prism_sock, cache_key, expected_base_sha=args.base_sha)
        if hit_entry is not None:
            hit_source = "prismd"

    if hit_entry is None and disk_dir is not None:
        hit_entry = disk_get(disk_dir, cache_key, expected_base_sha=args.base_sha)
        if hit_entry is not None:
            hit_source = "disk"

    elapsed_ms = int((time.monotonic() - started) * 1000)
    if hit_entry is not None:
        red_lines_text = "".join(f"{ln}\n" for ln in hit_entry["red_lines"])
        timings_text = "".join(
            f"==> {path} ok in {secs:.3f}s\n" for path, secs in sorted(hit_entry["timings"].items())
        )
        Path(args.out_red_lines).write_text(red_lines_text, encoding="utf-8")
        Path(args.out_timings).write_text(timings_text, encoding="utf-8")
        _write_meta(
            meta_path,
            {
                "status": "HIT",
                "key": cache_key,
                "base_rc": str(hit_entry["base_rc"]),
                "source": hit_source,
            },
        )
        print(
            f"[new-red-only] base-cache HIT (source={hit_source} key={cache_key[:12]} "
            f"base={args.base_sha[:12]} base_rc={hit_entry['base_rc']} "
            f"red_lines={len(hit_entry['red_lines'])} elapsed={elapsed_ms}ms)"
        )
        return 0

    _write_meta(meta_path, {"status": "MISS", "key": cache_key})
    print(
        f"[new-red-only] base-cache MISS (key={cache_key[:12]} base={args.base_sha[:12]} "
        f"backends={','.join(backends)} elapsed={elapsed_ms}ms)"
    )
    return 0


def _cmd_put(args: argparse.Namespace) -> int:
    if not cache_enabled():
        return 0
    if not _HEX64_RE.fullmatch(args.key) or not _SHA40_RE.fullmatch(args.base_sha):
        return 0
    base_rc = args.base_rc
    if base_rc < 0 or base_rc >= 128 or base_rc == 124:
        print(f"[new-red-only] base-cache SKIP (reason=unclean_rc rc={base_rc} key={args.key[:12]})")
        return 0

    base_out_text = ""
    if args.base_out and Path(args.base_out).is_file():
        try:
            base_out_text = Path(args.base_out).read_bytes().decode("utf-8", errors="replace")
        except OSError:
            return 0

    if is_python_reader(args.step_name) and _BUDGET_SKIP_RE.search(base_out_text):
        print(f"[new-red-only] base-cache SKIP (reason=budget_skipped key={args.key[:12]})")
        return 0

    red_lines: list[str] = []
    if args.red_lines_file and Path(args.red_lines_file).is_file():
        try:
            raw_rl = Path(args.red_lines_file).read_text(encoding="utf-8", errors="replace")
            red_lines = raw_rl.splitlines()
        except OSError:
            return 0

    timings = extract_base_timings(base_out_text)
    payload = build_entry_payload(
        cache_key=args.key,
        base_sha=args.base_sha,
        step_name=args.step_name,
        base_rc=base_rc,
        red_lines=red_lines,
        timings=timings,
    )
    if payload is None:
        print(f"[new-red-only] base-cache SKIP (reason=payload_too_large key={args.key[:12]})")
        return 0

    stored: list[str] = []
    disk_dir = resolve_disk_cache_dir(create=True)
    if disk_dir is not None and disk_put(disk_dir, args.key, payload):
        stored.append("disk")
    prism_sock = resolve_prism_socket()
    if prism_sock is not None and prism_put(prism_sock, args.key, payload):
        stored.append("prismd")
    if stored:
        print(
            f"[new-red-only] base-cache PUT (stored={','.join(stored)} key={args.key[:12]} "
            f"base={args.base_sha[:12]} base_rc={base_rc} red_lines={len(red_lines)} "
            f"bytes={len(payload)})"
        )
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Fail-closed base-replay verdict cache helper.")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    p_lookup = sub.add_parser("lookup")
    p_lookup.add_argument("--base-sha", required=True)
    p_lookup.add_argument("--head-sha", default="")
    p_lookup.add_argument("--step-name", required=True)
    p_lookup.add_argument("--wrapper", required=True)
    p_lookup.add_argument("--head-out", default="")
    p_lookup.add_argument("--cwd", default=".")
    p_lookup.add_argument("--meta-file", required=True)
    p_lookup.add_argument("--out-red-lines", required=True)
    p_lookup.add_argument("--out-timings", required=True)
    p_lookup.add_argument("cmd", nargs=argparse.REMAINDER)

    p_put = sub.add_parser("put")
    p_put.add_argument("--key", required=True)
    p_put.add_argument("--base-sha", required=True)
    p_put.add_argument("--step-name", required=True)
    p_put.add_argument("--base-rc", required=True, type=int)
    p_put.add_argument("--red-lines-file", default="")
    p_put.add_argument("--base-out", default="")

    args = parser.parse_args(argv)
    if args.subcommand == "lookup":
        if args.cmd and args.cmd[0] == "--":
            args.cmd = args.cmd[1:]
        return _cmd_lookup(args)
    if args.subcommand == "put":
        return _cmd_put(args)
    return 2


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception:  # noqa: BLE001 - fail-closed: cache helper must never break new_red_only.sh
        raise SystemExit(0)
