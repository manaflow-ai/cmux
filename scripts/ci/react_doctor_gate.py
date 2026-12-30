#!/usr/bin/env python3
"""React Doctor ratchet for cmux-next's React projects (https://www.react.doctor/).

React Doctor (pinned in scripts/react-doctor/package.json) scans each project in
PROJECTS. Its error-severity findings are counted per (file, rule) and compared
with scripts/ci/react-doctor-baseline.json, the counts the tree had when the gate
started. A count over its baseline row fails: a change may not add a React Doctor
error. A (file, rule) that is not in the baseline must have zero errors, so new
files start clean. Warnings are reported and never fail.

Fixing errors is free. Lower the baseline in the same commit with
--update-baseline so the gain cannot be spent again; the gate prints a notice
when a row is above what the tree has. Raising a row (a rename moves a file's
rows; a React Doctor bump adds rules) also uses --update-baseline, and the
commit says why.

Counts per file and rule, not line fingerprints: moving code inside a file or
editing the lines around an old finding never fails the gate.

Usage (repo root):
  bun run react-doctor                         # every project, like CI on a dispatch
  python3 scripts/ci/react_doctor_gate.py --changed-from origin/feat-cmux-next
  python3 scripts/ci/react_doctor_gate.py --project webviews --update-baseline
  python3 scripts/ci/react_doctor_gate.py --from-json-dir DIR   # reuse reports (DIR/<name>.json)

React Doctor findings are lint, so by default they never fail (Leo, 2026-11-20: "WHY IS
lint even stopping stuff instead of just being oops"): an added error is a `::warning`
annotation at its file and line plus a step-summary row, and it is fixed forward. A scan
that could not run is a warning too: React Doctor does not type-check or build, and the
projects' own type-check and build jobs catch a broken tree. Exit 0 then. --strict
restores the ratchet's old verdict (exit 1 when a project gained an error or a scan
failed) for a local run that wants it. The scan runs with --no-score, --no-supply-chain and telemetry off: no project
data leaves the machine.
"""
import argparse
import base64
import collections
import concurrent.futures
import hashlib
import http.client
import json
import os
import platform
import socket
import subprocess
import sys
import re
import secrets
import tempfile
import time
import zlib
try:
    import pwd
except ImportError:  # Windows
    pwd = None
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import run_bounded  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
BASELINE = os.path.join(HERE, "react-doctor-baseline.json")
TOOL_DIR = os.path.join(REPO, "scripts", "react-doctor")

# Project directories (repo-relative). `backend` is the bun workspace root of
# backend/apps/dashboard; React Doctor finds the dashboard inside it.
PROJECTS = ["webviews", "agent-chat", "backend", "web", "cmux-tui/frontends/web"]

# A change to any of these rescans every project: they decide what the gate does.
GATE_INPUTS = [
    "scripts/ci/react_doctor_gate.py",
    "scripts/ci/react-doctor-baseline.json",
    "scripts/react-doctor/",
    ".github/workflows/cmux-next-react-doctor.yml",
    "tests/test_react_doctor_gate.py",
]
GITHUB = os.environ.get("GITHUB_ACTIONS") == "true"


def report_name(project):
    return project.replace("/", "_")


def changed_projects(base):
    """Projects a diff from `base` to HEAD touches; every project when the diff is unknown."""
    try:
        out = subprocess.run(["git", "diff", "--name-only", base, "HEAD"], cwd=REPO,
                             capture_output=True, text=True, check=True).stdout
    except (subprocess.CalledProcessError, OSError) as error:
        print(f"react-doctor: diff from {base} unknown ({error}); scanning every project", file=sys.stderr)
        return list(PROJECTS)
    paths = [p for p in out.splitlines() if p]
    return select_projects(paths)


def select_projects(paths):
    """The projects whose files are in `paths`; all of them when a gate input changed."""
    if any(p == g or (g.endswith("/") and p.startswith(g)) for p in paths for g in GATE_INPUTS):
        return list(PROJECTS)
    return [proj for proj in PROJECTS if any(p.startswith(proj + "/") for p in paths)]


# Extensions React Doctor's oxlint pass inspects (`SOURCE_FILE_PATTERN` in react-doctor 0.9).
LINTABLE_SOURCE_EXTS = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".mts", ".astro", ".html")
# Generated bundles/directories React Doctor skips (`GENERATED_BUNDLE_FILE_PATTERN` / `__generated__`).
GENERATED_BUNDLE_RE = re.compile(r"\.(?:iife|umd|global|min)\.m?js$", re.IGNORECASE)
# Static assets/docs/snapshots that never produce React Doctor error diagnostics.
NON_LINTABLE_SAFE_EXTS = (
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".ico", ".bmp",
    ".woff", ".woff2", ".ttf", ".otf", ".eot",
    ".mp4", ".webm", ".wav", ".mp3",
    ".md", ".txt", ".snap", ".jsonl", ".tsv", ".csv",
)
# Stylesheets only affect `require-reduced-motion` when the project depends on a motion library.
STYLE_EXTS = (".css", ".scss", ".sass", ".less")
MOTION_LIBRARY_PACKAGES = frozenset((
    "framer-motion", "motion", "motion-dom", "@react-spring/web", "@react-spring/native",
    "react-spring", "gsap", "animejs", "lottie-react", "lottie-web", "@lottiefiles/dotlottie-react",
    "react-transition-group", "@formkit/auto-animate",
))
# Project config/manifest basenames whose changes can affect linting across unchanged files.
PROJECT_CONFIG_NAMES = frozenset((
    "package.json", "bun.lock", "bunfig.toml", "pnpm-lock.yaml", "package-lock.json", "yarn.lock",
))
PROJECT_CONFIG_PREFIXES = (
    "tsconfig", "jsconfig", "reactCompiler.", "babel.", "metro.", "webpack.", "rollup.",
    "oxlint", "eslint", "react-doctor",
)
# Cap on explicit file arguments for scoped scans; larger diffs fall back to a full project scan.
MAX_SCOPED_FILES = 200


