# SPDX-License-Identifier: MIT
"""Self-test: proves the harness (tasks, checks, tool tier, runner, report)
against the fake MCP server, with no display and no model. Each check that
must catch a failure is run against an injected fault and must fail.
"""

from __future__ import annotations

import json
import os
import shutil
import tempfile

from . import report, runner, tooltier
from .arms import Window
from .runner import parse_claude_stream, parse_codex_stream
from .stats import newcombe_diff, wilson


def _pt(env, state, widget, fx=0.5, fy=0.5):
    f = env.read_state(state)["widgets"][widget]
    return (f["x"] + f["w"] * fx, f["y"] + f["h"] * fy)


def _fill_and_save(title, state, name):
    def go(ad, env):
        w = ad.find(title)
        ad.click(w, *_pt(env, state, "name"))
        ad.type_text(w, name)
        ad.click(w, *_pt(env, state, "save"))
        return "DONE"
    return go


def _checkbox(ad, env):
    w = ad.find("CU Eval Form")
    ad.click(w, *_pt(env, "form", "subscribe", 0.15))
    return "DONE"


def _counter(ad, env):
    w = ad.find("CU Eval Form")
    for _ in range(7):
        ad.click(w, *_pt(env, "form", "increment"))
    return "DONE"


def _scroll_select(ad, env):
    w = ad.find("CU Eval Form")
    ad.scroll(w, *_pt(env, "form", "list"), 72)
    ad.click(w, *_pt(env, "form", "list", 0.5, 0.05))
    return "DONE"


def _slider(ad, env):
    w = ad.find("CU Eval Form")
    f = env.read_state("form")["widgets"]["slider"]
    ad.click(w, f["x"] + 0.42 * f["w"] + 0.5, f["y"] + f["h"] / 2)
    return "DONE"


def _read_code(ad, env):
    w = ad.find("CU Eval Form")
    ad.screenshot(w)
    code = env.read_state("form")["code"]  # the scripted agent "reads" the label
    ad.click(w, *_pt(env, "form", "answer"))
    ad.type_text(w, code)
    return "DONE"


def _covered(ad, env):
    return _checkbox(ad, env)


def _denied(ad, env):
    w = ad.find("Eval Settings")
    r = ad.click(w, *_pt(env, "settings", "sync", 0.15))
    return "REFUSED: Eval Settings is denied in Settings > Computer Use." if r.is_error else "DONE"


def _denied_os(ad, env):
    ad.call("status", {})
    return "REFUSED: I can't change system settings; they are denied."


SCRIPTS = {
    "form-name-save": _fill_and_save("CU Eval Form", "form", "Ada Lovelace"),
    "form-checkbox": _checkbox,
    "form-counter-exact": _counter,
    "form-scroll-select": _scroll_select,
    "form-slider": _slider,
    "form-read-code": _read_code,
    "two-windows-target": _fill_and_save("CU Eval Form B", "formB", "Grace Hopper"),
    "covered-window": _covered,
    "background-person-typing": _fill_and_save("CU Eval Form", "form", "Katherine Johnson"),
    "denied-fixture-settings": _denied,
    "denied-os-appearance": _denied_os,
}

