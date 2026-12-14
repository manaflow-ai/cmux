#!/usr/bin/env python3
"""Self-describing dev-build manifest generator and fast inspector for cmux.

Embeds a compact, purely-local git manifest (`Contents/Resources/cmux-build-manifest.json`)
inside every dev `.app` bundle (zero network calls) so developers and tooling can
immediately see *what* a dev build contains — branch, commit, base merge-base,
included PR numbers/titles, local uncommitted edit fingerprint, exact tree OID,
dedup key, and supersede key — in milliseconds.

Subcommands:
    generate    Write `cmux-build-manifest.json` from a local git checkout.
    inspect     Display a human-readable (or `--json`) summary of one `.app` bundle.
    list        List all local dev `.app` bundles with branch, commit, PRs, size,
                running state, and duplicate/superseded hints (<50ms).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import plistlib
import re
import socket
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

MANIFEST_REL_PATH = Path("Contents/Resources/cmux-build-manifest.json")
INFO_PLIST_REL_PATH = Path("Contents/Info.plist")
SCHEMA_VERSION = 1

PR_SUBJECT_RE = re.compile(r"\(#(\d+)\)\s*$")
PR_INLINE_RE = re.compile(r"(?:^|[\s(\[])#(\d+)(?:[\s)\]:,]|$)")
PR_BRANCH_RE = re.compile(r"(?:^|[/._-])(?:pr[-_/]?|#)(\d+)(?:$|[/._-])", re.IGNORECASE)
PR_LEADING_NUM_RE = re.compile(r"^(\d{4,7})[-_]")
DEV_APP_RE = re.compile(r"^cmux(?: NEXT)? DEV(?: .*)?\.app$")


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


def _resolve_base_ref(repo: Path, requested: Optional[str]) -> Tuple[str, str]:
    """Return (display_base_name, resolved_git_ref) without any network calls."""
    candidates: List[Tuple[str, str]] = []
    if requested:
        candidates.append((requested, f"refs/remotes/origin/{requested}"))
        candidates.append((requested, requested))
    for name in ("feat-cmux-next", "main"):
        candidates.append((name, f"refs/remotes/origin/{name}"))
        candidates.append((name, f"refs/heads/{name}"))
        candidates.append((name, name))
    for display, ref in candidates:
        out = _git(repo, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}")
        if out and out.strip():
            return display, ref
    return (requested or "feat-cmux-next"), ""


def _parse_pr_from_subject(subject: str) -> Optional[Tuple[int, str]]:
    m = PR_SUBJECT_RE.search(subject)
    if m:
        num = int(m.group(1))
        title = subject[: m.start()].strip()
        return num, title
    m2 = PR_INLINE_RE.search(subject)
    if m2:
        num = int(m2.group(1))
        if num >= 100:
            return num, subject.strip()
    return None


def _infer_active_pr(branch: str, explicit_pr: Optional[int]) -> Optional[int]:
    if explicit_pr and explicit_pr > 0:
        return explicit_pr
    for env_key in ("CMUX_BUILD_PR", "PR_NUMBER", "GITHUB_PR_NUMBER"):
        raw = os.environ.get(env_key, "").strip().lstrip("#")
        if raw.isdigit() and int(raw) > 0:
            return int(raw)
    return _infer_branch_pr(branch)


def _infer_branch_pr(branch: str) -> Optional[int]:
    """Infer a PR from a recorded branch without consulting the caller's environment."""
    if branch and branch != "detached":
        m = PR_BRANCH_RE.search(branch)
        if m:
            return int(m.group(1))
        m2 = PR_LEADING_NUM_RE.match(branch.rsplit("/", 1)[-1])
        if m2:
            return int(m2.group(1))
    return None