def _is_gate_input(paths):
    return any(p == g or (g.endswith("/") and p.startswith(g)) for p in paths for g in GATE_INPUTS)


def _is_project_config_file(rel):
    base = os.path.basename(rel)
    if base.startswith(".") or base in PROJECT_CONFIG_NAMES:
        return True
    if ".config." in base or base.startswith(PROJECT_CONFIG_PREFIXES):
        return True
    return False


def _is_generated_source(rel):
    return bool(GENERATED_BUNDLE_RE.search(rel)) or rel.startswith("__generated__/") or "/__generated__/" in rel


def _project_has_motion_dep(project):
    pkg_path = os.path.join(REPO, project, "package.json")
    try:
        with open(pkg_path) as handle:
            pkg = json.load(handle)
    except (OSError, ValueError):
        return True  # fail safe: run full scan on CSS if package.json cannot be read
    deps = {}
    deps.update(pkg.get("dependencies") or {})
    deps.update(pkg.get("devDependencies") or {})
    for name in deps:
        if name in MOTION_LIBRARY_PACKAGES or "motion" in name or "react-spring" in name:
            return True
    return False


def _parse_name_status_z(raw):
    """Parse `git diff --name-status -z` output into (all_paths, entries) or None on unknown status."""
    tokens = raw.split("\0")
    if tokens and tokens[-1] == "":
        tokens.pop()
    all_paths = []
    entries = []
    idx = 0
    while idx < len(tokens):
        status = tokens[idx]
        idx += 1
        if not status:
            return None
        code = status[0]
        if code in ("R", "C"):
            if idx + 1 >= len(tokens):
                return None
            old_path, new_path = tokens[idx], tokens[idx + 1]
            idx += 2
            all_paths.extend((old_path, new_path))
            if code == "R":
                entries.append(("D", old_path))
                entries.append(("M", new_path))
            else:
                entries.append(("A", new_path))
        elif code in ("A", "M", "D", "T"):
            if idx >= len(tokens):
                return None
            path = tokens[idx]
            idx += 1
            all_paths.append(path)
            entries.append((code, path))
        else:
            return None
    return all_paths, entries


def changed_diff(base):
    """Return (projects, project_entries, all_paths) for `base..HEAD`; entries is None if diff failed."""
    try:
        res = run_bounded(["git", "diff", "--name-status", "-z", base, "HEAD"], cwd=REPO,
                          capture_output=True, text=True, timeout=60)
        if res.returncode != 0:
            raise subprocess.CalledProcessError(res.returncode, res.args, res.stdout, res.stderr)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError) as error:
        print(f"react-doctor: diff from {base} unknown ({error}); scanning every project", file=sys.stderr)
        return list(PROJECTS), None, []
    parsed = _parse_name_status_z(res.stdout)
    if parsed is None:
        return changed_projects(base), None, []
    all_paths, entries = parsed
    projects = select_projects(all_paths)
    by_project = {proj: [] for proj in projects}
    for code, path in entries:
        for proj in projects:
            prefix = proj + "/"
            if path.startswith(prefix):
                by_project[proj].append((code, path[len(prefix):]))
    return projects, by_project, all_paths


def plan_project_scope(project, entries, all_paths):
    """Return {lint_files, scoped_files} when `project` can be safely file-scoped, else None (full scan).

    A full scan is used whenever a gate input or project config/manifest/security-sensitive file changed,
    when the diff is unavailable or exceeds MAX_SCOPED_FILES, or when CMUX_REACT_DOCTOR_FULL_SCAN=1.
    """
    if os.environ.get("CMUX_REACT_DOCTOR_FULL_SCAN") == "1":
        return None
    if entries is None or not entries or _is_gate_input(all_paths):
        return None
    lint_files = set()
    deleted_files = set()
    has_motion = None
    for code, rel in entries:
        if code == "D":
            deleted_files.add(rel)
            continue
        if _is_project_config_file(rel):
            return None
        lower = rel.lower()
        if lower.endswith(LINTABLE_SOURCE_EXTS):
            if _is_generated_source(rel):
                continue
            if not os.path.isfile(os.path.join(REPO, project, rel)):
                return None
            lint_files.add(rel)
        elif lower.endswith(NON_LINTABLE_SAFE_EXTS):
            continue
        elif lower.endswith(STYLE_EXTS):
            if has_motion is None:
                has_motion = _project_has_motion_dep(project)
            if has_motion:
                return None
        else:
            return None
    if len(lint_files) > MAX_SCOPED_FILES:
        return None
    return {
        "lint_files": sorted(lint_files),
        "scoped_files": lint_files | deleted_files,
    }


def _write_empty_report(out_dir, project):
    out = os.path.join(out_dir, report_name(project) + ".json")
    with open(out, "w") as handle:
        json.dump({"ok": True, "reactDetected": True, "diagnostics": []}, handle)
    return out


def ensure_tool():
    binary = os.path.join(TOOL_DIR, "node_modules", ".bin", "react-doctor")
    if not os.path.exists(binary):
        run_install(TOOL_DIR)
    return binary


