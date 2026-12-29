#!/usr/bin/env python3
"""Run CMUX's fast CI static checks locally, before a native build or push."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import fnmatch
import hashlib
import http.client
import ipaddress
import json
import math
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import threading
import time
from datetime import datetime, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

# Discovery must not create new inputs in an otherwise clean checkout.
sys.dont_write_bytecode = True
import verification_receipt as receipt

DEFAULT_TIMEOUT_SECONDS = 60

# These are the production checks from CI's static-preflight job. Keep command
# ownership in the existing scripts; local and CI use this one recipe list.
CHECKS = (
    ("xcstrings", "static_analysis", "XCStrings structure", ["python3", "scripts/lint-xcstrings.py"]),
    ("localization", "static_analysis", "Localization parity", ["python3", "scripts/localization_catalog.py", "check"]),
    ("localization-defaults", "static_analysis", "Swift defaultValue parity", ["python3", "scripts/localization_defaults.py"]),
    ("project-tests", "tests", "Project normalizer tests", ["python3", "tests/test_normalize_pbxproj.py"]),
    ("project", "static_analysis", "Xcode project normalization and version", ["bash", "scripts/check-pbxproj.sh"]),
    ("config-schema", "static_analysis", "Embedded cmux.json schema", ["python3", "scripts/generate-cmux-config-schema.py", "--check"]),
    ("test-wiring-sync", "tests", "Test-wiring sync tool", ["python3", "tests/test_sync_test_wiring.py"]),
    ("wire-app-sources", "tests", "App-source wiring tool", ["python3", "tests/test_wire_app_sources.py"]),
    ("ui-lab", "tests", "ui-lab harness directives", ["python3", "tests/test_ui_lab.py"]),
    ("ui-fuzzer", "tests", "UI fuzzer engine", ["python3", "tests/test_ui_fuzzer_engine.py"]),
    ("launch-policy", "static_analysis", "Generated Claude launch policy", ["python3", "scripts/generate-claude-launch-environment-policy.py", "--check"]),
    ("test-wiring", "static_analysis", "Swift test wiring and regression guard", ["bash", "tests/test_ci_pbxproj_test_wiring.sh"]),
    ("package-groups", "static_analysis", "Workspace Swift package groups", ["python3", "scripts/check-workspace-package-groups.py", "--check"]),
    ("remote-tmux-waits-tests", "static_analysis", "Remote-tmux time-based wait lint tests", ["bash", "scripts/lint-remote-tmux-no-polling.test.sh"]),
    ("remote-tmux-waits", "static_analysis", "Remote-tmux time-based waits", ["bash", "scripts/lint-remote-tmux-no-polling.sh"]),
    ("feature-flags", "static_analysis", "Feature flag policy", ["python3", "scripts/lint-feature-flags.py"]),
)


# Additional inputs read by each existing recipe. Its command script is included
# automatically below. Patterns are repository-relative fnmatch patterns.
# Unknown files select the full recipe; this is not a general dependency graph.
CHECK_INPUTS = {
    "xcstrings": ("*.xcstrings",),
    "localization": ("*.xcstrings", "scripts/localization-allowed-omissions.json",
                     "scripts/localization-plurals.json"),
    "localization-defaults": ("*.xcstrings", "Sources/*", "Packages/*", "CLI/*", "ios/*", "TunnelExtension/*",
                              "scripts/localization_catalog.py", "scripts/localize_changes.py",
                              "scripts/localization-default-mismatches.json"),
    "project-tests": ("scripts/normalize-pbxproj.py", "scripts/check-pbxproj-group-membership.py"),
    "project": ("scripts/normalize-pbxproj.py", "scripts/check-pbxproj-group-membership.py",
                "cmux.xcodeproj/project.pbxproj",
                ".xcode-version"),
    "config-schema": ("web/data/cmux.schema.json",
                      "Packages/macOS/CmuxFoundation/Sources/CmuxFoundation/ConfigValidation/CmuxConfigSchema.generated.swift"),
    "test-wiring-sync": ("scripts/sync-test-wiring", "scripts/sync_test_wiring.py", "scripts/lint-pbxproj-test-wiring.sh",
                         "scripts/normalize-pbxproj.py", "tests/fixtures/pbxproj-test-wiring/*"),
    "wire-app-sources": ("scripts/wire-app-sources.py", "cmux.xcodeproj/project.pbxproj", "Sources/**/*.swift"),
    "ui-lab": ("scripts/ui-lab/**", "tests/test_ui_lab.py"),
    "ui-fuzzer": ("dogfood/fuzz/**", "scripts/fuzz", "tests/test_ui_fuzzer_engine.py"),
    "launch-policy": (
        "scripts/claude-launch-environment-policy.json",
        "Packages/macOS/CMUXAgentLaunch/Sources/CMUXAgentLaunch/ClaudeSessionEnvironmentPolicy+Generated.swift",
        "agent-chat/adapters/claude-environment-policy.generated.ts",
        "Resources/bin/cmux-claude-wrapper"),
    "test-wiring": ("scripts/lint-pbxproj-test-wiring.sh", "cmuxTests/*",
                    "cmux.xcodeproj/project.pbxproj"),
    "package-groups": ("Packages/*", "cmux.xcworkspace/contents.xcworkspacedata"),
    "remote-tmux-waits-tests": ("scripts/lint-remote-tmux-no-polling.sh",),
    "remote-tmux-waits": ("Sources/*RemoteTmux*", "Packages/*RemoteTmux*",
                          "scripts/remote-tmux-polling-baseline.txt"),
    "feature-flags": ("web/*", "Sources/*", "Packages/*", "ios/*", "CLI/*",
                      "scripts/retired-feature-flags.txt"),
}


def automatic_scope(repo, environ):
    """Use local Git metadata only; CI keeps the full static recipe."""
    if any(environ.get(key, "").lower() not in ("", "0", "false", "no")
           for key in ("CI", "GITHUB_ACTIONS")):
        return {"mode": "ci_full", "base_ref": None, "reason": "CI: full static recipe"}
    for remote in ("upstream", "origin"):
        try:
            base = subprocess.run(
                ["git", "-C", str(repo), "symbolic-ref", "-q", f"refs/remotes/{remote}/HEAD"],
                capture_output=True, text=True, check=True, timeout=5).stdout.strip()
            subprocess.run(["git", "-C", str(repo), "merge-base", base, "HEAD"],
                           capture_output=True, check=True, timeout=5)
        except (OSError, subprocess.SubprocessError):
            continue
        return {"mode": "affected", "base_ref": base,
                "reason": f"Local default-branch reference: {base} (no fetch)"}
    return {"mode": "full_fallback", "base_ref": None,
            "reason": "No usable local remote-default reference: full static recipe; parse local Swift edits"}


def affected_checks(repo, base, discovery=None):
    paths, evidence = changed_files(repo, base, include_deleted=True, discovery=discovery)
    reasons = {item[0]: [] for item in CHECKS}
    # This lint checks review dates against today's date, not just file contents.
    reasons["feature-flags"].append("time_sensitive")
    unknown = []
    for path in paths:
        matched = False
        for name, _, _, argv in CHECKS:
            if any(fnmatch.fnmatchcase(path, pattern)
                   for pattern in (argv[1],) + CHECK_INPUTS[name]):
                reasons[name].append(path)
                matched = True
        prose = (path in ("README.md", "CONTRIBUTING.md", "CLAUDE.md", "AGENTS.md", "STYLE.md",
                          "CODE_OF_CONDUCT.md", "SECURITY.md")
                 or (path.endswith(".md") and path.startswith(("docs/", "skills/"))))
        if not matched and not prose:
            unknown.append(path)
    if unknown:
        for values in reasons.values():
            values.append("unknown_input_fallback")
    selected = [name for name, _, _, _ in CHECKS if reasons[name]]
    evidence.update(paths=paths, reasons={name: reasons[name] for name in selected},
                    omitted={name: {"status": "skipped", "executed": False,
                                   "reason": "no_changed_declared_input"}
                             for name in reasons if name not in selected},
                    fallback_paths=unknown, scope="existing fast static recipe only")
    return selected, evidence


def file_sha256(path):
    hashed = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(65536), b""):
            hashed.update(chunk)
    return hashed.hexdigest()


def affected_inputs(repo, paths):
    result = []
    for name in paths:
        path = repo / name
        state, value = "file", None
        try:
            value = file_sha256(path)
        except FileNotFoundError:
            state = "absent"
        except IsADirectoryError:
            state = "directory"
        except OSError:
            state = "unreadable"
        result.append({"path": name, "sha256": value, "state": state})
    return result


def explain_affected(evidence, stream):
    print(f'Affected selection: {len(evidence["reasons"])}/{len(CHECKS)} checks; '
          f'{len(evidence["paths"])} changed paths.', file=stream)
    for name, reasons in evidence["reasons"].items():
        # repr keeps filenames with newlines from becoming terminal control text.
        print(f"  {name}: " + ", ".join(repr(reason) for reason in reasons), file=stream)


def stop_process(proc):
    """Settle our process group before observing source or reporting interruption."""
    try:
        os.killpg(proc.pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=2)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        proc.wait()


_ACTIVE_PROCESSES = set()
_ACTIVE_PROCESSES_LOCK = threading.Lock()
_CANCEL_REQUESTED = threading.Event()


def stop_active_processes():
    """Settle every concurrently running check after an interrupt."""
    with _ACTIVE_PROCESSES_LOCK:
        active = tuple(_ACTIVE_PROCESSES)
    for proc in active:
        stop_process(proc)



_PRISM_DISABLED_VALUES = frozenset({"0", "off", "false", "no"})
_PRISM_TRUTHY_VALUES = frozenset({"1", "true", "yes", "on"})
_PRISM_VERIFY_AC_SCOPE = "cmux-verify-local"
_PRISM_VERIFY_AC_SCHEMA = "cmux-verify-local/v3"
_PRISM_VERIFY_AC_TTL_S = 604800
_PRISM_VERIFY_AC_CONNECT_TIMEOUT_S = 0.5
_PRISM_VERIFY_AC_TIMEOUT_S = 2.0
_PRISM_VERIFY_AC_UA = "cmux-verify-local/1"
_PRISM_TENANT_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,63}$")
_PRISM_TS_V4 = ipaddress.ip_network("100.64.0.0/10")
_PRISM_TS_V6 = ipaddress.ip_network("fd7a:115c:a1e0::/48")


def _prism_ac_timeout_s(env=None):
    """Resolve bounded HTTP timeout for prismd AC GET/PUT (default 2.0s for L2 HTTPS read-through)."""
    cur = os.environ if env is None else env
    raw = cur.get("CMUX_VERIFY_PRISM_TIMEOUT_S", "").strip()
    if not raw:
        return _PRISM_VERIFY_AC_TIMEOUT_S
    try:
        val = float(raw)
    except ValueError:
        return _PRISM_VERIFY_AC_TIMEOUT_S
    if not math.isfinite(val):
        return _PRISM_VERIFY_AC_TIMEOUT_S
    return max(0.1, min(val, 5.0))


class _PrismUnixHTTP(http.client.HTTPConnection):
    def __init__(self, sock_path, timeout=None):
        super().__init__("localhost", timeout=_prism_ac_timeout_s() if timeout is None else timeout)
        self._sock_path = sock_path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(min(self.timeout, _PRISM_VERIFY_AC_CONNECT_TIMEOUT_S))
        s.connect(self._sock_path)
        s.settimeout(self.timeout)
        self.sock = s


def _prism_probe_socket(path, timeout_s=0.5):
    if not path:
        return False
    try:
        st = os.stat(path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def _prism_resolve_socket(base_env=None, *, candidates=None):
    """Resolve live local prismd socket honoring Rule #0 Yield-If-Set."""
    env = os.environ if base_env is None else base_env
    if env.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return ""
    if env.get("CMUX_PRISM_DAEMON", "").strip().lower() in _PRISM_DISABLED_VALUES:
        return ""
    if "PRISM_DAEMON_SOCKET" in env:
        explicit_sock = env["PRISM_DAEMON_SOCKET"].strip()
        return explicit_sock if _prism_probe_socket(explicit_sock) else ""
    search = []
    explicit = env.get("CMUX_PRISMD_SOCKET", "").strip()
    if explicit:
        search.append(explicit)
    if candidates is not None:
        search.extend(candidates)
    else:
        try:
            import pwd
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except (ImportError, KeyError):
            real_home = str(Path.home())
        if real_home:
            search.append(os.path.join(real_home, "Library/Caches/cmux-prismd/prismd.sock"))
        home = env.get("HOME", "")
        if home and home != real_home:
            search.append(os.path.join(home, "Library/Caches/cmux-prismd/prismd.sock"))
        search.append("/run/cmux-prismd/prismd.sock")
    for sock in search:
        if _prism_probe_socket(sock):
            return sock
    return ""


