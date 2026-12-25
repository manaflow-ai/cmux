# SPDX-License-Identifier: MIT
"""Concurrent read-only Computer Use observations of dedicated fixture windows."""
from __future__ import annotations

import argparse
import json
import math
import platform
import statistics
import threading
import time
import uuid
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from pathlib import Path

COUNTS = (1, 2, 4, 8, 16, 32)
SETUP_WORKERS = 8
CLEANUP_WORKERS = 8


def fixtures(manifest):
    app_id = manifest["app_id"]
    windows = manifest["windows"]
    if not isinstance(app_id, str) or not app_id.strip() or not isinstance(windows, list):
        raise ValueError("expected app_id and fixture windows")
    for field in ("title", "marker"):
        values = [w[field] for w in windows]
        if any(not isinstance(v, str) or not v.strip() for v in values) or len(set(values)) != len(values):
            raise ValueError(f"fixture {field}s must be nonempty and unique")
    return app_id, windows


def checked(result):
    if result.is_error or not isinstance(result.data, dict):
        raise ValueError("observation failed")
    return result.data


def resolve(client, prefix, app_id, title):
    data = checked(client.call(prefix + "list_windows", {"app_id": app_id}))
    matches = [w for w in data["windows"] if w.get("title") == title
               and w.get("app_id", "").casefold() == app_id.casefold()]
    if len(matches) != 1:
        raise ValueError("fixture window missing or ambiguous")
    window_id = matches[0].get("window_id", matches[0].get("id"))
    if window_id is None or not str(window_id):
        raise ValueError("fixture window has no ID")
    return str(window_id)


def initialize_bindings(pending, prefix, app_id):
    """Initialize independent clients and resolve each client's owned window."""
    def bind(item):
        client, fixture = item
        client.initialize()
        window = resolve(client, prefix, app_id, fixture["title"])
        return client, window, fixture["marker"]

    if len(pending) < 2:
        return [bind(item) for item in pending]
    with ThreadPoolExecutor(max_workers=min(SETUP_WORKERS, len(pending)),
                            thread_name_prefix="cu-setup") as pool:
        futures = [pool.submit(bind, item) for item in pending]
        # Join all admitted work before cleanup, including on failure.
        return [future.result() for future in futures]


def check_tree(data, window_id, marker, all_markers):
    if str(data.get("window_id")) != window_id or data.get("truncated") is not False:
        raise ValueError("wrong window or incomplete observation")
    stack = [data["root"]]
    found = set()
    while stack:
        node = stack.pop()
        name = node.get("name", "")
        if name in all_markers:
            found.add(name)
        stack.extend(node.get("children", []))
    if found != {marker}:
        raise ValueError("fixture marker missing or another fixture's marker present")


def nearest_rank(values, fraction):
    return sorted(values)[math.ceil(len(values) * fraction) - 1] if values else None


def measure(bindings, prefix, all_markers, rounds, timeout):
    """One client per session, one in-flight observation per client per round."""
    rows = []
    n = len(bindings)
    if n not in COUNTS or rounds < 2 or not math.isfinite(timeout) or timeout <= 0:
        raise ValueError("invalid benchmark dimensions")
    if len({window for _, window, _ in bindings}) != n or len({id(c) for c, _, _ in bindings}) != n:
        raise ValueError("each session needs a distinct client and window")
    with ThreadPoolExecutor(max_workers=n) as pool:
        for round_index in range(rounds):
            gate = threading.Barrier(n + 1, timeout=timeout)

            def observe(index, binding):
                client, window, marker = binding
                try:
                    gate.wait()
                    started = time.perf_counter_ns()
                    result = client.call(prefix + "get_ui_tree", {
                        "window_id": window, "format": "json", "full": True, "max_nodes": 5000,
                    }, timeout=timeout)
                    elapsed = (time.perf_counter_ns() - started) / 1e6
                    check_tree(checked(result), window, marker, all_markers)
                    return {"session": index, "ok": True, "ms": elapsed}
                except Exception as exc:
                    # No response bodies, screenshots, window titles or marker text in reports.
                    return {"session": index, "ok": False, "error": type(exc).__name__}

            futures = [pool.submit(observe, i, binding) for i, binding in enumerate(bindings)]
            start = time.perf_counter_ns()
            try:
                gate.wait()
            except threading.BrokenBarrierError:
                pass
            samples = [future.result() for future in futures]
            wall_ms = (time.perf_counter_ns() - start) / 1e6
            rows.append({"round": round_index, "wall_ms": wall_ms, "samples": samples})
    return rows


