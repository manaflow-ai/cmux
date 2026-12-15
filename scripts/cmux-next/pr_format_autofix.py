#!/usr/bin/env python3
"""Changed-files-only format autofix & Check-Run patch emitter, run on every pull request.

Formats ONLY the files changed by a pull request (BASE..HEAD) within strict allowlisted
source paths (`cmux-tui/**/*.rs`, `Native/OptChat/**/*.rs`, and `webviews/**/*.{ts,tsx,js,jsx,mjs,cjs,css,json}`),
never touches unrelated files, manifests, lockfiles, workflows, symlinks, or file modes, and
publishes a native GitHub Check Run (`pr-format-autofix`) with zero PR comment spam.

Usage:
  pr_format_autofix.py format --repo DIR --base SHA --head SHA --out-patch FILE --out-json FILE
  pr_format_autofix.py verify-patch --patch FILE --changed FILE
  pr_format_autofix.py publish --repo-slug OWNER/REPO --head-sha SHA --result-json FILE
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.request
from typing import Any

SCHEMA_VERSION = "pr-format-autofix/v1"
CHECK_RUN_NAME = "pr-format-autofix"
AUTOFIX_TRAILER = "Autofix-Format-Run:"

RUST_ROOTS = ("cmux-tui/", "Native/OptChat/")
WEBVIEWS_ROOT = "webviews/"
WEBVIEWS_EXTS = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".css", ".json")
FORBIDDEN_BASENAMES = frozenset({
    "Cargo.toml",
    "Cargo.lock",
    "package.json",
    "bun.lock",
    "bun.lockb",
    "package-lock.json",
    "yarn.lock",
    "pnpm-lock.yaml",
    "rust-toolchain.toml",
    "rust-toolchain",
})
FORBIDDEN_PREFIXES = (".github/", ".git/")
MAX_INLINE_PATCH_CHARS = 30000


def _run(
    argv: list[str],
    cwd: Path,
    timeout: float = 30.0,
    stdin_text: str | None = None,
) -> tuple[int, str, str]:
    try:
        proc = subprocess.run(
            argv,
            cwd=str(cwd),
            input=stdin_text,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except subprocess.TimeoutExpired:
        return 124, "", f"timed out after {timeout:.0f}s"
    except OSError as exc:
        return 127, "", str(exc)


def is_allowed_path(rel_path: str) -> bool:
    """Strictly allow only safe source files for mechanical formatting."""
    if not rel_path or rel_path.startswith("/") or ".." in Path(rel_path).parts:
        return False
    if rel_path.startswith(FORBIDDEN_PREFIXES):
        return False
    if "/node_modules/" in f"/{rel_path}" or "/vendor/" in f"/{rel_path}" or "/target/" in f"/{rel_path}":
        return False
    name = Path(rel_path).name
    if name in FORBIDDEN_BASENAMES or name.endswith(".lock") or ".generated." in name:
        return False
    if rel_path.startswith(RUST_ROOTS) and rel_path.endswith(".rs"):
        return True
    if rel_path.startswith(WEBVIEWS_ROOT) and rel_path.endswith(WEBVIEWS_EXTS):
        return True
    return False


def is_autofix_commit(commit_message: str) -> bool:
    return AUTOFIX_TRAILER in (commit_message or "")


def git_changed_files(repo: Path, base: str, head: str) -> list[str]:
    code, out, _ = _run(
        ["git", "-c", "core.hooksPath=/dev/null", "diff", "--name-only", "--diff-filter=ACMRT", f"{base}..{head}"],
        cwd=repo,
        timeout=20.0,
    )
    if code != 0:
        return []
    return [line.strip() for line in out.splitlines() if line.strip()]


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


def format_changed_files(
    *,
    repo: Path,
    base: str,
    head: str,
    pr_number: int | None = None,
    rustfmt_bin: str | None = None,
    webviews_fmt_cmd: list[str] | None = None,
) -> dict[str, Any]:
    """Format ONLY the PR's changed allowlisted files in place and return diff + metadata."""
    changed = git_changed_files(repo, base, head)
    allowed_changed = [
        p for p in changed
        if is_allowed_path(p) and (repo / p).is_file() and not (repo / p).is_symlink()
    ]
    rust_files = [p for p in allowed_changed if p.endswith(".rs")]
    web_files = [p for p in allowed_changed if p.startswith(WEBVIEWS_ROOT)]

    formatters_used: list[str] = []
    unavailable: list[str] = []
    skipped_files: list[str] = [p for p in changed if p not in allowed_changed]

    # 1. Rust formatting via stdin so rustfmt never traverses `mod` declarations into untouched files.
    if rust_files:
        rf = rustfmt_bin or shutil.which("rustfmt")
        if not rf:
            unavailable.append("rustfmt")
        else:
            formatters_used.append("rustfmt")
            with tempfile.NamedTemporaryFile("w", suffix=".toml", delete=False) as tmp:
                defaults_path = Path(tmp.name)
            try:
                for rel in rust_files:
                    target = repo / rel
                    original = target.read_text(encoding="utf-8", errors="replace")
                    edition = _find_rust_edition(repo, rel)
                    cfg = _find_rustfmt_config(repo, rel) or defaults_path
                    code, out, _ = _run(
                        [rf, "--edition", edition, "--config-path", str(cfg)],
                        cwd=Path("/"),
                        timeout=15.0,
                        stdin_text=original,
                    )
                    if code == 0 and out != original:
                        target.write_text(out, encoding="utf-8")
            finally:
                defaults_path.unlink(missing_ok=True)

    # 2. Webviews formatting strictly on the changed webviews file list.
    if web_files:
        if webviews_fmt_cmd is not None:
            cmd = list(webviews_fmt_cmd) + web_files
            cwd = repo
            fmt_label = Path(webviews_fmt_cmd[0]).name
        else:
            vp_bin = repo / "webviews" / "node_modules" / ".bin" / "vp"
            oxfmt_bin = repo / "webviews" / "node_modules" / ".bin" / "oxfmt"
            biome_bin = shutil.which("biome")
            if vp_bin.is_file():
                cmd = [str(vp_bin), "fmt"] + [p[len(WEBVIEWS_ROOT):] for p in web_files]
                cwd = repo / "webviews"
                fmt_label = "vp-fmt"
            elif oxfmt_bin.is_file():
                cmd = [str(oxfmt_bin)] + [p[len(WEBVIEWS_ROOT):] for p in web_files]
                cwd = repo / "webviews"
                fmt_label = "oxfmt"
            elif biome_bin and (repo / "biome.json").is_file():
                cmd = [biome_bin, "format", "--write"] + web_files
                cwd = repo
                fmt_label = "biome"
            else:
                cmd = []
                cwd = repo
                fmt_label = ""
        if not cmd:
            unavailable.append("webviews-fmt")
        else:
            formatters_used.append(fmt_label)
            _run(cmd, cwd=cwd, timeout=45.0)

    # Restore anything outside allowed_changed (defense in depth).
    _, dirty_out, _ = _run(
        ["git", "-c", "core.hooksPath=/dev/null", "diff", "--name-only"],
        cwd=repo,
        timeout=15.0,
    )
    allowed_set = set(allowed_changed)
    dirty_files = [line.strip() for line in dirty_out.splitlines() if line.strip()]
    stray = [p for p in dirty_files if p not in allowed_set]
    if stray:
        _run(["git", "-c", "core.hooksPath=/dev/null", "checkout", "--", *stray], cwd=repo, timeout=15.0)

    formatted_files = sorted(p for p in dirty_files if p in allowed_set)
    patch = ""
    if formatted_files:
        _, patch, _ = _run(
            ["git", "-c", "core.hooksPath=/dev/null", "diff", "--no-color", "--", *formatted_files],
            cwd=repo,
            timeout=20.0,
        )

    patch_sha256 = hashlib.sha256(patch.encode("utf-8")).hexdigest() if patch else ""
    if formatted_files:
        status = "patch_ready"
    elif unavailable and not formatters_used:
        status = "unavailable"
    else:
        status = "clean"

    return {
        "schema_version": SCHEMA_VERSION,
        "status": status,
        "pr": pr_number,
        "base_sha": base,
        "head_sha": head,
        "changed_files_count": len(changed),
        "eligible_files": allowed_changed,
        "formatted_files": formatted_files,
        "skipped_files_count": len(skipped_files),
        "formatters_used": formatters_used,
        "unavailable_formatters": unavailable,
        "has_patch": bool(patch),
        "patch_sha256": patch_sha256,
        "pushed_commit_sha": None,
        "patch": patch,
    }


