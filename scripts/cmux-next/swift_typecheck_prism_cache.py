#!/usr/bin/env python3
"""Fail-open, cross-commit, overlay-aware local prismd L1 AC for swift-isolation-typecheck.sh."""

from __future__ import annotations

import argparse
import base64
from collections.abc import Mapping
import hashlib
import http.client
import json
import os
from pathlib import Path
import platform
import posixpath
import re
import socket
import stat
import subprocess
import sys
import tempfile
import time

try:
    import pwd
except ImportError:  # pragma: no cover
    pwd = None

_PRISM_SCOPE = "ci-swift-typecheck"
_PRISM_SCHEMA = "cmux-swift-typecheck-pass/v1"
_PRISM_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_MAX_BODY_BYTES = 8192
_PRISM_DEFAULT_SOCKET = "/run/cmux-prismd/prismd.sock"
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")
_LOCAL_PKG_PATH_RE = re.compile(r'\.package\s*\([^)]*?path\s*:\s*"([^"]+)"', re.DOTALL)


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
    if (e.get("CMUX_SWIFT_TYPECHECK_NO_PRISM_CACHE") or "").strip().lower() in ("1", "true", "yes"):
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


_LOCAL_CACHE_MAX_ENTRIES = 2048


def _local_cache_is_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return True
    if (e.get("CMUX_SWIFT_TYPECHECK_NO_LOCAL_CACHE") or "").strip().lower() in ("1", "true", "yes", "on"):
        return True
    # Preserve Rule #0 explicit disable when PRISM_DAEMON_SOCKET is explicitly set to "".
    if "PRISM_DAEMON_SOCKET" in e and not (e.get("PRISM_DAEMON_SOCKET") or "").strip():
        return True
    return False


def _local_cache_resolve_dir(env: Mapping[str, str] | None = None) -> str:
    e = os.environ if env is None else env
    if _local_cache_is_disabled(e):
        return ""
    if "CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR" in e:
        explicit = (e.get("CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR") or "").strip()
        return explicit
    fleet_cache = "/Users/Shared/cmux-build-fleet/cache"
    if os.path.isdir(fleet_cache) and os.access(fleet_cache, os.W_OK | os.X_OK):
        return os.path.join(fleet_cache, "swift-typecheck-ac")
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    base_home = real_home or (e.get("HOME") or "").strip()
    if platform.system() == "Darwin":
        if base_home:
            return os.path.join(base_home, "Library", "Caches", "cmux-next-ci", "swift-typecheck-ac")
        return ""
    xdg = (e.get("XDG_CACHE_HOME") or "").strip()
    if xdg:
        return os.path.join(xdg, "cmux-next-ci", "swift-typecheck-ac")
    if base_home:
        return os.path.join(base_home, ".cache", "cmux-next-ci", "swift-typecheck-ac")
    return ""


def _local_cache_entry_path(cache_dir: str, digest_hex: str) -> Path:
    return Path(cache_dir) / digest_hex[:2] / f"{digest_hex}.json"