def run_install(directory):
    env = {**os.environ, "PLAYWRIGHT_SKIP_BROWSER_DOWNLOAD": "1"}
    if os.path.exists(os.path.join(directory, "bun.lock")):
        helper = os.path.join(REPO, "scripts", "ci", "bun-install.sh")
        cmd = ["bash", helper, "--frozen-lockfile", "--ignore-scripts"] if GITHUB else \
              ["bun", "install", "--frozen-lockfile", "--ignore-scripts"]
    else:
        cmd = ["npm", "ci", "--ignore-scripts", "--no-audit", "--no-fund"]
    print(f"react-doctor: installing {os.path.relpath(directory, REPO)} ({' '.join(cmd[:3])})", file=sys.stderr, flush=True)
    subprocess.run(cmd, cwd=directory, env=env, check=True, stdout=sys.stderr)


def _scan_workers(count):
    if count <= 1:
        return 1
    raw = os.environ.get("CMUX_REACT_DOCTOR_JOBS") or os.environ.get("CMUX_CI_CPU_BUDGET") or ""
    if raw.isdigit() and int(raw) > 0:
        cap = int(raw)
    else:
        cap = os.cpu_count() or 2
    return max(1, min(count, cap, 4))


def _prepare_tool_and_projects(projects, project_scopes=None):
    """Install missing react-doctor tool and project dependencies in parallel.

    Returns (binary, project_install_futures) where each project future is resolved inside
    main()'s per-project error handler (never swallowing TimeoutExpired here).
    """
    active = [
        p for p in projects
        if project_scopes is None or project_scopes.get(p) is None or project_scopes[p]["lint_files"]
    ]
    if not active:
        return None, {}
    binary = os.path.join(TOOL_DIR, "node_modules", ".bin", "react-doctor")
    tasks = []
    if not os.path.exists(binary):
        tasks.append((None, TOOL_DIR))
    for project in active:
        directory = os.path.join(REPO, project)
        if not os.path.isdir(os.path.join(directory, "node_modules")):
            tasks.append((project, directory))
    if len(tasks) <= 1:
        if len(tasks) == 1 and tasks[0][0] is None:
            return ensure_tool(), {}
        return ensure_tool(), {}
    project_futures = {}
    with concurrent.futures.ThreadPoolExecutor(max_workers=_scan_workers(len(tasks))) as pool:
        tool_fut = None
        for project, directory in tasks:
            fut = pool.submit(run_install, directory)
            if project is None:
                tool_fut = fut
            else:
                project_futures[project] = fut
        if tool_fut is not None:
            tool_fut.result()
        # Wait for all project installs to complete before exiting the pool; futures retain
        # any exception so main() reports them cleanly under each project row.
        concurrent.futures.wait(project_futures.values())
    return ensure_tool(), project_futures


def scan(binary, project, out_dir, files=None):
    if files is not None and not files:
        return _write_empty_report(out_dir, project)
    directory = os.path.join(REPO, project)
    if not os.path.isdir(os.path.join(directory, "node_modules")):
        run_install(directory)
    out = os.path.join(out_dir, report_name(project) + ".json")
    env = {**os.environ, "REACT_DOCTOR_NO_TELEMETRY": "1", "NO_COLOR": "1"}
    # The gate ratchets only error-severity diagnostics (`error_counts` ignores warnings).
    # In react-doctor 0.9+, `--no-warnings` skips warning-only whole-corpus maintainability passes
    # (e.g. duplicate-jsx-subtree) while still running every error-severity lint and project rule.
    targets = list(files) if files is not None else ["."]
    cmd = [binary, *targets, "-y", "--no-score", "--no-supply-chain", "--blocking", "none"]
    if os.environ.get("CMUX_REACT_DOCTOR_INCLUDE_WARNINGS") != "1":
        cmd.append("--no-warnings")
    cmd.extend(["--json", "--json-out", out])
    result = run_bounded(cmd, cwd=directory, env=env, capture_output=True, text=True, timeout=1200)
    if result.returncode != 0 or not os.path.exists(out):
        sys.stderr.write(result.stderr[-4000:])
        raise RuntimeError(f"react-doctor exited {result.returncode} on {project}")
    return out


def load_report(path, scoped=False):
    with open(path) as handle:
        report = json.load(handle)
    ok = bool(report.get("ok", False))
    # A file-scoped scan inside a workspace root (e.g. backend/scripts/*.ts outside apps/dashboard)
    # returns ok=True, mode="diff", projects=[] with reactDetected omitted.
    empty_scoped_diff = scoped and ok and report.get("mode") == "diff" and report.get("projects") == []
    if not ok or (not report.get("reactDetected", False) and not empty_scoped_diff):
        raise RuntimeError(f"{path}: scan not ok (ok={report.get('ok')}, reactDetected={report.get('reactDetected')}, "
                           f"error={report.get('error')})")
    for proj_entry in report.get("projects") or []:
        skipped = proj_entry.get("skippedChecks") or []
        if "lint" in skipped:
            reasons = proj_entry.get("skippedCheckReasons") or {}
            raise RuntimeError(f"{path}: react-doctor skipped lint ({reasons.get('lint', 'lint failed or timed out')})")
    return report


def diagnostic_path(diagnostic):
    """The file a diagnostic is in, relative to the scanned project directory."""
    ident = diagnostic.get("id") or ""
    head = ident.split("::", 1)[0]
    return head or diagnostic.get("filePath") or "?"


