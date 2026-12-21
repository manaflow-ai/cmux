#!/usr/bin/env python3
"""Fold list-bench-ios.sh results (ListBenchRecord JSON lines) into one markdown table and one combined jsonl.

    python3 -I list_bench_ios_report.py OUT.jsonl RESULT.jsonl...

Prints the table (fixture, appearance, phase, frames, intervals, hitches, main-thread CPU per frame, blank frames,
memory, TTFF, the host's load) to stdout and writes every record, deduplicated by (device, fixture, appearance,
phase, renderer) with the newest kept, to OUT.jsonl."""
import json
import sys

ORDER = {p: i for i, p in enumerate(["open", "fling", "stream", "collapse", "drag", "pin", "insert-remove"])}


def num(value, digits=2):
    if value is None:
        return ""
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    if not isinstance(value, float):
        return str(value)
    text = f"{value:.{digits}f}"
    return text.rstrip("0").rstrip(".") if "." in text else text


def main():
    out, paths = sys.argv[1], sys.argv[2:]
    records = {}
    for path in paths:
        for line in open(path, encoding="utf-8"):
            line = line.strip()
            if not line or not line.startswith("{"):
                continue
            rec = json.loads(line)
            key = (rec.get("host", {}).get("device", ""), rec["renderer"], rec["fixture"], rec["appearance"], rec["phase"])
            records[key] = rec
    rows = sorted(records.values(), key=lambda r: (r.get("host", {}).get("device", ""), r["renderer"],
                                                    int(r["fixture"][1:]) if r["fixture"][1:].isdigit() else 0,
                                                    r["appearance"], ORDER.get(r["phase"], 99)))
    with open(out, "w", encoding="utf-8") as handle:
        for rec in rows:
            handle.write(json.dumps(rec, sort_keys=True) + "\n")
    print("| Device | Fixture | Appearance | Phase | TTFF ms | Frames | p50 / p95 / p99 / max ms | >8.83 | >17.2 | Hitches | "
          "Hitch ms/s | Main CPU p50 / p95 / p99 / max ms | CPU >8.33 | Blank frames | Mem MB | Host load |")
    print("|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|")
    for r in rows:
        c = r.get("counters", {})
        host = r.get("host", {})
        device = host.get("device", "?") + (" (sim)" if host.get("simulator") == "1" else "")
        print("| " + " | ".join([
            device, r["fixture"], r["appearance"], r["phase"], num(r.get("ttffMs"), 0), num(r.get("frames")),
            " / ".join(num(r.get(k)) for k in ("p50", "p95", "p99", "max")),
            num(r.get("over8ms")), num(r.get("over16ms")), num(r.get("hitches")), num(r.get("hitchRatioMsPerS")),
            " / ".join(num(r.get(k)) for k in ("mainCpuP50", "mainCpuP95", "mainCpuP99", "mainCpuMax")),
            num(c.get("mainCpuOver8ms")), num(r.get("blankFrames")), num(r.get("memMB"), 0), host.get("hostLoad", ""),
        ]) + " |")


if __name__ == "__main__":
    main()
