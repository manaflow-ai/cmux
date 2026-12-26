#!/usr/bin/env python3
"""Machine-readable preflight & merge-readiness Check Run for hookless/MCP-only agents.

Runs fast (<15 s) server-side pre-commit & pre-push parity checks strictly on the files
a pull request changes, evaluates live GitHub merge readiness (conflicts, holds, approvals,
required/failing/pending checks, merge SHA), and publishes one structured GitHub Check Run
(`agent-preflight`) with:
  - One-line verdict in `output.title`: PASS | NEEDS_FIX | BLOCKED | MERGED
  - Compact Markdown summary + fenced JSON block (`schema_version: "agent-preflight/v1"`)
  - Native inline file/line annotations (`output.annotations`)
  - Zero PR comment spam

Usage:
  agent_preflight.py check --repo DIR --base SHA --head SHA [options]
  agent_preflight.py publish --repo-slug OWNER/REPO --head-sha SHA --result-json FILE
"""
from __future__ import annotations

import argparse
import atexit
from concurrent.futures import ThreadPoolExecutor, as_completed
import difflib
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "ci"))
import job_deadline  # noqa: E402  # JOB_END_EPOCH: rate-limit waits stop before the runner deadline

SCHEMA_VERSION = "agent-preflight/v1"
CHECK_RUN_NAME = "agent-preflight"
AUTOFIX_WORKFLOW = "pr-format-autofix.yml"
AUTOFIX_LABEL = "autofix"

CONFLICT_MARKER_RE = re.compile(r"^(<{7}\s|={7}$|>{7}\s)")
PRIVATE_KEY_RE = re.compile(r"-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----")
LOCAL_HOME_PATH_RE = re.compile(r"""(?<![A-Za-z0-9_])/(?:Users|home)/([A-Za-z0-9._-]+)/""")
LOCAL_HOME_SKIP_SEGMENTS = ("tests/", "test/", "fixtures/", "testdata/", "docs/", ".md")
LOCAL_HOME_PLACEHOLDERS = frozenset({
    "alice", "bob", "ci", "cmux", "dev", "example", "name", "runner", "user", "username", "you",
})
SHIP_RECEIPT_RE = re.compile(r"Review\s*\([^)\n]+\)\s*:\s*SHIP\s+at\s+([0-9a-f]{40})\b", re.IGNORECASE)
HOLD_LINE_RE = re.compile(r"(?m)^\s*HOLD\s*:\s*(.+)$")
HOLD_LABEL_RE = re.compile(r"(?:^|[:-])(hold|do-not-merge|wip)(?:$|[:-])", re.IGNORECASE)
WIP_TITLE_RE = re.compile(r"^\s*(?:\[?\s*wip\s*\]?|do not merge)\b", re.IGNORECASE)
SHA_RE = re.compile(r"^[0-9a-f]{40}$")
WEBVIEWS_FMT_EXTS = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".css", ".json")
WEBVIEWS_FMT_SKIP_NAMES = frozenset({"package.json", "bun.lock", "package-lock.json"})
RUSTFMT_ROOTS = ("cmux-tui/", "Native/OptChat/")
MAX_ANNOTATIONS = 50
MAX_DIAGNOSTICS = 60
MAX_PATCH_CHARS = 12000


def _now_ms() -> int:
    return int(time.monotonic() * 1000)


class ToolInfraError(Exception):
    """A check's tool could not run to an answer (timed out, could not start).

    That says nothing about the PR, so it must end as an INFRA verdict, never as a parity finding.
    """


