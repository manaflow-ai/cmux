#!/usr/bin/env python3
"""Cross-branch producer-SHA seam drift detector for public releases.

Protected `main:scripts/public_release_publish.py` verifies the exact git blob SHAs of
`.github/workflows/release.yml` and its paired helper scripts before publishing any
prepared release. If a PR on `feat-cmux-next` (or an `rc/*` branch) modifies
`.github/workflows/release.yml` without updating the reviewed producer table on `main`,
`publish-prepared-release.yml` rejects the run with `ValueError: unreviewed producer`
only AFTER a full macOS prepare run has finished.

This tool statically inspects `scripts/public_release_publish.py` via Python AST (never
executing untrusted code), extracts all reviewed producer blob maps (`BLOBS`, `TAG_ROUTE`,
`REVIEWED_PRODUCERS`, or any top-level dict/sequence of producer blob mappings), compares
them against the target tree's actual git blob SHAs, and reports exact per-file drift and
the exact copy-paste entry needed on `main`.
"""
from __future__ import annotations

import argparse
import ast
from dataclasses import asdict, dataclass, field
import hashlib
import json
from pathlib import Path
import re
import subprocess
import sys
from typing import Any, Mapping, Sequence

SCHEMA_VERSION = "cmux-release-producer-seam/v1"
PRODUCER_WORKFLOW = ".github/workflows/release.yml"
DEFAULT_TRACKED_FILES: tuple[str, ...] = (
    PRODUCER_WORKFLOW,
    "scripts/cmux-next/appcast-require-arm64.py",
    ".github/scripts/public_release_prepare.py",
    ".github/scripts/public_release_tag.py",
)
BLOB_SHA_RE = re.compile(r"^[0-9a-f]{40}$")


@dataclass
class ProducerRoute:
    name: str
    blobs: dict[str, str]


@dataclass
class ProducerSeamReport:
    schema: str
    status: str  # PASS | WARN | FAIL
    in_sync: bool
    matched_route: str | None
    producer_touched_in_diff: bool
    actual_blobs: dict[str, str]
    reviewed_routes: list[dict[str, Any]]
    drifted_files: list[dict[str, Any]]
    summary: str
    fix_hint: str
    exit_code: int

    def to_dict(self) -> dict[str, Any]:
        return asdict(self)


def git_blob_sha_bytes(data: bytes) -> str:
    """Compute the exact git blob SHA-1 for raw file bytes without spawning git."""
    header = f"blob {len(data)}\0".encode("ascii")
    return hashlib.sha1(header + data).hexdigest()


def git_blob_sha_file(path: Path) -> str:
    return git_blob_sha_bytes(path.read_bytes())


def _eval_ast_expr(node: ast.AST, env: Mapping[str, Any]) -> Any:
    """Safely evaluate literal/dict-unpack/name expressions used in producer tables."""
    if isinstance(node, ast.Constant):
        return node.value
    if isinstance(node, ast.Name):
        if node.id in env:
            return env[node.id]
        raise KeyError(node.id)
    if isinstance(node, ast.Dict):
        out: dict[Any, Any] = {}
        for k_node, v_node in zip(node.keys, node.values):
            if k_node is None:
                unpacked = _eval_ast_expr(v_node, env)
                if not isinstance(unpacked, Mapping):
                    raise TypeError("dict unpack target is not a mapping")
                out.update(unpacked)
            else:
                key = _eval_ast_expr(k_node, env)
                val = _eval_ast_expr(v_node, env)
                out[key] = val
        return out
    if isinstance(node, (ast.List, ast.Tuple)):
        return [_eval_ast_expr(el, env) for el in node.elts]
    if isinstance(node, ast.Subscript):
        container = _eval_ast_expr(node.value, env)
        index = _eval_ast_expr(node.slice, env)
        return container[index]
    if isinstance(node, ast.DictComp) and len(node.generators) == 1:
        gen = node.generators[0]
        if isinstance(gen.target, ast.Name) and not gen.ifs:
            iterable = _eval_ast_expr(gen.iter, env)
            if isinstance(iterable, (list, tuple)):
                out: dict[Any, Any] = {}
                for item in iterable:
                    local_env = dict(env)
                    local_env[gen.target.id] = item
                    k = _eval_ast_expr(node.key, local_env)
                    v = _eval_ast_expr(node.value, local_env)
                    out[k] = v
                return out
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        left = _eval_ast_expr(node.left, env)
        right = _eval_ast_expr(node.right, env)
        if isinstance(left, str) and isinstance(right, str):
            return left + right
    raise TypeError(f"unsupported AST expression: {type(node).__name__}")


def _is_blob_map(obj: Any) -> bool:
    if not isinstance(obj, Mapping) or PRODUCER_WORKFLOW not in obj:
        return False
    return all(
        isinstance(k, str) and isinstance(v, str) and bool(BLOB_SHA_RE.fullmatch(v))
        for k, v in obj.items()
    )


