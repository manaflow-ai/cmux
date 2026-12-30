#!/usr/bin/env bash
# User-space macOS arm64 Prism dogfood bootstrap, LaunchAgent installer, and doctor.
# Installs verified arm64 Prism binaries into ~/.local/bin, configures a bounded
# local prismd LaunchAgent on ~/Library/Caches/cmux-prismd/prismd.sock (0600),
# and writes a Rule #0 (Yield-If-Set) shell dropin (~/.config/cmux-prismd/env.sh).
set -euo pipefail

LABEL="com.cmuxterm.hq.prismd"
WARM_LABEL="com.cmuxterm.hq.prism-warm"
PRISM_REPO="manaflow-ai/prism"

REAL_HOME="$(python3 -I -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || printf '%s' "$HOME")"
BIN_DIR="$REAL_HOME/.local/bin"
if [[ -d "$REAL_HOME/.local/state.noindex/prism-store" ]]; then
  STORE_PATH="$REAL_HOME/.local/state.noindex/prism-store"
else
  STORE_PATH="$REAL_HOME/.local/state/prism-store"
fi
CACHE_DIR="$REAL_HOME/Library/Caches/cmux-prismd"
SOCKET_PATH="$CACHE_DIR/prismd.sock"
AC_CACHE_DIR="$CACHE_DIR/ac"
LOG_DIR="$REAL_HOME/Library/Logs/cmux-prismd"
ENV_DROPIN="$REAL_HOME/.config/cmux-prismd/env.sh"
PLIST_PATH="$REAL_HOME/Library/LaunchAgents/$LABEL.plist"
WARM_PLIST_PATH="$REAL_HOME/Library/LaunchAgents/$WARM_LABEL.plist"
WARM_INTERVAL_S="600"
WARM_TIMEOUT_S="300"
WARM_MAX_BYTES="17179869184"
WARM_MIN_FREE_BYTES="10737418240"
WARM_REPOS=()
WARM_REFS=()
WARM_NO_GC="0"
WARM_JSON="0"
AC_MAX_BYTES="2147483648"
AC_MIN_FREE_BYTES="10737418240"
GC_INTERVAL_S="300"
AC_UPSTREAM_URL=""
AC_TOKEN_FILE=""
AC_TENANT=""
ENABLE_REMOTE="0"
LOCAL_ONLY="0"
PRISM_CONFIG_DIR="$REAL_HOME/.config/prism"
RELEASE_TAG=""
SKIP_DOWNLOAD="0"
NO_LAUNCHD="0"
NO_PROBE_UPSTREAM="0"
DRY_RUN="0"
ACTION="install"

usage() {
  cat <<'USAGE'
Usage: scripts/dev/prism-local-setup.sh [command] [options]

Commands (default: install):
  install                   Download/verify arm64 tools, write LaunchAgent + Rule #0 env dropin, start prismd
  doctor                    Inspect local Prism binaries, CAS store, live prismd /health + /v1/stats, upstream AC, and env dropin
  probe-upstream            Run a read-only POST /ac/has capability probe against upstream prism-blobs
  status                    Print live prismd /health and /v1/stats JSON over AF_UNIX
  bench                     Run fast non-destructive local Prism telemetry & latency check
  gc                        Trigger immediate bounded POST /v1/gc over prismd AF_UNIX socket
  ac-run                    Run a local check with prismd L1 Action Cache (--scope S [--input-path P]... [--repo R] -- CMD...)
  hydrate                   Hydrate warm build artifacts via prism-artifact CAS + prismd L1 AC (status|hydrate|publish|ac-run)
  install-hooks             Install opt-in non-blocking post-merge & post-checkout Prism warm hooks into .git/hooks
  uninstall-hooks           Remove managed Prism warm blocks from .git/hooks (preserves other hook content)
  install-warm-agent        Install bounded periodic prism-warm LaunchAgent (safe with custom core.hooksPath)
  uninstall-warm-agent      Unload and remove periodic prism-warm LaunchAgent
  warm-all                  Warm one or more local Git repos sequentially (used by periodic LaunchAgent)
  env                       Print Rule #0 Yield-If-Set shell export snippet
  uninstall                 Unload LaunchAgent and remove plist + env dropin (preserves CAS store)

Options:
  --release-tag TAG         Specific manaflow-ai/prism macos-tools-* tag (default: newest macos-tools-*)
  --bin-dir DIR             Destination binary directory (default: ~/.local/bin)
  --store PATH              Prism CAS store directory
  --socket PATH             AF_UNIX socket path (default: ~/Library/Caches/cmux-prismd/prismd.sock)
  --ac-cache-dir PATH       Bounded L1 Action Cache directory (default: ~/Library/Caches/cmux-prismd/ac)
  --log-dir PATH            LaunchAgent log directory (default: ~/Library/Logs/cmux-prismd)
  --ac-max-bytes N          L1 AC disk cap in bytes (default: 2147483648 = 2 GiB)
  --ac-min-free-bytes N     Free-space floor in bytes (default: 10737418240 = 10 GiB)
  --gc-interval-s N         Periodic L1 AC GC interval in seconds (default: 300)
  --ac-upstream-url URL     Optional HTTPS upstream AC URL (read-only; never Tailscale/SSH)
  --ac-token-file PATH      Optional 0600 Bearer token file for --ac-upstream-url
  --ac-tenant SLUG          Optional upstream tenant slug
  --remote                  Enable read-only remote CAS fallback in prismd
  --local-only              Disable automatic read-only upstream discovery from ~/.config/prism/
  --prism-config-dir DIR    Directory with non-secret routes.env + 0600 r2-token (default: ~/.config/prism)
  --env-dropin PATH         Rule #0 shell dropin path (default: ~/.config/cmux-prismd/env.sh)
  --plist PATH              LaunchAgent plist path (default: ~/Library/LaunchAgents/com.cmuxterm.hq.prismd.plist)
  --skip-download           Do not download release binaries; configure daemon with existing binaries
  --no-launchd              Write plist and env dropin without calling launchctl
  --no-probe-upstream       Skip live read-only POST /ac/has upstream probe during doctor
  --dry-run                 Validate and print rendered plist + env dropin without modifying files
  --repo DIR                Git repository path (repeatable for install-warm-agent / warm-all; default: current dir)
  --ref REF                 Git ref to pre-warm (repeatable for install-warm-agent / warm-all)
  --interval-s N            Periodic warm LaunchAgent interval in seconds (default: 600, bounds [60, 86400])
  --timeout-s N             Per-commit ingest timeout in seconds for warm-all / warm agent (default: 300, bounds [10, 3600])
  --max-bytes N             CAS store GC cap in bytes for warm agent (default: 17179869184 = 16 GiB)
  --min-free-bytes N        CAS store free-space floor in bytes for warm agent (default: 10737418240 = 10 GiB)
  --warm-plist PATH         Periodic warm LaunchAgent plist path (default: ~/Library/LaunchAgents/com.cmuxterm.hq.prism-warm.plist)
  --no-gc                   Skip bounded GC during warm-all
  --json                    Emit JSON output (for warm-all)
  -h, --help                Show this help
USAGE
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT_DEFAULT="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOOK_REPO=""

if [[ $# -gt 0 && "$1" == "ac-run" ]]; then
  shift
  # shellcheck source=scripts/lib/prism-local-env.sh
  source "$REPO_ROOT_DEFAULT/scripts/lib/prism-local-env.sh"
  cmux_prism_ac_run "$@"
  exit $?
fi

if [[ $# -gt 0 && "$1" == "hydrate" ]]; then
  shift
  exec bash "$SCRIPT_DIR/prism-hydrate-artifacts.sh" "$@"
fi

if [[ $# -gt 0 ]]; then
  case "$1" in
    install|doctor|probe-upstream|status|bench|gc|install-hooks|uninstall-hooks|install-warm-agent|uninstall-warm-agent|warm-all|env|uninstall)
      ACTION="$1"
      shift
      ;;
  esac
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    --release-tag) RELEASE_TAG="${2:?missing value for --release-tag}"; shift 2 ;;
    --bin-dir) BIN_DIR="${2:?missing value for --bin-dir}"; shift 2 ;;
    --store) STORE_PATH="${2:?missing value for --store}"; shift 2 ;;
    --socket) SOCKET_PATH="${2:?missing value for --socket}"; shift 2 ;;
    --ac-cache-dir) AC_CACHE_DIR="${2:?missing value for --ac-cache-dir}"; shift 2 ;;
    --log-dir) LOG_DIR="${2:?missing value for --log-dir}"; shift 2 ;;
    --ac-max-bytes) AC_MAX_BYTES="${2:?missing value for --ac-max-bytes}"; shift 2 ;;
    --ac-min-free-bytes) AC_MIN_FREE_BYTES="${2:?missing value for --ac-min-free-bytes}"; shift 2 ;;
    --gc-interval-s) GC_INTERVAL_S="${2:?missing value for --gc-interval-s}"; shift 2 ;;
    --ac-upstream-url) AC_UPSTREAM_URL="${2:?missing value for --ac-upstream-url}"; shift 2 ;;
    --ac-token-file) AC_TOKEN_FILE="${2:?missing value for --ac-token-file}"; shift 2 ;;
    --ac-tenant) AC_TENANT="${2:?missing value for --ac-tenant}"; shift 2 ;;
    --remote) ENABLE_REMOTE="1"; shift ;;
    --local-only) LOCAL_ONLY="1"; shift ;;
    --prism-config-dir) PRISM_CONFIG_DIR="${2:?missing value for --prism-config-dir}"; shift 2 ;;
    --env-dropin) ENV_DROPIN="${2:?missing value for --env-dropin}"; shift 2 ;;
    --plist) PLIST_PATH="${2:?missing value for --plist}"; shift 2 ;;
    --skip-download) SKIP_DOWNLOAD="1"; shift ;;
    --no-launchd) NO_LAUNCHD="1"; shift ;;
    --no-probe-upstream) NO_PROBE_UPSTREAM="1"; shift ;;
    --repo) HOOK_REPO="${2:?missing value for --repo}"; WARM_REPOS+=("$HOOK_REPO"); shift 2 ;;
    --ref) WARM_REFS+=("${2:?missing value for --ref}"); shift 2 ;;
    --interval-s) WARM_INTERVAL_S="${2:?missing value for --interval-s}"; shift 2 ;;
    --timeout-s) WARM_TIMEOUT_S="${2:?missing value for --timeout-s}"; shift 2 ;;
    --max-bytes) WARM_MAX_BYTES="${2:?missing value for --max-bytes}"; shift 2 ;;
    --min-free-bytes) WARM_MIN_FREE_BYTES="${2:?missing value for --min-free-bytes}"; shift 2 ;;
    --warm-plist) WARM_PLIST_PATH="${2:?missing value for --warm-plist}"; shift 2 ;;
    --no-gc) WARM_NO_GC="1"; shift ;;
    --json) WARM_JSON="1"; shift ;;
    --dry-run) DRY_RUN="1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "error: unknown option: $1" >&2; usage >&2; exit 2 ;;
  esac
