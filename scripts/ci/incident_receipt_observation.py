#!/usr/bin/env python3
"""Adapt one existing changed-test-file receipt into an incident observation.

This is an offline consumer of the existing schema-1 record, not a new runner,
router, or attestation system. Supply the actual job checkout (which may be a
PR merge commit), comparison base, and lane from the inspected job. The
historical incident replay remains an independent requirement.
"""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
SHA = re.compile(r"[0-9a-f]{40}")
TEST_PATH = re.compile(r"tests/test_[a-zA-Z0-9_-]+\.py")
JOB_URL = re.compile(r"https://github\.com/manaflow-ai/cmux/actions/runs/\d+/job/\d+")


def valid_sha(value) -> bool:
    return isinstance(value, str) and SHA.fullmatch(value) is not None


def observation(detector: dict, row: dict, checkout: str, comparison_base: str,
                expected_blob: str, lane: str, url: str) -> dict:
    """Classify supplied execution evidence without promoting a legacy pass."""
    path = detector["path"]
    minimum = detector["minimum_tests"]
    if detector["kind"] != "python" or detector["lane"] != "linux-guard":
        raise ValueError("only Python linux-guard incident detectors use this adapter")
    if not TEST_PATH.fullmatch(path):
        raise ValueError("invalid detector path")
    if type(minimum) is not int or minimum < 1:
        raise ValueError("invalid minimum test count")
    if not all(valid_sha(value) for value in (checkout, comparison_base, expected_blob)):
        raise ValueError("expected full checkout, comparison-base and detector blob identities")
    if not JOB_URL.fullmatch(url):
        raise ValueError("expected a specific cmux Actions job URL")

    result = {
        "detector_id": detector["id"],
        "head": checkout,
        "lane": lane,
        "url": url,
        "result": "inconclusive",
        "evidence_status": "unclassified",
        "expected_detector_blob": expected_blob,
        "expected_comparison_base": comparison_base,
        "observed_checkout_at_start": row.get("checkout_at_start"),
        "observed_checkout_at_end": row.get("checkout_at_end"),
        "observed_comparison_base": row.get("comparison_base"),
        "observed_test_blob_at_start": row.get("test_blob_at_start"),
        "observed_test_blob_at_end": row.get("test_blob_at_end"),
        "reported_tests": row.get("reported_tests"),
        "reported_skips": row.get("reported_skips"),
        "file_verdict": row.get("verdict"),
    }

    def finish(status: str, verdict: str = "inconclusive") -> dict:
        return {**result, "evidence_status": status, "result": verdict}

    if type(row.get("schema")) is not int or row["schema"] != 1:
        return finish("unsupported_schema")
    if row.get("path") != path:
        return finish("wrong_detector_path")
    if lane != detector["lane"]:
        return finish("wrong_lane")
    start, end = row.get("checkout_at_start"), row.get("checkout_at_end")
    if not valid_sha(start) or not valid_sha(end):
        return finish("checkout_unobserved")
    if start != end:
        return finish("checkout_changed")
    if start != checkout:
        return finish("wrong_checkout")
    if row.get("comparison_base") != comparison_base:
        return finish("wrong_or_unknown_comparison_base")
    before, after = row.get("test_blob_at_start"), row.get("test_blob_at_end")
    if not valid_sha(before) or not valid_sha(after):
        return finish("detector_blob_unobserved")
    if before != after:
        return finish("detector_blob_changed")
    if before != expected_blob:
        return finish("wrong_detector_blob")
    result["detector_blob"] = before
    verdict = row.get("verdict")
    if verdict in ("base_red", "failed"):
        return finish(verdict, "fail")
    if verdict != "file_passed":
        return finish("unknown_file_verdict")

    count, skips = row.get("reported_tests"), row.get("reported_skips")
    if type(count) is not int or type(skips) is not int or not 0 <= skips <= count:
        return finish("invalid_or_unknown_counts")
    if skips:
        return finish("tests_skipped")
    if count < minimum:
        return finish("insufficient_test_count")
    return finish("reported_file_pass", "pass")


def expected_detector_blob(root: Path, checkout: str, path: str) -> str:
    """Read the expected tree identity, never substitute it for observed bytes."""
    if not valid_sha(checkout) or not TEST_PATH.fullmatch(path):
        raise ValueError("expected exact checkout and Python test path")
    cmd = ["git", "-C", str(root), "rev-parse", "--verify"]
    resolved = subprocess.check_output([*cmd, checkout + "^{commit}"], text=True).strip()
    if resolved != checkout:
        raise ValueError("checkout does not resolve to the exact commit")
    blob = subprocess.check_output([*cmd, f"{checkout}:{path}"], text=True).strip()
    if not valid_sha(blob):
        raise ValueError("unresolved detector blob")
    return blob


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--receipt", type=Path, required=True)
    parser.add_argument("--record", required=True, help="decoded per-file JSON object, or - for stdin")
    parser.add_argument("--checkout", required=True, help="actual job checkout SHA, not the PR head alias")
    parser.add_argument("--comparison-base", required=True)
    parser.add_argument("--observed-lane", required=True, help="lane from the inspected job command")
    parser.add_argument("--job-url", required=True)
    args = parser.parse_args(argv)
    try:
        receipt = json.loads(args.receipt.read_text())
        detector = receipt["detector"]
        raw = sys.stdin.read() if args.record == "-" else Path(args.record).read_text()
        row = json.loads(raw)
        if not isinstance(row, dict):
            raise ValueError("expected one decoded file receipt")
        blob = expected_detector_blob(ROOT, args.checkout, detector["path"])
        out = observation(detector, row, args.checkout, args.comparison_base, blob,
                          args.observed_lane, args.job_url)
    except (ValueError, KeyError, TypeError, OSError, subprocess.CalledProcessError) as exc:
        print(f"incident observation: {exc}", file=sys.stderr)
        return 2
    print(json.dumps(out, indent=2))
    return {"pass": 0, "fail": 1, "inconclusive": 2}[out["result"]]


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
