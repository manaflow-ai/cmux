#!/usr/bin/env python3
"""cmux-platform-prod-logs: dispatch only, an allowlisted service, non-empty needles, an exact parsed vm_/team_ id
that fails closed, and rows only in the private HQ issue store; the public log gets a count and a pointer.
Run by hand: python3 scripts/cmux-next/test_cmux_platform_prod_logs.py (no network, no credential)."""
import importlib.util
import io
import json
import os
import re
import tempfile
import unittest
import urllib.error
from unittest.mock import patch

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "cmux-platform-prod-logs.yml")
_spec = importlib.util.spec_from_file_location("cmux_platform_prod_logs", os.path.join(HERE, "cmux-platform-prod-logs.py"))
logs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(logs)

VM = "vm_0000aaaa1111bbbb2222"
TEAM = "team_0000aaaa1111bbbb2222"
PROD = "cmux-platform-production"
STAGING = "cmux-platform-staging"
DEV = "cmux-platform-development"
VM_PROD = "cmux-vm-production"
VM_STAGING = "cmux-vm-staging"
LISTED = "cloud platform edge"


def event(message, url="https://platform.example/v1/machines/" + VM + "/exec?token=abc", status=502):
    return {"timestamp": 1794400000000,
            "$metadata": {"type": "cf-worker", "message": message if isinstance(message, str) else json.dumps(message)},
            "$workers": {"outcome": "ok", "event": {"request": {"method": "POST", "url": url}, "response": {"status": status}}}}


def rows_for(events, ident, needles=(LISTED,)):
    return logs.publish(events, list(needles), ident)[1]


def run_main(args, env=None, stdin="fixture-token\n", response=None, upload="https://github.com/manaflow-ai/cmuxterm-hq/issues/9"):
    """main() with the network and the private store mocked; returns (exit, stdout, query mock, upload mock)."""
    output = io.StringIO()
    environ = {"GITHUB_EVENT_NAME": "workflow_dispatch", **(env or {})}
    response = response if response is not None else {"result": {"events": {"events": []}}}
    with patch.dict(logs.os.environ, environ), patch.object(logs.sys, "argv", ["logs", *args]), \
            patch.object(logs.sys, "stdin", io.StringIO(stdin)), patch.object(logs.sys, "stdout", output), \
            patch.object(logs, "query", return_value=response) as query, \
            patch.object(logs.base, "private_destination", return_value="fixture-hq-token"), \
            patch.object(logs.base, "private_upload", return_value=upload) as up:
        try:
            code = logs.main()
        except SystemExit as error:
            code = error
    return code, output.getvalue(), query, up


def event_file(inputs):
    f = tempfile.NamedTemporaryFile("w", suffix=".json", delete=False)
    json.dump({"inputs": inputs}, f)
    f.close()
    return f.name


class WorkflowTests(unittest.TestCase):
    """The workflow file itself: what may start the job and what it may read."""

    @classmethod
    def setUpClass(cls):
        with open(WORKFLOW) as f:
            cls.text = f.read()

    def block(self, key):
        """A top-level YAML block's body: the lines after `key:` up to the next unindented key."""
        m = re.search(rf"^{key}:\n((?:[ #].*\n|\n)*)", self.text, re.M)
        self.assertIsNotNone(m, f"no top-level {key}:")
        return m.group(1)

    def test_dispatch_is_the_only_trigger(self):
        triggers = re.findall(r"^  ([A-Za-z_]+):", self.block("on"), re.M)
        self.assertEqual(triggers, ["workflow_dispatch"])
        for other in ("push", "pull_request", "schedule", "workflow_run", "workflow_call", "repository_dispatch"):
            self.assertNotRegex(self.block("on"), rf"^\s+{other}:", other)

    def test_the_job_runs_only_for_a_dispatch_from_feat_cmux_next(self):
        self.assertRegex(self.text, r"(?m)^    if: github\.event_name == 'workflow_dispatch' && "
                                    r"github\.ref == 'refs/heads/feat-cmux-next'$")
        self.assertEqual(len(re.findall(r"(?m)^  [a-z][a-z0-9_-]*:$", self.block("jobs"))), 1)

    def test_the_service_is_a_choice_of_the_platform_and_cmux_vm_workers(self):
        on = self.block("on")
        self.assertRegex(on, r"(?m)^      service:\n(?:        .*\n)*?        type: choice\n")
        options = re.search(r"(?m)^        options: \[([^\]]*)\]$", on)
        self.assertIsNotNone(options)
        self.assertEqual({o.strip() for o in options.group(1).split(",")}, {PROD, STAGING, DEV, VM_PROD, VM_STAGING})
        self.assertEqual(set(logs.SERVICES), {PROD, STAGING, DEV, VM_PROD, VM_STAGING})

    def test_id_and_needles_are_required_and_never_in_step_env(self):
        on = self.block("on")
        for name in ("id", "needles"):
            self.assertRegex(on, rf"(?m)^      {name}:\n(?:        .*\n)*?        required: true\n", name)
            self.assertNotIn(f"inputs.{name}", self.block("jobs"), name)
        self.assertNotIn("inputs.service", self.block("jobs"))
        self.assertIn('--from-event "$GITHUB_EVENT_PATH"', self.text)

    def test_existing_credentials_only_and_read_only_contents(self):
        self.assertRegex(self.text, r"(?m)^permissions:\n  contents: read\n")
        self.assertRegex(self.text, r"(?m)^    environment: cmux-next-production$")
        self.assertEqual(set(re.findall(r"secrets\.([A-Z0-9_]+)", self.text)), {"CLOUDFLARE_API_TOKEN", "GLAEDA_ROUTE_APP_KEY"})
        self.assertIn("repositories: cmuxterm-hq", self.text)
        self.assertIn("permission-issues: write", self.text)

    def test_the_public_log_gets_only_the_scripts_count_and_pointer(self):
        self.assertNotRegex(self.text, r"upload-artifact|actions/cache")
        self.assertIn("python3 -I scripts/cmux-next/cmux-platform-prod-logs.py", self.text)
        self.assertIn("sparse-checkout: |", self.text)
        for path in ("scripts/cmux-next/cmux-platform-prod-logs.py", "scripts/cmux-next/cmux-api-prod-logs.py"):
            self.assertIn(path, self.text)