done

run_py_helper() {
  python3 -I - "$@" <<'PY'
import hashlib
import http.client
import ipaddress
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
from urllib.error import HTTPError, URLError
from urllib.parse import urlparse
from urllib.request import Request, urlopen

MAX_SUN_PATH = 104
FORBIDDEN_RE = re.compile(r"[\x00-\x20\x7f;&|$`'\"\\()<>*?]")
SHA_RE = re.compile(r"^[0-9a-f]{64}$")
SLUG_RE = re.compile(r"^[a-z0-9][a-z0-9._-]{0,63}$")
ROUTES_URL_RE = re.compile(r"^\s*(?:export\s+)?PRISM_REMOTE_URL\s*=\s*(['\"]?)([^'\"\s#]+)\1")
TAILSCALE_CGNAT = ipaddress.ip_network("100.64.0.0/10")
BUNDLE_PREFIXES = ("prism-macos-arm64-", "prism-daemon-macos-arm64-")
UPSTREAM_AC_PROBE_UA = "cmux-prism-local-doctor/1"
UPSTREAM_AC_REDEPLOY_HINT = "gh workflow run prism-blobs-deploy.yml -R manaflow-ai/prism"


def validate_upstream_url(raw: str) -> str:
    val = (raw or "").strip()
    if not val or FORBIDDEN_RE.search(val):
        raise ValueError(f"invalid upstream URL: {raw!r}")
    parsed = urlparse(val)
    scheme = parsed.scheme.lower()
    host = (parsed.hostname or "").lower()
    if not host or parsed.username or parsed.password:
        raise ValueError(f"unsafe upstream URL: {raw!r}")
    if host.endswith(".ts.net") or scheme == "ssh":
        raise ValueError(f"upstream URL refuses Tailscale/SSH: {raw!r}")
    is_loopback = host == "localhost"
    try:
        ip_obj = ipaddress.ip_address(host)
    except ValueError:
        ip_obj = None
    if ip_obj is not None:
        v4 = ip_obj if isinstance(ip_obj, ipaddress.IPv4Address) else ip_obj.ipv4_mapped
        if v4 is not None and v4 in TAILSCALE_CGNAT:
            raise ValueError(f"upstream URL refuses Tailscale CGNAT: {host}")
        is_loopback = ip_obj.is_loopback
    if not (scheme == "https" or (scheme == "http" and is_loopback)):
        raise ValueError(f"upstream URL must use https:// (or loopback http://): {raw!r}")
    return val.rstrip("/")


def validate_token_file(raw: str) -> str:
    path = validate_path(raw, "ac_token_file")
    st = os.stat(path)
    if not stat.S_ISREG(st.st_mode) or (st.st_mode & 0o077) or st.st_size > 4096:
        raise ValueError(f"ac_token_file must be a regular 0600/0400 file <= 4096 bytes: {path}")
    with open(path, "rb") as fh:
        tok = fh.read(4097).rstrip(b"\r\n")
    if b"\x00" in tok or b"\n" in tok or b"\r" in tok or len(tok.strip()) < 16:
        raise ValueError(f"ac_token_file must contain a single-line token >= 16 bytes: {path}")
    return path


def discover_readonly_upstream(config_dir: Path) -> tuple[str | None, str | None]:
    routes = config_dir / "routes.env"
    token = config_dir / "r2-token"
    if not (routes.is_file() and token.is_file()):
        return None, None
    url_raw = None
    for line in routes.read_text(encoding="utf-8").splitlines():
        m = ROUTES_URL_RE.match(line)
        if m:
            url_raw = m.group(2)
            break
    if not url_raw:
        return None, None
    try:
        return validate_upstream_url(url_raw), validate_token_file(str(token))
    except (OSError, ValueError):
        return None, None


def validate_path(raw: str, label: str, *, is_socket: bool = False) -> str:
    if not raw or not raw.startswith("/") or raw == "/":
        raise ValueError(f"{label} must be an absolute non-root path: {raw!r}")
    if FORBIDDEN_RE.search(raw) or ".." in raw.split("/"):
        raise ValueError(f"{label} contains unsafe characters or traversal: {raw!r}")
    low = raw.lower()
    if "ssh://" in low or ".ts.net" in low:
        raise ValueError(f"{label} refuses Tailscale/SSH references: {raw!r}")
    norm = os.path.normpath(raw)
    if is_socket and len(norm.encode("utf-8")) > MAX_SUN_PATH:
        raise ValueError(f"socket_path exceeds {MAX_SUN_PATH} bytes: {norm!r}")
    return norm


class UnixHTTP(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = 5.0) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def unix_json(sock_path: str, method: str, req_path: str, timeout: float = 5.0, body_obj: dict | None = None) -> dict:
    sock = validate_path(sock_path, "socket", is_socket=True)
    conn = UnixHTTP(sock, timeout=timeout)
    try:
        if body_obj is not None:
            raw_req = json.dumps(body_obj, separators=(",", ":")).encode("utf-8")
            headers = {"Content-Type": "application/json", "Content-Length": str(len(raw_req))}
            conn.request(method, req_path, body=raw_req, headers=headers)
        else:
            headers = {"Content-Length": "0"} if method == "POST" else {}
            conn.request(method, req_path, body=b"" if method == "POST" else None, headers=headers)
        resp = conn.getresponse()
        raw = resp.read(1024 * 1024)
    finally:
        conn.close()
    if resp.status != 200:
        raise RuntimeError(f"{method} {req_path} -> HTTP {resp.status}: {raw[:200]!r}")
    data = json.loads(raw.decode("utf-8"))
    if not isinstance(data, dict):
        raise RuntimeError(f"{method} {req_path} did not return JSON object")
    return data


def probe(sock_path: str) -> bool:
    try:
        st = os.stat(sock_path)
    except OSError:
        return False
    if not stat.S_ISSOCK(st.st_mode):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(1.0)
    try:
        s.connect(sock_path)
        return True
    except OSError:
        return False
    finally:
        s.close()


def render_env(sock_path: str, bin_dir: str = "") -> str:
    sock = validate_path(sock_path, "socket", is_socket=True)
    art_line = ""
    if bin_dir:
        art = validate_path(os.path.join(bin_dir, "prism-artifact"), "prism_artifact_bin")
        art_line = (
            f'      if [ -z "${{PRISM_ARTIFACT_BIN+set}}" ] && [ -x "{art}" ]; then\n'
            f'        export PRISM_ARTIFACT_BIN="{art}"\n'
            "      fi\n"
        )
    return (
        "# Managed by scripts/dev/prism-local-setup.sh\n"
        "# Rule #0 (Yield-If-Set): honor explicit PRISM_DAEMON_SOCKET / PRISM_ARTIFACT_BIN (even \"\")\n"
        "# and CMUX_PRISMD_DISABLE=1 / CMUX_PRISM_DAEMON=off kill switches.\n"
        'if [ "${CMUX_PRISMD_DISABLE:-0}" != "1" ]; then\n'
        '  case "$(printf \'%s\' "${CMUX_PRISM_DAEMON:-}" | tr \'[:upper:]\' \'[:lower:]\')" in\n'
        "    0|off|false|no) ;;\n"
        "    *)\n"
        f'      if [ -z "${{PRISM_DAEMON_SOCKET+set}}" ] && [ -S "{sock}" ]; then\n'
        f'        export PRISM_DAEMON_SOCKET="{sock}"\n'
        "      fi\n"
        + art_line
        + "      ;;\n"
        "  esac\n"
        "fi\n"
    )


def render_plist(argv: list[str]) -> str:
    (
        label,
        prismd_bin,
        store,
        sock,
        ac_dir,
        log_dir,
        ac_max,
        ac_min_free,
        gc_s,
        remote_flag,
        upstream_url,
        token_file,
        tenant,
    ) = argv
    prismd_bin = validate_path(prismd_bin, "prismd_bin")
    store = validate_path(store, "store")
    sock = validate_path(sock, "socket", is_socket=True)
    ac_dir = validate_path(ac_dir, "ac_cache_dir")
    log_dir = validate_path(log_dir, "log_dir")
    for name, raw in (("ac_max_bytes", ac_max), ("ac_min_free_bytes", ac_min_free), ("gc_interval_s", gc_s)):
        val = int(raw)
        if val < 0:
            raise ValueError(f"{name} must be non-negative")
    prog_args = [
        prismd_bin,
        "serve",
        store,
        "--socket",
        sock,
        "--socket-mode",
        "0600",
        "--dir-cache-mb",
        "64",
        "--listing-cache-mb",
        "64",
        "--blob-cache-mb",
        "32",
        "--tree-key-cap",
        "4096",
        "--max-conns",
        "64",
        "--ac-cache-mb",
        "32",
        "--ac-cache-dir",
        ac_dir,
        "--ac-max-bytes",
        ac_max,
        "--ac-min-free-bytes",
        ac_min_free,
        "--gc-interval-s",
        gc_s,
    ]
    env_vars = {
        "PRISM_DAEMON_AC_MAX_BYTES": ac_max,
        "PRISM_DAEMON_AC_MIN_FREE_BYTES": ac_min_free,
        "PRISM_DAEMON_GC_INTERVAL_S": gc_s,
    }
    if remote_flag == "1":
        prog_args.append("--remote")
    if upstream_url:
        clean_url = validate_upstream_url(upstream_url)
        prog_args.extend(["--ac-upstream-url", clean_url, "--ac-read-only"])
        if token_file:
            clean_tok = validate_token_file(token_file)
            prog_args.extend(["--ac-token-file", clean_tok])
        if tenant:
            if not SLUG_RE.match(tenant):
                raise ValueError(f"invalid ac_tenant slug: {tenant!r}")
            prog_args.extend(["--ac-tenant", tenant])
            env_vars["PRISM_TENANT"] = tenant
        if remote_flag == "1":
            env_vars["PRISM_REMOTE_URL"] = clean_url
            if token_file:
                env_vars["PRISM_REMOTE_TOKEN_FILE"] = validate_token_file(token_file)
    elif token_file:
        raise ValueError("--ac-token-file requires --ac-upstream-url")
    payload = {
        "Label": label,
        "ProgramArguments": prog_args,
        "EnvironmentVariables": env_vars,
        "RunAtLoad": True,
        "KeepAlive": {"SuccessfulExit": False},
        "ThrottleInterval": 5,
        "ProcessType": "Background",
        "LowPriorityIO": True,
        "Nice": 5,
        "SoftResourceLimits": {"NumberOfFiles": 16384},
        "StandardOutPath": f"{log_dir}/prismd.out.log",
        "StandardErrorPath": f"{log_dir}/prismd.err.log",
    }
    return plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=True).decode("utf-8")


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as fh:
        for chunk in iter(lambda: fh.read(256 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def install_bundle(bundle: Path, manifest_path: Path, bin_dir: Path) -> None:
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    exp_bundle = manifest.get("bundle_sha256", "")
    if not SHA_RE.match(exp_bundle) or sha256_file(bundle) != exp_bundle:
        raise ValueError("bundle sha256 verification failed")
    bin_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="cmux-prism-dl-") as tmp:
        tmp_p = Path(tmp)
        with tarfile.open(bundle, "r:gz") as tf:
            for m in tf.getmembers():
                if m.name.startswith("/") or ".." in Path(m.name).parts or m.issym() or m.islnk() or m.isdev():
                    raise ValueError(f"unsafe archive member: {m.name}")
            if hasattr(tarfile, "data_filter"):
                tf.extractall(tmp_p, filter="data")
            else:
                tf.extractall(tmp_p)
        for name, meta in manifest.get("files", {}).items():
            if not name.startswith("prism"):
                continue
            src = tmp_p / name
            if not src.is_file():
                raise ValueError(f"bundle missing {name}")
            if sha256_file(src) != meta.get("sha256"):
                raise ValueError(f"{name} sha256 verification failed")
            os.chmod(src, 0o755)
            exp_ver = meta.get("version_line", "")
            flag = "--version" if exp_ver or name != "prismd" else "--help"
            ver_out = subprocess.run([str(src), flag], capture_output=True, text=True, timeout=10, check=True).stdout.strip()
            ver = ver_out.splitlines()[0] if ver_out else ""
            if exp_ver and ver != exp_ver:
                raise ValueError(f"{name} version mismatch: {ver!r} != {exp_ver!r}")
            fd, staged = tempfile.mkstemp(prefix=f".{name}.", dir=str(bin_dir))
            os.close(fd)
            try:
                shutil.copy2(src, staged)
                os.chmod(staged, 0o755)
                os.replace(staged, bin_dir / name)
            except BaseException:
                Path(staged).unlink(missing_ok=True)
                raise
            print(f"installed {name}: {ver}")


def install_release_dir(dl_dir: Path, bin_dir: Path) -> None:
    pairs = []
    for prefix in BUNDLE_PREFIXES:
        for bundle in sorted(dl_dir.glob(f"{prefix}*.tar.gz")):
            stem = bundle.name[: -len(".tar.gz")]
            manifest = dl_dir / f"{stem}.manifest.json"
            if not manifest.is_file():
                raise ValueError(f"missing matching manifest for {bundle.name}")
            pairs.append((bundle, manifest))
    if not pairs:
        raise ValueError(f"no prism macos-arm64 tar.gz bundles found in {dl_dir}")
    for bundle, manifest in pairs:
        install_bundle(bundle, manifest, bin_dir)


def bin_ver(path: Path) -> str | None:
    if not (path.is_file() and os.access(path, os.X_OK)):
        return None
    for flag in ("--version", "--help"):
        try:
            proc = subprocess.run([str(path), flag], capture_output=True, text=True, timeout=5, check=False)
            if proc.returncode == 0:
                lines = (proc.stdout or proc.stderr).strip().splitlines()
                if lines:
                    return lines[0]
        except (OSError, subprocess.SubprocessError):
            return None
    return "present"


def probe_upstream_ac(upstream_url: str, token_file: str, tenant: str = "", timeout_s: float = 3.0) -> dict:
    clean_url = validate_upstream_url(upstream_url)
    clean_tok = validate_token_file(token_file)
    clean_tenant = ""
    if tenant:
        if not SLUG_RE.match(tenant):
            raise ValueError(f"invalid ac_tenant slug: {tenant!r}")
        clean_tenant = tenant
    with open(clean_tok, "r", encoding="utf-8") as fh:
        bearer = fh.read(4097).strip()
    route = f"/x/{clean_tenant}/ac/has" if clean_tenant else "/ac/has"
    body = json.dumps({"keys": ["prism-doctor-probe/" + ("0" * 64)]}, separators=(",", ":")).encode("utf-8")
    req = Request(
        clean_url + route,
        data=body,
        headers={
            "Authorization": f"Bearer {bearer}",
            "Content-Type": "application/json",
            "User-Agent": UPSTREAM_AC_PROBE_UA,
        },
        method="POST",
    )
    del bearer
    result = {
        "configured": True,
        "probed": True,
        "ok": False,
        "url": clean_url,
        "route": route,
        "tenant": clean_tenant or None,
        "http_status": None,
        "status": "unreachable",
        "ac_routes_deployed": None,
        "x_prism_cache": None,
        "remediation": None,
        "error": None,
    }
    try:
        with urlopen(req, timeout=timeout_s) as resp:
            code = int(resp.status)
            resp.read(4096)
            result["http_status"] = code
            result["x_prism_cache"] = resp.headers.get("X-Prism-Cache")
            if code == 200:
                result["ok"] = True
                result["status"] = "ok"
                result["ac_routes_deployed"] = True
            else:
                result["status"] = f"http_{code}"
    except HTTPError as exc:
        try:
            code = int(exc.code)
            result["http_status"] = code
            result["x_prism_cache"] = exc.headers.get("X-Prism-Cache") if exc.headers else None
        finally:
            exc.close()
        if code == 404:
            result["status"] = "unsupported_worker_404"
            result["ac_routes_deployed"] = False
            result["remediation"] = (
                f"Upstream Worker at {clean_url} returned HTTP 404 on POST {route} "
                "(pre-PR-#1114/#1130 deployment without Action Cache routes; L2 hits will stay 0). "
                f"Redeploy workers/prism-blobs via: {UPSTREAM_AC_REDEPLOY_HINT}"
            )
        elif code == 401:
            result["status"] = "unauthorized_401"
            result["remediation"] = f"Upstream rejected Bearer token from {clean_tok} (HTTP 401)."
        elif code == 403:
            result["status"] = "forbidden_403"
            result["remediation"] = f"Upstream denied access to {route} (HTTP 403)."
        else:
            result["status"] = f"http_{code}"
    except (URLError, OSError, http.client.HTTPException) as exc:
        result["status"] = "unreachable"
        result["error"] = f"{type(exc).__name__}: {exc}"
    return result


def extract_plist_upstream(plist_path: Path) -> tuple[str | None, str | None, str]:
    if not plist_path.is_file():
        return None, None, ""
    try:
        parsed = plistlib.loads(plist_path.read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError):
        return None, None, ""
    argv = parsed.get("ProgramArguments")
    if not isinstance(argv, list):
        return None, None, ""
    url = tok = None
    tenant = ""
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--ac-upstream-url" and i + 1 < len(argv) and isinstance(argv[i + 1], str):
            url = argv[i + 1]
            i += 2
            continue
        if arg == "--ac-token-file" and i + 1 < len(argv) and isinstance(argv[i + 1], str):
            tok = argv[i + 1]
            i += 2
            continue
        if arg == "--ac-tenant" and i + 1 < len(argv) and isinstance(argv[i + 1], str):
            tenant = argv[i + 1]
            i += 2
            continue
        i += 1
    return url, tok, tenant


cmd = sys.argv[1]
if cmd == "render-env":
    sys.stdout.write(render_env(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else ""))
elif cmd == "render-plist":
    sys.stdout.write(render_plist(sys.argv[2:]))
elif cmd == "install-bundle":
    install_bundle(Path(sys.argv[2]), Path(sys.argv[3]), Path(sys.argv[4]))
elif cmd == "install-release-dir":
    install_release_dir(Path(sys.argv[2]), Path(sys.argv[3]))
elif cmd == "discover-upstream":
    url, tok = discover_readonly_upstream(Path(sys.argv[2]))
    print(json.dumps({"ac_upstream_url": url, "ac_token_file": tok, "configured": bool(url and tok)}, sort_keys=True))
elif cmd == "probe-upstream":
    cfg_dir, explicit_url, explicit_tok, tenant = Path(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5]
    url = explicit_url or None
    tok = explicit_tok or None
    if not url or not tok:
        d_url, d_tok = discover_readonly_upstream(cfg_dir)
        url = url or d_url
        tok = tok or d_tok
    if not url or not tok:
        print(json.dumps({"configured": False, "probed": False, "ok": False, "status": "unconfigured"}, indent=2, sort_keys=True))
        sys.exit(1)
    rep = probe_upstream_ac(url, tok, tenant=tenant)
    print(json.dumps(rep, indent=2, sort_keys=True))
    sys.exit(0 if rep["ok"] else 1)
elif cmd == "status":
    sock = sys.argv[2]
    print(json.dumps({"health": unix_json(sock, "GET", "/health"), "stats": unix_json(sock, "GET", "/v1/stats")}, indent=2, sort_keys=True))
elif cmd == "bench":
    bin_dir, store, sock = Path(sys.argv[2]), Path(sys.argv[3]), sys.argv[4]
    bins = {t: bin_ver(bin_dir / t) for t in ("prism-bench", "prism-attach", "prismd", "prism-artifact")}
    tbc = store / "trees-by-commit"
    apfs_dir = store / "apfs-trees"
    cached_commits = sum(1 for p in tbc.iterdir() if p.is_file()) if tbc.is_dir() else 0
    apfs_trees = sum(1 for p in apfs_dir.iterdir() if p.name.endswith(".complete") and p.is_file()) if apfs_dir.is_dir() else 0
    live = probe(sock)
    health_ms = ac_l1_put_ms = ac_l1_hit_ms = ac_has_1_ms = ac_has_10_ms = stats = err = None
    if live:
        try:
            t0 = time.monotonic()
            unix_json(sock, "GET", "/health", timeout=3.0)
            health_ms = round((time.monotonic() - t0) * 1000.0, 2)
            st = unix_json(sock, "GET", "/v1/stats", timeout=3.0)
            stats = {k: st.get(k) for k in ("uptime_s", "errors", "ac_l1_hits", "ac_l2_hits", "ac_misses", "ac_hit_rate", "ac_disk_entries", "ac_disk_bytes", "upstream_mode")}
        except Exception as exc:
            err = str(exc)
        if err is None:
            probe_digest = hashlib.sha256(b"prism-local-bench-l1-probe-v1").hexdigest()
            probe_path = f"/v1/ac/prism-bench-probe/{probe_digest}"
            probe_body = b'{"ok":true,"probe":"l1"}'
            try:
                t0 = time.monotonic()
                c_put = UnixHTTP(sock, timeout=3.0)
                try:
                    c_put.request("PUT", probe_path, body=probe_body, headers={"Content-Type": "application/json", "Content-Length": str(len(probe_body))})
                    r_put = c_put.getresponse()
                    r_put.read(4096)
                finally:
                    c_put.close()
                if r_put.status in (200, 201, 204):
                    ac_l1_put_ms = round((time.monotonic() - t0) * 1000.0, 2)
                    t1 = time.monotonic()
                    c_get = UnixHTTP(sock, timeout=3.0)
                    try:
                        c_get.request("GET", probe_path)
                        r_get = c_get.getresponse()
                        got = r_get.read(4096)
                    finally:
                        c_get.close()
                    if r_get.status == 200 and got == probe_body:
                        ac_l1_hit_ms = round((time.monotonic() - t1) * 1000.0, 2)
            except Exception:
                pass
            for count in (1, 10):
                keys = [f"prism-bench-probe/{i:064x}" for i in range(count)]
                t0 = time.monotonic()
                try:
                    unix_json(sock, "POST", "/v1/ac/has", timeout=5.0, body_obj={"keys": keys})
                    ms = round((time.monotonic() - t0) * 1000.0, 2)
                    if count == 1:
                        ac_has_1_ms = ms
                    else:
                        ac_has_10_ms = ms
                except Exception:
                    pass
    ok = bool(live and err is None and bins.get("prism-bench") and bins.get("prismd"))
    print(json.dumps({
        "ok": ok,
        "binaries": bins,
        "store": {"path": str(store), "exists": store.is_dir(), "cached_commits": cached_commits, "apfs_tree_cache_entries": apfs_trees},
        "daemon": {"socket": sock, "live": live, "health_ms": health_ms, "ac_l1_put_ms": ac_l1_put_ms, "ac_l1_hit_ms": ac_l1_hit_ms, "ac_has_1_ms": ac_has_1_ms, "ac_has_10_ms": ac_has_10_ms, "stats": stats, "error": err},
    }, indent=2, sort_keys=True))
    sys.exit(0 if ok else 1)
elif cmd == "gc":
    sock = sys.argv[2]
    store = Path(sys.argv[3]) if len(sys.argv) > 3 else None
    rep = unix_json(sock, "POST", "/v1/gc")
    if store is not None:
        apfs_dir = store / "apfs-trees"
        apfs_gc = {"kept": [], "evicted": [], "tmp_reaped": 0}
        if apfs_dir.is_dir():
            now = time.time()
            try:
                max_keep = max(1, min(int(os.environ.get("PRISM_APFS_TREE_CACHE_MAX", "2").strip()), 8))
            except ValueError:
                max_keep = 2
            complete = []
            complete_set = set()
            for p in list(apfs_dir.iterdir()):
                if p.name.startswith(".tmp-"):
                    try:
                        if now - p.stat().st_mtime >= 3600:
                            shutil.rmtree(p, ignore_errors=True)
                            apfs_gc["tmp_reaped"] += 1
                    except OSError:
                        pass
                elif p.name.endswith(".complete") and p.is_file():
                    h = p.name[: -len(".complete")]
                    if len(h) == 64 and (apfs_dir / h).is_dir():
                        complete_set.add(h)
                        try:
                            complete.append((p.stat().st_mtime_ns, p.stat().st_mtime, h))
                        except OSError:
                            pass
                    else:
                        p.unlink(missing_ok=True)
            for p in list(apfs_dir.iterdir()):
                if not p.name.startswith(".") and not p.name.endswith(".complete") and p.is_dir() and p.name not in complete_set:
                    try:
                        if now - p.stat().st_mtime >= 3600:
                            shutil.rmtree(p, ignore_errors=True)
                            apfs_gc["tmp_reaped"] += 1
                    except OSError:
                        pass
            fresh = []
            for m_ns, m_s, h in complete:
                if now - m_s > 7 * 24 * 3600:
                    (apfs_dir / f"{h}.complete").unlink(missing_ok=True)
                    shutil.rmtree(apfs_dir / h, ignore_errors=True)
                    apfs_gc["evicted"].append(h)
                else:
                    fresh.append((m_ns, h))
            fresh.sort(reverse=True)
            apfs_gc["kept"] = sorted(h for _, h in fresh[:max_keep])
            for _, h in fresh[max_keep:]:
                (apfs_dir / f"{h}.complete").unlink(missing_ok=True)
                shutil.rmtree(apfs_dir / h, ignore_errors=True)
                apfs_gc["evicted"].append(h)
            apfs_gc["evicted"].sort()
        rep["apfs_tree_gc"] = apfs_gc
    print(json.dumps(rep, indent=2, sort_keys=True))
elif cmd == "doctor":
    bin_dir, store, sock, dropin, plist = (
        Path(sys.argv[2]),
        Path(sys.argv[3]),
        sys.argv[4],
        Path(sys.argv[5]),
        Path(sys.argv[6]),
    )
    probe_up = (sys.argv[7] == "1") if len(sys.argv) > 7 else True
    bins = {t: {"path": str(bin_dir / t), "version": bin_ver(bin_dir / t)} for t in ("prism-bench", "prism-attach", "prismd", "prism-artifact")}
    live = probe(sock)
    health = stats = err = None
    if live:
        try:
            health = unix_json(sock, "GET", "/health", timeout=3.0)
            stats = unix_json(sock, "GET", "/v1/stats", timeout=3.0)
        except Exception as exc:
            err = str(exc)
    up_url, up_tok, up_tenant = extract_plist_upstream(plist)
    if up_url and up_tok:
        if probe_up:
            try:
                upstream_ac = probe_upstream_ac(up_url, up_tok, tenant=up_tenant, timeout_s=2.5)
            except ValueError as exc:
                upstream_ac = {"configured": True, "probed": False, "ok": False, "url": up_url, "status": "invalid_config", "error": str(exc)}
        else:
            upstream_ac = {"configured": True, "probed": False, "ok": None, "url": up_url, "status": "skipped"}
    else:
        upstream_ac = {"configured": False, "probed": False, "ok": None, "url": up_url, "status": "unconfigured"}
    def _probe_launchctl(agent_label):
        if sys.platform != "darwin":
            return {"loaded": None, "pid": None, "last_exit_status": None}
        try:
            lp = subprocess.run(["launchctl", "list"], capture_output=True, text=True, timeout=5, check=False)
        except (OSError, subprocess.TimeoutExpired):
            return {"loaded": None, "pid": None, "last_exit_status": None}
        if lp.returncode != 0:
            return {"loaded": None, "pid": None, "last_exit_status": None}
        for ln in lp.stdout.splitlines():
            parts = ln.strip().split("\t")
            if len(parts) < 3:
                parts = ln.strip().split()
            if len(parts) >= 3 and parts[2] == agent_label:
                pid_val = int(parts[0]) if parts[0].isdigit() else None
                try:
                    ex_val = int(parts[1])
                except ValueError:
                    ex_val = None
                return {"loaded": True, "pid": pid_val, "last_exit_status": ex_val}
        return {"loaded": False, "pid": None, "last_exit_status": None}

    warm_plist_path = plist.parent / "com.cmuxterm.hq.prism-warm.plist"
    la_state = _probe_launchctl("com.cmuxterm.hq.prismd") if plist.is_file() else {"loaded": False, "pid": None, "last_exit_status": None}
    wa_state = _probe_launchctl("com.cmuxterm.hq.prism-warm") if warm_plist_path.is_file() else {"loaded": False, "pid": None, "last_exit_status": None}
    warm_agent_info = {
        "label": "com.cmuxterm.hq.prism-warm",
        "path": str(warm_plist_path),
        "installed": warm_plist_path.is_file(),
        **wa_state,
    }
    if warm_plist_path.is_file() and wa_state.get("loaded") is True and isinstance(wa_state.get("last_exit_status"), int) and wa_state["last_exit_status"] != 0:
        warm_agent_info["remediation"] = (
            f"com.cmuxterm.hq.prism-warm last exited {wa_state['last_exit_status']}. "
            "Inspect ~/Library/Logs/cmux-prismd/warm-agent.err.log and refresh with prism-local-setup.sh install-warm-agent."
        )
    ok = bool(bins["prism-bench"]["version"] and bins["prismd"]["version"] and live and health and health.get("ok"))
    report = {
        "ok": ok,
        "binaries": bins,
        "store": {"path": str(store), "exists": store.is_dir()},
        "daemon": {"socket": sock, "live": live, "health": health, "stats": stats, "error": err},
        "upstream_ac": upstream_ac,
        "launch_agent": {"label": "com.cmuxterm.hq.prismd", "path": str(plist), "installed": plist.is_file(), **la_state},
        "warm_agent": warm_agent_info,
        "env_dropin": {"path": str(dropin), "installed": dropin.is_file()},
    }
    print(json.dumps(report, indent=2, sort_keys=True))
    sys.exit(0 if ok else 1)
elif cmd in ("install-hooks", "uninstall-hooks"):
    repo_dir = Path(sys.argv[2]).resolve()
    worktree_py = Path(sys.argv[3]).resolve()
    store_dir = sys.argv[4]
    proc = subprocess.run(
        ["git", "-C", str(repo_dir), "rev-parse", "--path-format=absolute", "--git-common-dir"],
        capture_output=True, text=True, timeout=15, check=False,
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise SystemExit(f"not a git repository: {repo_dir}")
    hooks_dir = Path(proc.stdout.strip()) / "hooks"
    hooks_dir.mkdir(parents=True, exist_ok=True)
    begin = "# >>> cmux-prism-local-auto-warm >>>"
    end = "# <<< cmux-prism-local-auto-warm <<<"
    results = {}
    for hook_name in ("post-merge", "post-checkout"):
        hp = hooks_dir / hook_name
        existing = hp.read_text(encoding="utf-8") if hp.is_file() else ""
        # Strip any prior managed block cleanly.
        lines = existing.splitlines(True)
        kept = []
        inside = False
        for ln in lines:
            if ln.strip() == begin:
                inside = True
                continue
            if inside:
                if ln.strip() == end:
                    inside = False
                continue
            kept.append(ln)
        cleaned = "".join(kept)
        if cmd == "uninstall-hooks":
            if hp.is_file():
                stripped_body = [l for l in cleaned.splitlines() if l.strip() and not l.startswith("#!")]
                if not stripped_body:
                    hp.unlink(missing_ok=True)
                    results[hook_name] = "removed"
                else:
                    hp.write_text(cleaned.rstrip() + "\n", encoding="utf-8")
                    results[hook_name] = "cleaned"
            else:
                results[hook_name] = "absent"
            continue
        cond = '[ "${3:-1}" = "1" ] && ' if hook_name == "post-checkout" else ""
        block = (
            f"{begin}\n"
            'if [ "${CMUX_PRISM_AUTO_WARM:-1}" != "0" ] && [ "${CMUX_PRISMD_DISABLE:-0}" != "1" ]; then\n'
            f'  {cond}command -v prism-bench >/dev/null 2>&1 && [ -f "{worktree_py}" ] && (\n'
            f'    nohup python3 -I "{worktree_py}" prism-warm HEAD --store "{store_dir}" >/dev/null 2>&1 &\n'
            "  )\n"
            "fi\n"
            f"{end}\n"
        )
        if not cleaned.strip():
            new_text = "#!/usr/bin/env bash\n" + block
        else:
            new_text = cleaned.rstrip() + "\n\n" + block
        hp.write_text(new_text, encoding="utf-8")
        os.chmod(hp, 0o755)
        results[hook_name] = str(hp)
    hp_cfg = subprocess.run(
        ["git", "-C", str(repo_dir), "config", "--get", "core.hooksPath"],
        capture_output=True, text=True, timeout=15, check=False,
    )
    custom_hp = hp_cfg.stdout.strip() if hp_cfg.returncode == 0 and hp_cfg.stdout.strip() else None
    if cmd == "install-hooks" and custom_hp:
        print(
            f"note: repo uses custom core.hooksPath ({custom_hp}); Git ignores .git/hooks — consider install-warm-agent instead.",
            file=sys.stderr,
        )
    out_obj = {"ok": True, "action": cmd, "hooks": results}
    if custom_hp:
        out_obj["custom_hooks_path"] = custom_hp
    print(json.dumps(out_obj, indent=2, sort_keys=True))
elif cmd == "render-warm-plist":
    # argv: label setup_sh store_path log_dir bin_dir interval_s timeout_s max_bytes min_free_bytes repos_json refs_json
    w_label = sys.argv[2]
    w_setup = Path(sys.argv[3]).expanduser().resolve()
    w_store = sys.argv[4]
    w_log = sys.argv[5]
    w_bin = sys.argv[6]
    w_interval = int(sys.argv[7])
    w_timeout = int(sys.argv[8])
    w_max_bytes = int(sys.argv[9])
    w_min_free = int(sys.argv[10])
    w_repos = json.loads(sys.argv[11])
    w_refs = json.loads(sys.argv[12])
    if not re.match(r"^[A-Za-z0-9._-]+$", w_label):
        raise SystemExit(f"unsafe LaunchAgent label: {w_label!r}")
    if w_interval < 60 or w_interval > 86400:
        raise SystemExit(f"interval-s must be within [60, 86400], got {w_interval}")
    if w_timeout < 10 or w_timeout > 3600:
        raise SystemExit(f"timeout-s must be within [10, 3600], got {w_timeout}")
    if w_max_bytes <= 0 or w_max_bytes > 256 * 1024 * 1024 * 1024:
        raise SystemExit(f"max-bytes out of bounds: {w_max_bytes}")
    if w_min_free < 0 or w_min_free > 1024 * 1024 * 1024 * 1024:
        raise SystemExit(f"min-free-bytes out of bounds: {w_min_free}")
    if not w_repos:
        raise SystemExit("at least one --repo is required for install-warm-agent")
    for pval, pname in ((str(w_setup), "setup_sh"), (w_store, "store"), (w_log, "log_dir"), (w_bin, "bin_dir")):
        validate_path(pval, pname)
    clean_repos = []
    seen_r = set()
    for r in w_repos:
        rs = str(Path(r).expanduser().resolve())
        validate_path(rs, "repo")
        if rs not in seen_r:
            seen_r.add(rs)
            clean_repos.append(rs)
    eff_refs = w_refs or ["refs/remotes/origin/feat-cmux-next", "refs/remotes/origin/main", "HEAD"]
    prog_args = [
        "/usr/bin/env",
        "bash",
        str(w_setup),
        "warm-all",
        "--store",
        w_store,
        "--max-bytes",
        str(w_max_bytes),
        "--min-free-bytes",
        str(w_min_free),
        "--timeout-s",
        str(w_timeout),
    ]
    for rs in clean_repos:
        prog_args.extend(["--repo", rs])
    for rf in eff_refs:
        if FORBIDDEN_RE.search(rf):
            raise SystemExit(f"unsafe ref in warm agent: {rf!r}")
        prog_args.extend(["--ref", rf])
    w_plist = {
        "Label": w_label,
        "ProgramArguments": prog_args,
        "RunAtLoad": True,
        "StartInterval": w_interval,
        "ProcessType": "Background",
        "LowPriorityIO": True,
        "Nice": 10,
        "EnvironmentVariables": {
            "PATH": f"{w_bin}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "PRISM_STORE": w_store,
        },
        "StandardOutPath": str(Path(w_log) / "warm-agent.out.log"),
        "StandardErrorPath": str(Path(w_log) / "warm-agent.err.log"),
    }
    print(plistlib.dumps(w_plist, fmt=plistlib.FMT_XML, sort_keys=True).decode("utf-8"), end="")
elif cmd == "warm-all":
    # argv: worktree_py store_path max_bytes min_free_bytes timeout_s no_gc emit_json repos_json refs_json
    wt_py = Path(sys.argv[2]).expanduser().resolve()
    w_store = sys.argv[3]
    w_max_bytes = int(sys.argv[4])
    w_min_free = int(sys.argv[5])
    w_timeout = max(1, min(int(sys.argv[6]), 3600))
    no_gc = sys.argv[7] == "1"
    emit_json = sys.argv[8] == "1"
    w_repos = json.loads(sys.argv[9])
    w_refs = json.loads(sys.argv[10]) or ["refs/remotes/origin/feat-cmux-next", "refs/remotes/origin/main", "HEAD"]
    disabled = (
        os.environ.get("CMUX_PRISMD_DISABLE", "").strip() == "1"
        or os.environ.get("CMUX_PRISM_WARM", "1").strip().lower() in ("0", "off", "false", "no")
        or os.environ.get("CMUX_PRISM_AUTO_WARM", "1").strip().lower() in ("0", "off", "false", "no")
    )
    if disabled:
        rep = {"ok": True, "skipped": True, "reason": "disabled_by_env", "repos": []}
        print(json.dumps(rep, indent=2, sort_keys=True) if emit_json else "prism-local warm-all: skipped (disabled)")
        sys.exit(0)
    no_lazy_env = os.environ.copy()
    no_lazy_env["GIT_NO_LAZY_FETCH"] = "1"
    no_lazy_env["GIT_TERMINAL_PROMPT"] = "0"
    results = []
    any_err = False
    for r_idx, r in enumerate(w_repos):
        rp = Path(r).expanduser()
        if not rp.is_dir():
            results.append({"repo": str(rp), "ok": True, "skipped_missing_repo": True})
            continue
        ref_reports = []
        seen_shas = set()
        resolved = []
        for rf in w_refs:
            try:
                rev = subprocess.run(
                    ["git", "-C", str(rp), "rev-parse", "--verify", f"{rf}^{{commit}}"],
                    env=no_lazy_env,
                    capture_output=True, text=True, timeout=15, check=False,
                )
            except (OSError, subprocess.TimeoutExpired):
                continue
            if rev.returncode != 0 or not rev.stdout.strip():
                continue
            sha = rev.stdout.strip()
            if sha in seen_shas:
                continue
            seen_shas.add(sha)
            resolved.append((rf, sha))
        for rf_idx, (rf, sha) in enumerate(resolved):
            is_last = (r_idx == len(w_repos) - 1) and (rf_idx == len(resolved) - 1)
            wcmd = [
                sys.executable, "-I", str(wt_py), "prism-warm", sha,
                "--store", w_store,
                "--max-bytes", str(w_max_bytes),
                "--min-free-bytes", str(w_min_free),
                "--timeout-s", str(w_timeout),
                "--json",
            ]
            if no_gc or not is_last:
                wcmd.append("--no-gc")
            try:
                proc = subprocess.run(wcmd, cwd=str(rp), env=no_lazy_env, capture_output=True, text=True, timeout=w_timeout + 15, check=False)
            except subprocess.TimeoutExpired:
                any_err = True
                ref_reports.append({"ref": rf, "commit": sha, "ok": False, "error": f"prism-warm {sha[:12]} timed out after {w_timeout}s"})
                continue
            except OSError as exc:
                any_err = True
                ref_reports.append({"ref": rf, "commit": sha, "ok": False, "error": f"prism-warm {sha[:12]} exec error: {exc}"})
                continue
            if proc.returncode != 0:
                any_err = True
                ref_reports.append({"ref": rf, "commit": sha, "ok": False, "error": (proc.stderr or proc.stdout).strip()[:200]})
            else:
                try:
                    parsed = json.loads(proc.stdout.strip() or "{}")
                except ValueError:
                    parsed = {"ok": True}
                entry = {"ref": rf, "commit": sha, "ok": bool(parsed.get("ok", True)), "report": parsed}
                if parsed.get("skipped") and parsed.get("reason"):
                    entry["skipped"] = True
                    entry["reason"] = parsed["reason"]
                ref_reports.append(entry)
        results.append({"repo": str(rp), "ok": all(x["ok"] for x in ref_reports), "refs": ref_reports})
    rep = {"ok": not any_err, "skipped": False, "repos": results}
    if emit_json:
        print(json.dumps(rep, indent=2, sort_keys=True))
    else:
        print(f"prism-local warm-all: repos={len(results)} ok={rep['ok']}")
    sys.exit(0 if rep["ok"] else 1)
else:
    raise SystemExit(f"unknown internal cmd: {cmd}")
PY
}

case "$ACTION" in
  env)
    run_py_helper render-env "$SOCKET_PATH" "$BIN_DIR"
    exit 0
    ;;
  status)
    run_py_helper status "$SOCKET_PATH"
    exit 0
    ;;
  bench)
    run_py_helper bench "$BIN_DIR" "$STORE_PATH" "$SOCKET_PATH"
    exit $?
    ;;
  gc)
    run_py_helper gc "$SOCKET_PATH" "$STORE_PATH"
    exit 0
    ;;
  install-hooks|uninstall-hooks)
    run_py_helper "$ACTION" "${HOOK_REPO:-$PWD}" "$REPO_ROOT_DEFAULT/scripts/cmux_worktree.py" "$STORE_PATH"
    exit $?
    ;;
  install-warm-agent)
    _REPOS_JSON="$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${WARM_REPOS[@]:-$PWD}")"
    if [[ ${#WARM_REFS[@]} -gt 0 ]]; then
      _REFS_JSON="$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${WARM_REFS[@]}")"
    else
      _REFS_JSON="[]"
    fi
    WARM_PLIST_CONTENT="$(run_py_helper render-warm-plist "$WARM_LABEL" "$SCRIPT_DIR/prism-local-setup.sh" "$STORE_PATH" "$LOG_DIR" "$BIN_DIR" "$WARM_INTERVAL_S" "$WARM_TIMEOUT_S" "$WARM_MAX_BYTES" "$WARM_MIN_FREE_BYTES" "$_REPOS_JSON" "$_REFS_JSON")"
    if [[ "$DRY_RUN" == "1" ]]; then
      echo "=== [dry-run] $WARM_PLIST_PATH (0644) ==="
      printf '%s\n' "$WARM_PLIST_CONTENT"
      exit 0
    fi
    mkdir -p "$STORE_PATH" "$LOG_DIR" "$(dirname "$WARM_PLIST_PATH")"
    _tmp_wp="$(mktemp "$(dirname "$WARM_PLIST_PATH")/.tmp.cmux-prism-warm.XXXXXX")"
    printf '%s\n' "$WARM_PLIST_CONTENT" > "$_tmp_wp"
    chmod 0644 "$_tmp_wp"
    mv -f "$_tmp_wp" "$WARM_PLIST_PATH"
    if command -v plutil >/dev/null 2>&1; then
      plutil -lint "$WARM_PLIST_PATH" >/dev/null
    fi
    if [[ "$NO_LAUNCHD" != "1" ]] && command -v launchctl >/dev/null 2>&1; then
      launchctl bootout "gui/$(id -u)/$WARM_LABEL" >/dev/null 2>&1 || true
      launchctl bootstrap "gui/$(id -u)" "$WARM_PLIST_PATH"
    fi
    echo "Installed $WARM_LABEL (plist: $WARM_PLIST_PATH, interval: ${WARM_INTERVAL_S}s)"
    exit 0
    ;;
  uninstall-warm-agent)
    if [[ "$NO_LAUNCHD" != "1" ]] && command -v launchctl >/dev/null 2>&1; then
      launchctl bootout "gui/$(id -u)/$WARM_LABEL" >/dev/null 2>&1 || true
    fi
    rm -f "$WARM_PLIST_PATH"
    echo "Uninstalled $WARM_LABEL (CAS store preserved at $STORE_PATH)"
    exit 0
    ;;
  warm-all)
    _REPOS_JSON="$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${WARM_REPOS[@]:-$PWD}")"
    if [[ ${#WARM_REFS[@]} -gt 0 ]]; then
      _REFS_JSON="$(python3 -I -c 'import json,sys; print(json.dumps(sys.argv[1:]))' "${WARM_REFS[@]}")"
    else
      _REFS_JSON="[]"
    fi
    run_py_helper warm-all "$REPO_ROOT_DEFAULT/scripts/cmux_worktree.py" "$STORE_PATH" "$WARM_MAX_BYTES" "$WARM_MIN_FREE_BYTES" "$WARM_TIMEOUT_S" "$WARM_NO_GC" "$WARM_JSON" "$_REPOS_JSON" "$_REFS_JSON"
    exit $?
    ;;
  doctor)
    PROBE_FLAG="1"
    [[ "$NO_PROBE_UPSTREAM" == "1" ]] && PROBE_FLAG="0"
    run_py_helper doctor "$BIN_DIR" "$STORE_PATH" "$SOCKET_PATH" "$ENV_DROPIN" "$PLIST_PATH" "$PROBE_FLAG"
    exit $?
    ;;
  probe-upstream)
    run_py_helper probe-upstream "$PRISM_CONFIG_DIR" "$AC_UPSTREAM_URL" "$AC_TOKEN_FILE" "$AC_TENANT"
    exit $?
    ;;
  uninstall)
    if [[ "$NO_LAUNCHD" != "1" ]] && command -v launchctl >/dev/null 2>&1; then
      launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
    fi
    rm -f "$PLIST_PATH" "$ENV_DROPIN" "$SOCKET_PATH"
    echo "Uninstalled $LABEL (CAS store preserved at $STORE_PATH)"
    exit 0
    ;;