def _prism_daemon_env(base_env=None, *, candidates=None):
    """Return an env mapping with PRISM_DAEMON_SOCKET iff unset and a live local prismd responds.

    Honors Rule #0 (Yield-If-Set): if PRISM_DAEMON_SOCKET is already present in
    the environment (even as empty string "") or CMUX_PRISMD_DISABLE=1 /
    CMUX_PRISM_DAEMON=0|off|false|no, returns None so subprocess inherits env unchanged.
    """
    env = os.environ if base_env is None else base_env
    if env.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return None
    if env.get("CMUX_PRISM_DAEMON", "").strip().lower() in _PRISM_DISABLED_VALUES:
        return None
    if "PRISM_DAEMON_SOCKET" in env:
        return None
    sock = _prism_resolve_socket(env, candidates=candidates)
    if sock:
        merged = dict(env)
        merged["PRISM_DAEMON_SOCKET"] = sock
        return merged
    return None


def _prism_repo_root_commit(repo):
    try:
        out = subprocess.run(
            ["git", "-C", str(repo), "rev-list", "--max-parents=0", "HEAD"],
            capture_output=True, text=True, timeout=5, check=True,
        ).stdout.strip().splitlines()
        return out[0] if out else None
    except (OSError, subprocess.SubprocessError):
        return None


def _prism_dirty_paths(repo):
    try:
        raw = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all"],
            capture_output=True, timeout=10, check=True,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    paths = set()
    entries = raw.split(b"\0")
    i = 0
    while i < len(entries):
        rec = entries[i]
        i += 1
        if len(rec) < 4:
            continue
        code = rec[:2]
        rel = os.fsdecode(rec[3:])
        if rel:
            paths.add(rel)
        if code[:1] in (b"R", b"C") and i < len(entries):
            orig = os.fsdecode(entries[i])
            if orig:
                paths.add(orig)
            i += 1
    return sorted(paths)