def verify_patch(patch_text: str, changed_files: set[str]) -> tuple[bool, list[str], list[str]]:
    """Verify a unified diff strictly modifies only allowed, changed, non-mode-changed files."""
    errors: list[str] = []
    touched: list[str] = []
    if not patch_text.strip():
        return True, [], []

    cur_a: str | None = None
    cur_b: str | None = None
    for raw in patch_text.splitlines():
        if raw.startswith("diff --git "):
            parts = raw.split()
            if len(parts) >= 4:
                cur_a = parts[2][2:] if parts[2].startswith("a/") else parts[2]
                cur_b = parts[3][2:] if parts[3].startswith("b/") else parts[3]
                if cur_a != cur_b:
                    errors.append(f"rename not allowed: {cur_a} -> {cur_b}")
                if cur_b not in touched:
                    touched.append(cur_b)
        elif raw.startswith(("old mode ", "new mode ", "deleted file mode ", "new file mode ", "rename from ", "rename to ", "copy from ", "copy to ")):
            errors.append(f"forbidden git header in format patch: {raw}")
        elif raw.startswith("GIT binary patch"):
            errors.append("binary patch not allowed in format autofix")
        elif raw.startswith("index ") and " 120000" in raw:
            errors.append(f"symlink modification not allowed: {raw}")

    if not touched:
        errors.append("patch contained no valid 'diff --git' file headers")

    for path in touched:
        if not is_allowed_path(path):
            errors.append(f"path is not in format autofix allowlist: {path}")
        if path not in changed_files:
            errors.append(f"path was not changed by this PR: {path}")

    return (len(errors) == 0), errors, touched