def parse_reviewed_producers(publisher_source: str) -> list[ProducerRoute]:
    """Extract all reviewed producer blob maps from `public_release_publish.py` source."""
    tree = ast.parse(publisher_source)
    env: dict[str, Any] = {}
    routes: list[ProducerRoute] = []
    seen_frozen: set[tuple[tuple[str, str], ...]] = set()

    def register(name: str, candidate: Mapping[str, str]) -> None:
        normalized = {str(k): str(v) for k, v in candidate.items()}
        frozen = tuple(sorted(normalized.items()))
        if frozen not in seen_frozen:
            seen_frozen.add(frozen)
            routes.append(ProducerRoute(name=name, blobs=normalized))

    for stmt in tree.body:
        target_name: str | None = None
        value_node: ast.AST | None = None
        if isinstance(stmt, ast.Assign) and len(stmt.targets) == 1 and isinstance(stmt.targets[0], ast.Name):
            target_name = stmt.targets[0].id
            value_node = stmt.value
        elif isinstance(stmt, ast.AnnAssign) and isinstance(stmt.target, ast.Name) and stmt.value is not None:
            target_name = stmt.target.id
            value_node = stmt.value
        if not target_name or value_node is None:
            continue
        try:
            evaluated = _eval_ast_expr(value_node, env)
        except (KeyError, TypeError):
            continue
        env[target_name] = evaluated

        if _is_blob_map(evaluated):
            register(target_name, evaluated)
        elif isinstance(evaluated, Mapping):
            # Support maps like REVIEWED_PRODUCERS = {"<workflow-sha>": {PRODUCER: ..., ...}}
            for sub_key, sub_val in evaluated.items():
                if _is_blob_map(sub_val):
                    register(f"{target_name}[{str(sub_key)[:10]}]", sub_val)
        elif isinstance(evaluated, list):
            for idx, item in enumerate(evaluated):
                if _is_blob_map(item):
                    register(f"{target_name}[{idx}]", item)

    return routes


def verify_producer_blobs(
    actual_blobs: Mapping[str, str],
    reviewed_routes: Sequence[ProducerRoute],
) -> ProducerRoute:
    """Enforce the exact `public_release_publish.py` reviewed-producer invariant.

    Raises `ValueError("unreviewed producer")` unless EVERY file required by a reviewed
    route matches its exact pinned git blob SHA.
    """
    workflow_sha = actual_blobs.get(PRODUCER_WORKFLOW)
    if not workflow_sha or not BLOB_SHA_RE.fullmatch(workflow_sha):
        raise ValueError("unreviewed producer")
    for route in reviewed_routes:
        if route.blobs.get(PRODUCER_WORKFLOW) != workflow_sha:
            continue
        if all(actual_blobs.get(path) == expected for path, expected in route.blobs.items()):
            return route
    raise ValueError("unreviewed producer")


def read_publisher_from_git(repo_root: Path, ref: str, rel_path: str = "scripts/public_release_publish.py") -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "show", f"{ref}:{rel_path}"],
        capture_output=True,
        text=True,
        timeout=30,
        check=False,
    )
    if proc.returncode != 0:
        raise FileNotFoundError(
            f"could not read {ref}:{rel_path} from git ({proc.stderr.strip() or proc.returncode})"
        )
    return proc.stdout


def collect_working_tree_blobs(repo_root: Path, tracked_files: Sequence[str]) -> dict[str, str]:
    blobs: dict[str, str] = {}
    for rel in tracked_files:
        full = repo_root / rel
        if full.is_file():
            blobs[rel] = git_blob_sha_file(full)
    return blobs