def _prism_path_matches_check(rel_path, check_id, script_rel):
    if rel_path == script_rel:
        return True
    for pattern in CHECK_INPUTS.get(check_id, ()):
        if fnmatch.fnmatch(rel_path, pattern):
            return True
        if pattern.endswith("/**") and (rel_path == pattern[:-3] or rel_path.startswith(pattern[:-2])):
            return True
    return False


def _prism_validate_https_url(raw):
    val = (raw or "").strip()
    if not val or any(ord(c) <= 0x20 or ord(c) == 0x7F for c in val):
        return ""
    parsed = urlparse(val)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if not host or parsed.username or parsed.password:
        return ""
    if scheme == "ssh" or host == "ts.net" or host.endswith(".ts.net"):
        return ""
    is_loopback = host == "localhost"
    try:
        ip_obj = ipaddress.ip_address(host)
    except ValueError:
        ip_obj = None
    if ip_obj is not None:
        if isinstance(ip_obj, ipaddress.IPv4Address):
            if ip_obj in _PRISM_TS_V4:
                return ""
        else:
            mapped = ip_obj.ipv4_mapped
            if ip_obj in _PRISM_TS_V6 or (mapped is not None and mapped in _PRISM_TS_V4):
                return ""
        is_loopback = ip_obj.is_loopback
    if scheme == "https" or (scheme == "http" and is_loopback):
        return val.rstrip("/")
    return ""


def _prism_resolve_https_ac(base_env=None):
    """Resolve optional direct plain-HTTPS prism-blobs Action Cache config (fail-open).

    Returns `{url, token, tenant, read_only}` or None. Honors explicit kill switches
    and `*_READ_ONLY=1` flags; refuses Tailscale/SSH/plaintext remote URLs.
    """
    env = os.environ if base_env is None else base_env
    if env.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return None
    if env.get("CMUX_PRISM_DAEMON", "").strip().lower() in _PRISM_DISABLED_VALUES:
        return None
    raw_url = ""
    for var in ("CI_PRISM_AC_URL", "CMUX_PRISM_AC_URL", "PRISM_AC_URL"):
        cand = env.get(var, "").strip()
        if cand:
            raw_url = cand
            break
    url = _prism_validate_https_url(raw_url)
    if not url:
        return None

    token = ""
    inferred_ro = False
    for var, ro in (
        ("CI_PRISM_AC_TOKEN_FILE", False),
        ("CMUX_PRISM_AC_TOKEN_FILE", False),
        ("PRISM_AC_TOKEN_FILE", False),
        ("PRISM_READ_TOKEN_FILE", True),
    ):
        tf = env.get(var, "").strip()
        if tf:
            try:
                raw = Path(tf).read_text(encoding="utf-8").strip()
            except OSError:
                raw = ""
            if raw:
                token = raw
                inferred_ro = ro
                break
    if not token:
        for var, ro in (
            ("CI_PRISM_AC_TOKEN", False),
            ("CMUX_PRISM_AC_TOKEN", False),
            ("PRISM_AC_TOKEN", False),
            ("PRISM_READ_TOKEN", True),
        ):
            raw = env.get(var, "").strip()
            if raw:
                token = raw
                inferred_ro = ro
                break
    if not token or any(ch in token for ch in ("\x00", "\r", "\n")):
        return None

    explicit_ro = any(
        env.get(var, "").strip().lower() in _PRISM_TRUTHY_VALUES
        for var in ("CI_PRISM_AC_READ_ONLY", "CMUX_PRISM_AC_READ_ONLY", "PRISM_AC_READ_ONLY")
    )
    tenant = ""
    for var in ("CI_PRISM_AC_TENANT", "CMUX_PRISM_AC_TENANT", "PRISM_TENANT"):
        cand = env.get(var, "").strip().lower()
        if cand:
            if not _PRISM_TENANT_RE.match(cand):
                return None
            tenant = cand
            break
    return {
        "url": url,
        "token": token,
        "tenant": tenant,
        "read_only": inferred_ro or explicit_ro,
    }


def _prism_https_ac_route(https_cfg, digest_hex):
    tenant = https_cfg.get("tenant") or ""
    if tenant:
        return f"/x/{tenant}/ac/{_PRISM_VERIFY_AC_SCOPE}/{digest_hex}"
    return f"/ac/{_PRISM_VERIFY_AC_SCOPE}/{digest_hex}"


def _prism_https_ac_has_route(https_cfg):
    tenant = https_cfg.get("tenant") or ""
    if tenant:
        return f"/x/{tenant}/ac/has"
    return "/ac/has"


def _prism_https_ac_has_batch(https_cfg, digests, *, timeout_s=None):
    """Batch-check candidate AC digests via POST /ac/has (or /x/<tenant>/ac/has).

    Returns a set of present digest hexes on HTTP 200, or None on any failure/404
    so callers fail open to direct GET lookups.
    """
    if not https_cfg or not digests:
        return None
    prefix = f"{_PRISM_VERIFY_AC_SCOPE}/"
    keys = [prefix + d for d in digests]
    body = json.dumps({"keys": keys}, separators=(",", ":")).encode("utf-8")
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    req = Request(
        https_cfg["url"] + _prism_https_ac_has_route(https_cfg),
        data=body,
        headers={
            "Authorization": f"Bearer {https_cfg['token']}",
            "Content-Type": "application/json",
            "User-Agent": _PRISM_VERIFY_AC_UA,
        },
        method="POST",
    )
    try:
        with urlopen(req, timeout=eff_timeout) as resp:
            if int(resp.status) != 200:
                return None
            data = json.loads(resp.read(65536).decode("utf-8"))
            present = data.get("present") if isinstance(data, dict) else None
            if not isinstance(present, list):
                return None
            return {
                k[len(prefix):] if isinstance(k, str) and k.startswith(prefix) else k
                for k in present
                if isinstance(k, str)
            }
    except HTTPError as exc:
        exc.close()
        return None
    except (URLError, OSError, http.client.HTTPException, ValueError):
        return None


def _prism_https_ac_get(https_cfg, digest_hex, *, timeout_s=None):
    if not https_cfg or not digest_hex:
        return None
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    req = Request(
        https_cfg["url"] + _prism_https_ac_route(https_cfg, digest_hex),
        headers={
            "Authorization": f"Bearer {https_cfg['token']}",
            "User-Agent": _PRISM_VERIFY_AC_UA,
        },
        method="GET",
    )
    try:
        with urlopen(req, timeout=eff_timeout) as resp:
            if int(resp.status) != 200:
                return None
            raw = resp.read(65536)
            data = json.loads(raw.decode("utf-8"))
            if not isinstance(data, dict):
                return None
            cache_hdr = resp.headers.get("X-Prism-Cache")
            if cache_hdr:
                data = dict(data)
                data["_x_prism_cache"] = cache_hdr
            return data
    except HTTPError as exc:
        exc.close()
        return None
    except (URLError, OSError, http.client.HTTPException, ValueError):
        return None


