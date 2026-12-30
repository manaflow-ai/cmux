#!/usr/bin/env python3
"""Fail-open O(1) tree/commit-OID prismd L1 Action Cache verdict adapter for validate_test_execution_registry.py.

``scripts/ci/validate_test_execution_registry.py`` scans every test in
``tests/test_*.py``, parses ``tests/test-execution.d/``, all
``.github/workflows/*.yml`` (including PyYAML for ``--pr-lanes``), ``ci/steps.toml``,
``ci/steps.d/*.toml``, and workload entrypoints on every PR (~2.7 s cold with
``--pr-lanes feat-cmux-next`` on OVH Linux):

  - Dual-tier O(1) L1 Action Cache keys:
    1. ``tree`` key: keyed on clean ``HEAD^{tree}`` OID + resolved comparison
       ``base`` tree OID + ``pr_lanes`` + ``warn_only`` + PyYAML availability +
       transitive script SHA-256 closure. Written ONLY for zero-warning,
       zero-error passes (where ``attribute()`` never inspects ``git log``),
       enabling O(1) cross-commit reuse across rebases/amendments with identical
       trees.
    2. ``commit`` key: keyed on clean ``HEAD^{commit}`` + ``HEAD^{tree}`` +
       resolved ``base_sha``/``merge-base`` commit OIDs + flags + transitive
       script digests. Written for zero-error passes that carry attributed
       warnings (including ``--warn-only``), enabling O(1) same-commit reuse
       across parallel PR workflows (``agent-preflight``, ``ci-guards``,
       ``cmux-next-guards``, ``cmux-next-tooling-tests-batch``) while preserving
       exact ``git log`` attribution, ``GITHUB_ACTIONS`` annotations, and
       ``GITHUB_STEP_SUMMARY`` output.
  - ``--write`` mode, dirty trees (tracked or untracked changes), non-repo-root
    directories, unresolvable ``--base-sha``, or failing runs (errors != [])
    skip caching cleanly.

Strict fail-open & Rule #0 invariants:
  - Honors Yield-If-Set on ``PRISM_DAEMON_SOCKET`` (including ``""``).
  - Honors ``CMUX_PRISMD_DISABLE=1``, ``CMUX_PRISM_DAEMON=0|off|false|no``, and
    ``CMUX_TEST_EXECUTION_REGISTRY_NO_PRISM_CACHE=1``.
"""
from __future__ import annotations

import base64
from collections.abc import Mapping, Sequence
import hashlib
import http.client
import importlib.util
import json
import os
from pathlib import Path
import re
import socket
import subprocess
import zlib

PRISM_AC_SCOPE = "ci-test-execution-registry"
PRISM_AC_SCHEMA = "test-execution-registry-ac/v1"
PRISM_AC_TTL_S = 14 * 24 * 3600
PRISM_CONNECT_TIMEOUT_S = 0.5
PRISM_IO_TIMEOUT_S = 2.0
PRISM_MAX_RECEIPT_BYTES = 60000
PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
PRISM_DEFAULT_SOCKET_CANDIDATES = (
    "/run/cmux-prismd/prismd.sock",
    "/run/prismd/prismd.sock",
    "/var/run/prismd/prismd.sock",
    "/tmp/prismd.sock",
)
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")
_HEX_OID_RE = re.compile(r"^[0-9a-f]{40,64}$")