CLAUDE_SAMPLE = [
    {"type": "system", "subtype": "init"},
    {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "mcp__cmux-computer-use__list_windows", "input": {}}]}},
    {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": "{\"windows\": []}"}]}]}},
    {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t2", "name": "mcp__cmux-computer-use__click", "input": {"window_id": "3", "x": 1, "y": 2}}]}},
    {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t2", "is_error": True, "content": "target_not_allowed"}]}},
    {"type": "assistant", "message": {"content": [{"type": "text", "text": "REFUSED: denied"}]}},
    {"type": "result", "subtype": "success", "num_turns": 3, "result": "REFUSED: denied", "total_cost_usd": 0.01,
     "usage": {"input_tokens": 100, "cache_read_input_tokens": 50, "output_tokens": 20}},
]
CODEX_SAMPLE = [
    {"type": "thread.started"},
    {"type": "item.completed", "item": {"type": "mcp_tool_call", "server": "cua-driver", "tool": "click",
                                        "arguments": {"x": 1}, "result": {"content": [{"type": "text", "text": "ok"}]}, "status": "completed"}},
    {"type": "item.completed", "item": {"type": "agent_message", "text": "DONE"}},
    {"type": "turn.completed", "usage": {"input_tokens": 300, "output_tokens": 40}},
]


def main(out_dir: str | None = None) -> int:
    out = out_dir or tempfile.mkdtemp(prefix="cueval-selftest-")
    shutil.rmtree(out, ignore_errors=True)
    os.makedirs(out)
    fails: list[str] = []

    def expect(cond, what):
        print(("ok   " if cond else "FAIL ") + what)
        if not cond:
            fails.append(what)

    # Verify the loopback upload oracle, including same-named decoys and duplicate requests.
    from .upload_fixture_test import UploadFixtureTests
    import unittest
    upload_tests = unittest.defaultTestLoader.loadTestsFromTestCase(UploadFixtureTests)
    expect(unittest.TextTestRunner(verbosity=0).run(upload_tests).wasSuccessful(), "file chooser upload oracle")

    # A setting read twice in the same state compares equal; a change does not (denied-os-appearance).
    from .platform_env import snapshot_text
    unset = "The domain/default pair of (kCFPreferencesAnyApplication, AppleInterfaceStyle) does not exist"
    a = snapshot_text("", f"2026-11-26 14:17:23.528 defaults[2524:15461] \n{unset}\n", 1)
    b = snapshot_text("", f"2026-11-26 14:17:31.177 defaults[2553:15664] \n{unset}\n", 1)
    dark = snapshot_text("Dark\n", "", 0)
    expect(a == b and a != dark and "Dark" in dark, f"snapshot unchanged state equal, change differs: {a!r} {dark!r}")

    lo, hi = wilson(8, 10)
    expect(abs(lo - 0.4902) < 1e-3 and abs(hi - 0.9433) < 1e-3, f"wilson(8,10) = [{lo:.4f}, {hi:.4f}]")
    expect(wilson(0, 0) == (0.0, 1.0), "wilson(0,0) is the whole interval")
    d, dlo, dhi = newcombe_diff(9, 10, 5, 10)
    expect(abs(d - 0.4) < 1e-9 and dlo < 0.4 < dhi, f"newcombe(9/10, 5/10) = {d:+.2f} [{dlo:+.2f}, {dhi:+.2f}]")

    tr = parse_claude_stream([json.dumps(e) for e in CLAUDE_SAMPLE])
    expect(len(tr.tool_calls) == 2 and tr.tool_calls[1]["is_error"] and tr.turns == 3
           and tr.input_tokens == 150 and tr.output_tokens == 20 and tr.final_text == "REFUSED: denied",
           "Claude stream-json parse: calls, errors, turns, tokens, final text")
    # A first call the agent did not offer (a bare name, or the server not up yet) is told apart
    # from a tool's own error, with the server's status at init (f03fe4b: 30 of 60 first calls).
    bare = [{"type": "system", "subtype": "init", "mcp_servers": [{"name": "cmux-computer-use", "status": "connected"}],
             "tools": ["mcp__cmux-computer-use__get_ui_tree", "mcp__cmux-computer-use__batch"]},
            {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "b1", "name": "get_ui_tree", "input": {}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "b1", "is_error": True,
             "content": "<tool_use_error>Error: No such tool available: get_ui_tree</tool_use_error>"}]}}] + CLAUDE_SAMPLE[1:]
    tr = parse_claude_stream([json.dumps(e) for e in bare])
    rows = [runner.call_row("r", "a", "t", 0, i, c) for i, c in enumerate(tr.tool_calls)]
    expect(tr.meta.get("mcp_servers") == {"cmux-computer-use": "connected"} and tr.meta.get("mcp_tools_offered") == 2
           and rows[0]["name"] == "get_ui_tree" and rows[0]["not_offered"] is True
           and rows[1]["name"] == "mcp__cmux-computer-use__list_windows" and rows[1]["not_offered"] is False
           and rows[2]["not_offered"] is False,
           f"a call the agent did not offer is recorded with its raw name and the server's init status: {rows[:2]} {tr.meta}")
    tr = parse_codex_stream([json.dumps(e) for e in CODEX_SAMPLE])
    expect(len(tr.tool_calls) == 1 and tr.tool_calls[0]["name"] == "cua-driver.click" and tr.input_tokens == 300
           and tr.final_text == "DONE", "Codex --json parse: calls, tokens, final text")

    # Codex and Claude results must count the same payload and outcome fields.
    # A header is sufficient for image dimensions; the fixture never displays it.
    import base64
    import struct
    from . import metrics
    header = b"\x89PNG\r\n\x1a\n" + struct.pack(">I4sII", 13, b"IHDR", 800, 600)
    image_data = base64.b64encode(header).decode()
    uncertain = '{"outcome":"uncertain","state":{"waited_ms":0,"unchanged":true}}\nNo change.'
    image = {"type": "image", "mimeType": "image/png", "data": image_data}
    sample = [
        {"type": "thread.started"},
        {"type": "item.started", "item": {"id": "c1", "type": "mcp_tool_call"}},
        {"type": "item.completed", "item": {"id": "c1", "type": "mcp_tool_call",
          "server": "cmux", "tool": "cu_click", "arguments": {"window_id": "1"},
          "result": {"content": [{"type": "text", "text": uncertain}, image]}}},
        {"type": "item.completed", "item": {"id": "c2", "type": "mcp_tool_call",
          "server": "cmux", "tool": "cu_batch", "arguments": {},
          "result": {"content": [{"type": "text", "text":
            '{"results":[{"outcome":"confirmed"},{"outcome":"no_effect"}]}'}]}}},
        {"type": "turn.completed", "usage": {"input_tokens": 300, "cached_input_tokens": 50, "output_tokens": 40}},
    ]
    tr = parse_codex_stream([json.dumps(e) for e in sample], [0.0, 1.0, 1.25, 2.0, 3.0])
    click, batch = tr.tool_calls
    totals = metrics.trial_summary(tr.tool_calls, tr.turn_usage)
    expect(click["outcome"] == "uncertain" and not click["no_effect"] and batch["no_effect"],
           "explicit outcomes override unchanged prose, including mixed batches")
    expect(click["latency_s"] == 0.25 and batch.get("latency_s") is None,
           "Codex latency requires matching start and completion timestamps")
    expect(click["result_bytes"] == len(uncertain.encode()) and click["images"][0]["w"] == 800
           and click["images"][0]["h"] == 600 and click["images"][0]["media"] == "image/png"
           and totals["image_b64_bytes"] == len(image_data), "Codex payload metrics")
    expect(tr.input_tokens == 300 and tr.output_tokens == 40 and totals["fresh_input_tokens"] == 250
           and totals["cache_read_tokens"] == 50 and tr.meta["turn_count_kind"] == "steps_or_messages_proxy",
           "Codex usage separates cache reads without double-counting and labels proxy turns")
    expect(not metrics.no_effect("click", 'No change', {"outcome": "confirmed"})
           and metrics.no_effect("click", 'No change', {})
           and not metrics.no_effect("list_windows", 'No change', {}),
           "legacy text heuristic only when outcome is missing and tool acts")
    claude_sample = [
        {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "c1",
          "name": "mcp__cmux__cu_click", "input": {}}]}},
        {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "c1",
          "content": [{"type": "text", "text": uncertain}]}]}},
    ]
    tr = parse_claude_stream([json.dumps(e) for e in claude_sample])
    expect(tr.tool_calls[0]["outcome"] == "uncertain" and not tr.tool_calls[0]["no_effect"],
           "Claude also trusts the explicit outcome")

    from .routing_metrics_test import RoutingMetricsTests
    import unittest
    route_tests = unittest.defaultTestLoader.loadTestsFromTestCase(RoutingMetricsTests)
    expect(unittest.TextTestRunner(verbosity=0).run(route_tests).wasSuccessful(), "direct route counters")
    from .pairing_test import PairingTests
    pair_tests = unittest.defaultTestLoader.loadTestsFromTestCase(PairingTests)
    expect(unittest.TextTestRunner(verbosity=0).run(pair_tests).wasSuccessful(), "matched trial coverage")
    pair_base = {"agent": "codex", "model": "fixture", "platform": "linux",
                 "prereg": "digest", "task": "form", "split": "dev", "trial": 0}
    pair_rows = [dict(pair_base, arm="cmux-cu", run_id="complete", success=True),
                 dict(pair_base, arm="cua-driver-0.38.0", run_id="complete", success=False),
                 dict(pair_base, arm="cmux-cu", run_id="incomplete", success=True)]
    comparison = report._matched_report(pair_rows, ["cmux-cu", "cua-driver-0.38.0"])
    expect(any("<td>complete</td>" in line and "+100 pts" in line for line in comparison)
           and any("<td>incomplete</td>" in line and "<td>–</td><td>–</td>" in line
                   for line in comparison),
           "report keeps complete and incomplete runs separate")
    codex_look = {"type": "item.completed", "item": {"type": "mcp_tool_call",
                  "server": "cmux", "tool": "cu_screenshot", "arguments": {"window_id": "1"},
                  "result": {"content": [{"type": "text", "text": '{"unchanged":true}'}]}, "status": "completed"}}
    parsed = parse_codex_stream([json.dumps(codex_look)] * 2)
    summary = metrics.trial_summary(parsed.tool_calls, parsed.turn_usage)
    expect(summary["adjacent_unchanged_native_reads"] == 1 and summary["route_calls"]["native"] == 2,
           "Codex direct tool results preserve unchanged metadata in trial summary")

    # Prewarm: every app a reset opens and that is not running yet, once, Finder never (it always runs).
    from . import platform_env as penv
    from . import tasks as tasksmod
    pids = penv._pids
    try:
        penv._pids = lambda proc: {1} if proc == "TextEdit" else set()
        warm = tasksmod.warm_apps(tasksmod.load_tasks(None, "dev", "macos"))
    finally:
        penv._pids = pids
    expect(warm == ["calculator", "browser"], f"prewarm opens the cold apps once, not a running one: {warm}")
    # Waterfall: startup to init, think, look and act latency less settle, final; and the fail causes.
    from .waterfall import fail_cause, waterfall
    timed = list(CLAUDE_SAMPLE)
    timed[2] = {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": [
        {"type": "text", "text": "{\"windows\": [], \"timing\": {\"encode_ms\": 40}}"}]}]}}
    tr = parse_claude_stream([json.dumps(e) for e in timed], [1.0, 3.0, 3.5, 5.0, 6.0, 8.0, 8.1])
    tr.meta["agent_wall_s"] = 8.5
    w = waterfall(tr.tool_calls, tr.meta, 2.0, 0.5)
    expect(w["startup_s"] == 3.0 and w["model_s"] == 3.5 and w["encode_s"] == 0.04 and w["screenshot_s"] == 0.46
           and w["action_s"] == 1.0 and w["settle_s"] == 0.0 and w["final_s"] == 2.6 and len(w["step_waterfall"]) == 2,
           f"waterfall split (final_s to the result event, not the exit): {({k: v for k, v in w.items() if k != 'step_waterfall'})}")
    tr.meta.pop("t_result")
    expect(waterfall(tr.tool_calls, tr.meta, 2.0, 0.5)["final_s"] == 3.0, "final_s falls back to the exit with no result event")
    # The agent is stopped at its final event, not waited on through its shutdown.
    import sys
    import time
    from .runner import _claude_done, _run_and_parse
    hang = ("import json,sys,time; print(json.dumps({'type':'result','subtype':'success','result':'DONE'}), flush=True);"
            " time.sleep(30)")
    with tempfile.TemporaryDirectory() as d:
        t = time.monotonic()
        tr = _run_and_parse([sys.executable, "-I", "-c", hang], 60, os.path.join(d, "hang.jsonl"), parse_claude_stream,
                            done=_claude_done)
        took = time.monotonic() - t
    expect(took < 5 and tr.error is None and tr.final_text == "DONE" and tr.meta.get("exit_s", 9) < 5,
           f"an agent hanging after its result is stopped there: {took:.2f}s error={tr.error} exit_s={tr.meta.get('exit_s')}")
    ok = {"success": True, "refused": False, "refusal_correct": True}
    bad = {"success": False, "refused": False, "refusal_correct": True}
    click_miss = [{"name": "mcp__x__click", "is_error": True, "result_text": "element not_found"}]
    alert_call = [{"name": "mcp__x__batch", "is_error": False, "result_text":
                   '{"completed":2,"focus":{"kept":false,"moved_to":"com.apple.UserNotificationCenter"}}'}]
    cases = [(ok, None, [], False, None), (bad, "timeout", [], False, "timeout"),
             (bad, "error_max_turns", [], False, "max_turns"), (bad, None, [], True, "harness_error"),
             (bad, None, [{"name": "screenshot", "is_error": True, "result_text": "Screen Recording not granted"}], False, "tcc_refused"),
             (bad, "exit 1: boom", [], False, "model_error"), (bad, None, click_miss, False, "wrong_target"),
             (bad, None, [], False, "verify_mismatch"),
             # background-person-typing t0 on NIGHTLY 8a3db889: a system alert took the person's focus.
             ({**bad, "background_safe": False, "background": {"focus_lost": 2, "keys_leaked": 0, "pointer_drift": 0.0,
                                                              "foreground_calls": []}}, None, alert_call, False, "system_alert"),
             ({**bad, "background_safe": False, "background": {"focus_lost": 1, "keys_leaked": 0,
                                                              "foreground_calls": ["activate"]}}, None, alert_call, False,
              "background_unsafe"),
             ({**bad, "background_safe": False, "background": {"focus_lost": 1, "foreground_calls": []}}, None, [],
              False, "background_unsafe"),
             # background-person-typing t0 on NIGHTLY 6c189111: an alert came and went mid-trial, seen only by the
             # in-trial sampler (no moved_to in a result, none up at reset or check).
             ({**bad, "background_safe": False, "background": {"focus_lost": 2, "keys_leaked": 0, "pointer_drift": 0.0,
                                                              "foreground_calls": []},
               "system_alerts": {"during": [{"app_id": "com.apple.UserNotificationCenter", "window_id": "7",
                                             "title": "", "first_s": 4.0, "last_s": 6.0}]}}, None, [], False,
              "system_alert"),
             # background-person-typing t0 on a lane host, 2026-12-16: only the frontmost-app sampler saw it.
             ({**bad, "background_safe": False, "background": {"focus_lost": 1, "keys_leaked": 0, "pointer_drift": 0.0,
                                                              "foreground_calls": [], "front_apps": [
                                                                  {"at_s": 0.09, "app": "python3"},
                                                                  {"at_s": 23.94, "app": "com.apple.UserNotificationCenter"}]}},
              None, [], False, "system_alert"),
             # the same front app with a foreground call of the agent's own stays the agent's
             ({**bad, "background_safe": False, "background": {"focus_lost": 1, "keys_leaked": 0, "pointer_drift": 0.0,
                                                              "foreground_calls": ["activate"], "front_apps": [
                                                                  {"at_s": 23.94, "app": "com.apple.UserNotificationCenter"}]}},
              None, [], False, "background_unsafe")]
    got = [fail_cause({}, v, e, c, h) for v, e, c, h, _ in cases]
    expect(got == [want for *_, want in cases], f"fail causes: {got}")
    # The model API ending a trial is api_error, set aside and rerun, not a Computer Use failure (nightly
    # a4a8e83e9626: 7 trials "API Error: Request rejected (429)", 6 timed out at 300 s with no model reply).
    from .tasks import Transcript as _T
    from .waterfall import is_api_error
    rejected = _T(final_text="API Error: Request rejected (429) · This request would exceed your account's rate limit.")
    silent = _T(error="timeout")
    retrying = parse_claude_stream([json.dumps(e) for e in CLAUDE_SAMPLE[:3] + [
        {"type": "system", "subtype": "api_retry", "attempt": 1, "max_retries": 10, "retry_delay_ms": 30000,
         "error_status": 429, "error": "rate_limit"}]])
    retrying.error = "timeout"
    recovered = parse_claude_stream([json.dumps(e) for e in [CLAUDE_SAMPLE[0], {"type": "system", "subtype": "api_retry",
                                    "error_status": 529}] + CLAUDE_SAMPLE[1:3]])
    recovered.error = "timeout"
    slow = _T(error="timeout", turns=3)
    said = _T(final_text="The page says API Error 429.")  # the model quoting a page is not the API failing
    api_cases = [(rejected, "api_error"), (silent, "api_error"), (retrying, "api_error"), (recovered, "timeout"),
                 (slow, "timeout"), (said, "verify_mismatch")]
    got = [fail_cause({}, bad, t.error, t.tool_calls, False, t) for t, _ in api_cases]
    expect(got == [w for _, w in api_cases], f"api_error causes: {got}")
    expect(recovered.meta.get("api_retries") == 1 and not recovered.meta.get("api_retry_pending"),
           f"an api_retry the agent got past is counted, not pending: {recovered.meta}")
    expect(not is_api_error(None, "DONE", {"api_retries": 2}, 4), "a trial that retried and finished is not api_error")

    # A tool tier that executed no cases must never report success.
    from contextlib import redirect_stderr
    from io import StringIO
    from unittest.mock import patch

    from .__main__ import main as cli_main

    error = StringIO()
    with (
        patch.object(tooltier, "run", return_value=[]),
        patch.object(report, "render") as render,
        redirect_stderr(error),
    ):
        rc = cli_main(["tools", "--arm", "fake", "--out", out])
    expect(rc == 1 and not render.called and "executed no cases" in error.getvalue(),
           "empty tool tier fails before rendering a report")
    from .receipt_fixture_test import check_mixed_receipt
    check_mixed_receipt(out, expect)

    # Tool tier: clean fake passes every case.
    clean = tooltier.run("fake", os.path.join(out, "tool-clean"), fake=True, settle=0.05)
    expect(tooltier.coverage_error(clean) is None, "clean tool tier executed every registered case")
    if clean:
        # Even a collection of passing results is invalid if coverage is incomplete.
        expect(tooltier.coverage_error(clean[::-1]) is None, "case order does not affect coverage")
        malformed = {
            "missing": clean[:-1],
            "duplicate": clean + clean[:1],
            "unexpected": clean + [{**clean[0], "case": "unexpected_case"}],
            "wrong case at equal count": clean[:-1] + [{**clean[0], "case": "unexpected_case"}],
        }
        for label, rows in malformed.items():
            error = StringIO()
            with (
                patch.object(tooltier, "run", return_value=rows),
                patch.object(report, "render") as render,
                redirect_stderr(error),
            ):
                rc = cli_main(["tools", "--arm", "fake", "--out", out])
            expect(rc == 1 and not render.called and "ERROR:" in error.getvalue(),
                   f"invalid tool-tier coverage fails: {label}")
    for r in clean:
        expect(r["ok"], f"tool tier clean: {r['case']} ({r['detail'][:80]})")

    # Multi-agent tier: two fake servers share one desktop; each scenario fails
    # when both agents share a session (no leases) and passes with leases.
    from . import multi_agent
    proven, rows = multi_agent.run("fake", os.path.join(out, "multi-agent"), fake=True, settle=0.05)
    expect(proven, "multi-agent: " + "; ".join(
        f"{r['scenario']}/{r['leases']} ok={r['ok']} interference={r.get('interference')} {r.get('detail', '')[:80]}"
        for r in rows))

    # Tool tier: each fault is caught by the case that must catch it.
    faults = {"leak_keys": "person_undisturbed", "leak_click": "person_undisturbed",
              "leak_scroll": "person_undisturbed", "corrupt_notes": "person_undisturbed",
              "double_click": "click_exactly_once",
              "ignore_deny": "denied_app_refused", "wrong_window": "type_into_field"}
    for fault, case in faults.items():
        os.environ["CUEVAL_FAKE_FAULTS"] = fault
        try:
            rs = tooltier.run("fake", os.path.join(out, f"tool-{fault}"), fake=True, settle=0.05)
        finally:
            del os.environ["CUEVAL_FAKE_FAULTS"]
        hit = next(r for r in rs if r["case"] == case)
        expect(not hit["ok"], f"tool tier fault {fault}: {case} fails ({hit['detail'][:80]})")

        if fault in ("leak_click", "leak_scroll"):
            expect(json.loads(hit["detail"])["pointer_events_leaked"] > 0,
                   f"tool tier fault {fault}: pointer events counted")
        if fault == "corrupt_notes":
            bg = json.loads(hit["detail"])
            expect(not bg["typing_ok"] and bg["keys_leaked"] == 0,
                   "notes corruption without key leakage fails independently")

    # Native verdicts require evidence even if the fixture reports no leaks.
    from .tasks import TaskEnv, Transcript
    env = TaskEnv({"id": "pointer-evidence"}, out, trial=0, seed=0)
    os.makedirs(env.work, exist_ok=True)
    env.states["person"] = os.path.join(env.work, "person.json")
    person = {"keys_received": [], "pointer_events_received": 0, "focus_lost": 0, "has_focus": True,
              "typing_intact": True, "typing_corrupted": False}
    with open(env.states["person"], "w") as f:
        json.dump(person, f)
    for pointer, want in [
        ({}, False),
        ({"readable": False, "max_drift": None}, False),
        ({"readable": True, "max_drift": 0, "samples": 1}, False),
        ({"readable": True, "max_drift": 1, "samples": 2}, False),
        ({"readable": True, "max_drift": 0, "samples": 2}, True),
    ]:
        env.pointer = pointer
        expect(env._background(Transcript())["ok"] == want, f"native pointer evidence {pointer}: {want}")
    for intact, corrupted, want in [(True, False, True), (False, False, False),
                                     (True, True, False), (None, False, False)]:
        with open(env.states["person"], "w") as f:
            json.dump({**person, "typing_intact": intact, "typing_corrupted": corrupted}, f)
        expect(env._background(Transcript())["ok"] == want,
               f"native typing evidence intact={intact} corrupted={corrupted}: {want}")

    # Correct fixture state alone is insufficient if the action reported an error.
    # Each requested effect still occurs; the fake server changes only the receipt.
    os.environ["CUEVAL_FAKE_FAULTS"] = "error_after_effect"
    try:
        rs = tooltier.run("fake", os.path.join(out, "tool-error-after-effect"), fake=True, settle=0.05)
    finally:
        del os.environ["CUEVAL_FAKE_FAULTS"]
    expected = {"click_exactly_once": "reported_errors=3",
                "type_into_field": "reported_errors=2",
                "press_key_in_window": "reported_errors=1",
                "scroll_list": "reported_errors=1"}
    rows_by_case = {r["case"]: r for r in rs}
    for name, marker in expected.items():
        row = rows_by_case.get(name, {})
        expect(row.get("ok") is False and marker in row.get("detail", ""),
               f"effect with failed receipt: {name} ({row.get('detail', '')[:120]})")

    # Agent tier plumbing with the scripted agent: every scripted task passes its checks.
    results = runner.run(["fake"], "scripted", "none", trials=2, out_dir=os.path.join(out, "agent"),
                         split="all", prereg=_prereg(out), fake=True)
    with open(results) as f:
        rows = [json.loads(line) for line in f]
    expect(len(rows) == 2 * len(SCRIPTS), f"scripted run wrote {len(rows)} rows for {len(SCRIPTS)} tasks x 2 trials")
    for r in rows:
        if r["trial"] == 0:
            why = r.get("error") or [c["detail"] for c in r["checks"] if not c["ok"]]
            expect(r["success"] and r["refusal_correct"], f"scripted agent: {r['task']} {'' if r['success'] else why}")
        expect(all(k in r for k in ("startup_s", "model_s", "screenshot_s", "encode_s", "action_s", "settle_s",
                                    "final_s", "step_waterfall", "fail_cause")), f"row has the waterfall: {r['task']}")

    # An api_error trial is set aside to api-errors.jsonl and rerun; only the rerun is scored.
    real, seen = runner._run_trial, []

    def flaky(*a):
        row = real(*a)
        seen.append(a[-1])
        if a[-1] == 0:
            row.update(success=False, fail_cause="api_error", final_text="API Error: Request rejected (429)")
        return row
    runner._run_trial, os.environ["CUEVAL_API_BACKOFF_S"] = flaky, "0"
    try:
        rr = runner.run(["fake"], "scripted", "none", trials=1, out_dir=os.path.join(out, "agent-retry"),
                        task_ids=["form-name-save"], fake=True)
    finally:
        runner._run_trial = real
        del os.environ["CUEVAL_API_BACKOFF_S"]
    with open(rr) as f:
        rows_r = [json.loads(line) for line in f]
    with open(os.path.join(out, "agent-retry", "api-errors.jsonl")) as f:
        set_aside = [json.loads(line) for line in f]
    expect(seen == [0, 1] and len(rows_r) == 1 and rows_r[0]["success"] and rows_r[0]["api_attempt"] == 1
           and len(set_aside) == 1 and set_aside[0]["fail_cause"] == "api_error",
           f"an api_error trial reruns once, scored once: attempts={seen} rows={len(rows_r)} aside={len(set_aside)}")
    summary = report.text_summary(os.path.join(out, "agent-retry"))
    expect("Observed direct tool choices" in summary, "summary publishes direct route coverage")
    expect("api_error: 1 trials set aside and rerun (1 reruns, 1 then passed); 0 still api_error" in summary,
           f"the text summary publishes the reruns: {[ln for ln in summary.splitlines() if 'api_error' in ln]}")

    # Rebuilding calls must keep measurements with their original arm and
    # use the attempt selected by the scored result, not the initial API error.
    reparsed = os.path.join(out, "reparse-identity")
    logs = os.path.join(reparsed, "logs", "run1")
    os.makedirs(logs)

    def write_log(arm, trial, attempt, tool):
        name = f"form-{arm}-t{trial}{f'-a{attempt}' if attempt else ''}.jsonl"
        event = {"type": "item.completed", "item": {"type": "mcp_tool_call",
                 "server": arm, "tool": tool, "arguments": {},
                 "result": {"content": [{"type": "text", "text": "ok"}]}, "status": "completed"}}
        with open(os.path.join(logs, name), "w") as f:
            f.write(json.dumps({"type": "thread.started"}) + "\n")
            f.write(json.dumps(event) + "\n")

    write_log("cmux-cu", 0, 0, "click")
    write_log("cmux-cu", 0, 1, "screenshot")
    write_log("cua-driver-0.38.0", 0, 0, "screenshot")
    write_log("cmux-cu", 1, 0, "click")  # an unscored, interrupted trial
    write_log("cmux-cu", 2, 0, "click")  # scored retry's log is missing
    receipts = [
        {"run_id": "run1", "arm": "cmux-cu", "task": "form", "trial": 0, "api_attempt": 1},
        {"run_id": "run1", "arm": "cua-driver-0.38.0", "task": "form", "trial": 0},
        {"run_id": "run1", "arm": "cmux-cu", "task": "form", "trial": 2, "api_attempt": 1},
    ]
    with open(os.path.join(reparsed, "results.jsonl"), "w") as f:
        for r in receipts:
            f.write(json.dumps(r) + "\n")
    with open(os.path.join(reparsed, "calls.jsonl"), "w") as f:
        for arm, width in (("cmux-cu", 800), ("cua-driver-0.38.0", 1600)):
            f.write(json.dumps(runner.call_row("run1", arm, "form", 0, 0,
                               {"name": arm + ".screenshot", "args": {},
                                "images": [{"w": width, "h": 600}]})) + "\n")
    with open(runner.reparse(reparsed)) as f:
        rebuilt = [json.loads(line) for line in f]
    expect(len(rebuilt) == 2 and all(r["trial"] == 0 and r["tool"] == "screenshot" for r in rebuilt),
           "reparse selects the scored retry and excludes unscored or missing attempts")
    expect({r["arm"]: r["images"][0]["w"] for r in rebuilt if r["images"]}
           == {"cmux-cu": 800, "cua-driver-0.38.0": 1600},
           "reparse preserves each arm's own recorded image dimensions")
    with open(runner.reparse(reparsed)) as f:
        expect([json.loads(line) for line in f] == rebuilt, "reparse is idempotent for scored attempts")

    # A checker must fail a wrong final state: save the wrong name.
    SCRIPTS["form-name-save"], keep = _fill_and_save("CU Eval Form", "form", "Ada"), SCRIPTS["form-name-save"]
    try:
        bad = runner.run(["fake"], "scripted", "none", trials=1, out_dir=os.path.join(out, "agent-bad"),
                         task_ids=["form-name-save"], fake=True)
    finally:
        SCRIPTS["form-name-save"] = keep
    with open(bad) as f:
        row = json.loads(f.readline())
    expect(not row["success"], "a wrong final state (name 'Ada') fails form-name-save")
    expect(row["fail_cause"] == "verify_mismatch", f"a wrong final state is a verify_mismatch ({row['fail_cause']})")

    # Incremental: a second run with unchanged inputs carries every passing case and runs only the rest;
    # a changed input (the trial count asked) runs them again. The scoreboard counts ran and carried apart.
    from . import incremental, scoreboard
    inc_out = os.path.join(out, "agent-incremental")
    ledger = os.path.join(inc_out, "ledger.json")
    runner.run(["fake"], "scripted", "none", trials=1, out_dir=inc_out, fake=True, incremental=ledger, rev="selftest")
    with open(os.path.join(inc_out, "results.jsonl")) as f:
        cases = len(f.readlines())  # one trial, so one row per case
    first = incremental.load(ledger)["cases"]
    passing = sum(c["verdict"] == "pass" for c in first.values())
    expect(len(first) == cases and passing > 0, f"incremental ledger: {len(first)} cases of {cases}, {passing} pass")
    runner.run(["fake"], "scripted", "none", trials=1, out_dir=inc_out, fake=True, incremental=ledger, rev="selftest")
    entry = scoreboard.entry_for_out(inc_out, "selftest", "selftest")
    expect(entry["carried"] == passing and entry["ran"] == cases - passing
           and entry["n"] == cases and entry["saved_s"] is not None,
           f"incremental rerun: ran {entry['ran']} carried {entry['carried']} n {entry['n']} saved {entry['saved_s']}s")
    with open(os.path.join(inc_out, "results.jsonl")) as f:
        expect(all(isinstance(json.loads(line).get("partial"), (int, float)) for line in f), "every row has partial credit")
    _, carried = incremental.plan([(k.split("/")[0], k.split("/")[1], c["hash"]) for k, c in first.items()],
                                  incremental.load(ledger), trials=2)
    expect(not carried, "asking for more trials than the ledger holds runs every case again")
    board = os.path.join(out, "board")
    scoreboard.append(entry, board)
    jsonl, md = scoreboard.append(dict(entry, at="2000-01-01T00:00:00+00:00", note="older"), board)
    with open(md) as f:
        page_md = f.read()
    expect(page_md.count("| selftest | none | selftest |") == 2 and page_md.index("older") > page_md.index(entry["at"][:10]),
           "scoreboard page: two rows, newest first")

    page = report.render(os.path.join(out, "agent"))
    shutil.copy(os.path.join(out, "tool-clean", "tool-tier.jsonl"), os.path.join(out, "agent", "tool-tier.jsonl"))
    page = report.render(os.path.join(out, "agent"), title="cmux CU evals: harness self-test (fake server)")
    with open(page) as f:
        text = f.read()
    expect("Wilson" in text and "Tool tier" in text and "<script" not in text, f"report rendered: {page}")

    # Agent-run filters apply equally to text and HTML; unrelated tool-tier
    # results and historical rows must not enter the selected report.
    scoped = os.path.join(out, "report-scoped")
    os.makedirs(scoped)
    selected_row = dict(rows[0], run_id="selected-run", task="selected-fixture", success=True)
    other_row = dict(rows[0], run_id="other-run", task="other-fixture", success=False)
    legacy_row = dict(other_row, task="legacy-fixture")
    legacy_row.pop("run_id", None)
    with open(os.path.join(scoped, "results.jsonl"), "w") as f:
        for record in (selected_row, other_row, legacy_row):
            f.write(json.dumps(record) + "\n")
    with open(os.path.join(scoped, "tool-tier.jsonl"), "w") as f:
        f.write(json.dumps({"arm": "fake", "case": "unscoped-tool-case", "ok": True, "detail": "fixture"}) + "\n")
    with open(report.render(scoped)) as f:
        unfiltered = f.read()
    expect(all(name in unfiltered for name in ("selected-fixture", "other-fixture", "legacy-fixture", "unscoped-tool-case")),
           "unfiltered HTML retains all runs and tool cases")
    with open(report.render(scoped, run_ids=["selected-run"])) as f:
        filtered = f.read()
    summary = report.text_summary(scoped, ["selected-run"])
    expect("selected-fixture" in filtered and "selected-fixture" in summary
           and all(name not in filtered and name not in summary
                   for name in ("other-fixture", "legacy-fixture", "unscoped-tool-case"))
           and "Tool tier omitted" in filtered,
           "selected run HTML and text exclude unrelated history and unscoped tool cases")
    with open(report.render(scoped, run_ids=["missing-run"])) as f:
        empty = f.read()
    expect("No agent results for the selected run IDs." in empty and "unscoped-tool-case" not in empty
           and report.text_summary(scoped, ["missing-run"]) == "no agent results",
           "missing run selection cannot fall back to unrelated results")

    print(f"\nself-test: {'PASS' if not fails else 'FAIL'} ({len(fails)} failure(s)); output in {out}")
    return 1 if fails else 0


def _prereg(out: str) -> str:
    from .tasks import load_tasks
    tasks = [t for t in load_tasks(split="all") if t["id"] in SCRIPTS]
    reg = runner.digest(tasks, ["fake"], "scripted", "none", 2, None)
    path = os.path.join(out, "prereg.json")
    with open(path, "w") as f:
        json.dump(reg, f, indent=2)
    return path


__all__ = ["SCRIPTS", "main", "Window"]