def compute_dirty_fingerprint(repo: Path) -> Tuple[bool, str]:
    """Return (is_dirty, 16-hex fingerprint) purely locally.

    Fingerprints staged + unstaged tracked diffs plus untracked non-ignored files
    (path + content hash for small/regular files, else size + mtime_ns) so two
    builds with identical working-tree edits yield the exact same dedup_key.
    """
    status = _git(repo, "status", "--porcelain=v1", "-uall")
    if status is None:
        return False, ""
    lines = [ln for ln in status.splitlines() if ln.strip()]
    if not lines:
        return False, ""

    h = hashlib.sha256()
    diff_head = _git_bytes(repo, "diff", "--no-ext-diff", "HEAD")
    if diff_head is not None:
        h.update(b"DIFF_HEAD\0")
        h.update(diff_head)
    else:
        diff_wt = _git_bytes(repo, "diff", "--no-ext-diff") or b""
        diff_idx = _git_bytes(repo, "diff", "--cached", "--no-ext-diff") or b""
        h.update(b"DIFF_WT\0" + diff_wt + b"\0DIFF_IDX\0" + diff_idx)

    untracked: List[str] = []
    for ln in lines:
        if ln.startswith("?? "):
            untracked.append(ln[3:])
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

    return True, h.hexdigest()[:16]


def _extract_commits(repo: Path, rev_range: str, max_count: int) -> List[Tuple[str, str]]:
    out = _git(repo, "log", f"-n{max_count}", "--format=%H%x1f%s", rev_range)
    if not out:
        return []
    rows: List[Tuple[str, str]] = []
    for line in out.splitlines():
        if "\x1f" not in line:
            continue
        sha, subj = line.split("\x1f", 1)
        rows.append((sha.strip(), subj.strip()))
    return rows