def collect_git_ref_blobs(repo_root: Path, ref: str, tracked_files: Sequence[str]) -> dict[str, str]:
    blobs: dict[str, str] = {}
    for rel in tracked_files:
        proc = subprocess.run(
            ["git", "-C", str(repo_root), "rev-parse", "--verify", f"{ref}:{rel}"],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        sha = proc.stdout.strip()
        if proc.returncode == 0 and BLOB_SHA_RE.fullmatch(sha):
            blobs[rel] = sha
    return blobs


def evaluate_producer_seam(
    *,
    actual_blobs: Mapping[str, str],
    reviewed_routes: Sequence[ProducerRoute],
    changed_files: Sequence[str] = (),
    strict: bool = False,
) -> ProducerSeamReport:
    if not reviewed_routes:
        return ProducerSeamReport(
            schema=SCHEMA_VERSION,
            status="FAIL",
            in_sync=False,
            matched_route=None,
            producer_touched_in_diff=False,
            actual_blobs=dict(actual_blobs),
            reviewed_routes=[],
            drifted_files=[],
            summary="no reviewed producer routes could be parsed from scripts/public_release_publish.py",
            fix_hint="Check scripts/public_release_publish.py on main for BLOBS / TAG_ROUTE / REVIEWED_PRODUCERS.",
            exit_code=2,
        )

    all_tracked: set[str] = set(DEFAULT_TRACKED_FILES)
    for route in reviewed_routes:
        all_tracked.update(route.blobs.keys())

    normalized_changed = {p.strip().removeprefix("./") for p in changed_files if p.strip()}
    producer_touched = bool(normalized_changed & all_tracked)

    matched: ProducerRoute | None = None
    try:
        matched = verify_producer_blobs(actual_blobs, reviewed_routes)
    except ValueError:
        matched = None

    if matched is not None:
        return ProducerSeamReport(
            schema=SCHEMA_VERSION,
            status="PASS",
            in_sync=True,
            matched_route=matched.name,
            producer_touched_in_diff=producer_touched,
            actual_blobs=dict(actual_blobs),
            reviewed_routes=[{"name": r.name, "blobs": r.blobs} for r in reviewed_routes],
            drifted_files=[],
            summary=f"producer blob set matches reviewed route {matched.name!r}",
            fix_hint="",
            exit_code=0,
        )

    # Find the closest reviewed route to report per-file drift clearly.
    best_route = max(
        reviewed_routes,
        key=lambda r: sum(1 for k, v in r.blobs.items() if actual_blobs.get(k) == v),
    )
    drifted: list[dict[str, Any]] = []
    for path in sorted(set(best_route.blobs) | set(actual_blobs)):
        actual = actual_blobs.get(path, "<missing>")
        reviewed_values = sorted({r.blobs[path] for r in reviewed_routes if path in r.blobs})
        if actual not in reviewed_values:
            drifted.append(
                {
                    "path": path,
                    "actual_blob": actual,
                    "reviewed_blobs": reviewed_values,
                }
            )

    drifted_paths = ", ".join(d["path"] for d in drifted) or PRODUCER_WORKFLOW
    should_fail = strict or producer_touched
    status = "FAIL" if should_fail else "WARN"
    exit_code = 2 if should_fail else 0

    fix_lines = [
        "Update scripts/public_release_publish.py on main to add the reviewed producer blobs:",
    ]
    for path in sorted(actual_blobs):
        fix_lines.append(f'  "{path}": "{actual_blobs[path]}",')

    return ProducerSeamReport(
        schema=SCHEMA_VERSION,
        status=status,
        in_sync=False,
        matched_route=None,
        producer_touched_in_diff=producer_touched,
        actual_blobs=dict(actual_blobs),
        reviewed_routes=[{"name": r.name, "blobs": r.blobs} for r in reviewed_routes],
        drifted_files=drifted,
        summary=(
            f"unreviewed producer drift on {drifted_paths}; "
            "publish-prepared-release on main will raise ValueError('unreviewed producer') until main is updated"
        ),
        fix_hint="\n".join(fix_lines),
        exit_code=exit_code,
    )


def format_report(report: ProducerSeamReport) -> str:
    lines = [
        f"PRODUCER SEAM [{report.status}] in_sync={report.in_sync} "
        f"matched={report.matched_route or 'none'} producer_touched={report.producer_touched_in_diff}"
    ]
    lines.append(f"  summary: {report.summary}")
    for entry in report.drifted_files:
        lines.append(
            f"  drift: {entry['path']} actual={entry['actual_blob'][:12]} "
            f"reviewed={[v[:12] for v in entry['reviewed_blobs']]}"
        )
    if report.fix_hint:
        lines.append("  " + report.fix_hint.replace("\n", "\n  "))
    return "\n".join(lines)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument(
        "--main-ref",
        default="origin/main",
        help="Git ref holding scripts/public_release_publish.py (default: origin/main)",
    )
    parser.add_argument(
        "--publisher-file",
        type=Path,
        help="Read scripts/public_release_publish.py from this local path instead of git",
    )
    parser.add_argument(
        "--target-ref",
        help="Inspect producer blobs at this git ref instead of the working tree",
    )
    parser.add_argument(
        "--changed-files",
        nargs="*",
        default=(),
        help="Changed file paths in the current PR; drift fails closed if any producer file is listed",
    )
    parser.add_argument(
        "--strict",
        action="store_true",
        help="Fail closed (exit 2) on any producer-SHA drift even if --changed-files is empty",
    )
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    try:
        if args.publisher_file:
            publisher_source = args.publisher_file.read_text(encoding="utf-8")
        else:
            publisher_source = read_publisher_from_git(args.repo_root, args.main_ref)
    except (OSError, FileNotFoundError) as exc:
        print(f"check_release_producer_seam error: {exc}", file=sys.stderr)
        return 64

    reviewed_routes = parse_reviewed_producers(publisher_source)
    tracked = sorted({*DEFAULT_TRACKED_FILES, *(p for r in reviewed_routes for p in r.blobs)})
    if args.target_ref:
        actual_blobs = collect_git_ref_blobs(args.repo_root, args.target_ref, tracked)
    else:
        actual_blobs = collect_working_tree_blobs(args.repo_root, tracked)

    report = evaluate_producer_seam(
        actual_blobs=actual_blobs,
        reviewed_routes=reviewed_routes,
        changed_files=args.changed_files,
        strict=args.strict,
    )
    if args.as_json:
        print(json.dumps(report.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_report(report))
    return report.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
