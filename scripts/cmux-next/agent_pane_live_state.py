"""Readiness checks for the live agent-pane harness."""

import os


def settled_topology(snapshot):
    topology = snapshot.get("topology") if isinstance(snapshot, dict) else None
    if isinstance(topology, dict) and topology.get("loaded") and not topology.get("settling"):
        return topology
    return None


def focused_pane(topology):
    pane_id = (topology.get("focus") or {}).get("pane") if topology else None
    return pane_id if pane_id and pane_id != "pane_chrome" else None


def terminal_at_cwd(topology, cwd):
    for workspace in (topology or {}).get("workspaces", []):
        for screen in workspace.get("screens", []):
            for pane in screen.get("panes", []):
                for tab in pane.get("tabs", []):
                    if tab.get("terminal") and tab.get("cwd") == cwd:
                        return pane["id"], tab["id"]
    return None


def daemon_log_diagnostics(path, start):
    """Classify recent startup failures without exporting log lines or their arguments."""
    try:
        with open(path, "rb") as log:
            end = log.seek(0, os.SEEK_END)
            log.seek(max(start if start <= end else 0, end - 65536))
            recent = log.read(65536).lower()
    except OSError:
        return []

    markers = {
        "start_refused": (b"daemon refused to start", b"refused to start a daemon"),
        "peer_refused": (b"did not pass the server peer check",),
        "exited_before_ready": (b"the daemon exited before it was ready",),
        "dynamic_loader": (b"library not loaded:", b"symbol not found:"),
        "executable_architecture": (b"bad cpu type in executable",),
        "permission_denied": (b"permission denied", b"operation not permitted"),
        "path_missing": (b"no such file or directory",),
        "address_in_use": (b"address already in use",),
    }
    return [name for name, phrases in markers.items() if any(phrase in recent for phrase in phrases)]


def daemon_route_matches(route, home, socket_path):
    def matches(key, expected):
        actual = route.get(key) if isinstance(route, dict) else None
        return bool(isinstance(actual, str) and os.path.isabs(actual)
                    and os.path.realpath(actual) == os.path.realpath(expected))

    return matches("home", home), matches("socket_path", socket_path)


def daemon_status(reply):
    status = reply.get("result") if isinstance(reply, dict) else None
    return status if isinstance(status, dict) and status.get("pid") else None


def matches_harness(harness, target):
    return isinstance(harness, str) and (harness == target or harness.startswith(target + "-"))


def switched_chat(chat, previous_session, target):
    if (chat and chat.get("connection") == "connected"
            and chat.get("sessionId") and chat["sessionId"] != previous_session
            and matches_harness(chat.get("harness"), target)):
        return chat
    return None


def ready_latency_ms(ready, started, finished, *, warmed=True):
    return round((finished - started) * 1000) if ready and warmed else None