def _prism_https_ac_put(https_cfg, digest_hex, payload, *, timeout_s=None):
    if not https_cfg or https_cfg.get("read_only") or not digest_hex:
        return False
    body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > 60000:
        return False
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    req = Request(
        https_cfg["url"] + _prism_https_ac_route(https_cfg, digest_hex),
        data=body,
        headers={
            "Authorization": f"Bearer {https_cfg['token']}",
            "Content-Type": "application/json",
            "X-Prism-TTL-Seconds": str(_PRISM_VERIFY_AC_TTL_S),
            "User-Agent": _PRISM_VERIFY_AC_UA,
        },
        method="PUT",
    )
    try:
        with urlopen(req, timeout=eff_timeout) as resp:
            resp.read(4096)
            return 200 <= int(resp.status) < 300
    except HTTPError as exc:
        exc.close()
        return False
    except (URLError, OSError, http.client.HTTPException, ValueError):
        return False


def _prism_verify_cache_key(repo, item, before, root_commit=None, dirty_paths=None):
    """Compute a deterministic content-addressed SHA-256 key for a static verify-local check.

    Returns None when the check cannot be keyed safely (e.g. non-git checkout,
    missing script, or unreadable dirty file). Never produces a false hit on
    dirty or untracked working-tree inputs.

    Intentionally excludes shallow-clone-dependent `root_commit` (`git rev-list
    --max-parents=0 HEAD` returns HEAD~1 on `fetch-depth: 2` CI checkouts) and
    OS/arch/Python-minor metadata so shallow Linux CI runners and full-history
    macOS arm64 dev Macs compute identical SHA-256 keys for the same Git tree.
    """
    _ = root_commit  # optional for caller compatibility; tree OID uniquely identifies repo state
    name, _phase, _label, argv = item
    if name == "swift-syntax" or not before.get("tree"):
        return None
    if dirty_paths is None:
        return None
    script_rel = argv[1] if len(argv) > 1 else ""
    script_path = repo / script_rel
    if not script_path.is_file():
        return None
    try:
        script_sha = receipt.digest(script_path.read_bytes())
    except OSError:
        return None

    relevant_dirty = []
    for rel in dirty_paths:
        # Include any dirty path matching this check's inputs, OR any unmapped
        # path that could affect repo-wide checks, so dirty edits always miss.
        if _prism_path_matches_check(rel, name, script_rel) or not CHECK_INPUTS.get(name):
            p = repo / rel
            if p.is_symlink():
                try:
                    state = f"symlink:{os.readlink(p)}"
                except OSError:
                    return None
            elif p.is_file():
                try:
                    state = f"file:{receipt.digest(p.read_bytes())}"
                except OSError:
                    return None
            elif not p.exists():
                state = "deleted"
            else:
                state = "dir"
            relevant_dirty.append([rel, state])

    key_doc = {
        "schema": _PRISM_VERIFY_AC_SCHEMA,
        "tree": before["tree"],
        "id": name,
        "argv": list(argv),
        "script_sha256": script_sha,
        "dirty_inputs": relevant_dirty,
    }
    if name == "feature-flags":
        key_doc["utc_date"] = datetime.now(timezone.utc).strftime("%Y-%m-%d")
    encoded = json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def _prism_ac_has_batch(sock_path, digests, *, timeout_s=None):
    """Batch-check candidate AC digests over local prismd AF_UNIX POST /v1/ac/has.

    Returns a set of present digest hexes on HTTP 200, or None on any failure/404
    so callers fail open to direct GET lookups.
    """
    if not sock_path or not digests:
        return None
    prefix = f"{_PRISM_VERIFY_AC_SCOPE}/"
    body = json.dumps({"keys": [prefix + d for d in digests]}, separators=(",", ":")).encode("utf-8")
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    conn = _PrismUnixHTTP(sock_path, timeout=eff_timeout)
    try:
        conn.request(
            "POST",
            "/v1/ac/has",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
            },
        )
        resp = conn.getresponse()
        raw = resp.read(65536)
        if resp.status != 200:
            return None
        data = json.loads(raw.decode("utf-8"))
        present = data.get("present") if isinstance(data, dict) else None
        if not isinstance(present, list):
            return None
        return {
            k[len(prefix):] if isinstance(k, str) and k.startswith(prefix) else k
            for k in present
            if isinstance(k, str)
        }
    except (OSError, http.client.HTTPException, ValueError):
        return None
    finally:
        conn.close()


def _prism_ac_get(sock_path, digest_hex, *, timeout_s=None):
    if not sock_path or not digest_hex:
        return None
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    conn = _PrismUnixHTTP(sock_path, timeout=eff_timeout)
    try:
        conn.request("GET", f"/v1/ac/{_PRISM_VERIFY_AC_SCOPE}/{digest_hex}")
        resp = conn.getresponse()
        raw = resp.read(65536)
        if resp.status != 200:
            return None
        data = json.loads(raw.decode("utf-8"))
        if not isinstance(data, dict):
            return None
        cache_hdr = resp.headers.get("X-Prism-Cache")
        if cache_hdr:
            data = dict(data)
            data["_x_prism_cache"] = cache_hdr
        return data
    except (OSError, http.client.HTTPException, ValueError):
        return None
    finally:
        conn.close()


def _prism_ac_put(sock_path, digest_hex, payload, *, timeout_s=None):
    if not sock_path or not digest_hex:
        return False
    body = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    if len(body) > 60000:
        return False
    eff_timeout = _prism_ac_timeout_s() if timeout_s is None else timeout_s
    conn = _PrismUnixHTTP(sock_path, timeout=eff_timeout)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{_PRISM_VERIFY_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_VERIFY_AC_TTL_S),
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except (OSError, http.client.HTTPException, ValueError):
        return False
    finally:
        conn.close()


def execute(repo, item, timeout):
    name, phase, label, argv = item
    started = time.monotonic()
    result = {"id": name, "phase": phase, "label": label, "argv": argv,
              "status": "unsupported", "executed": False, "exit_code": None,
              "output_sha256": None, "tests": None, "cancelled": False}
    script = repo / argv[1]
    result["script_sha256"] = receipt.digest(script.read_bytes()) if script.is_file() else None
    # Child output never fills a pipe or the public receipt. Retain a bounded
    # diagnostic tail for this local invocation; the temporary raw log is removed.
    with tempfile.TemporaryFile() as log:
        proc = None
        try:
            with _ACTIVE_PROCESSES_LOCK:
                # Cancellation sets the event before taking this lock. A
                # worker that has not started yet therefore cannot cross
                # Popen after the cancellation snapshot.
                if _CANCEL_REQUESTED.is_set():
                    result["status"] = "interrupted"
                    result["cancelled"] = True
                    output = "Interrupted before this check started."
                else:
                    child_env = _prism_daemon_env()
                    proc = subprocess.Popen(argv, cwd=repo, stdout=log, stderr=subprocess.STDOUT,
                                            start_new_session=True,
                                            **({"env": child_env} if child_env is not None else {}))
                    _ACTIVE_PROCESSES.add(proc)
            if proc is None:
                result["elapsed_seconds"] = round(time.monotonic() - started, 3)
                return result, output
            result["executed"] = True
            try:
                code = proc.wait(timeout=timeout)
                result["status"] = "passed" if code == 0 else "failed"
                if code < 0 or code in (130, 143):
                    result["status"] = "interrupted"
                if _CANCEL_REQUESTED.is_set():
                    result["status"] = "interrupted"
                    result["cancelled"] = True
                result["exit_code"] = code
            except (subprocess.TimeoutExpired, KeyboardInterrupt) as error:
                stop_process(proc)
                result["status"] = "interrupted"
                result["exit_code"] = proc.returncode
                result["cancelled"] = isinstance(error, KeyboardInterrupt)
            log.seek(0)
            hashed = hashlib.sha256()
            tail = b""
            for chunk in iter(lambda: log.read(65536), b""):
                hashed.update(chunk)
                tail = (tail + chunk)[-8192:]
            result["output_sha256"] = hashed.hexdigest()
            output = tail.decode("utf-8", errors="replace")
            if phase == "tests":
                counts, ok = receipt.unittest_summary(output)
                result["tests"] = counts
                if result["status"] == "passed" and not (ok and (counts["executed"] or 0) > 0):
                    result["status"] = "failed"
                    output += "\nNo usable nonzero unittest execution summary; tests claim failed.\n"
        except OSError as error:
            output = str(error)
        finally:
            if proc is not None:
                with _ACTIVE_PROCESSES_LOCK:
                    _ACTIVE_PROCESSES.discard(proc)
    result["elapsed_seconds"] = round(time.monotonic() - started, 3)
    return result, output


