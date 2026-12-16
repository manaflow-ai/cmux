"""Check the bundled reader's JSON before timing or importing a preread launch."""
from __future__ import annotations

import json
import sys
from pathlib import Path


def validate_report(text: str, bundle: Path | None = None) -> None:
    """Require bytes actually read. A dry plan can also stop at the byte cap."""
    report = json.loads(text)
    if (not isinstance(report, dict) or report.get("event") != "cmux-launch-preread"
            or "error" in report or report.get("stop") not in ("done", "byte_cap", "time_cap")):
        raise ValueError("reader did not complete or reach a cap")
    source = report.get("bundle")
    if not isinstance(source, str) or not source or (bundle and Path(source).resolve() != bundle.resolve()):
        raise ValueError("missing or mismatched app bundle")
    files = report.get("files")
    if not isinstance(files, list):
        raise ValueError("missing file reports")
    read = 0
    for item in files:
        if not isinstance(item, dict) or type(item.get("bytes")) is not int or item["bytes"] < 0:
            raise ValueError("invalid file byte count")
        status = item.get("status")
        if status in ("read", "partial"):
            read += item["bytes"]
        elif status not in ("missing", "not_reached") or item["bytes"]:
            raise ValueError(f"invalid pre-read status or byte count: {status}")
    if not read or type(report.get("total_bytes")) is not int or read != report["total_bytes"]:
        raise ValueError("no bytes read or inconsistent total")


if __name__ == "__main__":
    try:
        validate_report(Path(sys.argv[1]).read_text(encoding="utf-8"), Path(sys.argv[2]))
    except (OSError, ValueError) as error:
        sys.exit(f"Invalid pre-read report: {error}")
