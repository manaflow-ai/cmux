"""Readiness checks for the live agent-pane harness."""

import os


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