def render_check_run(result: dict[str, Any]) -> dict[str, Any]:
    """Render native GitHub Check Run payload for pr-format-autofix (zero PR comment spam)."""
    status = result["status"]
    formatted = result.get("formatted_files") or []
    pushed_sha = result.get("pushed_commit_sha")
    pr_num = result.get("pr")

    if pushed_sha:
        conclusion = "success"
        title = f"FORMATTED — Pushed format commit {pushed_sha[:8]} ({len(formatted)} file(s))"
        headline = f"Formatted {len(formatted)} file(s) and pushed commit `{pushed_sha}` to the PR branch."
    elif status == "clean":
        conclusion = "success"
        title = "PASS — All changed files already formatted"
        headline = "All eligible changed files are already formatted."
    elif status == "patch_ready":
        conclusion = "neutral"
        title = f"PATCH_READY — {len(formatted)} changed file(s) need formatting"
        if pr_num:
            headline = (
                f"{len(formatted)} file(s) need formatting. A same-repository pull request gets a formatting "
                f"commit pushed for it; otherwise apply the unified patch below, or dispatch workflow "
                f"`pr-format-autofix.yml` with `pr={pr_num}` and `push=true`."
            )
        else:
            headline = f"{len(formatted)} file(s) need formatting. Apply the unified patch below."
    else:
        conclusion = "neutral"
        unavail = ", ".join(result.get("unavailable_formatters") or [])
        title = f"SKIPPED — Formatter unavailable ({unavail or 'none'})"
        headline = f"Required formatter(s) unavailable on runner: {unavail or 'none'}."

    compact = {k: v for k, v in result.items() if k != "patch"}
    summary_lines = [
        f"### {title}",
        "",
        headline,
        "",
        "```json",
        json.dumps(compact, indent=2),
        "```",
    ]
    output: dict[str, Any] = {
        "title": title[:255],
        "summary": "\n".join(summary_lines)[:65000],
    }
    patch = result.get("patch") or ""
    if patch and not pushed_sha:
        output["text"] = f"### Unified format patch (changed files only)\n\n```diff\n{patch[:MAX_INLINE_PATCH_CHARS]}\n```"

    return {
        "name": CHECK_RUN_NAME,
        "head_sha": pushed_sha or result["head_sha"],
        "status": "completed",
        "conclusion": conclusion,
        "output": output,
    }


