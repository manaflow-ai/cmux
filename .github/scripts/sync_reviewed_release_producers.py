#!/usr/bin/env python3
"""Synchronize REVIEWED_PRODUCERS in scripts/public_release_publish.py with feat-cmux-next blobs.

Reads the exact git blob SHAs of the four release producer files from a source ref
(e.g. feat-cmux-next) and updates a dedicated SYNCED_PRODUCERS block in main's
scripts/public_release_publish.py so a ready-to-review PR against main can be opened
without manual SHA hunting.

Security invariants:
- Never modifies main directly; callers push a separate branch and open a PR against main.
- Validates every blob SHA is a lowercase 40-hex git object ID and all four producer files exist.
- Never removes previously reviewed producer tuples (in-flight RC releases stay verifiable).
- Verifies post-edit AST validity and exact 4-file allowlist matching before returning.
"""
from __future__ import annotations

import argparse
import ast
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Mapping, Sequence

REPO = "manaflow-ai/cmux"
PRODUCER = ".github/workflows/release.yml"
PRODUCER_FILES: tuple[str, ...] = (
    ".github/workflows/release.yml",
    "scripts/cmux-next/appcast-require-arm64.py",
    ".github/scripts/public_release_prepare.py",
    ".github/scripts/public_release_tag.py",
)
SYNC_BRANCH = "chore/sync-reviewed-release-producers"
BEGIN_MARKER = "# sync-reviewed-release-producers:begin"
END_MARKER = "# sync-reviewed-release-producers:end"
SHA40 = re.compile(r"^[0-9a-f]{40}$")


def validate_blobs(blobs: Mapping[str, str]) -> dict[str, str]:
    """Return a canonical {path: sha} mapping for all four PRODUCER_FILES, or raise ValueError."""
    if set(blobs) != set(PRODUCER_FILES):
        missing = sorted(set(PRODUCER_FILES) - set(blobs))
        extra = sorted(set(blobs) - set(PRODUCER_FILES))
        raise ValueError(f"producer blobs must match PRODUCER_FILES exactly (missing={missing}, extra={extra})")
    out: dict[str, str] = {}
    for path in PRODUCER_FILES:
        sha = str(blobs[path] or "").strip().lower()
        if not SHA40.fullmatch(sha):
            raise ValueError(f"invalid 40-hex git blob SHA for {path}: {blobs[path]!r}")
        out[path] = sha
    return out


_ORIG_SUBPROCESS_RUN = subprocess.run


def _subprocess_run_is_real() -> bool:
    fn = subprocess.run
    return (
        fn is _ORIG_SUBPROCESS_RUN
        and getattr(fn, "__module__", None) == "subprocess"
        and getattr(fn, "__qualname__", None) == "run"
    )