esac

if [[ "$LOCAL_ONLY" != "1" && -z "$AC_UPSTREAM_URL" && -z "$AC_TOKEN_FILE" ]]; then
  DISCOVERED_UPSTREAM="$(run_py_helper discover-upstream "$PRISM_CONFIG_DIR" 2>/dev/null || true)"
  if [[ -n "$DISCOVERED_UPSTREAM" ]]; then
    AUTO_URL="$(printf '%s' "$DISCOVERED_UPSTREAM" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d.get("ac_upstream_url") or "")')"
    AUTO_TOK="$(printf '%s' "$DISCOVERED_UPSTREAM" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(d.get("ac_token_file") or "")')"
    if [[ -n "$AUTO_URL" && -n "$AUTO_TOK" ]]; then
      AC_UPSTREAM_URL="$AUTO_URL"
      AC_TOKEN_FILE="$AUTO_TOK"
      ENABLE_REMOTE="1"
    fi
  fi
fi

PRISMD_BIN="$BIN_DIR/prismd"
PLIST_CONTENT="$(run_py_helper render-plist "$LABEL" "$PRISMD_BIN" "$STORE_PATH" "$SOCKET_PATH" "$AC_CACHE_DIR" "$LOG_DIR" "$AC_MAX_BYTES" "$AC_MIN_FREE_BYTES" "$GC_INTERVAL_S" "$ENABLE_REMOTE" "$AC_UPSTREAM_URL" "$AC_TOKEN_FILE" "$AC_TENANT")"
ENV_CONTENT="$(run_py_helper render-env "$SOCKET_PATH" "$BIN_DIR")"