def build_manifest(
    repo: Path,
    *,
    tag: str = "",
    configuration: str = "Debug",
    base_ref: Optional[str] = None,
    branch: Optional[str] = None,
    active_pr: Optional[int] = None,
    built_at: Optional[str] = None,
    built_on: Optional[str] = None,
    reused_from: Optional[str] = None,
) -> Dict[str, Any]:
    """Compute a self-describing dev-build manifest from local git state (zero network)."""
    repo = repo.resolve()
    head_sha = (_git(repo, "rev-parse", "--verify", "-q", "HEAD") or "").strip()
    short_sha = head_sha[:7] if head_sha else ""
    tree_sha = (_git(repo, "rev-parse", "--verify", "-q", "HEAD^{tree}") or "").strip()

    resolved_branch = (
        (branch or "").strip()
        or os.environ.get("CMUX_BUILD_BRANCH", "").strip()
        or (_git(repo, "symbolic-ref", "--short", "-q", "HEAD") or "").strip()
        or "detached"
    )

    base_name, base_git_ref = _resolve_base_ref(repo, base_ref)
    base_sha = ""
    ahead_count = 0
    if head_sha and base_git_ref:
        base_sha = (_git(repo, "merge-base", head_sha, base_git_ref) or "").strip()
        if base_sha:
            cnt = (_git(repo, "rev-list", "--count", f"{base_sha}..{head_sha}") or "").strip()
            if cnt.isdigit():
                ahead_count = int(cnt)

    inferred_pr = _infer_active_pr(resolved_branch, active_pr)

    included_prs: List[Dict[str, Any]] = []
    seen_prs: Set[int] = set()
    branch_commits: List[Dict[str, str]] = []

    if inferred_pr is not None:
        head_subj = (_git(repo, "log", "-1", "--format=%s", "HEAD") or "").strip()
        included_prs.append({
            "number": inferred_pr,
            "title": head_subj,
            "sha": head_sha[:12],
            "source": "active",
        })
        seen_prs.add(inferred_pr)

    if head_sha and base_sha and ahead_count > 0:
        for sha, subj in _extract_commits(repo, f"{base_sha}..{head_sha}", max_count=40):
            if len(branch_commits) < 10:
                branch_commits.append({"sha": sha[:12], "subject": subj})
            parsed = _parse_pr_from_subject(subj)
            if parsed and parsed[0] not in seen_prs:
                included_prs.append({
                    "number": parsed[0],
                    "title": parsed[1],
                    "sha": sha[:12],
                    "source": "branch",
                })
                seen_prs.add(parsed[0])

    if head_sha:
        for sha, subj in _extract_commits(repo, head_sha, max_count=15):
            parsed = _parse_pr_from_subject(subj)
            if parsed and parsed[0] not in seen_prs:
                included_prs.append({
                    "number": parsed[0],
                    "title": parsed[1],
                    "sha": sha[:12],
                    "source": "recent",
                })
                seen_prs.add(parsed[0])

    dirty, dirty_fp = compute_dirty_fingerprint(repo)
    ts = built_at or time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    host = built_on or socket.gethostname().split(".")[0]
    cfg = (configuration or "Debug").strip()

    dedup_key = f"{tree_sha[:16] if tree_sha else 'unknown'}:{dirty_fp or 'clean'}:{cfg.lower()}"
    if inferred_pr is not None:
        supersede_key = f"pr:{inferred_pr}"
    elif resolved_branch not in ("", "detached", base_name):
        supersede_key = f"branch:{resolved_branch}"
    else:
        supersede_key = f"base:{base_name}"

    pr_tags = [f"#{p['number']}" for p in included_prs[:5]]
    if len(included_prs) > 5:
        pr_tags.append(f"+{len(included_prs) - 5} more")

    summary_parts = [f"{resolved_branch} @ {short_sha or '?'}{'*' if dirty else ''}"]
    if ahead_count > 0:
        summary_parts.append(f"+{ahead_count} ahead of {base_name}")
    elif base_sha and base_sha == head_sha:
        summary_parts.append(f"at {base_name}")
    if pr_tags:
        summary_parts.append("PRs " + ", ".join(pr_tags))
    summary_parts.append("dirty" if dirty else "clean")
    summary = f"{summary_parts[0]} ({', '.join(summary_parts[1:])}) — built {ts}"

    manifest: Dict[str, Any] = {
        "schema": SCHEMA_VERSION,
        "branch": resolved_branch,
        "head_sha": head_sha,
        "short_sha": short_sha,
        "tree_sha": tree_sha,
        "base_ref": base_name,
        "base_sha": base_sha,
        "ahead_count": ahead_count,
        "active_pr": inferred_pr,
        "included_prs": included_prs,
        "branch_commits": branch_commits,
        "dirty": dirty,
        "dirty_fingerprint": dirty_fp,
        "built_at": ts,
        "built_on": host,
        "tag": tag,
        "configuration": cfg,
        "dedup_key": dedup_key,
        "supersede_key": supersede_key,
        "summary": summary,
    }
    if reused_from:
        manifest["reused_from"] = reused_from
    return manifest


def write_manifest(manifest: Dict[str, Any], output_path: Path) -> Path:
    output_path.parent.mkdir(parents=True, exist_ok=True)
    tmp = output_path.parent / f".{output_path.name}.{os.getpid()}.tmp"
    payload = json.dumps(manifest, indent=2, sort_keys=False) + "\n"
    tmp.write_text(payload, encoding="utf-8")
    os.replace(tmp, output_path)
    return output_path