def _gh_get(url: str, token: str, timeout: float = 20.0) -> Any:
    req = urllib.request.Request(
        url,
        method="GET",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-pr-format-autofix",
        },
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8", "replace") or "{}")


def publish_check_run(repo_slug: str, payload: dict[str, Any], token: str) -> tuple[bool, str]:
    api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
    req = urllib.request.Request(
        f"{api}/repos/{repo_slug}/check-runs",
        data=json.dumps(payload).encode("utf-8"),
        method="POST",
        headers={
            "Authorization": f"Bearer {token}",
            "Accept": "application/vnd.github+json",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "cmux-pr-format-autofix",
            "Content-Type": "application/json",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=20.0) as resp:
            body = json.loads(resp.read().decode("utf-8", "replace") or "{}")
            return True, str(body.get("html_url") or body.get("id") or "created")
    except urllib.error.HTTPError as exc:
        return False, f"HTTP {exc.code}: {exc.read().decode('utf-8', 'replace')[:300]}"
    except Exception as exc:  # noqa: BLE001
        return False, str(exc)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    fmt = sub.add_parser("format", help="Format only PR-changed allowlisted files and emit patch + JSON")
    fmt.add_argument("--repo", type=Path, default=Path.cwd())
    fmt.add_argument("--base", required=True)
    fmt.add_argument("--head", required=True)
    fmt.add_argument("--pr", type=int)
    fmt.add_argument("--out-patch", type=Path, required=True)
    fmt.add_argument("--out-json", type=Path, required=True)
    fmt.add_argument("--out-changed", type=Path, help="Optional file to write PR changed paths")
    fmt.add_argument("--step-summary", type=Path)
    fmt.add_argument("--publish", action="store_true")
    fmt.add_argument("--repo-slug", default=os.environ.get("GITHUB_REPOSITORY", ""))

    vp = sub.add_parser("verify-patch", help="Verify a format patch only edits allowed PR-changed files")
    vp.add_argument("--patch", type=Path, required=True)
    vp.add_argument("--changed", type=Path, required=True)

    pub = sub.add_parser("publish", help="Publish a Check Run from an existing result JSON")
    pub.add_argument("--repo-slug", required=True)
    pub.add_argument("--result-json", type=Path, required=True)
    pub.add_argument("--pushed-sha", default="")
    pub.add_argument("--step-summary", type=Path)

    res_p = sub.add_parser("resolve", help="Resolve PR base/head metadata for workflow_dispatch")
    res_p.add_argument("--repo-slug", required=True)
    res_p.add_argument("--pr", type=int, required=True)
    res_p.add_argument("--github-output", type=Path, required=True)

    lf_p = sub.add_parser("list-pr-files", help="Fetch PR changed filenames from GitHub API")
    lf_p.add_argument("--repo-slug", required=True)
    lf_p.add_argument("--pr", type=int, required=True)
    lf_p.add_argument("--out", type=Path, required=True)

    args = parser.parse_args(argv)
    if args.command == "resolve":
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
        pr_meta = _gh_get(f"{api}/repos/{args.repo_slug}/pulls/{args.pr}", token)
        base = pr_meta.get("base") or {}
        head = pr_meta.get("head") or {}
        head_repo = ((head.get("repo") or {}).get("full_name")) or ""
        state = str(pr_meta.get("state") or "")
        with args.github_output.open("a", encoding="utf-8") as fh:
            fh.write(f"pr={args.pr}\n")
            if state != "open":
                fh.write("already_autofix=true\n")
            else:
                fh.write(f"base_ref={base.get('ref', 'feat-cmux-next')}\n")
                fh.write(f"base_sha={base.get('sha', '')}\n")
                fh.write(f"head_ref={head.get('ref', '')}\n")
                fh.write(f"head_sha={head.get('sha', '')}\n")
                fh.write(f"same_repo={'true' if head_repo == args.repo_slug else 'false'}\n")
                fh.write("already_autofix=false\n")
        return 0

    if args.command == "list-pr-files":
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        api = os.environ.get("GITHUB_API_URL", "https://api.github.com").rstrip("/")
        names: list[str] = []
        page = 1
        while page <= 30:
            batch = _gh_get(f"{api}/repos/{args.repo_slug}/pulls/{args.pr}/files?per_page=100&page={page}", token)
            if not isinstance(batch, list) or not batch:
                break
            for item in batch:
                fn = item.get("filename") if isinstance(item, dict) else None
                if fn:
                    names.append(str(fn))
            if len(batch) < 100:
                break
            page += 1
        args.out.write_text("".join(f"{n}\n" for n in names), encoding="utf-8")
        return 0

    if args.command == "format":
        repo = args.repo.resolve()
        if args.out_changed:
            changed = git_changed_files(repo, args.base, args.head)
            args.out_changed.write_text("".join(f"{p}\n" for p in changed), encoding="utf-8")
        result = format_changed_files(repo=repo, base=args.base, head=args.head, pr_number=args.pr)
        args.out_patch.write_text(result["patch"], encoding="utf-8")
        args.out_json.write_text(json.dumps(result, indent=2) + "\n", encoding="utf-8")
        payload = render_check_run(result)
        if args.step_summary:
            with args.step_summary.open("a", encoding="utf-8") as fh:
                fh.write(f"## {payload['output']['title']}\n\n{payload['output']['summary']}\n")
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        if args.publish and args.repo_slug and token:
            ok, detail = publish_check_run(args.repo_slug, payload, token)
            if ok:
                print(f"pr-format-autofix: published check run ({detail})")
            else:
                print(f"::notice::pr-format-autofix: check run publish skipped ({detail})")
        print(json.dumps({"status": result["status"], "formatted_files": result["formatted_files"], "has_patch": result["has_patch"]}))
        return 0

    if args.command == "verify-patch":
        patch_text = args.patch.read_text(encoding="utf-8")
        changed_set = {line.strip() for line in args.changed.read_text(encoding="utf-8").splitlines() if line.strip()}
        ok, errors, touched = verify_patch(patch_text, changed_set)
        if not ok:
            for err in errors:
                print(f"verify-patch: refused: {err}", file=sys.stderr)
            return 1
        print(f"verify-patch: ok ({len(touched)} file(s))")
        return 0

    if args.command == "publish":
        result = json.loads(args.result_json.read_text(encoding="utf-8"))
        if args.pushed_sha:
            result["pushed_commit_sha"] = args.pushed_sha
            result["status"] = "formatted"
        payload = render_check_run(result)
        if args.step_summary:
            with args.step_summary.open("a", encoding="utf-8") as fh:
                fh.write(f"## {payload['output']['title']}\n\n{payload['output']['summary']}\n")
        token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
        if token:
            ok, detail = publish_check_run(args.repo_slug, payload, token)
            if ok:
                print(f"pr-format-autofix: published check run ({detail})")
            else:
                print(f"::notice::pr-format-autofix: check run publish skipped ({detail})")
        return 0
    return 2


if __name__ == "__main__":
    sys.exit(main())