if [[ "$DRY_RUN" == "1" ]]; then
  echo "=== [dry-run] $PLIST_PATH (0644) ==="
  printf '%s\n' "$PLIST_CONTENT"
  echo "=== [dry-run] $ENV_DROPIN (0644) ==="
  printf '%s\n' "$ENV_CONTENT"
  exit 0
fi

install_atomic_text() {
  local dest="$1" mode="$2" content="$3"
  local dir tmp
  dir="$(dirname "$dest")"
  mkdir -p "$dir"
  tmp="$(mktemp "$dir/.tmp.cmux-prism.XXXXXX")"
  printf '%s\n' "$content" > "$tmp"
  chmod "$mode" "$tmp"
  mv -f "$tmp" "$dest"
}

if [[ "$SKIP_DOWNLOAD" != "1" ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "error: gh CLI not found on PATH (pass --skip-download to configure existing binaries)" >&2
    exit 1
  fi
  if [[ -z "$RELEASE_TAG" ]]; then
    RELEASE_TAG="$(gh release list -R "$PRISM_REPO" --limit 30 --json tagName --jq '[.[] | select(.tagName | startswith("macos-tools-"))][0].tagName')"
  fi
  if [[ -z "$RELEASE_TAG" ]]; then
    echo "error: could not resolve latest macos-tools-* release on $PRISM_REPO" >&2
    exit 1
  fi
  TMP_DL="$(mktemp -d "${TMPDIR:-/tmp}/cmux-prism-dl.XXXXXX")"
  trap 'rm -rf "$TMP_DL"' EXIT
  gh release download "$RELEASE_TAG" -R "$PRISM_REPO" -p "prism-macos-arm64-*" -D "$TMP_DL" --clobber
  # Companion prism-daemon-macos-arm64-* bundle (prismd + prism-artifact) when published by macos-tools-*.
  gh release download "$RELEASE_TAG" -R "$PRISM_REPO" -p "prism-daemon-macos-arm64-*" -D "$TMP_DL" --clobber 2>/dev/null || true
  run_py_helper install-release-dir "$TMP_DL" "$BIN_DIR"
fi

mkdir -p "$STORE_PATH" "$(dirname "$SOCKET_PATH")" "$AC_CACHE_DIR" "$LOG_DIR"
chmod 700 "$(dirname "$SOCKET_PATH")" "$AC_CACHE_DIR" || true

install_atomic_text "$PLIST_PATH" 0644 "$PLIST_CONTENT"
install_atomic_text "$ENV_DROPIN" 0644 "$ENV_CONTENT"

if command -v plutil >/dev/null 2>&1; then
  plutil -lint "$PLIST_PATH" >/dev/null
fi

if [[ "$NO_LAUNCHD" == "1" ]]; then
  echo "Installed prismd plist and Rule #0 env dropin (--no-launchd)."
  exit 0
fi

if [[ ! -x "$PRISMD_BIN" ]]; then
  echo "note: $PRISMD_BIN not installed yet; wrote plist at $PLIST_PATH without starting launchd." >&2
  exit 0
fi

launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"
launchctl kickstart -k "gui/$(id -u)/$LABEL"

for _ in 1 2 3 4 5 6 7 8 9 10; do
  if run_py_helper status "$SOCKET_PATH" >/dev/null 2>&1; then
    break
  fi
  sleep 0.5
done

echo "Installed $LABEL (socket: $SOCKET_PATH)"
echo "Add to ~/.zshrc (Rule #0 Yield-If-Set):"
echo "  [ -f \"$ENV_DROPIN\" ] && source \"$ENV_DROPIN\""
PROBE_FLAG="1"
[[ "$NO_PROBE_UPSTREAM" == "1" ]] && PROBE_FLAG="0"
run_py_helper doctor "$BIN_DIR" "$STORE_PATH" "$SOCKET_PATH" "$ENV_DROPIN" "$PLIST_PATH" "$PROBE_FLAG" || true
