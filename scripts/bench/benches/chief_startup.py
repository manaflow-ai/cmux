"""Chief/composer ACP start-path timings, imported from chief-vs-composer-start.py.

Run the model-spending probe explicitly, then import its JSONL:
  python3 scripts/measure/chief-vs-composer-start.py ab --harness antigravity > /tmp/start.jsonl
  scripts/bench/cmux-bench chief-startup --import /tmp/start.jsonl --build local --host anywhere

Each path/harness gets separate rows; thinking and visible text are separate metrics.
Use --arg path=chief-legacy and --arg path=chief for two imports to compare one arm
with cmux-bench compare; the chosen path is recorded in the run notes.
This is create-to-output over ACP, not UI select/send-to-render latency.
"""
from __future__ import annotations

import json
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context


class ChiefStartup(Bench):
    name = "chief-startup"
    summary = "Chief vs composer ACP create to first output and visible text, by harness and path"
    units = "ms, count"
    owner = "chat startup"
    hosts = ("anywhere",)
    harness = "scripts/measure/chief-vs-composer-start.py"
    version = "1"

    def run(self, ctx: Context) -> None:
        raise BenchError("chief-startup spends model calls: run the probe explicitly, then --import its JSONL")

    def ingest(self, ctx: Context, path: Path) -> None:
        groups = {}
        selected = ctx.arg("path")
        if selected:
            ctx.notes.append(f"chief-startup: selected ACP path {selected}")
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if not isinstance(row, dict) or "path" not in row or "run" not in row:
                continue
            if selected and row["path"] != selected:
                continue
            # Failed requests keep their harness too; never merge failure rows across models.
            key = (row["path"], row.get("harness", "unknown"), row.get("model") or "default",
                   row.get("effort") or "default")
            groups.setdefault(key, []).append(row)
        if not groups:
            raise BenchError(f"chief-startup: no probe rows in {path}")
        for (route, harness, model, effort), rows in sorted(groups.items()):
            labels = {"harness": harness, "model": model, "effort": effort}
            if not selected:
                labels["path"] = route
            ok = [r for r in rows if "error" not in r]
            ctx.row("failed_runs", len(rows) - len(ok), "count", n=len(rows), labels=labels)
            ctx.row("missing_text", sum(r.get("first_text_ms") is None for r in ok),
                    "count", n=len(ok) or None, labels=labels)
            for metric in ("new_ms", "ttft_ms", "first_text_ms", "turn_ms"):
                ctx.row(metric, samples=[r[metric] for r in ok if r.get(metric) is not None],
                        labels=labels)


BENCH = ChiefStartup()