def summarize(rows):
    # First round and steady-state rounds are kept separate. Every attempted
    # observation remains in the denominator, even a refusal or timeout.
    def phase(part):
        samples = [s for r in part for s in r["samples"]]
        passed = [s["ms"] for s in samples if s["ok"]]
        seconds = sum(r["wall_ms"] for r in part) / 1000
        return {"attempted": len(samples), "completed": len(passed),
                "failed": len(samples) - len(passed),
                "successful_operations_per_second": len(passed) / seconds if seconds else None,
                "successful_p50_ms": statistics.median(passed) if passed else None,
                "successful_p95_ms": nearest_rank(passed, 0.95),
                "successful_p99_ms": nearest_rank(passed, 0.99)}
    return {"first_round": phase(rows[:1]), "steady": phase(rows[1:])}


def close_clients(clients):
    """Close each owned client once, overlapping independent process waits."""
    if len(clients) < 2:
        for client in clients:
            client.close()
        return

    claimed = set()
    errors = [None] * len(clients)
    lock = threading.Lock()

    def close_once(index):
        # A submit can enqueue a task and then fail to start a thread.
        # Claim the close inside the task, including the serial fallback.
        with lock:
            if index in claimed:
                return
            claimed.add(index)
        try:
            clients[index].close()
        except BaseException as exc:
            errors[index] = exc

    try:
        with ThreadPoolExecutor(max_workers=min(CLEANUP_WORKERS, len(clients))) as pool:
            for index in reversed(range(len(clients))):
                pool.submit(close_once, index)
    except (RuntimeError, OSError):
        # Thread admission can fail under pressure. Fall back after the
        # executor has joined any workers that did start.
        pass
    finally:
        for index in reversed(range(len(clients))):
            close_once(index)
    # ExitStack previously raised the last error in LIFO cleanup order.
    # Report the same classification independent of completion order.
    for error in errors:
        if error is not None:
            raise error


def main(argv=None):
    from .arms import load_arm, mcp_config
    from .mcp import McpClient

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--owned-fixtures", action="store_true", required=True,
                        help="confirm a dedicated test machine with owned, authorized fixture windows")
    parser.add_argument("--manifest", required=True, type=Path)
    parser.add_argument("--revision", required=True, help="installed product/helper revision")
    parser.add_argument("--sessions", type=int, choices=COUNTS)
    parser.add_argument("--rounds", type=int, default=20)
    parser.add_argument("--timeout", type=float, default=60)
    args = parser.parse_args(argv)
    if args.rounds < 2 or not math.isfinite(args.timeout) or args.timeout <= 0:
        parser.error("require at least two rounds and a positive finite timeout")
    app_id, windows = fixtures(json.loads(args.manifest.read_text(encoding="utf-8")))
    counts = (args.sessions,) if args.sessions else COUNTS
    if len(windows) < max(counts):
        parser.error("manifest needs one distinct owned fixture per requested session")
    markers = {w["marker"] for w in windows}
    arm = load_arm("cmux-cu")
    prefix = arm.get("tool_prefix", "")
    config = mcp_config(arm, {})["mcpServers"][arm["mcp"]["server_name"]]
    run = uuid.uuid4().hex
    failed = False
    cleanup_failed = False
    for n in counts:
        result = {"revision": args.revision, "platform": platform.platform(), "sessions": n,
                  "workload": "owned_fixture_full_tree", "rounds": args.rounds}
        if cleanup_failed:
            # A previous cell could have left clients running. Keep the matrix
            # complete without starting another potentially contaminated cell.
            result["setup_error"] = "PreviousCleanupError"
        else:
            try:
                with ExitStack() as cleanup:
                    clients = []
                    cleanup.callback(close_clients, clients)
                    try:
                        bindings = []
                        pending = []
                        for i, fixture in enumerate(windows[:n]):
                            env = {**config["env"], "ACPMUX_COMPUTER_USE_SESSION": f"cu-scale-{run}-{n}-{i}"}
                            client = McpClient([config["command"], *config["args"]], env=env)
                            clients.append(client)
                            pending.append((client, fixture))
                            if len(pending) == SETUP_WORKERS:
                                bindings.extend(initialize_bindings(pending, prefix, app_id))
                                pending.clear()
                        bindings.extend(initialize_bindings(pending, prefix, app_id))
                        rows = measure(bindings, prefix, markers, args.rounds, args.timeout)
                        summary = summarize(rows)
                        result.update(summary=summary, observations=rows)
                        failed |= any(phase["failed"] for phase in summary.values())
                    except Exception as exc:
                        result["setup_error"] = type(exc).__name__
            except Exception as exc:
                # Every created client gets its close attempt. Preserve
                # any completed observations and any earlier setup failure.
                result["cleanup_error"] = type(exc).__name__
                cleanup_failed = True
        failed |= "setup_error" in result or "cleanup_error" in result
        print(json.dumps(result), flush=True)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
