#!/usr/bin/env python3
"""Summarize Workspaces volatility bench results (verify/volatility/README.md).

usage: summarize.py [--html OUT.html] [--title TEXT] [--video CASE=PATH_OR_URL]... RUN...

A RUN is `[LABEL=]PATH`: a test log, an evidence.zip, a directory (searched recursively), or a
volatility.json. Every `VOLATILITY <case> <json>` line and every JSON object with "case" and
"targets" in it counts; the last result of a case in a run wins. Two runs (base=... head=...)
print side by side, so a list change (P1b) and today's list read in one table.

Prints a table of each case's targets (value, and PASS / FAIL / - for report-only rows), then the
per-phase numbers. With --html, writes one self-contained page (no external assets; videos are
linked, or embedded when the path is a local .mp4 under 20 MB).
"""
import argparse
import base64
import html
import json
import os
import re
import sys
import zipfile

LINE = re.compile(r"VOLATILITY (\S+) (\{.*\})\s*$")
CASE_ORDER = ["steady-545", "heavy-545", "burst-545", "steady-5000", "heavy-5000", "burst-5000", "stress-mock-500"]


def results_in_text(text):
    found = []
    for line in text.splitlines():
        m = LINE.search(line)
        if m:
            try:
                found.append(json.loads(m.group(2)))
            except json.JSONDecodeError:
                pass
    stripped = text.strip()
    if stripped.startswith("{") and '"targets"' in stripped:
        try:
            obj = json.loads(stripped)
            if isinstance(obj, dict) and "case" in obj:
                found.append(obj)
        except json.JSONDecodeError:
            pass
    return found


def read_run(path):
    results = []
    if os.path.isdir(path):
        for root, _, files in os.walk(path):
            for name in sorted(files):
                full = os.path.join(root, name)
                if name.endswith(".zip"):
                    results += read_run(full)
                elif os.path.getsize(full) < 64 * 1024 * 1024 and name.endswith((".txt", ".log", ".json", ".md")):
                    with open(full, errors="replace") as f:
                        results += results_in_text(f.read())
    elif path.endswith(".zip"):
        with zipfile.ZipFile(path) as z:
            for info in z.infolist():
                if info.file_size < 64 * 1024 * 1024 and info.filename.endswith((".txt", ".log", ".json", ".md")):
                    results += results_in_text(z.read(info).decode("utf-8", "replace"))
    else:
        with open(path, errors="replace") as f:
            results += results_in_text(f.read())
    by_case = {}
    for r in results:
        key = r.get("case") or "?"
        if r.get("reduceMotion"):
            key += " (Reduce Motion)"
        by_case[key] = r
    return by_case


def case_key(name):
    base = name.split(" ")[0]
    variant = base.endswith("-ls")
    base = base[:-3] if variant else base
    return (CASE_ORDER.index(base) if base in CASE_ORDER else len(CASE_ORDER), variant, name)


def fmt(v):
    if v is None:
        return "-"
    if isinstance(v, float):
        return f"{v:g}"
    return str(v)


def verdict(t):
    p = t.get("pass")
    return "-" if p is None else ("PASS" if p else "FAIL")


def text_report(runs):
    out = []
    cases = sorted({c for _, r in runs for c in r}, key=case_key)
    for case in cases:
        out.append(f"== {case}")
        present = [(label, r[case]) for label, r in runs if case in r]
        for label, r in present:
            if r.get("error"):
                out.append(f"  [{label}] ERROR: {r['error']}")
        metrics = []
        for _, r in present:
            for t in r.get("targets", []):
                if t["metric"] not in metrics:
                    metrics.append(t["metric"])
        width = max([len(m) for m in metrics] + [10])
        head = "  " + "metric".ljust(width) + "  target            " + "".join(f"{label:>22}" for label, _ in present)
        out.append(head)
        for metric in metrics:
            target = ""
            cells = ""
            for _, r in present:
                t = next((t for t in r.get("targets", []) if t["metric"] == metric), None)
                if t:
                    target = t["target"]
                    cells += f"{fmt(t['value']) + ' ' + verdict(t):>22}"
                else:
                    cells += f"{'':>22}"
            out.append("  " + metric.ljust(width) + "  " + str(target)[:16].ljust(18) + cells)
        for label, r in present:
            out.append(f"  [{label}] phases:")
            for p in r.get("phases", []):
                if not p.get("measured"):
                    continue
                lat = p.get("latencyMs", {})
                d = p.get("drift", {})
                s = p.get("structure", {})
                out.append(
                    f"    {p['name']:<12} {p.get('seconds', 0):>5}s frames {p.get('frames', 0):>5}"
                    f" hitch {p.get('hitchMsPerS', 0):>6} ms/s p99 {p.get('p99FrameMs', 0):>6} ms"
                    f" stale {p.get('staleFrames', 0):>4} order off {p.get('order', {}).get('offFrames', 0):>4} lat p50/p99 {fmt(lat.get('p50'))}/{fmt(lat.get('p99'))}"
                    f" drift parked {d.get('parked', {}).get('shiftedFrames', 0)}/{fmt(d.get('parked', {}).get('maxShiftPt'))}pt"
                    f" scrolling {d.get('scrolling', {}).get('shiftedFrames', 0)}/{fmt(d.get('scrolling', {}).get('maxShiftPt'))}pt"
                    f" structure {s.get('shown', 0)} (unanimated {s.get('unanimated', 0)}, held {s.get('heldWhileMoving', 0)})"
                    f" applies/s {p.get('appliesPerS', 0)}"
                )
    return "\n".join(out)