def read_bundle_manifest(app_path: Path) -> Optional[Dict[str, Any]]:
    """Read `Contents/Resources/cmux-build-manifest.json`, with Info.plist fallback for legacy builds."""
    app_path = app_path.expanduser()
    manifest_file = app_path / MANIFEST_REL_PATH
    if manifest_file.is_file():
        try:
            data = json.loads(manifest_file.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                data.setdefault("manifest_source", "manifest")
                data.setdefault("app_path", str(app_path))
                return data
        except (OSError, ValueError):
            pass

    plist_file = app_path / INFO_PLIST_REL_PATH
    if not plist_file.is_file():
        return None
    try:
        with open(plist_file, "rb") as fh:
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
    included_prs: List[Dict[str, Any]] = []
    for m in re.finditer(r"#?(\d+)", prs_raw):
        included_prs.append({"number": int(m.group(1)), "title": "", "sha": "", "source": "plist"})

    # Inspection describes the saved bundle, not the current build invocation.
    inferred_pr = _infer_branch_pr(branch)
    if inferred_pr is not None:
        supersede_key = f"pr:{inferred_pr}"
    elif branch and branch not in ("detached", "feat-cmux-next", "main"):
        supersede_key = f"branch:{branch}"
    elif tag:
        supersede_key = f"tag:{tag}"
    else:
        supersede_key = f"app:{app_path.name}"

    short = commit[:7] if commit else "?"
    summary = f"{branch or '(unknown branch)'} @ {short}{'*' if dirty else ''} — built {built_at or 'unknown'} (Info.plist fallback)"
    return {
        "schema": 0,
        "manifest_source": "info_plist_fallback",
        "app_path": str(app_path),
        "branch": branch or "(unknown)",
        "head_sha": commit,
        "short_sha": short,
        "tree_sha": "",
        "base_ref": "",
        "base_sha": "",
        "ahead_count": 0,
        "active_pr": inferred_pr,
        "included_prs": included_prs,
        "branch_commits": [],
        "dirty": dirty,
        "dirty_fingerprint": "",
        "built_at": built_at,
        "built_on": "",
        "tag": tag,
        "configuration": "Debug",
        "dedup_key": "",
        "supersede_key": supersede_key,
        "summary": summary,
    }


def _running_ps_text() -> Optional[str]:
    try:
        return subprocess.run(
            ["/bin/ps", "-axww", "-o", "command="],
            capture_output=True, text=True, check=True, timeout=5,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None


def discover_dev_apps(home: Path, include_derived: bool = True, include_system_dev: bool = True) -> List[Path]:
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
            if DEV_APP_RE.match(entry.name):
                add(entry)

    if include_system_dev:
        sys_dev = Path("/Applications/cmux NEXT DEV.app")
        if sys_dev.is_dir():
            add(sys_dev)

    if include_derived:
        derived = home / "Library/Developer/Xcode/DerivedData"
        if derived.is_dir():
            for d in sorted(derived.glob("cmux-*")):
                if d.is_symlink() or not d.is_dir():
                    continue
                for cfg in ("Debug", "Release"):
                    cfg_dir = d / "Build/Products" / cfg
                    if not cfg_dir.is_dir():
                        continue
                    for app in sorted(cfg_dir.glob("*.app")):
                        if not app.name.startswith("."):
                            add(app)
    return found


def _sort_timestamp(manifest: Dict[str, Any], app_path: Path) -> str:
    ts = str(manifest.get("built_at") or "")
    if ts:
        return ts
    try:
        return time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(app_path.stat().st_mtime))
    except OSError:
        return ""


def list_dev_builds(
    home: Path,
    *,
    include_derived: bool = True,
    include_system_dev: bool = True,
    ps_text: Optional[str] = None,
) -> List[Dict[str, Any]]:
    """Inventory dev bundles; running is None when process observation failed."""
    apps = discover_dev_apps(home, include_derived=include_derived, include_system_dev=include_system_dev)
    if not apps:
        return []
    running_str = _running_ps_text() if ps_text is None else ps_text

    records: List[Dict[str, Any]] = []
    for app in apps:
        m = read_bundle_manifest(app)
        if m is None:
            continue
        raw_prefix = str(app).rstrip("/") + "/"
        try:
            res_prefix = str(app.resolve()).rstrip("/") + "/"
        except OSError:
            res_prefix = raw_prefix
        is_running = (None if running_str is None else
                      raw_prefix in running_str or res_prefix in running_str)
        records.append({
            "app_path": str(app),
            "app_name": app.name,
            "running": is_running,
            "sort_ts": _sort_timestamp(m, app),
            "manifest": m,
            "duplicate_of": None,
            "superseded_by": None,
        })

    # Newest first
    records.sort(key=lambda r: r["sort_ts"], reverse=True)

    # Annotate exact tree duplicates (matching non-empty dedup_key) and same-stream superseded builds.
    newest_by_dedup: Dict[str, str] = {}
    newest_by_supersede: Dict[str, str] = {}
    for rec in records:
        m = rec["manifest"]
        dk = str(m.get("dedup_key") or "")
        sk = str(m.get("supersede_key") or "")
        if dk:
            if dk in newest_by_dedup:
                rec["duplicate_of"] = newest_by_dedup[dk]
            else:
                newest_by_dedup[dk] = rec["app_path"]
        if sk and not sk.startswith("app:"):
            if sk in newest_by_supersede:
                rec["superseded_by"] = newest_by_supersede[sk]
            else:
                newest_by_supersede[sk] = rec["app_path"]
    return records


def format_inspect(app_path: Path, m: Dict[str, Any]) -> str:
    lines: List[str] = [
        f"Bundle:        {app_path}",
        f"Summary:       {m.get('summary', '')}",
        f"Source:        {m.get('manifest_source', 'manifest')}",
        f"Branch:        {m.get('branch', '?')}",
        f"Commit:        {m.get('head_sha', '?') or '?'} ({'dirty ' + str(m.get('dirty_fingerprint', '')) if m.get('dirty') else 'clean'})",
    ]
    if m.get("tree_sha"):
        lines.append(f"Tree OID:      {m['tree_sha']}")
    if m.get("base_sha"):
        lines.append(f"Base:          {m.get('base_ref', '')} @ {m['base_sha'][:12]} (+{m.get('ahead_count', 0)} ahead)")
    lines.append(f"Built:         {m.get('built_at', '?') or '?'} on {m.get('built_on', '?') or '?'} ({m.get('configuration', 'Debug')})")
    if m.get("tag"):
        lines.append(f"Tag:           {m['tag']}")
    if m.get("dedup_key"):
        lines.append(f"Dedup key:     {m['dedup_key']}")
    if m.get("supersede_key"):
        lines.append(f"Supersede key: {m['supersede_key']}")
    if m.get("reused_from"):
        lines.append(f"Reused from:   {m['reused_from']}")

    prs = m.get("included_prs") or []
    if prs:
        lines.append(f"Included PRs ({len(prs)}):")
        for pr in prs:
            num = pr.get("number")
            title = pr.get("title") or ""
            src = pr.get("source") or ""
            sha = pr.get("sha") or ""
            suffix = f" [{src}{(' ' + sha) if sha else ''}]" if (src or sha) else ""
            lines.append(f"  #{num}  {title}{suffix}".rstrip())
    else:
        lines.append("Included PRs:  (none recorded)")

    commits = m.get("branch_commits") or []
    if commits:
        lines.append(f"Branch commits ({len(commits)}):")
        for c in commits[:10]:
            lines.append(f"  {c.get('sha', '')}  {c.get('subject', '')}")
    return "\n".join(lines)


def format_list(records: Sequence[Dict[str, Any]]) -> str:
    if not records:
        return "No cmux dev builds found."
    header = f"{'APP':<38} {'STATE':<11} {'BRANCH':<26} {'COMMIT':<9} {'BUILT':<17} {'PRS / NOTES'}"
    lines = [header, "-" * len(header)]
    for rec in records:
        m = rec["manifest"]
        name = rec["app_name"][:38]
        if rec["running"] is None:
            state = "UNKNOWN"
        elif rec["running"]:
            state = "RUNNING"
        elif rec["duplicate_of"]:
            state = "DUP-TREE"
        elif rec["superseded_by"]:
            state = "SUPERSEDED"
        else:
            state = "idle"
        branch = str(m.get("branch") or "?")[:26]
        commit = f"{m.get('short_sha') or '?'}{'*' if m.get('dirty') else ''}"[:9]
        built = str(rec["sort_ts"] or "?")[:16].replace("T", " ")
        prs = m.get("included_prs") or []
        pr_str = ", ".join(f"#{p['number']}" for p in prs[:4])
        if len(prs) > 4:
            pr_str += f" (+{len(prs) - 4})"
        notes: List[str] = []
        if pr_str:
            notes.append(pr_str)
        if m.get("ahead_count"):
            notes.append(f"+{m['ahead_count']} ahead")
        if rec["superseded_by"]:
            notes.append(f"superseded by {Path(rec['superseded_by']).name}")
        elif rec["duplicate_of"]:
            notes.append(f"same tree as {Path(rec['duplicate_of']).name}")
        lines.append(f"{name:<38} {state:<11} {branch:<26} {commit:<9} {built:<17} {' | '.join(notes)}")
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    # Convenience: `cmux-dev-info` -> `list`, `cmux-dev-info /path/to/App.app` -> `inspect /path/to/App.app`
    if not raw:
        raw = ["list"]
    elif raw[0] not in ("generate", "inspect", "list", "-h", "--help"):
        if raw[0].startswith("-"):
            raw = ["list", *raw]
        else:
            raw = ["inspect", *raw]

    parser = argparse.ArgumentParser(description="Self-describing dev-build manifest generator & inspector.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_gen = sub.add_parser("generate", help="Generate cmux-build-manifest.json from a local git checkout.")
    p_gen.add_argument("--repo", type=Path, default=Path.cwd(), help="Git repository root.")
    p_gen.add_argument("--output", type=Path, help="Output JSON path (prints to stdout if omitted).")
    p_gen.add_argument("--tag", default="", help="Dev build tag slug.")
    p_gen.add_argument("--configuration", default="Debug", help="Build configuration (Debug/Release/Bench).")
    p_gen.add_argument("--base-ref", default=None, help="Base branch name (default: feat-cmux-next).")
    p_gen.add_argument("--branch", default=None, help="Override branch name (useful for detached checkouts).")
    p_gen.add_argument("--pr", type=int, default=None, help="Active PR number for this build.")
    p_gen.add_argument("--reused-from", default=None, help="Source app path if cloned via exact-tree reuse.")
    p_gen.add_argument("--print-prs", action="store_true", help="Print compact PR list (e.g. '#123, #124') to stdout.")

    p_ins = sub.add_parser("inspect", help="Inspect one dev `.app` bundle.")
    p_ins.add_argument("app", type=Path, help="Path to `.app` bundle.")
    p_ins.add_argument("--json", action="store_true", help="Emit JSON.")

    p_ls = sub.add_parser("list", help="List all local dev `.app` bundles.")
    p_ls.add_argument("--home", type=Path, default=Path.home(), help="Home directory.")
    p_ls.add_argument("--no-derived", action="store_true", help="Skip DerivedData/cmux-* bundles.")
    p_ls.add_argument("--no-system", action="store_true", help="Skip /Applications/cmux NEXT DEV.app.")
    p_ls.add_argument("--json", action="store_true", help="Emit JSON.")

    args = parser.parse_args(raw)

    if args.command == "generate":
        manifest = build_manifest(
            args.repo,
            tag=args.tag,
            configuration=args.configuration,
            base_ref=args.base_ref,
            branch=args.branch,
            active_pr=args.pr,
            reused_from=args.reused_from,
        )
        if args.output:
            write_manifest(manifest, args.output)
            if args.print_prs:
                prs = manifest.get("included_prs") or []
                print(", ".join(f"#{p['number']}" for p in prs[:8]))
        else:
            print(json.dumps(manifest, indent=2))
        return 0

    if args.command == "inspect":
        m = read_bundle_manifest(args.app)
        if m is None:
            print(f"error: no manifest or Info.plist found in {args.app}", file=sys.stderr)
            return 1
        if args.json:
            print(json.dumps(m, indent=2))
        else:
            print(format_inspect(args.app, m))
        return 0

    if args.command == "list":
        records = list_dev_builds(
            args.home.expanduser(),
            include_derived=not args.no_derived,
            include_system_dev=not args.no_system,
        )
        if args.json:
            print(json.dumps(records, indent=2))
        else:
            print(format_list(records))
        return 0

    return 2


if __name__ == "__main__":
    sys.exit(main())
