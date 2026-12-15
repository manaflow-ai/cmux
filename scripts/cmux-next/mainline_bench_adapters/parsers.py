"""Parsers for the output of one bench run (pure: text in, {metric: Sample} out).

Each parser reads the format a bench already prints; none of them asks a bench to change.

- rust:      the cmux-tui `harness = false` benches (no criterion in the lockfile). Three line shapes:
             `parse 24 KiB reply: n=2000 median=451 us p99=748 us`,
             `version_pin resolve: median 340 ns, p99 680 ns` and
             `stderr_clean ns/line: median 12.3`.
- perf-row:  webviews benches' `PERF_ROW {"name":..,"p50":..,"p95":..,"unit":..}` (bench/perfRow.ts),
             the lines the perf cron's web-ui part already reads. Lower is better for every row.
- hostpush:  `HOSTPUSH /settings/appearance elements=812 p50=6.48ms p90=.. mean=.. rerendered/push=3`
             (webviews/src/pages/settings/hostPushBench.test.tsx).
- feedbench: `FEEDBENCH build-log painted: median 51.80 ms/MiB (min .., max ..)`
             (cmux-terminal-projection tests/feed_throughput.rs).
- hotspot:   the CDP hotspot profiler's `--json` output, {"report": {...}} (webviews/scripts/hotspot-profiler.ts):
             each scenario's metrics (script_ms, layout_ms, ...).
"""

from __future__ import annotations

import json
import re
from dataclasses import dataclass


@dataclass(frozen=True)
class Sample:
    value: float
    unit: str
    better: str = "lower"


def slug(text: str) -> str:
    """A stable metric segment: lowercase, runs of anything but [a-z0-9] become one `_`."""
    return re.sub(r"[^a-z0-9]+", "_", text.lower()).strip("_")


_RUST_N_MEDIAN = re.compile(
    r"^(?P<label>[^\n]*?):?\s+n=(?P<n>\d+)\s+median=(?P<v>[0-9.]+)\s*(?P<unit>ns|us|µs|ms|s)\b"
)
_RUST_COLON_MEDIAN = re.compile(r"^(?P<label>[^\n]+?):\s+median\s+(?P<v>[0-9.]+)\s*(?P<unit>ns|us|µs|ms|s)\b")
_RUST_PER = re.compile(r"^(?P<label>\S+)\s+(?P<unit>ns|us|µs|ms)/(?P<per>\w+):\s+median\s+(?P<v>[0-9.]+)")


def parse_rust(text: str) -> dict[str, Sample]:
    out: dict[str, Sample] = {}
    for raw in text.splitlines():
        line = raw.strip()
        m = _RUST_N_MEDIAN.match(line)
        if m:
            unit = "us" if m["unit"] == "µs" else m["unit"]
            out[slug(m["label"])] = Sample(float(m["v"]), unit)
            continue
        m = _RUST_PER.match(line)
        if m:
            unit = "us" if m["unit"] == "µs" else m["unit"]
            out[f"{slug(m['label'])}_per_{slug(m['per'])}"] = Sample(float(m["v"]), f"{unit}/{m['per']}")
            continue
        m = _RUST_COLON_MEDIAN.match(line)
        if m:
            unit = "us" if m["unit"] == "µs" else m["unit"]
            out[slug(m["label"])] = Sample(float(m["v"]), unit)
    return out


def parse_perf_row(text: str) -> dict[str, Sample]:
    out: dict[str, Sample] = {}
    for raw in text.splitlines():
        if not raw.startswith("PERF_ROW "):
            continue
        try:
            row = json.loads(raw[len("PERF_ROW ") :])
        except json.JSONDecodeError:
            continue
        name = row.get("name")
        value = row.get("p50", row.get("p95"))
        if not isinstance(name, str) or not isinstance(value, (int, float)):
            continue
        out[name] = Sample(float(value), str(row.get("unit") or "ms"))
    return out


_HOSTPUSH = re.compile(
    r"^HOSTPUSH /settings/(?P<page>\S+) .*?\bp50=(?P<p50>[0-9.]+)ms\b.*?\brerendered/push=(?P<rr>[0-9.]+)"
)


def parse_hostpush(text: str) -> dict[str, Sample]:
    out: dict[str, Sample] = {}
    for raw in text.splitlines():
        m = _HOSTPUSH.search(raw)
        if not m:
            continue
        page = slug(m["page"])
        out[f"{page}.push_p50"] = Sample(float(m["p50"]), "ms")
        out[f"{page}.rerendered_per_push"] = Sample(float(m["rr"]), "count")
    return out


_FEEDBENCH = re.compile(r"FEEDBENCH (?P<name>\S+) (?P<mode>[^:]+): median (?P<v>[0-9.]+) ms/MiB")


def parse_feedbench(text: str) -> dict[str, Sample]:
    out: dict[str, Sample] = {}
    for raw in text.splitlines():
        m = _FEEDBENCH.search(raw)
        if m:
            out[f"{slug(m['name'])}.{slug(m['mode'])}"] = Sample(float(m["v"]), "ms/MiB")
    return out


HOTSPOT_METRICS = {
    "script_ms": "ms",
    "task_ms": "ms",
    "layout_ms": "ms",
    "recalc_ms": "ms",
    "layouts": "count",
    "recalcs": "count",
    "heap_delta_mb": "MB",
}


def _first_json_object(text: str) -> dict | None:
    decoder = json.JSONDecoder()
    for start in (m.start() for m in re.finditer(r"(?m)^\{", text)):
        try:
            obj, _ = decoder.raw_decode(text[start:])
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            return obj
    return None


def parse_hotspot(text: str) -> dict[str, Sample]:
    report = _first_json_object(text)
    out: dict[str, Sample] = {}
    if not report:
        return out
    if isinstance(report.get("report"), dict):  # `--json` prints {"report": {...}, ...}
        report = report["report"]
    for scenario in report.get("scenarios") or []:
        name = scenario.get("scenario")
        metrics = scenario.get("metrics") or {}
        if not isinstance(name, str):
            continue
        for key, unit in HOTSPOT_METRICS.items():
            value = metrics.get(key)
            if isinstance(value, (int, float)):
                out[f"{slug(name)}.{key}"] = Sample(float(value), unit)
    return out


PARSERS = {
    "rust": parse_rust,
    "perf-row": parse_perf_row,
    "hostpush": parse_hostpush,
    "feedbench": parse_feedbench,
    "hotspot": parse_hotspot,
}