class GuardTests(unittest.TestCase):
    def test_a_push_never_queries(self):
        path = event_file({"service": PROD, "id": TEAM, "needles": LISTED})
        try:
            code, out, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--from-event", path],
                                           env={"GITHUB_EVENT_NAME": "push"})
        finally:
            os.unlink(path)
        self.assertRegex(str(code), "only workflow_dispatch")
        query.assert_not_called()
        self.assertEqual(out, "")

    def test_empty_needles_refuse_before_query(self):
        for needles in ("", " , ", ","):
            with self.subTest(needles=needles):
                code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", TEAM,
                                              "--needles", needles])
                self.assertRegex(str(code), "at least one search term")
                query.assert_not_called()
        with self.assertRaisesRegex(ValueError, "at least one search term"):
            logs.publish([event({"msg": LISTED, "team": TEAM})], [], TEAM)

    def test_a_malformed_needle_refuses_before_query(self):
        code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", TEAM,
                                      "--needles", "ok text,a\"b"])
        self.assertRegex(str(code), "needles: each")
        query.assert_not_called()

    def test_only_the_listed_workers_are_read(self):
        for service in ("", "cmux-api", "cmux-platform-preview", "cmux-vm-preview", PROD + " ", "cmux-platform-*"):
            with self.subTest(service=service):
                code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", service, "--id", TEAM,
                                              "--needles", LISTED])
                self.assertRegex(str(code), "service: one of")
                query.assert_not_called()

    def test_an_unparsed_id_refuses_before_query(self):
        for ident in ("", "team_", "vm_", "m_", "machine_abc", "user_abc", "VM_abc", "M_abc", "team_a,team_b",
                      "vm_a b", "m_a b", "team_" + "a" * 70, " team_abc", "team_abc\n", "*"):
            with self.subTest(ident=ident):
                code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", ident,
                                              "--needles", LISTED])
                self.assertRegex(str(code), "exact vm_, m_ or team_ id")
                query.assert_not_called()

    def test_window_counts_every_event_by_shape_with_no_id(self):
        failed = event({"msg": "cloud machine guest rpc failed", "op": "exec", "failure": "unreachable", "team": TEAM,
                        "machine": VM, "ms": 12, "why": "free text hunter2"}, status=503)
        failed["$workers"]["scriptVersion"] = {"id": "0f0e0d0c-1111-2222-3333-444455556666"}
        reset = event("not json", status=200)
        reset["$workers"]["outcome"] = "canceled"
        path = event_file({"service": PROD, "id": "window", "needles": "12:"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-11T13:20:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": [failed, failed, reset]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, header, rows = upload.call_args.args
        self.assertEqual((header["id_kind"], header["id"], header["events_scanned"]), ("window", "window", 3))
        self.assertEqual(sorted(r["n"] for r in rows), [1, 2])
        rpc = next(r for r in rows if r["n"] == 2)
        self.assertEqual(rpc["log"], {"msg": "cloud machine guest rpc failed", "op": "exec", "failure": "unreachable",
                                      "ms": 12})
        self.assertEqual((rpc["status"], rpc["version"]), (503, logs.base.tag("0f0e0d0c-1111-2222-3333-444455556666")))
        self.assertEqual(next(r for r in rows if r["n"] == 1)["outcome"], "canceled")
        text = json.dumps(rows) + out
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM), "hunter2", "token=abc"):
            self.assertNotIn(leak, text)

    def test_idle_kept_names_the_rule_and_the_maker_in_fixed_words(self):
        def kept(**more):
            row = {"msg": "cloud.idle.kept", "team": TEAM, "machine": VM, "why": "recent", "running_s": 90_000, **more}
            log = logs.window_totals([event(row)], ["cloud.idle.kept"])[1][0]["log"]
            return {k: log[k] for k in ("rule", "made", "window") if k in log}

        self.assertEqual(kept(rule="owner_window", window_s=604_800, made="claimed_spare"),
                         {"rule": "owner_window", "window": "gt24h", "made": "claimed_spare"})
        self.assertEqual(kept(rule="owner_window", window_s=86_400, made="person")["window"], "le24h")
        self.assertEqual(kept(rule="never", made="workflow"), {"rule": "never", "made": "workflow"})
        self.assertEqual(kept(rule="Jane's", made=VM, window_s="1"), {"rule": "other", "made": "other"})
        self.assertEqual(kept(), {})

    def test_a_refused_edge_signin_counts_its_machines_and_names_none(self):
        msg = "cloud.edge_signin.refused"
        def refused(machine, **row):
            return event({"msg": msg, "machine": machine, **row})
        events = [refused("vm_" + c * 20, why="expired", key_refused=True) for c in "aaab"]
        events += [event({"msg": msg, "why": "no_token"}), event({"msg": msg, "why": "Jane's", "key_refused": "x"})]
        head, rows = logs.window_totals(events, [msg])
        self.assertEqual({json.dumps(r["log"], sort_keys=True): r["n"] for r in rows}, {
            json.dumps({"key_refused": True, "msg": msg, "why": "expired"}, sort_keys=True): 4,
            json.dumps({"msg": msg, "why": "no_token"}, sort_keys=True): 1,
            json.dumps({"msg": msg, "why": "other"}, sort_keys=True): 1})
        self.assertEqual(head["distinct_machines"],
                         [{"log": {"key_refused": True, "msg": msg, "why": "expired"}, "machines": 2}])
        self.assertNotRegex(json.dumps([head, rows]), r"vm_|aaaa|\"machine\"")

    def test_an_overdue_machine_says_which_state_it_is_in_and_for_how_long(self):
        msg, hour = "cloud.transitional.overdue", 3600_000
        lines = [{"paused_counted": 1, "oldest_ms": 5 * hour}, {"paused_counted": 1, "oldest_ms": 6 * hour - 1},
                 {"failed_counted": 2, "starting": 1, "oldest_ms": 30 * hour}, {"deleting": 1, "oldest_ms": 0},
                 {"paused_counted": "Jane", "oldest_ms": "x"}, {"Jane's machine": 1, "oldest_ms": True}]
        events = [event({"msg": msg, "team": TEAM, "total": 1, **row}) for row in lines]
        for i, e in enumerate(events):
            e["$metadata"]["id"] = f"o{i}"
        _, rows = logs.count_totals({msg: (events, 1, 0)}, 1)
        self.assertEqual({(r.get("states"), r.get("oldest")): r["n"] for r in rows}, {
            ("paused_counted", "1h_to_6h"): 2, ("starting+failed_counted", "over_24h"): 1, ("deleting", "under_1h"): 1,
            (None, None): 2})
        self.assertNotRegex(json.dumps(rows), r"team_|Jane|oldest_ms")

    def test_a_read_that_settled_nothing_says_what_the_vm_read(self):
        msg = "cloud.machine.verify_unsettled"
        events = [event({"msg": msg, "team": TEAM, "machine": VM, "status": "paused", "vm": vm, "attempts": 1})
                  for vm in ("pausing", "pausing", "none", "Jane's", None)]
        for i, e in enumerate(events):
            e["$metadata"]["id"] = f"u{i}"
        self.assertTrue(logs.count_needle_ok(msg))
        _, rows = logs.count_totals({msg: (events, 1, 0)}, 1)
        self.assertEqual({(r["status"], r["vm_state"]): r["n"] for r in rows},
                         {("paused", "pausing"): 2, ("paused", "none"): 1, ("paused", "other"): 2})
        self.assertNotRegex(json.dumps(rows), r"vm_0|team_|Jane")

    def test_a_pause_counts_how_its_signal_to_the_agent_went(self):
        hold, failed = "cloud.pause.watchdog_hold", "cloud.pause.agent_signal"
        said = ["ok", "ok", "no_unit", "denied", "Jane's words", ["ok"]]
        holds = [event({"msg": hold, "machine": VM, "outcome": "held", "ms": 10, "guest": {"held": True, "agent_signal": w}})
                 for w in said]
        # A guest from before the word, and one that never answered.
        holds += [event({"msg": hold, "outcome": "held", "guest": {"held": True}}), event({"msg": hold, "outcome": "failed"})]
        lines = [event({"msg": failed, "machine": VM, "outcome": "denied"})]
        for i, e in enumerate(holds + lines):
            e["$metadata"]["id"] = f"n{i}"
        self.assertTrue(logs.count_needle_ok(failed))
        _, rows = logs.count_totals({hold: (holds, 1, 0), failed: (lines, 1, 0)}, 1)
        self.assertEqual({(r["msg"], r["outcome"], r.get("agent_signal")): r["n"] for r in rows}, {
            (hold, "held", "ok"): 2, (hold, "held", "no_unit"): 1, (hold, "held", "denied"): 1,
            (hold, "held", "unknown"): 2, (hold, "held", None): 1, (hold, "failed", None): 1, (failed, "denied", None): 1})
        self.assertNotRegex(json.dumps(rows), r"vm_|Jane|\"machine\"|\"guest\"")

    def test_a_plan_read_with_no_account_counts_its_teams_and_names_none(self):
        msg = "cloud.entitlement.no_stack_user"
        self.assertTrue(logs.count_needle_ok(msg))
        self.assertEqual(logs.window_needle([msg]), msg)
        events = [event({"msg": msg, "team": "team_" + c * 20}) for c in "aaab"]
        for i, e in enumerate(events):
            e["$metadata"]["id"] = f"n{i}"
        head, rows = logs.window_totals(events, [msg])
        self.assertEqual([(r["log"], r["n"]) for r in rows], [({"msg": msg}, 4)])
        self.assertEqual(head["distinct_teams"], [{"log": {"msg": msg}, "teams": 2}])
        counted, days = logs.count_totals({msg: (events, 1, 0)}, 1)
        self.assertEqual((counted["distinct_teams"], counted["per_needle"][msg]["events"]), ({msg: 2}, 4))
        self.assertNotRegex(json.dumps([head, rows, counted, days]), r"team_|aaaa|\"team\"")

    def test_idle_kept_says_an_update_time_and_the_chat_controllers_clock(self):
        def kept(**row):
            row = {"msg": "cloud.idle.kept", "team": TEAM, "machine": VM, "running_s": 90_000, **row}
            return logs.window_totals([event(row)], ["cloud.idle.kept"])[1][0]["log"]

        self.assertEqual(kept(why="recent", active_at="update", active_s=7_200)["active_at"], "update")
        self.assertNotIn("active_at", kept(why="recent", active_at="Jane"))
        self.assertEqual(kept(why="owner_clock")["why"], "owner_clock")

    def test_a_taken_key_and_a_refused_sweep_leave_as_fixed_words(self):
        def left(msg, **row):
            rows = logs.window_totals([event({"msg": msg, **row})], [msg])[1]
            return {k: v for k, v in rows[0]["log"].items() if k != "msg"}

        conflict = "cloud.create.conflict"
        self.assertEqual(left(conflict, asked="platform", key="reused", left="running"),
                         {"asked": "platform", "key": "reused", "left": "running"})
        self.assertEqual(left(conflict, asked="Jane", key=7, left=VM), {"asked": "other", "key": "other", "left": "other"})
        sweep = "machines.sweep.intent_refused"
        self.assertEqual(left(sweep, code="idempotency.conflict", refusals=3), {"code": "idempotency.conflict", "refusals": 3})
        self.assertEqual(left(sweep, code="Jane's", refusals=True), {"code": "other"})
        tag = "t0123456789"
        self.assertEqual(left(sweep, code="read.failed", left="unknown", refusals=1, team_tag=tag),
                         {"code": "read.failed", "left": "unknown", "refusals": 1, "team_tag": tag})
        ended = "machines.sweep.intent_ended"
        self.assertTrue(logs.count_needle_ok(ended))
        self.assertEqual(left(ended, code="none", left="deleted", refusals=0, team_tag=TEAM),
                         {"code": "none", "left": "deleted"})
        self.assertEqual(left(ended, code="none", left=VM), {"code": "none", "left": "other"})

    def test_a_create_made_ahead_of_a_chat_reads_as_one_with_its_reason_and_team_tag(self):
        msg, tag = "cloud.create.trace", "t0123456789"
        rows = [event({"msg": msg, "kind": "chat_spare", "outcome": "failed", "why": "no_tenant", "team_tag": t})
                for t in (tag, TEAM, "t0123456789ab", 7)]
        for i, e in enumerate(rows):
            e["$metadata"]["id"] = f"n{i}"
        want = {"msg": msg, "kind": "chat_spare", "outcome": "failed", "why": "no_tenant"}
        got = sorted(((r["log"], r["n"]) for r in logs.window_totals(rows, [msg])[1]), key=lambda r: r[1])
        self.assertEqual(got, [({**want, "team_tag": tag}, 1), (want, 3)])

    def test_a_refused_create_leaves_as_fixed_words(self):
        def refused(**row):
            rows = logs.window_totals([event({"msg": "cloud.v2.create_refused", **row})], ["cloud.v2.create_refused"])[1]
            return {k: v for k, v in rows[0]["log"].items() if k != "msg"}

        self.assertEqual(refused(**{"for": "spare", "code": "cloud.quota.exceeded", "retryable": False}),
                         {"for": "spare", "code": "cloud.quota.exceeded", "retryable": False})
        self.assertEqual(refused(**{"for": "chat", "code": "platform.unreachable", "retryable": True})["for"], "chat")
        self.assertEqual(refused(**{"for": VM, "code": "Jane's plan", "retryable": "no", "message": "for Jane"}),
                         {"for": "other", "code": "other"})
        self.assertEqual(logs.window_needle(["cloud.v2.create_refused"]), "cloud.v2.create_refused")

    def test_a_silent_spare_leaves_as_who_waited_and_whole_seconds(self):
        def silent(**row):
            rows = logs.window_totals([event({"msg": "cloud.v2.spare_silent", **row})], ["cloud.v2.spare_silent"])[1]
            return {k: v for k, v in rows[0]["log"].items() if k != "msg"}

        self.assertEqual(silent(**{"for": "chat", "waited_ms": 10_004}), {"for": "chat", "waited_s": 10})
        self.assertEqual(silent(**{"for": "move", "waited_ms": 20_000}), {"for": "move", "waited_s": 20})
        self.assertEqual(silent(**{"for": VM, "waited_ms": "Jane", "machine": VM}), {"for": "other"})

    def test_window_counts_requests_by_route_and_status_with_no_id(self):
        def req(status, route="/v1/cloud/machines/:/exec", ms=12, **more):
            return event({"msg": "http.request", "method": "POST", "route": route, "status": status, "ms": ms, **more})

        head, rows = logs.window_totals(
            [req(404), req(404, ms=99), req(500, threw=True), req(200), req(204, route="/v1/me"), req(101),
             req(403, route="/v1/cloud/machines/" + VM), req(401, route="/v1/a b"), req("x")], ["http.request"])
        self.assertNotIn("logs_dropped_unlisted", head)
        got = {json.dumps(r["log"], sort_keys=True): r["n"] for r in rows}
        base = {"msg": "http.request", "refused": "yes", "method": "POST"}
        want = [({**base, "http": "404", "route": "/v1/cloud/machines/:/exec"}, 2),
                ({**base, "http": "500", "route": "/v1/cloud/machines/:/exec", "threw": True}, 1),
                ({"msg": "http.request", "refused": "no"}, 3),
                ({**base, "http": "403", "route": "other"}, 1),
                ({**base, "http": "401", "route": "other"}, 1),
                ({"msg": "http.request", "refused": "unknown"}, 1)]
        self.assertEqual(got, {json.dumps(k, sort_keys=True): n for k, n in want})
        self.assertNotIn(VM, json.dumps(rows))
        # The one msg is asked of the query itself: every line of the Worker would fill the pages in three minutes.
        self.assertEqual(logs.window_needle(["http.request"]), "http.request")

    def test_count_of_one_route_names_the_calls_that_worked_too(self):
        def req(method, status, route="/v1/homes", day=0, **more):
            return event({"msg": "http.request", "method": method, "route": route, "status": status, "ms": 7 + day, **more})

        self.assertTrue(logs.count_needle_ok("/v1/homes"))
        self.assertFalse(logs.count_needle_ok("/v1/homes/" + VM))
        self.assertFalse(logs.count_needle_ok("/v1/cloud/machines"))
        calls = [req("POST", 201), req("POST", 201, day=1), req("POST", 401), req("GET", 200, team=TEAM), req("Jane", "x")]
        others = [req("GET", 200, route="/v1/homes/:"), event({"msg": "x", "text": "/v1/homes " + VM})]
        head, rows = logs.count_totals({"/v1/homes": (calls + others, 1, 0)}, 7)
        self.assertEqual(head["per_needle"]["/v1/homes"], {"events": 5, "other_text": 2, "reads": 1, "chunks_cut": 0})
        self.assertEqual(sorted((r["method"], r["http"], r["n"]) for r in rows),
                         [("GET", "200", 1), ("OTHER", "unknown", 1), ("POST", "201", 2), ("POST", "401", 1)])
        self.assertNotIn(VM, json.dumps(rows))
        self.assertNotIn(TEAM, json.dumps(rows))

    def test_window_ranks_durable_object_cpu_by_rpc_method(self):
        # Staging CloudDO answered "Durable Object is overloaded" in drill windows (2026-11-28): the window sums
        # cpuTimeMs and wallTimeMs per shape and ranks the shapes in the header, so one read names the hot path.
        def rpc(method, cpu, wall):
            e = event("not json", status=200)
            del e["$workers"]["event"]["request"], e["$workers"]["event"]["response"]
            e["$workers"].update({"entrypoint": "CloudDO", "cpuTimeMs": cpu, "wallTimeMs": wall,
                                  "event": {"rpcMethod": method}})
            return e
        evs = [rpc("machineGet", 3, 40), rpc("machineGet", 5, 60), rpc("advance", 120, 900),
               rpc("team_abcdef12", 999, 1), rpc("has space", 999, 1)]
        path = event_file({"service": PROD, "id": "window", "needles": "CloudDO"})
        try:
            code, _, _, upload = run_main(["--from", "2026-11-11T13:20:00Z", "--from-event", path],
                                          response={"result": {"events": {"events": evs}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, header, rows = upload.call_args.args
        ranked = [(r.get("rpc"), r["n"], r["cpu_ms"]) for r in header["cpu_by_shape"]]
        self.assertEqual(ranked, [(None, 2, 1998), ("advance", 1, 120), ("machineGet", 2, 8)])
        self.assertEqual({r.get("entry") for r in header["cpu_by_shape"]}, {"CloudDO"})
        get = next(r for r in rows if r.get("rpc") == "machineGet")
        self.assertEqual((get["n"], get["cpu_ms"], get["wall_ms"], get["cpu_max_ms"]), (2, 8, 100, 5))
        self.assertNotIn("team_abcdef12", json.dumps([header, rows]))

    def test_cmux_vm_store_failure_keeps_its_sqlstate(self):
        # 2026-11-28 21:02Z: production "cmux-vm store query failed" rows read with no code; TOKEN dropped 53300.
        def store_line(code):
            return event(f'timestamp=2026-11-28T21:10:01.000Z level=WARN fiber=#3 message="cmux-vm store query failed" '
                         f'operation=ownership.list code={code}', url="https://vm.example/v1/vms", status=503)
        path = event_file({"service": VM_PROD, "id": "window", "needles": "12:"})
        evs = [store_line("53300"), store_line("CONNECTION_CLOSED"), store_line("PostgresError"), store_line("Ab1-x")]
        try:
            code, out, query, upload = run_main(["--from", "2026-11-16T13:30:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": evs}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, header, rows = upload.call_args.args
        codes = sorted(r["log"].get("code", "-") for r in rows if "log" in r for _ in range(r["n"]))
        # A code that is neither a SQLSTATE, a driver code, a class name nor a token is still dropped.
        self.assertEqual(codes, sorted(["53300", "CONNECTION_CLOSED", "PostgresError", "-"]))

    def test_cmux_vm_window_counts_provider_failures_by_operation_and_status(self):
        # cmux-platform#1442: Effect text lines of cmux-vm (src/upstream/live.ts logUpstreamFailure).
        def vm_line(operation, status, extra=""):
            return event(f'timestamp=2026-11-16T13:55:01.000Z level=WARN fiber=#12 message="cmux-vm upstream call failed" '
                         f'operation={operation} status={status}{extra}',
                         url="https://vm.example/v1/vms/" + VM + "/pause", status=503)
        pause = vm_line("pauseVm", "503", ' cause="hunter2 ' + VM + '"')
        timeout = vm_line("startVm", "none")
        other = event('timestamp=x level=INFO fiber=#1 message="free text hunter2"', status=200)
        path = event_file({"service": VM_PROD, "id": "window", "needles": "12:"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-16T13:30:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": [pause, pause, timeout, other]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        self.assertEqual(query.call_args.args[1], VM_PROD)
        _, header, rows = upload.call_args.args
        self.assertEqual((header["service"], header["id"], header["logs_dropped_unlisted"]), (VM_PROD, "window", 1))
        by_op = {r["log"]["operation"]: r for r in rows if "log" in r}
        self.assertEqual(by_op["pauseVm"]["log"], {"msg": "cmux-vm upstream call failed", "level": "warn",
                                                   "operation": "pauseVm", "status": 503})
        self.assertEqual(by_op["pauseVm"]["n"], 2)
        self.assertEqual(by_op["pauseVm"]["path"], "/v1/vms/*/pause")
        self.assertEqual(by_op["startVm"]["log"]["status"], "none")
        text = json.dumps(rows) + out
        for leak in (VM, logs.base.tag(VM), "hunter2"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_window_keeps_a_vm_create_lines_phases_and_drops_its_ids(self):
        # cmux-vm handlers/vms.ts vmCreateLine via lib/timing.ts logTimedEvent: a JSON line keyed `event`, not `msg`.
        slow = event({"event": "vm_create", "vmId": VM, "ok": False, "recovered": False, "enteredAt": 1795721451000,
                      "preMs": 3, "recoverMs": None, "createMs": 120004, "recoverAfterMs": 1532, "resizeMs": None,
                      "meshAtCreate": True, "meshId": "mesh_hunter2", "meshJoined": False, "memberMs": None,
                      "providerTotalMs": 121536, "providerTimingsMs": {"create": 120004, "hunter2 " + VM: 5},
                      "imageVariant": None, "totalMs": 121540})
        other = event({"event": "vm_other", "vmId": VM})
        path = event_file({"service": VM_PROD, "id": "window", "needles": "vm_create"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-26T19:30:30Z", "--from-event", path],
                                                response={"result": {"events": {"events": [slow, other]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, header, rows = upload.call_args.args
        self.assertEqual(header["logs_dropped_unlisted"], 1)
        (row,) = rows
        self.assertEqual(row["log"], {"event": "vm_create", "ok": False, "recovered": False, "meshAtCreate": True,
                                      "meshJoined": False, "preMs": 3, "createMs": 120004, "recoverAfterMs": 1532,
                                      "providerTotalMs": 121536, "totalMs": 121540,
                                      "providerTimingsMs": {"create": 120004}})
        text = json.dumps(rows) + out
        for leak in (VM, logs.base.tag(VM), "hunter2", "1795721451000"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_window_keeps_a_vm_create_lines_send_cause_and_drops_the_rest(self):
        # cmux#65221: what the provider answered the create POST, and why a failed send failed (cmuxterm-hq#37692).
        cut = event({"event": "vm_create", "vmId": VM, "ok": False, "createMs": 44512, "totalMs": 44600,
                     "send": {"sendStatus": "none", "sendError": "timeout", "sendMs": 44500, "body": "hunter2"},
                     "failStatus": "none", "createCut": True, "failKind": "hunter2"})
        refused = event({"event": "vm_create", "vmId": VM, "ok": False, "createMs": 300, "totalMs": 420,
                         "send": {"sendStatus": 503, "sendMs": 290}, "failStatus": 503, "createCut": False,
                         "failKind": "capacity_overloaded"})
        polled = event({"event": "vm_create", "vmId": VM, "ok": True, "createMs": 21000, "totalMs": 22000,
                        "send": {"sendStatus": 202, "sendMs": 20010, "polls": 3, "pollFails": 0,
                                 "lastPollStatus": 201, "sendError": "hunter2 " + VM},
                        "failStatus": 9999})
        path = event_file({"service": VM_PROD, "id": "window", "needles": "vm_create"})
        try:
            code, out, _, upload = run_main(["--from", "2026-11-26T19:30:30Z", "--from-event", path],
                                            response={"result": {"events": {"events": [cut, refused, polled]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        logs_kept = [r["log"] for r in rows]
        self.assertIn({"event": "vm_create", "ok": False, "createCut": True, "createMs": 44512, "totalMs": 44600,
                       "send": {"sendStatus": "none", "sendError": "timeout", "sendMs": 44500},
                       "failStatus": "none"}, logs_kept)
        self.assertIn({"event": "vm_create", "ok": False, "createCut": False, "createMs": 300, "totalMs": 420,
                       "send": {"sendStatus": 503, "sendMs": 290}, "failStatus": 503,
                       "failKind": "capacity_overloaded"}, logs_kept)
        self.assertIn({"event": "vm_create", "ok": True, "createMs": 21000, "totalMs": 22000,
                       "send": {"sendStatus": 202, "sendMs": 20010, "polls": 3, "pollFails": 0,
                                "lastPollStatus": 201}}, logs_kept)
        text = json.dumps(rows) + out
        for leak in (VM, logs.base.tag(VM), "hunter2", "9999"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_window_keeps_a_vm_create_lines_failed_step_and_drops_free_text(self):
        # handlers/vms.ts createFailureOf: production's sub-second create 503s named their step, the reader dropped it.
        fenced = event({"event": "vm_create", "vmId": VM, "ok": False, "recoverMs": 120, "verifyImageMs": 90,
                        "totalMs": 400, "failedStep": "createSendUncertain", "failedStatus": 503})
        intent = event({"event": "vm_create", "vmId": VM, "ok": False, "totalMs": 300,
                        "failedStep": "persistCreateIntent: hunter2 " + VM, "failedStatus": None})
        junk = event({"event": "vm_create", "vmId": VM, "ok": False, "totalMs": 200,
                      "failedStep": "hunter2 " + VM, "failedStatus": 9999})
        path = event_file({"service": VM_PROD, "id": "window", "needles": "vm_create"})
        try:
            code, out, _, upload = run_main(["--from", "2026-11-26T19:30:30Z", "--from-event", path],
                                            response={"result": {"events": {"events": [fenced, intent, junk]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        logs_kept = [r["log"] for r in rows]
        self.assertIn({"event": "vm_create", "ok": False, "recoverMs": 120, "verifyImageMs": 90, "totalMs": 400,
                       "failedStep": "createSendUncertain", "failedStatus": 503}, logs_kept)
        self.assertIn({"event": "vm_create", "ok": False, "totalMs": 300, "failedStep": "persistCreateIntent",
                       "failedStatus": "none"}, logs_kept)
        self.assertIn({"event": "vm_create", "ok": False, "totalMs": 200}, logs_kept)
        text = json.dumps(rows) + out
        for leak in (VM, logs.base.tag(VM), "hunter2", "9999"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_window_keeps_a_vm_start_lines_split_and_drops_its_ids(self):
        # handlers/vms.ts timedStart: startMs is the provider's start call, totalMs the handler's whole time.
        start = event({"event": "vm_start", "vmId": VM, "route": "start", "ok": True, "stateBefore": None,
                       "stateAfter": "running", "ownMs": 140, "gateMs": 0, "rateMs": 120, "ownReadMs": 31,
                       "reattachMs": 9, "startMs": 412, "totalMs": 1630})
        resume = event({"event": "vm_start", "vmId": VM, "route": "hunter2", "ok": False, "stateBefore": "hunter2 " + VM,
                        "stateAfter": "paused", "readMs": 88, "startMs": 300, "totalMs": 420})
        path = event_file({"service": VM_PROD, "id": "window", "needles": "vm_start"})
        try:
            code, out, _, upload = run_main(["--from", "2026-11-26T19:30:30Z", "--from-event", path],
                                            response={"result": {"events": {"events": [start, resume]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        logs_kept = sorted((r["log"] for r in rows), key=json.dumps)
        self.assertIn({"event": "vm_start", "ok": True, "route": "start", "stateAfter": "running", "ownMs": 140,
                       "gateMs": 0, "rateMs": 120, "ownReadMs": 31, "reattachMs": 9, "startMs": 412,
                       "totalMs": 1630}, logs_kept)
        self.assertIn({"event": "vm_start", "ok": False, "stateAfter": "paused", "readMs": 88, "startMs": 300,
                       "totalMs": 420}, logs_kept)
        text = json.dumps(rows) + out
        for leak in (VM, logs.base.tag(VM), "hunter2"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_window_keeps_the_address_census_and_drops_network_ids_and_slugs(self):
        # workers/cmux-vm address-census.ts censusLogLines (cmux#66133): unlisted, run 46220753998 kept 0 rows.
        census = event({"event": "cmux_vm_address_census", "environment": "production", "at": "2026-11-29T03:05:00Z",
                        "account": {"total": 400, "running": 9, "starting": 0, "paused": 245, "pausing": 0,
                                    "stopped": 146, "holding": 254},
                        "owners": {"internal": 203, "customer": 51, "internalPaused": 200, "customerPaused": 45,
                                   "listed": 400, "complete": True},
                        "networks": [{"id": "vpc_hunter2", "slug": "acme-secret-team", "cidr": "10.0.0.0/20",
                                      "capacity": 4094, "held": 30, "ratio": 0.00733},
                                     {"id": "vpc_bot", "slug": "slack-bot", "cidr": "10.166.100.0/24",
                                      "capacity": 254, "held": 254, "ratio": 1},
                                     {"id": "vpc_x", "slug": "x", "cidr": "8.8.8.0/24 hunter2", "capacity": 254,
                                      "held": 1, "ratio": 0.004}],
                        "networksComplete": True, "alerts": 1})
        alert = event({"event": "cmux_vm_address_alert", "environment": "production", "network": "vpc_bot",
                       "slug": "slack-bot", "cidr": "10.166.100.0/24", "held": 254, "capacity": 254, "ratio": 1,
                       "threshold": 0.8, "internal": 203, "customer": 51, "internal_paused": 200,
                       "customer_paused": 45})
        path = event_file({"service": VM_PROD, "id": "window", "needles": "cmux_vm_address"})
        try:
            code, out, _, upload = run_main(["--from", "2026-11-29T03:00:00Z", "--from-event", path],
                                            response={"result": {"events": {"events": [census, alert]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        kept = {r["log"]["event"]: r["log"] for r in rows}
        self.assertEqual(kept["cmux_vm_address_census"], {
            "event": "cmux_vm_address_census", "environment": "production",
            "account": {"total": 400, "running": 9, "starting": 0, "paused": 245, "pausing": 0, "stopped": 146,
                        "holding": 254},
            "owners": {"internal": 203, "customer": 51, "internalPaused": 200, "customerPaused": 45, "listed": 400,
                       "complete": True},
            "networks": [{"held": 254, "capacity": 254, "cidr": "10.166.100.0/24", "ratio": 1.0},
                         {"held": 30, "capacity": 4094, "cidr": "10.0.0.0/20", "ratio": 0.007},
                         {"held": 1, "capacity": 254, "ratio": 0.004}],
            "networksComplete": True, "alerts": 1})
        self.assertEqual(kept["cmux_vm_address_alert"], {
            "event": "cmux_vm_address_alert", "environment": "production", "held": 254, "capacity": 254,
            "internal": 203, "customer": 51, "internal_paused": 200, "customer_paused": 45,
            "cidr": "10.166.100.0/24", "ratio": 1.0, "threshold": 0.8})
        text = json.dumps(rows) + out
        for leak in ("vpc_", "hunter2", "acme-secret-team", "slack-bot", "8.8.8.0"):
            self.assertNotIn(leak, text)

    def test_platform_window_keeps_forum_failure_rows_with_leg_and_cause_words(self):
        # cmux-platform src/server/forum/Forum.ts (#2946, #2965): msg-less, event-less rows the reader used to skip.
        auth = event({"forum": "unavailable", "leg": "auth",
                      "cause": "D1_ERROR: no such table: forum_tokens team_hunter2 deadbeefcafe0001"})
        store = event({"forum": "unavailable", "leg": "store 503", "cause": None})
        retry = event({"forum": "auth_retry", "cause": "Network connection lost."})
        odd = event({"forum": "unavailable", "leg": "https://x/hunter2", "cause": "{\"secret\":\"hunter2\"}"})
        path = event_file({"service": PROD, "id": "window", "needles": "forum"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-30T17:00:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": [auth, store, retry, odd]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        kept = [r["log"] for r in rows if "log" in r]
        tag = logs.base.tag
        self.assertIn({"forum": "unavailable", "leg": "auth", "cause": "D1_ERROR: no such table: forum_tokens",
                       "cause_tag": tag("D1_ERROR: no such table: forum_tokens team_hunter2 deadbeefcafe0001")}, kept)
        self.assertIn({"forum": "unavailable", "leg": "store 503", "cause": None}, kept)
        self.assertIn({"forum": "auth_retry", "cause": "Network connection lost.",
                       "cause_tag": tag("Network connection lost.")}, kept)
        self.assertIn({"forum": "unavailable", "leg": "other", "cause_tag": tag("{\"secret\":\"hunter2\"}")}, kept)
        text = json.dumps(rows) + out
        for leak in ("hunter2", "deadbeefcafe0001", "team_"):
            self.assertNotIn(leak, text)
        self.assertEqual(logs.window_needle(["auth_retry"]), "auth_retry")
        self.assertEqual(logs.window_needle(["unavailable"]), "unavailable")
        self.assertTrue(logs.count_needle_ok("auth_retry"))

    def test_the_address_census_is_a_window_needle(self):
        self.assertEqual(logs.window_needle(["cmux_vm_address_census"]), "cmux_vm_address_census")

    def test_team_read_keeps_the_snapshot_reapers_census_and_drops_its_ids(self):
        # cmux-platform Sweep.ts reapSnapshots: `{"event": ...}` lines, dropped as unlisted before (run 46141895410).
        snap = "cmuxnp-dev-cld-snap-0000aaaa1111bbbb2222"
        census = event({"level": "error", "event": "cloud.snapshot.census", "stream": "hunter2", "team": TEAM,
                        "listed": 96, "complete": True, "foreign": 3, "named": 90, "unnamed": 6, "unnamed_due": 0,
                        "oldest_unnamed_h": 7, "age_h": 24, "mode": "on"})
        reaped = event({"level": "warn", "event": "cloud.snapshot.reaped", "stream": "s", "team": TEAM,
                        "snapshot": "snp_hunter2", "slug": snap, "machine": VM, "created_at": 1795721451000})
        failed = event({"level": "error", "event": "cloud.snapshot.reap_failed", "team": TEAM, "snapshot": "x",
                        "slug": snap, "machine": None, "created_at": 1795721451000, "error": "hunter2 " + snap})
        swept = event({"level": "error", "event": "cloud.orphan.sweep_failed", "stream": "s", "team": TEAM,
                       "code": "cloud.provider.unavailable", "error": "hunter2"})
        odd = event({"level": "error", "event": "cloud.orphan.sweep_failed", "team": TEAM, "code": "Hunter2 " + snap})
        other = event({"event": "cloud.snapshot.someday", "team": TEAM})
        head, rows = logs.publish([census, reaped, failed, swept, odd, other], ["cloud.snapshot", "cloud.orphan"], TEAM)
        self.assertEqual([r["log"] for r in rows], [
            {"event": "cloud.snapshot.census", "listed": 96, "foreign": 3, "named": 90, "unnamed": 6, "unnamed_due": 0,
             "oldest_unnamed_h": 7, "age_h": 24, "complete": True, "mode": "on"},
            {"event": "cloud.snapshot.reaped", "has_machine": True},
            {"event": "cloud.snapshot.reap_failed", "has_machine": False},
            {"event": "cloud.orphan.sweep_failed", "code": "cloud.provider.unavailable", "team": logs.base.tag(TEAM),
             "why": "other"},
            {"event": "cloud.orphan.sweep_failed", "team": logs.base.tag(TEAM), "why": "other"},
        ])
        self.assertEqual(head["unlisted_msgs"], {"cloud.snapshot.someday": 1})
        text = json.dumps(rows) + json.dumps(head)
        for leak in (TEAM, VM, snap, "snp_hunter2", "hunter2", "1795721451000"):
            self.assertNotIn(leak, text)
        self.assertEqual(logs.window_needle(["cloud.snapshot.census"]), "cloud.snapshot.census")

    def test_an_orphan_search_says_why_it_failed_and_what_it_found_with_no_name(self):
        def said(kind, **more):
            return logs.snapshot_event({"event": "cloud.orphan." + kind, "stream": "cloud:" + TEAM, "team": TEAM, **more})
        team = {"team": logs.base.tag(TEAM)}
        for error, why in (("an orphan-report transport is unavailable",) * 2,
                           ("TeamDO's tenant read did not answer; retry",) * 2,
                           ("VM API: HTTP 503 hunter2", "VM API: HTTP 503"), ("hunter2 " + VM, "other"), (None, "other")):
            self.assertEqual(said("sweep_failed", code="cloud.provider.unavailable", error=error),
                             {"event": "cloud.orphan.sweep_failed", "code": "cloud.provider.unavailable", **team, "why": why})
        self.assertEqual(said("suspect", name="hunter2", provider_id="x", reason="deleted"),
                         {"event": "cloud.orphan.suspect", **team, "reason": "deleted"})
        self.assertEqual(said("would_reap", name="hunter2", machine=VM, reason="hunter2"),
                         {"event": "cloud.orphan.would_reap", **team, "has_machine": True})
        self.assertEqual(said("sweep_unfinished", tried_at=5), {"event": "cloud.orphan.sweep_unfinished", **team})

    def test_team_read_keeps_a_machines_cleanup_events_with_tagged_ids_only(self):
        # cmux-platform CloudCore.ts: test reap, retention and purge write `{"event": ...}` lines; staging run
        # 46197588168 kept 0 rows while its header counted 433 cloud.machine.test_reaped among the dropped.
        stream = "cloud:" + TEAM
        reaped = event({"level": "warn", "event": "cloud.machine.test_reaped", "stream": stream, "team": TEAM,
                        "machine": VM, "name": "hunter2 box", "created_at": 1795721451000,
                        "expires_at": 1795721452000, "origin": "Hunter2 CI"})
        due = event({"level": "warn", "event": "cloud.machine.test_reap_due", "stream": stream, "team": TEAM,
                     "machine": VM, "name": "hunter2", "created_at": 1795721451000, "hours": 6, "mode": "warn"})
        purged = event({"event": "cloud.machine.purged", "reason": "cloud.quota.vm_limit", "stream": stream, "team": TEAM,
                        "machine": VM, "deleted_at": 1795721451000, "status": "paused", "refused": None})
        evict = event({"level": "warn", "event": "cloud.machine.evict_due", "stream": stream, "team": TEAM,
                       "machine": VM, "reason": "Hunter2 words", "evict_at": 1795721451000, "mode": "sometimes"})
        head, rows = logs.publish([reaped, due, purged, evict], ["cloud.machine"], TEAM)
        tags = {"team": logs.base.tag(TEAM), "machine": logs.base.tag(VM), "stream": logs.base.tag(stream)}
        self.assertEqual([r["log"] for r in rows], [
            {"event": "cloud.machine.test_reaped", **tags, "has_expiry": True},
            {"event": "cloud.machine.test_reap_due", **tags, "hours": 6, "mode": "warn"},
            {"event": "cloud.machine.purged", **tags, "reason": "cloud.quota.vm_limit", "status": "paused"},
            {"event": "cloud.machine.evict_due", **tags},
        ])
        self.assertNotIn("unlisted_msgs", head)
        text = json.dumps(rows) + json.dumps(head)
        for leak in (TEAM, VM, stream, "hunter2", "Hunter2", "1795721451000", "1795721452000"):
            self.assertNotIn(leak, text)
        self.assertEqual(logs.window_needle(["cloud.machine.test_reaped"]), "cloud.machine.test_reaped")

    def test_cmux_vm_window_keeps_the_create_queues_fields(self):
        # cmux#61073 limits/create-admission.ts: a refused create's line and a create sent without the queue.
        refused = event({"event": "vm_create", "vmId": VM, "ok": False, "preMs": 4, "admitWaitMs": 61, "admitQueueMs": 0,
                         "admitInFlight": 3, "admitQueued": 2, "admission": "queue_full", "admitRetryAfterMs": 28000,
                         "totalMs": 70})
        odd = event({"event": "vm_create", "vmId": VM, "ok": True, "admission": "hunter2", "admitQueued": "7"})
        unavailable = event({"event": "vm_create_admission_unavailable", "vmId": VM})
        limit = {"event": "vm_create_over_limit", "vmLimit": 20, "vmLive": 0, "heldCreates": 20, "overCreates": 19,
                 "oldestHeldMin": 32}
        path = event_file({"service": VM_PROD, "id": "window", "needles": "vm_create"})
        try:
            code, _, _, upload = run_main(["--from", "2026-11-26T19:30:30Z", "--from-event", path],
                                          response={"result": {"events": {"events": [refused, odd, unavailable,
                                                                                         event({**limit, "vmId": VM})]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        logs_kept = sorted((r["log"] for r in rows), key=json.dumps)
        self.assertIn({"event": "vm_create", "ok": False, "preMs": 4, "admitWaitMs": 61, "admitQueueMs": 0,
                       "admitInFlight": 3, "admitQueued": 2, "admission": "queue_full", "admitRetryAfterMs": 28000,
                       "totalMs": 70}, logs_kept)
        self.assertIn({"event": "vm_create", "ok": True}, logs_kept)
        self.assertIn({"event": "vm_create_admission_unavailable"}, logs_kept)
        self.assertIn(limit, logs_kept)
        text = json.dumps(rows)
        for leak in (VM, "hunter2"):
            self.assertNotIn(leak, text)

    def test_cmux_vm_refuses_an_id_scoped_read(self):
        path = event_file({"service": VM_STAGING, "id": VM, "needles": "pause"})
        try:
            code, _, query, upload = run_main(["--from", "2026-11-16T13:30:00Z", "--from-event", path])
        finally:
            os.unlink(path)
        self.assertNotEqual(code, 0)
        query.assert_not_called()
        upload.assert_not_called()

    def test_inputs_come_from_the_event_file_and_stdout_is_count_and_pointer(self):
        own = event({"msg": LISTED, "machine": VM, "outcome": "refused"})
        foreign = event({"msg": LISTED, "machine": "vm_foreign"})
        path = event_file({"service": STAGING, "id": VM, "needles": LISTED})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-11T13:20:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": [own, foreign]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        self.assertEqual(query.call_args.args[1], STAGING)
        token, header, rows = upload.call_args.args
        self.assertEqual(token, "fixture-hq-token")
        self.assertEqual((header["service"], header["id_kind"], header["id"]), (STAGING, "vm", logs.base.tag(VM)))
        self.assertEqual(header["events_in_window"], 1)
        self.assertEqual([r["log"]["machine"] for r in rows], [logs.base.tag(VM)])
        self.assertEqual(json.loads(out), {"row_count": 1, "pointer": "https://github.com/manaflow-ai/cmuxterm-hq/issues/9"})
        for leak in (VM, logs.base.tag(VM), LISTED, "refused", "fixture-token", "fixture-hq-token"):
            self.assertNotIn(leak, out)

    def test_the_private_store_is_verified_before_any_query(self):
        args = ["--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", TEAM, "--needles", LISTED]
        for repo in ({"private": False, "full_name": logs.base.HQ_REPO}, {"private": True, "full_name": "someone/else"}, None):
            with self.subTest(repo=repo), \
                    patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch", "HQ_GH_TOKEN": "fixture-hq-token"}), \
                    patch.object(logs.sys, "argv", ["logs", *args]), \
                    patch.object(logs.base, "hq_request", return_value=repo), patch.object(logs, "query") as query:
                with self.assertRaisesRegex(SystemExit, "expected private repository"):
                    logs.main()
                query.assert_not_called()

    def test_a_failed_private_upload_prints_nothing(self):
        output = io.StringIO()
        response = {"result": {"events": {"events": [event({"msg": LISTED, "team": TEAM})]}}}
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", TEAM, "--needles", LISTED]
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), \
                patch.object(logs.sys, "stdout", output), patch.object(logs, "query", return_value=response), \
                patch.object(logs.base, "private_destination", return_value="fixture-hq-token"), \
                patch.object(logs.base, "private_upload", side_effect=SystemExit("private log store refused: HTTP 403")):
            with self.assertRaisesRegex(SystemExit, "private log store refused"):
                logs.main()
        self.assertEqual(output.getvalue(), "")


class IdFilterTests(unittest.TestCase):
    def test_a_machine_id_keeps_only_lines_parsed_as_that_machine(self):
        own = event({"msg": LISTED, "machine": VM})
        alias = event({"msg": LISTED, "machineId": VM, "team": "team_any"})
        foreign = event({"msg": LISTED, "machine": "vm_foreign"}, url="https://platform.example/v1/machines/" + VM)
        missing = event({"msg": LISTED}, url="https://platform.example/v1/machines/" + VM)
        team_only = event({"msg": LISTED, "team": TEAM})
        self.assertEqual(len(rows_for([own, alias, foreign, missing, team_only], VM)), 2)

    def test_a_team_id_keeps_only_lines_parsed_as_that_team(self):
        own = event({"msg": LISTED, "team": TEAM, "machine": "vm_any"})
        alias = event({"msg": LISTED, "teamId": TEAM})
        foreign = event({"msg": LISTED, "team": "team_foreign"}, url="https://platform.example/v1/teams/" + TEAM)
        machine_only = event({"msg": LISTED, "machine": VM})
        self.assertEqual(len(rows_for([own, alias, foreign, machine_only], TEAM)), 2)

    def test_conflicts_duplicates_and_non_strings_fail_closed(self):
        cases = [
            event({"msg": LISTED, "machine": VM, "machineId": "vm_foreign"}),
            event({"msg": LISTED, "machine": VM, "vm": {"id": VM}}),
            event('{"msg":"' + LISTED + '","machine":"vm_foreign","machine":"' + VM + '"}'),
            event({"msg": LISTED, "machine": VM + "-suffix"}),
            event({"msg": LISTED, "machine": None}),
            event({"msg": LISTED, "machine": [VM]}),
            event("plain text that mentions " + VM),
        ]
        conflicting_source = event({"msg": LISTED, "machine": VM})
        conflicting_source["source"] = {"msg": LISTED, "machine": "vm_foreign"}
        cases.append(conflicting_source)
        for i, candidate in enumerate(cases):
            with self.subTest(case=i):
                self.assertEqual(rows_for([candidate], VM), [])
        self.assertEqual(rows_for([event({"msg": LISTED, "team": TEAM, "teamId": "team_foreign"})], TEAM), [])

    def test_a_production_event_with_plain_message_text_keeps_its_source_id(self):
        # Workers Logs' shape: $metadata.message is the line's msg text, source the parsed line. Every production
        # team and vm read until 2026-11-22 kept 0 events (hq#18697, hq#18725) because the plain text failed closed.
        own = event(LISTED)
        own["source"] = {"msg": LISTED, "team": TEAM}
        foreign = event(LISTED)
        foreign["source"] = {"msg": LISTED, "team": "team_foreign"}
        bare = event(LISTED)
        self.assertEqual(len(rows_for([own, foreign, bare], TEAM)), 1)
        dup = event(LISTED)
        dup["source"] = '{"msg":"' + LISTED + '","team":"team_foreign","team":"' + TEAM + '"}'
        self.assertEqual(rows_for([dup], TEAM), [])

    def test_scope_comes_before_counts(self):
        good = event({"msg": LISTED, "team": TEAM})
        bad = event({"msg": "private text from another team", "team": "team_foreign"})
        head, rows = logs.publish([good, bad], [LISTED], TEAM)
        self.assertEqual(head["events_in_window"], 1)
        # The window's own count, before the id filter: zero here says the query read nothing, not that no row was
        # this id's (the 12:50Z read, hq#11503, could not tell the two apart).
        self.assertEqual(head["events_scanned"], 2)
        self.assertNotIn("logs_dropped_unlisted", head)
        self.assertEqual(len(rows), 1)


class CloudV2Tests(unittest.TestCase):
    M = "m_2af4eb7bb93531187826"

    def test_a_cloud_v2_machine_is_a_machine_read_of_its_own_lines(self):
        self.assertEqual(logs.id_kind(self.M), "vm")
        mine = event({"event": "cv2.idle.held", "machine": self.M, "why": "warm", "retry_s": 30})
        other = event({"event": "cv2.idle.held", "machine": "m_ffff", "why": "warm", "retry_s": 30})
        head, rows = logs.publish([mine, other], ["cv2.idle"], self.M)
        self.assertEqual(head["events_in_window"], 1)
        self.assertEqual(rows[0]["log"], {"event": "cv2.idle.held", "machine": logs.base.tag(self.M),
                                          "retry_s": 30, "why": ["warm"]})
        self.assertNotIn(self.M, json.dumps(rows))

    def test_a_refused_route_keeps_its_wait_and_the_host_facts_as_kinds(self):
        row = logs.line(event({"event": "cv2.model_access.refused", "machine": self.M, "agent": "codex",
                               "reason": "team-unreachable", "waited_ms": 20012, "kick": "unresolved",
                               "host": "t-abc.cmux.internal", "addr": "none", "curl": "6", "hosts": "0",
                               "up": "41"}))
        self.assertEqual(row["log"], {"event": "cv2.model_access.refused", "machine": logs.base.tag(self.M),
                                      "waited_ms": 20012, "agent": "codex", "reason": "team-unreachable",
                                      "kick": "unresolved", "host_kind": "cmux_internal", "addr_kind": "none",
                                      "curl": 6, "hosts_lines": 0, "up_s": 41})
        row = logs.line(event({"event": "cv2.model_access.edge_kick", "machine": self.M, "outcome": "resolved",
                               "host": "edge.example.com", "addr": "10.1.2.3", "curl": "x"}))
        self.assertEqual({k: row["log"].get(k) for k in ("outcome", "host_kind", "addr_kind", "curl")},
                         {"outcome": "resolved", "host_kind": "other", "addr_kind": "private", "curl": None})
        self.assertNotIn("edge.example.com", json.dumps(row))
        self.assertNotIn("10.1.2.3", json.dumps(row))

    def test_a_hold_with_a_word_that_is_not_a_token_keeps_no_why(self):
        row = logs.line(event({"event": "cv2.idle.held", "machine": self.M, "why": "warm,Bad Word"}))
        self.assertNotIn("why", row["log"])


class ProjectionTests(unittest.TestCase):
    def test_an_unlisted_or_tenant_line_never_reaches_a_row(self):
        for line, why in (({"msg": "the merger closes friday", "team": TEAM}, "unlisted"),
                          ({"msg": LISTED + ": hunter2", "team": TEAM}, "unlisted"),
                          ({"msg": LISTED, "team": TEAM, "source": "automation", "run": "r1"}, "tenant")):
            with self.subTest(line=line):
                counts = {}
                row = logs.line(event(line), counts)
                self.assertNotIn("log", row)
                self.assertEqual(counts, {f"logs_dropped_{why}": 1})
                self.assertNotIn("merger", json.dumps(row))
                self.assertNotIn("hunter2", json.dumps(row))

    def test_cloud_v2_wake_lines_keep_their_step_splits(self):
        # cmux-platform#3676: cloud.v2.resume (control plane) and cloud.v2.owner_resume (carrier) split a slow wake.
        row = logs.line(event({"msg": "cloud.v2.resume", "team": TEAM, "machine": VM, "outcome": "ok",
                               "total_ms": 5100, "call_ms": 4800, "credits": True, "wait_ms": 120, "exec_ms": 90,
                               "secret": "hunter2"}))
        self.assertEqual(row["log"], {"msg": "cloud.v2.resume", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "outcome": "ok", "total_ms": 5100,
                                      "call_ms": 4800, "credits": True, "wait_ms": 120, "exec_ms": 90})
        row = logs.line(event({"msg": "cloud.v2.owner_resume", "machine": VM, "outcome": "ok", "path": "start",
                               "total_ms": 4700, "read_ms": 30, "join_ms": 5, "call_ms": 900, "wait_ms": 3000,
                               "bind_ms": 400, "vm_api_ms": 700, "provider_ms": 2500}))
        self.assertEqual(row["log"], {"msg": "cloud.v2.owner_resume", "machine": logs.base.tag(VM), "outcome": "ok",
                                      "path": "start", "total_ms": 4700, "read_ms": 30, "join_ms": 5,
                                      "call_ms": 900, "wait_ms": 3000, "bind_ms": 400, "vm_api_ms": 700,
                                      "provider_ms": 2500})
        self.assertNotIn("hunter2", json.dumps(row))

    def test_an_edge_dns_check_keeps_why_outcome_exit_and_ms(self):
        # cmux-platform#2242 CloudCore.checkEdgeDns: the 2026-11-26 21:46Z signed-out read dropped it as unlisted.
        row = logs.line(event({"msg": "cloud.machine.edge_dns", "team": TEAM, "machine": VM, "why": "bind",
                               "outcome": "kicked", "exit": 0, "dns_upstream": "10.0.0.2,fd00::1", "ms": 812}))
        self.assertEqual(row["log"], {"msg": "cloud.machine.edge_dns", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "why": "bind", "outcome": "kicked", "exit": 0,
                                      "ms": 812})
        self.assertNotIn("10.0.0.2", json.dumps(row))

    def test_a_mesh_acl_backoff_keeps_its_member_count_budget_and_retry_after(self):
        # cmux-platform vmapi/Network.ts backoff(): the 2026-11-29 19:20Z team read kept only outcome "backoff", so
        # a mesh whose every ACL write was refused (HTTP 429) could not name the limit it hit.
        row = logs.line(event({"msg": "cloud mesh acl", "outcome": "backoff", "team": TEAM, "mesh": "mesh_secret",
                               "vms": 21, "budget": "firewallRule.perMesh", "retry_after_s": 60}))
        self.assertEqual(row["log"], {"msg": "cloud mesh acl", "outcome": "backoff", "team": logs.base.tag(TEAM),
                                      "vms": 21, "budget": "firewallRule.perMesh", "retry_after_s": 60})
        for budget in ("has space", "x" * 65, "1abc"):
            row = logs.line(event({"msg": "cloud mesh acl", "outcome": "backoff", "budget": budget}))
            self.assertNotIn("budget", row["log"])
        row = logs.line(event({"msg": "cloud mesh acl", "outcome": "kept", "acl_version": 4, "vms": 13,
                               "unreached": 13}))
        self.assertEqual(row["log"], {"msg": "cloud mesh acl", "outcome": "kept", "acl_version": 4, "vms": 13,
                                      "unreached": 13})

    def test_a_dropped_token_msg_is_named_and_free_text_is_not(self):
        counts = {}
        for msg in ("cloud.someday.new_line", "cloud.someday.new_line", "the merger closes friday",
                    "cloud.x." + VM, LISTED + ": hunter2"):
            logs.line(event({"msg": msg, "team": TEAM}), counts)
        self.assertEqual(counts["logs_dropped_unlisted"], 5)
        self.assertEqual(counts["unlisted_msgs"], {"cloud.someday.new_line": 2})
        text = json.dumps(counts)
        for leak in ("merger", "hunter2", VM):
            self.assertNotIn(leak, text)

    def test_named_unlisted_msgs_are_bounded(self):
        counts = {}
        for i in range(logs.UNLISTED_NAMED_MAX + 5):
            logs.line(event({"msg": f"cloud.someday.line_{chr(97 + i % 26)}{chr(97 + i // 26)}"}), counts)
        self.assertEqual(len(counts["unlisted_msgs"]), logs.UNLISTED_NAMED_MAX)

    def test_a_listed_line_keeps_typed_fields_with_ids_hashed(self):
        row = logs.line(event({"msg": LISTED, "team": TEAM, "machine": VM, "outcome": "refused", "status": 409,
                               "error": "upstream said hunter2", "why": "free text with spaces", "body": {"k": "v"}}))
        self.assertEqual(row["log"], {"msg": LISTED, "team": logs.base.tag(TEAM), "machine": logs.base.tag(VM),
                                      "outcome": "refused", "status": 409, "error": True})
        text = json.dumps(row)
        for leak in (TEAM, VM, "hunter2", "token=abc", "free text"):
            self.assertNotIn(leak, text)

    def test_a_failed_spare_promotion_keeps_its_step_image_revision_and_recycled(self):
        # cmux-platform#2318: a spare whose bind's edge name check stayed unresolved leaves the pool; the cold-start
        # tables count these per image, so the image's build revision is kept and the rest of its name dropped.
        row = logs.line(event({"msg": "cloud.spare.promotion_failed", "team": TEAM, "step": "edge_dns",
                               "image": "cmuxnp-prod-vmimg-2d3eba54c1-2-1", "recycled": True, "error": "x y"}))
        self.assertEqual(row["log"], {"msg": "cloud.spare.promotion_failed", "team": logs.base.tag(TEAM),
                                      "step": "edge_dns", "recycled": True, "image_rev": "2d3eba54",
                                      "error": True})
        self.assertNotIn("cmuxnp-prod", json.dumps(row))
        for image in ("no-revision-here", 7, "x" * 97):
            with self.subTest(image=image):
                row = logs.line(event({"msg": "cloud.spare.promotion_failed", "step": "edge_dns", "image": image}))
                self.assertNotIn("image_rev", row["log"])

    def test_a_failed_alarm_and_a_large_lease_store_keep_their_code_and_counts_only(self):
        counts = {"leases": 4986, "released": 3100, "failed": 6, "bound": 1880, "kib": 2047}
        for line, kept in (
            ({"msg": "machines.alarm.failed", "code": "value_too_big", "error": "Error: secret text", **counts},
             {"code": "value_too_big", "error": True, **counts}),
            ({"msg": "machines.lease.store_large", **counts}, counts),
            ({"msg": "machines.lease.pruned", "leases": 2600}, {"leases": 2600}),
            ({"msg": "machines.lease.store_large", "leases": "many", "kib": "x"}, {}),
            ({"msg": "machines.lease.machine_deleted", "leases": 48, "unknown": 2, "left": 2508},
             {"leases": 48, "unknown": 2, "left": 2508}),
            ({"msg": "machines.lease.machine_deleted", "outcome": "failed", "error": "Error: secret text"},
             {"outcome": "failed", "error": True}),
            ({"msg": "machines.lease.rows", "outcome": "copying", "bound": 2558, "copied": 200, "left": 2358,
              "differs": 1, "row_only": 0, "where": "alarm", "marked": True},
             {"outcome": "copying", "bound": 2558, "copied": 200, "left": 2358, "differs": 1, "row_only": 0,
              "where": "alarm", "marked": True}),
            ({"msg": "machines.lease.rows_failed", "error": "Error: secret text"}, {"error": True}),
            ({"msg": "machines.lease.machine_deleted", "unknown": "secret", "left": "secret"}, {}),
        ):
            with self.subTest(line=line):
                row = logs.line(event({**line, "team": TEAM}))
                self.assertEqual(row["log"], {"msg": line["msg"], "team": logs.base.tag(TEAM), **kept})
                self.assertNotIn("secret", json.dumps(row))

    def test_a_no_shape_create_counts_by_the_size_it_asked_never_whose(self):
        # cmux-platform#2882: pre_no_shape was 0.29 of staging's create misses (2026-11-29) with no line naming the
        # size; a window read groups them by cpu/memory/disk so the Scaler's spare shapes can follow the asks.
        line = {"msg": "cloud.spare.no_shape", "cpu": 4, "memory_mb": 8192, "disk_mb": 20480, "named": 2,
                "team": TEAM, "user": "user_secret"}
        head, rows = logs.window_totals([event(line), event(line)], ["cloud.spare.no_shape"])
        self.assertEqual([(r["log"], r["n"]) for r in rows],
                         [({"msg": "cloud.spare.no_shape", "cpu": 4, "memory_mb": 8192, "disk_mb": 20480,
                            "named": 2}, 2)])
        self.assertNotIn("user_secret", json.dumps(rows))

    def test_the_spare_gateway_read_keeps_its_booleans_and_mode(self):
        # cmux-platform#1629: the 2026-11-22 09:13Z gateway claim's line was dropped unlisted (hq#18324).
        for mode, kept in (("gateway", "gateway"), (None, "null"), ("unread", "unread")):
            with self.subTest(mode=mode):
                row = logs.line(event({"msg": "cloud.spare.gateway_read", "team": TEAM, "lacks": True,
                                       "shared": False, "host": "yes", "mode": mode}))
                self.assertEqual(row["log"], {"msg": "cloud.spare.gateway_read", "team": logs.base.tag(TEAM),
                                              "mode": kept, "lacks": True, "shared": False})
                self.assertNotIn(TEAM, json.dumps(row))

    def test_an_edge_no_rule_keeps_whether_the_machine_stayed_on_the_refresh_schedule(self):
        # cmux-platform#2662: a no_rule refresh keeps the machine rechecking for 2 h; `kept` says it did.
        for msg in ("cloud coderouter edge", "cloud platform edge"):
            for kept in (True, False):
                with self.subTest(msg=msg, kept=kept):
                    row = logs.line(event({"msg": msg, "outcome": "no_rule", "machine": VM, "kept": kept}))
                    self.assertEqual(row["log"], {"msg": msg, "outcome": "no_rule", "machine": logs.base.tag(VM),
                                                  "kept": kept})
                    self.assertNotIn(VM, json.dumps(row))

    def test_a_stale_gateway_token_keeps_its_route_and_age_only(self):
        # cmux-platform#2648: an expired machine token answered 503 + retry logs its route and seconds stale.
        for route, read in (("gateway", "gateway"), ("router", "router"), ("x" * 80, "other")):
            with self.subTest(route=route):
                row = logs.line(event({"msg": "inference.gateway_token_stale", "route": route, "stale_s": 42}))
                self.assertEqual(row["log"], {"msg": "inference.gateway_token_stale", "route": read, "stale_s": 42})

    def test_a_late_bind_line_keeps_the_agent_state_and_whether_it_was_kicked(self):
        # cmux-platform#2182: a guest unbound at 120 s is read and its stuck bind agent restarted; the line says which
        # hold it was (Noise key, restart gate, unit down) as fixed tokens, never the agent's text.
        out = ("uptime_s=121\nbind_file=present\nbound_file=missing\nhost_service=active\nnoise_identity=0\n"
               "agent_bind=noise_key_wait\nagent_bind_lines=1\nnameservers=10.0.0.53,\n")
        row = logs.line(event({"msg": "cloud.machine.bind_late", "team": TEAM, "machine": VM, "ms": 120400,
                               "kicked": "yes", "bind_probe": {"outcome": "ran", "ms": 900, "exit": 0, "out": out}}))
        log = row["log"]
        self.assertEqual(log["msg"], "cloud.machine.bind_late")
        self.assertEqual(log["kicked"], "yes")
        probe = log["bind_probe"]
        self.assertEqual((probe["bound_file"], probe["host_service"], probe["noise_identity"],
                          probe["agent_bind"], probe["agent_bind_lines"]),
                         ("missing", "active", 0, "noise_key_wait", 1))
        row = logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM, "kicked": "maybe /etc/x",
                               "bind_probe": {"outcome": "ran", "out": "agent_bind=bind: bound machine=m_1\n"
                                                                       "host_service=Active!\n"}}))
        self.assertNotIn("kicked", row["log"])
        self.assertEqual((row["log"]["bind_probe"]["agent_bind"], row["log"]["bind_probe"]["host_service"]),
                         ("other", "other"))
        self.assertNotIn("m_1", json.dumps(row))
        row = logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM, "bind_probe": {
            "outcome": "ran", "out": "agent_bind=no_line\nagent_journal_lines=42\nagent_last=updater\n"}}))
        self.assertEqual((row["log"]["bind_probe"]["agent_last"], row["log"]["bind_probe"]["agent_journal_lines"]),
                         ("updater", 42))
        row = logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM, "bind_probe": {
            "outcome": "ran", "out": "agent_last=/var/lib/cmux secret\nagent_journal_lines=x1\n"}}))
        self.assertEqual(row["log"]["bind_probe"]["agent_last"], "other")
        self.assertNotIn("agent_journal_lines", row["log"]["bind_probe"])
        self.assertNotIn("secret", json.dumps(row))
        # The updater's line class, the last cloud line apart and the pre-bind flip count (a count past 1 is a loop).
        row = logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM, "bind_probe": {
            "outcome": "ran", "out": "agent_last=updater_flipped\nagent_cloud_last=waiting_bind_file\nagent_flips=7\n"}}))
        probe = row["log"]["bind_probe"]
        self.assertEqual((probe["agent_last"], probe["agent_cloud_last"], probe["agent_flips"]),
                         ("updater_flipped", "waiting_bind_file", 7))
        row = logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM, "bind_probe": {
            "outcome": "ran", "out": "agent_cloud_last=secret line\nagent_flips=7x\n"}}))
        self.assertEqual(row["log"]["bind_probe"]["agent_cloud_last"], "other")
        self.assertNotIn("agent_flips", row["log"]["bind_probe"])
        self.assertNotIn("secret", json.dumps(row))
        self.assertNotIn("10.0.0", json.dumps(logs.line(event({"msg": "cloud.machine.bind_late", "machine": VM,
                                                               "bind_probe": {"outcome": "ran", "out": out}}))))

    def test_the_edge_dns_check_keeps_outcome_exit_and_why_but_no_upstream(self):
        # Production 2026-11-26 21:46Z: a fresh create's agents had no edge route and this line was dropped unlisted (hq#30520).
        row = logs.line(event({"msg": "cloud.machine.edge_dns", "team": TEAM, "machine": VM, "why": "bind",
                               "outcome": "kicked", "exit": 0, "dns_upstream": "10.0.0.2,", "ms": 4210}))
        self.assertEqual(row["log"], {"msg": "cloud.machine.edge_dns", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "outcome": "kicked", "ms": 4210,
                                      "exit": 0, "why": "bind"})
        odd = logs.line(event({"msg": "cloud.machine.edge_dns", "machine": VM, "why": "free text", "exit": True,
                               "outcome": "unresolved"}))
        self.assertNotIn("why", odd["log"])
        self.assertNotIn("exit", odd["log"])
        self.assertNotIn("10.0.0.2", json.dumps(row))

    def test_an_unresolved_edge_dns_keeps_resolv_as_link_kind_and_counts_only(self):
        # cmux-platform#2777 adds guest.resolv (/etc/resolv.conf's link and lines) to the unresolved edge_dns row, for
        # the vault probe's guest-DNS reds (cmuxterm-hq run 46250339872); its search words stay on the machine.
        guest = {"resolv": "link:../run/systemd/resolve/stub-resolv.conf|nameserver 127.0.0.53|search tenant-corp.example cmux.internal|options edns0 trust-ad"}
        row = logs.line(event({"msg": "cloud.machine.edge_dns", "machine": VM, "outcome": "unresolved", "guest": guest}))
        self.assertEqual(row["log"]["guest"]["resolv"], {"link": "stub", "nameservers": 1, "nameserver_kinds": ["loopback"],
                                                          "search_internal": True, "options_lines": 1})
        self.assertNotIn("tenant-corp", json.dumps(row))
        flat = logs.edge_dns_resolv("file|nameserver 10.0.0.2|nameserver 8.8.8.8")
        self.assertEqual((flat["link"], flat["nameservers"], flat["nameserver_kinds"]), ("file", 2, ["private", "public"]))
        self.assertEqual(logs.edge_dns_resolv("link:/somewhere/else")["link"], "other")

    def test_an_unresolved_edge_dns_keeps_guest_facts_as_counts_and_flags_only(self):
        # Production 2026-11-26 21:50Z, 22:15Z and 23:48Z: three cloud-chat auth.signed_out guests stayed unresolved
        # after every kick; cmux-platform#2293 logs their DNS facts as `guest`, raw text a tenant's lookups can be in.
        guest = {
            "hosts": "100.64.1.7 coderouter.cmux.internal|",
            "confd": "/run/systemd/resolved.conf.d/61-freestyle-tls.conf:[Resolve]|DNS=100.64.1.1|"
                     "Domains=~cmux.internal|/etc/systemd/resolved.conf.d/cmux scope.conf:x|",
            "status": "Global|resolv.conf mode: stub|Link 2 (eth0)|Current DNS Server: 100.64.1.1|"
                      "DNS Servers: 100.64.1.1 1.1.1.1|DNS Domain: ~cmux.internal|",
            "journal": "Using degraded feature set UDP instead of EDNS0 for DNS server 100.64.1.1.|"
                       "Timeout while resolving secret-tenant.example.com|Started Network Name Resolution.|",
        }
        row = logs.line(event({"msg": "cloud.machine.edge_dns", "team": TEAM, "machine": VM, "why": "claim",
                               "outcome": "unresolved", "exit": 3, "ms": 22606, "guest": guest}))
        self.assertEqual(row["log"]["guest"], {
            "hosts_lines": 1, "hosts_addr": "cgnat",
            "confd_files": ["61-freestyle-tls.conf"], "confd_internal": True, "confd_dns_lines": 1,
            "status_links": 1, "status_internal_scope": True, "status_current_server": True, "status_servers": 2,
            "journal": {"lines": 3, "timed_out": 1, "degraded": 1, "started": 1},
        })
        text = json.dumps(row)
        for leak in ("secret-tenant", "100.64.1.7", "1.1.1.1", "cmux scope"):
            self.assertNotIn(leak, text)
        kicked = logs.line(event({"msg": "cloud.machine.edge_dns", "machine": VM, "outcome": "kicked", "guest": guest}))
        self.assertNotIn("guest", kicked["log"])
        empty = logs.line(event({"msg": "cloud.machine.edge_dns", "machine": VM, "outcome": "unresolved",
                                 "guest": {"hosts": ""}}))
        self.assertEqual(empty["log"]["guest"], {"hosts_lines": 0, "hosts_addr": "none"})

    def test_a_spare_claim_keeps_its_skip_reasons_steps_and_path(self):
        # Production 2026-11-26 16:09Z: a claim saw one spare and created, and the row read only `spares: 1` (hq#29939).
        row = logs.line(event({"msg": "machines.spare.claim", "team": TEAM, "spares": 1,
                               "skipped": {"warming": 1, "lost_generation": 2, "Bad Key": 3, "paused": "x",
                                           "vm_0123456789abcdef": 1},
                               "ms": {"leases": 4, "total": 95, "nested": {"x": 1}},
                               "path": "created", "fallback": "all_skipped", "behind": 0}))
        self.assertEqual(row["log"], {"msg": "machines.spare.claim", "team": logs.base.tag(TEAM), "spares": 1,
                                      "path": "created", "fallback": "all_skipped", "behind": 0,
                                      "skipped": {"lost_generation": 2, logs.base.tag("vm_0123456789abcdef"): 1,
                                                  "warming": 1},
                                      "ms": {"leases": 4, "total": 95}})
        self.assertNotIn(TEAM, json.dumps(row))
        self.assertNotIn("vm_0123456789abcdef", json.dumps(row))

    def test_an_ensure_keeps_where_its_time_went(self):
        # Without these, the row doesn't say which step took the time.
        row = logs.line(event({"msg": "workspace_machine.ensure", "team": TEAM, "machine": VM, "boot": "spare",
                               "ms": {"spare_bound": 310, "workspace_bound": 420, "provision": 5000, "scope": 9100,
                                      "inject": 14100, "setup": "x", "private-name": 7, "read": True}}))
        self.assertEqual(row["log"]["ms"], {"spare_bound": 310, "workspace_bound": 420, "provision": 5000,
                                            "scope": 9100, "inject": 14100})
        self.assertEqual(row["log"]["boot"], "spare")
        for leak in ("private-name", TEAM, VM):
            self.assertNotIn(leak, json.dumps(row))
        odd = logs.line(event({"msg": "workspace_machine.ensure", "machine": VM, "boot": "someone's", "ms": "9"}))
        self.assertNotIn("boot", odd["log"])
        self.assertNotIn("ms", odd["log"])

    def test_a_cut_off_submit_answer_keeps_its_op_and_wait(self):
        # cmux-platform retro r2b92b756: a start that ran out its 25 s answer wait was retried silently, so only this
        # line counts how often an op outlives its request.
        row = logs.line(event({"msg": "cloud.submit.cut_off", "machine": "vm_cutoff", "op": "start", "ms": 25001}))
        self.assertEqual(row["log"], {"msg": "cloud.submit.cut_off", "machine": logs.base.tag("vm_cutoff"),
                                      "op": "start", "ms": 25001})
        self.assertNotIn("vm_cutoff", json.dumps(row))

    def test_an_exec_wake_keeps_where_it_ended(self):
        # cmux-platform#2791: a wake that ran out of its 30 s budget names the step it was on.
        row = logs.line(event({"msg": "cloud.machine.exec_wake", "team": TEAM, "machine": VM, "ok": False,
                               "ms": 30000, "budget_ms": 30000, "from": "paused", "to": "starting",
                               "ended": "timeout:starting", "caller": "x"}))
        self.assertEqual({k: row["log"][k] for k in ("ok", "ms", "budget_ms", "from", "to", "ended")},
                         {"ok": False, "ms": 30000, "budget_ms": 30000, "from": "paused", "to": "starting",
                          "ended": "timeout:starting"})
        self.assertNotIn("caller", row["log"])
        self.assertNotIn(VM, json.dumps(row))

    def test_a_behind_ledger_wake_keeps_pause_and_hold_timing(self):
        for extra, expected in (
            ({}, {}),
            ({"quick_wakes": 1, "held_ms": 0}, {"quick_wakes": 1, "held_ms": 0}),
            ({"quick_wakes": 6, "held_ms": 900000}, {"quick_wakes": 6, "held_ms": 900000}),
            ({"quick_wakes": True, "held_ms": "900000"}, {}),
        ):
            with self.subTest(extra=extra):
                row = logs.line(event({"msg": "cloud.machine.woken_behind_ledger", "team": TEAM, "machine": VM,
                                       "paused_for_ms": 4200, **extra}))
                self.assertEqual(row["log"], {"msg": "cloud.machine.woken_behind_ledger",
                                              "team": logs.base.tag(TEAM), "machine": logs.base.tag(VM),
                                              "paused_for_ms": 4200, **expected})
                for identifier in (TEAM, VM):
                    self.assertNotIn(identifier, json.dumps(row))

        row = logs.line(event({"msg": "cloud.machine.person_pause_rewoken", "quick_wakes": 6, "held_ms": 900000}))
        self.assertEqual(row["log"], {"msg": "cloud.machine.person_pause_rewoken"})

    def test_a_work_machine_line_keeps_its_size_policy_and_why(self):
        # RFD agent-work-placement (cmux-platform#2099 start size, #2108 turn_end pause): worker-log-read.yml gets 403
        # on production, so only this persisted read can count work VMs by size and pause policy before and after.
        row = logs.line(event({"msg": "cloud.work_machine.started", "pause_policy": "turn_end", "team": TEAM,
                               "machine": VM, "work": "vm_work1", "cpu": 8, "memory_mb": 16384, "ms": 2100}))
        self.assertEqual(row["log"], {"msg": "cloud.work_machine.started", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "work": logs.base.tag("vm_work1"), "cpu": 8,
                                      "memory_mb": 16384, "ms": 2100, "pause_policy": "turn_end"})
        for why, kept in (("budget", "budget"), ("said hunter2 here", "other")):
            with self.subTest(why=why):
                row = logs.line(event({"msg": "cloud.work_machine.skipped", "team": TEAM, "why": why}))
                self.assertEqual(row["log"]["why"], kept)
        row = logs.line(event({"msg": "cloud.work_machine.started", "pause_policy": "made_up"}))
        self.assertEqual(row["log"]["pause_policy"], "other")
        for leak in (TEAM, VM, "vm_work1", "hunter2"):
            self.assertNotIn(leak, json.dumps(row))

    def test_a_window_counts_work_machines_with_no_id(self):
        events = [event({"msg": "cloud.work_machine.started", "pause_policy": "turn_end", "team": TEAM,
                         "machine": VM, "work": "vm_work1", "cpu": 8, "memory_mb": 16384})] * 2
        head, rows = logs.window_totals(events, ["cloud.work_machine.started"])
        self.assertEqual([r["log"] for r in rows], [{"msg": "cloud.work_machine.started", "cpu": 8,
                                                     "memory_mb": 16384, "pause_policy": "turn_end"}])
        self.assertEqual(rows[0]["n"], 2)
        for leak in (TEAM, VM, "vm_work1", logs.base.tag("vm_work1")):
            self.assertNotIn(leak, json.dumps(rows))

    def test_the_msg_allowlist_is_exact_constant_ids(self):
        self.assertIn(LISTED, logs.PLATFORM_MSGS)
        self.assertIn("machines.spare.claim", logs.PLATFORM_MSGS)
        self.assertTrue(all(isinstance(m, str) and "${" not in m and m == m.strip() for m in logs.PLATFORM_MSGS))

    def test_a_declined_cloud_adoption_keeps_its_outcome_code_and_why(self):
        """Prod exec conformance 2026-12-01 (run 46594030523): every fork of a cloud-api-made VM answered 404 while
        cmux-platform#2621's adopt-on-miss declined, and the reader dropped the `machines.cloud.adopt` line that says
        why (cmux-platform#3082, #3095)."""
        row = logs.line(event({"msg": "machines.cloud.adopt", "team": TEAM, "machine": VM, "outcome": "not_found",
                               "code": "cloud.machine.not_found", "why": "creator_differs", "detail": "free text"}))
        self.assertEqual(row["log"], {"msg": "machines.cloud.adopt", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "outcome": "not_found",
                                      "code": "cloud.machine.not_found", "why": "creator_differs"})


class NeverBoundTests(unittest.TestCase):
    """Prod journey 45767907054 (2026-11-26 06:42Z): a cold create's VM was made and its bind token minted, then it sat
    `provisioning, host null` until never_bound. The platform logged its trace and its guest probe, and this reader
    dropped both. These keep the step a create reached and the guest's typed facts, never its addresses or hosts."""

    PROBE_OUT = ("uptime_s=301.52\nbind_file=present\nnameservers=10.0.0.2,\nroute=default via 10.0.0.1 dev eth0\n"
                 "dns api.cmux.example=203.0.113.9\ndns coderouter.cmux.internal=unresolved\n"
                 "https https://api.cmux.example/v1/cloud/bind http=405 ip=203.0.113.9 connect_s=0.01 tls_s=0.02 "
                 "total_s=0.05\nhttps https://coderouter.cmux.internal/ curl: (6) Could not resolve host: "
                 "coderouter.cmux.internal http=000 ip= connect_s=0 tls_s=0 total_s=0.001\n")

    def test_a_create_trace_keeps_its_listed_steps_in_order(self):
        row = logs.line(event({"msg": "cloud.create.trace", "machine": VM, "attempt": 1, "outcome": "ok",
                               "steps": {"edge": 900, "driver": 400, "ensure": 24800, "secret_thing": 5,
                                         "bind_file": "x"}, "power": {"call_ms": 3}, "total_ms": 31000}))
        self.assertEqual(row["log"], {"msg": "cloud.create.trace", "machine": logs.base.tag(VM), "outcome": "ok",
                                      "attempt": 1, "total_ms": 31000,
                                      "steps": {"driver": 400, "edge": 900, "ensure": 24800},
                                      "power": {"call_ms": 3}})
        self.assertEqual(list(row["log"]["steps"]), ["driver", "edge", "ensure"])
        for msg in ("cloud.create.submit", "cloud.start.submit", "cloud.start.trace"):
            self.assertIn(msg, logs.PLATFORM_MSGS)

    def test_a_spare_read_keeps_the_repause_and_spare_lines(self):
        """A read of a spare that never turned ready (production 2026-12-06 06:02Z) dropped 10
        cloud.machine.inbound_repause_confirmed lines as unlisted (cmux-platform CloudCore.ts, CloudDO.ts)."""
        for msg in ("cloud.machine.inbound_repause_confirmed", "cloud.spare.restarting", "machines.spare.settle",
                    "machines.spare.running", "machines.spare.fill"):
            self.assertIn(msg, logs.PLATFORM_MSGS)

    def test_a_memory_503_keeps_its_op_and_reason(self):
        """The memory route answered sync with 503 memory.error and the reader dropped every line, so the
        cause could not be read; cmux-platform now logs msg memory.error with the failing step, op and an rpcFailure reason."""
        row = logs.line(event({"msg": "memory.error", "step": "machine", "op": "GET", "reason": "overloaded",
                               "message": "Durable Object is overloaded. secret_path"}))
        self.assertEqual(row["log"], {"msg": "memory.error", "step": "machine", "op": "GET", "reason": "overloaded"})

    def test_a_mesh_503_keeps_its_op_kind_and_type(self):
        """Lane VM daemons got ~610 503 mesh.authority_unavailable 2026-11-29 12:00-15:10Z; cmux-platform#2831 logs
        `mesh.authority.unavailable` with which authority call failed and how (Mesh.ts hubFailure kinds)."""
        for msg, op in (("mesh.authority.unavailable", "member_role"), ("mesh.hub.unavailable", None)):
            fields = {"msg": msg, "kind": "overloaded", "type": "error", "retried": False}
            if op:
                fields["op"] = op
            row = logs.line(event(fields))
            self.assertEqual(row["log"]["kind"], "overloaded", msg)
            self.assertEqual(row["log"].get("op"), op, msg)
        odd = logs.line(event({"msg": "mesh.authority.unavailable", "op": "member_9f3a2b1c7d", "kind": "reset"}))
        self.assertEqual(odd["log"]["op"], "other")

    def test_a_refused_send_keeps_its_operation(self):
        for op in ("read", "start", "resume", "stop"):
            fields = {"msg": "mesh.send.refused", "code": "mesh.cloud_machine_scope", "op": op}
            self.assertEqual(logs.line(event(fields))["log"], fields)

    def test_a_create_trace_keeps_why_it_ran_as_a_fixed_word(self):
        """cmux-vm's create queue (3 slots, development and staging) refused 61 of 69 creates 2026-11-28 01:36-01:48Z;
        cmux-platform#2507's create trace `kind` says who filled it. Only its fixed words are kept."""
        for kind in ("spare", "restore", "person", "window", "refresh", "warm"):
            row = logs.line(event({"msg": "cloud.create.trace", "machine": VM, "attempt": 1, "outcome": "ok",
                                   "kind": kind, "total_ms": 31000}))
            self.assertEqual(row["log"]["kind"], kind)
        odd = logs.line(event({"msg": "cloud.create.trace", "machine": VM, "outcome": "ok", "kind": "spare_x"}))
        self.assertNotIn("kind", odd["log"])

    def test_an_approved_run_keeps_its_delivery_split_and_steps(self):
        """Production 2026-11-27 02:15-03:15Z (hq#31342): 20 cloud.approval.run lines kept only msg, team, machine, op,
        outcome and path; cmux-platform#2295's queued/admit/delivery/run ms and the create's steps were dropped."""
        row = logs.line(event({"msg": "cloud.approval.run", "team": TEAM, "machine": VM, "op": "cloud.machine.create",
                               "queued_ms": 410, "admit_ms": 12, "delivery_ms": 2140, "run_ms": 2128, "path": "spare",
                               "steps": {"spare_claim": 90, "provider": 1700, "vm_api": 2050, "secret": 1},
                               "outcome": "ok"}))
        self.assertEqual(row["log"], {"msg": "cloud.approval.run", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "op": "cloud.machine.create", "outcome": "ok",
                                      "path": "spare", "queued_ms": 410, "admit_ms": 12, "delivery_ms": 2140,
                                      "run_ms": 2128, "steps": {"spare_claim": 90, "provider": 1700, "vm_api": 2050}})
        self.assertIn("cloud.create.approved", logs.PLATFORM_MSGS)


    def test_carrier_delete_keeps_site_machine_and_callers(self):
        """Production 2026-11-28 21:31:50Z: a probe's own new machine was deleted mid-request under its install, and no
        kept line named the path that asked. cmux-platform#2614 logs cloud.carrier.delete at each platform delete."""
        at = ("at Scaler.sweepEach (index.js:7463:15) < at async Scaler.alarm (index.js:900:3) < "
              "at /srv/hunter2/x.js:1:1")
        row = logs.line(event({"msg": "cloud.carrier.delete", "machine": VM, "site": "destroy", "at": at}))
        self.assertEqual(row["log"]["site"], "destroy")
        self.assertEqual(row["log"]["callers"], ["Scaler.sweepEach", "Scaler.alarm"])
        self.assertIn("machine", row["log"])
        self.assertNotIn("hunter2", json.dumps(row))
        bare = logs.line(event({"msg": "cloud.carrier.delete", "machine": VM, "site": "size_mismatch"}))
        self.assertNotIn("callers", bare["log"])
    def test_a_large_row_scan_keeps_its_table_counts_and_caller_names_only(self):
        """Staging 2026-11-28 04:40-05:06Z (ask-6b8661d57a): cmux-platform#2511's cloud.rows.scan_large was unlisted,
        so the read meant to name the CloudDO's CPU-heavy scan kept 0 rows."""
        at = ("at CloudDO.approvalAhead (index.js:2553:9) < at async CloudCore.createMachine (index.js:1797:3) < "
              "at /srv/hunter2/x.js:1:1")
        row = logs.line(event({"msg": "cloud.rows.scan_large", "table": "machine", "rows": 4120, "yielded": 4120,
                               "ms": 812, "at": at}))
        self.assertEqual(row["log"], {"msg": "cloud.rows.scan_large", "table": "machine", "rows": 4120,
                                      "yielded": 4120, "ms": 812,
                                      "callers": ["CloudDO.approvalAhead", "CloudCore.createMachine"]})
        self.assertNotIn("hunter2", json.dumps(row))
        self.assertNotIn("index.js", json.dumps(row))
        bare = logs.line(event({"msg": "cloud.rows.scan_large", "table": "machine", "rows": 9, "at": "nonsense"}))
        self.assertNotIn("callers", bare["log"])
        # cmux-platform#2546: the bundled stack named no caller (every 05-10Z line read caller < eachRow < next),
        # so each ledger scan names its site and the pages it read.
        named = logs.line(event({"msg": "cloud.rows.scan_large", "table": "ledger", "site": "prune_at", "rows": 41860,
                                 "yielded": 41818, "pages": 42, "ms": 0}))
        self.assertEqual(named["log"], {"msg": "cloud.rows.scan_large", "table": "ledger", "site": "prune_at",
                                        "rows": 41860, "yielded": 41818, "pages": 42, "ms": 0})
        dotted = logs.line(event({"msg": "cloud.rows.scan_large", "table": "ledger", "site": "reap_target.done"}))
        self.assertEqual(dotted["log"].get("site"), "reap_target.done")

    def test_a_spare_fill_keeps_its_machine_and_refill_timing(self):
        """Production 2026-11-27 02:37Z (hq#31487): a create missed the spare after a 20 s fill wait; the fill lines
        named no machine and no time, so a late refill could not be told from a slow one."""
        row = logs.line(event({"msg": "machines.spare.fill", "team": TEAM, "machine": VM, "outcome": "made",
                               "wanted": 1, "live": 0, "reserve_ms": 29800, "claim_to_fill_ms": 1200,
                               "fill_age_ms": 29800, "claimable": 0, "note": "secret"}))
        self.assertEqual(row["log"], {"msg": "machines.spare.fill", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "outcome": "made", "wanted": 1, "live": 0,
                                      "reserve_ms": 29800, "claim_to_fill_ms": 1200, "fill_age_ms": 29800,
                                      "claimable": 0})

    def test_a_slow_start_trace_keeps_its_power_split_typed(self):
        row = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "attempt": 1, "outcome": "ok",
                               "steps": {"driver": 217, "power": 121058},
                               "power": {"find_ms": 40, "call_ms": 120900, "verify_ms": "x", "provider_ms": 118000,
                                         "vm_id": "vm_secret"}, "total_ms": 121058}))
        self.assertEqual(row["log"]["power"], {"find_ms": 40, "call_ms": 120900, "provider_ms": 118000})
        bare = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "attempt": 1, "outcome": "ok",
                                "steps": {"power": 337}, "power": "fast", "total_ms": 337}))
        self.assertNotIn("power", bare["log"])

    def test_a_first_reply_keeps_its_hop_split_first_hop_and_cold_flag(self):
        """Production 2026-11-27 06:25Z (hq#32203): a create's first reply read 203.2 s with only `ms` and `path`; the
        boot, agent start and model hops StartTrace.ts firstReplyOf logs were dropped, so the 140-180 s past the fill
        wait could not be split."""
        row = logs.line(event({"msg": "cloud.start.first_reply", "team": TEAM, "machine": VM, "ms": 203200,
                               "path": "create", "first": "click",
                               "steps": {"first_token": 3600, "click": 40, "boot": 61000, "agent_start": 118000,
                                         "secret_hop": 7, "network": "x", "model_request": 1200},
                               "cold": 1}))
        self.assertEqual(row["log"], {"msg": "cloud.start.first_reply", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "ms": 203200, "path": "create", "first": "click",
                                      "steps": {"click": 40, "boot": 61000, "agent_start": 118000,
                                                "model_request": 1200, "first_token": 3600},
                                      "cold": 1})
        self.assertEqual(list(row["log"]["steps"]), ["click", "boot", "agent_start", "model_request", "first_token"])
        odd = logs.line(event({"msg": "cloud.start.first_reply", "machine": VM, "ms": 41200, "path": "spare",
                               "first": "vm_secret", "steps": "fast", "cold": "yes"}))
        for k in ("first", "steps", "cold"):
            self.assertNotIn(k, odd["log"])
        # The split is first_reply's own: another line's `first` or hop-named steps are not kept.
        other = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "first": "click", "cold": 1}))
        self.assertNotIn("first", other["log"])
        self.assertNotIn("cold", other["log"])

    def test_a_start_trace_keeps_its_kind_and_before_as_fixed_words_only(self):
        # hq#31259: the slow starts were spare wakes (window, refresh, warm) nobody waited on; the reader keeps which.
        row = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "attempt": 1, "outcome": "ok",
                               "kind": "window", "before": "paused", "steps": {"power": 103931},
                               "power": {"call_ms": 103800, "provider_ms": 103500}, "total_ms": 103931}))
        self.assertEqual(row["log"]["kind"], "window")
        self.assertEqual(row["log"]["before"], "paused")
        for kind in ("person", "refresh", "warm"):
            kept = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "kind": kind, "before": "stopped"}))
            self.assertEqual((kept["log"]["kind"], kept["log"]["before"]), (kind, "stopped"))
        odd = logs.line(event({"msg": "cloud.start.trace", "machine": VM, "kind": "spare_x", "before": "vm_secret"}))
        self.assertNotIn("kind", odd["log"])
        self.assertNotIn("before", odd["log"])

    def test_a_never_bound_line_keeps_the_probe_as_typed_facts_only(self):
        row = logs.line(event({"msg": "cloud.machine.start_overdue", "team": TEAM, "machine": VM,
                               "code": "cloud.machine.never_bound", "ms": 305000, "create_running": False,
                               "bind_probe": {"outcome": "ran", "ms": 4100, "exit": 0, "out": self.PROBE_OUT,
                                              "truncated": False}}))
        log = row["log"]
        self.assertIs(log["create_running"], False)
        self.assertEqual(log["bind_probe"], {"outcome": "ran", "ms": 4100, "exit": 0, "truncated": False,
                                             "uptime": "300s-900s", "bind_file": "present", "nameservers": 1,
                                             "route": "default", "dns_api": "resolved", "dns_edge": "unresolved",
                                             "https_api": 405, "https_edge": "curl_6"})
        text = json.dumps(row)
        for secret in ("203.0.113", "10.0.0", "cmux.example", "coderouter.cmux.internal", "eth0", VM, TEAM):
            self.assertNotIn(secret, text)

    def test_a_provider_call_failure_keeps_only_its_error_class(self):
        cases = (("restore snapshot is missing", "restore snapshot is missing"),
                 ("HTTP 409 (still running) secret-tenant-words", "HTTP 409"),
                 ("HTTP 4291", "other"),
                 ("unconfirmed create", "unconfirmed create"),
                 ("read snapshot: wrong answer: " + VM, "read snapshot: wrong answer"),
                 ("the VM this machine's first create made is not there yet",
                  "the VM this machine's first create made is not there yet"),
                 ("restore snapshot is missing because tenant-x", "other"),
                 # Production messages carry their module's prefix (vmapi/CloudProvider.ts unavailable).
                 ("VM API: restore snapshot is missing", "VM API: restore snapshot is missing"),
                 ("VM API: HTTP 503 (busy) secret-tenant-words", "VM API: HTTP 503"),
                 # vmapi/CloudProvider.ts transientCause: the fixed tag and its budget or dependency name stay.
                 ("VM API: HTTP 429: QuotaExceeded (rate)", "VM API: HTTP 429: QuotaExceeded (rate)"),
                 ("VM API: HTTP 429: QuotaExceeded (capacity)", "VM API: HTTP 429: QuotaExceeded (capacity)"),
                 ("VM API: HTTP 429: QuotaExceeded", "VM API: HTTP 429: QuotaExceeded"),
                 ("VM API: HTTP 503: ServiceUnavailable (vm-provider.createVm (no response))",
                  "VM API: HTTP 503: ServiceUnavailable (vm-provider.createVm (no response))"),
                 ("VM API: HTTP 503: ServiceUnavailable (database.ownership.record)",
                  "VM API: HTTP 503: ServiceUnavailable (database.ownership.record)"),
                 ("VM API: HTTP 503: ServiceUnavailable (secret tenant words)", "VM API: HTTP 503"),
                 ("VM API: HTTP 429: QuotaExceeded (rate) " + VM, "VM API: HTTP 429"),
                 # vmapi/CloudProvider.ts vmApiError: a 409 keeps the platform's own fixed name for it, nothing else.
                 ("VM API: HTTP 409: Conflict (a create under this key is still running)",
                  "VM API: HTTP 409: Conflict (a create under this key is still running)"),
                 ("VM API: HTTP 409: Conflict (no capacity for a new VM right now) " + VM,
                  "VM API: HTTP 409: Conflict (no capacity for a new VM right now)"),
                 ("VM API: HTTP 409: Conflict (this create's key was used elsewhere) (boot image img_secret still listed)",
                  "VM API: HTTP 409: Conflict (this create's key was used elsewhere)"),
                 ("VM API: HTTP 409: Conflict", "VM API: HTTP 409: Conflict"),
                 ("VM API: HTTP 409: Conflict (secret tenant words)", "VM API: HTTP 409: Conflict"),
                 ("VM API: HTTP 503: Conflict (this create was cancelled)", "VM API: HTTP 503"),
                 ("VM API: boot image img_secret-tenant-words is not listed yet",
                  "VM API: boot image is not listed yet"),
                 ("VM API network: unconfirmed mesh ACL apply", "VM API network: unconfirmed mesh ACL apply"),
                 ("VM API network: mesh ACL apply HTTP 400 secret-tenant-words", "VM API network: mesh ACL apply HTTP 400"),
                 ("VM API: file write HTTP 500", "VM API: file write HTTP 500"),
                 ("VM API: secret-tenant-words", "VM API: other"),
                 ("TypeError: secret-tenant-words is not a function", "TypeError"),
                 ("the machine network is unavailable", "the machine network is unavailable"),
                 # ownhost/CloudProvider.ts: the step and its fixed tail, the status and the daemon's code token.
                 ("own-host: find VM: no readable answer", "own-host: find VM: no readable answer"),
                 ("own-host: create VM: HTTP 503 (host_full)", "own-host: create VM: HTTP 503 (host_full)"),
                 ("own-host: create VM: HTTP 530", "own-host: create VM: HTTP 530"),
                 ("own-host: resume VM: the host answered refused", "own-host: resume VM: the host answered refused"),
                 ("own-host: no TLS edge rules", "own-host: no TLS edge rules"),
                 ("own-host: create VM: HTTP 500 (Secret Tenant Words)", "own-host: create VM: other"),
                 ("own-host: find VM: secret-tenant-words", "own-host: find VM: other"),
                 ("own-host: secret-tenant-words: no readable answer", "own-host: other"),
                 (None, "other"))
        for message, want in cases:
            with self.subTest(message=message):
                row = logs.line(event({"msg": "cloud provider call failed", "team": TEAM, "machine": VM, "op": "create",
                                       "attempt": 1, "code": "cloud.provider.unavailable", "error": message}))
                self.assertEqual(row["log"]["error_class"], want)
                self.assertIs(row["log"]["error"], True)
                text = json.dumps(row)
                for secret in ("secret-tenant-words", "tenant-x", VM, TEAM):
                    self.assertNotIn(secret, text)

    def test_a_window_total_groups_provider_failures_by_error_class(self):
        events = [event({"msg": "cloud provider call failed", "machine": VM, "op": "create", "attempt": 1,
                         "code": "cloud.provider.unavailable", "error": "restore snapshot is missing"})]
        rows = logs.window_totals(events, ["cloud provider call failed"])[1]
        self.assertEqual([r["log"]["error_class"] for r in rows], ["restore snapshot is missing"])
        self.assertNotIn(VM, json.dumps(rows))

    def test_other_lines_never_get_an_error_class(self):
        row = logs.line(event({"msg": "cloud slow call failed", "machine": VM, "error": "restore snapshot is missing"}))
        self.assertNotIn("error_class", row.get("log", {}))

    def test_every_probe_outcome_and_odd_out_text_stays_typed(self):
        cases = (({"outcome": "failed", "ms": 15, "error": "VmNotRunning"}, {"outcome": "failed", "ms": 15,
                                                                          "error": True}),
                 ({"outcome": "failed", "ms": 15, "error": "cloud.vm.not_running"},
                  {"outcome": "failed", "ms": 15, "error": "cloud.vm.not_running"}),
                 ({"outcome": "no_route", "ms": 0}, {"outcome": "no_route", "ms": 0}),
                 ({"outcome": "weird", "ms": -1}, {"outcome": "other"}),
                 ({"outcome": "ran", "ms": 9, "exit": 0, "out": "uptime_s=12\nbind_file=missing\nroute=\ncurl=absent\n"},
                  {"outcome": "ran", "ms": 9, "exit": 0, "uptime": "lt60s", "bind_file": "missing", "route": "none",
                   "https_api": "curl_absent", "https_edge": "curl_absent"}),
                 ({"outcome": "ran", "ms": 9, "out": "https https://a/ http=000 ip= total_s=3\nuptime_s=nan?x"},
                  {"outcome": "ran", "ms": 9, "https_api": "no_answer"}))
        for probe, want in cases:
            with self.subTest(probe=probe):
                row = logs.line(event({"msg": "cloud.machine.start_overdue", "machine": VM,
                                       "code": "cloud.machine.never_bound", "bind_probe": probe}))
                self.assertEqual(row["log"]["bind_probe"], want)


class IdleKeptTests(unittest.TestCase):
    """cmux#54889: how many overdue machines stayed up only for the disabled cmux-chief-update.timer, from a window
    read, with no machine, team or guest-written name in a row."""

    def kept(self, **fields):
        return {"msg": "cloud.idle.kept", "team": TEAM, "machine": VM, "running_s": 7300, "daemon": "0.42.1", **fields}

    def test_a_timer_only_workload_line_says_so_and_nothing_else_of_the_guest(self):
        timer = self.kept(why="workload", workload={"busy": 0, "listening": 0, "timers": 1, "process_names": [],
                                                     "ports": [], "timer_names": ["systemd:cmux-chief-update.timer"]})
        row = logs.line(event(timer))
        self.assertEqual(row["log"], {"msg": "cloud.idle.kept", "why": "workload", "team": logs.base.tag(TEAM),
                                      "machine": logs.base.tag(VM), "timer_only": True, "busy": 0, "listening": 0,
                                      "names": [], "names_other": 0, "daemon": "0.42.1", "running": "1h-6h"})

    def test_a_busy_workload_prints_published_program_names_and_only_counts_the_rest(self):
        w = {"busy": 3, "listening": 0, "timers": 0, "timer_names": [],
             "process_names": ["curl", "(network)", "hunter2", "my-secret-job"]}
        log = logs.line(event(self.kept(why="workload", workload=w)))["log"]
        self.assertEqual((log["busy"], log["listening"], log["names"], log["names_other"]),
                         (3, 0, ["(network)", "curl"], 2))
        self.assertNotIn("hunter2", json.dumps(log))
        self.assertNotIn("my-secret", json.dumps(log))

    def test_only_a_machine_nobody_has_taken_prints_a_name_the_list_lacks(self):
        w = {"busy": 6, "listening": 0, "timers": 0, "timer_names": [],
             "process_names": ["sh", "warp-svc", "a b", "/opt/x", "vm_0123456789ab", 7]}
        for made in ("unclaimed_spare", "standby"):
            log = logs.line(event(self.kept(why="workload", workload=w, made=made)))["log"]
            self.assertEqual((log["names"], log["names_other"], log["names_nobodys"]), (["sh"], 5, ["warp-svc"]))
        for more in ({}, {"made": "claimed_spare"}, {"made": "cloud_v2"}, {"made": "person"}, {"made": ["standby"]}):
            log = logs.line(event(self.kept(why="workload", workload=w, **more)))["log"]
            self.assertNotIn("names_nobodys", log)
            self.assertNotIn("warp-svc", json.dumps(log))

    def test_a_recent_line_names_which_clock_and_its_age_band(self):
        log = logs.line(event(self.kept(why="recent", active_at="busy", active_s=95)))["log"]
        self.assertEqual((log["active_at"], log["active"]), ("busy", "1m-5m"))
        log = logs.line(event(self.kept(why="recent", active_at="hunter2", active_s="x")))["log"]
        self.assertNotIn("active_at", log)
        self.assertNotIn("active", log)

    def test_any_other_workload_is_not_timer_only_and_its_names_never_print(self):
        for workload in ({"busy": 1, "timer_names": ["systemd:cmux-chief-update.timer"], "process_names": ["hunter2"]},
                         {"busy": 0, "listening": 1, "ports": [8443], "timer_names": ["systemd:cmux-chief-update.timer"]},
                         {"timer_names": ["systemd:cmux-chief-update.timer", "systemd:hunter2-backup.timer"]},
                         {"timer_names": []}, {"timer_names": "systemd:cmux-chief-update.timer"}):
            with self.subTest(workload=workload):
                row = logs.line(event(self.kept(why="workload", workload=workload)))
                self.assertIs(row["log"]["timer_only"], False)
                self.assertNotIn("hunter2", json.dumps(row))
                self.assertNotIn("8443", json.dumps(row))

    def test_reasons_are_a_fixed_set_and_bands_and_versions_are_coarse(self):
        cases = ((dict(why="recent", running_s=59), {"why": "recent", "running": "lt1h"}),
                 (dict(why="no report today", running_s=90000), {"why": "other", "running": "ge24h"}),
                 (dict(why="sessions", daemon=None), {"why": "sessions", "daemon": "null"}),
                 (dict(why="held", daemon="has spaces 1"), {"why": "held"}))
        for fields, want in cases:
            with self.subTest(fields=fields):
                log = logs.line(event(self.kept(**fields)))["log"]
                for k, v in want.items():
                    self.assertEqual(log.get(k), v)
                self.assertNotIn("timer_only", log)
                self.assertNotIn("spaces", json.dumps(log))
                self.assertNotIn("running_s", log)

    def test_a_window_counts_timer_only_lines_with_no_id(self):
        timer = event(self.kept(why="workload", workload={"timer_names": ["systemd:cmux-chief-update.timer"]}))
        path = event_file({"service": PROD, "id": "window", "needles": "cloud.idle.kept"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-23T06:00:00Z", "--minutes", "60",
                                                 "--from-event", path],
                                                response={"result": {"events": {"events": [timer, timer]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        self.assertEqual(query.call_args.kwargs.get("needle"), "cloud.idle.kept")
        _, _, rows = upload.call_args.args
        self.assertEqual([(r["log"]["timer_only"], r["n"]) for r in rows], [(True, 2)])
        text = json.dumps(rows) + out
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, text)

    def test_only_a_lone_allowlisted_msg_reaches_the_query(self):
        self.assertEqual(logs.window_needle(["cloud.idle.kept"]), "cloud.idle.kept")
        self.assertIsNone(logs.window_needle(["cloud.idle.kept", "workload"]))
        self.assertIsNone(logs.window_needle(["hunter2 secret"]))

    def test_a_piece_of_an_own_error_phrase_is_a_window_needle(self):
        # Staging 2026-11-29: the phrase matched only after the 20,000-event cap read a sampled 0 (hq#41390-41393).
        self.assertEqual(logs.window_needle(["tenant read did not answer"]), "tenant read did not answer")
        self.assertEqual(logs.window_needle(["the personal VM tenant is still being confirmed"]),
                         "the personal VM tenant is still being confirmed")
        self.assertIsNone(logs.window_needle(["did not"]))
        self.assertIsNone(logs.window_needle(["tenant read did not answer", "retry"]))
        self.assertIsNone(logs.window_needle(["tenant read hunter2 secret"]))


class QueryTests(unittest.TestCase):
    def test_the_query_filters_on_the_chosen_service_in_the_shared_account(self):
        sent = []

        class Reply(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def urlopen(request, timeout):
            sent.append(request)
            return Reply(b'{"result": {"events": {"events": []}}}')

        with patch.object(logs.urllib.request, "urlopen", side_effect=urlopen):
            logs.query("fixture-token", STAGING, 1, 2)
        body = json.loads(sent[0].data)
        self.assertEqual(body["parameters"]["filters"],
                         [{"key": "$metadata.service", "operation": "eq", "type": "string", "value": STAGING}])
        self.assertIn(f"/accounts/{logs.base.ACCOUNT}/workers/observability/telemetry/query", sent[0].full_url)

    def test_a_refused_query_says_only_the_status(self):
        error = urllib.error.HTTPError("https://x", 403, "Forbidden", {}, io.BytesIO(b'{"errors":[{"message":"secret detail"}]}'))
        with patch.object(logs.urllib.request, "urlopen", side_effect=error):
            with self.assertRaises(SystemExit) as raised:
                logs.query("fixture-token", PROD, 1, 2)
        self.assertEqual(str(raised.exception), "telemetry query refused: HTTP 403")

    def test_a_query_told_to_wait_seconds_still_waits_the_whole_time(self):
        def limited(*_, **__):
            raise urllib.error.HTTPError("https://x", 429, "Too Many Requests", {"retry-after": "0"}, io.BytesIO(b""))

        with patch.object(logs.urllib.request, "urlopen", side_effect=limited), patch.object(logs.time, "sleep") as sleep:
            with self.assertRaises(SystemExit) as raised:
                logs.query("fixture-token", PROD, 1, 2)
        self.assertEqual(str(raised.exception), "telemetry query refused: HTTP 429")
        waits = [c.args[0] for c in sleep.call_args_list]
        self.assertGreaterEqual(sum(waits), logs.RATE_LIMIT_MINUTES * 60)
        self.assertLess(len(waits), 25)

    def test_a_rate_limited_query_waits_as_told_and_goes_on(self):
        def limited(after=None):
            return urllib.error.HTTPError("https://x", 429, "Too Many Requests", {"retry-after": after} if after else {}, io.BytesIO(b""))

        answers = [limited("7"), limited(), limited("9999"), io.BytesIO(b'{"result": {}}')]
        with patch.object(logs.urllib.request, "urlopen", side_effect=answers), patch.object(logs.time, "sleep") as sleep:
            self.assertEqual(logs.query("fixture-token", PROD, 1, 2), {"result": {}})
        self.assertEqual([c.args[0] for c in sleep.call_args_list], [7, 30, 300])
        # Not forever.
        with patch.object(logs.urllib.request, "urlopen", side_effect=[limited()] * 30), patch.object(logs.time, "sleep") as sleep:
            with self.assertRaises(SystemExit) as raised:
                logs.query("fixture-token", PROD, 1, 2)
        self.assertEqual(str(raised.exception), "telemetry query refused: HTTP 429")
        self.assertEqual(sum(c.args[0] for c in sleep.call_args_list), 45 + 60 * logs.RATE_LIMIT_MINUTES)
        self.assertLess(logs.RATE_LIMIT_MINUTES, 45)

    def test_a_count_reads_a_period_cloudflare_gave_up_on_in_halves(self):
        # Four reads of one day in a row ended at the first HTTP 504 (2026-12-26).
        asked = []

        def urlopen(req, timeout):
            when = json.loads(req.data)["timeframe"]
            asked.append((when["from"], when["to"]))
            if when["to"] - when["from"] > 30 * 60_000:
                raise urllib.error.HTTPError("https://x", 504, "Gateway Timeout", {}, io.BytesIO(b"secret detail"))
            return io.BytesIO(json.dumps({"result": {"events": {"events": [{"$metadata": {"id": str(when["from"])}}]}}}).encode())

        def read(a, b, needle, splits=True):
            return logs.fetch("fixture-token", PROD, a, b, needle, splits=splits)
        with patch.object(logs.urllib.request, "urlopen", side_effect=urlopen), patch.object(logs.time, "sleep"):
            events, reads, cut = logs.fetch_split(read, 0, 60 * 60_000, "x")
            self.assertEqual(asked, [(0, 3_600_000), (0, 1_800_000), (1_800_000, 3_600_000)])
            self.assertEqual((len(events), reads, cut), (2, 3, 0))
            # A read that cannot be split says so, and is not taken for an empty one.
            with self.assertRaises(SystemExit) as raised:
                read(0, 60 * 60_000, "x", splits=False)
        self.assertEqual(str(raised.exception), "telemetry query refused: HTTP 504")
        # The shortest period failed too: counted as cut, not as nothing there.
        slow = urllib.error.HTTPError("https://x", 504, "Gateway Timeout", {}, io.BytesIO(b""))
        with patch.object(logs.urllib.request, "urlopen", side_effect=slow), patch.object(logs.time, "sleep"):
            self.assertEqual(logs.fetch_split(read, 0, logs.COUNT_SPLIT_MIN_MINUTES * 60_000, "x"), ([], 1, 1))


class IdNeedleTests(unittest.TestCase):
    """An id-scoped read asks the telemetry query for the id's own events (its `needle`). Production logs more events in
    an hour than the reader's PAGES pages hold: the service filter alone returned 20000 events, none of them the id's
    (hq#13055 and hq#13057: events_scanned 20000, truncated, 0 in window), for a team whose creates logged in it."""

    def test_an_id_scoped_read_sends_the_id_as_the_query_needle(self):
        for ident in (VM, TEAM):
            with self.subTest(ident=ident):
                code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", PROD, "--id", ident,
                                              "--needles", LISTED])
                self.assertEqual(code, 0)
                self.assertEqual(query.call_args.kwargs.get("needle"), ident)

    def test_every_page_of_an_id_read_carries_the_needle(self):
        full = [{"$metadata": {"id": f"e{i}"}} for i in range(1000)]
        replies = [{"result": {"events": {"events": full}}}, {"result": {"events": {"events": []}}}]
        output = io.StringIO()
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", ["logs", "--from", "2026-11-11T13:20:00Z", "--service", PROD,
                                                "--id", TEAM, "--needles", LISTED]), \
                patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), patch.object(logs.sys, "stdout", output), \
                patch.object(logs, "query", side_effect=replies) as query, \
                patch.object(logs.base, "private_destination", return_value="fixture-hq-token"), \
                patch.object(logs.base, "private_upload", return_value="https://example/issues/9"):
            self.assertEqual(logs.main(), 0)
        self.assertEqual(query.call_count, 2)
        self.assertEqual([c.kwargs.get("needle") for c in query.call_args_list], [TEAM, TEAM])
        self.assertEqual(query.call_args_list[1].args[4], "e999")

    def test_a_window_read_sends_no_needle(self):
        code, _, query, _ = run_main(["--from", "2026-11-11T13:20:00Z", "--service", VM_PROD, "--id", "window",
                                      "--needles", "cmux-vm"])
        self.assertEqual(code, 0)
        self.assertIsNone(query.call_args.kwargs.get("needle"))

    def test_the_query_body_carries_the_needle_exactly(self):
        sent = []

        class Reply(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        def urlopen(request, timeout):
            sent.append(request)
            return Reply(b'{"result": {"events": {"events": []}}}')

        with patch.object(logs.urllib.request, "urlopen", side_effect=urlopen):
            logs.query("fixture-token", PROD, 1, 2, needle=VM)
            logs.query("fixture-token", PROD, 1, 2)
        with_id, without = (json.loads(r.data) for r in sent)
        self.assertEqual(with_id["parameters"]["needle"], {"value": VM, "isRegex": False, "matchCase": True})
        self.assertNotIn("needle", without["parameters"])



class TeamOfTests(unittest.TestCase):
    """A team read needs the platform's own team id: run 46158958288 read another namespace's team id and scanned 0
    events (hq#37691) while the machine's own lines named a different team (hq#37638)."""

    def args(self, ident, service=STAGING):
        return ["--from", "2026-11-28T15:14:00Z", "--minutes", "16", "--service", service, "--id", ident,
                "--needles", "cloud.machine.test_reaped"]

    def test_reads_the_one_team_the_machines_own_lines_name(self):
        machine_line = event({"msg": "cloud.create.submit", "team": TEAM, "machine": VM})
        reaped = event({"event": "cloud.machine.test_reaped", "team": TEAM, "machine": "vm_other"})
        foreign = event({"event": "cloud.machine.test_reaped", "team": "team_foreign", "machine": "vm_other"})
        replies = [{"result": {"events": {"events": [machine_line, foreign]}}},
                   {"result": {"events": {"events": [machine_line, reaped, foreign]}}}]
        output = io.StringIO()
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", ["logs", *self.args("team_of:" + VM)]), \
                patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), patch.object(logs.sys, "stdout", output), \
                patch.object(logs, "query", side_effect=replies) as query, \
                patch.object(logs.base, "private_destination", return_value="fixture-hq-token"), \
                patch.object(logs.base, "private_upload", return_value="https://example/issues/9") as up:
            self.assertEqual(logs.main(), 0)
        self.assertEqual([c.kwargs.get("needle") for c in query.call_args_list], [VM, TEAM])
        header, rows = up.call_args.args[1], up.call_args.args[2]
        self.assertEqual(header["id_kind"], "team")
        self.assertEqual(header["id"], logs.base.tag(TEAM))
        self.assertEqual(header["team_of"], logs.base.tag(VM))
        self.assertEqual(header["events_in_window"], 2)
        public = output.getvalue()
        self.assertNotIn(TEAM, public)
        self.assertNotIn(VM, public)
        self.assertNotIn(TEAM, json.dumps([header, rows]))

    def test_none_or_several_teams_publish_the_machine_read(self):
        """Run 46216484085 (2026-11-29): a 1-minute team_of read named 0 teams, exited 1 and showed on NOW as a base
        red of feat-cmux-next; the machine's own lines, already fetched, are the read instead."""
        cases = {
            "none": [event({"msg": LISTED, "machine": VM})],
            "several": [event({"msg": LISTED, "machine": VM, "team": TEAM}),
                        event({"msg": LISTED, "machine": VM, "team": "team_foreign"})],
            "conflicting line": [event({"msg": LISTED, "machine": VM, "team": TEAM, "teamId": "team_foreign"})],
            "not a team id": [event({"msg": LISTED, "machine": VM, "team": "acme"})],
        }
        for name, events in cases.items():
            with self.subTest(case=name):
                code, out, query, up = run_main(self.args("team_of:" + VM),
                                                response={"result": {"events": {"events": events}}})
                self.assertEqual(code, 0)
                self.assertNotIn(VM, out)
                self.assertEqual(query.call_count, 1)
                header = up.call_args.args[1]
                self.assertEqual(header["id_kind"], "vm")
                self.assertEqual(header["id"], logs.base.tag(VM))
                self.assertEqual(header["team_of"], logs.base.tag(VM))
                self.assertNotEqual(header["team_of_teams"], 1)

    def test_refuses_on_cmux_vm_and_bad_forms(self):
        for ident, service in (("team_of:" + VM, VM_STAGING), ("team_of:" + TEAM, STAGING), ("team_of:", STAGING)):
            with self.subTest(ident=ident, service=service):
                code, _, query, _ = run_main(self.args(ident, service))
                self.assertIsInstance(code, SystemExit)
                query.assert_not_called()

    def test_a_machine_read_names_its_lines_team_tags(self):
        own = event({"msg": LISTED, "machine": VM, "team": TEAM})
        head, _ = logs.publish([own, event({"msg": LISTED, "machine": "vm_other", "team": "team_foreign"})], [LISTED], VM)
        self.assertEqual(head["teams"], [logs.base.tag(TEAM)])
        head, _ = logs.publish([event({"msg": LISTED, "machine": VM})], [LISTED], VM)
        self.assertNotIn("teams", head)
        head, _ = logs.publish([own], [LISTED], TEAM)
        self.assertNotIn("teams", head)


class CountTests(unittest.TestCase):
    """`count`: whole days of one msg's events in chunks, by day and fixed fields, no id (2026-11-29)."""

    DAY = 86_400_000
    T0 = 1795392000000  # 2026-11-23T00:00:00Z

    def carrier(self, ts, site, eid):
        e = event({"msg": "cloud.carrier.delete", "team": TEAM, "machine": VM, "site": site,
                   "at": "at Reaper.reapOne (src/server/machines/Reaper.ts:239:9) < at run (x.ts:1:1)"}, status=200)
        e["timestamp"] = ts
        e["$metadata"]["id"] = eid
        return e

    def test_chunks_cover_the_range_end_to_end(self):
        chunks = logs.count_chunks(self.T0, self.T0 + 7 * self.DAY)
        self.assertEqual(len(chunks), 28)
        self.assertEqual(chunks[0][0], self.T0)
        self.assertEqual(chunks[-1][1], self.T0 + 7 * self.DAY)
        self.assertTrue(all(a[1] == b[0] for a, b in zip(chunks, chunks[1:])))
        self.assertEqual(logs.count_chunks(0, 90 * 60_000, minutes=60), [(0, 3_600_000), (3_600_000, 5_400_000)])

    def test_a_full_chunk_is_halved_until_it_fits_or_reaches_the_floor(self):
        calls = []

        def read(a, b, needle):
            calls.append((a, b))
            return [{"x": a}], b - a <= 90 * 60_000
        events, reads, cut = logs.fetch_split(read, 0, 6 * 3_600_000, "cloud.carrier.delete")
        self.assertEqual(cut, 0)
        self.assertEqual(reads, len(calls))
        fitting = [c for c in calls if c[1] - c[0] <= 90 * 60_000]
        self.assertEqual(sum(b - a for a, b in fitting), 6 * 3_600_000)
        # A cut read's events are dropped, not kept beside its halves': each event is counted once.
        self.assertEqual(len(events), len(fitting))
        _, _, cut = logs.fetch_split(lambda a, b, n: ([], False), 0, 20 * 60_000, "x", min_ms=5 * 60_000)
        self.assertEqual(cut, 4)

    def test_count_groups_by_day_and_site_with_no_id_and_drops_edge_duplicates(self):
        evs = [self.carrier(self.T0 + 10, "destroy", "a"), self.carrier(self.T0 + 20, "destroy", "b"),
               self.carrier(self.T0 + 20, "destroy", "b"), self.carrier(self.T0 + self.DAY + 5, "reap", "c")]
        other = event({"msg": "cloud.carrier.delete_failed_x", "team": TEAM}, status=200)
        other["$metadata"]["id"] = "d"
        path = event_file({"service": PROD, "id": "count", "needles": "cloud.carrier.delete", "days": "2",
                           "start": "2026-11-23T00:00:00Z"})
        try:
            code, out, query, upload = run_main(["--from", "2026-11-28T10:00:00Z", "--from-event", path],
                                                response={"result": {"events": {"events": evs + [other]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        # 2 days in 6-hour chunks, each answered complete (5 events < 1000): 8 reads, every one asking the msg.
        self.assertEqual(query.call_count, 8)
        self.assertEqual({c.kwargs["needle"] for c in query.call_args_list}, {"cloud.carrier.delete"})
        self.assertEqual(query.call_args_list[0].args[2], self.T0)
        self.assertEqual(query.call_args_list[-1].args[3], self.T0 + 2 * self.DAY)
        _, header, rows = upload.call_args.args
        self.assertEqual((header["id_kind"], header["id"], header["range_utc"]), ("count", "count",
                                                                              ["2026-11-23T00:00:00Z", 2]))
        self.assertEqual(header["per_needle"]["cloud.carrier.delete"],
                         {"events": 3, "other_text": 1, "reads": 8, "chunks_cut": 0})
        self.assertEqual(header["by_day"], {"cloud.carrier.delete": {"2026-11-23": 2, "2026-11-24": 1}})
        self.assertEqual(sorted((r["day"], r["site"], r["n"]) for r in rows),
                         [("2026-11-23", "destroy", 2), ("2026-11-24", "reap", 1)])
        self.assertEqual(rows[0]["callers"], "Reaper.reapOne < run")
        self.assertFalse(header["truncated"])
        text = json.dumps(rows) + json.dumps(header) + out
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, text)
        self.assertEqual(set(json.loads(out)), {"row_count", "pointer"})

    def test_a_chat_clocks_own_pauses_are_asked_for_by_name(self):
        # Production 2026-12-25: two windows for cv2.idle.paused stopped at 20,000 events and kept nothing.
        self.assertEqual(logs.window_needle(["cv2.idle.paused"]), "cv2.idle.paused")
        self.assertTrue(logs.count_needle_ok("cv2.idle.paused"))
        paused = [event({"event": "cv2.idle.paused", "machine": VM, "idle_s": s, "limit_s": 60, **more})
                  for s, more in ((64, {}), (75, {}), (61, {"woken": True}))]
        for i, e in enumerate(paused):
            e["$metadata"]["id"] = f"e{i}"
        head, rows = logs.count_totals({"cv2.idle.paused": (paused, 1, 0)}, 1)
        self.assertEqual(head["per_needle"]["cv2.idle.paused"]["events"], 3)
        self.assertEqual(sorted((r.get("woken", False), r["n"], r["sums"]["idle_s"]) for r in rows),
                         [(False, 2, 139), (True, 1, 61)])
        self.assertNotIn(VM, json.dumps(rows))

    def test_a_hub_call_that_is_tried_again_is_told_from_one_that_failed(self):
        failed = {"msg": "mesh.hub.unavailable", "kind": "code_updated", "type": "error"}
        lines = [event({**failed, "retried": True}), event({**failed, "retried": True}), event(failed)]
        for i, e in enumerate(lines):
            e["$metadata"]["id"] = f"e{i}"
        _, rows = logs.count_totals({"mesh.hub.unavailable": (lines, 1, 0)}, 1)
        self.assertEqual(sorted((r.get("retried", False), r["n"]) for r in rows), [(False, 1), (True, 2)])

    def test_a_wake_a_restart_cut_off_is_read_by_state_and_age(self):
        self.assertEqual(logs.window_needle(["cv2.wake.left"]), "cv2.wake.left")
        self.assertTrue(logs.count_needle_ok("cv2.wake.left"))
        left = [event({"event": "cv2.wake.left", "state": state, "age_s": age})
                for state, age in (("resuming", 4), ("resuming", 172_800), ("pausing", 7), ("Not A State", 1))]
        for i, e in enumerate(left):
            e["$metadata"]["id"] = f"e{i}"
        _, rows = logs.count_totals({"cv2.wake.left": (left, 1, 0)}, 1)
        self.assertEqual(sorted((r.get("state", ""), r["n"], r["sums"]["age_s"]) for r in rows),
                         [("", 1, 1), ("pausing", 1, 7), ("resuming", 2, 172_804)])

    def test_what_went_to_a_machine_again_is_counted_by_kind(self):
        self.assertEqual(logs.window_needle(["cv2.chat.sent_again"]), "cv2.chat.sent_again")
        self.assertTrue(logs.count_needle_ok("cv2.chat.sent_again"))
        again = [event({"event": "cv2.chat.sent_again", "op": op, "sends": sends})
                 for op, sends in (("session.prompt", 2), ("session.prompt", 3), ("session.start", 2), ("a person's words", 2))]
        for i, e in enumerate(again):
            e["$metadata"]["id"] = f"e{i}"
        _, rows = logs.count_totals({"cv2.chat.sent_again": (again, 1, 0)}, 1)
        self.assertEqual(sorted((r.get("op", ""), r["n"], r["sums"]["sends"]) for r in rows),
                         [("", 1, 2), ("session.prompt", 2, 5), ("session.start", 1, 2)])
        self.assertNotIn("words", json.dumps(rows))

    def test_a_failed_agent_install_says_where_and_never_the_machines_words(self):
        head = "cloud v2 bind: install exec exit"
        def row(text):
            got = logs.line({"timestamp": 1, "$metadata": {"message": text}, "source": {"message": text}})
            return got.get("log")
        self.assertEqual(logs.window_needle([head]), head)
        self.assertTrue(logs.count_needle_ok(head))
        self.assertEqual(
            row(f"{head} 1, trying again: mv: cannot stat '/home/anna/x/boot.json.new': No such file or directory\n"
                'cv2-install failed (exit 1) at line 6: mv -f "$d/boot.json.new" "$d/boot.json"'),
            {"msg": head, "exit": 1, "at_line": 6, "step": "mv", "file": "boot.json", "why": "no_file"})
        self.assertEqual(
            row(f"{head} 1, trying again: Failed to connect to bus: Host is down\n"
                "cv2-install failed (exit 1) at line 90: sudo -n systemctl start x"),
            {"msg": head, "exit": 1, "at_line": 90, "step": "sudo", "why": "systemd_bus"})
        self.assertEqual(row(f"{head} 255, trying again: no output"), {"msg": head, "exit": 255, "why": "no_output"})
        # Words of the machine's own leave nothing but "other".
        secret = row(f"{head} 7, trying again: anna@example.com token=abc\ncv2-install failed (exit 7) at line 3: hunter2 anna")
        self.assertEqual(secret, {"msg": head, "exit": 7, "at_line": 3, "step": "other", "why": "other"})
        self.assertIsNone(row(f"x {head} 1, trying again: no output"))

    def test_a_refused_create_names_its_cause_by_code_only(self):
        base = {"msg": "cloud.v2.create_refused", "for": "chat", "code": "cloud.capacity.unavailable", "retryable": True}
        self.assertEqual(logs.create_refused(base), base)
        for cause in ("cloud.provider.unavailable", "owner.unreachable", "unsaid", "TypeError"):
            self.assertEqual(logs.create_refused({**base, "cause": cause}), {**base, "cause": cause})
        for cause in ("host-7.example.net: down", "cloud.provider.unavailable: anna", 7, None):
            self.assertEqual(logs.create_refused({**base, "cause": cause}), {**base, "cause": "other"})
        self.assertEqual(logs.create_refused({**base, "code": "cloud_v2.boot_failed"})["code"], "cloud_v2.boot_failed")

    def test_a_finished_agent_install_gives_its_times_and_a_slow_one_stands_alone(self):
        head = "cloud v2 bind: wait"
        def event(i, text):
            return {"timestamp": 1_000 + i, "$metadata": {"id": str(i), "message": text}, "source": {"message": text}}
        quick = head + "=40ms tries=1 exec=700ms running files=0ms agent=0ms unit=9ms"
        slow = head + "=2100ms tries=3 exec=121300ms installed files=30ms agent=900ms unit=250ms"
        self.assertEqual(logs.window_needle([head]), head)
        self.assertTrue(logs.count_needle_ok(head))
        self.assertEqual(logs.line(event(1, slow)).get("log"),
                         {"msg": head, "did": "installed", "slow": True, "wait_ms": 2100, "tries": 3, "exec_ms": 121300,
                          "files_ms": 30, "agent_ms": 900, "unit_ms": 250})
        self.assertEqual(logs.line(event(2, head + "=5ms tries=1 exec=20ms unread")).get("log"),
                         {"msg": head, "did": "unread", "slow": False, "wait_ms": 5, "tries": 1, "exec_ms": 20})
        for other in (quick + " anna", "x " + quick, head + "=5ms tries=1 exec=20ms anna@example.com"):
            self.assertIsNone(logs.line(event(3, other)).get("log"))
        _, rows = logs.count_totals({head: ([event(4, quick), event(5, quick), event(6, slow)], 1, 0)}, 1)
        self.assertEqual(sorted((r["slow"], r["n"], r["sums"]["exec_ms"]) for r in rows),
                         [(False, 2, 1400), (True, 1, 121300)])

    def test_every_word_a_count_takes_can_be_typed_as_a_needle(self):
        # "cloud v2 bind: wait=" was listed, but the needle rule refuses "=", so every read of it stopped at once.
        words = [*logs.COUNT_ROUTES, *logs.PLATFORM_MSGS, *logs.VM_EVENTS, *logs.SNAPSHOT_EVENTS, *logs.MACHINE_EVENTS,
                 *logs.CENSUS_EVENTS, *logs.CV2_EVENTS, *logs.VM_MSGS, *logs.FORUM_ROWS,
                 logs.INCLUDED_PAID, logs.TERM_BACK, logs.TURNS_OFF, logs.TURNS_NOT_TAKEN, logs.BIND_EXIT,
                 logs.BIND_DONE, logs.MEMORY_OUT]
        self.assertTrue(all(logs.count_needle_ok(w) for w in words))
        # Two older sentences hold a comma or a semicolon, which the input cannot carry; no new one may join them.
        self.assertEqual({w for w in words if not logs.base.NEEDLE_OK.match(w)},
                         {"machine create refused, falling back",
                          "environment encryption configuration is invalid; secrets are refused"})

    def test_count_says_whose_plan_paid_included_calls_by_word_only(self):
        paid = "model route: included call paid by"
        self.assertTrue(logs.count_needle_ok(paid))
        self.assertFalse(logs.count_needle_ok(paid + ": own"))

        def said(text, eid, at="message"):
            e = event({}, status=200)
            for k in ("message", "source"):
                e.pop(k, None)
            e["$metadata"].pop("message", None)
            if at == "message":
                e["$metadata"]["message"] = text
            else:
                e["source"] = text
            e["timestamp"], e["$metadata"]["id"] = self.T0 + 5, eid
            return e
        evs = [said(f"{paid}: own", "a"), said(f"{paid}: own", "b", "source"), said(f"{paid}: owner's", "c"),
               said(f"{paid}: unknown", "d"),
               # Any other word, or anything after it, is not our line: nothing of it leaves.
               said(f"{paid}: {TEAM}", "e"), said(f"{paid}: own {VM}", "f")]
        head, rows = logs.count_totals({paid: (evs, 1, 0)}, 1)
        self.assertEqual({r["paid_by"]: r["n"] for r in rows}, {"own": 2, "owner's": 1, "unknown": 1})
        self.assertEqual(head["per_needle"][paid], {"events": 4, "other_text": 2, "reads": 1, "chunks_cut": 0})
        self.assertEqual({k for r in rows for k in r}, {"day", "needle", "msg", "paid_by", "n"})
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_taken_says_how_soon_a_spare_a_chat_took_was_paused_again(self):
        m, hour = 60_000, 3_600_000

        def line(msg, minute, vm, eid, **more):
            e = event({"msg": msg, "team": TEAM, "machine": vm, **more})
            e["timestamp"], e["$metadata"]["id"] = self.T0 + minute * m, eid
            return e
        vms = [VM[:-1] + c for c in "1234567"]
        claims = [line(logs.TAKEN_MSG, i, vm, f"t{i}") for i, vm in enumerate(vms[:5])]
        # A claim that found no spare names no machine: it took nothing.
        nothing = event({"msg": logs.TAKEN_MSG, "team": TEAM, "spares": 0})
        nothing["timestamp"] = self.T0
        pauses = [line(logs.TAKEN_PAUSED, 0 + 9, vms[0], "p0"),    # 9 minutes after it was taken
                  line(logs.TAKEN_PAUSED, 1 + 12, vms[1], "p1"),   # 12
                  line(logs.TAKEN_PAUSED, 2 + 40, vms[2], "p2"),   # 40: its chat was done
                  line(logs.TAKEN_PAUSED, 2, vms[3], "p3"),        # before it was taken, as a spare
                  line(logs.TAKEN_PAUSED, 5, vms[5], "p5")]        # never taken
        read = {logs.TAKEN_MSG: ([*claims, nothing], 1, 0), logs.TAKEN_PAUSED: (pauses, 1, 0)}
        head, rows = logs.taken_rows(read, self.T0 + hour)
        self.assertEqual(head, {"taken": 5, "teams": 1, "reads_cut": 0})
        self.assertEqual([{k: v for k, v in r.items() if k != "hour"} for r in rows],
                         [{"taken": 5, "paused_10m": 1, "paused_15m": 2, "too_recent": 0}])
        _, soon = logs.taken_rows(read, self.T0 + 17 * m)
        self.assertEqual([r["too_recent"] for r in soon], [2])
        for leak in (TEAM, *vms, logs.base.tag(TEAM), *map(logs.base.tag, vms)):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_count_says_how_many_machines_used_up_their_unasked_hour(self):
        used = "cloud.meter.unused_wake_limit"
        self.assertEqual(logs.window_needle([used]), used)
        self.assertTrue(logs.count_needle_ok(used))
        evs = [event({"msg": used, "team": TEAM, "machine": VM, "limit_minutes": 60}) for _ in range(2)]
        for i, e in enumerate(evs):
            e["timestamp"], e["$metadata"]["id"] = self.T0 + i, f"u{i}"
        head, rows = logs.count_totals({used: (evs, 1, 0)}, 1)
        self.assertEqual([(r["msg"], r["n"]) for r in rows], [(used, 2)])
        self.assertEqual(head["distinct_teams"], {used: 1})
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_count_says_how_often_a_terminal_came_back_lacking_output(self):
        # cloud-ts/test/term-again.test.ts holds the control plane to these sentences.
        back = "terminal client back"
        self.assertEqual(logs.window_needle([back]), back)
        self.assertTrue(logs.count_needle_ok(back))

        def said(behind, lost, word, eid, more=""):
            e = {"timestamp": self.T0 + 5, "$metadata": {"id": eid}}
            e["$metadata"]["message"] = f"{back}: {behind} bytes behind, {lost} lost in its dead connection, {word} sent again{more}"
            return e
        evs = [said(6, 6, "all", "a"), said(10, 4, "all", "b"), said(3, 0, "all", "c"),
               said(2_097_153, 2_097_153, "not all", "d"),
               # Any other word, or anything after it, is not our line: nothing of it leaves.
               said(6, 6, TEAM, "e"), said(6, 6, "all", "f", f" {VM}"), said(6, 6, "all", "g", "\n")]
        head, rows = logs.count_totals({back: (evs, 1, 0)}, 1)
        self.assertEqual(sorted((r["dead"], r["whole"], r["n"], r["sums"]["behind"], r["sums"]["lost"]) for r in rows),
                         [(False, True, 1, 3, 0), (True, False, 1, 2_097_153, 2_097_153), (True, True, 2, 16, 10)])
        self.assertEqual(head["per_needle"][back], {"events": 4, "other_text": 3, "reads": 1, "chunks_cut": 0})
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_count_says_when_an_object_stops_counting_its_turns_and_never_the_error(self):
        # cmux-platform workers/cmux-cloud-v2 turnCensus.ts writes both lines; what follows the colon is free text.
        off, late = "turns are not counted any more", "the census did not take"
        for needle in (off, late):
            self.assertEqual(logs.window_needle([needle]), needle)
            self.assertTrue(logs.count_needle_ok(needle))

        def said(text, eid):
            return {"timestamp": self.T0 + 5, "$metadata": {"id": eid, "message": text}}
        stopped = "cloud v2: this object's turns are not counted any more: "
        evs = [said(f"{stopped}string or blob too big: SQLITE_TOOBIG", "a"),
               said(f"{stopped}Cannot read properties of undefined (reading '{VM}')", "b"),
               said(f"{stopped}{TEAM} said something new", "c"),
               # A sentence that only holds the words is not our line: nothing of it leaves.
               said(f"{TEAM}: turns are not counted any more", "d")]
        head, rows = logs.count_totals({off: (evs, 1, 0)}, 1)
        self.assertEqual(sorted((r["why"], r["n"]) for r in rows), [("other", 1), ("too_big", 1), ("type", 1)])
        self.assertEqual(head["per_needle"][off], {"events": 3, "other_text": 1, "reads": 1, "chunks_cut": 0})
        self.assertEqual(logs.line(said("cloud v2: the census did not take this object's turns: Durable Object reset "
                                        "because its code was updated.", "e"))["log"],
                         {"msg": late, "why": "code_updated"})
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM), "something new"):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_count_says_which_class_was_reset_for_memory_and_no_more(self):
        word = "isolate exceeded its memory limit"
        said = f"Durable Object's {word} and was reset."
        self.assertTrue(logs.count_needle_ok(word))
        self.assertEqual(logs.window_needle([word]), word)

        def ev(eid, entry="CloudDO", error=None, message=None):
            e = event("x", status=500)
            e["timestamp"], e["$metadata"] = self.T0 + 5, {"id": eid}
            if error:
                e["$metadata"]["error"] = error
            if message:
                e["$metadata"]["message"] = message
            e["$workers"]["entrypoint"] = entry
            return e
        evs = [ev("a", error=said), ev("b", message=f"Error: {said} {TEAM}"), ev("c", entry="CloudV2Team", error=said),
               # In a console line of ours that quotes it, with ids beside it.
               ev("d", message=json.dumps({"msg": "cloud provider call failed", "team": TEAM, "error": said})),
               ev("e", entry=VM, error=said),
               # The words are only in the address: no reset.
               ev("f", message="something else")]
        head, rows = logs.count_totals({word: (evs, 1, 0)}, 1)
        self.assertEqual(sorted((r["in"], r["n"]) for r in rows), [("CloudDO", 3), ("CloudV2Team", 1), ("other", 1)])
        self.assertEqual(head["per_needle"][word], {"events": 5, "other_text": 1, "reads": 1, "chunks_cut": 0})
        for leak in (TEAM, VM, logs.base.tag(TEAM), logs.base.tag(VM)):
            self.assertNotIn(leak, json.dumps([head, rows]))

    def test_vm_log_keeps_a_resent_start_with_its_state(self):
        # A slow resume read: whether the 1 s hedge sent the start again, and at which VM state (hedgedStart).
        msg = "cmux-vm start resent: the first start is unanswered and the VM has not started"
        fields, why = logs.vm_log(f'timestamp=2026-12-10T14:49:21.000Z level=WARN fiber=#9 message="{msg}" '
                                  f'state=starting resend=1 vmId={VM}')
        self.assertIsNone(why)
        self.assertEqual(fields, {"msg": msg, "level": "warn", "state": "starting", "resend": 1})
        fields, _ = logs.vm_log(f'level=WARN message="{msg}" state={VM} resend=12')
        self.assertEqual(fields, {"msg": msg, "level": "warn"})

    def test_vm_log_keeps_the_state_of_a_vm_the_provider_would_not_delete(self):
        msg = "cmux-vm delete failed and the VM is still there"
        for state, kept in (("stopped", "stopped"), (VM, "other")):
            fields, why = logs.vm_log(f'level=WARN message="{msg}" state={state} status=500 vmId={VM}')
            self.assertIsNone(why)
            self.assertEqual(fields, {"msg": msg, "level": "warn", "status": 500, "state": kept})

    def test_gaps_keeps_each_machines_pauses_and_wakes_with_no_id(self):
        def ev(ms, msg, machine, eid, **extra):
            e = event({"msg": msg, "team": TEAM, "machine": machine, **extra}, status=200)
            e["timestamp"] = self.T0 + ms
            e["$metadata"]["id"] = eid
            return e
        evs = [ev(1_000, "cloud.machine.pausing_told", VM, "a"),
               ev(31_000, "cloud.machine.woken_behind_ledger", VM, "b", paused_for_ms=30_000),
               ev(20_000, "cloud provider call failed", VM, "c", op="start", code="cloud.provider.capacity"),
               ev(41_000, "cloud provider call failed", VM, "d", op="create", code="cloud.provider.capacity"),
               ev(45_000, "cloud provider call failed", VM, "g", op="start", code="cloud.provider.unavailable",
                  error="VM API: HTTP 503: ServiceUnavailable (vm-provider.createQueueFull (no response))"),
               ev(46_000, "cloud provider call failed", VM, "h", op="start", code="cloud.provider.power_unconfirmed"),
               ev(5_000, "cloud.machine.pausing_told", "vm_other", "e")]

        def answer(token, service, frm, to, offset=None, needle=None):
            got = [e for e in evs if needle in e["$metadata"]["message"] and frm <= e["timestamp"] < to]
            return {"result": {"events": {"events": got}}}
        path = event_file({"service": PROD, "id": "gaps", "needles": "gaps", "days": "1",
                           "start": "2026-11-23T00:00:00Z"})
        try:
            with patch.object(logs, "query", side_effect=answer), \
                    patch.object(logs.base, "private_destination", return_value="t"), \
                    patch.object(logs.base, "private_upload", return_value="https://x/issues/1") as up, \
                    patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch("sys.stdin", io.StringIO("tok\n")), patch("sys.stdout", io.StringIO()), \
                    patch("sys.argv", ["x", "--from-event", path]):
                code = logs.main()
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, header, rows = up.call_args.args
        self.assertEqual((header["id_kind"], header["machines"]), ("gaps", 2))
        self.assertEqual([r["e"] for r in rows], ["0p 19F 30i 14F 1f", "0p"])
        self.assertNotIn("start_s", json.dumps(rows) + json.dumps(header))
        self.assertNotIn(VM, json.dumps(rows) + json.dumps(header))

    def after(self, lines, without="", days_since=3, ident="after", asked=None):
        """What `after` (or `ident`) publishes for `lines`: (minute, team, message and fields)."""
        evs = []
        for i, (minute, team, log) in enumerate(lines):
            e = event({**log, "team": team}, status=200)
            e["timestamp"], e["$metadata"]["id"] = self.T0 + minute * 60_000, f"a{i}"
            evs.append(e)

        def answer(token, service, frm, to, offset=None, needle=None):
            if asked is not None:
                asked.add((service, needle))
            got = [e for e in evs if needle in e["$metadata"]["message"] and frm <= e["timestamp"] < to]
            return {"result": {"events": {"events": got}}}
        path = event_file({"service": PROD, "id": ident, "needles": ident, "days": "3", "without_teams": without,
                           "start": "2026-11-23T00:00:00Z"})
        try:
            with patch.object(logs, "query", side_effect=answer), \
                    patch.object(logs.base, "private_destination", return_value="t"), \
                    patch.object(logs.base, "private_upload", return_value="https://x/issues/1") as up, \
                    patch.object(logs.time, "time", return_value=self.T0 / 1000 + days_since * 86_400), \
                    patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch("sys.stdin", io.StringIO("tok\n")), patch("sys.stdout", io.StringIO()), \
                    patch("sys.argv", ["x", "--from-event", path]):
                self.assertEqual(logs.main(), 0)
        finally:
            os.unlink(path)
        _, header, rows = up.call_args.args
        return header, rows

    NO_ACCOUNT = {"msg": "vm api tenant not ready", "code": "platform.machines_off"}
    NO_ANSWER = {"msg": "vm api tenant not ready", "code": "timeout"}

    def test_after_says_how_many_teams_had_a_machine_later_and_names_none(self):
        no, slow = self.NO_ACCOUNT, self.NO_ANSWER
        made = {"msg": "workspace_machine.ensure", "machine": VM, "state": "running"}
        create = {"msg": "platform machine call", "op": "create"}
        soon, day, late, never, before, new = (f"team_{c * 20}" for c in "abcdef")
        header, rows = self.after([
            (60, soon, no), (65, soon, made),
            (60, day, no), (61, day, no), (60 + 600, day, {**create, "ok": True, "id": VM}),
            (60, late, no), (60 + 1_500, late, {"msg": "cloud.spare.claimed", "machine": VM}),
            # A refused create, another call that worked, or a machine that failed while it started is no machine.
            (60, never, no), (62, never, {**create, "ok": False, "code": "cloud.platform.provision_failed"}),
            (63, never, {"msg": "platform machine call", "op": "destroy", "ok": True}),
            (64, never, {**made, "state": "failed"}),
            (10, before, made), (60, before, slow), (3 * 1_440 - 60, new, no)])
        self.assertEqual((header["id_kind"], header["teams"]), ("after", 6))
        self.assertEqual(header["teams_by_cause"], {"no_account": 5, "timeout": 1})
        self.assertEqual(rows, [
            {"first_day": "2026-11-23", "cause": "no_account", "teams": 4, "lines": 5, "had_one_before": 0,
             "tried_once": 3, "reads_cut": 0, "placed": {"no_placement": 5},
             "within_10_min": 1, "within_a_day": 1, "later": 1, "never": 1},
            {"first_day": "2026-11-23", "cause": "timeout", "teams": 1, "lines": 1, "had_one_before": 1,
             "tried_once": 1, "reads_cut": 0, "placed": {"no_placement": 1}, "never": 1},
            {"first_day": "2026-11-25", "cause": "no_account", "teams": 1, "lines": 1, "had_one_before": 0,
             "tried_once": 1, "reads_cut": 0, "placed": {"no_placement": 1}, "not_yet": 1}])
        self.assertEqual(header["by_hour"], [
            {"hour": "2026-11-23T01Z", "cause": "no_account", "lines": 5, "teams": 4},
            {"hour": "2026-11-23T01Z", "cause": "timeout", "lines": 1, "teams": 1},
            {"hour": "2026-11-25T23Z", "cause": "no_account", "lines": 1, "teams": 1}])
        said = json.dumps(rows) + json.dumps(header)
        for team in (soon, day, late, never, before, new, VM):
            self.assertNotIn(team, said)
            self.assertNotIn(logs.base.tag(team), said)

    def test_after_groups_by_the_lines_own_reason_and_leaves_our_own_teams_out(self):
        theirs, ours = "team_" + "a" * 20, "team_" + "b" * 20
        line = {**self.NO_ACCOUNT, "reason": "no_record"}
        header, rows = self.after([(60, theirs, line), (61, ours, line)], without=ours)
        self.assertEqual([(r["cause"], r["teams"], r["never"]) for r in rows], [("no_record", 1, 1)])
        self.assertEqual((header["without_teams"], header["events_left_out"]), (1, 1))

    def test_after_says_what_placement_chose_and_a_paused_machine_is_not_never(self):
        a, b = "team_" + "a" * 20, "team_" + "b" * 20
        placed = {"msg": "machine placement", "providers": [], "skipped": [], "eligible": 1, "admitted": "admit"}
        _, rows = self.after([
            (60, a, self.NO_ANSWER), (60.1, a, {**placed, "chosen": "freestyle"}),
            (70, a, self.NO_ANSWER), (70.2, a, {**placed, "chosen": None, "admitted": "queue"}),
            (80, a, self.NO_ANSWER), (82, a, {**placed, "chosen": "freestyle"}),
            (80, b, self.NO_ANSWER), (400, b, {"msg": "cloud.machine.pausing_told", "machine": VM})])
        self.assertEqual(rows[0]["placed"], {"freestyle": 1, "none": 1, "no_placement": 2})
        self.assertEqual((rows[0]["never"], rows[0]["had_one_paused_later"]), (1, 1))

    def test_after_says_how_the_busiest_team_asks_and_when_a_read_was_cut(self):
        a, b = "team_" + "a" * 20, "team_" + "b" * 20
        lines = [(60 + 5 * i, a, self.NO_ACCOUNT) for i in range(25)] + [(60, b, self.NO_ANSWER)]
        with patch.object(logs, "fetch_split", side_effect=lambda read, x, y, n: (read(x, y, n)[0], 1, 1)):
            header, rows = self.after(lines)
        self.assertEqual(header["busiest"][0], {
            "cause": "no_account", "lines": 25, "first": "2026-11-23T01:00Z", "last": "2026-11-23T03:00Z",
            "hours_with_lines": 3, "hours_of_day": 3, "wait_s_p10_p50_p90": [300, 300, 300], "end": "never"})
        self.assertGreater(header["reads_cut"], 0)
        self.assertEqual({r["reads_cut"] for r in rows}, {header["reads_cut"]})

    def test_cause_counts_why_cmux_api_gives_no_account_and_prints_no_sentence(self):
        a, b, ours = ("team_" + c * 20 for c in "abc")
        msg = {"msg": "personal vm api tenant not ready", "status": "unavailable"}
        many = {**msg, "reason": "Stack team has 2 members, not only the owner"}
        failed = {**msg, "status": "pending", "reason": "Stack call failed: TypeError: secret words",
                  "stack": {"call": "members", "status": 429, "code": "SOME_CODE"}}
        asked = set()
        header, rows = self.after(
            [(60, a, failed), (61, a, many), (62, a, many), (63, a, many), (1_500, b, {**msg, "reason": "a new sentence"}),
             (70, ours, many)], without=ours, ident="cause", asked=asked)
        self.assertEqual(asked, {("cmux-api", "personal vm api tenant not ready")})
        self.assertEqual(rows, [
            {"day": "2026-11-23", "cause": "call_failed.members.429", "status": "pending", "lines": 1, "teams": 1},
            {"day": "2026-11-23", "cause": "more_members", "status": "unavailable", "lines": 3, "teams": 1},
            {"day": "2026-11-24", "cause": "unlisted", "status": "unavailable", "lines": 1, "teams": 1}])
        self.assertEqual((header["id_kind"], header["teams"], header["events_left_out"]), ("cause", 2, 1))
        self.assertEqual(header["busiest"][0], {
            "lines": 4, "first": "2026-11-23T01:00Z", "last": "2026-11-23T01:03Z", "hours_with_lines": 1,
            "hours_of_day": 1, "wait_s_p10_p50_p90": [60, 60, 60],
            "causes": [{"cause": "call_failed.members.429", "lines": 1, "first": "2026-11-23T01:00Z",
                        "last": "2026-11-23T01:00Z"},
                       {"cause": "more_members", "lines": 3, "first": "2026-11-23T01:01Z",
                        "last": "2026-11-23T01:03Z"}]})
        said = json.dumps(rows) + json.dumps(header)
        for word in (a, b, ours, logs.base.tag(a), "secret", "sentence", "SOME_CODE"):
            self.assertNotIn(word, said)

    def test_cause_names_every_reason_the_api_writes(self):
        word = lambda reason: logs.cause_word({"reason": reason})
        self.assertEqual([word(f"Stack team has {n} members, not only the owner") for n in (0, 1, 2, 12)],
                         ["no_members", "other_member", "more_members", "more_members"])
        self.assertEqual(word("3 Stack teams carry this marker"), "marker_twice")
        for start, name in logs.CAUSE_WORDS:
            self.assertEqual(word(start), name)
        source = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                              "../../backend/apps/api/src/team-vm-api-personal.ts")
        with open(source) as f:
            text = f.read()
        written = re.findall(r'no\("(?:pending|unavailable)", (?:deps\.allowCreate \? )?["`]([^"`]+)["`]', text)
        self.assertGreater(len(written), 10)
        # What the API says once the account exists: team-do.ts vmApiTenant and personalTenantOwnerOrWhy, and the solo read.
        for name, least in (("team-do.ts", 10), ("team-vm-api-personal-solo.ts", 2)):
            with open(os.path.join(os.path.dirname(source), name)) as f:
                later = re.findall(r'(?:\bwhy: |\bno\(|" : )(?:"([^" ]+ [^"]+)"|`([^`]+)`)', f.read())
            self.assertGreaterEqual(len(later), least, name)
            written += [a or b for a, b in later]
        for reason in written:
            self.assertNotEqual(word(re.sub(r"\$\{[^}]*\}", "2", reason)), "unlisted", reason)

    def test_cause_reads_only_beside_a_platform_worker(self):
        for service, needles in ((PROD, "vm_x"), ("cmux-platform-development", "cause"), ("cmux-vm-production", "cause")):
            path = event_file({"service": service, "id": "cause", "needles": needles, "days": "1"})
            try:
                with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                        patch("sys.argv", ["x", "--from-event", path]), self.assertRaises(SystemExit):
                    logs.main()
            finally:
                os.unlink(path)

    def unasked(self, lines, without=""):
        """What `gaps` publishes for `lines`: (minute, msg, team, machine)."""
        told, woke = "cloud.machine.pausing_told", "cloud.machine.woken_behind_ledger"
        evs = []
        for i, (minute, msg, team, machine, *kind) in enumerate(lines):
            e = event({"msg": {"p": told, "i": woke}.get(msg, msg), "machine": machine, **({"team": team} if team else {}),
                       **({"kind": kind[0]} if kind else {})}, status=200)
            e["timestamp"], e["$metadata"]["id"] = self.T0 + minute * 60_000, f"n{i}"
            evs.append(e)

        def answer(token, service, frm, to, offset=None, needle=None):
            got = [e for e in evs if needle in e["$metadata"]["message"] and frm <= e["timestamp"] < to]
            return {"result": {"events": {"events": got}}}
        path = event_file({"service": PROD, "id": "gaps", "needles": "gaps", "days": "2", "without_teams": without,
                           "start": "2026-11-23T00:00:00Z"})
        try:
            with patch.object(logs, "query", side_effect=answer), \
                    patch.object(logs.base, "private_destination", return_value="t"), \
                    patch.object(logs.base, "private_upload", return_value="https://x/issues/1") as up, \
                    patch.object(logs.time, "time", return_value=self.T0 / 1000 + 2 * 86_400), \
                    patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch("sys.stdin", io.StringIO("tok\n")), patch("sys.stdout", io.StringIO()), \
                    patch("sys.argv", ["x", "--from-event", path]):
                self.assertEqual(logs.main(), 0)
        finally:
            os.unlink(path)
        _, header, rows = up.call_args.args
        return header, rows

    def test_gaps_says_what_ran_beyond_the_free_hour_and_leaves_our_own_teams_out(self):
        ours, theirs = "team_0000000000000000ours", "team_00000000000000theirs"
        a, b, c, d = ("vm_0000000000000000000a", "vm_0000000000000000000b", "vm_0000000000000000000c",
                      "vm_0000000000000000000d")
        lines = [
            # 50 and 40 minutes on one day: 30 beyond the hour.
            (0, "p", theirs, a), (10, "i", theirs, a), (60, "p", theirs, a), (100, "i", theirs, a), (140, "p", theirs, a),
            # A person's wake or reply ends it: 20 minutes, however long it then runs.
            (0, "i", theirs, b), (20, "cloud.start.first_reply", theirs, b), (500, "i", theirs, b), (600, "p", theirs, b),
            # Over midnight: the free hour ends at half past, so all beyond it is the next day's.
            (1410, "i", theirs, c), (1530, "p", theirs, c),
            # Ours; one line of it does not say whose it is.
            (0, "i", ours, d), (300, "p", None, d)]
        header, rows = self.unasked(lines, without=f"{ours}, {TEAM}")
        self.assertEqual(header["unasked"], [
            {"day": "2026-11-23", "whose": "unclear", "machines": 3, "awake_min": 140, "over_machines": 1, "over_teams": 1,
             "over_min": 30},
            {"day": "2026-11-24", "whose": "unclear", "machines": 1, "awake_min": 90, "over_machines": 1, "over_teams": 1,
             "over_min": 60}])
        self.assertEqual((header["without_teams"], header["events_left_out"], header["machines"], len(rows)), (2, 2, 3, 3))
        whole, _ = self.unasked(lines)
        self.assertEqual((whole["unasked"][0]["over_teams"], whole["unasked"][0]["over_min"]), (2, 270))
        self.assertNotIn("without_teams", whole)
        for leak in (ours, theirs, TEAM, a, d, *(logs.base.tag(x) for x in (ours, theirs, TEAM, a, d))):
            self.assertNotIn(leak, json.dumps([header, rows, whole]))

    def test_gaps_tells_a_persons_machine_from_a_spare_nobody_has(self):
        team, made, took = "team_00000000000000theirs", "cloud.create.trace", "cloud.spare.claimed"
        spare, taken, own, late = (f"vm_0000000000000000000{x}" for x in "abcd")
        lines = [
            (-600, made, team, spare, "spare"), (0, "i", team, spare), (90, "p", team, spare),
            # 50 minutes as a spare. Taken at 100: the hour it used stays with it, so its person pays after 10 minutes.
            (-600, made, team, taken, "spare"), (0, "i", team, taken), (50, "p", team, taken), (100, took, team, taken),
            (130, "p", team, taken), (200, "i", team, taken), (230, "p", team, taken),
            # Made for a person. A day after its first wake a new hour begins.
            (-600, made, team, own, "person"), (0, "i", team, own), (70, "p", team, own),
            (1445, "i", team, own), (1495, "p", team, own),
            # Taken while it ran: from then on it is in use.
            (-600, made, team, late, "spare"), (0, "i", team, late), (65, took, team, late), (300, "p", team, late)]
        header, _ = self.unasked(lines)
        by = {(r["day"][-2:], r["whose"]): (r["machines"], r["awake_min"], r["over_machines"], r["over_teams"], r["over_min"])
              for r in header["unasked"]}
        self.assertEqual(by, {("23", "spare"): (3, 205, 2, 1, 35), ("23", "person"): (2, 100, 2, 1, 30),
                              ("24", "person"): (1, 50, 0, 0, 0)})

    def test_a_count_leaves_our_own_teams_out_and_a_bad_team_is_never_echoed(self):
        used = "cloud.meter.unused_wake_limit"
        ours, theirs = "team_0000000000000000ours", "team_00000000000000theirs"
        evs = [event({"msg": used, "team": t, "machine": m, "limit_minutes": 60})
               for t, m in ((ours, VM), (theirs, "vm_other"), (theirs, "vm_third"))]
        for i, e in enumerate(evs):
            e["timestamp"], e["$metadata"]["id"] = self.T0 + i, f"w{i}"
        kept, left = logs.leave_out({used: (evs, 1, 0)}, logs.without_teams(ours))
        head, rows = logs.count_totals(kept, 1)
        self.assertEqual((left, rows[0]["n"], head["distinct_teams"]), (1, 2, {used: 1}))
        for bad in ("team_x y", VM, "anna@example.com", ",".join(f"team_{i:020d}" for i in range(21))):
            with self.assertRaises(SystemExit) as refused:
                logs.without_teams(bad)
            self.assertNotIn(bad, str(refused.exception))

    def test_gaps_fail_closed_on_identity_aliases_conflicts_and_bad_timestamps(self):
        def one(body, timestamp=self.T0):
            e = event(body, status=200)
            e["timestamp"] = timestamp
            return e

        for key in ("machine", "machineId", "machine_id", "vm", "vmId", "vm_id"):
            with self.subTest(key=key):
                got = logs.gap_event(one({"msg": "cloud.machine.pausing_told", key: VM}),
                                     "cloud.machine.pausing_told")
                self.assertEqual(got[:3], (VM, self.T0, "p"))
        self.assertIsNone(logs.gap_event(one({"msg": "cloud.machine.pausing_told", "machine": VM,
                                               "machineId": "vm_other"}), "cloud.machine.pausing_told"))
        for timestamp in (True, "bad", float("nan"), float("inf"), -1):
            with self.subTest(timestamp=timestamp):
                self.assertIsNone(logs.gap_event(one({"msg": "cloud.machine.pausing_told", "machine": VM}, timestamp),
                                                 "cloud.machine.pausing_told"))

    def test_gaps_marks_all_projected_wake_failures(self):
        def wake(msg, **extra):
            e = event({"msg": msg, "machine": VM, **extra}, status=200)
            e["timestamp"] = self.T0
            return logs.gap_event(e, msg)[2]

        self.assertEqual(wake("cloud.machine.ledger_wake", ok=False), "L")
        self.assertEqual(wake("cloud.machine.exec_wake", ok=False), "E")
        self.assertEqual(wake("cloud.parked_wake", ok=False), "K")
        self.assertEqual(wake("cloud.parked_wake_failed"), "K")

    def test_gaps_classifies_capacity_spellings(self):
        def failed(text):
            e = event({"msg": "cloud provider call failed", "machine": VM, "op": "start", "error": text}, status=200)
            e["timestamp"] = self.T0
            return logs.gap_event(e, "cloud provider call failed")[2]

        for text in ("no room", "out of capacity", "provider-unavailable", "cloud.provider_unavailable",
                     "startVm (no response)", "HTTP 429", "QueueFull"):
            with self.subTest(text=text):
                self.assertEqual(failed(text), "F")
        self.assertEqual(failed("power_unconfirmed"), "f")

    def test_gaps_dedupe_events_by_metadata_id(self):
        e = event({"msg": "cloud.machine.pausing_told", "machine": VM}, status=200)
        e["timestamp"] = self.T0
        e["$metadata"]["id"] = "same"
        per, rows, _ = logs.gap_rows({"cloud.machine.pausing_told": ([e, dict(e)], 1, 0)})
        self.assertEqual(per["cloud.machine.pausing_told"]["events"], 1)
        self.assertEqual(rows[0]["e"], "0p")

    def test_gaps_counts_the_loops_of_each_hour_and_who_heard_the_pauses(self):
        ids = iter(range(10_000))

        def ev(s, msg, machine, **extra):
            e = event({"msg": msg, "machine": machine, **extra}, status=200)
            e["timestamp"] = self.T0 + s * 1000
            e["$metadata"]["id"] = f"e{next(ids)}"
            return e

        told, woke, put_back = ("cloud.machine.pausing_told", "cloud.machine.woken_behind_ledger",
                                "cloud.machine.person_pause_rewoken")
        # Hour 0: VM loops on inbound packets, vm_person's own pause is put back, vm_calm pauses once.
        pauses = [ev(60 * n, told, VM, by={"mac": 1, "strange": 2}) for n in range(12)]
        pauses += [ev(60 * n, told, "vm_person", by={}) for n in range(10)]
        # Hour 1: VM pauses nine times, one short of a loop, and a line without `by` says nothing about who heard it.
        pauses += [ev(5, told, "vm_calm", by={"ios": 0})] + [ev(3600 + 60 * n, told, VM) for n in range(9)]
        _, rows, hours = logs.gap_rows({
            told: (pauses, 1, 0),
            woke: ([ev(60 * n + 30, woke, VM, paused_for_ms=30_000) for n in range(12)]
                   + [ev(3630 + 60 * n, woke, VM, paused_for_ms=30_000) for n in range(9)], 1, 0),
            put_back: ([ev(60 * n + 30, put_back, "vm_person") for n in range(10)], 1, 0),
            "cloud.machine.exec_wake": ([ev(3700, "cloud.machine.exec_wake", "vm_calm", ok=False)], 1, 0),
        }, self.T0)
        self.assertEqual(hours, [
            {"hour": 0, "machines": 3, "pauses": 23, "inbound": 12, "rewoken": 10, "failed": 0,
             "pause_failed": 0, "inbound_awake_s": 3240, "inbound_awake_p50_s": 30, "rewoken_awake_s": 270,
             "loop": 1, "loop_pauses": 12, "person_loop": 1, "person_loop_pauses": 10},
            {"hour": 1, "machines": 2, "pauses": 9, "inbound": 9, "rewoken": 0, "failed": 1,
             "pause_failed": 0, "inbound_awake_s": 240, "inbound_awake_p50_s": 30, "rewoken_awake_s": 0,
             "loop": 0, "loop_pauses": 0, "person_loop": 0, "person_loop_pauses": 0}])
        self.assertEqual([r.get("told") for r in rows], [{"mac": 12, "other": 12}, {"none": 10}, {"none": 1}])

    def test_gaps_counts_the_time_a_packet_kept_machines_awake_and_what_the_loop_was_before(self):
        ids = iter(range(10_000))

        def ev(s, msg, machine, **extra):
            e = event({"msg": msg, "machine": machine, **extra}, status=200)
            e["timestamp"] = self.T0 + s * 1000
            e["$metadata"]["id"] = f"e{next(ids)}"
            return e

        told, woke, refused = ("cloud.machine.pausing_told", "cloud.machine.woken_behind_ledger",
                               "cloud provider call failed")

        def run(machines):
            # Hour 0: one packet at 3000 s keeps each machine awake until 3900 s. Hour 1: paused every 60 s from then
            # on, and each pause but the last is over after 10 s.
            pauses = [ev(s, told, m, sockets=0) for m in machines for s in [2990, *(3900 + 60 * n for n in range(12))]]
            wakes = [ev(s, woke, m, paused_for_ms=10_000) for m in machines
                     for s in [3000, *(3910 + 60 * n for n in range(11))]]
            failed = [ev(4000, refused, machines[0], op="pause", code="cloud.provider.unavailable"),
                      ev(4001, refused, machines[0], op="create", code="cloud.provider.unavailable")]
            return logs.gap_rows({told: (pauses, 1, 0), woke: (wakes, 1, 0), refused: (failed, 1, 0)}, self.T0)

        _, rows, hours = run([f"vm_{n}" for n in range(5)])
        got = [{k: h[k] for k in ("pauses", "pause_failed", "inbound_awake_s", "inbound_awake_p50_s", "loop", "crest")}
               for h in hours]
        self.assertEqual(got, [
            {"pauses": 5, "pause_failed": 0, "inbound_awake_s": 5 * 600, "inbound_awake_p50_s": 900, "loop": 0,
             "crest": {"machines": 5, "pauses": 5, "inbound": 5, "inbound_awake_s": 5 * 600, "loop": 0}},
            {"pauses": 60, "pause_failed": 1, "inbound_awake_s": 5 * (300 + 11 * 50), "inbound_awake_p50_s": 50, "loop": 5,
             "crest": {"machines": 5, "pauses": 60, "inbound": 55, "inbound_awake_s": 5 * (300 + 11 * 50), "loop": 5}}])
        # Workers Logs leaves out an empty `by`; the count of sockets says nobody heard it.
        self.assertEqual({json.dumps(r["told"]) for r in rows}, {'{"none": 13}'})
        self.assertNotIn("f", rows[0]["e"])
        # Four machines are too few to follow without telling the hours of one.
        self.assertNotIn("crest", run([f"vm_{n}" for n in range(4)])[2][0])

    def test_gaps_say_what_made_a_machine_and_why_it_was_paused_before_a_packet(self):
        ids = iter(range(10_000))

        def ev(s, msg, machine, **extra):
            e = event({"msg": msg, "machine": machine, **extra}, status=200)
            e["timestamp"] = self.T0 + s * 1000
            e["$metadata"]["id"] = f"e{next(ids)}"
            return e

        told, woke, trace = "cloud.machine.pausing_told", "cloud.machine.woken_behind_ledger", "cloud.create.trace"
        per, rows, _ = logs.gap_rows({
            told: ([ev(n, told, m) for n, m in enumerate(("vm_spare", "vm_person", "vm_older"))], 1, 0),
            woke: ([ev(50, woke, "vm_spare", paused_for_ms=45_000, pause_reason="no_report"),
                    ev(60, woke, "vm_spare", paused_for_ms=45_000, pause_reason="no_report"),
                    ev(70, woke, "vm_spare", paused_for_ms=45_000, pause_reason="someone's words"),
                    ev(80, woke, "vm_older", paused_for_ms=45_000, pause_reason="idle")], 1, 0),
            # The spare's create ran twice, the second time after a claim (the log answers newest first); a machine
            # that never paused is no row.
            trace: ([ev(-8, trace, "vm_spare", kind="person"), ev(-9, trace, "vm_spare", kind="spare"),
                     ev(-7, trace, "vm_person", kind="hello"), ev(-6, trace, "vm_quiet", kind="spare")], 1, 0),
        }, self.T0)
        self.assertEqual([(r.get("made"), r.get("why")) for r in rows],
                         [("spare", {"no_report": 2, "other": 1}), ("other", None), (None, {"idle": 1})])
        self.assertEqual(per[trace]["events"], 4)

    def test_gaps_requires_its_fixed_needle(self):
        for needles in ("", "cloud.machine.pausing_told", "gaps,other"):
            with self.subTest(needles=needles):
                path = event_file({"service": PROD, "id": "gaps", "needles": needles})
                try:
                    code, _, query, upload = run_main(["--from-event", path])
                finally:
                    os.unlink(path)
                self.assertRegex(str(code), "needles:")
                query.assert_not_called()
                upload.assert_not_called()

    def test_count_sums_the_agent_reapers_deletes(self):
        def report(n):
            e = event(f'timestamp=2026-11-28T21:10:01.000Z level=INFO fiber=#3 message="cmux-vm agent reaper" '
                      f'agentKeys=1 vmsDeleted={n} identitiesRevoked=0 failures=0', status=200)
            e["timestamp"] = self.T0 + n
            e["$metadata"]["id"] = f"r{n}"
            return e
        path = event_file({"service": VM_PROD, "id": "count", "needles": "cmux-vm agent reaper", "days": "1",
                           "start": "2026-11-23T00:00:00Z"})
        try:
            code, _, _, upload = run_main(["--from-event", path],
                                          response={"result": {"events": {"events": [report(2), report(3)]}}})
        finally:
            os.unlink(path)
        self.assertEqual(code, 0)
        _, _, rows = upload.call_args.args
        self.assertEqual(len(rows), 1)
        self.assertEqual((rows[0]["n"], rows[0]["sums"]["vmsDeleted"], rows[0]["sums"]["agentKeys"]), (2, 5, 2))

    def test_count_covers_every_delete_paths_msg(self):
        # interim coordinator 2026-11-29: the count must cover each delete path's line.
        for needle in ("machine.reaped", "cloud.machine.test_reaped", "cloud.machine.evicted", "machine.reap_stranded",
                       "cloud.carrier.delete", "cmux-vm agent reaper", "turn machine deleted"):
            self.assertTrue(logs.count_needle_ok(needle), needle)
        evicted = event({"level": "warn", "event": "cloud.machine.evicted", "stream": "team-object-1", "team": TEAM,
                         "machine": VM, "reason": "idle", "evict_at": 1, "archive": None}, status=200)
        stranded = event({"msg": "machine.reap_stranded", "mode": "warn", "why": "dirty", "team": TEAM, "machine": VM,
                          "vm": "vm_provider_1"}, status=200)
        head, rows = logs.count_totals({"cloud.machine.evicted": ([evicted], 1, 0),
                                        "machine.reap_stranded": ([stranded], 1, 0)}, 1)
        self.assertEqual(head["per_needle"]["cloud.machine.evicted"]["events"], 1)
        self.assertEqual(head["per_needle"]["machine.reap_stranded"]["events"], 1)
        got = {r["needle"]: {k: v for k, v in r.items() if k not in ("day", "needle", "n")} for r in rows}
        self.assertEqual(got["cloud.machine.evicted"], {"event": "cloud.machine.evicted", "reason": "idle"})
        self.assertEqual(got["machine.reap_stranded"], {"msg": "machine.reap_stranded", "mode": "warn", "why": "dirty"})

    def test_count_splits_delete_lines_by_owner_kind_with_no_ids(self):
        # interim coordinator 2026-11-29: split each 7-day count line into our machines and customers', with no ids.
        def evicted(kind, machine):
            return event({"level": "warn", "event": "cloud.machine.evicted", "stream": "team-object-1", "team": TEAM,
                          "machine": machine, "reason": "failed_create", "evict_at": 1, "archive": None,
                          **({"owner_kind": kind} if kind is not None else {})}, status=200)
        lines = [evicted("user", VM), evicted("user", "vm_other"), evicted("ours", VM), evicted("Acme Corp", VM),
                 evicted(None, VM)]
        _, rows = logs.count_totals({"cloud.machine.evicted": (lines, 1, 0)}, 1)
        got = {r.get("owner_kind"): r["n"] for r in rows}
        self.assertEqual(got, {"user": 2, "ours": 1, "other": 1, None: 1})
        text = json.dumps(rows)
        for secret in (TEAM, VM, "vm_other", "Acme"):
            self.assertNotIn(secret, text)

    def test_count_splits_carrier_and_reaper_deletes_by_owner_kind_with_no_ids(self):
        # Leo, 2026-11-29: "we cant be having machines vanish esp from users..."; reapOne's machine.reaped and the
        # carrier's delete lines carry owner_kind too (cmux-platform lane/reap-carrier-owner-kind).
        def line(msg, kind, machine, site=None):
            return event({"msg": msg, "team": TEAM, "machine": machine, "expiresAt": 1,
                          **({"site": site} if site else {}), **({"owner_kind": kind} if kind is not None else {})},
                         status=200)
        reaped = [line("machine.reaped", "user", VM), line("machine.reaped", "ours", "vm_other"),
                  line("machine.reaped", "Acme Corp", VM), line("machine.reaped", None, VM)]
        deletes = [line("cloud.carrier.delete", "ours", VM, "destroy"),
                   line("cloud.carrier.delete", "ours", "vm_other", "destroy"),
                   line("cloud.carrier.delete", "user", VM, "size_mismatch"),
                   line("cloud.carrier.delete", None, VM, "destroy")]
        _, rows = logs.count_totals({"machine.reaped": (reaped, 1, 0), "cloud.carrier.delete": (deletes, 1, 0)}, 1)
        got = {(r["needle"], r.get("site"), r.get("owner_kind")): r["n"] for r in rows}
        self.assertEqual(got, {("machine.reaped", None, "user"): 1, ("machine.reaped", None, "ours"): 1,
                               ("machine.reaped", None, "other"): 1, ("machine.reaped", None, None): 1,
                               ("cloud.carrier.delete", "destroy", "ours"): 2,
                               ("cloud.carrier.delete", "size_mismatch", "user"): 1,
                               ("cloud.carrier.delete", "destroy", None): 1})
        text = json.dumps(rows)
        for secret in (TEAM, VM, "vm_other", "Acme"):
            self.assertNotIn(secret, text)

    def test_count_splits_carrier_deletes_by_requester_with_no_ids(self):
        # cloud-lane-vm-vanishes: a 7-day count splits the CLI's stuck-start delete (requested_by cli_stuck_start)
        # from a person's; any other requester word reads `other`, and no id passes.
        def delete(requested_by, machine):
            return event({"msg": "cloud.carrier.delete", "team": TEAM, "machine": machine, "site": "destroy",
                          "owner_kind": "user", **({"requested_by": requested_by} if requested_by else {})},
                         status=200)
        lines = [delete("cli_stuck_start", VM), delete("cli_stuck_start", "vm_other"), delete("Acme Corp", VM),
                 delete(None, VM)]
        _, rows = logs.count_totals({"cloud.carrier.delete": (lines, 1, 0)}, 1)
        got = {r.get("requested_by"): r["n"] for r in rows}
        self.assertEqual(got, {"cli_stuck_start": 2, "other": 1, None: 1})
        text = json.dumps(rows)
        for secret in (TEAM, VM, "vm_other", "Acme"):
            self.assertNotIn(secret, text)

    def test_count_splits_stranded_holds_into_git_and_histories_with_no_ids_or_paths(self):
        # Leo, 2026-11-25: "what if data gets stranded?"; RFD 0218 step 1 needs VMs held, git vs histories.
        def line(git, histories, why="stranded", machine=VM):
            body = {"msg": "machine.reap_stranded", "mode": "warn", "why": why, "team": TEAM, "machine": machine,
                    "vm": machine}
            if git is not None:
                body.update(count=git + histories, git=git, histories=histories,
                            paths=["/home/user/.claude/projects/secret-project/a.jsonl"])
            return event(body, status=200)
        lines = [line(0, 3), line(0, 5, machine="vm_other"), line(2, 0), line(1, 4), line(None, None, "no_answer")]
        _, rows = logs.count_totals({"machine.reap_stranded": (lines, 1, 0)}, 1)
        got = {(r.get("why"), r.get("has_git"), r.get("has_histories")): (r["n"], r.get("sums", {}).get("histories")) for r in rows}
        self.assertEqual(got, {("stranded", False, True): (2, 8), ("stranded", True, False): (1, 0),
                               ("stranded", True, True): (1, 4), ("no_answer", None, None): (1, None)})
        text = json.dumps(rows)
        for secret in (TEAM, VM, "vm_other", "secret-project"):
            self.assertNotIn(secret, text)

    def test_count_refuses_free_text_needles_and_more_than_seven_days(self):
        for inputs, want in (({"needles": "hunter2 words"}, "msg literals"),
                             ({"needles": "machine.reaped", "days": "8"}, "days: 1-7"),
                             ({"needles": "machine.reaped", "days": "x"}, "days: 1-7")):
            path = event_file({"service": PROD, "id": "count", **inputs})
            try:
                code, _, query, upload = run_main(["--from-event", path])
            finally:
                os.unlink(path)
            self.assertRegex(str(code), want)
            query.assert_not_called()
            upload.assert_not_called()

    def test_the_workflow_takes_days_and_gives_a_count_time(self):
        with open(WORKFLOW) as f:
            text = f.read()
        self.assertRegex(text, r"(?m)^      days:\n")
        self.assertNotIn("inputs.days", text)
        minutes = int(re.search(r"(?m)^    timeout-minutes: (\d+)$", text).group(1))
        self.assertGreaterEqual(minutes, 30)


if __name__ == "__main__":
    unittest.main()