def _local_ac_get(
    cache_dir: str,
    digest_hex: str,
    expected_pair: str,
    expected_input_key: str,
    expected_overlay_digest: str = "",
    now: float | None = None,
) -> bool:
    if not cache_dir or not digest_hex:
        return False
    entry_path = _local_cache_entry_path(cache_dir, digest_hex)
    try:
        st = entry_path.stat()
        if st.st_size <= 0 or st.st_size > _PRISM_MAX_BODY_BYTES:
            return False
        doc = json.loads(entry_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return False
    if not isinstance(doc, dict):
        return False
    if doc.get("schema") != _PRISM_SCHEMA:
        return False
    if doc.get("pair") != expected_pair or doc.get("input_key") != expected_input_key:
        return False
    if str(doc.get("overlay_digest") or "") != str(expected_overlay_digest or ""):
        return False
    expires_at = doc.get("expires_at")
    cur_now = time.time() if now is None else now
    if not isinstance(expires_at, (int, float)) or expires_at <= cur_now:
        try:
            entry_path.unlink()
        except OSError:
            pass
        return False
    return True


def _local_ac_prune(cache_root: Path, max_entries: int = _LOCAL_CACHE_MAX_ENTRIES) -> None:
    try:
        entries: list[tuple[float, Path]] = []
        for path in cache_root.glob("*/*.json"):
            try:
                entries.append((path.stat().st_mtime, path))
            except OSError:
                continue
        if len(entries) <= max_entries:
            return
        entries.sort(key=lambda item: item[0])
        for _, victim in entries[: len(entries) - max_entries]:
            try:
                victim.unlink()
            except OSError:
                pass
    except OSError:
        pass


def _local_ac_put(
    cache_dir: str,
    digest_hex: str,
    pair: str,
    input_key: str,
    overlay_digest: str = "",
    now: float | None = None,
) -> None:
    if not cache_dir or not digest_hex:
        return
    entry_path = _local_cache_entry_path(cache_dir, digest_hex)
    cur_now = time.time() if now is None else now
    doc: dict[str, object] = {
        "schema": _PRISM_SCHEMA,
        "pair": pair,
        "input_key": input_key,
        "expires_at": cur_now + _PRISM_TTL_S,
    }
    if overlay_digest:
        doc["overlay_digest"] = overlay_digest
    payload = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    tmp_path = ""
    try:
        entry_path.parent.mkdir(parents=True, exist_ok=True)
        fd, tmp_path = tempfile.mkstemp(prefix=".tmp-", suffix=".json", dir=str(entry_path.parent))
        try:
            os.write(fd, payload)
        finally:
            os.close(fd)
        os.replace(tmp_path, entry_path)
        tmp_path = ""
    except OSError:
        if tmp_path:
            try:
                os.unlink(tmp_path)
            except OSError:
                pass
        return
    # Opportunistic bounded prune (~1/32 writes) to avoid scanning on every write.
    if int(digest_hex[:2], 16) < 8:
        _local_ac_prune(Path(cache_dir))


def _prism_is_overlay_rel(rel: str) -> bool:
    norm = rel.rstrip("/")
    for root in _PRISM_OVERLAY_ROOTS:
        if norm == root or norm.startswith(root + "/"):
            return True
    return False


def _prism_repo_overlay_digest(repo: Path) -> str | None:
    """Return ' when clean, sha256 when only ci-stable overlay roots are dirty, else None."""
    if not (repo / ".git").exists():
        return None
    try:
        proc = subprocess.run(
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
    verified_parents: set[str] = set()
    h = hashlib.sha256()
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
        try:
            st = os.lstat(full)
        except FileNotFoundError:
            h.update(rel.encode("utf-8") + b"\0" + code.encode("ascii") + b"\0deleted\n")
            continue
        except OSError:
            return None
        if not stat.S_ISREG(st.st_mode):
            return None
        try:
            file_dig = hashlib.sha256(full.read_bytes()).hexdigest()
        except OSError:
            return None
        mode_str = f"{stat.S_IMODE(st.st_mode):04o}"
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


def _prism_write_allowed(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_SWIFT_TYPECHECK_PRISM_WRITE") or "1").strip().lower() in ("0", "false", "off", "no"):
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


def _prism_ac_has(sock_path: str, digests: list[str]) -> set[str]:
    if not sock_path or not digests:
        return set()
    present: set[str] = set()
    prefix = f"{_PRISM_SCOPE}/"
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
                    if isinstance(item, str):
                        present.add(item[len(prefix):] if item.startswith(prefix) else item)
        except Exception:
            continue
        finally:
            try:
                conn.close()
            except Exception:
                pass
    return present


def _prism_ac_get(
    sock_path: str,
    digest_hex: str,
    expected_pair: str,
    expected_key: str,
    *,
    expected_overlay_digest: str = "",
) -> bool:
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_SCOPE}/{digest_hex}", headers={"Connection": "close"})
        resp = conn.getresponse()
        raw = resp.read(_PRISM_MAX_BODY_BYTES + 4096)
        if resp.status != 200:
            return False
        data = json.loads(raw.decode("utf-8"))
        return (
            isinstance(data, dict)
            and data.get("schema") == _PRISM_SCHEMA
            and data.get("ok") is True
            and data.get("pair") == expected_pair
            and data.get("input_key") == expected_key
            and (data.get("overlay_digest") or "") == expected_overlay_digest
        )
    except Exception:
        return False
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    pair: str,
    input_key: str,
    *,
    overlay_digest: str = "",
) -> bool:
    doc = {
        "schema": _PRISM_SCHEMA,
        "ok": True,
        "pair": pair,
        "input_key": input_key,
    }
    if overlay_digest:
        doc["overlay_digest"] = overlay_digest
    body = json.dumps(doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_TTL_S),
                "Connection": "close",
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except Exception:
        return False
    finally:
        try:
            conn.close()
        except Exception:
            pass


def _normalize_build_flags(flags: list[str]) -> list[str]:
    out: list[str] = []
    skip_next = False
    for f in flags:
        if skip_next:
            skip_next = False
            continue
        if f in ("--jobs", "-j"):
            skip_next = True
            continue
        if f.startswith("--jobs="):
            continue
        out.append(f)
    return out


def _swift_version_text(env: Mapping[str, str]) -> str | None:
    b64 = env.get("CMUX_SWIFTPM__SWIFT_VERSION_B64", "")
    if b64:
        try:
            return base64.b64decode(b64).decode("utf-8", errors="replace").strip()
        except Exception:
            pass
    try:
        proc = subprocess.run(["swift", "--version"], capture_output=True, text=True, timeout=10, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    return (proc.stdout + proc.stderr).strip()


def _git_rev_parse_batch(repo: Path, specs: list[str]) -> dict[str, str | None]:
    if not specs:
        return {}
    unique = list(dict.fromkeys(specs))
    # Use git cat-file --batch-check with %(objectname) for O(1) multi-spec resolution without failing on missing paths.
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "cat-file", "--batch-check=%(objectname)"],
            input="\n".join(unique) + "\n",
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return {s: None for s in unique}
    if proc.returncode != 0:
        return {s: None for s in unique}
    lines = proc.stdout.splitlines()
    if len(lines) != len(unique):
        return {s: None for s in unique}
    out: dict[str, str | None] = {}
    for spec, line in zip(unique, lines):
        if line.endswith(" missing") or not re.fullmatch(r"[0-9a-f]{40}", line):
            out[spec] = None
        else:
            out[spec] = line
    return out


def _collect_local_package_deps(repo: Path, pkg: str) -> list[str] | None:
    visited: set[str] = set()
    queue = [pkg.rstrip("/")]
    deps: list[str] = []
    while queue:
        cur = queue.pop(0)
        if cur in visited:
            continue
        visited.add(cur)
        manifest = repo / cur / "Package.swift"
        if not manifest.is_file():
            return None
        try:
            text = manifest.read_text(encoding="utf-8", errors="replace")
        except OSError:
            return None
        for rel_dep in _LOCAL_PKG_PATH_RE.findall(text):
            joined = posixpath.normpath(posixpath.join(cur, rel_dep))
            if joined == "." or joined.startswith("../") or joined.startswith("/"):
                return None
            if joined not in visited:
                deps.append(joined)
                queue.append(joined)
    return sorted(set(deps))


def _load_target_closures(repo: Path, pkg: str) -> dict[str, frozenset[str]] | None:
    graph_path = repo / pkg / "ci-target-graph.json"
    if not graph_path.is_file():
        return None
    try:
        data = json.loads(graph_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None
    targets = data.get("targets")
    if not isinstance(targets, dict):
        return None
    memo: dict[str, frozenset[str]] = {}

    def closure(name: str, stack: tuple[str, ...] = ()) -> frozenset[str]:
        if name in memo:
            return memo[name]
        if name in stack:
            return frozenset()
        entry = targets.get(name)
        if not isinstance(entry, dict):
            return frozenset()
        acc: set[str] = set()
        for dep in entry.get("targets") or ():
            if isinstance(dep, str):
                acc.add(dep)
                acc.update(closure(dep, stack + (name,)))
        res = frozenset(acc)
        memo[name] = res
        return res

    for t in targets:
        closure(t)
    return memo


def _file_sha256(path: Path) -> str:
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return ""


def _compute_entries(
    repo: Path,
    pairs: list[str],
    *,
    flags: list[str],
    overlay_digest: str,
    env: Mapping[str, str],
) -> dict[str, dict[str, str]]:
    swift_ver = _swift_version_text(env)
    if not swift_ver:
        return {}
    script_dir = Path(__file__).resolve().parent
    common_env = {
        "schema": _PRISM_SCHEMA,
        "os": platform.system(),
        "arch": platform.machine(),
        "swift_version": swift_ver,
        "developer_dir": env.get("DEVELOPER_DIR", ""),
        "sdkroot": env.get("SDKROOT", ""),
        "flags": _normalize_build_flags(flags),
        "typecheck_sh_sha": _file_sha256(script_dir / "swift-isolation-typecheck.sh"),
        "cache_py_sha": _file_sha256(Path(__file__).resolve()),
    }

    pkgs = sorted({p.split(":", 1)[0] for p in pairs if ":" in p})
    pkg_local_deps: dict[str, list[str] | None] = {pkg: _collect_local_package_deps(repo, pkg) for pkg in pkgs}
    pkg_closures: dict[str, dict[str, frozenset[str]] | None] = {pkg: _load_target_closures(repo, pkg) for pkg in pkgs}

    # Collect all git object specs needed in one batch call.
    specs: list[str] = []
    for pkg in pkgs:
        specs.append(f"HEAD:{pkg}")
        specs.append(f"HEAD:{pkg}/Package.swift")
        specs.append(f"HEAD:{pkg}/Package.resolved")
        specs.append(f"HEAD:{pkg}/ci-target-graph.json")
        for dep in pkg_local_deps.get(pkg) or ():
            specs.append(f"HEAD:{dep}")
    for pair in pairs:
        if ":" not in pair:
            continue
        pkg, tgt = pair.split(":", 1)
        closures = pkg_closures.get(pkg)
        if tgt != "*" and closures is not None and tgt in closures:
            for t in (closures[tgt] | {tgt}):
                if t in closures:
                    specs.append(f"HEAD:{pkg}/Sources/{t}")

    resolved = _git_rev_parse_batch(repo, specs)
    entries: dict[str, dict[str, str]] = {}
    for pair in pairs:
        if ":" not in pair:
            continue
        pkg, tgt = pair.split(":", 1)
        local_deps = pkg_local_deps.get(pkg)
        if local_deps is None:
            continue
        manifest_sha = resolved.get(f"HEAD:{pkg}/Package.swift")
        pkg_tree_sha = resolved.get(f"HEAD:{pkg}")
        if not manifest_sha or not pkg_tree_sha:
            continue
        dep_shas: dict[str, str] = {}
        dep_ok = True
        for dep in local_deps:
            sha = resolved.get(f"HEAD:{dep}")
            if not sha:
                dep_ok = False
                break
            dep_shas[dep] = sha
        if not dep_ok:
            continue

        closures = pkg_closures.get(pkg)
        target_trees: dict[str, str] | None = None
        if tgt != "*" and closures is not None and tgt in closures:
            needed = sorted(t for t in (closures[tgt] | {tgt}) if t in closures)
            trees: dict[str, str] = {}
            all_found = True
            for t in needed:
                t_sha = resolved.get(f"HEAD:{pkg}/Sources/{t}")
                if not t_sha:
                    all_found = False
                    break
                trees[t] = t_sha
            if all_found:
                target_trees = trees

        key_doc = {
            **common_env,
            "package": pkg,
            "target": tgt,
            "manifest_sha": manifest_sha,
            "resolved_sha": resolved.get(f"HEAD:{pkg}/Package.resolved") or "",
            "graph_sha": resolved.get(f"HEAD:{pkg}/ci-target-graph.json") or "",
            "local_deps": dep_shas,
        }
        if target_trees is not None:
            key_doc["target_trees"] = target_trees
        else:
            key_doc["package_tree"] = pkg_tree_sha

        input_key = hashlib.sha256(json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
        digest_doc = {"schema": _PRISM_SCHEMA, "pair": pair, "input_key": input_key}
        if overlay_digest:
            digest_doc["overlay_digest"] = overlay_digest
        digest_hex = hashlib.sha256(json.dumps(digest_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")).hexdigest()
        entries[pair] = {"digest": digest_hex, "input_key": input_key}
    return entries


def cmd_check(args: argparse.Namespace) -> int:
    hits_out = Path(args.hits_out)
    state_out = Path(args.state)
    hits_out.write_text("", encoding="utf-8")
    state_out.write_text("", encoding="utf-8")

    sock = _prism_resolve_socket()
    cache_dir = "" if sock else _local_cache_resolve_dir()
    if not sock and not cache_dir:
        return 0
    backend = "prismd" if sock else "local"
    repo = Path(args.repo)
    overlay_digest = _prism_repo_overlay_digest(repo)
    if overlay_digest is None:
        return 0

    try:
        flags = json.loads(args.flags_json) if args.flags_json else []
        if not isinstance(flags, list):
            flags = []
    except ValueError:
        flags = []

    pairs = [p for p in args.pairs if p and ":" in p]
    if not pairs:
        return 0
    entries = _compute_entries(repo, pairs, flags=[str(f) for f in flags], overlay_digest=overlay_digest, env=os.environ)
    if not entries:
        return 0

    state_doc = {
        "backend": backend,
        "socket": sock,
        "cache_dir": cache_dir,
        "overlay_digest": overlay_digest,
        "entries": entries,
    }
    state_out.write_text(json.dumps(state_doc, separators=(",", ":")), encoding="utf-8")

    hits: list[str] = []
    if backend == "prismd":
        present = _prism_ac_has(sock, [v["digest"] for v in entries.values()])
        if not present:
            return 0
        for pair in pairs:
            meta = entries.get(pair)
            if not meta:
                continue
            if meta["digest"] in present and _prism_ac_get(
                sock,
                meta["digest"],
                pair,
                meta["input_key"],
                expected_overlay_digest=overlay_digest,
            ):
                hits.append(pair)
    else:
        for pair in pairs:
            meta = entries.get(pair)
            if not meta:
                continue
            if _local_ac_get(
                cache_dir,
                meta["digest"],
                pair,
                meta["input_key"],
                expected_overlay_digest=overlay_digest,
            ):
                hits.append(pair)
    if hits:
        hits_out.write_text("\n".join(hits) + "\n", encoding="utf-8")
    return 0


def cmd_record(args: argparse.Namespace) -> int:
    if not _prism_write_allowed():
        return 0
    state_path = Path(args.state)
    if not state_path.is_file() or state_path.stat().st_size == 0:
        return 0
    try:
        state = json.loads(state_path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return 0
    if not isinstance(state, dict):
        return 0
    backend = state.get("backend") or ("prismd" if state.get("socket") else "")
    sock = state.get("socket") or ""
    cache_dir = state.get("cache_dir") or ""
    overlay_digest = state.get("overlay_digest") or ""
    entries = state.get("entries")
    if not isinstance(entries, dict):
        return 0
    if backend == "prismd" and (not isinstance(sock, str) or not sock):
        return 0
    if backend == "local" and (not isinstance(cache_dir, str) or not cache_dir):
        return 0
    if backend not in ("prismd", "local"):
        return 0
    for pair in args.pairs:
        meta = entries.get(pair)
        if not isinstance(meta, dict):
            continue
        digest = meta.get("digest")
        input_key = meta.get("input_key")
        if isinstance(digest, str) and isinstance(input_key, str) and digest and input_key:
            if backend == "prismd":
                _prism_ac_put(sock, digest, pair, input_key, overlay_digest=str(overlay_digest or ""))
            else:
                _local_ac_put(cache_dir, digest, pair, input_key, overlay_digest=str(overlay_digest or ""))
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_check = sub.add_parser("check")
    p_check.add_argument("--repo", required=True)
    p_check.add_argument("--state", required=True)
    p_check.add_argument("--hits-out", required=True)
    p_check.add_argument("--flags-json", default="[]")
    p_check.add_argument("pairs", nargs="*")

    p_rec = sub.add_parser("record")
    p_rec.add_argument("--state", required=True)
    p_rec.add_argument("pairs", nargs="*")

    args = parser.parse_args(argv)
    try:
        if args.cmd == "check":
            return cmd_check(args)
        if args.cmd == "record":
            return cmd_record(args)
    except Exception:
        return 0
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
