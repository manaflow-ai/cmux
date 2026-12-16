# SPDX-License-Identifier: MIT
"""Read-only accessibility-tree benchmark through the normal cmux MCP path."""
from __future__ import annotations

import argparse
import json
import math
import platform
import statistics
import time

def checked(result):
    if result.is_error or not isinstance(result.data, dict):
        raise RuntimeError("MCP observation failed or returned unexpected data")
    return result.data


def snapshot(data, prefix, min_nodes, min_markers, expect_truncated):
    if data.get("truncated") is not expect_truncated:
        raise ValueError("unexpected tree truncation")
    stack = [data["root"]]
    ids = set()
    markers = {}
    while stack:
        node = stack.pop()
        ident = node["id"]
        if not isinstance(ident, str) or not ident or ident in ids:
            raise ValueError("missing or repeated element ID")
        ids.add(ident)
        name = node.get("name", "")
        if name.startswith(prefix):
            if name in markers:
                raise ValueError("fixture marker is ambiguous")
            markers[name] = ident
        stack.extend(reversed(node.get("children", [])))
    if len(ids) < min_nodes or len(markers) < min_markers:
        raise ValueError("tree or marker coverage below requested minimum")
    return len(ids), markers


def benchmark(client, prefix, window_id, args):
    durations = []
    counts = []
    previous = None
    for _ in range(args.samples + 1):
        start = time.perf_counter_ns()
        response = client.call(prefix + "get_ui_tree", {
            "window_id": window_id, "format": "json", "max_nodes": args.max_nodes,
        }, timeout=args.timeout)
        elapsed = (time.perf_counter_ns() - start) / 1_000_000
        data = checked(response)
        if str(data.get("window_id")) != window_id:
            raise ValueError("observation belongs to a different window")
        count, markers = snapshot(data, args.marker_prefix, args.min_nodes,
                                  args.min_markers, args.expect_truncated)
        if previous is not None and markers != previous:
            raise ValueError("unchanged fixture marker IDs or coverage changed")
        previous = markers
        counts.append(count)
        durations.append(elapsed)
    repeated = sorted(durations[1:])
    return {
        "first_observation_ms": durations[0],
        "repeated_p50_ms": statistics.median(repeated),
        "repeated_p95_ms": repeated[math.ceil(0.95 * len(repeated)) - 1],
        "samples_ms": durations,
        "nodes_per_sample": counts,
        "stable_markers": len(previous),
        "truncated": args.expect_truncated,
        "max_nodes": args.max_nodes,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--title", required=True, help="exact title of dedicated fixture window")
    parser.add_argument("--app-id", required=True, help="app_id of dedicated fixture")
    parser.add_argument("--revision", required=True, help="revision of installed cmux under test")
    parser.add_argument("--marker-prefix", default="CU AX fixture item ")
    parser.add_argument("--min-nodes", type=int, required=True)
    parser.add_argument("--min-markers", type=int, required=True)
    parser.add_argument("--max-nodes", type=int, default=5000, choices=range(1, 5001),
                        metavar="1..5000")
    parser.add_argument("--samples", type=int, default=30)
    parser.add_argument("--timeout", type=float, default=60)
    parser.add_argument("--expect-truncated", action="store_true")
    args = parser.parse_args()
    if (args.samples < 1 or not math.isfinite(args.timeout) or args.timeout <= 0
            or not 1 <= args.min_markers <= args.min_nodes <= args.max_nodes
            or not args.marker_prefix or not args.title or not args.app_id):
        parser.error("invalid sample, timeout, or coverage requirements")
    from .arms import load_arm, mcp_config
    from .mcp import McpClient

    arm = load_arm("cmux-cu")
    config = mcp_config(arm, {})["mcpServers"][arm["mcp"]["server_name"]]
    prefix = arm.get("tool_prefix", "")
    client = McpClient([config["command"], *config["args"]], env=config["env"])
    try:
        client.initialize()
        data = checked(client.call(prefix + "list_windows", {"app_id": args.app_id}))
        matches = [w for w in data["windows"]
                   if w.get("title") == args.title
                   and w.get("app_id", "").casefold() == args.app_id.casefold()]
        if len(matches) != 1:
            raise ValueError("expected exactly one matching fixture window")
        window_id = matches[0].get("window_id", matches[0].get("id"))
        if window_id is None:
            raise ValueError("fixture window has no ID")
        report = benchmark(client, prefix, str(window_id), args)
        report.update(revision=args.revision, os=platform.platform(),
                      app_id=args.app_id, fixture_title=args.title)
        print(json.dumps(report, indent=2))
    finally:
        client.close()


if __name__ == "__main__":
    main()