def error_counts(report):
    counts = collections.Counter()
    for d in report.get("diagnostics", []):
        if d.get("severity") == "error":
            counts[f"{diagnostic_path(d)}::{d.get('plugin')}/{d.get('rule')}"] += 1
    return counts


def compare(project, counts, rows, scoped_files=None):
    """(new, lowered): keys whose count is over the baseline row, keys whose row is over the count."""
    new = {k: (c, rows.get(k, 0)) for k, c in counts.items() if c > rows.get(k, 0)}
    lowered = {
        k: (counts.get(k, 0), b) for k, b in rows.items()
        if (scoped_files is None or k.split("::", 1)[0] in scoped_files) and counts.get(k, 0) < b
    }
    return new, lowered


def annotate(project, report, new_keys, level="warning"):
    """Print each error of a (file, rule) that went over its row, with its file:line, as a LEVEL annotation."""
    lines = []
    for d in report.get("diagnostics", []):
        key = f"{diagnostic_path(d)}::{d.get('plugin')}/{d.get('rule')}"
        if d.get("severity") != "error" or key not in new_keys:
            continue
        path = os.path.normpath(os.path.join(project, diagnostic_path(d)))
        msg = f"{d.get('plugin')}/{d.get('rule')}: {d.get('message', '')} Fix: {d.get('help', '')}".replace("\n", " ")
        if GITHUB:
            print(f"::{level} file={path},line={d.get('line', 1)},col={d.get('column', 1)},"
                  f"title=React Doctor {d.get('rule')}::{msg}")
        lines.append(f"{path}:{d.get('line', '?')}  {msg}")
    return lines


def load_baseline():
    if not os.path.exists(BASELINE):
        return {"projects": {}}
    with open(BASELINE) as handle:
        return json.load(handle)


def write_baseline(baseline):
    baseline["_doc"] = ("React Doctor error counts per project and file::plugin/rule "
                        "(scripts/ci/react_doctor_gate.py). Counts only go down; a raise needs a reason in the commit.")
    baseline["reactDoctor"] = tool_version()
    baseline["projects"] = {p: dict(sorted(r.items())) for p, r in sorted(baseline["projects"].items()) if r}
    with open(BASELINE, "w") as handle:
        json.dump(baseline, handle, indent=1, sort_keys=False)
        handle.write("\n")


def tool_version():
    with open(os.path.join(TOOL_DIR, "package.json")) as handle:
        return json.load(handle)["devDependencies"]["react-doctor"]


def summary(text):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if path:
        with open(path, "a") as handle:
            handle.write(text + "\n")



_PRISM_SUBPROCESS_RUN = subprocess.run
_PRISM_RD_AC_SCOPE = "ci-react-doctor"
_PRISM_RD_AC_SCHEMA = "cmux-react-doctor-gate/v1"
_PRISM_RD_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_MAX_DECOMPRESSED_BYTES = 4 * 1024 * 1024
_PRISM_HAS_BATCH_SIZE = 256
_PRISM_ROOT_CONFIG_FILES = ("package.json", "bun.lock", "bunfig.toml", "tsconfig.json")
_DISK_CACHE_SUBDIR = "react-doctor-cache"
_DISK_MAX_BODY_BYTES = 4 * 1024 * 1024
_DISK_MAX_ENTRIES = 512
_DISK_STALE_TMP_AGE_S = 600
_CLOCK_SKEW_TOLERANCE_S = 300
_HEX64_RE = re.compile(r"^[0-9a-f]{64}$")


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path, timeout=_PRISM_IO_TIMEOUT_S):
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self):
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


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



