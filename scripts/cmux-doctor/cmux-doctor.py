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

from engine import DoctorReport, SEVERITY_RANK, list_changed_files, run_doctor  # noqa: E402
import fixes  # noqa: E402
import ratchet  # noqa: E402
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
        "--ratchet",
        action="store_true",
        help="Compare with baseline.tsv: fail on a new finding of a blocking rule (ratchet-policy.json) or on a "
        "fixed finding the baseline still lists; with --changed, only findings on lines the change adds count",
    )
    p.add_argument(
        "--write-baseline",
        action="store_true",
        help="Rewrite baseline.tsv from a full scan (after fixing findings, so the baseline shrinks)",
    )
    p.add_argument(
        "--fix",
        action="store_true",
        help="Apply the safe rewrites (fixes.py) to the files the scan reads, then report what is left",
    )
    p.add_argument("--baseline", default=None, help="Baseline file (default: scripts/cmux-doctor/baseline.tsv in --root, the tree judged: the pre-push hook runs this script from its trusted copy and reads the pushed tree's baseline only as data)")
    p.add_argument("--policy", default=None, help="Rule policy file (default: ratchet-policy.json beside this script)")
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
    baseline_path = pathlib.Path(args.baseline) if args.baseline else root / ratchet.BASELINE_REL
    policy_path = pathlib.Path(args.policy) if args.policy else ratchet.POLICY_PATH
    # A sparse checkout (wt) leaves pack roots out: their files are not there to scan, so their baseline lines are
    # neither fixed nor rewritten from this tree.
    missing_roots = [r for p in packs for r in p.roots if not (root / r).is_dir()]
    if args.write_baseline:
        if args.changed:
            print("cmux-doctor: --write-baseline scans the whole tree; drop --changed", file=sys.stderr)
            return 2
        if missing_roots:
            print(f"cmux-doctor: --write-baseline needs every pack root; this checkout has no {', '.join(missing_roots)}"
                  " (a sparse checkout: `git sparse-checkout add` them)", file=sys.stderr)
            return 2
        report = run_doctor(root, packs)
        count = ratchet.write_baseline(report.findings, baseline_path)
        print(f"cmux-doctor: wrote {count} finding(s) to {baseline_path}")
        return 0

    if args.ratchet and not baseline_path.is_file():
        # A tree from before the ratchet (an old branch's push): nothing to compare with, so nothing is judged.
        print(f"cmux-doctor: no {baseline_path}; ratchet skipped (this tree predates it)", file=sys.stderr)
        return 0
    changed_base = args.base if args.changed else None
    report = run_doctor(root, packs, changed_base=changed_base)
    if args.fix:
        for rel, count in fixes.apply_fixes(root, report.findings):
            print(f"cmux-doctor: fixed {count} finding(s) in {rel}", file=sys.stderr)
        report = run_doctor(root, packs, changed_base=changed_base)

    if args.ratchet:
        scanned = None
        added = None
        if args.changed:
            scanned = list_changed_files(root, args.base) | ratchet.deleted_files(root, args.base)
            added = ratchet.added_lines(root, args.base)
        elif missing_roots:
            scanned = ratchet.ScannedExcept(tuple(r.rstrip("/") + "/" for r in missing_roots))
        result = ratchet.compare(
            report.findings, ratchet.load_baseline(baseline_path), ratchet.load_policy(policy_path), scanned, added,
        )
        if args.json:
            out = report.to_dict(top=args.top)
            out["ratchet"] = result.to_dict()
            print(json.dumps(out, indent=2))
        else:
            print(ratchet.format_result(result, changed=args.changed))
        return 1 if result.failed() else 0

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
