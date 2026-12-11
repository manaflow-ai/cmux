"""png-off-main: how long a PNG encode blocks the main thread, on main (before) vs detached (after), idle and under
memory pressure (hang-watch 3cbda935f7). Harness: scripts/measure/png-off-main.sh (no app, no build)."""
import re
import statistics
from pathlib import Path

from benchlib.bench import Bench, BenchError

LINE = re.compile(r"PNG-OFF-MAIN arm=(before|after) pressure=(\w+) ms=([0-9.]+)")
MACHINE = re.compile(r"PNG-OFF-MAIN-MACHINE (\S+) (\S+) (\S+)")


class PNGOffMain(Bench):
    name = "png-off-main"
    summary = "longest main-thread block of a 2800x1800 PNG encode: on main vs detached, idle and under memory pressure"
    units = "ms"
    owner = "cmux NEXT main-thread hangs"
    hosts = ("fleet",)
    harness = "scripts/measure/png-off-main.sh"
    version = "1"
    self_normalizing = True  # both arms in one process, interleaved

    def run(self, ctx) -> None:
        args = [f"runs={ctx.arg('runs') or 20}"] + ([f"size={ctx.arg('size')}"] if ctx.arg("size") else [])
        result = ctx.fleet_step(self.harness, args, None, step_class="light", labels=(), measurement=False,
                                timeout=1800)
        if result.exit_code:
            raise BenchError(f"png-off-main failed on fleet job {result.job_id}: {result.log_path}")
        self.ingest(ctx, result.log_path, worker=result.worker)

    def ingest(self, ctx, path, *, worker: str | None = None) -> None:
        text = Path(path).read_text(encoding="utf-8", errors="replace")
        samples: dict[tuple[str, str], list[float]] = {}
        for m in LINE.finditer(text):
            samples.setdefault((m.group(1), m.group(2)), []).append(float(m.group(3)))
        if not samples:
            raise BenchError(f"{path}: no PNG-OFF-MAIN rows")
        machine = MACHINE.search(text)
        ctx.host.update({"role": "fleet", "name": worker or (machine.group(1) if machine else None)})
        if machine:
            ctx.notes.append(f"{machine.group(1)}, {machine.group(2).replace('_', ' ')}, macOS {machine.group(3)}")
        for (arm, pressure), values in sorted(samples.items()):
            ctx.row("main_blocked_ms", statistics.median(values), "ms", better="lower", samples=values,
                    n=len(values), labels={"arm": arm, "pressure": pressure})


BENCH = PNGOffMain()
