"""Import launch-reboot.sh logs, preserving uncapped reads and production preread arms.

Run the before/after phases on the same exclusive measurement Mac as documented in
scripts/measure/launch-reboot.sh. Then import the after log:
  cmux-bench launch-reboot --build SHA --import after.log --arg host=HOST
The preread arm measures the bundled helper at default caps, not login-item scheduling.
"""
from __future__ import annotations

import math
import shlex
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context
from benchlib.launch_preread import validate_report


class LaunchReboot(Bench):
    name = "launch-reboot"
    summary = "First launch after reboot and the bounded Warm at Login reader's cost"
    units = "ms, bytes, count"
    owner = "launch (RFD 0131)"
    hosts = ("fleet",)
    harness = "scripts/measure/launch-reboot.sh"
    version = "2"

    def run(self, ctx: Context) -> None:
        raise BenchError("launch-reboot: run before/after on the same exclusive Mac, then --import AFTER.log; "
                         "see scripts/measure/launch-reboot.sh")

    def ingest(self, ctx: Context, path: Path) -> None:
        text = path.read_text(encoding="utf-8")
        if any(line.startswith("LB-FAIL ") for line in text.splitlines()):
            raise BenchError("launch-reboot: failed phase; no measurement imported")
        found = False
        reports = set()
        for line in text.splitlines():
            if line.startswith("LB-PREREAD-REPORT "):
                # Split only the prefix. The JSON may contain spaces and shell metacharacters.
                try:
                    _, reboot, arm, payload = line.split(maxsplit=3)
                    if arm != "arm=preread" or not reboot.startswith("reboot=") or not reboot[7:].isdigit():
                        raise ValueError("invalid pre-read labels")
                    validate_report(payload)
                except ValueError as error:
                    raise BenchError(f"launch-reboot: invalid pre-read report: {error}") from error
                reports.add(reboot[7:])
                continue
            # Only benchmark rows are shell's space-delimited key/value format.  Ignore
            # helper output first so an unrelated quoted line cannot make shlex fail.
            if not line.startswith(("LB-READ ", "LB-PREREAD ", "LB-LAUNCH ")):
                continue
            try:
                fields = shlex.split(line)
            except ValueError as error:
                raise BenchError(f"launch-reboot: malformed row: {error}") from error
            if not fields:
                continue
            values = dict(item.split("=", 1) for item in fields[1:] if "=" in item)
            if fields[0] == "LB-PREREAD" or values.get("arm") == "preread":
                reboot = values.get("reboot")
                if values.get("arm") != "preread" or reboot not in reports:
                    raise BenchError("launch-reboot: missing pre-read report for this reboot")
                if fields[0] == "LB-LAUNCH":
                    reports.remove(reboot)
            label_keys = ("arm", "reboot", "file") if fields[0] == "LB-READ" else ("arm", "reboot")
            labels = {key: values[key] for key in label_keys if key in values}
            if fields[0] == "LB-PREREAD":
                metrics = {"wall_ms": "ms", "cpu_ms": "ms", "maxrss": "bytes"}
                prefix = "preread_"
            elif fields[0] == "LB-READ":
                metrics = {"wall_ms": "ms", "cpu_ms": "ms", "maxrss": "bytes"}
                prefix = "read_"
            else:
                # The harness prints LB-LAUNCH before checking for a window. A
                # log cut before LB-FAIL must not count as a completed launch.
                if values.get("window_on_screen") in (None, "null"):
                    raise BenchError("launch-reboot: missing window_on_screen")
                found = True
                metrics = {"request_to_start": "ms", "main_start": "ms", "first_frame": "ms",
                           "window_on_screen": "ms", "settle": "ms", "pageins": "count"}
                prefix = ""
            for key, unit in metrics.items():
                if values.get(key) in (None, "null"):
                    continue
                try:
                    value = float(values[key])
                except ValueError as error:
                    raise BenchError(f"launch-reboot: invalid {key}") from error
                if not math.isfinite(value) or (key == "window_on_screen" and value < 0):
                    raise BenchError(f"launch-reboot: invalid {key}")
                # Only settle depends on whether the usability mark arrived.
                row_labels = labels
                if key == "settle":
                    row_labels = {**labels, "settle_by": values.get("settle_by") or "unknown"}
                ctx.row(prefix + key, value, unit, labels=row_labels)
        if not found:
            raise BenchError("launch-reboot: no completed LB-LAUNCH row; import the after phase")


BENCH = LaunchReboot()