def _run(
    argv: list[str],
    cwd: Path,
    timeout: float = 12.0,
    stdin_text: str | None = None,
    env: dict[str, str] | None = None,
) -> tuple[int, str, str]:
    merged_env = os.environ.copy()
    if env:
        merged_env.update(env)
    try:
        proc = subprocess.run(
            argv,
            cwd=str(cwd),
            input=stdin_text,
            capture_output=True,
            text=True,
            # A test fixture in another encoding (a Latin-1 page) is not a crash.
            errors="replace",
            timeout=timeout,
            env=merged_env,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired as exc:
        raise ToolInfraError(f"{_tool_name(argv)} timed out after {timeout:.0f}s") from exc
    except OSError as exc:
        raise ToolInfraError(f"{_tool_name(argv)} could not start: {exc}") from exc


def _tool_name(argv: list[str]) -> str:
    for a in argv[1:]:
        if a.endswith((".py", ".sh")):
            return Path(a).name
    if argv and Path(argv[0]).name == "git":
        verb = next((a for a in argv[1:] if not a.startswith("-") and "=" not in a), "")
        return f"git {verb}".strip()
    return Path(argv[0]).name if argv else "tool"


def git_changed_files(repo: Path, base: str, head: str) -> list[str]:
    """The files this change touches: BASE...HEAD, from the merge base, as a pull request's diff.

    BASE..HEAD would also count every file the base changed since the head forked. A repository
    without the merge base (a shallow fetch) falls back to comparing the two trees.
    """
    for spec in (f"{base}...{head}", f"{base}..{head}"):
        code, out, _ = _run(
            ["git", "-c", "core.hooksPath=/dev/null", "diff", "--name-only", "--diff-filter=ACMRT", spec],
            cwd=repo,
            timeout=15.0,
        )
        if code == 0:
            return [line.strip() for line in out.splitlines() if line.strip()]
    return []


def git_blob_text(repo: Path, rev: str, path: str) -> str | None:
    code, out, _ = _run(
        ["git", "-c", "core.hooksPath=/dev/null", "show", f"{rev}:{path}"],
        cwd=repo,
        timeout=10.0,
    )
    return out if code == 0 else None


def git_added_lines(repo: Path, base: str, head: str, paths: list[str]) -> list[tuple[str, int, str]]:
    """Return (file, head_line_no, line_text) for every added line in BASE..HEAD."""
    if not paths:
        return []
    code, out, _ = _run(
        ["git", "-c", "core.hooksPath=/dev/null", "diff", "-U0", "--no-color", f"{base}..{head}", "--", *paths],
        cwd=repo,
        timeout=15.0,
    )
    if code != 0:
        return []
    results: list[tuple[str, int, str]] = []
    cur_file = ""
    cur_line = 0
    hunk_re = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")
    for raw in out.splitlines():
        if raw.startswith("+++ b/"):
            cur_file = raw[6:]
            cur_line = 0
        elif raw.startswith("@@ "):
            m = hunk_re.match(raw)
            if m:
                cur_line = int(m.group(1))
        elif raw.startswith("+") and not raw.startswith("+++"):
            results.append((cur_file, cur_line or 1, raw[1:]))
            cur_line += 1
    return results


def _find_rust_edition(repo: Path, rel_path: str) -> str:
    cur = (repo / rel_path).resolve().parent
    root = repo.resolve()
    edition_re = re.compile(r'^\s*edition\s*=\s*"(\d{4})"')
    while True:
        manifest = cur / "Cargo.toml"
        if manifest.is_file():
            try:
                for line in manifest.read_text(encoding="utf-8", errors="replace").splitlines():
                    m = edition_re.match(line)
                    if m:
                        return m.group(1)
            except OSError:
                pass
        if cur == root or cur.parent == cur:
            break
        cur = cur.parent
    return "2021"


def _find_rustfmt_config(repo: Path, rel_path: str) -> Path | None:
    cur = (repo / rel_path).resolve().parent
    root = repo.resolve()
    while True:
        for name in ("rustfmt.toml", ".rustfmt.toml"):
            candidate = cur / name
            if candidate.is_file():
                return candidate
        if cur == root or cur.parent == cur:
            break
        cur = cur.parent
    return None


def _rustfmt_format(rustfmt_bin: str, text: str, edition: str, config: Path | None, defaults_file: Path) -> str | None:
    cfg = config if config is not None else defaults_file
    code, out, _ = _run(
        [rustfmt_bin, "--edition", edition, "--config-path", str(cfg)],
        cwd=Path("/"),
        timeout=10.0,
        stdin_text=text,
    )
    return out if code == 0 else None


def _first_diff_line(original: str, formatted: str) -> tuple[int, str]:
    orig_lines = original.splitlines(keepends=True)
    fmt_lines = formatted.splitlines(keepends=True)
    diff = list(difflib.unified_diff(orig_lines, fmt_lines, fromfile="before", tofile="after", n=2))
    first_line = 1
    hunk_re = re.compile(r"^@@ -(\d+)")
    for row in diff:
        m = hunk_re.match(row)
        if m:
            first_line = max(1, int(m.group(1)))
            break
    snippet = "".join(diff[:20]).strip()
    return first_line, snippet


def check_rustfmt(repo: Path, base: str, head: str, changed: list[str], pr_number: int | None) -> dict[str, Any]:
    start = _now_ms()
    rs_files = [
        p for p in changed
        if p.endswith(".rs")
        and p.startswith(RUSTFMT_ROOTS)
        and "/vendor/" not in f"/{p}"
        and (repo / p).is_file()
        and not (repo / p).is_symlink()
    ]
    if not rs_files:
        return {"name": "rustfmt", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": [], "autofixable_files": []}

    rustfmt_bin = shutil.which("rustfmt")
    if not rustfmt_bin:
        return {
            "name": "rustfmt",
            "status": "skip",
            "reason": "rustfmt binary not available on runner",
            "duration_ms": _now_ms() - start,
            "diagnostics": [],
            "autofixable_files": [],
        }

    diagnostics: list[dict[str, Any]] = []
    autofix_files: list[str] = []
    hint = (
        f"Add label '{AUTOFIX_LABEL}' or trigger workflow '{AUTOFIX_WORKFLOW}' with pr={pr_number}"
        if pr_number
        else f"Run rustfmt or trigger '{AUTOFIX_WORKFLOW}'"
    )
    with tempfile.NamedTemporaryFile("w", suffix=".toml", delete=False) as tmp:
        defaults_path = Path(tmp.name)
    try:
        for rel in rs_files:
            head_text = (repo / rel).read_text(encoding="utf-8", errors="replace")
            edition = _find_rust_edition(repo, rel)
            cfg = _find_rustfmt_config(repo, rel)
            formatted = _rustfmt_format(rustfmt_bin, head_text, edition, cfg, defaults_path)
            if formatted is None or formatted == head_text:
                continue
            # Match prepush-gate parity: a file BASE already left unformatted does not block.
            base_text = git_blob_text(repo, base, rel)
            if base_text is not None:
                base_fmt = _rustfmt_format(rustfmt_bin, base_text, edition, cfg, defaults_path)
                if base_fmt is not None and base_fmt != base_text:
                    continue
            line_no, snippet = _first_diff_line(head_text, formatted)
            autofix_files.append(rel)
            diagnostics.append({
                "check": "rustfmt",
                "severity": "error",
                "file": rel,
                "line": line_no,
                "message": f"File is not formatted according to rustfmt (edition {edition}).",
                "fix_hint": hint,
                "patch_preview": snippet[:1000],
                "autofixable": True,
            })
    finally:
        defaults_path.unlink(missing_ok=True)

    return {
        "name": "rustfmt",
        "status": "fail" if diagnostics else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
        "autofixable_files": autofix_files,
    }


def check_webviews_format(repo: Path, base: str, head: str, changed: list[str], pr_number: int | None) -> dict[str, Any]:
    start = _now_ms()
    web_files = [
        p for p in changed
        if p.startswith("webviews/")
        and p.endswith(WEBVIEWS_FMT_EXTS)
        and Path(p).name not in WEBVIEWS_FMT_SKIP_NAMES
        and not p.endswith(".generated.ts")
        and (repo / p).is_file()
        and not (repo / p).is_symlink()
    ]
    if not web_files:
        return {"name": "webviews-format", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": [], "autofixable_files": []}

    vp_bin = repo / "webviews" / "node_modules" / ".bin" / "vp"
    oxfmt_bin = repo / "webviews" / "node_modules" / ".bin" / "oxfmt"
    biome_bin = shutil.which("biome")
    if vp_bin.is_file():
        cmd_prefix = [str(vp_bin), "fmt", "--check"]
        cwd = repo / "webviews"
        rel_args = [p[len("webviews/"):] for p in web_files]
    elif oxfmt_bin.is_file():
        cmd_prefix = [str(oxfmt_bin), "--check"]
        cwd = repo / "webviews"
        rel_args = [p[len("webviews/"):] for p in web_files]
    elif biome_bin and (repo / "biome.json").is_file():
        cmd_prefix = [biome_bin, "format"]
        cwd = repo
        rel_args = web_files
    else:
        return {
            "name": "webviews-format",
            "status": "skip",
            "reason": "webviews formatter not preinstalled in fast preflight checkout",
            "duration_ms": _now_ms() - start,
            "diagnostics": [],
            "autofixable_files": [],
        }

    code, out, err = _run(cmd_prefix + rel_args, cwd=cwd, timeout=12.0)
    if code == 0:
        return {"name": "webviews-format", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": [], "autofixable_files": []}

    combined = (out + "\n" + err).strip()
    hint = (
        f"Add label '{AUTOFIX_LABEL}' or trigger workflow '{AUTOFIX_WORKFLOW}' with pr={pr_number}"
        if pr_number
        else f"Run `cd webviews && npx vp fmt` or trigger '{AUTOFIX_WORKFLOW}'"
    )
    diagnostics: list[dict[str, Any]] = []
    autofix_files: list[str] = []
    for p in web_files:
        short = p[len("webviews/"):]
        if short in combined or p in combined:
            autofix_files.append(p)
            diagnostics.append({
                "check": "webviews-format",
                "severity": "error",
                "file": p,
                "line": 1,
                "message": "Webviews file does not match formatter output.",
                "fix_hint": hint,
                "autofixable": True,
            })
    if not diagnostics:
        autofix_files = list(web_files)
        diagnostics.append({
            "check": "webviews-format",
            "severity": "error",
            "file": web_files[0],
            "line": 1,
            "message": f"Webviews formatting check failed: {combined[:300]}",
            "fix_hint": hint,
            "autofixable": True,
        })
    return {
        "name": "webviews-format",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
        "autofixable_files": autofix_files,
    }


def _check_yaml_duplicate_keys(text: str) -> list[tuple[int, str]]:
    try:
        import yaml
    except ImportError:
        return []

    duplicates: list[tuple[int, str]] = []

    class UniqueKeyLoader(getattr(yaml, "CSafeLoader", yaml.SafeLoader)):
        pass

    def construct_mapping(loader: yaml.SafeLoader, node: Any, deep: bool = False) -> dict[Any, Any]:
        seen: dict[Any, int] = {}
        mapping: dict[Any, Any] = {}
        for key_node, value_node in node.value:
            key = loader.construct_object(key_node, deep=deep)
            line = getattr(key_node.start_mark, "line", 0) + 1
            if key in seen:
                duplicates.append((line, f"duplicate YAML key {key!r} (first seen on line {seen[key]})"))
            else:
                seen[key] = line
            mapping[key] = loader.construct_object(value_node, deep=deep)
        return mapping

    UniqueKeyLoader.add_constructor(yaml.resolver.BaseResolver.DEFAULT_MAPPING_TAG, construct_mapping)
    yaml.load(text, Loader=UniqueKeyLoader)
    return duplicates


def check_workflow_yaml(repo: Path, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    wf_files = [
        p for p in changed
        if (
            (p.startswith(".github/workflows/") and (p.endswith(".yml") or p.endswith(".yaml")))
            or (p.startswith(".github/actions/") and p.endswith("/action.yml"))
        )
        and (repo / p).is_file()
    ]
    if not wf_files:
        return {"name": "workflow-yaml", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    try:
        import yaml
    except ImportError:
        return {"name": "workflow-yaml", "status": "skip", "reason": "PyYAML unavailable", "duration_ms": _now_ms() - start, "diagnostics": []}

    diagnostics: list[dict[str, Any]] = []
    for rel in wf_files:
        text = (repo / rel).read_text(encoding="utf-8", errors="replace")
        try:
            dups = _check_yaml_duplicate_keys(text)
            for line, msg in dups:
                diagnostics.append({
                    "check": "workflow-yaml",
                    "severity": "error",
                    "file": rel,
                    "line": line,
                    "message": msg,
                    "fix_hint": "Remove or merge the duplicate YAML mapping key.",
                    "autofixable": False,
                })
        except yaml.YAMLError as exc:
            mark = getattr(exc, "problem_mark", None)
            line = (mark.line + 1) if mark is not None else 1
            diagnostics.append({
                "check": "workflow-yaml",
                "severity": "error",
                "file": rel,
                "line": line,
                "message": f"Invalid YAML syntax: {exc}",
                "fix_hint": "Fix the YAML syntax error so GitHub Actions can load this workflow.",
                "autofixable": False,
            })
    return {
        "name": "workflow-yaml",
        "status": "fail" if diagnostics else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
    }


# The rule of tests/test_ci_workflow_file_size.py, which only a landing head runs: a workflow file stays under the budget,
# and one past nine tenths of it may only shrink.
WORKFLOW_SIZE_BUDGET = 480_000


def check_workflow_size(repo: Path, base: str, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    files = [p for p in changed if re.fullmatch(r"\.github/workflows/[^/]+\.ya?ml", p) and (repo / p).is_file()]
    diagnostics: list[dict[str, Any]] = []
    for rel in files:
        size = (repo / rel).stat().st_size
        if size <= WORKFLOW_SIZE_BUDGET * 9 // 10:
            continue
        before = git_blob_text(repo, base, rel)
        was = len(before.encode("utf-8")) if before is not None else 0
        if size <= was:
            continue
        diagnostics.append({
            "check": "workflow-size",
            "severity": "error",
            "file": rel,
            "line": 1,
            "message": f"grew from {was:,} to {size:,} bytes, past nine tenths of its {WORKFLOW_SIZE_BUDGET:,} byte budget; "
                       f"such a file may only shrink, and the landing checks refuse it",
            "fix_hint": "Move a long run: block into a script or a job into its own workflow, or shorten the file elsewhere.",
            "autofixable": False,
        })
    return {
        "name": "workflow-size",
        "status": "fail" if diagnostics else "pass" if files else "skip",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
    }


def _parse_toml_text(text: str) -> tuple[bool, int, str]:
    try:
        import tomllib  # type: ignore[import-not-found]
    except ImportError:
        try:
            import tomli as tomllib  # type: ignore[import-not-found]
        except ImportError:
            # Minimal Python 3.9 fallback: check for duplicate keys within a section and unclosed quotes.
            section = ""
            seen: dict[tuple[str, str], int] = {}
            for idx, raw in enumerate(text.splitlines(), 1):
                stripped = raw.split("#", 1)[0].strip()
                if not stripped:
                    continue
                if stripped.startswith("[") and stripped.endswith("]"):
                    section = stripped
                    continue
                if "=" in stripped:
                    key = stripped.split("=", 1)[0].strip()
                    if (section, key) in seen and not section.startswith("[["):
                        return False, idx, f"duplicate TOML key {key!r} in {section or 'root'} (first on line {seen[(section, key)]})"
                    seen[(section, key)] = idx
            return True, 0, ""
    try:
        tomllib.loads(text)
        return True, 0, ""
    except Exception as exc:  # noqa: BLE001
        m = re.search(r"line\s+(\d+)", str(exc))
        line = int(m.group(1)) if m else 1
        return False, line, str(exc)


def check_cargo_toml(repo: Path, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    cargo_files = [p for p in changed if Path(p).name == "Cargo.toml" and (repo / p).is_file()]
    if not cargo_files:
        return {"name": "cargo-toml", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    diagnostics: list[dict[str, Any]] = []
    for rel in cargo_files:
        text = (repo / rel).read_text(encoding="utf-8", errors="replace")
        ok, line, err = _parse_toml_text(text)
        if not ok:
            diagnostics.append({
                "check": "cargo-toml",
                "severity": "error",
                "file": rel,
                "line": line,
                "message": f"Cargo.toml failed to parse: {err}",
                "fix_hint": "Fix the TOML syntax or duplicate key in Cargo.toml.",
                "autofixable": False,
            })
    return {
        "name": "cargo-toml",
        "status": "fail" if diagnostics else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
    }


def check_profanity(
    repo: Path,
    scripts_root: Path,
    base: str,
    head: str,
    changed: list[str],
    pr_title: str,
    pr_body: str,
) -> dict[str, Any]:
    start = _now_ms()
    script = scripts_root / "scripts" / "check-profanity.py"
    if not script.is_file():
        return {"name": "profanity", "status": "skip", "reason": "scripts/check-profanity.py not present", "duration_ms": _now_ms() - start, "diagnostics": []}

    diagnostics: list[dict[str, Any]] = []
    # Check PR diff, commits, and title in one call using scripts/check-profanity.py --json.
    argv = [
        sys.executable, "-I", str(script),
        "--repo", str(repo),
        "--diff", base,
        "--head", head,
        "--commits", f"{base}..{head}",
        "--first-parent",
        "--json",
    ]
    if pr_title:
        argv.extend(["--title", pr_title])
    code, out, err = _run(argv, cwd=repo, timeout=10.0)
    if code == 1:
        for raw in out.splitlines():
            raw = raw.strip()
            if not raw:
                continue
            try:
                hit = json.loads(raw)
                diagnostics.append({
                    "check": "profanity",
                    "severity": "error",
                    "file": "" if hit.get("path") in ("PR title", "commit") else str(hit.get("path") or ""),
                    "line": max(1, int(hit.get("line") or 1)),
                    "message": f"Flagged wording in {hit.get('path', 'diff')} (severity: {hit.get('severity', 'error')}).",
                    "fix_hint": "Reword the flagged phrase in neutral terms (scripts/check-profanity.py).",
                    "autofixable": False,
                })
            except json.JSONDecodeError:
                diagnostics.append({
                    "check": "profanity",
                    "severity": "error",
                    "file": changed[0] if changed else "",
                    "line": 1,
                    "message": raw[:300],
                    "fix_hint": "Reword the flagged phrase in neutral terms (scripts/check-profanity.py).",
                    "autofixable": False,
                })
    elif code not in (0,):
        msg = (err or out).strip().splitlines()[0] if (err or out).strip() else f"check-profanity.py exited {code}"
        diagnostics.append({
            "check": "profanity",
            "severity": "error",
            "file": "",
            "line": 1,
            "message": msg[:300],
            "fix_hint": "Inspect scripts/check-profanity.py output.",
            "autofixable": False,
        })

    # Check PR body separately via --text - --label "PR body".
    if pr_body:
        b_code, b_out, _ = _run(
            [sys.executable, "-I", str(script), "--repo", str(repo), "--text", "-", "--label", "PR body", "--json"],
            cwd=repo,
            timeout=6.0,
            stdin_text=pr_body,
        )
        if b_code == 1:
            for raw in b_out.splitlines():
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    hit = json.loads(raw)
                    diagnostics.append({
                        "check": "profanity",
                        "severity": "error",
                        "file": "",
                        "line": max(1, int(hit.get("line") or 1)),
                        "message": f"Flagged wording in PR body line {hit.get('line', 1)}.",
                        "fix_hint": "Reword the flagged phrase in the PR body using neutral terms.",
                        "autofixable": False,
                    })
                except json.JSONDecodeError:
                    pass

    return {
        "name": "profanity",
        "status": "fail" if diagnostics else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics[:20],
    }


def check_pr_metadata_and_hygiene(
    repo: Path,
    base: str,
    head: str,
    changed: list[str],
    pr_title: str,
    pr_body: str,
    is_draft: bool,
) -> dict[str, Any]:
    start = _now_ms()
    diagnostics: list[dict[str, Any]] = []

    if pr_title is not None and pr_title != "":
        if not is_draft and WIP_TITLE_RE.match(pr_title):
            diagnostics.append({
                "check": "pr-metadata",
                "severity": "error",
                "file": "",
                "line": 1,
                "message": f"Non-draft PR title starts with WIP/DO NOT MERGE marker: {pr_title!r}",
                "fix_hint": "Remove the WIP / DO NOT MERGE prefix or convert the PR to draft.",
                "autofixable": False,
            })

    added = git_added_lines(repo, base, head, changed)
    for rel, line_no, text in added:
        if CONFLICT_MARKER_RE.match(text):
            diagnostics.append({
                "check": "pr-metadata",
                "severity": "error",
                "file": rel,
                "line": line_no,
                "message": f"Unresolved git merge conflict marker found: {text[:40]!r}",
                "fix_hint": "Resolve the merge conflict marker and commit the clean result.",
                "autofixable": False,
            })
        if PRIVATE_KEY_RE.search(text) and not any(tok in rel.lower() for tok in ("test", "fixture", "mock", "spec", "doc")):
            diagnostics.append({
                "check": "hygiene",
                "severity": "error",
                "file": rel,
                "line": line_no,
                "message": "Private key block header detected in added source line.",
                "fix_hint": "Remove any secret or private key material before merging.",
                "autofixable": False,
            })
        m_home = LOCAL_HOME_PATH_RE.search(text)
        if m_home and not any(seg in rel for seg in LOCAL_HOME_SKIP_SEGMENTS):
            user_seg = m_home.group(1).lower()
            if user_seg not in LOCAL_HOME_PLACEHOLDERS:
                diagnostics.append({
                    "check": "hygiene",
                    "severity": "warning",
                    "file": rel,
                    "line": line_no,
                    "message": f"Hardcoded local home directory path detected (/{user_seg}/...).",
                    "fix_hint": "Replace hardcoded local machine paths with relative paths or environment variables.",
                    "autofixable": False,
                })

    has_error = any(d["severity"] == "error" for d in diagnostics)
    return {
        "name": "pr-metadata",
        "status": "fail" if has_error else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
    }


def check_no_godfiles(repo: Path, scripts_root: Path, base: str, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    script = scripts_root / "scripts" / "cmux-next" / "check-no-godfiles.sh"
    targets = [
        p for p in changed
        if (p.startswith("Packages/macOS/CmuxNext/") and p.endswith(".swift"))
        or (p.startswith("cmux-tui/") and p.endswith(".rs"))
    ]
    if not targets or not script.is_file():
        return {"name": "no-godfiles", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    # The script measures the package root it is given (default: the one next to the script, which
    # is the trusted base checkout, not the head under review). Hand it the head's package, and
    # check only the language this change touched, so a head without that package still runs.
    swift = any(t.endswith(".swift") for t in targets)
    rust = any(t.endswith(".rs") for t in targets)
    package = repo / "Packages" / "macOS" / "CmuxNext"
    argv = ["bash", str(script), "--base", base]
    if not (swift and rust):
        argv.extend(["--only", "swift" if swift else "rust"])
    for t in targets:
        argv.extend(["--file", t])
    argv.append(str(package if package.is_dir() else repo))
    # Skip the Rust blame history walk in partial/shallow preflight clones and allow headroom for
    # legitimate missing-blob fetches (e.g. a deleted Swift file in a touched module) on hosted runners.
    code, out, err = _run(argv, cwd=repo, timeout=30.0, env={"GODFILES_NO_BLAME": "1"})
    if code == 0:
        return {"name": "no-godfiles", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}

    diagnostics: list[dict[str, Any]] = []
    combined = (out + "\n" + err).strip()
    for raw in combined.splitlines():
        line = raw.strip()
        if not line or line.startswith("::warning") or line.startswith("note:"):
            continue
        file_hit = next((t for t in targets if t in line), targets[0])
        if any(kw in line.lower() for kw in ("error", "over", "exceed", "limit", "lines", "types", "fns", "fail")):
            diagnostics.append({
                "check": "no-godfiles",
                "severity": "error",
                "file": file_hit,
                "line": 1,
                "message": line[:300],
                "fix_hint": "Split the oversized file/type into smaller focused files below the godfile budget.",
                "autofixable": False,
            })
    if not diagnostics:
        diagnostics.append({
            "check": "no-godfiles",
            "severity": "error",
            "file": targets[0],
            "line": 1,
            "message": combined.splitlines()[-1][:300] if combined else "check-no-godfiles.sh failed",
            "fix_hint": "Split the oversized file/type below the godfile budget.",
            "autofixable": False,
        })
    return {
        "name": "no-godfiles",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics[:15],
    }


def check_arch_ratchet(repo: Path, scripts_root: Path, base: str, head: str, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    script = scripts_root / "scripts" / "cmux-next" / "arch-ratchet.py"
    relevant = [
        p for p in changed
        if p.startswith("Packages/macOS/CmuxNext/") or p == "plans/cmux-next/arch-ratchet.json"
        or p.startswith("plans/cmux-next/arch-exceptions/")
    ]
    if not relevant or not script.is_file():
        return {"name": "arch-ratchet", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    code, out, err = _run(
        [sys.executable, "-I", str(script), "--base", base, "--head", head],
        cwd=repo,
        timeout=12.0,
    )
    if code == 0:
        return {"name": "arch-ratchet", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}

    combined = (out + "\n" + err).strip()
    diagnostics: list[dict[str, Any]] = []
    loc_re = re.compile(r"([A-Za-z0-9_./-]+\.swift):(\d+)")
    for raw in combined.splitlines():
        line = raw.strip()
        if not line:
            continue
        m = loc_re.search(line)
        if m:
            diagnostics.append({
                "check": "arch-ratchet",
                "severity": "error",
                "file": m.group(1),
                "line": max(1, int(m.group(2))),
                "message": line[:300],
                "fix_hint": "Avoid raising ratcheted architecture counts (plans/cmux-next/arch-ratchet.json).",
                "autofixable": False,
            })
    if not diagnostics:
        summary_line = next((ln.strip() for ln in combined.splitlines() if ln.strip()), "arch-ratchet check failed")
        diagnostics.append({
            "check": "arch-ratchet",
            "severity": "error",
            "file": relevant[0],
            "line": 1,
            "message": summary_line[:300],
            "fix_hint": "Reduce the raised architecture count or add a reviewed dated exception in plans/cmux-next/arch-exceptions/.",
            "autofixable": False,
        })
    return {
        "name": "arch-ratchet",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics[:15],
    }


def check_dev_nightly_sites(repo: Path, scripts_root: Path, base: str, changed: list[str]) -> dict[str, Any]:
    """Swift `#if DEBUG` / Rust `cfg(debug_assertions)` sites this change adds without a `dev-nightly:` reason.

    ci-guards.yml's DEV vs NIGHTLY parity step runs on feat-cmux-next pushes only, so this is where a pull
    request sees it (2026-12-16: #85527, #85163 and #85157 each added a site and the base went red)."""
    start = _now_ms()
    script = scripts_root / "scripts" / "cmux-next" / "dev_nightly_sites.py"
    relevant = [
        p for p in changed
        if (p.endswith(".swift") and p.startswith(("Packages/macOS/", "Packages/Shared/")))
        or (p.endswith(".rs") and p.startswith("cmux-tui/"))
        or p == "tests/dev_nightly_parity_allowlist.json"
    ]
    if not relevant or not script.is_file() or not (repo / "tests/dev_nightly_parity_allowlist.json").is_file():
        return {"name": "dev-nightly-sites", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}
    code, out, err = _run([sys.executable, "-I", str(script), "--root", str(repo), "--base", base, *relevant],
                          cwd=repo, timeout=20.0)
    if code == 0:
        return {"name": "dev-nightly-sites", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}
    diagnostics: list[dict[str, Any]] = []
    for raw in (out + "\n" + err).splitlines():
        m = re.match(r"([^:\s]+):(\d+): (.*)", raw.strip())
        if m:
            diagnostics.append({
                "check": "dev-nightly-sites",
                "severity": "error",
                "file": m.group(1),
                "line": max(1, int(m.group(2))),
                "message": m.group(3)[:300],
                "fix_hint": "Add `// dev-nightly: <why DEV and NIGHTLY differ>` to the gate line, or gate on a flag.",
                "autofixable": False,
            })
    if not diagnostics:
        first = next((ln.strip() for ln in (out + "\n" + err).splitlines() if ln.strip()), "dev-nightly-sites failed")
        diagnostics.append({"check": "dev-nightly-sites", "severity": "error", "file": relevant[0], "line": 1,
                            "message": first[:300], "fix_hint": "", "autofixable": False})
    return {"name": "dev-nightly-sites", "status": "fail", "duration_ms": _now_ms() - start,
            "diagnostics": diagnostics[:15]}


def check_acpmux_protocol(repo: Path, scripts_root: Path, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    script = scripts_root / "scripts" / "ci" / "check-swift-acpmux-protocol.py"
    relevant = [
        p for p in changed
        if p == "cmux-tui/crates/acpmux/spec/acpmux-protocol.json"
        or p == "cmux-tui/crates/cmux-agent-pane-policy/policy.json"
        or p == "scripts/ci/swift-acpmux-protocol-allowlist.txt"
        or p.startswith("Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/")
    ]
    if not relevant or not script.is_file():
        return {"name": "acpmux-protocol", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}
    if not (repo / "cmux-tui/crates/acpmux/spec/acpmux-protocol.json").is_file():
        return {"name": "acpmux-protocol", "status": "skip", "reason": "protocol spec not in sparse checkout", "duration_ms": _now_ms() - start, "diagnostics": []}

    code, out, err = _run([sys.executable, "-I", str(script), "--root", str(repo)], cwd=repo, timeout=10.0)
    if code == 0:
        return {"name": "acpmux-protocol", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}

    combined = (out + "\n" + err).strip()
    diagnostics: list[dict[str, Any]] = []
    loc_re = re.compile(r"([A-Za-z0-9_./-]+\.(?:swift|json|txt)):(\d+):?\s*(.*)")
    for raw in combined.splitlines():
        line = raw.strip()
        m = loc_re.search(line)
        if m:
            diagnostics.append({
                "check": "acpmux-protocol",
                "severity": "error",
                "file": m.group(1),
                "line": max(1, int(m.group(2))),
                "message": (m.group(3) or line)[:300],
                "fix_hint": "Keep Swift acpmux methods/params in sync with cmux-tui/crates/acpmux/spec/acpmux-protocol.json.",
                "autofixable": False,
            })
    if not diagnostics:
        first = next((ln.strip() for ln in combined.splitlines() if ln.strip()), "acpmux protocol check failed")
        diagnostics.append({
            "check": "acpmux-protocol",
            "severity": "error",
            "file": relevant[0],
            "line": 1,
            "message": first[:300],
            "fix_hint": "Update acpmux-protocol.json or fix the referenced method/param name.",
            "autofixable": False,
        })
    return {
        "name": "acpmux-protocol",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics[:15],
    }


SANDBOX_PROFILE = "cmux-tui/crates/acpmux/sandbox/remote-chain.sb"
SANDBOX_PROFILE_ID = "cmux-tui/crates/acpmux/src/hub/remote_sandbox.rs"
SANDBOX_PROFILE_PIN = "cmux-tui/crates/acpmux/src/hub/remote_sandbox_endpoint_tests.rs"
SANDBOX_PIN_RE = re.compile(r'fn macos_profile_identity_stays_at_base\(\)[^}]*?"([0-9a-f]{64})"', re.S)


def _rust_str(source: str, name: str) -> str:
    """The text of `const NAME: &str = "...";` with its escapes and line continuations resolved."""
    m = re.search(rf'const {name}: &str\s*=\s*"((?:[^"\\]|\\.)*)";', source, re.S)
    if m is None:
        raise ValueError(f"no string constant {name}")
    named = {"n": "\n", "t": "\t", '"': '"', "\\": "\\"}

    def unescape(e: re.Match[str]) -> str:
        if e.group(1).startswith("\n"):
            return ""
        if e.group(1) not in named:
            raise ValueError(f"{name} has an escape this check does not read: {e.group(0)}")
        return named[e.group(1)]

    return re.sub(r"\\(\n\s*|.)", unescape, m.group(1), flags=re.S)


def check_sandbox_profile_id(repo: Path, changed: list[str]) -> dict[str, Any]:
    """The macOS value of remote_sandbox.rs `platform_profile_id`, computed from the text.

    The Rust test macos_profile_identity_stays_at_base compares the same value, but its crate
    compiles for minutes and runs after the merge.
    """
    start = _now_ms()
    name = "sandbox-profile-id"
    inputs = (SANDBOX_PROFILE, SANDBOX_PROFILE_ID, SANDBOX_PROFILE_PIN)
    relevant = [p for p in changed if p in inputs]
    if not relevant:
        return {"name": name, "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}
    line, hint = 1, "Keep this check in step with platform_profile_id and its test."
    path = relevant[0]
    try:
        profile, source, tests = ((repo / p).read_text(encoding="utf-8") for p in inputs)
        text = profile.replace(_rust_str(source, "LINUX_PROFILE_NOTE"), "")
        value = hashlib.sha256(f"{text}\n{_rust_str(source, 'ENV_POLICY')}".encode()).hexdigest()
        pin = SANDBOX_PIN_RE.search(tests)
        if pin is None:
            raise ValueError("no value in macos_profile_identity_stays_at_base")
    except (OSError, ValueError) as exc:
        message = f"the sandbox profile's value cannot be read: {exc}"
    else:
        if pin.group(1) == value:
            return {"name": name, "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}
        path, line = SANDBOX_PROFILE_PIN, tests.count("\n", 0, pin.start(1)) + 1
        message = (
            "the sandbox profile changed: if that's intended, set this value and give the reason "
            f"in the PR: {value}"
        )
        hint = f"In macos_profile_identity_stays_at_base, {pin.group(1)} becomes {value}."
    return {
        "name": name,
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": [{
            "check": name, "severity": "error", "file": path, "line": line,
            "message": message, "fix_hint": hint, "autofixable": False,
        }],
    }


def check_xcstrings(repo: Path, scripts_root: Path, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    files = [p for p in changed if p.endswith(".xcstrings") and (repo / p).is_file()]
    if not files:
        return {"name": "xcstrings", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    diagnostics: list[dict[str, Any]] = []
    for rel in files:
        try:
            data = json.loads((repo / rel).read_text(encoding="utf-8"))
            if not isinstance(data, dict) or "strings" not in data:
                diagnostics.append({
                    "check": "xcstrings",
                    "severity": "error",
                    "file": rel,
                    "line": 1,
                    "message": "Invalid .xcstrings catalog: missing top-level 'strings' object.",
                    "fix_hint": "Restore valid .xcstrings JSON structure.",
                    "autofixable": False,
                })
        except json.JSONDecodeError as exc:
            diagnostics.append({
                "check": "xcstrings",
                "severity": "error",
                "file": rel,
                "line": max(1, exc.lineno),
                "message": f"Invalid JSON in .xcstrings catalog: {exc.msg}",
                "fix_hint": "Fix the JSON syntax error in the .xcstrings file.",
                "autofixable": False,
            })

    linter = scripts_root / "scripts" / "lint-xcstrings.py"
    if not diagnostics and linter.is_file():
        linter_args = [arg for rel in files for arg in ("--catalog", rel)]
        code, out, err = _run([sys.executable, "-I", str(linter), *linter_args], cwd=repo, timeout=10.0)
        if code != 0:
            msg = next((ln.strip() for ln in (out + "\n" + err).splitlines() if ln.strip()), "lint-xcstrings.py failed")
            diagnostics.append({
                "check": "xcstrings",
                "severity": "error",
                "file": files[0],
                "line": 1,
                "message": msg[:300],
                "fix_hint": "Run `python3 scripts/lint-xcstrings.py` to inspect and fix catalog issues.",
                "autofixable": False,
            })
    return {
        "name": "xcstrings",
        "status": "fail" if diagnostics else "pass",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics,
    }


def check_pbxproj(repo: Path, scripts_root: Path, changed: list[str]) -> dict[str, Any]:
    start = _now_ms()
    target = "cmux.xcodeproj/project.pbxproj"
    if target not in changed or not (repo / target).is_file():
        return {"name": "pbxproj", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    normalizer = scripts_root / "scripts" / "normalize-pbxproj.py"
    if not normalizer.is_file():
        return {"name": "pbxproj", "status": "skip", "reason": "scripts/normalize-pbxproj.py absent", "duration_ms": _now_ms() - start, "diagnostics": []}

    code, out, err = _run([sys.executable, "-I", str(normalizer), "--check", target], cwd=repo, timeout=10.0)
    if code == 0:
        return {"name": "pbxproj", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}
    msg = next((ln.strip() for ln in (out + "\n" + err).splitlines() if ln.strip()), "project.pbxproj is not normalized")
    return {
        "name": "pbxproj",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": [{
            "check": "pbxproj",
            "severity": "error",
            "file": target,
            "line": 1,
            "message": msg[:300],
            "fix_hint": "Normalize cmux.xcodeproj/project.pbxproj with `python3 scripts/normalize-pbxproj.py cmux.xcodeproj/project.pbxproj`.",
            "autofixable": False,
        }],
    }


def _extract_registry_bullet_errors(text: str) -> list[str]:
    """Extract `- <message>` error items under validate_test_execution_registry.py's failure header."""
    items: list[str] = []
    in_failed_section = False
    for raw in text.splitlines():
        stripped = raw.strip()
        if not stripped:
            continue
        if stripped.startswith("Python test execution registry validation failed:"):
            in_failed_section = True
            continue
        if stripped.startswith(("warning:", "::warning")):
            in_failed_section = False
            continue
        if raw.startswith("  - ") or (in_failed_section and stripped.startswith("- ")):
            item = stripped[2:].strip() if stripped.startswith("- ") else stripped
            if item:
                items.append(item)
        elif in_failed_section and raw[:1].isspace() and items:
            items[-1] = f"{items[-1]} {stripped}"
    return items


def _strip_registry_warnings(text: str) -> list[str]:
    """Return non-empty lines with multi-line `warning:` blocks and `::warning` annotations removed."""
    kept: list[str] = []
    in_warning = False
    for raw in text.splitlines():
        stripped = raw.strip()
        if stripped.startswith("::warning"):
            in_warning = False
            continue
        if stripped.startswith("warning:"):
            in_warning = True
            continue
        if in_warning:
            # Multi-line warning blocks indent their body (including blank paragraph separators).
            if not stripped or raw[:1].isspace():
                continue
            in_warning = False
        if stripped:
            kept.append(stripped)
    return kept


def _parse_test_registry_errors(out: str, err: str) -> list[str]:
    """Extract only blocking validation errors from validate_test_execution_registry.py, never base warnings."""
    err_bullets = _extract_registry_bullet_errors(err)
    if err_bullets:
        return err_bullets
    err_lines = [
        ln for ln in _strip_registry_warnings(err)
        if ln != "Python test execution registry validation failed:"
    ]
    if err_lines:
        # No itemized errors (a traceback, an option error): one diagnostic with stderr's last lines,
        # so the crash is not split into one "error" per traceback line.
        return [" ".join(err_lines[-3:])]
    out_bullets = _extract_registry_bullet_errors(out)
    if out_bullets:
        return out_bullets
    return [
        ln for ln in _strip_registry_warnings(out)
        if ln != "Python test execution registry validation failed:"
        and not ln.startswith("Python test execution registry valid:")
        and any(k in ln.lower() for k in ("missing", "error", "mismatch", "duplicate", "invalid", "unregistered", "failed", "timed out", "test_"))
    ]


def _registry_fix_hint(message: str) -> str:
    if " Fix: " in message:
        return message.split(" Fix: ", 1)[1].strip()[:300]
    return (
        "Put each new test entry in its own tests/test-execution.d/<test_stem>.toml file "
        "(`python3 scripts/ci/test_execution_registry.py fix` or "
        "`python3 scripts/ci/validate_test_execution_registry.py --write`)."
    )


def check_test_registry(repo: Path, scripts_root: Path, changed: list[str], base: str = "") -> dict[str, Any]:
    start = _now_ms()
    relevant = [
        p for p in changed
        if re.match(r"^tests/test_[^/]+\.py$", p)
        or p.startswith("tests/test-execution.d/")
        or p.startswith(".github/workflows/")
    ]
    validator = scripts_root / "scripts" / "ci" / "validate_test_execution_registry.py"
    if not relevant or not validator.is_file():
        return {"name": "test-registry", "status": "skip", "duration_ms": _now_ms() - start, "diagnostics": []}

    # Validate the head's registry (the validator defaults to its own checkout: the trusted base
    # scripts), with the base for "this change added the test", as ci-guards.yml runs it.
    argv = [sys.executable, "-I", str(validator), "--repo-root", str(repo)]
    if base:
        argv.extend(["--base-sha", base])
    # Suppress Actions warning annotations and step-summary appends from the validator subprocess:
    # pre-existing base warnings belong on stdout only and must not pollute agent-preflight's summary.
    # The validator walks every test and workflow and attributes unregistered tests through git history. On
    # hosted runners that can take longer than 30 seconds, turning valid registries into timeout failures.
    code, out, err = _run(
        argv,
        cwd=repo,
        timeout=180.0,
        env={"GITHUB_STEP_SUMMARY": "", "GITHUB_ACTIONS": ""},
    )
    if code == 0:
        return {"name": "test-registry", "status": "pass", "duration_ms": _now_ms() - start, "diagnostics": []}

    error_lines = _parse_test_registry_errors(out, err)
    diagnostics: list[dict[str, Any]] = []
    for line in error_lines:
        file_hit = next((p for p in relevant if p in line), relevant[0])
        diagnostics.append({
            "check": "test-registry",
            "severity": "error",
            "file": file_hit,
            "line": 1,
            "message": line[:300],
            "fix_hint": _registry_fix_hint(line),
            "autofixable": False,
        })
    if not diagnostics:
        fallback_lines = _strip_registry_warnings(err) or _strip_registry_warnings(out)
        first = fallback_lines[0] if fallback_lines else f"test execution registry check failed (exit {code})"
        diagnostics.append({
            "check": "test-registry",
            "severity": "error",
            "file": relevant[0],
            "line": 1,
            "message": first[:300],
            "fix_hint": _registry_fix_hint(first),
            "autofixable": False,
        })
    return {
        "name": "test-registry",
        "status": "fail",
        "duration_ms": _now_ms() - start,
        "diagnostics": diagnostics[:15],
    }


def evaluate_merge_readiness(
    *,
    head_sha: str,
    parity_failed: bool,
    pr_meta: dict[str, Any] | None,
    check_runs: list[dict[str, Any]] | None,
    statuses: list[dict[str, Any]] | None,
    comments_text: list[str] | None = None,
) -> dict[str, Any]:
    """Compute deterministic merge-readiness & verdict for MCP-only agents."""
    meta = pr_meta or {}
    merged = bool(meta.get("merged", False))
    merge_commit_sha = meta.get("merge_commit_sha") if merged else None
    draft = bool(meta.get("draft", False))
    mergeable = meta.get("mergeable")
    mergeable_state = str(meta.get("mergeable_state") or "unknown").lower()
    has_conflicts = mergeable is False or mergeable_state == "dirty"
    labels = [
        lbl["name"] if isinstance(lbl, dict) else str(lbl)
        for lbl in (meta.get("labels") or [])
    ]
    body = str(meta.get("body") or "")

    holds: list[str] = []
    if draft:
        holds.append("draft")
    if has_conflicts:
        holds.append("merge_conflicts")
    for lbl in labels:
        if HOLD_LABEL_RE.search(lbl):
            holds.append(f"hold_label:{lbl}")
    if HOLD_LINE_RE.search(body):
        holds.append("body_hold")

    # risk:high requires `Review (<reviewer>): SHIP at <full head sha>` per docs/ci/landing.md.
    if "risk:high" in labels and SHA_RE.match(head_sha):
        haystacks = [body] + list(comments_text or [])
        has_ship = any(
            m.group(1).lower() == head_sha.lower()
            for text in haystacks
            for m in SHIP_RECEIPT_RE.finditer(text)
        )
        if not has_ship:
            holds.append("risk_high_needs_ship_receipt")

    failing_checks: list[str] = []
    pending_checks: list[str] = []
    passing_count = 0

    # Deduplicate check runs by newest per name, skipping agent-preflight itself.
    newest_runs: dict[str, dict[str, Any]] = {}
    for run in (check_runs or []):
        name = str(run.get("name") or "")
        if not name or name == CHECK_RUN_NAME:
            continue
        prev = newest_runs.get(name)
        if prev is None or int(run.get("id") or 0) > int(prev.get("id") or 0):
            newest_runs[name] = run

    for name, run in sorted(newest_runs.items()):
        if "(advisory)" in name.lower():
            continue
        status = str(run.get("status") or "").lower()
        conclusion = str(run.get("conclusion") or "").lower()
        if status != "completed":
            pending_checks.append(name)
        elif conclusion in ("success", "neutral", "skipped"):
            passing_count += 1
        else:
            failing_checks.append(f"{name} ({conclusion or 'failed'})")

    # Deduplicate commit statuses by newest per context.
    seen_ctx: set[str] = set()
    for st in (statuses or []):
        ctx = str(st.get("context") or "")
        if not ctx or ctx in seen_ctx or ctx == CHECK_RUN_NAME:
            continue
        seen_ctx.add(ctx)
        state = str(st.get("state") or "").lower()
        if state == "success":
            passing_count += 1
        elif state == "pending":
            pending_checks.append(ctx)
        elif state in ("failure", "error"):
            failing_checks.append(f"{ctx} ({state})")

    if merged:
        verdict = "MERGED"
        ready = False
    elif parity_failed or has_conflicts or failing_checks:
        verdict = "NEEDS_FIX"
        ready = False
    elif holds or pending_checks:
        verdict = "BLOCKED"
        ready = False
    else:
        verdict = "PASS"
        ready = True

    return {
        "verdict": verdict,
        "ready": ready,
        "merged": merged,
        "merge_commit_sha": merge_commit_sha,
        "draft": draft,
        "mergeable": mergeable,
        "mergeable_state": mergeable_state,
        "has_conflicts": has_conflicts,
        "labels": labels,
        "holds": holds,
        "passing_count": passing_count,
        "failing_checks": failing_checks,
        "pending_checks": pending_checks,
    }


def choose_next_action(
    *,
    verdict: str,
    pr_number: int | None,
    head_sha: str,
    diagnostics: list[dict[str, Any]],
    autofix_files: list[str],
    merge_readiness: dict[str, Any],
) -> str:
    if verdict == "MERGED":
        sha = merge_readiness.get("merge_commit_sha") or "unknown"
        return f"PR is merged at {sha}; no further action needed."
    if merge_readiness.get("has_conflicts"):
        return "Rebase or merge the base branch into this PR branch to resolve merge conflicts, then push."
    if autofix_files and all(d.get("autofixable") for d in diagnostics if d.get("severity") == "error"):
        if pr_number:
            return (
                f"Apply the '{AUTOFIX_LABEL}' label or dispatch '{AUTOFIX_WORKFLOW}' with pr={pr_number} "
                f"to auto-format {len(autofix_files)} file(s)."
            )
        return f"Auto-format {len(autofix_files)} file(s) with '{AUTOFIX_WORKFLOW}'."
    if diagnostics:
        checks = ", ".join(sorted({d["check"] for d in diagnostics if d.get("severity") == "error"}))
        return f"Fix {len([d for d in diagnostics if d.get('severity') == 'error'])} parity issue(s) in: {checks}, then push."
    if merge_readiness.get("failing_checks"):
        return f"Inspect and fix failing check(s): {', '.join(merge_readiness['failing_checks'][:5])}."
    if merge_readiness.get("holds"):
        return f"Clear active hold(s): {', '.join(merge_readiness['holds'])}."
    if merge_readiness.get("pending_checks"):
        return f"Wait for {len(merge_readiness['pending_checks'])} pending check(s) to finish, then re-read this check run."
    if pr_number:
        return f"Ready to merge: squash-merge PR #{pr_number} pinned to head SHA {head_sha}."
    return f"Ready to merge pinned to head SHA {head_sha}."


def run_preflight(
    *,
    repo: Path,
    base: str,
    head: str,
    scripts_root: Path | None = None,
    pr_number: int | None = None,
    base_ref: str = "feat-cmux-next",
    pr_title: str = "",
    pr_body: str = "",
    is_draft: bool = False,
    pr_meta: dict[str, Any] | None = None,
    check_runs: list[dict[str, Any]] | None = None,
    statuses: list[dict[str, Any]] | None = None,
    comments_text: list[str] | None = None,
    infra_errors: list[str] | None = None,
) -> dict[str, Any]:
    t0 = _now_ms()
    trusted = (scripts_root or repo).resolve()
    infra: list[str] = list(infra_errors or [])
    try:
        changed = git_changed_files(repo, base, head)
    except ToolInfraError as exc:
        # Without the diff no check can judge this PR; an empty list would read as "nothing to check".
        infra.append(f"changed files: {exc}")
        changed = []

    check_fns = [
        ("rustfmt", lambda: check_rustfmt(repo, base, head, changed, pr_number)),
        ("webviews-format", lambda: check_webviews_format(repo, base, head, changed, pr_number)),
        ("profanity", lambda: check_profanity(repo, trusted, base, head, changed, pr_title, pr_body)),
        ("pr-metadata", lambda: check_pr_metadata_and_hygiene(repo, base, head, changed, pr_title, pr_body, is_draft)),
        ("workflow-yaml", lambda: check_workflow_yaml(repo, changed)),
        ("workflow-size", lambda: check_workflow_size(repo, base, changed)),
        ("cargo-toml", lambda: check_cargo_toml(repo, changed)),
        ("no-godfiles", lambda: check_no_godfiles(repo, trusted, base, changed)),
        ("arch-ratchet", lambda: check_arch_ratchet(repo, trusted, base, head, changed)),
        ("dev-nightly-sites", lambda: check_dev_nightly_sites(repo, trusted, base, changed)),
        ("acpmux-protocol", lambda: check_acpmux_protocol(repo, trusted, changed)),
        ("sandbox-profile-id", lambda: check_sandbox_profile_id(repo, changed)),
        ("xcstrings", lambda: check_xcstrings(repo, trusted, changed)),
        ("pbxproj", lambda: check_pbxproj(repo, trusted, changed)),
        ("test-registry", lambda: check_test_registry(repo, trusted, changed, base)),
    ]

    def _guarded(name: str, fn: Any) -> dict[str, Any]:
        start = _now_ms()
        try:
            return fn()
        except ToolInfraError as exc:
            return {
                "name": name,
                "status": "error",
                "reason": f"infra: {exc}",
                "duration_ms": _now_ms() - start,
                "diagnostics": [],
                "autofixable_files": [],
            }

    results: list[dict[str, Any]] = []
    with ThreadPoolExecutor(max_workers=6) as pool:
        futs = [pool.submit(_guarded, name, fn) for name, fn in check_fns]
        for fut in as_completed(futs):
            results.append(fut.result())

    results.sort(key=lambda r: r["name"])
    diagnostics: list[dict[str, Any]] = []
    autofix_files: list[str] = []
    checks_summary: list[dict[str, Any]] = []
    for r in results:
        diags = r.get("diagnostics") or []
        diagnostics.extend(diags)
        for p in r.get("autofixable_files") or []:
            if p not in autofix_files:
                autofix_files.append(p)
        entry: dict[str, Any] = {
            "name": r["name"],
            "status": r["status"],
            "duration_ms": r["duration_ms"],
        }
        if r.get("reason"):
            entry["reason"] = r["reason"]
        if r.get("autofixable_files"):
            entry["autofixable"] = True
        checks_summary.append(entry)

    parity_failed = any(r["status"] == "fail" for r in results)
    merge_state = evaluate_merge_readiness(
        head_sha=head,
        parity_failed=parity_failed,
        pr_meta=pr_meta,
        check_runs=check_runs,
        statuses=statuses,
        comments_text=comments_text,
    )
    verdict = merge_state["verdict"]
    infra.extend(f"{r['name']}: {r['reason'][len('infra: '):]}" for r in results if r["status"] == "error")
    if infra and verdict != "MERGED":
        verdict = "INFRA"
        next_action = (
            "Re-run agent-preflight: it could not judge this PR ("
            + "; ".join(infra[:4])
            + "). This is not a finding of the PR."
        )
    else:
        next_action = choose_next_action(
            verdict=verdict,
            pr_number=pr_number,
            head_sha=head,
            diagnostics=diagnostics,
            autofix_files=autofix_files,
            merge_readiness=merge_state,
        )

    return {
        "schema_version": SCHEMA_VERSION,
        "verdict": verdict,
        "pr": pr_number,
        "head_sha": head,
        "base_ref": base_ref,
        "base_sha": base,
        "changed_files_count": len(changed),
        "duration_ms": _now_ms() - t0,
        "checks": checks_summary,
        "diagnostics": diagnostics[:MAX_DIAGNOSTICS],
        "autofix": {
            "available": bool(autofix_files),
            "files": autofix_files,
            "label": AUTOFIX_LABEL,
            "workflow": AUTOFIX_WORKFLOW,
        },
        "merge_readiness": {k: v for k, v in merge_state.items() if k != "verdict"},
        "next_action": next_action,
        "infra_errors": infra,
    }


def render_check_run(result: dict[str, Any]) -> dict[str, Any]:
    """Render a GitHub Check Run payload (title, summary, annotations, conclusion)."""
    verdict = result["verdict"]
    head_short = (result.get("head_sha") or "")[:8]
    diags = result.get("diagnostics") or []
    error_diags = [d for d in diags if d.get("severity") == "error"]
    mr = result.get("merge_readiness") or {}
    autofix_files = (result.get("autofix") or {}).get("files") or []

    if verdict == "MERGED":
        conclusion = "success"
        msha = (mr.get("merge_commit_sha") or "")[:8]
        title = f"MERGED — merged at {msha or 'unknown'}"
    elif verdict == "PASS":
        conclusion = "success"
        title = f"PASS — 0 parity issues; ready to land (head {head_short})"
    elif verdict == "NEEDS_FIX":
        conclusion = "failure"
        failed_names = sorted({d["check"] for d in error_diags})
        parts = []
        if error_diags:
            parts.append(f"{len(error_diags)} parity issue(s) ({', '.join(failed_names[:4])})")
        if mr.get("has_conflicts"):
            parts.append("merge conflicts")
        if mr.get("failing_checks"):
            parts.append(f"{len(mr['failing_checks'])} failing check(s)")
        if autofix_files:
            parts.append(f"{len(autofix_files)} autofixable")
        title = "NEEDS_FIX — " + ("; ".join(parts) or "action required")
    elif verdict == "INFRA":
        # Red, so it is never read as a pass; titled INFRA, so it is never read as the PR's fault.
        conclusion = "failure"
        errored = [c["name"] for c in (result.get("checks") or []) if c["status"] == "error"]
        parts = [f"could not run {', '.join(errored[:4])}"] if errored else []
        if len(result.get("infra_errors") or []) > len(errored):
            parts.append("PR context or diff unreadable")
        if error_diags:
            parts.append(f"{len(error_diags)} parity issue(s) found meanwhile")
        title = "INFRA — " + ("; ".join(parts) or "preflight could not run") + "; re-run"
    else:
        conclusion = "neutral"
        blockers = list(mr.get("holds") or [])
        if mr.get("pending_checks"):
            blockers.append(f"{len(mr['pending_checks'])} pending check(s)")
        title = "BLOCKED — parity passed; " + (", ".join(blockers[:4]) or "waiting")

    md: list[str] = [
        f"### `{verdict}` — {result['next_action']}",
        "",
        "| Check | Status | Time |",
        "|---|---|---|",
    ]
    for c in result.get("checks") or []:
        if c["status"] == "skip":
            continue
        icon = {"pass": "PASS", "error": "ERROR"}.get(c["status"], "FAIL")
        md.append(f"| `{c['name']}` | **{icon}** | {c['duration_ms']} ms |")
    if not any(c["status"] != "skip" for c in (result.get("checks") or [])):
        md.append("| *(no parity checks needed for changed paths)* | **PASS** | 0 ms |")

    if error_diags:
        md.extend(["", "#### Diagnostics", ""])
        for d in error_diags[:15]:
            loc = f"`{d['file']}:{d['line']}`" if d.get("file") else "`PR`"
            md.append(f"- **{d['check']}** {loc}: {d['message']} — *{d['fix_hint']}*")

    # Compact machine-readable JSON block natively readable by GitHub MCP tools.
    compact = dict(result)
    compact_diags = []
    for d in result.get("diagnostics") or []:
        item = {k: v for k, v in d.items() if k != "patch_preview"}
        compact_diags.append(item)
    compact["diagnostics"] = compact_diags
    json_blob = json.dumps(compact, indent=2, sort_keys=False)
    md.extend(["", "```json", json_blob, "```"])

    annotations: list[dict[str, Any]] = []
    for d in diags:
        if not d.get("file"):
            continue
        level = "failure" if d.get("severity") == "error" else "warning"
        line = max(1, int(d.get("line") or 1))
        annotations.append({
            "path": d["file"],
            "start_line": line,
            "end_line": line,
            "annotation_level": level,
            "title": f"{CHECK_RUN_NAME}: {d['check']}",
            "message": f"{d['message']}\nFix: {d['fix_hint']}"[:1000],
        })
        if len(annotations) >= MAX_ANNOTATIONS:
            break

    # Optional unified diff previews in output.text for autofixable issues.
    text_parts: list[str] = []
    for d in error_diags:
        if d.get("patch_preview"):
            text_parts.append(f"### {d['check']}: `{d['file']}`\n```diff\n{d['patch_preview']}\n```")
    output_text = "\n\n".join(text_parts)[:MAX_PATCH_CHARS]

    output: dict[str, Any] = {
        "title": title[:255],
        "summary": "\n".join(md)[:65000],
    }
    if output_text:
        output["text"] = output_text
    if annotations:
        output["annotations"] = annotations

    return {
        "name": CHECK_RUN_NAME,
        "head_sha": result["head_sha"],
        "status": "completed",
        "conclusion": conclusion,
        "output": output,
    }


_ORIG_URLOPEN = urllib.request.urlopen
_GH_CONNS_LOCK = threading.Lock()
_GH_CONNS: dict[tuple[int, str, str, int], http.client.HTTPConnection] = {}
_GH_SSL_CTX: ssl.SSLContext | None = None


def _urlopen_is_real() -> bool:
    fn = urllib.request.urlopen
    return (
        fn is _ORIG_URLOPEN
        and getattr(fn, "__module__", None) == "urllib.request"
        and getattr(fn, "__qualname__", None) == "urlopen"
    )


def _has_proxy_env() -> bool:
    return any(os.environ.get(k) for k in ("HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"))


def _tune_tcp_sock(sock: Any) -> None:
    if sock is None:
        return
    try:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except OSError:
        pass
    if hasattr(socket, "TCP_QUICKACK"):
        try:
            sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_QUICKACK, 1)
        except OSError:
            pass


def _close_gh_conns() -> None:
    with _GH_CONNS_LOCK:
        conns = list(_GH_CONNS.values())
        _GH_CONNS.clear()
    for conn in conns:
        try:
            conn.close()
        except Exception:
            pass


atexit.register(_close_gh_conns)


def _gh_api_keepalive(method: str, url: str, headers: dict[str, str], data: bytes | None, timeout: float) -> Any:
    global _GH_SSL_CTX
    parsed = urllib.parse.urlsplit(url)
    scheme = parsed.scheme
    host = parsed.hostname or ""
    port = parsed.port or (443 if scheme == "https" else 80)
    target = (parsed.path or "/") + (f"?{parsed.query}" if parsed.query else "")
    key = (threading.get_ident(), scheme, host, port)
    req_headers = dict(headers)
    req_headers.setdefault("Connection", "keep-alive")
    for attempt in range(2):
        with _GH_CONNS_LOCK:
            conn = _GH_CONNS.get(key)
        if conn is None:
            if scheme == "https":
                if _GH_SSL_CTX is None:
                    _GH_SSL_CTX = ssl.create_default_context()
                conn = http.client.HTTPSConnection(host, port, timeout=timeout, context=_GH_SSL_CTX)
            else:
                conn = http.client.HTTPConnection(host, port, timeout=timeout)
            with _GH_CONNS_LOCK:
                _GH_CONNS[key] = conn
        else:
            conn.timeout = timeout
        try:
            if conn.sock is None:
                conn.connect()
            _tune_tcp_sock(conn.sock)
            conn.request(method, target, body=data, headers=req_headers)
            resp = conn.getresponse()
            _tune_tcp_sock(conn.sock)
            body = resp.read()
            if resp.will_close:
                try:
                    conn.close()
                except Exception:
                    pass
                with _GH_CONNS_LOCK:
                    _GH_CONNS.pop(key, None)
            if resp.status >= 400:
                raise urllib.error.HTTPError(url, resp.status, resp.reason, resp.headers, io.BytesIO(body))
            raw = body.decode("utf-8", "replace")
            return json.loads(raw) if raw.strip() else {}
        except (http.client.RemoteDisconnected, http.client.CannotSendRequest, http.client.BadStatusLine, BrokenPipeError, ConnectionResetError):
            try:
                conn.close()
            except Exception:
                pass
            with _GH_CONNS_LOCK:
                _GH_CONNS.pop(key, None)
            if attempt == 1:
                raise
    return {}


def _gh_api(method: str, url: str, token: str, payload: dict[str, Any] | None = None, timeout: float = 20.0) -> Any:
    data = json.dumps(payload).encode("utf-8") if payload is not None else None
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/vnd.github+json",
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "cmux-agent-preflight",
        **({"Content-Type": "application/json"} if data is not None else {}),
    }
    parsed = urllib.parse.urlsplit(url)
    use_ka = _urlopen_is_real() and parsed.scheme in ("http", "https") and bool(parsed.hostname) and not _has_proxy_env()
    req = None if use_ka else urllib.request.Request(url, data=data, method=method, headers=headers)
    # The workflow token's hourly budget is shared by every run in the repo, so a 403/429 with 0
    # remaining says nothing about this PR: wait for the reset (bounded) and retry, never give up at once.
    deadline = time.monotonic() + float(os.environ.get("PREFLIGHT_RATE_WAIT_S", "150"))
    while True:
        try:
            if use_ka:
                return _gh_api_keepalive(method, url, headers, data, timeout)
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                raw = resp.read().decode("utf-8", "replace")
                return json.loads(raw) if raw.strip() else {}
        except urllib.error.HTTPError as exc:
            delay = rate_limit_delay(exc.code, exc.headers, time.time())
            if delay is None or time.monotonic() + delay > deadline:
                raise
            print(f"::notice::agent-preflight: GitHub API budget exhausted; waiting {delay:.0f}s for its reset", file=sys.stderr)
            job_deadline.sleep(delay, "agent-preflight: GitHub API budget", reset_at=time.time() + delay)


def rate_limit_delay(code: int, headers: Any, now: float) -> float | None:
    """Seconds to wait before retrying a rate-limited answer, or None when it is not one."""
    if code not in (403, 429):
        return None
    retry_after = headers.get("Retry-After") if headers else None
    if retry_after and str(retry_after).strip().isdigit():
        return float(retry_after) + 1.0
    if headers and str(headers.get("X-RateLimit-Remaining", "")).strip() == "0":
        try:
            return max(1.0, float(headers.get("X-RateLimit-Reset", "")) - now + 1.0)
        except ValueError:
            return 30.0
    return None


def pr_context_gaps(pr_number: int, pr_meta: Any, runs_resp: Any) -> list[str]:
    """What a 200 left out that a real answer always has; a verdict judged on blanks is no verdict.

    GitHub sends every key of a pull request ("body": null when it has no description) and a title
    is required. The PR's checks are never empty while this job runs: this workflow's own job is one.
    """
    if not isinstance(pr_meta, dict) or not pr_meta:
        return ["empty pull request"]
    gaps: list[str] = []
    if pr_meta.get("number") != pr_number:
        gaps.append(f"pull request number {pr_meta.get('number')!r}, asked for {pr_number}")
    if not str(pr_meta.get("title") or "").strip():
        gaps.append("no title")
    if "body" not in pr_meta:
        gaps.append("no body field")
    if not str((pr_meta.get("head") or {}).get("sha") or ""):
        gaps.append("no head sha")
    if not isinstance(runs_resp, dict) or not isinstance(runs_resp.get("check_runs"), list):
        gaps.append("no check_runs list")
    elif not runs_resp["check_runs"]:
        gaps.append("zero check runs")
    return gaps


def is_rate_limit_error(exc: BaseException) -> bool:
    """Return True when an exception is a GitHub REST rate-limit 403/429 error."""
    if not isinstance(exc, urllib.error.HTTPError):
        return False
    return rate_limit_delay(exc.code, exc.headers, time.time()) is not None


def load_pr_meta_from_event(
    event_path: Path | None,
    pr_number: int | None = None,
    head_sha: str = "",
) -> dict[str, Any] | None:
    """Load pull_request metadata from GitHub Actions' GITHUB_EVENT_PATH JSON (0 API calls)."""
    if not event_path or not event_path.is_file():
        return None
    try:
        payload = json.loads(event_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return None
    if not isinstance(payload, dict):
        return None
    pr = payload.get("pull_request")
    if not isinstance(pr, dict):
        return None
    event_num = pr.get("number")
    if pr_number is not None and event_num is not None:
        try:
            if int(event_num) != int(pr_number):
                return None
        except (TypeError, ValueError):
            return None
    event_head = str((pr.get("head") or {}).get("sha") or "")
    if head_sha and event_head and event_head.lower() != head_sha.lower():
        return None
    return pr


def fetch_github_pr_context(
    repo_slug: str,
    pr_number: int,
    head_sha: str,
    token: str,
    *,
    pr_meta: dict[str, Any] | None = None,
) -> tuple[dict[str, Any], list[dict[str, Any]], list[dict[str, Any]], list[str]]:
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    if pr_meta is None:
        pr_meta = _gh_api("GET", f"{api}/repos/{repo_slug}/pulls/{pr_number}", token)
    sha = head_sha or str((pr_meta.get("head") or {}).get("sha") or "")
    runs_resp = _gh_api("GET", f"{api}/repos/{repo_slug}/commits/{sha}/check-runs?per_page=100", token)
    status_resp = _gh_api("GET", f"{api}/repos/{repo_slug}/commits/{sha}/status", token)
    comments_text: list[str] = []
    labels = [lbl.get("name", "") for lbl in (pr_meta.get("labels") or []) if isinstance(lbl, dict)]
    if "risk:high" in labels:
        try:
            comments = _gh_api("GET", f"{api}/repos/{repo_slug}/issues/{pr_number}/comments?per_page=50", token)
            comments_text = [str(c.get("body") or "") for c in (comments or []) if isinstance(c, dict)]
        except Exception:  # noqa: BLE001
            pass
    gaps = pr_context_gaps(pr_number, pr_meta, runs_resp)
    if gaps:
        # #84938 (run 49637999644): no PR context, and the verdict was "PASS, ready to land".
        raise ValueError("GitHub answered without the PR context: " + "; ".join(gaps))
    return (
        pr_meta if isinstance(pr_meta, dict) else {},
        list(runs_resp.get("check_runs") or []) if isinstance(runs_resp, dict) else [],
        list(status_resp.get("statuses") or []) if isinstance(status_resp, dict) else [],
        comments_text,
    )


def publish_check_run(repo_slug: str, payload: dict[str, Any], token: str) -> tuple[bool, str]:
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    try:
        resp = _gh_api("POST", f"{api}/repos/{repo_slug}/check-runs", token, payload=payload)
        return True, str(resp.get("html_url") or resp.get("id") or "created")
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", "replace")[:300]
        return False, f"HTTP {exc.code}: {body}"
    except Exception as exc:  # noqa: BLE001
        return False, str(exc)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    chk = sub.add_parser("check", help="Run parity checks + merge-readiness evaluation")
    chk.add_argument("--repo", type=Path, default=Path.cwd())
    chk.add_argument("--trusted-scripts-root", type=Path, help="Base-branch checkout holding trusted check scripts")
    chk.add_argument("--base", required=True)
    chk.add_argument("--head", required=True)
    chk.add_argument("--base-ref", default="feat-cmux-next")
    chk.add_argument("--pr", type=int)
    chk.add_argument("--repo-slug", default=os.environ.get("GITHUB_REPOSITORY", ""))
    chk.add_argument("--pr-title", default="")
    chk.add_argument("--pr-body", default="")
    chk.add_argument("--draft", action="store_true")
    chk.add_argument(
        "--event-path",
        type=Path,
        default=None,
        help="GitHub Actions event JSON path to read PR metadata locally without GET /pulls/{n}",
    )
    chk.add_argument("--fetch-github", action="store_true", help="Fetch live PR merge state and checks from GitHub API")
    chk.add_argument("--publish", action="store_true", help="Publish native GitHub Check Run (zero PR comments)")
    chk.add_argument("--step-summary", type=Path, help="Append rendered summary to GITHUB_STEP_SUMMARY")
    chk.add_argument("--json-out", type=Path, help="Write structured result JSON to file")

    pub = sub.add_parser("resolve", help="Resolve PR base/head metadata for workflow_dispatch")
    pub.add_argument("--repo-slug", required=True)
    pub.add_argument("--pr", type=int, required=True)
    pub.add_argument("--github-output", type=Path, required=True)

    args = parser.parse_args(argv)
    if args.command == "resolve":
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
        pr_meta = _gh_api("GET", f"{api}/repos/{args.repo_slug}/pulls/{args.pr}", token)
        base = pr_meta.get("base") or {}
        head = pr_meta.get("head") or {}
        with args.github_output.open("a", encoding="utf-8") as fh:
            fh.write(f"pr={args.pr}\n")
            fh.write(f"base_ref={base.get('ref', 'feat-cmux-next')}\n")
            fh.write(f"base_sha={base.get('sha', '')}\n")
            fh.write(f"head_sha={head.get('sha', '')}\n")
            fh.write(f"draft={'true' if pr_meta.get('draft') else 'false'}\n")
        return 0

    if args.command == "check":
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        pr_meta: dict[str, Any] | None = None
        check_runs: list[dict[str, Any]] | None = None
        statuses: list[dict[str, Any]] | None = None
        comments_text: list[str] | None = None
        pr_title = args.pr_title
        pr_body = args.pr_body
        is_draft = args.draft

        infra_errors: list[str] = []
        event_path = args.event_path
        if event_path is None and os.environ.get("GITHUB_EVENT_PATH"):
            event_path = Path(os.environ["GITHUB_EVENT_PATH"])
        event_pr_meta = load_pr_meta_from_event(event_path, args.pr, args.head)
        if event_pr_meta is not None:
            pr_meta = event_pr_meta
            pr_title = pr_title or str(pr_meta.get("title") or "")
            pr_body = pr_body or str(pr_meta.get("body") or "")
            is_draft = is_draft or bool(pr_meta.get("draft", False))
            if args.pr is None and pr_meta.get("number") is not None:
                try:
                    args.pr = int(pr_meta["number"])
                except (TypeError, ValueError):
                    pass

        if args.fetch_github and not (args.pr and args.repo_slug and token):
            infra_errors.append("PR context: --fetch-github without a PR number, repo slug and token")
        rate_limited = False
        if args.fetch_github and args.pr and args.repo_slug and token:
            try:
                fetched_meta, check_runs, statuses, comments_text = fetch_github_pr_context(
                    args.repo_slug, args.pr, args.head, token, pr_meta=pr_meta,
                )
                pr_meta = fetched_meta
                pr_title = pr_title or str(pr_meta.get("title") or "")
                pr_body = pr_body or str(pr_meta.get("body") or "")
                is_draft = is_draft or bool(pr_meta.get("draft", False))
            except Exception as exc:  # noqa: BLE001
                if is_rate_limit_error(exc):
                    rate_limited = True
                if rate_limited and event_pr_meta is not None:
                    # The event payload already carries the PR's title, body, labels and head.
                    print(
                        f"::notice::agent-preflight: GitHub API rate-limited while fetching check context ({exc}); "
                        "continuing with local event metadata and parity checks",
                        file=sys.stderr,
                    )
                else:
                    # Without the PR's title, body and checks the verdict would be judged on blanks.
                    infra_errors.append(f"PR context: {exc}")
                    print(f"::error::agent-preflight: could not fetch GitHub PR context: {exc}", file=sys.stderr)

        result = run_preflight(
            repo=args.repo.resolve(),
            base=args.base,
            head=args.head,
            scripts_root=args.trusted_scripts_root.resolve() if args.trusted_scripts_root else None,
            pr_number=args.pr,
            base_ref=args.base_ref,
            pr_title=pr_title,
            pr_body=pr_body,
            is_draft=is_draft,
            pr_meta=pr_meta,
            check_runs=check_runs,
            statuses=statuses,
            comments_text=comments_text,
            infra_errors=infra_errors,
        )
        payload = render_check_run(result)

        if args.json_out:
            args.json_out.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")

        if args.step_summary:
            with args.step_summary.open("a", encoding="utf-8") as fh:
                fh.write(f"## {payload['output']['title']}\n\n{payload['output']['summary']}\n")

        if args.publish and args.repo_slug and token:
            if rate_limited:
                print(
                    "::notice::agent-preflight: check run publish skipped "
                    "(GitHub API rate limit exhausted); summary written to step summary"
                )
            else:
                ok, detail = publish_check_run(args.repo_slug, payload, token)
                if ok:
                    print(f"agent-preflight: published check run ({detail})")
                else:
                    print(f"::notice::agent-preflight: check run publish skipped ({detail}); summary written to step summary")

        print(json.dumps({"verdict": result["verdict"], "title": payload["output"]["title"], "next_action": result["next_action"]}))
        # Exit non-zero on NEEDS_FIX parity errors (1) and on INFRA (2), never on BLOCKED.
        if result["verdict"] == "INFRA":
            return 2
        parity_failed = any(c["status"] == "fail" for c in result["checks"])
        return 1 if parity_failed else 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