def swift_paths(repo, names):
    root = repo.resolve()
    paths = []
    seen = set()
    for name in names:
        path = (root / name).resolve()
        if not path.is_relative_to(root) or not path.is_file() or path.suffix != ".swift":
            raise ValueError(f"--swift requires an existing .swift file inside the checkout: {name}")
        if path not in seen:
            seen.add(path)
            paths.append(path)
    return paths


def observe_swift_inputs(repo, paths):
    root = repo.resolve()
    inputs = []
    for path in paths:
        try:
            digest = file_sha256(path)
        except OSError:
            digest = None
        inputs.append({"path": str(path.relative_to(root)), "sha256": digest})
    return inputs


def changed_path_sets(repo, base, error_kind="inputs"):
    """Discover static and Swift paths from one status-aware Git scan."""
    def git(*args):
        return subprocess.run(["git", "-C", str(repo), *args], capture_output=True,
                              check=True, timeout=15).stdout
    try:
        base_sha = git("rev-parse", "--verify", "--end-of-options", f"{base}^{{commit}}").decode().strip()
        merge_base = git("merge-base", base_sha, "HEAD").decode().strip()
        changed = git("diff", "--name-status", "-z", "--diff-filter=ACDMRTUXB", "--no-renames",
                      merge_base, "--")
        # Managed native caches may predate the checkout's ignore rules. Do not
        # select generated test runners there as contributor source edits.
        untracked = git("ls-files", "--others", "--exclude-standard", "-z", "--",
                        ".", ":(top,exclude).glaeda/apple-build/**")
    except (OSError, subprocess.SubprocessError) as error:
        raise ValueError(f"Cannot select changed {error_kind} against {base!r}; "
                         "check the Git checkout and local base ref") from error
    # Interpreted custom-sidebar templates use `.swift` as their runtime file
    # extension, but are SwiftUI-style source snippets rather than Swift files
    # for the compiler. Keep them out of the native syntax preflight.
    def eligible(p):
        return (p and b"/Resources/CustomSidebarTemplates/" not in p
                and b"Examples/CustomSidebars/" not in p)

    # --no-renames guarantees one path per status. Keep deleted and
    # type-changed inputs in the static scope but out of the Swift parser.
    fields = changed.split(b"\0")[:-1]
    tracked = list(zip(fields[::2], fields[1::2]))
    new = {p for p in untracked.split(b"\0") if eligible(p)}
    static = new | {p for _, p in tracked if eligible(p)}
    swift = new | {p for status, p in tracked if status[:1] in (b"A", b"C", b"M", b"R") and eligible(p)}
    evidence = {"base_ref": base, "base_sha": base_sha, "merge_base_sha": merge_base,
                "excluded_untracked_prefixes": [".glaeda/apple-build/"],
                "contents": "current working tree, including staged/unstaged and nonignored untracked files"}
    return sorted(map(os.fsdecode, static)), sorted(os.fsdecode(p) for p in swift if p.endswith(b".swift")), evidence


def shared_changed_paths(repo, affected, swift_changed):
    # Reuse only within this invocation and only for the same requested ref.
    if affected is not None and affected == swift_changed:
        return changed_path_sets(repo, affected)
    return None


def changed_files(repo, base, include_deleted=False, discovery=None):
    """Select the current working-tree contents, including nonignored new files."""
    if discovery is None:
        discovery = changed_path_sets(repo, base, "inputs" if include_deleted else "Swift files")
    static, swift, evidence = discovery
    # The static selector adds its own reasons to evidence; keep the Swift
    # selection's metadata independent even when the Git scan is shared.
    return (static if include_deleted else swift), dict(evidence)


def changed_swift_files(repo, base, discovery=None):
    return changed_files(repo, base, discovery=discovery)


def stdin_swift_files(data):
    if data and not data.endswith(b"\0"):
        raise ValueError("--swift-stdin0 requires NUL-terminated paths; use git ... -z")
    return [os.fsdecode(p) for p in data.split(b"\0") if p.endswith(b".swift")]


class PreflightTiming:
    """Monotonic wall-time evidence; never a verification decision."""

    def __init__(self, clock=None):
        self.clock = time.monotonic if clock is None else clock
        self.started = self.previous = self.clock()
        self.stages = {}
        self.reports = {}
        self.first_actionable = None

    def mark_stage(self, name):
        now = self.clock()
        self.stages[name] = round(now - self.previous, 6)
        self.previous = now

    def record_report(self, check_id, status):
        offset = round(self.clock() - self.started, 6)
        self.reports.setdefault(check_id, offset)
        if status in ("failed", "unsupported", "interrupted") and self.first_actionable is None:
            self.first_actionable = offset

    def snapshot(self):
        return {
            "stage_seconds": dict(self.stages),
            "total_seconds": round(self.previous - self.started, 6),
            "check_report_seconds": dict(self.reports),
            "first_check_report_seconds": min(self.reports.values(), default=None),
            "first_actionable_report_seconds": self.first_actionable,
        }