def prism_cache_disabled(env: Mapping[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if (e.get("CMUX_TEST_EXECUTION_REGISTRY_NO_PRISM_CACHE") or "").strip().lower() in (
        "1",
        "true",
        "yes",
        "on",
    ):
        return True
    if (e.get("CMUX_PRISMD_DISABLE") or "").strip().lower() in ("1", "true", "yes"):
        return True
    if (e.get("CMUX_PRISM_DAEMON") or "").strip().lower() in ("0", "off", "false", "no"):
        return True
    return False


def probe_socket(path: str, timeout_s: float = PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX") or not os.path.exists(path):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout_s)
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def resolve_prism_socket(env: Mapping[str, str] | None = None) -> str:
    """Resolve prismd Unix socket with strict Rule #0 Yield-If-Set semantics."""
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if prism_cache_disabled(e):
        return ""
    if "PRISM_DAEMON_SOCKET" in e:
        cand = (e.get("PRISM_DAEMON_SOCKET") or "").strip()
        return cand if (cand and probe_socket(cand)) else ""
    candidates: list[str] = []
    explicit_cmux = (e.get("CMUX_PRISMD_SOCKET") or "").strip()
    if explicit_cmux:
        candidates.append(explicit_cmux)
    candidates.extend(PRISM_DEFAULT_SOCKET_CANDIDATES)
    seen: set[str] = set()
    for cand in candidates:
        if not cand or cand in seen:
            continue
        seen.add(cand)
        if probe_socket(cand):
            return cand
    return ""


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _sha256_file(path: Path) -> str:
    if not path.is_file():
        return "absent"
    if hasattr(hashlib, "file_digest"):
        with path.open("rb") as fh:
            return hashlib.file_digest(fh, "sha256").hexdigest()
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()


def _clean_repo_oids(root: Path) -> tuple[str, str] | None:
    if not root.is_dir():
        return None
    try:
        resolved = root.resolve()
        rev = subprocess.run(
            [
                "git",
                "-C",
                str(resolved),
                "rev-parse",
                "--show-toplevel",
                "HEAD^{tree}",
                "HEAD^{commit}",
            ],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if rev.returncode != 0:
            return None
        lines = rev.stdout.splitlines()
        if len(lines) != 3:
            return None
        repo_root = Path(lines[0].strip()).resolve()
        if repo_root != resolved:
            return None
        tree_oid = lines[1].strip()
        commit_oid = lines[2].strip()
        if not (_HEX_OID_RE.match(tree_oid) and _HEX_OID_RE.match(commit_oid)):
            return None
        st = subprocess.run(
            ["git", "-C", str(repo_root), "status", "--porcelain", "--untracked-files=normal"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if st.returncode != 0 or st.stdout.strip():
            return None
        return tree_oid, commit_oid
    except (OSError, subprocess.SubprocessError):
        return None


def _resolve_base_oids(root: Path, base_sha: str) -> tuple[str, str, str] | None:
    if not base_sha:
        return "", "", ""
    try:
        rev_base = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--verify", f"{base_sha}^{{commit}}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if rev_base.returncode != 0:
            return None
        base_commit = rev_base.stdout.strip()
        if not _HEX_OID_RE.match(base_commit):
            return None
        mb = subprocess.run(
            ["git", "-C", str(root), "merge-base", base_commit, "HEAD"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        comp_commit = mb.stdout.strip() if (mb.returncode == 0 and _HEX_OID_RE.match(mb.stdout.strip())) else base_commit
        rev_tree = subprocess.run(
            ["git", "-C", str(root), "rev-parse", "--verify", f"{comp_commit}^{{tree}}"],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        if rev_tree.returncode != 0:
            return None
        comp_tree = rev_tree.stdout.strip()
        if not _HEX_OID_RE.match(comp_tree):
            return None
        return base_commit, comp_commit, comp_tree
    except (OSError, subprocess.SubprocessError):
        return None


def _digest_payload(payload: dict) -> str:
    raw = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(raw).hexdigest()


def compute_ac_keys(
    *,
    root: Path,
    base_sha: str,
    pr_lanes: str,
    warn_only: bool,
    script_paths: Sequence[Path],
) -> tuple[tuple[str, dict], tuple[str, dict]] | tuple[None, None]:
    """Return ((tree_digest, tree_meta), (commit_digest, commit_meta)) or (None, None)."""
    oids = _clean_repo_oids(root)
    if oids is None:
        return None, None
    head_tree, head_commit = oids
    base_oids = _resolve_base_oids(root.resolve(), base_sha)
    if base_oids is None:
        return None, None
    base_commit, comp_commit, comp_tree = base_oids

    scripts = sorted([p.name, _sha256_file(p)] for p in script_paths)
    scripts.append([Path(__file__).name, _sha256_file(Path(__file__).resolve())])
    scripts.sort()
    pyyaml_available = importlib.util.find_spec("yaml") is not None if pr_lanes else False

    common = {
        "pr_lanes": pr_lanes,
        "pyyaml_available": pyyaml_available,
        "schema": PRISM_AC_SCHEMA,
        "scripts": scripts,
        "warn_only": bool(warn_only),
    }
    tree_meta = {
        **common,
        "comparison_tree_oid": comp_tree,
        "head_tree_oid": head_tree,
        "kind": "tree",
    }
    commit_meta = {
        **common,
        "base_commit_oid": base_commit,
        "comparison_commit_oid": comp_commit,
        "head_commit_oid": head_commit,
        "head_tree_oid": head_tree,
        "kind": "commit",
    }
    return (_digest_payload(tree_meta), tree_meta), (_digest_payload(commit_meta), commit_meta)


def ac_get_verdict(sock_path: str, digest: str, expected: dict) -> dict | None:
    if not sock_path or not _HEX64_RE.match(digest):
        return None
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{PRISM_AC_SCOPE}/{digest}")
        resp = conn.getresponse()
        body = resp.read(PRISM_MAX_RECEIPT_BYTES + 1)
        if resp.status != 200 or len(body) > PRISM_MAX_RECEIPT_BYTES:
            return None
        data = json.loads(body.decode("utf-8"))
        if not isinstance(data, dict) or data.get("verdict") != "pass":
            return None
        for key, val in expected.items():
            if data.get(key) != val:
                return None
        if "warnings_z" in data:
            wz = data.get("warnings_z")
            if not isinstance(wz, str):
                return None
            raw_z = base64.b64decode(wz.encode("ascii"), validate=True)
            decomp = zlib.decompressobj()
            raw_w = decomp.decompress(raw_z, PRISM_MAX_DECOMPRESSED_BYTES + 1)
            if len(raw_w) > PRISM_MAX_DECOMPRESSED_BYTES or not decomp.eof:
                return None
            warnings = json.loads(raw_w.decode("utf-8"))
        else:
            warnings = data.get("warnings")
        discovered = data.get("discovered")
        lane_counts = data.get("lane_counts")
        if not isinstance(warnings, list) or not all(isinstance(w, str) for w in warnings):
            return None
        if expected.get("kind") == "tree" and warnings:
            return None
        if not isinstance(discovered, int) or isinstance(discovered, bool) or discovered < 0:
            return None
        if not isinstance(lane_counts, dict) or not all(
            isinstance(k, str) and isinstance(v, int) and not isinstance(v, bool) and v >= 0
            for k, v in lane_counts.items()
        ):
            return None
        data["warnings"] = warnings
        return data
    except Exception:
        return None
    finally:
        try:
            conn.close()
        except Exception:
            pass


def ac_put_verdict(
    sock_path: str,
    digest: str,
    meta: dict,
    *,
    warnings: list[str],
    discovered: int,
    lane_counts: Mapping[str, int],
) -> bool:
    if not sock_path or not _HEX64_RE.match(digest):
        return False
    if meta.get("kind") == "tree" and warnings:
        return False
    base_receipt = {
        **meta,
        "verdict": "pass",
        "discovered": int(discovered),
        "lane_counts": {str(k): int(v) for k, v in lane_counts.items()},
    }
    receipt = {**base_receipt, "warnings": list(warnings)}
    body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > PRISM_MAX_RECEIPT_BYTES:
        raw_w = json.dumps(list(warnings), separators=(",", ":")).encode("utf-8")
        if len(raw_w) > PRISM_MAX_DECOMPRESSED_BYTES:
            return False
        wz = base64.b64encode(zlib.compress(raw_w, level=6)).decode("ascii")
        receipt = {**base_receipt, "warnings_z": wz}
        body = json.dumps(receipt, sort_keys=True, separators=(",", ":")).encode("utf-8")
        if len(body) > PRISM_MAX_RECEIPT_BYTES:
            return False
    conn = _PrismUnixConn(sock_path, timeout=PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{PRISM_AC_SCOPE}/{digest}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(PRISM_AC_TTL_S),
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
