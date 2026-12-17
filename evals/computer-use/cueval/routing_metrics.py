# SPDX-License-Identifier: MIT
"""Conservative route counters from the agent's recorded MCP calls.

A direct call is evidence of a tool choice, not of an action's effect. Scripts
can combine several engines; do not infer their contents from their arguments.
"""

from __future__ import annotations


BROWSER_REPL = {"browser_repl_open", "browser_repl_eval", "browser_repl_list",
                "browser_repl_reset", "browser_repl_close", "browser_repl_guide"}
NATIVE_LOOKS = {"screenshot", "get_ui_tree"}
# run_codex replaces hyphens in MCP server names with underscores.
NATIVE_SERVERS = {"cmux-computer-use", "cmux_computer_use", "cua-driver", "cua_driver"}


def qualified_name(name: str) -> tuple[str, str]:
    if name.startswith("mcp__"):
        server, sep, tool = name[5:].partition("__")
    else:
        server, sep, tool = name.partition(".")
    return (server, tool) if sep else ("", name)


def route_summary(calls: list[dict]) -> dict:
    counts = dict(browser=0, native=0, opaque=0, other=0)
    switches = dict(browser_to_native=0, native_to_browser=0)
    previous_route = None
    previous_look = None
    repeated_unchanged = 0
    for call in calls:
        server, tool = qualified_name(call.get("name", ""))
        if server == "cmux" and tool in BROWSER_REPL:
            route = "browser"
        elif server == "cmux" and tool == "cmux_exec":
            route = "opaque"
        elif (server == "cmux" and tool.startswith("cu_")) or server in NATIVE_SERVERS:
            route = "native"
        else:
            route = "other"
        counts[route] += 1
        direct = route if route in ("browser", "native") else None
        if direct and previous_route and direct != previous_route:
            switches[f"{previous_route}_to_{direct}"] += 1
        previous_route = direct

        # Count only adjacent successful identical window-scoped reads where
        # the second result explicitly reported unchanged. Different arguments,
        # other machines, intervening calls and errors break the pair.
        args = call.get("args")
        look = None
        native_tool = tool[3:] if tool.startswith("cu_") else tool
        if (route == "native" and native_tool in NATIVE_LOOKS and isinstance(args, dict)
                and isinstance(args.get("window_id"), (str, int)) and args.get("window_id")
                and call.get("is_error") is False and call.get("result_text")):
            look = (server, native_tool, args)
        if look is not None and look == previous_look and call.get("unchanged") is True:
            repeated_unchanged += 1
        previous_look = look
    return {"route_calls": counts, "route_switches": switches,
            "adjacent_unchanged_native_reads": repeated_unchanged}
