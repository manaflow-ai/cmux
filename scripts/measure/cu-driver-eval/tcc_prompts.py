#!/usr/bin/env python3
"""Reads the guest's tcc.log (log show, subsystem com.apple.TCC) and names every request that puts a macOS
permission prompt in front of the screen: the app and the service.

  tcc_prompts.py tcc.log [results.jsonl]   prints JSON {"prompts": [...], "candidates": [...]}; exits 6 when a
                                           prompt was asked for, 0 when none

A prompt is a tccd request that is not a preflight and ends in authValue 1 (not determined): tccd then shows the
alert. A preflight (Safari's WebKit GPU process asks about the microphone on every page, answered 0) never shows
one. When results.jsonl holds a trial that ended in cause=system_alert, requests that ended not determined at all
are listed as candidates, since the prompt that trial saw has to be one of them.
Run 20 (2026-12-16): the Nightly's screen-sharing helper asked for the microphone right after SCShareableContent
and a prompt for "cmux NIGHTLY" stopped trial t0; Safari's preflights were silent.
"""
import json
import re
import sys

CTX = re.compile(r"tccd\[(\d+):[0-9a-f]+\].*AUTHREQ_CTX: msgID=([\d.]+).*service=(kTCCService\w+), preflight=(\w+)")
ATTR = re.compile(r"tccd\[(\d+):[0-9a-f]+\].*AUTHREQ_ATTRIBUTION: msgID=([\d.]+), attribution=\{(.*)")
RESULT = re.compile(r"tccd\[(\d+):[0-9a-f]+\].*AUTHREQ_RESULT: msgID=([\d.]+), authValue=(\d+)")
IDENT = re.compile(r"(responsible|accessing|requesting)=\{TCCDProcess: identifier=([^,]+),")


def app_of(attribution):
    found = {role: ident for role, ident in IDENT.findall(attribution)}
    return found.get("responsible") or found.get("accessing") or found.get("requesting") or "unknown"


def scan(lines):
    """Yield (app, service, preflight, authValue) per tccd decision."""
    pending = {}
    for line in lines:
        m = CTX.search(line)
        if m:
            pending[(m[1], m[2])] = {"service": m[3], "preflight": m[4] in ("yes", "true"), "app": "unknown"}
            continue
        m = ATTR.search(line)
        if m and (m[1], m[2]) in pending:
            pending[(m[1], m[2])]["app"] = app_of(m[3])
            continue
        m = RESULT.search(line)
        if m and (m[1], m[2]) in pending:
            row = pending.pop((m[1], m[2]))
            yield row["app"], row["service"], row["preflight"], int(m[3])


def detect(lines, results_lines=()):
    prompts, candidates = {}, {}
    for app, service, preflight, value in scan(lines):
        if value != 1:
            continue
        bucket = candidates if preflight else prompts
        bucket[(app, service)] = bucket.get((app, service), 0) + 1
    alerted = False
    for line in results_lines:
        try:
            alerted = alerted or json.loads(line).get("cause") == "system_alert"
        except ValueError:
            pass

    def rows(d):
        return [{"app": a, "service": s, "requests": n} for (a, s), n in sorted(d.items())]

    return {"prompts": rows(prompts), "candidates": rows(candidates) if alerted else []}


def main(argv):
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    with open(argv[0], errors="replace") as f:
        lines = f.read().splitlines()
    results = open(argv[1]).read().splitlines() if len(argv) > 1 else []
    out = detect(lines, results)
    print(json.dumps(out))
    if out["prompts"]:
        print("; ".join(f'{p["app"]} asked for {p["service"]} x{p["requests"]}' for p in out["prompts"]), file=sys.stderr)
    return 6 if out["prompts"] else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
