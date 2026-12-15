#!/usr/bin/env python3
"""cmux-doctor: fast, multi-pack performance & reliability analyzer for cmux."""
from __future__ import annotations

import argparse
import json
import pathlib
import sys

SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from engine import DoctorReport, SEVERITY_RANK, run_doctor  # noqa: E402
from packs import BUILTIN_PACKS, load_external_packs, resolve_packs  # noqa: E402


def default_repo_root() -> pathlib.Path:
    return SCRIPT_DIR.parent.parent


def format_human(report: DoctorReport, top: int | None) -> str:
    counts = report.counts()
    lines: list[str] = []
    lines.append(
        f"cmux-doctor  score: {report.score}/100  "
        f"({counts['error']} error, {counts['warn']} warn, {counts['info']} info)  "
        f"files: {report.files_scanned}  time: {report.elapsed_ms}ms  "
        f"packs: {','.join(report.packs)}"
    )

    by_rule = report.by_rule()
    if not by_rule:
        lines.append("All clear: 0 findings.")
        return "\n".join(lines)

    lines.append("")
    lines.append("By rule:")
    for row in by_rule:
        sev = str(row["severity"]).upper().ljust(5)
        lines.append(
            f"  [{sev}] {row['rule_id']} ({row['pack']}): "
            f"{row['count']} hit(s) in {row['files']} file(s) - {row['title']}"
        )

    ranked = report.ranked_findings(top)
    header = f"Top {len(ranked)} of {counts['total']} findings:" if top else f"Findings ({len(ranked)}):"
    lines.append("")
    lines.append(header)
    for idx, f in enumerate(ranked, start=1):
        sev = f.severity.upper()
        lines.append(f"  {idx:>2}. [{sev}] {f.rule_id}  {f.file}:{f.line}")
        lines.append(f"      {f.message}")
        if f.snippet:
            lines.append(f"      code: {f.snippet}")
        lines.append(f"      fix:  {f.hint}")

    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        prog="cmux-doctor",
        description="Multi-pack static analyzer encoding real cmux perf & reliability regressions.",
    )
    p.add_argument(
        "--pack",
        default="all",
        help="Pack(s) to run: webviews, swift, rust, all, or comma-separated list (default: all)",
    )
    p.add_argument(
        "--pack-dir",
        action="append",
        default=[],
        help="Additional directory containing custom DoctorPack .py modules",
    )
    p.add_argument(
        "--root",
        default=None,
        help="Repository root to scan (default: repo containing this script)",
    )
    p.add_argument(
        "--changed",
        action="store_true",
        help="Scan only files changed relative to --base plus working tree changes",
    )
    p.add_argument(
        "--base",
        default="origin/feat-cmux-next",
        help="Git base ref for --changed mode (default: origin/feat-cmux-next)",
    )
    p.add_argument(
        "--top",
        type=int,
        default=None,
        help="Limit ranked findings output to the top N hotspots",
    )
    p.add_argument(
        "--json",
        action="store_true",
        help="Emit machine-readable JSON report",
    )
    p.add_argument(
        "--fail-on",
        choices=("error", "warn", "info"),
        default=None,
        help="Exit with code 1 if any finding meets or exceeds this severity",
    )
    p.add_argument(
        "--list-packs",
        action="store_true",
        help="List available packs and rules, then exit",
    )
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    extra_dirs = [pathlib.Path(d) for d in args.pack_dir]

    if args.list_packs:
        registry = dict(BUILTIN_PACKS)
        registry.update(load_external_packs(extra_dirs))
        for name, pack in registry.items():
            print(f"{name}: {pack.description} (roots={list(pack.roots)}, ext={list(pack.extensions)})")
            for r in pack.rules:
                print(f"  - [{r.severity.upper()}] {r.id}: {r.title}")
        return 0

    try:
        packs = resolve_packs(args.pack, extra_dirs=extra_dirs)
    except ValueError as exc:
        print(f"cmux-doctor: {exc}", file=sys.stderr)
        return 2

    root = pathlib.Path(args.root).resolve() if args.root else default_repo_root()
    changed_base = args.base if args.changed else None
    report = run_doctor(root, packs, changed_base=changed_base)

    if args.json:
        print(json.dumps(report.to_dict(top=args.top), indent=2))
    else:
        print(format_human(report, top=args.top))

    if args.fail_on is not None:
        threshold = SEVERITY_RANK[args.fail_on]
        if any(SEVERITY_RANK.get(f.severity, 9) <= threshold for f in report.findings):
            return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
