#!/usr/bin/env python3
"""The decisions of scripts/ci/nightly-steps/macos-matrix-gate.sh (the nightly's macOS VM matrix), in one
place a test can run on Linux.

  macos_matrix_gate.py majors --images images.json --host-os 27.0.1 --cached-file FILE
      Print "MAJORS SKIPPED" (comma-separated, "-" for none): the images.json majors whose pinned digest is
      in FILE (`tart list --source oci --quiet` of the host's Tart home) and whose host_os_min the host
      meets, then the others.
  macos_matrix_gate.py failed --matrix matrix.json
      Print the majors whose verdict is FAIL (comma-separated, "-" for none): the ones a second attempt
      runs again.
  macos_matrix_gate.py no-verdict --majors 26,27 --reason TEXT
      Print a matrix.json whose rows are NO-VERDICT (a lane that left no matrix.json).
  macos_matrix_gate.py merge --out FILE MATRIX.json...
      Write the union of the lanes' matrix.json rows to FILE.
  macos_matrix_gate.py verdict --dir DIR --majors 14,15 [--summary FILE]
      Read DIR/attempt-N/matrix.json and print pass, fail or cannot-run for the whole matrix. A major is
      a fail only when its last attempt is a FAIL (a check failed or a crash report); a NO-VERDICT (no
      VM, no image, a harness error) is cannot-run. A fail wins over a cannot-run: a build that failed a
      check on one major is held even when another major could not run. FILE gets a Markdown table.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


def majors(images: Path, host_os: str, cached: list[str]) -> tuple[list[str], list[str]]:
    host_major = int(host_os.split(".")[0])
    ok, skipped = [], []
    for image in json.loads(images.read_text())["images"]:
        digest = image["digest"]
        held = any(digest in line for line in cached)
        new_enough = host_major >= int(image.get("host_os_min") or 0)
        (ok if held and new_enough else skipped).append(image["major"])
    return ok, skipped


def failed(matrix: Path) -> list[str]:
    rows = json.loads(matrix.read_text())
    return [m for m, row in rows.items() if row.get("verdict") == "FAIL"]


def last_rows(directory: Path, wanted: list[str]) -> dict[str, dict]:
    """Each major's row from the last attempt that ran it."""
    rows: dict[str, dict] = {}
    for attempt in sorted(directory.glob("attempt-*/matrix.json"), key=lambda p: int(p.parent.name.split("-")[1])):
        for major, row in json.loads(attempt.read_text()).items():
            rows[major] = {**row, "attempt": attempt.parent.name}
    return {m: rows.get(m, {"verdict": "NO-VERDICT", "failure": "never ran"}) for m in wanted}


def verdict(rows: dict[str, dict]) -> str:
    verdicts = [r.get("verdict") for r in rows.values()]
    if "FAIL" in verdicts:
        return "fail"
    if verdicts and all(v == "PASS" for v in verdicts):
        return "pass"
    return "cannot-run"


def summary(rows: dict[str, dict]) -> str:
    bad = [f"macOS {m} ({r.get('os', '?')}) failed {', '.join(r.get('failed_steps') or []) or r.get('failure') or 'a check'}"
           f"{' with ' + str(r.get('crashes')) + ' crash report(s)' if r.get('crashes') else ''}"
           for m, r in rows.items() if r.get("verdict") == "FAIL"]
    lines = ["; ".join(bad) if bad else "every checked macOS passed", "",
             "| macOS | guest | verdict | failed checks | crashes | attempt |", "| --- | --- | --- | --- | --- | --- |"]
    for m, r in rows.items():
        lines.append(f"| {m} | {r.get('os', '?')} | {r.get('verdict')} | {', '.join(r.get('failed_steps') or []) or '-'}"
                     f" | {r.get('crashes', '-')} | {r.get('attempt', '-')} |")
    return "\n".join(lines) + "\n"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("majors")
    p.add_argument("--images", type=Path, required=True)
    p.add_argument("--host-os", required=True)
    p.add_argument("--cached-file", type=Path, required=True)
    p = sub.add_parser("failed")
    p.add_argument("--matrix", type=Path, required=True)
    p = sub.add_parser("no-verdict")
    p.add_argument("--majors", required=True)
    p.add_argument("--reason", required=True)
    p = sub.add_parser("merge")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("matrices", type=Path, nargs="+")
    p = sub.add_parser("verdict")
    p.add_argument("--dir", type=Path, required=True)
    p.add_argument("--majors", required=True)
    p.add_argument("--summary", type=Path)
    args = parser.parse_args(argv)
    if args.command == "majors":
        ok, skipped = majors(args.images, args.host_os, args.cached_file.read_text().splitlines())
        print(",".join(ok) or "-", ",".join(skipped) or "-")
    elif args.command == "no-verdict":
        print(json.dumps({m: {"verdict": "NO-VERDICT", "failure": args.reason} for m in args.majors.split(",") if m}))
    elif args.command == "merge":
        rows: dict = {}
        for path in args.matrices:
            rows.update(json.loads(path.read_text()))
        args.out.write_text(json.dumps(rows, indent=1))
    elif args.command == "failed":
        print(",".join(failed(args.matrix)) or "-")
    else:
        rows = last_rows(args.dir, [m for m in args.majors.split(",") if m])
        if args.summary:
            args.summary.write_text(summary(rows))
        print(verdict(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
