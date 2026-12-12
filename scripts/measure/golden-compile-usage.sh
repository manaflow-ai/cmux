#!/usr/bin/env bash
# Observe CPU and memory by build phase for one already-running macOS Actions job.
# Run under the runner account on the exact worker hosting that job:
#   cmux-ci run --class light --os macos --target-worker "$WORKER" --pin-strict --ref "$SHA" \
#     --script scripts/measure/golden-compile-usage.sh --arg "$RUN_ID" --arg "$JOB_ID"
# On a worker reached directly, stream with bash -s -- RUN_ID JOB_ID [--seconds N].
# CPU covers the runner tree. Memory includes identifiable detached compiler processes.
set -euo pipefail
exec python3 -u - "$@" <<'PYTHON'
import argparse
import ctypes
import json
import math
import os
import subprocess
import sys
import time
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path


def emit(event, **values):
    print(json.dumps({"at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
                      "event": event, **values}), flush=True)


def marker_identity(stat):
    return stat.st_dev, stat.st_ino, stat.st_mtime_ns


def job_marker(jobs, run, job):
    for path in jobs.glob("*/job.json"):
        try:
            with path.open() as source:
                metadata = json.load(source)
                identity = marker_identity(os.fstat(source.fileno()))
        except (OSError, ValueError):
            continue
        if str(metadata.get("run_id")) == str(run) and str(metadata.get("job_id")) == str(job):
            return path, identity, metadata
    raise ValueError(f"No live runner marker for Actions run {run}, job {job}")


def rusage_reader():
    lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib")
    lib.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    # rusage_info_v2: user/system at slots 2–3, footprint at 9 and reaped child user/system at 12–13.
    buffer = (ctypes.c_uint64 * 24)()
    timebase = (ctypes.c_uint32 * 2)()
    if lib.mach_timebase_info(ctypes.byref(timebase)) != 0 or timebase[1] == 0:
        raise OSError("mach_timebase_info failed")
    tick_seconds = timebase[0] / timebase[1] / 1e9

    def read(pid):
        if lib.proc_pid_rusage(pid, 2, ctypes.byref(buffer)) != 0:
            return None
        own_cpu = (buffer[2] + buffer[3]) * tick_seconds
        child_cpu = (buffer[12] + buffer[13]) * tick_seconds
        return own_cpu, child_cpu, buffer[9]

    return read


def process_sample(root, workspace, read_rusage):
    processes, children = {}, defaultdict(list)
    output = subprocess.check_output(["ps", "-Axww", "-o", "pid=,ppid=,rss=,command="], text=True)
    for line in output.splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4 or not fields[2].isdigit():
            continue
        pid, parent, rss_kib = map(int, fields[:3])
        command = fields[3]
        processes[pid] = Path(command.split(None, 1)[0]).name, command, rss_kib * 1024
        children[parent].append(pid)

    if root not in processes or workspace not in processes[root][1]:
        return None
    tree = [root]
    for pid in tree:
        tree.extend(children[pid])

    build_tools = {"swift-frontend", "swift-driver", "swiftc", "clang", "clang++", "rustc", "ld"}
    detached = {
        pid for pid, (exe, command, _) in processes.items()
        if exe in build_tools and workspace + "/" in command
    }.difference(tree)
    names = {processes[pid][0] for pid in tree + list(detached)}
    stage = "other"
    for label, tool in [("xcode", "xcodebuild"), ("rust", "cargo"), ("checkout", "git-remote-https")]:
        if tool in names:
            stage = label
            break

    cpu, footprint, missing = 0, 0, 0
    for pid in tree + list(detached):
        usage = read_rusage(pid)
        if usage is None:  # Includes short-lived processes that exited after ps.
            missing += 1
            continue
        own, reaped, physical_bytes = usage
        if pid not in detached:
            cpu += own + reaped
        footprint += physical_bytes
    return {"stage": stage, "rss_bytes": sum(processes[p][2] for p in tree + list(detached)),
            "footprint_bytes": footprint, "worker_cpu_seconds": cpu, "unread": missing,
            "workspace_matched_detached": len(detached)}


def main():
    parser = argparse.ArgumentParser(description="Sample CPU and memory of a live macOS golden compile")
    parser.add_argument("run_id", type=int)
    parser.add_argument("job_id", type=int)
    parser.add_argument("--jobs-dir", type=Path, default=Path.home() / "sched-mac-asker/jobs")
    parser.add_argument("--seconds", type=int, default=3600)
    args = parser.parse_args()
    if args.seconds < 1:
        parser.error("--seconds must be positive")
    if sys.platform != "darwin":
        parser.error("the runner must be macOS")
    try:
        marker, identity, metadata = job_marker(args.jobs_dir, args.run_id, args.job_id)
    except ValueError as exc:
        parser.error(str(exc))
    root, workspace = metadata["pid"], metadata["runner_dir"]
    read_rusage = rusage_reader()
    emit("start", run_id=args.run_id, job_id=args.job_id, grant=metadata["size"], runner_pid=root)
    start = time.monotonic()
    baseline = None
    samples = defaultdict(int)
    cores = defaultdict(list)
    footprints = defaultdict(int)
    rss = defaultdict(int)
    while (now := time.monotonic()) - start < args.seconds:
        try:
            if marker_identity(marker.stat()) != identity:
                break
        except FileNotFoundError:
            break
        sample = process_sample(root, workspace, read_rusage)
        if sample is None:
            break
        stage = sample["stage"]
        samples[stage] += 1
        footprints[stage] = max(footprints[stage], sample["footprint_bytes"])
        rss[stage] = max(rss[stage], sample["rss_bytes"])
        if sample["unread"] == 0:
            total = sample["worker_cpu_seconds"]
            if baseline is None or baseline[2] > total:
                baseline = now, stage, total
            elif now - baseline[0] >= 8:
                sample["interval_seconds"] = round(now - baseline[0], 2)
                sample["interval_stage"] = stage if baseline[1] == stage else "mixed"
                sample["worker_cores"] = round((total - baseline[2]) / (now - baseline[0]), 2)
                cores[sample["interval_stage"]].append(sample["worker_cores"])
                baseline = now, stage, total
        emit("sample", **sample)
        time.sleep(4)

    summary = {}
    for stage in sorted(samples.keys() | cores.keys()):
        intervals = sorted(cores[stage])
        summary[stage] = {
            "sample_count": samples[stage],
            "cpu_intervals": len(intervals),
            "worker_cores_p90": intervals[math.ceil(len(intervals) * .9) - 1] if intervals else None,
            "worker_cores_peak": max(intervals, default=None),
            "footprint_bytes_peak": footprints.get(stage),
            "rss_bytes_peak": rss.get(stage),
        }
    emit("end", stages=summary, time_limit_reached=time.monotonic() - start >= args.seconds)
    return 0 if samples else 1


if __name__ == "__main__":
    sys.exit(main())
PYTHON
