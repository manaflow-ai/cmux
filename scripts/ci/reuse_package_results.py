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
import hashlib
import http.client
import io
import json
import socket
import stat
import subprocess
import sys
import time
import zipfile
from pathlib import Path
from typing import Callable, Iterable, Mapping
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
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_MAX_BODY_BYTES = 8192
_PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"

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


def _prism_repo_is_clean(repo: Path) -> bool:
    if not (repo / ".git").exists():
        return False
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "--untracked-files=normal"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return proc.returncode == 0 and proc.stdout.strip() == ""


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


def _prism_package_digest(package: str, input_key: str) -> str:
    payload = json.dumps(
        {"schema": _PRISM_PKG_AC_SCHEMA, "package": package, "input_key": input_key},
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    return hashlib.sha256(payload).hexdigest()


def _prism_ac_has(sock_path: str, digests: list[str]) -> set[str]:
    if not sock_path or not digests:
        return set()
    present: set[str] = set()
    prefix = f"{_PRISM_PKG_AC_SCOPE}/"
    unique = list(dict.fromkeys(digests))
    for i in range(0, len(unique), _PRISM_HAS_BATCH_SIZE):
        chunk = unique[i : i + _PRISM_HAS_BATCH_SIZE]
        body = json.dumps({"keys": [f"{prefix}{d}" for d in chunk]}, separators=(",", ":")).encode("utf-8")
        conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
        try:
            conn.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body)), "Connection": "close"},
            )
            resp = conn.getresponse()
            raw = resp.read(262144)
            if resp.status != 200:
                continue
            data = json.loads(raw.decode("utf-8"))
            raw_present = data.get("present") if isinstance(data, dict) else None
            if isinstance(raw_present, list):
                for item in raw_present:
                    if not isinstance(item, str):
                        continue
                    present.add(item[len(prefix):] if item.startswith(prefix) else item)
        except Exception:  # noqa: BLE001 - fail-open local cache
            continue
        finally:
            try:
                conn.close()
            except Exception:  # noqa: BLE001
                pass
    return present


def _prism_ac_get(sock_path: str, digest_hex: str, expected_package: str, expected_key: str) -> bool:
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_PKG_AC_SCOPE}/{digest_hex}", headers={"Connection": "close"})
        resp = conn.getresponse()
        raw = resp.read(_PRISM_MAX_BODY_BYTES + 4096)
        if resp.status != 200:
            return False
        data = json.loads(raw.decode("utf-8"))
        return (
            isinstance(data, dict)
            and data.get("schema") == _PRISM_PKG_AC_SCHEMA
            and data.get("ok") is True
            and data.get("package") == expected_package
            and data.get("input_key") == expected_key
        )
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_put(sock_path: str, digest_hex: str, package: str, input_key: str) -> bool:
    body = json.dumps(
        {
            "schema": _PRISM_PKG_AC_SCHEMA,
            "ok": True,
            "package": package,
            "input_key": input_key,
        },
        sort_keys=True,
        separators=(",", ":"),
    ).encode("utf-8")
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_PKG_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_PKG_AC_TTL_S),
                "Connection": "close",
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def prism_lookup_passes(sock_path: str, selected: list[str], keys: Mapping[str, str]) -> Passes:
    """Batch-probe local prismd L1 AC via 1-RTT POST /v1/ac/has for selected Swift package keys."""
    if not sock_path or not selected or not keys:
        return set()
    candidates: list[tuple[str, str, str]] = []
    for pkg in selected:
        key = keys.get(pkg)
        if isinstance(pkg, str) and isinstance(key, str) and key:
            candidates.append((pkg, key, _prism_package_digest(pkg, key)))
    if not candidates:
        return set()
    present = _prism_ac_has(sock_path, [d for _p, _k, d in candidates])
    if not present:
        return set()
    found: Passes = set()
    for pkg, key, digest_hex in candidates:
        if digest_hex in present and _prism_ac_get(sock_path, digest_hex, pkg, key):
            found.add((pkg, key))
    return found


def prism_record_passes(
    sock_path: str,
    keys: Mapping[str, str],
    passed_packages: Iterable[str],
    *,
    repo: Path | None = None,
    env: Mapping[str, str] | None = None,
) -> int:
    """Record verified Swift package passes in local prismd L1 AC (fail-closed on dirty trees/forks)."""
    if not sock_path or not keys or not _prism_write_allowed(env):
        return 0
    if repo is not None and not _prism_repo_is_clean(repo):
        return 0
    written = 0
    seen: set[str] = set()
    for pkg in passed_packages:
        if not isinstance(pkg, str) or not pkg or pkg in seen:
            continue
        seen.add(pkg)
        key = keys.get(pkg)
        if not isinstance(key, str) or not key:
            continue
        if _prism_ac_put(sock_path, _prism_package_digest(pkg, key), pkg, key):
            written += 1
    return written


def recorded_passes(repository: str, branch: str, current_run_id: int,
                    runs: Callable[[str], list[dict]],
                    artifacts: Callable[[int], list[dict]],
                    payload: Callable[[int], object]) -> Passes:
    """(package, key) pairs that earlier same-repository runs of `branch` published."""
    found: Passes = set()
    for run in runs(branch):
        if run["id"] == current_run_id or run["head_repository"]["full_name"] != repository:
            continue
        for artifact in artifacts(run["id"]):
            if artifact.get("expired") or not str(artifact.get("name", "")).startswith(ARTIFACT_PREFIX):
                continue
            passed = payload(artifact["id"])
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
    repo_clean = bool(prism_sock) and (repo is None or _prism_repo_is_clean(repo))
    prism_passes: Passes = set()
    if prism_sock and repo_clean:
        try:
            prism_passes = prism_lookup_passes(prism_sock, selected, keys)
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
        if gh_passes and prism_sock and repo_clean:
            _rem, gh_reused = split(remaining_after_prism, keys, gh_passes)
            if gh_reused:
                try:
                    prism_record_passes(prism_sock, keys, gh_reused, repo=None, env=env)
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
    parser.add_argument("--keys", type=Path, required=True, help="package_input_key.py output")
    parser.add_argument("--reused", type=Path, help="written with the reused packages")
    parser.add_argument("--repo", type=Path, default=Path.cwd(), help="git checkout root for clean-tree checks")
    parser.add_argument("--no-prism-cache", action="store_true", help="disable local prismd L1 Action Cache")
    parser.add_argument(
        "--record-packages",
        nargs="+",
        metavar="PACKAGE",
        help="record verified passing package keys to local prismd L1 AC and exit 0 (fail-open)",
    )
    args = parser.parse_args(list(argv))

    if args.record_packages:
        if args.no_prism_cache:
            return 0
        try:
            keys = json.loads(args.keys.read_text(encoding="utf-8"))
        except Exception:  # noqa: BLE001 - fail-open record
            return 0
        if isinstance(keys, dict):
            sock = _prism_resolve_socket()
            if sock:
                prism_record_passes(sock, keys, args.record_packages, repo=args.repo)
        return 0

    if args.selected is None or args.reused is None:
        parser.error("--selected and --reused are required unless --record-packages is given")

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