CSS = """
:root { color-scheme: light dark; --bg:#fff; --fg:#1d1d1f; --muted:#6e6e73; --line:#d2d2d7; --pass:#1a7f37; --fail:#c62828; --card:#f5f5f7; }
@media (prefers-color-scheme: dark) { :root { --bg:#111; --fg:#f5f5f7; --muted:#a1a1a6; --line:#3a3a3c; --pass:#4cc26b; --fail:#ff6b6b; --card:#1c1c1e; } }
body { font: 14px/1.45 -apple-system, BlinkMacSystemFont, "Helvetica Neue", sans-serif; background: var(--bg); color: var(--fg); margin: 24px auto; max-width: 1180px; padding: 0 16px; }
h1 { font-size: 22px; } h2 { font-size: 17px; margin-top: 28px; }
table { border-collapse: collapse; width: 100%; margin: 8px 0 16px; font-variant-numeric: tabular-nums; }
th, td { border-bottom: 1px solid var(--line); padding: 4px 8px; text-align: right; vertical-align: top; }
th:first-child, td:first-child, th.l, td.l { text-align: left; }
th { color: var(--muted); font-weight: 600; }
.pass { color: var(--pass); font-weight: 600; } .fail { color: var(--fail); font-weight: 600; } .na { color: var(--muted); }
.err { color: var(--fail); } .muted { color: var(--muted); }
details { background: var(--card); border-radius: 8px; padding: 8px 12px; margin: 8px 0; }
video { max-width: 320px; border-radius: 12px; border: 1px solid var(--line); }
"""


def cell(t):
    if t is None:
        return "<td class=na></td>"
    p = t.get("pass")
    cls = "na" if p is None else ("pass" if p else "fail")
    word = "" if p is None else (" PASS" if p else " FAIL")
    return f"<td class={cls}>{html.escape(fmt(t['value']))}{word}</td>"


def video_html(ref):
    if os.path.isfile(ref) and ref.endswith(".mp4") and os.path.getsize(ref) < 20 * 1024 * 1024:
        data = base64.b64encode(open(ref, "rb").read()).decode()
        return f'<video controls muted playsinline src="data:video/mp4;base64,{data}"></video>'
    return f'<a href="{html.escape(ref)}">{html.escape(os.path.basename(ref) or ref)}</a>'