def _prism_is_disabled(env=None):
    e = os.environ if env is None else env
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if e.get("CMUX_REACT_DOCTOR_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    if e.get("CMUX_NEW_RED_ONLY_RECHECK_PATHS", "").strip():
        return True
    return False


def _prism_probe_socket(path, timeout_s=_PRISM_CONNECT_TIMEOUT_S):
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def _prism_resolve_socket(env=None):
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates = []
    if e.get("CMUX_PRISMD_SOCKET"):
        candidates.append(e["CMUX_PRISMD_SOCKET"])
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = e.get("HOME", "")
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append("/run/cmux-prismd/prismd.sock")
    if e.get("XDG_RUNTIME_DIR"):
        candidates.append(os.path.join(e["XDG_RUNTIME_DIR"], "cmux-prismd", "prismd.sock"))
    seen = set()
    for candidate in candidates:
        if not candidate or candidate in seen:
            continue
        seen.add(candidate)
        if _prism_probe_socket(candidate):
            return candidate
    return ""


def _prism_ac_has(sock_path, digests, *, session=None):
    if not sock_path or not digests:
        return set()
    present = set()
    scope_prefix = f"{_PRISM_RD_AC_SCOPE}/"
    unique = list(dict.fromkeys(digests))
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        for i in range(0, len(unique), _PRISM_HAS_BATCH_SIZE):
            chunk = unique[i : i + _PRISM_HAS_BATCH_SIZE]
            body = json.dumps({"keys": [f"{scope_prefix}{d}" for d in chunk]}).encode("utf-8")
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
                    present.add(item[len(scope_prefix):] if item.startswith(scope_prefix) else item)
        return present
    finally:
        if own_session is not None:
            own_session.close()


def _decode_cached_report_bytes(raw_body, expected_project, expected_digest=None, check_ttl=False):
    try:
        data = json.loads(raw_body.decode("utf-8"))
        if not isinstance(data, dict):
            return None
        if data.get("schema") != _PRISM_RD_AC_SCHEMA or data.get("ok") is not True:
            return None
        if data.get("project") != expected_project:
            return None
        if expected_digest is not None and data.get("digest") != expected_digest:
            return None
        if check_ttl:
            stored_at = data.get("stored_at")
            if not isinstance(stored_at, (int, float)):
                return None
            now = time.time()
            if stored_at > now + _CLOCK_SKEW_TOLERANCE_S or (now - stored_at) > _PRISM_RD_AC_TTL_S:
                return None
        b64 = data.get("report_zlib_b64")
        if not isinstance(b64, str) or not b64:
            return None
        compressed = base64.b64decode(b64.encode("ascii"), validate=True)
        dobj = zlib.decompressobj()
        decompressed = dobj.decompress(compressed, _PRISM_MAX_DECOMPRESSED_BYTES + 1)
        if len(decompressed) > _PRISM_MAX_DECOMPRESSED_BYTES or not dobj.eof:
            return None
        return decompressed
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None


def _encode_cached_report_body(digest_hex, project, mode, raw_report_bytes, *, minify=False, max_body_bytes=_PRISM_MAX_BODY_BYTES):
    try:
        to_compress = raw_report_bytes
        if minify:
            try:
                parsed = json.loads(raw_report_bytes.decode("utf-8"))
                to_compress = json.dumps(parsed, separators=(",", ":")).encode("utf-8")
            except Exception:  # noqa: BLE001
                to_compress = raw_report_bytes
        compressed = zlib.compress(to_compress, level=9 if minify else 6)
        payload = {
            "schema": _PRISM_RD_AC_SCHEMA,
            "ok": True,
            "project": project,
            "mode": mode,
            "digest": digest_hex,
            "stored_at": int(time.time()),
            "report_zlib_b64": base64.b64encode(compressed).decode("ascii"),
        }
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except Exception:  # noqa: BLE001
        return None
    if len(body) > max_body_bytes:
        return None
    return body


def _prism_ac_get_report_bytes(sock_path, digest_hex, expected_project, *, session=None):
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "GET",
            f"/v1/ac/{_PRISM_RD_AC_SCOPE}/{digest_hex}",
            max_read=_PRISM_MAX_BODY_BYTES + 16384,
        )
        if res is None or res[0] != 200:
            return None
        return _decode_cached_report_bytes(res[1], expected_project)
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        if own_session is not None:
            own_session.close()


def _prism_ac_put_report_bytes(sock_path, digest_hex, project, mode, raw_report_bytes, *, session=None):
    body = _encode_cached_report_body(
        digest_hex, project, mode, raw_report_bytes, minify=True, max_body_bytes=_PRISM_MAX_BODY_BYTES
    )
    if body is None:
        return False
    own_session = _PrismUnixSession(sock_path, timeout=_PRISM_IO_TIMEOUT_S) if session is None else None
    active = session if session is not None else own_session
    try:
        res = active.request(
            "PUT",
            f"/v1/ac/{_PRISM_RD_AC_SCOPE}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(_PRISM_RD_AC_TTL_S),
            },
            max_read=4096,
        )
        return res is not None and 200 <= res[0] < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        if own_session is not None:
            own_session.close()