def run(repo, selected, timeout, stream=sys.stdout, swift_files=None, swift_changed=None, swift_stdin0=None,
        affected=None, jobs=1, no_prism_cache=False):
    if not isinstance(jobs, int) or jobs < 1:
        raise ValueError("jobs must be a positive integer")
    timing = PreflightTiming()
    before = receipt.observe(repo)
    timing.mark_stage("source_before")
    discovery = shared_changed_paths(repo, affected, swift_changed)
    affected_selection = None
    if affected is not None:
        selected, affected_selection = affected_checks(repo, affected, discovery=discovery)
        affected_before = affected_inputs(repo, affected_selection["paths"])
        explain_affected(affected_selection, stream)
    names = list(swift_files or [])
    selection = {"explicit": bool(names)}
    if swift_changed is not None:
        changed, selection["changed"] = changed_swift_files(repo, swift_changed, discovery=discovery)
        names += changed
    if swift_stdin0 is not None:
        names += stdin_swift_files(swift_stdin0)
        selection["stdin0_sha256"] = receipt.digest(swift_stdin0)
    paths = swift_paths(repo, names)
    swift_requested = bool(paths) or swift_changed is not None or swift_stdin0 is not None
    selected = list(selected)
    if swift_requested and "swift-syntax" not in selected:
        selected.append("swift-syntax")
    if "swift-syntax" in selected and not swift_requested:
        raise ValueError("swift-syntax requires --swift FILE ..., --swift-changed [BASE], or --swift-stdin0")
    timing.mark_stage("selection")
    result = receipt.envelope()
    result["recipe"] = {"id": "cmux-fast-static-checks/v1", "revision": receipt.digest(Path(__file__).read_bytes()),
                        "claim_class": "pre_build_static_sanity",
                        "argv": ["python3", "scripts/verify-local.py"] +
                        [arg for name in selected for arg in ("--only", name)]}
    if affected is not None:
        result["recipe"]["argv"] = ["python3", "scripts/verify-local.py", "--affected", affected]
    if paths:
        result["recipe"]["argv"] += ["--swift"] + [str(p.relative_to(repo.resolve())) for p in paths]
    elif swift_changed is not None:
        result["recipe"]["argv"] += ["--swift-changed", swift_changed]
    elif swift_stdin0 is not None:
        result["recipe"]["argv"] += ["--swift-stdin0"]
    timeout_args = [] if timeout == DEFAULT_TIMEOUT_SECONDS else ["--timeout", str(float(timeout))]
    result["recipe"]["argv"] += timeout_args
    if jobs != 1:
        result["recipe"]["argv"] += ["--jobs", str(jobs)]
    result["source"]["repository"] = "cmux (caller-supplied checkout)"
    result["source"].update(before=before, head_sha=before["commit"], checkout_sha=before["commit"],
                             tree=before.get("tree"))
    result["environment"].update(platform=platform.system(), architecture=platform.machine(),
                                  configuration="static preflight", toolchain=None)
    executions = []
    items = [item for item in CHECKS if item[0] in selected]
    swift_before = observe_swift_inputs(repo, paths)
    compiler = shutil.which("swiftc") if paths else None
    cancelled = False
    if swift_requested:
        items.insert(0, ("swift-syntax", "parsing", f"Swift syntax ({len(paths)} selected files)",
                        ["swiftc", "-frontend", "-parse", "-swift-version", "5",
                         "-D", "DEBUG", "-enable-bare-slash-regex"] +
                        ["./" + str(p.relative_to(repo.resolve())) for p in paths]))
        if compiler:
            # A compiler that can parse the selected files is still useful
            # evidence when its version probe is slow or unavailable on a
            # hosted runner. Keep the receipt honest and distinguish that
            # from an absent compiler without making the guard flaky.
            result["environment"]["toolchain"] = "Swift (version probe unavailable)"
            try:
                version = subprocess.run([compiler, "--version"], capture_output=True, text=True,
                                         timeout=min(timeout, 5), check=True)
                description = (version.stdout + version.stderr).strip()
                if description:
                    result["environment"]["toolchain"] = description[:2048]
            except KeyboardInterrupt:
                cancelled = True
                receipt.check(result, "preparation").update(
                    status="interrupted", executed=True, evidence="Interrupted while observing swiftc --version")
            except (OSError, subprocess.SubprocessError):
                pass  # The parser command still determines this check's result.
    if not items:
        raise ValueError("at least one known check must be selected")
    prism_cache_enabled = (
        not no_prism_cache
        and os.environ.get("CMUX_VERIFY_NO_PRISM_CACHE", "0").strip() != "1"
    )
    prism_sock = _prism_resolve_socket() if prism_cache_enabled else ""
    prism_https = _prism_resolve_https_ac() if prism_cache_enabled else None
    prism_active = bool(prism_sock or prism_https)
    prism_dirty_paths = _prism_dirty_paths(repo) if (prism_active and before.get("tree")) else None
    prism_pending_writes = []
    prism_writes_lock = threading.Lock()
    prism_keys = {}
    if prism_active:
        for item in items:
            if item[0] != "swift-syntax":
                ck = _prism_verify_cache_key(repo, item, before, dirty_paths=prism_dirty_paths)
                if ck:
                    prism_keys[item[0]] = ck
    prismd_present = None
    https_present = None
    if len(prism_keys) > 1:
        ordered_digests = list(dict.fromkeys(prism_keys.values()))
        if prism_sock:
            prismd_present = _prism_ac_has_batch(prism_sock, ordered_digests)
        if prism_https is not None:
            https_query = (
                [d for d in ordered_digests if d not in prismd_present]
                if prismd_present is not None
                else ordered_digests
            )
            if https_query:
                https_present = _prism_https_ac_has_batch(prism_https, https_query)
            else:
                https_present = set()

    def run_item(item):
        if item[0] == "swift-syntax" and not paths:
            execution = {"id": item[0], "phase": item[1], "argv": [], "tests": None,
                         "status": "skipped", "reason": "no_swift_inputs", "executed": False,
                         "cancelled": False, "elapsed_seconds": 0}
            output = "No Swift files selected; parsing skipped."
        elif item[0] == "swift-syntax" and compiler is None:
            execution = {"id": item[0], "phase": item[1], "argv": item[3], "tests": None,
                         "status": "unsupported", "executed": False, "cancelled": False,
                         "elapsed_seconds": 0}
            output = "swiftc is unavailable; select an installed Swift toolchain and retry."
        else:
            cache_key = prism_keys.get(item[0]) if prism_active else None
            if cache_key:
                t_hit = time.monotonic()
                cache_source = "prismd"
                cached = None
                if prism_sock and (prismd_present is None or cache_key in prismd_present):
                    cached = _prism_ac_get(prism_sock, cache_key)
                if cached is None and prism_https is not None and (https_present is None or cache_key in https_present):
                    cached = _prism_https_ac_get(prism_https, cache_key)
                    if cached is not None:
                        cache_source = "prism-https"
                script_p = repo / item[3][1]
                cur_script_sha = receipt.digest(script_p.read_bytes()) if script_p.is_file() else None
                if (
                    cached is not None
                    and cached.get("status") == "passed"
                    and cached.get("id") == item[0]
                    and cached.get("argv") == list(item[3])
                    and cached.get("script_sha256") == cur_script_sha
                ):
                    execution = {
                        "id": item[0],
                        "phase": item[1],
                        "label": item[2],
                        "argv": item[3],
                        "status": "passed",
                        "executed": True,
                        "exit_code": 0,
                        "output_sha256": cached.get("output_sha256"),
                        "script_sha256": cur_script_sha,
                        "tests": cached.get("tests"),
                        "cancelled": False,
                        "cache": cache_source,
                        "elapsed_seconds": round(time.monotonic() - t_hit, 3),
                    }
                    if cached.get("_x_prism_cache"):
                        execution["cache_header"] = cached["_x_prism_cache"]
                    return execution, f"[{cache_source} cache hit]"
            execution, output = execute(repo, item, timeout)
            if cache_key and execution.get("status") == "passed" and not execution.get("cancelled"):
                with prism_writes_lock:
                    prism_pending_writes.append((cache_key, execution))
        return execution, output

    def report(item, execution, output):
        count = execution["tests"]
        details = f'; {count["executed"]} tests executed, {count["skipped"]} skipped' if count and count["executed"] is not None else ""
        cache_tag = f" [{execution['cache']}-cache hit]" if execution.get("cache") else ""
        print(f'{execution["status"].upper()} {item[0]} ({execution["elapsed_seconds"]:.2f}s{details}){cache_tag}', file=stream)
        if execution["status"] != "passed":
            print(output[-8192:].rstrip(), file=stream)
        if execution["status"] not in ("passed", "skipped"):
            rerun = ["python3", "scripts/verify-local.py", "--only", item[0]]
            if item[0] == "swift-syntax":
                rerun += ["--swift"] + [str(p.relative_to(repo.resolve())) for p in paths]
            rerun += timeout_args
            print(f"Rerun from this checkout: {shlex.join(rerun)}", file=stream)
        stream.flush()
        timing.record_report(item[0], execution["status"])

    timing.mark_stage("preparation")
    # CI can overlap independent static recipes on one runner. Keep the local
    # default serial so callers retain the historical output and Ctrl-C
    # behavior, while an explicit jobs value makes the speed tradeoff visible.
    if jobs == 1:
        for item in items:
            if cancelled:
                executions.append({"id": item[0], "phase": item[1], "argv": item[3],
                                   "status": "skipped", "executed": False, "tests": None})
                continue
            print(f"RUN {item[0]}: {item[2]}", file=stream, flush=True)
            execution, output = run_item(item)
            executions.append(execution)
            cancelled = execution["cancelled"]
            report(item, execution, output)
    else:
        if cancelled:
            executions = [{"id": item[0], "phase": item[1], "argv": item[3],
                           "status": "skipped", "executed": False, "tests": None}
                          for item in items]
        else:
            for item in items:
                print(f"RUN {item[0]}: {item[2]}", file=stream, flush=True)
            pool = None
            submitted = []
            reported = set()
            completed = {}
            try:
                pool = ThreadPoolExecutor(max_workers=min(jobs, len(items)))
                for item in items:
                    submitted.append((item, pool.submit(run_item, item)))
                # Deliver completed verdicts immediately, even while an earlier
                # recipe is still running. Keep receipt order independent of
                # completion order so machine consumers see a stable recipe.
                by_future = {future: item for item, future in submitted}
                for future in as_completed(by_future):
                    item = by_future[future]
                    execution, output = future.result()
                    completed[item[0]] = (execution, output)
                    report(item, execution, output)
                    reported.add(item[0])
                results = [completed[item[0]] for item in items]
            except KeyboardInterrupt:
                _CANCEL_REQUESTED.set()
                stop_active_processes()
                for _, future in submitted:
                    future.cancel()
                # A worker may have crossed Popen between the first snapshot
                # and future cancellation. Take one more snapshot before
                # waiting for every worker to settle.
                stop_active_processes()
                if pool is not None:
                    pool.shutdown(wait=True, cancel_futures=True)
                interrupted = ({"status": "interrupted", "executed": False,
                                "exit_code": None, "output_sha256": None, "tests": None,
                                "cancelled": True, "elapsed_seconds": 0})
                results = []
                for item, future in submitted:
                    results.append(
                        (interrupted | {"id": item[0], "phase": item[1], "argv": item[3]},
                         "Interrupted before this check completed.")
                        if future.cancelled() else future.result()
                    )
                # Submission itself can be interrupted. Keep an explicit
                # receipt for every item that never reached the executor.
                for item in items[len(submitted):]:
                    results.append(
                        (interrupted | {"id": item[0], "phase": item[1], "argv": item[3]},
                         "Interrupted before this check was submitted.")
                    )
                cancelled = True
            else:
                pool.shutdown(wait=True)
            finally:
                _CANCEL_REQUESTED.clear()
            for item, (execution, output) in zip(items, results):
                executions.append(execution)
                if item[0] not in reported:
                    report(item, execution, output)
    timing.mark_stage("checks")
    result["source"]["after"] = receipt.observe(repo)
    result["evidence"] = {"kind": "local_static_preflight", "executions": executions}
    if affected_selection is not None:
        affected_selection["inputs_before"] = affected_before
        affected_selection["inputs_after"] = affected_inputs(repo, affected_selection["paths"])
        result["evidence"]["affected_selection"] = affected_selection
    swift_after = observe_swift_inputs(repo, paths)
    if swift_requested:
        result["evidence"]["swift_inputs"] = {"before": swift_before, "after": swift_after}
        selection["paths"] = [str(p.relative_to(repo.resolve())) for p in paths]
        result["evidence"]["swift_selection"] = selection
    timing.mark_stage("source_after")
    result["checks"].append({"phase": "static_analysis", "status": "skipped", "executed": False, "evidence": None})
    for phase in ("parsing", "tests", "static_analysis"):
        matching = [e for e in executions if e["phase"] == phase]
        if not matching:
            continue
        states = {e["status"] for e in matching}
        state = next((s for s in ("interrupted", "unsupported", "failed", "skipped") if s in states), "passed")
        receipt.check(result, phase).update(status=state, executed=any(e["executed"] for e in matching),
                                             evidence="evidence.executions")
    tests = [e for e in executions if e["phase"] == "tests"]
    result["tests"]["selection"] = [e["argv"][1] for e in tests]
    if tests and all(e["tests"] and e["tests"]["executed"] is not None for e in tests):
        for key in ("executed", "runner_reported", "skipped"):
            result["tests"][key] = sum(e["tests"][key] for e in tests)
    result = receipt.assess(result)
    states = {e["status"] for e in executions if e.get("reason") != "no_swift_inputs"}
    if cancelled:
        states.add("interrupted")
    status = next((s for s in ("interrupted", "unsupported", "failed", "skipped") if s in states),
                  "passed" if states else "skipped")
    qualifications = result["assessment"]["qualifications"]
    if paths and (swift_before != swift_after or any(p["sha256"] is None for p in swift_before + swift_after)):
        status = "interrupted"
        qualifications.append("selected_swift_source_drift_observed")
        print("Selected Swift input changed or became unreadable; rerun parsing.", file=stream)
    if affected_selection is not None and (
            affected_before != affected_selection["inputs_after"]
            or any(p["state"] == "unreadable" for p in affected_before)):
        status = "interrupted"
        qualifications.append("affected_input_drift_observed")
        print("Changed input drifted or was unreadable; rerun selection.", file=stream)
    if "source_drift_observed" in qualifications:
        status = "interrupted"
        print("Source changed during checks; rerun against the current checkout.", file=stream)
    if before["commit"] is None or result["source"]["after"]["commit"] is None:
        status = "unsupported"
        print("Git source observations unavailable; run from a CMUX Git checkout.", file=stream)
    can_cache_verdicts = (
        status in ("passed", "failed")
        and not cancelled
        and before["commit"] is not None
        and result["source"]["after"]["commit"] is not None
        and "source_drift_observed" not in qualifications
        and "affected_input_drift_observed" not in qualifications
    )
    if can_cache_verdicts and prism_active and prism_pending_writes:
        for cache_key, ex in prism_pending_writes:
            verdict_payload = {
                "schema": _PRISM_VERIFY_AC_SCHEMA,
                "id": ex["id"],
                "argv": list(ex["argv"]),
                "status": "passed",
                "script_sha256": ex.get("script_sha256"),
                "output_sha256": ex.get("output_sha256"),
                "tests": ex.get("tests"),
            }
            if prism_sock:
                _prism_ac_put(prism_sock, cache_key, verdict_payload)
            if prism_https is not None and not prism_https.get("read_only"):
                _prism_https_ac_put(prism_https, cache_key, verdict_payload)
    result["outcome"] = {"status": status, "scope": "selected preflight checks"}
    if status == "skipped" and not states:
        result["outcome"]["reason"] = "no_swift_inputs"
    print(f'{status.upper()}: {sum(e["executed"] for e in executions)}/{len(items)} selected checks ran. '
          'Native compilation, app tests and app launch were not checked.', file=stream)
    print("Next for Swift changes: use the normal native build/test workflow in CONTRIBUTING.md.", file=stream)
    stream.flush()
    timing.mark_stage("assessment")
    result["evidence"]["timings"] = timing.snapshot()
    return result


