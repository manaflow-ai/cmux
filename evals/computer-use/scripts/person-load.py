# SPDX-License-Identifier: MIT
"""CPU contention control for the synthetic person; no agents or product input."""

import argparse
import json
import multiprocessing as mp
import os
from pathlib import Path
import platform
import random
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "fixtures"))


def burn(ready, start, stop, receipts, index):
    ready.set()
    if not start.wait(30):
        return
    # Bounded chunks keep cleanup responsive even at high worker counts.
    value = 1
    chunks = 0
    cpu_start = time.process_time_ns()
    deadline = time.monotonic() + 90
    while not stop.is_set() and time.monotonic() < deadline:
        for _ in range(4096):
            value = (value * 1664525 + 1013904223) & 0xFFFFFFFF
        chunks += 1
    # Each worker owns two slots. Read only after its process exits.
    receipts[2 * index] = chunks
    receipts[2 * index + 1] = time.process_time_ns() - cpu_start


def summarize_receipts(receipts, exitcodes, elapsed_ns):
    rows = [
        {"chunks": receipts[2 * i], "cpu_ns": receipts[2 * i + 1], "exitcode": code}
        for i, code in enumerate(exitcodes)
    ]
    complete = [r for r in rows if r["exitcode"] == 0 and r["chunks"] > 0 and r["cpu_ns"] > 0]
    cpu_ns = sum(r["cpu_ns"] for r in complete)
    return {"worker_receipts": rows, "workers_with_work": len(complete),
            "worker_cpu_seconds": round(cpu_ns / 1_000_000_000, 6),
            "worker_cpu_equivalents": round(cpu_ns / elapsed_ns, 3) if elapsed_ns > 0 else None,
            "work_receipts_ok": len(complete) == len(rows)}


def trial(workers, duration_ms, interval_ms):
    from fixture_app import Person

    ctx = mp.get_context("spawn")
    start, stop = ctx.Event(), ctx.Event()
    receipts = ctx.Array("Q", workers * 2, lock=False)
    processes, readiness = [], []
    person = None
    with tempfile.TemporaryDirectory() as directory:
        state = Path(directory) / "person.json"
        try:
            for index in range(workers):
                ready = ctx.Event()
                proc = ctx.Process(target=burn, args=(ready, start, stop, receipts, index), daemon=True)
                proc.start()
                processes.append(proc)
                readiness.append(ready)
            deadline = time.monotonic() + 30
            for ready in readiness:
                if not ready.wait(max(0, deadline - time.monotonic())):
                    raise RuntimeError("CPU worker did not reach the start barrier")
            person = Person(argparse.Namespace(mode="person", title="CPU control", state=str(state),
                            wm_class="CuEvalPersonLoad", geometry="420x260+20+20",
                            type_interval_ms=interval_ms))
            root = person.root
            root.update()
            person.text.focus_force()
            root.update()
            if root.focus_get() is not person.text:
                raise RuntimeError("person fixture did not acquire focus")
            Path(str(state) + ".armed").touch()
            t0 = time.monotonic_ns()
            start.set()
            person.tick()
            root.after(duration_ms, root.quit)
            root.mainloop()
            end = time.monotonic_ns()
            live_workers = sum(proc.is_alive() for proc in processes)
            stop.set()
            person.save()
            result = json.loads(state.read_text())
            cadence = result["typing_cadence"]
            trailing_ms = ((end - cadence["last_tick_ns"]) / 1_000_000
                           if cadence["last_tick_ns"] is not None else None)
            deadline = time.monotonic() + 5
            for proc in processes:
                proc.join(timeout=max(0, deadline - time.monotonic()))
            # Do not read any slot still owned by a live process.
            if any(proc.exitcode is None for proc in processes):
                raise RuntimeError("CPU worker did not finish after stop")
            work = summarize_receipts(receipts, [proc.exitcode for proc in processes], end - t0)
            ok = (cadence["samples"] >= 2 and result["typing_intact"]
                  and not result["typing_corrupted"] and result["has_focus"]
                  and result["focus_lost"] == 0 and not result["keys_received"]
                  and result["pointer_events_received"] == 0 and live_workers == workers
                  and work["work_receipts_ok"])
            return {"ok": bool(ok), "workers": workers, "live_workers_at_finish": live_workers,
                    "elapsed_ms": round((end - t0) / 1_000_000, 3),
                    "typing_samples": cadence["samples"], "typed_characters": len(result["typed"]),
                    "mean_gap_ms": cadence["mean_gap_ms"], "max_gap_ms": cadence["max_gap_ms"],
                    "trailing_gap_ms": round(trailing_ms, 3) if trailing_ms is not None else None,
                    "gaps_at_least_two_periods": cadence["gaps_at_least_two_periods"],
                    "typing_intact": result["typing_intact"] and not result["typing_corrupted"],
                    "focus_lost": result["focus_lost"], "has_focus": result["has_focus"],
                    "keys_leaked": len(result["keys_received"]),
                    "pointer_events_leaked": result["pointer_events_received"], **work}
        finally:
            stop.set()
            start.set()
            for proc in processes:
                proc.join(timeout=1)
                if proc.is_alive():
                    proc.terminate()
                    proc.join(timeout=2)
            if person is not None:
                person.root.destroy()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--disposable-display", action="store_true", required=True,
                   help="confirm this is a dedicated test desktop, never a person's desktop")
    p.add_argument("--workers", type=int, nargs="+", default=[0, 1, 2, 4, 8, 16, 32])
    p.add_argument("--duration-ms", type=int, default=3000)
    p.add_argument("--interval-ms", type=int, default=120)
    p.add_argument("--repeats", type=int, default=3)
    p.add_argument("--seed", type=int, default=0)
    args = p.parse_args()
    if (len(set(args.workers)) != len(args.workers) or len(args.workers) > 33
            or any(n < 0 or n > 32 for n in args.workers)
            or not 1 <= args.repeats <= 10 or not 100 <= args.interval_ms <= 1000
            or not 5 * args.interval_ms <= args.duration_ms <= 30_000):
        p.error("unique workers 0..32, repeats 1..10, interval 100..1000 ms, duration 5 intervals..30 s")
    rng = random.Random(args.seed)
    ok = True
    for repeat in range(args.repeats):
        order = list(args.workers)
        rng.shuffle(order)
        for workers in order:
            try:
                row = trial(workers, args.duration_ms, args.interval_ms)
            except Exception as exc:
                row = {"ok": False, "workers": workers, "error": f"{type(exc).__name__}: {exc}"}
            row.update(kind="synthetic_cpu_control", repeat=repeat, seed=args.seed,
                       platform=platform.system(), logical_cpus=os.cpu_count(),
                       requested_duration_ms=args.duration_ms, interval_ms=args.interval_ms)
            print(json.dumps(row), flush=True)
            ok = bool(row["ok"]) and ok
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