def _disk_cache_is_disabled(env=None):
    e = os.environ if env is None else env
    if e.get("CMUX_REACT_DOCTOR_NO_DISK_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    if e.get("CMUX_REACT_DOCTOR_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    if e.get("CMUX_NEW_RED_ONLY_RECHECK_PATHS", "").strip():
        return True
    return False


def _disk_cache_dir(env=None):
    e = os.environ if env is None else env
    if _disk_cache_is_disabled(e):
        return ""
    for var in ("CMUX_CI_SHARED_CACHE_DIR", "CMUX_CI_CACHE_DIR"):
        base = e.get(var, "").strip()
        if not base or not os.path.isdir(base):
            continue
        target = os.path.join(base, _DISK_CACHE_SUBDIR)
        try:
            os.makedirs(target, exist_ok=True)
        except OSError:
            continue
        if os.access(target, os.W_OK):
            return target
    return ""


def _disk_cache_get_report_bytes(cache_dir, digest_hex, expected_project):
    if not cache_dir or not _HEX64_RE.fullmatch(digest_hex):
        return None
    path = os.path.join(cache_dir, f"{digest_hex}.json")
    try:
        st = os.lstat(path)
        if not os.path.isfile(path) or os.path.islink(path) or st.st_size > _DISK_MAX_BODY_BYTES + 16384:
            return None
        with open(path, "rb") as handle:
            raw = handle.read(_DISK_MAX_BODY_BYTES + 16384)
    except OSError:
        return None
    return _decode_cached_report_bytes(raw, expected_project, expected_digest=digest_hex, check_ttl=True)


def _disk_cache_prune(cache_dir):
    now = time.time()
    entries = []
    try:
        with os.scandir(cache_dir) as it:
            for entry in it:
                try:
                    st = entry.stat(follow_symlinks=False)
                except OSError:
                    continue
                if entry.name.startswith(".tmp."):
                    if now - st.st_mtime > _DISK_STALE_TMP_AGE_S:
                        try:
                            os.unlink(entry.path)
                        except OSError:
                            pass
                elif entry.name.endswith(".json"):
                    entries.append((st.st_mtime, entry.path))
    except OSError:
        return
    if len(entries) <= _DISK_MAX_ENTRIES:
        return
    entries.sort(key=lambda pair: pair[0])
    for _mtime, path in entries[: len(entries) - _DISK_MAX_ENTRIES]:
        try:
            os.unlink(path)
        except OSError:
            pass


def _disk_cache_put_report_bytes(cache_dir, digest_hex, project, mode, raw_report_bytes):
    if not cache_dir or not _HEX64_RE.fullmatch(digest_hex):
        return False
    body = _encode_cached_report_body(
        digest_hex, project, mode, raw_report_bytes, minify=False, max_body_bytes=_DISK_MAX_BODY_BYTES
    )
    if body is None:
        return False
    final_path = os.path.join(cache_dir, f"{digest_hex}.json")
    tmp_path = os.path.join(cache_dir, f".tmp.{digest_hex}.{os.getpid()}.{secrets.token_hex(4)}")
    try:
        with open(tmp_path, "wb") as handle:
            handle.write(body)
        os.replace(tmp_path, final_path)
    except OSError:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        return False
    _disk_cache_prune(cache_dir)
    return True


def _prism_git(repo, *args):
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def _prism_repo_is_clean(repo, pathspecs=()):
    if not os.path.exists(os.path.join(str(repo), ".git")):
        return False
    args = ["status", "--porcelain", "--untracked-files=normal"]
    if pathspecs:
        args.extend(["--", *pathspecs])
    status = _prism_git(repo, *args)
    return status == ""


def _prism_stage_map(repo, pathspecs):
    if not pathspecs:
        return {}
    try:
        proc = _PRISM_SUBPROCESS_RUN(
            ["git", "-C", str(repo), "ls-files", "--stage", "-z", "--", *pathspecs],
            capture_output=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    staged = {}
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        meta = rec[:tab].decode("utf-8", errors="replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(rec[tab + 1:])
        staged[rel] = (meta[0], meta[1])
    return staged


def _prism_build_project_keys(repo, projects, project_scopes, stage_map=None):
    """Compute per-project content-addressed prismd AC keys for clean-tree React Doctor scans.

    Caches only the raw React Doctor JSON report (not the baseline verdict), so baseline edits,
    --update-baseline, and --strict toggles always re-evaluate freshly against cached reports.
    - Full scan (scope is None): keyed on scripts/react-doctor/ + root configs + full <project>/ tree,
      so unrelated project edits stay cached cross-commit.
    - Scoped scan (scope['lint_files']): keyed on scripts/react-doctor/ + root configs + <project>/
      config/manifest files + the exact lint_files blobs (fail-closed if any lint file is untracked).
    """
    active = [
        p for p in projects
        if project_scopes.get(p) is None or project_scopes[p]["lint_files"]
    ]
    if not active:
        return {}
    try:
        with open(os.path.abspath(__file__), "rb") as handle:
            gate_sha = hashlib.sha256(handle.read()).hexdigest()
    except OSError:
        return {}
    if stage_map is None:
        pathspecs = ["scripts/react-doctor", *_PRISM_ROOT_CONFIG_FILES, *active]
        stage_map = _prism_stage_map(repo, pathspecs)
    if stage_map is None:
        return {}

    tool_entries = [
        [rel, stage_map[rel][0], stage_map[rel][1]]
        for rel in sorted(stage_map)
        if rel.startswith("scripts/react-doctor/")
    ]
    if not tool_entries:
        return {}
    root_configs = [
        [rel, stage_map[rel][0], stage_map[rel][1]]
        for rel in _PRISM_ROOT_CONFIG_FILES
        if rel in stage_map
    ]
    include_warnings = os.environ.get("CMUX_REACT_DOCTOR_INCLUDE_WARNINGS") == "1"
    base_doc = {
        "schema": _PRISM_RD_AC_SCHEMA,
        "gate_sha256": gate_sha,
        "include_warnings": include_warnings,
        "tool_tree": tool_entries,
        "root_configs": root_configs,
        "platform": sys.platform,
        "arch": platform.machine(),
    }

    keys = {}
    for project in active:
        prefix = project + "/"
        proj_tracked = [rel for rel in sorted(stage_map) if rel.startswith(prefix)]
        if not proj_tracked:
            continue
        scope = project_scopes.get(project)
        if scope is None:
            key_doc = {
                **base_doc,
                "project": project,
                "mode": "full",
                "project_tree": [[rel, stage_map[rel][0], stage_map[rel][1]] for rel in proj_tracked],
            }
            mode = "full"
        else:
            lint_entries = []
            missing = False
            for rel_in_proj in sorted(scope["lint_files"]):
                full_rel = prefix + rel_in_proj
                entry = stage_map.get(full_rel)
                if entry is None:
                    missing = True
                    break
                lint_entries.append([full_rel, entry[0], entry[1]])
            if missing or not lint_entries:
                continue
            config_entries = [
                [rel, stage_map[rel][0], stage_map[rel][1]]
                for rel in proj_tracked
                if _is_project_config_file(rel[len(prefix):])
            ]
            key_doc = {
                **base_doc,
                "project": project,
                "mode": "scoped",
                "project_configs": config_entries,
                "lint_files": lint_entries,
            }
            mode = "scoped"
        digest = hashlib.sha256(
            json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        keys[project] = (digest, mode)
    return keys


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--project", action="append", help="scan only this project (repeatable)")
    parser.add_argument("--changed-from", metavar="REV", help="scan only projects the diff REV..HEAD touches")
    parser.add_argument("--from-json-dir", metavar="DIR", help="read DIR/<project>.json instead of scanning")
    parser.add_argument("--out-dir", metavar="DIR", help="keep the JSON reports here")
    parser.add_argument("--update-baseline", action="store_true", help="write the scanned projects' counts")
    parser.add_argument("--strict", action="store_true",
                        help="exit 1 on an added error or a failed scan (by default they are warnings: lint never stops a merge)")
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable local prismd action cache lookups and writes")
    args = parser.parse_args(argv)
    level = "error" if args.strict else "warning"

    project_scopes = {}
    if args.project:
        unknown = [p for p in args.project if p not in PROJECTS]
        if unknown:
            parser.error(f"unknown project(s) {unknown}; known: {PROJECTS}")
        projects = args.project
    elif args.changed_from:
        if args.update_baseline or args.from_json_dir:
            projects = changed_projects(args.changed_from)
        else:
            projects, by_project, all_paths = changed_diff(args.changed_from)
            if by_project is not None:
                for proj in projects:
                    project_scopes[proj] = plan_project_scope(proj, by_project.get(proj), all_paths)
    else:
        projects = list(PROJECTS)
    if not projects:
        print("react-doctor: no React project changed; nothing to scan")
        summary("React Doctor: no React project changed.")
        return 0

    out_dir = args.out_dir or tempfile.mkdtemp(prefix="react-doctor-")
    os.makedirs(out_dir, exist_ok=True)

    prism_sock = "" if (args.from_json_dir or args.no_prism_cache) else _prism_resolve_socket()
    disk_cache_dir = "" if (args.from_json_dir or args.no_prism_cache) else _disk_cache_dir()
    prism_clean_scope = ("scripts/react-doctor", *_PRISM_ROOT_CONFIG_FILES, *projects)
    prism_head = ""
    prism_keys = {}
    prism_hit_paths = {}
    cache_hit_tiers = set()
    pending_l1_backfill = []
    if prism_sock or disk_cache_dir:
        with concurrent.futures.ThreadPoolExecutor(max_workers=3) as pool:
            clean_fut = pool.submit(_prism_repo_is_clean, REPO, prism_clean_scope)
            head_fut = pool.submit(_prism_git, REPO, "rev-parse", "--verify", "HEAD")
            stage_fut = pool.submit(_prism_stage_map, REPO, ["scripts/react-doctor", *_PRISM_ROOT_CONFIG_FILES, *projects])
            is_clean = clean_fut.result()
            head_val = head_fut.result() or ""
            stage_map = stage_fut.result() if (is_clean and head_val) else None
        if is_clean and head_val:
            prism_head = head_val
            prism_keys = _prism_build_project_keys(REPO, projects, project_scopes, stage_map=stage_map)
            if prism_keys:
                rd_session = _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) if prism_sock else None
                try:
                    present = (
                        _prism_ac_has(prism_sock, [d for d, _ in prism_keys.values()], session=rd_session)
                        if prism_sock
                        else set()
                    )
                    for project, (digest, _mode) in prism_keys.items():
                        raw_bytes = None
                        hit_tier = ""
                        if prism_sock and digest in present:
                            raw_bytes = _prism_ac_get_report_bytes(prism_sock, digest, project, session=rd_session)
                            if raw_bytes is not None:
                                hit_tier = "prismd"
                        if raw_bytes is None and disk_cache_dir:
                            raw_bytes = _disk_cache_get_report_bytes(disk_cache_dir, digest, project)
                            if raw_bytes is not None:
                                hit_tier = "disk"
                        if raw_bytes is None:
                            continue
                        cached_path = os.path.join(out_dir, report_name(project) + ".json")
                        try:
                            with open(cached_path, "wb") as handle:
                                handle.write(raw_bytes)
                            # Validate cached report before accepting hit so corrupt entries fail open.
                            scope = project_scopes.get(project)
                            load_report(cached_path, scoped=scope is not None)
                            prism_hit_paths[project] = cached_path
                            cache_hit_tiers.add(hit_tier)
                            if hit_tier == "disk" and prism_sock:
                                pending_l1_backfill.append((project, raw_bytes))
                        except (OSError, RuntimeError, ValueError):
                            try:
                                os.unlink(cached_path)
                            except OSError:
                                pass
                finally:
                    if rd_session is not None:
                        rd_session.close()

    uncached_projects = [p for p in projects if p not in prism_hit_paths]
    if args.from_json_dir or not uncached_projects:
        binary, project_install_futures = None, {}
    else:
        binary, project_install_futures = _prepare_tool_and_projects(uncached_projects, project_scopes)
    baseline = load_baseline()
    failed = False
    table = ["| Project | Errors | Baseline | Warnings | New errors |", "|---|---:|---:|---:|---:|"]

    def _submit_scan(pool_obj, project):
        scope = project_scopes.get(project)
        if scope is not None and not scope["lint_files"]:
            print(f"react-doctor: skipping {project} (no lintable source files changed)", file=sys.stderr, flush=True)
            return _write_empty_report(out_dir, project)
        if scope is not None:
            print(f"react-doctor: scanning {project} ({len(scope['lint_files'])} changed file(s))",
                  file=sys.stderr, flush=True)
            if pool_obj is not None:
                return pool_obj.submit(scan, binary, project, out_dir, files=scope["lint_files"])
            return scan(binary, project, out_dir, files=scope["lint_files"])
        print(f"react-doctor: scanning {project}", file=sys.stderr, flush=True)
        if pool_obj is not None:
            return pool_obj.submit(scan, binary, project, out_dir)
        return scan(binary, project, out_dir)

    scan_futures = {}
    if not args.from_json_dir and len(uncached_projects) > 1 and _scan_workers(len(uncached_projects)) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=_scan_workers(len(uncached_projects))) as pool:
            for project in uncached_projects:
                scope = project_scopes.get(project)
                if scope is not None and not scope["lint_files"]:
                    continue
                inst_fut = project_install_futures.get(project)
                if inst_fut is not None and inst_fut.exception() is not None:
                    scan_futures[project] = inst_fut
                    continue
                scan_futures[project] = _submit_scan(pool, project)
            concurrent.futures.wait(scan_futures.values())

    pending_prism_writes = []
    for project in projects:
        scope = project_scopes.get(project)
        scoped_files = scope["scoped_files"] if scope is not None else None
        try:
            if args.from_json_dir:
                path = os.path.join(args.from_json_dir, report_name(project) + ".json")
            elif project in prism_hit_paths:
                path = prism_hit_paths[project]
            elif project in scan_futures:
                path = scan_futures[project].result()
            else:
                if scope is None or scope["lint_files"]:
                    inst_fut = project_install_futures.get(project)
                    if inst_fut is not None:
                        inst_fut.result()
                path = _submit_scan(None, project)
            report = load_report(path, scoped=scoped_files is not None)
            if project in prism_keys and project not in prism_hit_paths:
                try:
                    with open(path, "rb") as handle:
                        pending_prism_writes.append((project, handle.read()))
                except OSError:
                    pass
        except (RuntimeError, OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired, ValueError) as error:
            print(f"::{level} title=React Doctor::{project}: {error}" if GITHUB else f"{level}: {project}: {error}")
            table.append(f"| {project} | scan failed | | | |")
            failed = True
            continue
        counts = error_counts(report)
        warnings = sum(1 for d in report.get("diagnostics", []) if d.get("severity") == "warning")
        rows = baseline["projects"].get(project, {})
        if args.update_baseline:
            baseline["projects"][project] = dict(counts)
            rows = baseline["projects"][project]
        new, lowered = compare(project, counts, rows, scoped_files=scoped_files)
        base_rows = (
            rows if scoped_files is None
            else {k: b for k, b in rows.items() if k.split("::", 1)[0] in scoped_files}
        )
        total, base_total = sum(counts.values()), sum(base_rows.values())
        table.append(f"| {project} | {total} | {base_total} | {warnings} | {sum(c - b for c, b in new.values())} |")
        print(f"react-doctor: {project}: {total} errors (baseline {base_total}), {warnings} warnings")
        if new:
            failed = True
            print(f"react-doctor: {project}: {len(new)} file/rule pair(s) gained errors:")
            for line in annotate(project, report, set(new), level):
                print("  " + line)
            for key, (count, row) in sorted(new.items()):
                print(f"    {key}: {count} (baseline {row})")
        if lowered and not args.update_baseline:
            gain = sum(b - c for c, b in lowered.values())
            note = (f"{project}: {gain} baseline error(s) fixed; lower the baseline in this commit: "
                    f"python3 scripts/ci/react_doctor_gate.py --project {project} --update-baseline")
            print(f"::notice title=React Doctor::{note}" if GITHUB else f"note: {note}")
    if (
        (pending_prism_writes or pending_l1_backfill)
        and (prism_sock or disk_cache_dir)
        and prism_head
        and _prism_git(REPO, "rev-parse", "--verify", "HEAD") == prism_head
        and _prism_repo_is_clean(REPO, prism_clean_scope)
    ):
        rd_put_session = _PrismUnixSession(prism_sock, timeout=_PRISM_IO_TIMEOUT_S) if prism_sock else None
        try:
            for project, raw_bytes in pending_prism_writes:
                digest, mode = prism_keys[project]
                if prism_sock:
                    _prism_ac_put_report_bytes(prism_sock, digest, project, mode, raw_bytes, session=rd_put_session)
                if disk_cache_dir:
                    _disk_cache_put_report_bytes(disk_cache_dir, digest, project, mode, raw_bytes)
            if prism_sock:
                for project, raw_bytes in pending_l1_backfill:
                    digest, mode = prism_keys[project]
                    _prism_ac_put_report_bytes(prism_sock, digest, project, mode, raw_bytes, session=rd_put_session)
        finally:
            if rd_put_session is not None:
                rd_put_session.close()
    if prism_hit_paths:
        tier_label = ", ".join(t for t in ("prismd", "disk") if t in cache_hit_tiers) or "prismd"
        print(f"react-doctor: {len(prism_hit_paths)}/{len(projects)} project(s) cached ({tier_label})")

    if args.update_baseline:
        write_baseline(baseline)
        print(f"react-doctor: wrote {os.path.relpath(BASELINE, REPO)}")
    if failed and args.strict:
        verdict = ("**Failed** (--strict): a change added React Doctor errors (see the annotations), or a scan failed. "
                   "Fix them, or see scripts/ci/react_doctor_gate.py for a reviewed rebaseline.")
    elif failed:
        verdict = ("**Passed with findings** (not blocking): a change added React Doctor errors (see the warning "
                   "annotations), or a scan could not run. Lint never stops a merge; fix them forward, or see "
                   "scripts/ci/react_doctor_gate.py for a reviewed rebaseline.")
        print("react-doctor: findings reported as warnings; lint never fails this check")
    else:
        verdict = "Passed: no project gained an error."
    summary("### React Doctor\n\n" + "\n".join(table) + "\n\n" + verdict)
    return 1 if failed and args.strict else 0


if __name__ == "__main__":
    sys.exit(main())