def main():
    parser = argparse.ArgumentParser(
        description="Fast pre-build checks: shared CI sanity checks, with optional Swift syntax parsing.",
        usage="%(prog)s [--all | --affected [BASE] | --only CHECK] [options]",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""Start here:
  python3 scripts/verify-local.py                         Choose checks and parse changed Swift automatically
  python3 scripts/verify-local.py --all                   Full CI static recipe
  python3 scripts/verify-local.py --swift-changed origin/main  Include committed branch edits
  python3 scripts/verify-local.py --affected               Run affected static checks
  python3 scripts/verify-local.py --affected origin/main --list  Explain selection without running checks
  python3 scripts/verify-local.py --list                   Preview automatic selection
  python3 scripts/verify-local.py --all --list             Discover every check

Compose (use shell pipefail to preserve producer/check failures):
  git diff --name-only -z --diff-filter=ACMR HEAD -- |
    python3 scripts/verify-local.py --only swift-syntax --swift-stdin0 --receipt -

Defaults use local upstream/HEAD, then origin/HEAD; no fetch. Missing base or CI
uses the full static recipe. Explicit selections override automatic selection.
Parsing is not typechecking or test execution. Empty Swift selections are skipped
(exit 0); a failed, interrupted or unsupported check exits nonzero.
Details and examples: docs/verification-receipts.md""")
    selection = parser.add_argument_group("check selection")
    selection.add_argument("--all", action="store_true", help="Run the full static recipe; Swift parsing remains opt-in")
    selection.add_argument("--only", action="append", metavar="CHECK", choices=[c[0] for c in CHECKS] + ["swift-syntax"],
                        help="Run this named check only; repeat to select several")
    selection.add_argument("--swift-changed", nargs="?", const="HEAD", metavar="BASE",
                        help="Parse dirty/new Swift files; with BASE, also include branch changes since its merge-base")
    selection.add_argument("--affected", nargs="?", const="HEAD", metavar="BASE",
                        help="Select static checks from changed inputs; unknown inputs run all checks; expiry policy always runs")
    selection.add_argument("--list", action="store_true", help="List check names and underlying commands without executing")
    composition = parser.add_argument_group("explicit selection and pipelines")
    composition.add_argument("--swift", nargs="+", action="extend", default=[], metavar="FILE",
                        help="Also parse these checkout-relative Swift files with the installed swiftc (no typecheck/build)")
    composition.add_argument("--swift-stdin0", action="store_true",
                        help="Read NUL-delimited checkout-relative paths from stdin, selecting only .swift files")
    composition.add_argument("--receipt", type=Path, help="Write JSON to this file (outside the source tree), or - for stdout")
    execution = parser.add_argument_group("execution")
    execution.add_argument("--repo", type=Path, default=Path(__file__).resolve().parents[1],
                           help="Trusted target checkout; its scripts execute locally (default: this checkout)")
    execution.add_argument("--timeout", type=float, default=DEFAULT_TIMEOUT_SECONDS,
                           help=f"Seconds per check (default {DEFAULT_TIMEOUT_SECONDS})")
    execution.add_argument("--jobs", type=int, default=1,
                           help="Run independent checks concurrently (default 1; CI may use a bounded value)")
    execution.add_argument("--no-prism-cache", action="store_true",
                           help="Disable local prismd Action Cache lookup/write for static checks")
    args = parser.parse_args()
    if args.all and (args.affected is not None or args.only):
        parser.error("--all, --affected and --only are alternatives")
    automatic = None
    if not args.all and not args.only and args.affected is None:
        automatic = automatic_scope(args.repo.resolve(), os.environ)
        if automatic["mode"] == "affected":
            args.affected = automatic["base_ref"]
        if automatic["mode"] != "ci_full" and not (args.swift or args.swift_stdin0 or args.swift_changed is not None):
            args.swift_changed = automatic["base_ref"] or "HEAD"
        print(automatic["reason"], file=sys.stderr if args.receipt == Path("-") else sys.stdout)
    if args.affected is not None and args.only:
        parser.error("--affected and --only are alternatives; use --list to inspect affected checks")
    if args.list:
        chosen = args.only
        discovery = None
        if args.affected is not None:
            try:
                discovery = shared_changed_paths(args.repo.resolve(), args.affected, args.swift_changed)
                chosen, evidence = affected_checks(args.repo.resolve(), args.affected, discovery=discovery)
            except ValueError as error:
                parser.error(str(error))
            explain_affected(evidence, sys.stdout)
        for name, phase, label, argv in CHECKS:
            if chosen is not None and name not in chosen:
                continue
            print(f"{name}: {label} [{phase}]\n  {' '.join(argv)}")
        if args.swift or args.swift_changed is not None or args.swift_stdin0:
            try:
                swift_names = list(args.swift)
                if args.swift_changed is not None:
                    swift_names += changed_swift_files(args.repo.resolve(), args.swift_changed, discovery=discovery)[0]
                if args.swift_stdin0:
                    swift_names += stdin_swift_files(sys.stdin.buffer.read())
                swift_names = [str(p.relative_to(args.repo.resolve()))
                               for p in swift_paths(args.repo.resolve(), swift_names)]
            except ValueError as error:
                if automatic is None or automatic["mode"] != "full_fallback":
                    parser.error(str(error))
                swift_names = []
                print("Swift input discovery unavailable; supply a Git checkout or explicit files.")
            print(f"swift-syntax: Parse {len(swift_names)} selected Swift files [parsing]")
            for name in swift_names:
                print(f"  {name!r}")
        elif chosen is None or "swift-syntax" in chosen:
            print("swift-syntax: Optional parsing [--swift-changed [BASE], --swift-stdin0, or --swift FILE ...]")
        return 0
    if not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("--timeout must be a finite positive number")
    if args.jobs < 1:
        parser.error("--jobs must be a positive integer")
    selected = args.only or [c[0] for c in CHECKS]
    json_stdout = args.receipt == Path("-")
    try:
        result = run(args.repo.resolve(), selected, args.timeout,
                     stream=sys.stderr if json_stdout else sys.stdout, swift_files=args.swift,
                     swift_changed=args.swift_changed, affected=args.affected,
                     swift_stdin0=sys.stdin.buffer.read() if args.swift_stdin0 else None,
                     jobs=args.jobs, no_prism_cache=args.no_prism_cache)
    except ValueError as error:
        parser.error(str(error))
    if automatic is not None:
        result["evidence"]["automatic_selection"] = automatic
    if args.receipt:
        encoded = json.dumps(result, indent=2, sort_keys=True) + "\n"
        if json_stdout:
            sys.stdout.write(encoded)
        else:
            args.receipt.write_text(encoded)
    return 0 if (result["outcome"]["status"] == "passed" or
                 result["outcome"].get("reason") == "no_swift_inputs") else 1


if __name__ == "__main__":
    sys.exit(main())