def html_report(runs, title, videos):
    cases = sorted({c for _, r in runs for c in r}, key=case_key)
    parts = [f"<!doctype html><meta charset=utf-8><title>{html.escape(title)}</title><style>{CSS}</style>",
             f"<h1>{html.escape(title)}</h1>",
             "<p class=muted>Workspaces volatility bench (cmux-next-ios/verify/volatility/README.md). PASS and FAIL are each "
             "metric against its target; a dash is a report-only row.</p>"]
    # One overview: each case's verdict count per run.
    parts.append("<h2>Overview</h2><table><tr><th>case</th>" + "".join(f"<th>{html.escape(l)}</th>" for l, _ in runs) + "</tr>")
    for case in cases:
        row = f"<tr><td>{html.escape(case)}</td>"
        for _, r in runs:
            res = r.get(case)
            if not res:
                row += "<td class=na>not run</td>"
            elif res.get("error"):
                row += f"<td class=fail>error</td>"
            else:
                ts = res.get("targets", [])
                fails = sum(1 for t in ts if t.get("pass") is False)
                passes = sum(1 for t in ts if t.get("pass") is True)
                row += f"<td class={'fail' if fails else 'pass'}>{passes} pass, {fails} fail</td>"
        parts.append(row + "</tr>")
    parts.append("</table>")
    for case in cases:
        present = [(label, r[case]) for label, r in runs if case in r]
        parts.append(f"<h2>{html.escape(case)}</h2>")
        for label, r in present:
            meta = f"{r.get('rows')} rows, seed {r.get('seed')}, iOS {r.get('system')}, list {r.get('listSize', {}).get('width')}x{r.get('listSize', {}).get('height')}"
            if r.get("agents"):
                meta += f", {r['agents']} agents, {sum(r.get('rates', {}).values()):g} events/s"
            parts.append(f"<p class=muted>[{html.escape(label)}] {html.escape(meta)}; events {html.escape(json.dumps(r.get('events', {}), sort_keys=True))}</p>")
            if r.get("error"):
                parts.append(f"<p class=err>[{html.escape(label)}] {html.escape(r['error'])}</p>")
        metrics = []
        for _, r in present:
            for t in r.get("targets", []):
                if t["metric"] not in metrics:
                    metrics.append(t["metric"])
        parts.append("<table><tr><th>metric</th><th class=l>target</th>" + "".join(f"<th>{html.escape(l)}</th>" for l, _ in present) + "</tr>")
        for metric in metrics:
            ts = [next((t for t in r.get("targets", []) if t["metric"] == metric), None) for _, r in present]
            target = next((t["target"] for t in ts if t), "")
            parts.append(f"<tr><td>{html.escape(metric)}</td><td class=l>{html.escape(str(target))}</td>" + "".join(cell(t) for t in ts) + "</tr>")
        parts.append("</table>")
        for label, r in present:
            parts.append(f"<details><summary>[{html.escape(label)}] per phase</summary><table><tr><th>phase</th><th>s</th><th>frames</th>"
                         "<th>hitch ms/s</th><th>p99 frame ms</th><th>stale</th><th>placeholder</th><th>latency p50/p99 ms</th>"
                         "<th>order off</th><th>drift parked</th><th>drift scrolling</th><th>structure (unanimated, held)</th><th>values (animated)</th>"
                         "<th>applies/s</th><th>apply p99 ms</th><th>memory MB</th><th>disk R/W KB</th><th>CPU %</th></tr>")
            for p in r.get("phases", []):
                if not p.get("measured"):
                    continue
                lat, d, s, v = p.get("latencyMs", {}), p.get("drift", {}), p.get("structure", {}), p.get("values", {})
                pk, sc = d.get("parked", {}), d.get("scrolling", {})
                mem = p.get("memoryMB", {})
                parts.append(
                    f"<tr><td>{html.escape(p['name'])}</td><td>{p.get('seconds')}</td><td>{p.get('frames')}</td>"
                    f"<td>{p.get('hitchMsPerS')}</td><td>{p.get('p99FrameMs')}</td><td>{p.get('staleFrames')}</td>"
                    f"<td>{p.get('placeholderFrames')}</td><td>{fmt(lat.get('p50'))} / {fmt(lat.get('p99'))} (n {lat.get('n')})</td>"
                    f"<td>{p.get('order', {}).get('offFrames', 0)} of {p.get('order', {}).get('samples', 0)}</td>"
                    f"<td>{pk.get('shiftedFrames', 0)} of {pk.get('samples', 0)}, max {fmt(pk.get('maxShiftPt'))} pt</td>"
                    f"<td>{sc.get('shiftedFrames', 0)} of {sc.get('samples', 0)}, max {fmt(sc.get('maxShiftPt'))} pt</td>"
                    f"<td>{s.get('shown', 0)} ({s.get('unanimated', 0)}, {s.get('heldWhileMoving', 0)})</td>"
                    f"<td>{v.get('redrawn', 0)} ({v.get('animated', 0) + v.get('cellAnimationFrames', 0)})</td>"
                    f"<td>{p.get('appliesPerS')}</td><td>{fmt(p.get('applyMs', {}).get('p99'))}</td>"
                    f"<td>{fmt(mem.get('start'))} to {fmt(mem.get('end'))} (max {fmt(mem.get('max'))})</td>"
                    f"<td>{p.get('diskReadKB')} / {p.get('diskWriteKB')}</td><td>{p.get('cpuPercent')}</td></tr>")
            parts.append("</table></details>")
        for key in (case, case.split(" ")[0]):
            if key in videos:
                parts.append(video_html(videos[key]))
                break
    return "\n".join(parts)


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("runs", nargs="+", help="[LABEL=]PATH")
    ap.add_argument("--html")
    ap.add_argument("--title", default="Workspaces volatility bench")
    ap.add_argument("--video", action="append", default=[], help="CASE=PATH_OR_URL")
    ap.add_argument("--json", action="store_true", help="print the parsed results as JSON")
    args = ap.parse_args()
    runs = []
    for spec in args.runs:
        label, _, path = spec.partition("=") if "=" in spec and not os.path.exists(spec) else ("", "", spec)
        label = label or os.path.basename(path.rstrip("/")) or path
        runs.append((label, read_run(path)))
    if not any(r for _, r in runs):
        print("no VOLATILITY results found", file=sys.stderr)
        return 1
    if args.json:
        print(json.dumps({label: r for label, r in runs}, indent=1, sort_keys=True))
    else:
        print(text_report(runs))
    if args.html:
        videos = dict(v.split("=", 1) for v in args.video)
        with open(args.html, "w") as f:
            f.write(html_report(runs, args.title, videos))
        print(f"wrote {args.html}", file=sys.stderr)
    failed = any(r.get("error") for _, rs in runs for r in rs.values())
    return 2 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
