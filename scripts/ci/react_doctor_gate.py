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
import collections
import concurrent.futures
import json
import os
import subprocess
import sys
import re
import tempfile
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


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--project", action="append", help="scan only this project (repeatable)")
    parser.add_argument("--changed-from", metavar="REV", help="scan only projects the diff REV..HEAD touches")
    parser.add_argument("--from-json-dir", metavar="DIR", help="read DIR/<project>.json instead of scanning")
    parser.add_argument("--out-dir", metavar="DIR", help="keep the JSON reports here")
    parser.add_argument("--update-baseline", action="store_true", help="write the scanned projects' counts")
    parser.add_argument("--strict", action="store_true",
                        help="exit 1 on an added error or a failed scan (by default they are warnings: lint never stops a merge)")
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
    if args.from_json_dir:
        binary, project_install_futures = None, {}
    else:
        binary, project_install_futures = _prepare_tool_and_projects(projects, project_scopes)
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
    if not args.from_json_dir and len(projects) > 1 and _scan_workers(len(projects)) > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=_scan_workers(len(projects))) as pool:
            for project in projects:
                scope = project_scopes.get(project)
                if scope is not None and not scope["lint_files"]:
                    continue
                inst_fut = project_install_futures.get(project)
                if inst_fut is not None and inst_fut.exception() is not None:
                    scan_futures[project] = inst_fut
                    continue
                scan_futures[project] = _submit_scan(pool, project)
            concurrent.futures.wait(scan_futures.values())

    for project in projects:
        scope = project_scopes.get(project)
        scoped_files = scope["scoped_files"] if scope is not None else None
        try:
            if args.from_json_dir:
                path = os.path.join(args.from_json_dir, report_name(project) + ".json")
            elif project in scan_futures:
                path = scan_futures[project].result()
            else:
                if scope is None or scope["lint_files"]:
                    inst_fut = project_install_futures.get(project)
                    if inst_fut is not None:
                        inst_fut.result()
                path = _submit_scan(None, project)
            report = load_report(path, scoped=scoped_files is not None)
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
