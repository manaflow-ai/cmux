#!/usr/bin/env python3
"""Drop the selected Swift packages whose test inputs already passed on this branch.

swift-package-tests publishes the input key (package_input_key.py) of every
package that passed as the artifact swift-package-passed-<attempt>. A later
pull request run of the same branch reads the artifacts of its recent runs and
removes from the selection each package whose current key one of them names:
the package's tests would see exactly the inputs they passed with. A run that
failed still vouches for the packages that passed in it, which is what makes a
fix-up push after a red run test only what it can change.

Only runs from this repository's own branches count: a fork's run can rewrite
its workflow and publish anything. Reuse is optional, so any API error, a slow
API or a malformed artifact reuses nothing and every selected package runs.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import http.client
import io
import json
import platform
import posixpath
import re
import socket
import stat
import subprocess
import sys
import time
import zipfile
from pathlib import Path
from typing import Callable, Collection, Iterable, Mapping
from urllib.parse import urlencode
import os  # noqa: E402
try:
    import pwd
except ImportError:  # Windows
    pwd = None
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

ARTIFACT_PREFIX = "swift-package-passed-"
RUNS_TO_CHECK = 6
REQUEST_TIMEOUT_SECONDS = 10
LOOKUP_TIMEOUT_SECONDS = 45

_PRISM_PKG_AC_SCOPE = "ci-swift-package"
_PRISM_PKG_AC_SCHEMA = "cmux-swift-package-pass/v1"
_PRISM_PKG_AC_TTL_S = 604800
_PRISM_SUITE_AC_SCOPE = "ci-swift-suite"
_PRISM_SUITE_AC_SCHEMA = "cmux-swift-suite-pass/v1"
_PRISM_SUITE_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_MAX_BODY_BYTES = 8192
_PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
# Per-caller script closures under `_PRISM_OVERLAY_ROOTS` so unrelated `cmux-infra`
# overlay churn (bumps to `CI_INFRA_SHA` touching unrelated scripts/tests) does not
# invalidate Swift/iOS/UI prismd L1 Action Cache entries. Unknown or empty scopes fail
# safe to hashing every overlaid file under `_PRISM_OVERLAY_ROOTS`.
_PRISM_OVERLAY_COMMON_SWIFT = (
    "scripts/ci/reuse_package_results.py",
    "scripts/ci/ci_process_tree.py",
    "scripts/ci/swift-test-debug-info.sh",
    "scripts/ci/swiftpm-binary-module-guard.sh",
    "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
    "scripts/ci/github-egress-direct.sh",
    "scripts/ci/hashlib.sh",
)
_PRISM_OVERLAY_SCOPES: dict[str, frozenset[str]] = {
    "ui-shell-shoot": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/ui-shell-shoot.sh",
            "scripts/ci/select-ci-xcode.sh",
        )
    ),
    "package-test-lane": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/package-test-lane.sh",
            "scripts/ci/package_input_key.py",
            "scripts/ci/select_package_tests.py",
            "scripts/ci/run-swift-testing-suites.sh",
            "scripts/ci/run_swift_test_bundle.py",
            "scripts/ci/swift_static_suites.py",
            "scripts/ci/swift_test_product.py",
            "scripts/ci/swift_package_submodules.py",
            "scripts/ci/swift_suite_names_precheck.py",
            "scripts/ci/package-test-lane/swift_suite_outcomes.py",
            "scripts/ci/package_interface_fingerprint.py",
            "scripts/ci/require_swift_test_execution.py",
            "scripts/ci/compile_test_plan.py",
            "scripts/ci/hung_test_watchdog.py",
            "scripts/ci/run_with_timeout.py",
            "scripts/ci/ensure-web-bundles.sh",
            "scripts/ci/select-ci-xcode.sh",
            "scripts/ci/xcode-pins.txt",
            "scripts/ci/app_ffi_linux.py",
            "scripts/ci/ios_ffi_cache.py",
            "scripts/ci/swift-linux-packages.txt",
        )
    ),
    "swift-testing-suites": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/run-swift-testing-suites.sh",
            "scripts/ci/package_input_key.py",
            "scripts/ci/select_package_tests.py",
            "scripts/ci/run_swift_test_bundle.py",
            "scripts/ci/swift_static_suites.py",
            "scripts/ci/swift_test_product.py",
            "scripts/ci/swift_package_submodules.py",
            "scripts/ci/swift_suite_names_precheck.py",
            "scripts/ci/require_swift_test_execution.py",
            "scripts/ci/hung_test_watchdog.py",
            "scripts/ci/run_with_timeout.py",
            "scripts/ci/ensure-web-bundles.sh",
            "scripts/ci/select-ci-xcode.sh",
            "scripts/ci/xcode-pins.txt",
        )
    ),
    "ios-sim": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/cmux-next-ios-sim.sh",
            "scripts/ci/ios-sim-repo-fixtures.txt",
            "scripts/ci/ios_ffi_cache.py",
            "scripts/ci/ios_sim_test_filter.py",
            "scripts/ci/ios_sim_runtime.py",
            "scripts/ci/ios_sim_enospc.py",
            "scripts/ci/ios_kit_measured_alone.py",
            "scripts/ci/ios-dd-prune-embedded.sh",
            "scripts/ci/fleet-compilation-cache.sh",
            "scripts/ci/lib/fleet-cache-fallback.sh",
            "scripts/ci/sim_proc_bound.py",
            "scripts/ci/select-ci-xcode.sh",
            "scripts/ci/xcode-pins.txt",
        )
    ),
    "mac-fallback": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/swift-mac-fallback-rerun.sh",
            "scripts/ci/package_input_key.py",
            "scripts/ci/select_package_tests.py",
            "scripts/ci/ios_ffi_cache.py",
            "scripts/ci/select-ci-xcode.sh",
            "scripts/ci/xcode-pins.txt",
        )
    ),
    "swift-portable": frozenset(
        _PRISM_OVERLAY_COMMON_SWIFT
        + (
            "scripts/ci/feat-parity-check.sh",
            "scripts/ci/package_input_key.py",
            "scripts/ci/select_package_tests.py",
            "scripts/ci/swift-linux-packages.txt",
        )
    ),
}


def _prism_scope_relevant_paths(overlay_scope: str | None) -> frozenset[str] | None:
    if not overlay_scope:
        return None
    return _PRISM_OVERLAY_SCOPES.get(overlay_scope.strip())


_PRISM_WEBVIEWS_PACKAGES = frozenset({
    "Packages/macOS/CmuxNext",
    "Packages/macOS/CmuxNativeSidebarGallery",
})
_PRISM_CMUX_TUI_PACKAGES = frozenset({
    "Packages/macOS/CmuxNext",
})

Passes = set[tuple[str, str]]


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.settimeout(self.timeout)
        sock.connect(self._sock_path)
        self.sock = sock


class _PrismUnixSession:
    """Reusable HTTP/1.1 keep-alive connection over AF_UNIX to prismd (auto-reconnects once on EOF)."""

    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        self._sock_path = sock_path
        self._timeout = timeout
        self._conn: _PrismUnixConn | None = None

    def close(self) -> None:
        if self._conn is not None:
            try:
                self._conn.close()
            except Exception:  # noqa: BLE001
                pass
            self._conn = None

    def __enter__(self) -> "_PrismUnixSession":
        return self

    def __exit__(self, *_exc: object) -> None:
        self.close()

    def request(
        self,
        method: str,
        path: str,
        *,
        body: bytes | None = None,
        headers: dict[str, str] | None = None,
        max_read: int = 65536,
    ) -> tuple[int, bytes] | None:
        req_headers = dict(headers) if headers else {}
        req_headers.setdefault("Connection", "keep-alive")
        for attempt in range(2):
            conn = self._conn
            reused = conn is not None
            if conn is None:
                conn = _PrismUnixConn(self._sock_path, timeout=self._timeout)
                self._conn = conn
            try:
                conn.request(method, path, body=body, headers=req_headers)
                resp = conn.getresponse()
                raw = resp.read(max_read + 1)
                if len(raw) > max_read or resp.will_close:
                    self.close()
                return resp.status, raw[:max_read]
            except (
                http.client.RemoteDisconnected,
                http.client.BadStatusLine,
                http.client.CannotSendRequest,
                http.client.ResponseNotReady,
                BrokenPipeError,
                ConnectionResetError,
                EOFError,
            ):
                self.close()
                if reused and attempt == 0:
                    continue
                return None
            except Exception:  # noqa: BLE001
                self.close()
                return None
        return None



def _prism_is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip() == "1":
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if (e.get("CMUX_PACKAGE_REUSE_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.settimeout(timeout_s)
    try:
        sock.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            sock.close()
        except OSError:
            pass


def _prism_resolve_socket(env: Mapping[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "" as explicit disable.
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    cmux_sock = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if cmux_sock:
        candidates.append(cmux_sock)
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = (e.get("HOME") or "").strip()
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append(_PRISM_DEFAULT_SOCKET)
    xdg_runtime = (e.get("XDG_RUNTIME_DIR") or "").strip()
    if xdg_runtime:
        candidates.append(os.path.join(xdg_runtime, "cmux-prismd", "prismd.sock"))
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if _prism_probe_socket(cand):
            return cand
    return ""


def _prism_is_overlay_rel(rel: str) -> bool:
    norm = rel.rstrip("/")
    for root in _PRISM_OVERLAY_ROOTS:
        if norm == root or norm.startswith(root + "/"):
            return True
    return False


def _prism_is_pycache_rel(rel: str) -> bool:
    parts = rel.rstrip("/").split("/")
    return "__pycache__" in parts or parts[-1].endswith((".pyc", ".pyo"))


def _prism_hash_file(full: Path) -> str | None:
    try:
        return hashlib.sha256(full.read_bytes()).hexdigest()
    except OSError:
        return None


def _prism_repo_overlay_digest(
    repo: Path,
    *,
    relevant_paths: Collection[str] | None = None,
) -> str | None:
    """Return '' when clean (or when only unrelated overlay files are dirty under `relevant_paths`),
    a sha256 digest when only ci-stable overlay roots (`scripts/ci`, `tests`) are modified/untracked/deleted
    (regular files only, no symlinks), or None on any other dirty path/symlink/error."""
    if not (repo / ".git").exists():
        return None
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    if not proc.stdout:
        return ""
    records: dict[str, str] = {}
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return None
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if not _prism_is_overlay_rel(rel):
            return None
        if code == "??" and _prism_is_pycache_rel(rel):
            continue
        records[rel] = code
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return None
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not _prism_is_overlay_rel(orig):
                return None
            records.setdefault(orig, code)
    if not records:
        return ""
    try:
        repo_real = os.path.realpath(str(repo))
    except OSError:
        return None
    relevant_set = None if relevant_paths is None else frozenset(relevant_paths)
    verified_parents: set[str] = set()
    selected_entries: list[tuple[str, str, tuple[Path, str] | None]] = []
    files_to_hash: list[Path] = []
    for rel in sorted(records):
        code = records[rel]
        parent_rel = os.path.dirname(rel)
        if parent_rel not in verified_parents:
            parent_path = os.path.join(str(repo), parent_rel) if parent_rel else str(repo)
            expected_parent = os.path.join(repo_real, parent_rel) if parent_rel else repo_real
            try:
                if os.path.realpath(parent_path) != expected_parent:
                    return None
            except OSError:
                return None
            verified_parents.add(parent_rel)
        full = repo / rel
        in_scope = relevant_set is None or rel in relevant_set
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            if in_scope:
                selected_entries.append((rel, code, None))
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        if not in_scope:
            continue
        mode_str = f"{stat.S_IMODE(st.st_mode):04o}"
        selected_entries.append((rel, code, (full, mode_str)))
        files_to_hash.append(full)
    if not selected_entries:
        return ""
    digests = [_prism_hash_file(full) for full in files_to_hash]
    h = hashlib.sha256()
    dig_idx = 0
    for rel, code, info in selected_entries:
        if info is None:
            h.update(rel.encode("utf-8") + b"\0" + code.encode("ascii") + b"\0deleted\n")
            continue
        _full, mode_str = info
        file_dig = digests[dig_idx]
        dig_idx += 1
        if file_dig is None:
            return None
        h.update(
            rel.encode("utf-8")
            + b"\0"
            + code.encode("ascii")
            + b"\0"
            + mode_str.encode("ascii")
            + b"\0"
            + file_dig.encode("ascii")
            + b"\n"
        )
    return h.hexdigest()


def _prism_repo_is_clean(repo: Path) -> bool:
    return _prism_repo_overlay_digest(repo) is not None


def _prism_write_allowed(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_PACKAGE_REUSE_PRISM_WRITE") or "1").strip().lower() in ("0", "false", "off", "no"):
        return False
    if e.get("GITHUB_ACTIONS") == "true" and (e.get("GITHUB_EVENT_NAME") or "").startswith("pull_request"):
        event_path = (e.get("GITHUB_EVENT_PATH") or "").strip()
        repo = (e.get("GITHUB_REPOSITORY") or "").strip()
        if not event_path or not repo:
            return False
        try:
            event = json.loads(Path(event_path).read_text(encoding="utf-8"))
            head_repo = event["pull_request"]["head"]["repo"]["full_name"]
        except (OSError, ValueError, KeyError, TypeError):
            return False
        if head_repo != repo:
            return False
    return True


def _prism_package_digest(package: str, input_key: str, *, overlay_digest: str = "") -> str:
    doc = {"schema": _PRISM_PKG_AC_SCHEMA, "package": package, "input_key": input_key}
    if overlay_digest:
        doc["overlay_digest"] = overlay_digest
    payload = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def _prism_ac_has(
    sock_path: str,
    digests: list[str],
    *,
    scope: str = _PRISM_PKG_AC_SCOPE,
    session: _PrismUnixSession | None = None,
) -> set[str]:
    if not sock_path or not digests:
        return set()
    present: set[str] = set()
    prefix = f"{scope}/"
    unique = list(dict.fromkeys(digests))
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(unique), _PRISM_HAS_BATCH_SIZE):
            chunk = unique[i : i + _PRISM_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [f"{prefix}{d}" for d in chunk]}, separators=(",", ":")).encode("utf-8")
            res = active.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
                max_read=262144,
            )
            if res is None or res[0] != 200:
                continue
            try:
                data = json.loads(res[1].decode("utf-8"))
            except Exception:  # noqa: BLE001
                continue
            raw_present = data.get("present") if isinstance(data, dict) else None
            if isinstance(raw_present, list):
                for item in raw_present:
                    if not isinstance(item, str):
                        continue
                    present.add(item[len(prefix):] if item.startswith(prefix) else item)
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_package: str,
    expected_key: str,
    *,
    expected_overlay_digest: str = "",
    session: _PrismUnixSession | None = None,
) -> bool:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_PKG_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 4096,
        )
        if res is None or res[0] != 200:
            return False
        data = json.loads(res[1].decode("utf-8"))
        return (
            isinstance(data, dict)
            and data.get("schema") == _PRISM_PKG_AC_SCHEMA
            and data.get("ok") is True
            and data.get("package") == expected_package
            and data.get("input_key") == expected_key
            and (data.get("overlay_digest") or "") == expected_overlay_digest
        )
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    package: str,
    input_key: str,
    *,
    overlay_digest: str = "",
    session: _PrismUnixSession | None = None,
) -> bool:
    doc = {
        "schema": _PRISM_PKG_AC_SCHEMA,
        "ok": True,
        "package": package,
        "input_key": input_key,
    }
    if overlay_digest:
        doc["overlay_digest"] = overlay_digest
    body = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_PKG_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_PKG_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def prism_lookup_passes(
    sock_path: str,
    selected: list[str],
    keys: Mapping[str, str],
    *,
    overlay_digest: str = "",
) -> Passes:
    """Batch-probe local prismd L1 AC via 1-RTT POST /v1/ac/has for selected Swift package keys."""
    if not sock_path or not selected or not keys:
        return set()
    candidates: list[tuple[str, str, str]] = []
    for pkg in selected:
        key = keys.get(pkg)
        if isinstance(pkg, str) and isinstance(key, str) and key:
            candidates.append((pkg, key, _prism_package_digest(pkg, key, overlay_digest=overlay_digest)))
    if not candidates:
        return set()
    with _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) as session:
        present = _prism_ac_has(sock_path, [d for _p, _k, d in candidates], session=session)
        if not present:
            return set()
        found: Passes = set()
        for pkg, key, digest_hex in candidates:
            if digest_hex in present and _prism_ac_get(
                sock_path, digest_hex, pkg, key, expected_overlay_digest=overlay_digest, session=session
            ):
                found.add((pkg, key))
        return found


def prism_record_passes(
    sock_path: str,
    keys: Mapping[str, str],
    passed_packages: Iterable[str],
    *,
    repo: Path | None = None,
    env: Mapping[str, str] | None = None,
    overlay_digest: str | None = None,
    overlay_scope: str = "",
) -> int:
    """Record verified Swift package passes in local prismd L1 AC (fail-closed on dirty trees/forks)."""
    if not sock_path or not keys or not _prism_write_allowed(env):
        return 0
    if repo is not None:
        od = _prism_repo_overlay_digest(repo, relevant_paths=_prism_scope_relevant_paths(overlay_scope))
        if od is None:
            return 0
        if overlay_digest is not None and od != overlay_digest:
            return 0
        effective_overlay = od
    else:
        effective_overlay = overlay_digest or ""
    written = 0
    seen: set[str] = set()
    with _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) as session:
        for pkg in passed_packages:
            if not isinstance(pkg, str) or not pkg or pkg in seen:
                continue
            seen.add(pkg)
            key = keys.get(pkg)
            if not isinstance(key, str) or not key:
                continue
            if _prism_ac_put(
                sock_path,
                _prism_package_digest(pkg, key, overlay_digest=effective_overlay),
                pkg,
                key,
                overlay_digest=effective_overlay,
                session=session,
            ):
                written += 1
    return written


def _prism_suite_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return True
    if (e.get("CMUX_SUITE_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_SWIFT_RETRY_FAILED") or "").strip() == "1":
        return True
    if (e.get("FULL_SUITE") or "").strip().lower() == "true":
        return True
    # Live GUI/display evidence steps must always execute on-screen.
    if (e.get("CMUX_TEST_REQUIRE_GUI") or "").strip() == "1":
        return True
    if (e.get("CMUX_CI_DISPLAY_ROUTED") or "").strip() == "1":
        return True
    # Caller injected an external cmux-tui binary outside git HEAD.
    if (e.get("CMUX_NEXT_TUI_TREE_PATH") or "").strip():
        return True
    return False


def _suite_package_name(package_dir: str) -> str | None:
    norm = package_dir.strip().strip("/")
    parts = norm.split("/")
    if len(parts) != 3 or parts[0] != "Packages" or any(not p or p in (".", "..") for p in parts):
        return None
    return parts[2]


_SWIFTPM_PKG_PATH_RE = re.compile(r'\.package\s*\([^)]*?\bpath\s*:\s*"([^"]+)"', re.DOTALL)
_SWIFTPM_REL_PATH_RE = re.compile(r'\bpath\s*:\s*"(\.\./[^"]+)"')
_LOCAL_CLOSURE_SCRIPTS = (
    "scripts/ci/ui-shell-shoot.sh",
    "scripts/ci/package-test-lane.sh",
    "scripts/ci/swift-test-debug-info.sh",
    "scripts/ci/reuse_package_results.py",
    "scripts/ci/cmux-next-ios-sim.sh",
)


def _git_cat_file_batch_blobs(repo: Path, specs: list[str]) -> dict[str, bytes | None] | None:
    """Fetch multiple git blobs in a single `git cat-file --batch` subprocess."""
    if not specs:
        return {}
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "cat-file", "--batch"],
            input=("\n".join(specs) + "\n").encode("utf-8"),
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    raw = proc.stdout
    pos = 0
    total = len(raw)
    out: dict[str, bytes | None] = {}
    for spec in specs:
        nl = raw.find(b"\n", pos)
        if nl == -1:
            return None
        header = raw[pos:nl]
        pos = nl + 1
        if header.endswith(b" missing") or header.endswith(b" ambiguous"):
            out[spec] = None
            continue
        parts = header.split()
        if len(parts) != 3:
            return None
        obj_type = parts[1]
        try:
            size = int(parts[2])
        except ValueError:
            return None
        if size < 0 or pos + size > total:
            return None
        content = raw[pos : pos + size]
        pos += size
        if pos < total and raw[pos : pos + 1] == b"\n":
            pos += 1
        out[spec] = content if obj_type == b"blob" else None
    return out


def _local_swiftpm_closure_key(repo: Path, package_dir: str) -> str | None:
    """Compute a sound git-tree closure digest for any standalone SwiftPM package (e.g.
    `Prototypes/UiLayerHost` or `cmux-next-ios/CmuxMobileKit`) by recursively walking
    local `.package(path: ...)` and external `../` path references from `HEAD`."""
    norm = package_dir.strip().strip("/")
    if not norm or norm.startswith("/"):
        return None
    segs = norm.split("/")
    if any(not s or s in (".", "..") for s in segs):
        return None

    fixtures_rel = "scripts/ci/ios-sim-repo-fixtures.txt"
    want_fixtures = norm == "cmux-next-ios/CmuxMobileKit"
    fixtures_blob: bytes | None = None
    frontier = [norm]
    visited_dirs: set[str] = set()
    extra_paths: set[str] = set()
    first_wave = True
    while frontier:
        batch_dirs: list[str] = []
        seen_wave: set[str] = set()
        for cur in frontier:
            if cur not in visited_dirs and cur not in seen_wave:
                seen_wave.add(cur)
                batch_dirs.append(cur)
        if not batch_dirs:
            break
        specs = [f"HEAD:{cur}/Package.swift" for cur in batch_dirs]
        fx_spec = f"HEAD:{fixtures_rel}"
        if first_wave and want_fixtures:
            specs.append(fx_spec)
        fetched = _git_cat_file_batch_blobs(repo, specs)
        if fetched is None:
            return None
        if first_wave and want_fixtures:
            fixtures_blob = fetched.get(fx_spec)
        first_wave = False
        next_frontier: list[str] = []
        for cur in batch_dirs:
            blob = fetched.get(f"HEAD:{cur}/Package.swift")
            if blob is None:
                return None
            visited_dirs.add(cur)
            manifest = blob.decode("utf-8", errors="replace")
            for match in _SWIFTPM_PKG_PATH_RE.finditer(manifest):
                dep = posixpath.normpath(posixpath.join(cur, match.group(1)))
                if dep in ("", ".", "..") or dep.startswith("../") or dep.startswith("/"):
                    return None
                if dep not in visited_dirs:
                    next_frontier.append(dep)
            for match in _SWIFTPM_REL_PATH_RE.finditer(manifest):
                ext = posixpath.normpath(posixpath.join(cur, match.group(1)))
                if ext in ("", ".", "..") or ext.startswith("../") or ext.startswith("/"):
                    return None
                extra_paths.add(ext)
        frontier = next_frontier

    if any(d in _PRISM_WEBVIEWS_PACKAGES for d in visited_dirs):
        extra_paths.add("webviews")
    if any(d in _PRISM_CMUX_TUI_PACKAGES for d in visited_dirs):
        extra_paths.add("cmux-tui")
    if want_fixtures and fixtures_blob is not None:
        # CmuxMobileKit tests read repository fixture files named in scripts/ci/ios-sim-repo-fixtures.txt.
        extra_paths.add(fixtures_rel)
        for raw_line in fixtures_blob.decode("utf-8", errors="replace").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#"):
                continue
            fx = posixpath.normpath(line.strip("/"))
            if fx in ("", ".", "..") or fx.startswith("../") or fx.startswith("/"):
                return None
            extra_paths.add(fx)

    sorted_dirs = sorted(visited_dirs)
    sorted_extra = sorted(p for p in extra_paths if p not in visited_dirs)
    specs = [f"HEAD:{d}" for d in sorted_dirs]
    specs.extend(f"HEAD:{p}" for p in sorted_extra)
    specs.extend(f"HEAD:{s}" for s in _LOCAL_CLOSURE_SCRIPTS)
    try:
        batch = run_bounded(
            ["git", "-C", str(repo), "cat-file", "--batch-check=%(objecttype) %(objectname)"],
            input="\n".join(specs) + "\n",
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if batch.returncode != 0:
        return None
    lines = batch.stdout.splitlines()
    if len(lines) != len(specs):
        return None

    n_dirs = len(sorted_dirs)
    n_extra = len(sorted_extra)
    tree_sigs: list[list[str]] = []
    for d, line in zip(sorted_dirs, lines[:n_dirs]):
        if line.endswith(" missing") or not line.startswith("tree "):
            return None
        tree_sigs.append([d, line.split()[1]])

    extra_sigs: list[list[str]] = []
    for p, line in zip(sorted_extra, lines[n_dirs : n_dirs + n_extra]):
        if line.endswith(" missing"):
            return None
        parts = line.split()
        if len(parts) < 2:
            return None
        extra_sigs.append([p, f"{parts[0]}:{parts[1]}"])

    script_sigs: list[list[str]] = []
    for s, line in zip(_LOCAL_CLOSURE_SCRIPTS, lines[n_dirs + n_extra :]):
        if line.endswith(" missing"):
            script_sigs.append([s, "missing"])
        else:
            parts = line.split()
            if len(parts) < 2:
                return None
            script_sigs.append([s, f"{parts[0]}:{parts[1]}"])

    doc = {
        "schema": "swiftpm-local-closure/v1",
        "root": norm,
        "trees": tree_sigs,
        "extra": extra_sigs,
        "scripts": script_sigs,
    }
    return hashlib.sha256(json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()


def _suite_git_rev_parse(repo: Path, rev: str) -> str | None:
    try:
        proc = run_bounded(
            ["git", "-C", str(repo), "rev-parse", "--verify", "--quiet", rev],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    out = proc.stdout.strip()
    return out if (proc.returncode == 0 and out) else None


def _suite_toolchain_identity(env: Mapping[str, str] | None = None) -> list[str] | None:
    e = os.environ if env is None else env
    sys_name = platform.system()
    cmds: list[list[str]] = [["swift", "--version"]]
    if sys_name == "Darwin":
        cmds.extend((
            ["xcodebuild", "-version"],
            ["xcrun", "--show-sdk-build-version"],
            ["sw_vers", "-productVersion"],
        ))
    parts: list[str] = [sys_name, platform.machine()]
    if sys_name != "Darwin":
        parts.append(platform.release())
    env_copy = dict(e)

    def _run_probe(cmd: list[str]) -> str | None:
        try:
            proc = run_bounded(cmd, env=env_copy, capture_output=True, text=True, timeout=5, check=False)
        except (OSError, subprocess.SubprocessError):
            return None
        val = proc.stdout.strip()
        if proc.returncode != 0 or not val:
            return None
        return val

    if len(cmds) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=len(cmds)) as pool:
            vals = list(pool.map(_run_probe, cmds))
    else:
        vals = [_run_probe(cmds[0])]
    if any(v is None for v in vals):
        return None
    parts.extend(v for v in vals if v is not None)
    return parts


def _prism_suite_digest(
    package_dir: str,
    package_key: str,
    flt: str,
    *,
    overlay_digest: str,
    extra_trees: Mapping[str, str],
    toolchain: list[str],
    config: Mapping[str, str],
) -> str:
    doc = {
        "schema": _PRISM_SUITE_AC_SCHEMA,
        "package_dir": package_dir,
        "package_key": package_key,
        "filter": flt,
        "overlay_digest": overlay_digest,
        "extra_trees": dict(sorted(extra_trees.items())),
        "toolchain": toolchain,
        "config": dict(sorted(config.items())),
    }
    payload = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def _prism_suite_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_package_dir: str,
    expected_filter: str,
    expected_overlay_digest: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_SUITE_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 4096,
        )
        if res is None or res[0] != 200:
            return False
        data = json.loads(res[1].decode("utf-8"))
        return (
            isinstance(data, dict)
            and data.get("schema") == _PRISM_SUITE_AC_SCHEMA
            and data.get("ok") is True
            and data.get("package_dir") == expected_package_dir
            and data.get("filter") == expected_filter
            and (data.get("overlay_digest") or "") == expected_overlay_digest
        )
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _prism_suite_ac_put(
    sock_path: str,
    digest_hex: str,
    package_dir: str,
    flt: str,
    overlay_digest: str,
    *,
    session: _PrismUnixSession | None = None,
) -> bool:
    doc = {
        "schema": _PRISM_SUITE_AC_SCHEMA,
        "ok": True,
        "package_dir": package_dir,
        "filter": flt,
        "overlay_digest": overlay_digest,
    }
    body = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_SUITE_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_SUITE_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def prism_suite_check(
    repo: Path,
    package_dir: str,
    filters: list[str],
    state_file: Path,
    *,
    suite_config: str = "debug",
    suite_debug_info: str = "",
    suite_index_store: str = "",
    suite_sanitize: str = "",
    overlay_scope: str = "",
    no_prism_cache: bool = False,
    env: Mapping[str, str] | None = None,
    toolchain_probe: Callable[[Mapping[str, str] | None], list[str] | None] | None = None,
    package_key_fn: Callable[[Path, str], str | None] | None = None,
) -> list[str]:
    """Check local prismd L1 AC for concrete Swift suite filters; persist key state for `--suite-record`."""
    e = os.environ if env is None else env
    if no_prism_cache or _prism_suite_disabled(e):
        return []
    pkg_name = _suite_package_name(package_dir)
    concrete = [f for f in filters if f and not f.startswith("each:")]
    if not concrete:
        return []
    sock_path = _prism_resolve_socket(e)
    if not sock_path:
        return []
    overlay_digest = _prism_repo_overlay_digest(repo, relevant_paths=_prism_scope_relevant_paths(overlay_scope))
    if overlay_digest is None:
        return []
    extra_trees: dict[str, str] = {}
    if package_dir in _PRISM_WEBVIEWS_PACKAGES:
        wv_tree = _suite_git_rev_parse(repo, "HEAD:webviews")
        if not wv_tree:
            return []
        extra_trees["webviews"] = wv_tree
    if package_dir in _PRISM_CMUX_TUI_PACKAGES:
        tui_tree = _suite_git_rev_parse(repo, "HEAD:cmux-tui")
        if not tui_tree:
            return []
        extra_trees["cmux-tui"] = tui_tree
    probe_fn = _suite_toolchain_identity if toolchain_probe is None else toolchain_probe
    toolchain = probe_fn(e)
    if not toolchain:
        return []
    if package_key_fn is not None:
        pkg_key = package_key_fn(repo, pkg_name or package_dir)
    elif pkg_name is not None:
        try:
            import package_input_key  # noqa: PLC0415

            pkg_key = package_input_key.package_keys(repo, [pkg_name], [], revision="HEAD").get(pkg_name)
        except Exception:  # noqa: BLE001 - fail-open
            pkg_key = None
    else:
        pkg_key = _local_swiftpm_closure_key(repo, package_dir)
    if not pkg_key:
        return []

    cfg = {
        "configuration": suite_config or "debug",
        "debug_info": suite_debug_info,
        "index_store": suite_index_store,
        "sanitize": suite_sanitize,
        "developer_dir": (e.get("DEVELOPER_DIR") or "").strip(),
        "sdkroot": (e.get("SDKROOT") or "").strip(),
    }
    filter_digests: dict[str, str] = {}
    for flt in concrete:
        if flt not in filter_digests:
            filter_digests[flt] = _prism_suite_digest(
                package_dir,
                pkg_key,
                flt,
                overlay_digest=overlay_digest,
                extra_trees=extra_trees,
                toolchain=toolchain,
                config=cfg,
            )
    try:
        state_file.write_text(
            json.dumps(
                {
                    "schema": _PRISM_SUITE_AC_SCHEMA,
                    "package_dir": package_dir,
                    "overlay_digest": overlay_digest,
                    "overlay_scope": overlay_scope,
                    "digests": filter_digests,
                },
                sort_keys=True,
                separators=(",", ":"),
            )
            + "\n",
            encoding="utf-8",
        )
    except OSError:
        pass

    ordered_digests = list(dict.fromkeys(filter_digests.values()))
    with _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) as session:
        present = _prism_ac_has(sock_path, ordered_digests, scope=_PRISM_SUITE_AC_SCOPE, session=session)
        if not present:
            return []
        hits: list[str] = []
        for flt in concrete:
            dig = filter_digests[flt]
            if dig in present and _prism_suite_ac_get(
                sock_path, dig, package_dir, flt, overlay_digest, session=session
            ):
                hits.append(flt)
        return hits


def prism_suite_record(
    repo: Path,
    state_file: Path,
    passed_filters: Iterable[str],
    *,
    no_prism_cache: bool = False,
    env: Mapping[str, str] | None = None,
) -> int:
    """Record cleanly passing Swift suite filters to local prismd L1 AC (fail-closed on mutation/forks)."""
    e = os.environ if env is None else env
    if no_prism_cache or _prism_suite_disabled(e) or not _prism_write_allowed(e):
        return 0
    sock_path = _prism_resolve_socket(e)
    if not sock_path:
        return 0
    try:
        state = json.loads(state_file.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    if not isinstance(state, dict) or state.get("schema") != _PRISM_SUITE_AC_SCHEMA:
        return 0
    package_dir = state.get("package_dir")
    expected_overlay = state.get("overlay_digest")
    raw_scope = state.get("overlay_scope")
    overlay_scope = raw_scope if isinstance(raw_scope, str) else ""
    digests = state.get("digests")
    if not isinstance(package_dir, str) or not isinstance(expected_overlay, str) or not isinstance(digests, dict):
        return 0
    current_overlay = _prism_repo_overlay_digest(repo, relevant_paths=_prism_scope_relevant_paths(overlay_scope))
    if current_overlay is None or current_overlay != expected_overlay:
        return 0
    written = 0
    seen: set[str] = set()
    with _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) as session:
        for flt in passed_filters:
            if not isinstance(flt, str) or not flt or flt in seen:
                continue
            seen.add(flt)
            dig = digests.get(flt)
            if not isinstance(dig, str) or not dig:
                continue
            if _prism_suite_ac_put(sock_path, dig, package_dir, flt, expected_overlay, session=session):
                written += 1
    return written


def recorded_passes(repository: str, branch: str, current_run_id: int,
                    runs: Callable[[str], list[dict]],
                    artifacts: Callable[[int], list[dict]],
                    payload: Callable[[int], object]) -> Passes:
    """(package, key) pairs that earlier same-repository runs of `branch` published."""
    qualifying = [
        run for run in runs(branch)
        if run["id"] != current_run_id and run["head_repository"]["full_name"] == repository
    ]
    if len(qualifying) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(qualifying))) as pool:
            artifact_lists = list(pool.map(lambda r: artifacts(r["id"]), qualifying))
    else:
        artifact_lists = [artifacts(r["id"]) for r in qualifying]

    artifact_ids: list[int] = []
    for items in artifact_lists:
        for artifact in items:
            if artifact.get("expired") or not str(artifact.get("name", "")).startswith(ARTIFACT_PREFIX):
                continue
            artifact_ids.append(artifact["id"])

    if len(artifact_ids) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(artifact_ids))) as pool:
            payloads = list(pool.map(payload, artifact_ids))
    else:
        payloads = [payload(aid) for aid in artifact_ids]

    found: Passes = set()
    for passed in payloads:
        if isinstance(passed, dict):
            found.update((package, key) for package, key in passed.items()
                         if isinstance(package, str) and isinstance(key, str))
    return found


def split(selected: list[str], keys: dict[str, str], passes: Passes) -> tuple[list[str], list[str]]:
    """(packages still to test, packages reused), each in selection order."""
    reused = [package for package in selected if package in keys and (package, keys[package]) in passes]
    return [package for package in selected if package not in reused], reused


def apply(selected_file: Path, keys_file: Path, lookup: Callable[[], Passes]) -> list[str]:
    """Rewrite `selected_file` without the reused packages and return them."""
    selected = [line for line in selected_file.read_text(encoding="utf-8").splitlines() if line]
    try:
        keys = json.loads(keys_file.read_text(encoding="utf-8"))
        passes = lookup()
    except Exception as error:  # noqa: BLE001 - reuse is optional; run everything
        print(f"Package result lookup failed, testing every selected package: {error}", file=sys.stderr)
        return []
    remaining, reused = split(selected, keys, passes)
    if reused:
        selected_file.write_text("".join(f"{package}\n" for package in remaining), encoding="utf-8")
    return reused


def github(repository: str) -> tuple[Callable[[str], list[dict]], Callable[[int], list[dict]], Callable[[int], object]]:
    deadline = time.monotonic() + LOOKUP_TIMEOUT_SECONDS

    def call(path: str) -> bytes:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("package result lookup deadline reached")
        return run_bounded(["gh", "api", path], timeout=min(REQUEST_TIMEOUT_SECONDS, remaining), stdout=subprocess.PIPE, check=True).stdout

    def runs(branch: str) -> list[dict]:
        query = urlencode({"event": "pull_request", "branch": branch, "per_page": RUNS_TO_CHECK + 1})
        return json.loads(call(f"repos/{repository}/actions/workflows/ci.yml/runs?{query}"))["workflow_runs"]

    def artifacts(run_id: int) -> list[dict]:
        query = urlencode({"per_page": 100})
        return json.loads(call(f"repos/{repository}/actions/runs/{run_id}/artifacts?{query}"))["artifacts"]

    def payload(artifact_id: int) -> object:
        with zipfile.ZipFile(io.BytesIO(call(f"repos/{repository}/actions/artifacts/{artifact_id}/zip"))) as archive:
            return json.loads(archive.read("passed-packages.json"))

    return runs, artifacts, payload


def apply_with_prism(
    selected_file: Path,
    keys_file: Path,
    github_lookup: Callable[[], Passes] | None,
    *,
    repo: Path | None = None,
    overlay_scope: str = "",
    no_prism_cache: bool = False,
    env: Mapping[str, str] | None = None,
) -> tuple[list[str], set[str]]:
    """Rewrite `selected_file` without reused packages (local prismd L1 first, then optional GitHub fallback).

    Returns `(reused_in_order, prism_reused_set)`. Any lookup error fails open cleanly.
    """
    selected = [line for line in selected_file.read_text(encoding="utf-8").splitlines() if line]
    if not selected:
        return [], set()
    try:
        keys = json.loads(keys_file.read_text(encoding="utf-8"))
    except Exception as error:  # noqa: BLE001 - reuse is optional; run everything
        print(f"Package result lookup failed, testing every selected package: {error}", file=sys.stderr)
        return [], set()
    if not isinstance(keys, dict):
        return [], set()

    prism_sock = "" if no_prism_cache else _prism_resolve_socket(env)
    overlay_digest: str | None = None
    if prism_sock:
        overlay_digest = (
            "" if repo is None else _prism_repo_overlay_digest(repo, relevant_paths=_prism_scope_relevant_paths(overlay_scope))
        )
    prism_passes: Passes = set()
    if prism_sock and overlay_digest is not None:
        try:
            prism_passes = prism_lookup_passes(prism_sock, selected, keys, overlay_digest=overlay_digest)
        except Exception:  # noqa: BLE001 - fail-open local cache
            prism_passes = set()

    remaining_after_prism, prism_reused = split(selected, keys, prism_passes)
    prism_reused_set = set(prism_reused)

    gh_passes: Passes = set()
    if remaining_after_prism and github_lookup is not None:
        try:
            gh_passes = github_lookup()
        except Exception as error:  # noqa: BLE001 - reuse is optional; run remaining packages
            print(f"Package result lookup failed, testing remaining selected packages: {error}", file=sys.stderr)
            gh_passes = set()
        if gh_passes and prism_sock and overlay_digest is not None:
            _rem, gh_reused = split(remaining_after_prism, keys, gh_passes)
            if gh_reused:
                try:
                    prism_record_passes(
                        prism_sock, keys, gh_reused, repo=None, env=env, overlay_digest=overlay_digest
                    )
                except Exception:  # noqa: BLE001 - fail-open backfill
                    pass

    all_passes = prism_passes | gh_passes
    remaining, reused = split(selected, keys, all_passes)
    if reused:
        selected_file.write_text("".join(f"{package}\n" for package in remaining), encoding="utf-8")
    return reused, prism_reused_set


def main(argv: Iterable[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--repository", default="")
    parser.add_argument("--branch", default="")
    parser.add_argument("--current-run-id", type=int, default=0)
    parser.add_argument("--selected", type=Path, help="selected packages, one per line; rewritten")
    parser.add_argument("--keys", type=Path, help="package_input_key.py output")
    parser.add_argument("--reused", type=Path, help="written with the reused packages")
    parser.add_argument("--repo", type=Path, default=Path.cwd(), help="git checkout root for clean-tree checks")
    parser.add_argument("--no-prism-cache", action="store_true", help="disable local prismd L1 Action Cache")
    parser.add_argument(
        "--record-packages",
        nargs="+",
        metavar="PACKAGE",
        help="record verified passing package keys to local prismd L1 AC and exit 0 (fail-open)",
    )
    parser.add_argument("--suite-check", action="store_true", help="probe local prismd L1 AC for Swift suite filters")
    parser.add_argument("--suite-record", nargs="+", metavar="FILTER", help="record cleanly passing Swift suite filters")
    parser.add_argument("--package", default="", help="package directory (Packages/<platform>/<Name>) for --suite-check")
    parser.add_argument("--state", type=Path, help="state file connecting --suite-check and --suite-record")
    parser.add_argument("--hits-out", type=Path, help="output file receiving cached suite filters, one per line")
    parser.add_argument("--filter", action="append", default=[], help="suite filter to check (repeatable)")
    parser.add_argument("--suite-config", default="debug")
    parser.add_argument("--suite-debug-info", default="")
    parser.add_argument("--suite-index-store", default="")
    parser.add_argument("--suite-sanitize", default="")
    parser.add_argument(
        "--overlay-scope",
        default="",
        help="named scripts/ci overlay closure (e.g. ui-shell-shoot, package-test-lane) so unrelated overlay churn preserves prismd hits",
    )
    args = parser.parse_args(list(argv))

    if args.suite_check:
        if not args.package or args.state is None:
            return 0
        hits = prism_suite_check(
            args.repo,
            args.package,
            args.filter,
            args.state,
            suite_config=args.suite_config,
            suite_debug_info=args.suite_debug_info,
            suite_index_store=args.suite_index_store,
            suite_sanitize=args.suite_sanitize,
            overlay_scope=args.overlay_scope,
            no_prism_cache=args.no_prism_cache,
        )
        if args.hits_out is not None:
            try:
                args.hits_out.write_text("".join(f"{flt}\n" for flt in hits), encoding="utf-8")
            except OSError:
                pass
        if hits:
            print(
                f"Swift suite prismd L1 AC ({args.package}): {len(hits)} of {len(args.filter)} "
                f"filter(s) reused (scope={_PRISM_SUITE_AC_SCOPE})."
            )
        return 0

    if args.suite_record:
        if args.state is None:
            return 0
        prism_suite_record(args.repo, args.state, args.suite_record, no_prism_cache=args.no_prism_cache)
        return 0

    if args.record_packages:
        if args.no_prism_cache or args.keys is None:
            return 0
        try:
            keys = json.loads(args.keys.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001 - fail-open record
            return 0
        if isinstance(keys, dict):
            sock = _prism_resolve_socket()
            if sock:
                prism_record_passes(sock, keys, args.record_packages, repo=args.repo, overlay_scope=args.overlay_scope)
        return 0

    if args.keys is None or args.selected is None or args.reused is None:
        parser.error("--keys, --selected and --reused are required unless --record-packages/--suite-* is given")

    gh_lookup: Callable[[], Passes] | None = None
    if args.repository and args.branch:
        def _lookup() -> Passes:
            return recorded_passes(args.repository, args.branch, args.current_run_id, *github(args.repository))
        gh_lookup = _lookup

    reused, prism_reused = apply_with_prism(
        args.selected,
        args.keys,
        gh_lookup,
        repo=args.repo,
        overlay_scope=args.overlay_scope,
        no_prism_cache=args.no_prism_cache,
    )
    args.reused.write_text("".join(f"{package}\n" for package in reused), encoding="utf-8")
    for package in reused:
        if package in prism_reused:
            print(f"{package}: these inputs already passed (prismd); not testing again.")
        else:
            print(f"{package}: these inputs already passed on this branch; not testing again.")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