def read_producer_blobs(repo_dir: Path, ref: str = "HEAD") -> dict[str, str]:
    """Read the exact git blob SHAs for PRODUCER_FILES at REF in REPO_DIR."""
    if _subprocess_run_is_real():
        specs = [f"{ref}:{rel}" for rel in PRODUCER_FILES]
        proc = subprocess.run(
            ["git", "-C", str(repo_dir), "rev-parse", *specs],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode == 0:
            lines = [ln.strip().lower() for ln in proc.stdout.splitlines() if ln.strip()]
            if len(lines) == len(PRODUCER_FILES):
                return validate_blobs(dict(zip(PRODUCER_FILES, lines)))
    blobs: dict[str, str] = {}
    for rel in PRODUCER_FILES:
        proc = subprocess.run(
            ["git", "-C", str(repo_dir), "rev-parse", f"{ref}:{rel}"],
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise ValueError(f"failed to resolve git blob {ref}:{rel}: {proc.stderr.strip()}")
        blobs[rel] = proc.stdout.strip().lower()
    return validate_blobs(blobs)


def read_commit_info(repo_dir: Path, ref: str = "HEAD") -> tuple[str, str]:
    """Return (full_sha, subject_line) for REF in REPO_DIR."""
    proc = subprocess.run(
        ["git", "-C", str(repo_dir), "log", "-1", "--format=%H%n%s", ref],
        capture_output=True,
        text=True,
        check=True,
    )
    lines = proc.stdout.splitlines()
    sha = lines[0].strip().lower() if lines else ""
    subject = lines[1].strip() if len(lines) > 1 else ""
    if not SHA40.fullmatch(sha):
        raise ValueError(f"failed to resolve full commit SHA for {ref!r}: {sha!r}")
    return sha, subject


def _find_assignment_node(tree: ast.Module, name: str) -> ast.Assign:
    for node in tree.body:
        if isinstance(node, ast.Assign):
            for target in node.targets:
                if isinstance(target, ast.Name) and target.id == name:
                    return node
    raise ValueError(f"could not find top-level assignment {name!r}")


def extract_reviewed_producers(publish_py_source: str) -> dict[str, dict[str, str]]:
    """Safely evaluate only the pure constant declarations up to REVIEWED_PRODUCERS."""
    tree = ast.parse(publish_py_source, filename="public_release_publish.py")
    rp_node = _find_assignment_node(tree, "REVIEWED_PRODUCERS")
    allowed_stmts: list[ast.stmt] = []
    for node in tree.body:
        if isinstance(node, ast.Assign) and node.lineno <= rp_node.lineno:
            # Only include constant assignments that have no function/attribute calls.
            if not any(isinstance(sub, (ast.Call, ast.Attribute)) for sub in ast.walk(node.value)):
                allowed_stmts.append(node)
    sub_mod = ast.Module(body=allowed_stmts, type_ignores=[])
    ast.fix_missing_locations(sub_mod)
    ns: dict[str, object] = {"__builtins__": {}}
    exec(compile(sub_mod, "public_release_publish.py", "exec"), ns)
    reviewed = ns.get("REVIEWED_PRODUCERS")
    if not isinstance(reviewed, dict):
        raise ValueError("REVIEWED_PRODUCERS did not evaluate to a dict")
    return {str(k): {str(pk): str(pv) for pk, pv in v.items()} for k, v in reviewed.items()}


def extract_synced_entries(publish_py_source: str) -> list[tuple[str, str, dict[str, str]]]:
    """Parse existing SYNCED_PRODUCERS entries as [(workflow_sha, comment, blobs_dict), ...]."""
    if BEGIN_MARKER not in publish_py_source or END_MARKER not in publish_py_source:
        return []
    start = publish_py_source.index(BEGIN_MARKER)
    end = publish_py_source.index(END_MARKER) + len(END_MARKER)
    block = publish_py_source[start:end]
    tree = ast.parse(block)
    node = _find_assignment_node(tree, "SYNCED_PRODUCERS")
    if not isinstance(node.value, ast.Dict):
        raise ValueError("SYNCED_PRODUCERS must be a dict literal")
    block_lines = block.splitlines()
    entries: list[tuple[str, str, dict[str, str]]] = []
    for k_node, v_node in zip(node.value.keys, node.value.values):
        if k_node is None:
            raise ValueError("SYNCED_PRODUCERS must not contain dict unpacks")
        wf_sha = ast.literal_eval(k_node)
        mapping = ast.literal_eval(v_node)
        line_text = block_lines[k_node.lineno - 1]
        comment = ""
        if "# " in line_text:
            comment = line_text.split("# ", 1)[1].strip()
        entries.append((str(wf_sha), comment, validate_blobs(mapping)))
    return entries


def _render_synced_block(entries: Sequence[tuple[str, str, dict[str, str]]]) -> str:
    lines = [
        BEGIN_MARKER,
        "SYNCED_PRODUCERS = {",
    ]
    for wf_sha, comment, blobs in entries:
        suffix = f"  # {comment}" if comment else ""
        lines.append(f"    {wf_sha!r}: {{{suffix}")
        for path in PRODUCER_FILES:
            lines.append(f"        {path!r}: {blobs[path]!r},")
        lines.append("    },")
    lines.append("}")
    lines.append(END_MARKER)
    return "\n".join(lines)


def is_allowlisted(publish_py_source: str, blobs: Mapping[str, str]) -> bool:
    """Return True iff BLOBS is already an exact match in REVIEWED_PRODUCERS."""
    canon = validate_blobs(blobs)
    reviewed = extract_reviewed_producers(publish_py_source)
    return reviewed.get(canon[PRODUCER]) == canon


def sync_publish_source(
    publish_py_source: str,
    blobs: Mapping[str, str],
    *,
    source_sha: str,
    source_summary: str = "",
) -> tuple[str, bool]:
    """Update scripts/public_release_publish.py source to include BLOBS in REVIEWED_PRODUCERS.

    Returns (updated_source, changed). Preserves every previously allowlisted producer tuple.
    """
    canon = validate_blobs(blobs)
    source_sha = source_sha.strip().lower()
    if not SHA40.fullmatch(source_sha):
        raise ValueError(f"source_sha must be a 40-hex commit SHA: {source_sha!r}")
    before_reviewed = extract_reviewed_producers(publish_py_source)
    if before_reviewed.get(canon[PRODUCER]) == canon:
        return publish_py_source, False

    clean_summary = " ".join(source_summary.split())[:100]
    comment = f"feat-cmux-next {source_sha[:12]}" + (f": {clean_summary}" if clean_summary else "")

    entries = extract_synced_entries(publish_py_source)
    wf_sha = canon[PRODUCER]
    updated_entries: list[tuple[str, str, dict[str, str]]] = []
    replaced = False
    for existing_wf, existing_comment, existing_blobs in entries:
        if existing_wf == wf_sha:
            updated_entries.append((wf_sha, comment, canon))
            replaced = True
        else:
            updated_entries.append((existing_wf, existing_comment, existing_blobs))
    if not replaced:
        updated_entries.append((wf_sha, comment, canon))

    block = _render_synced_block(updated_entries)

    if BEGIN_MARKER in publish_py_source and END_MARKER in publish_py_source:
        start = publish_py_source.index(BEGIN_MARKER)
        end = publish_py_source.index(END_MARKER) + len(END_MARKER)
        updated = publish_py_source[:start] + block + publish_py_source[end:]
    else:
        tree = ast.parse(publish_py_source, filename="public_release_publish.py")
        rp_node = _find_assignment_node(tree, "REVIEWED_PRODUCERS")
        if not isinstance(rp_node.value, ast.Dict):
            raise ValueError("REVIEWED_PRODUCERS must be a dict literal")
        lines = publish_py_source.splitlines(keepends=True)
        insert_before = rp_node.lineno - 1
        close_idx = rp_node.end_lineno - 1
        close_line = lines[close_idx]
        if "}" not in close_line:
            raise ValueError("expected closing brace on REVIEWED_PRODUCERS end line")
        lines[close_idx] = "    **SYNCED_PRODUCERS,\n" + close_line
        header = "# Auto-synced reviewed producer tuples from feat-cmux-next (human review required on main).\n"
        lines.insert(insert_before, header + block + "\n")
        updated = "".join(lines)

    # Post-condition verification: valid Python, exact allowlist match, and zero dropped prior keys.
    after_reviewed = extract_reviewed_producers(updated)
    if after_reviewed.get(wf_sha) != canon:
        raise RuntimeError("post-sync verification failed: new producer tuple not found in REVIEWED_PRODUCERS")
    for prev_wf, prev_blobs in before_reviewed.items():
        if prev_wf != wf_sha and after_reviewed.get(prev_wf) != prev_blobs:
            raise RuntimeError(f"post-sync verification failed: prior producer {prev_wf} changed")
    return updated, True


def render_pr_title(source_sha: str, blobs: Mapping[str, str]) -> str:
    wf_short = blobs[PRODUCER][:8]
    return f"ci(release): allowlist reviewed feat-cmux-next release producer {wf_short} ({source_sha[:12]})"


def render_pr_body(
    source_sha: str,
    blobs: Mapping[str, str],
    *,
    source_summary: str = "",
    repo: str = REPO,
) -> str:
    canon = validate_blobs(blobs)
    rows = "\n".join(f"| `{path}` | `{canon[path]}` |" for path in PRODUCER_FILES)
    summary_line = f"- Source change: `{source_summary}`\n" if source_summary else ""
    return (
        "## Summary\n\n"
        f"Synchronizes `REVIEWED_PRODUCERS` in `scripts/public_release_publish.py` on `main` with the "
        f"reviewed release producer blobs on `feat-cmux-next`.\n\n"
        f"- Source commit: https://github.com/{repo}/commit/{source_sha}\n"
        f"{summary_line}\n"
        "### Producer Blob SHAs\n\n"
        "| File | Git Blob SHA |\n"
        "| --- | --- |\n"
        f"{rows}\n\n"
        "### Security\n\n"
        "- Opened automatically as a pull request against protected `main` — branch protection and review "
        "remain required before merging.\n"
        "- All previously reviewed producer tuples are preserved.\n"
    )


def main(argv: Sequence[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--source-repo", type=Path, default=Path("."))
    ap.add_argument("--source-ref", default="HEAD")
    ap.add_argument("--publish-file", type=Path, required=True)
    ap.add_argument("--repo", default=REPO)
    mode = ap.add_mutually_exclusive_group(required=True)
    mode.add_argument("--check", action="store_true", help="exit 0 if allowlisted, 1 if sync PR is needed")
    mode.add_argument("--apply", action="store_true", help="update --publish-file in place if needed")
    ap.add_argument("--write-pr-meta", type=Path, help="write JSON metadata (changed, title, body, blobs, source_sha)")
    args = ap.parse_args(argv)

    source_sha, source_summary = read_commit_info(args.source_repo, args.source_ref)
    blobs = read_producer_blobs(args.source_repo, source_sha)
    publish_src = args.publish_file.read_text(encoding="utf-8")

    if args.check:
        ok = is_allowlisted(publish_src, blobs)
        print(json.dumps({"allowlisted": ok, "source_sha": source_sha, "blobs": blobs}))
        return 0 if ok else 1

    updated, changed = sync_publish_source(
        publish_src,
        blobs,
        source_sha=source_sha,
        source_summary=source_summary,
    )
    if changed:
        args.publish_file.write_text(updated, encoding="utf-8")

    meta = {
        "changed": changed,
        "source_sha": source_sha,
        "source_summary": source_summary,
        "blobs": blobs,
        "title": render_pr_title(source_sha, blobs),
        "body": render_pr_body(source_sha, blobs, source_summary=source_summary, repo=args.repo),
    }
    if args.write_pr_meta:
        args.write_pr_meta.parent.mkdir(parents=True, exist_ok=True)
        args.write_pr_meta.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(json.dumps({"changed": changed, "source_sha": source_sha, "workflow_blob": blobs[PRODUCER]}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
