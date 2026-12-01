#!/usr/bin/env python3
"""cmux-api-prod-logs publishes default-deny: tenant text, serialized objects and unlisted msgs never reach the
public row; ids print only hashed (python3 scripts/cmux-next/test_cmux_api_prod_logs.py)."""
import importlib.util
import io
import json
import os
import tempfile
import unittest
from unittest.mock import patch

_spec = importlib.util.spec_from_file_location(
    "cmux_api_prod_logs", os.path.join(os.path.dirname(os.path.abspath(__file__)), "cmux-api-prod-logs.py"))
logs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(logs)

TEAM = "team_0000aaaa1111bbbb2222"


def event(message, url="https://api.cmux.dev/v1/teams/" + TEAM + "/members?invite=abc", status=403):
    return {"timestamp": 1794400000000,
            "$metadata": {"type": "cf-worker", "message": message if isinstance(message, str) else json.dumps(message)},
            "$workers": {"outcome": "ok", "event": {"request": {"method": "POST", "url": url}, "response": {"status": status}}}}


def published(e):
    counts = {}
    row = logs.line(e, counts)
    row.pop("_ts", None)
    return row, counts, json.dumps(row)


class DefaultDenyTests(unittest.TestCase):
    def test_a_serialized_secret_in_msg_is_dropped(self):
        row, counts, text = published(event({"msg": json.dumps({"password": "hunter2"}), "team": TEAM}))
        self.assertNotIn("log", row)
        self.assertNotIn("hunter2", text)
        self.assertNotIn("password", text)
        self.assertEqual(counts, {"logs_dropped_unlisted": 1})

    def test_a_tenant_automation_line_is_dropped_even_with_an_allowlisted_msg(self):
        for line in ({"source": "automation", "team": TEAM, "run": "r1", "automation": "a1", "level": "info",
                      "msg": "Q3 plan: acquire the competitor quietly before the board meeting", "attrs": "{}"},
                     {"source": "automation", "team": TEAM, "msg": "sso gate unreachable"},
                     {"team": TEAM, "run": "r1", "automation": "a1", "level": "error",
                      "msg": "Error: confidential customer list attached"}):
            row, counts, text = published(event(line))
            self.assertNotIn("log", row)
            self.assertNotIn("confidential", text)
            self.assertNotIn("competitor", text)
            self.assertEqual(counts, {"logs_dropped_tenant": 1})

    def test_confidential_prose_is_dropped(self):
        prose = "the merger with the other company closes friday; do not tell the team"
        row, counts, text = published(event({"msg": prose}))
        self.assertNotIn("log", row)
        self.assertNotIn("merger", text)
        self.assertEqual(counts, {"logs_dropped_unlisted": 1})

    def test_plain_text_console_lines_never_print(self):
        row, counts, text = published(event("password=hunter2 for the admin"))
        self.assertNotIn("log", row)
        self.assertNotIn("hunter2", text)

    def test_an_allowlisted_msg_prints_typed_fields_with_the_team_redacted(self):
        row, counts, text = published(event({"msg": "team selection unreachable", "team": TEAM, "code": "not_a_member",
                                             "attempts": 2, "error": "upstream https://x/?token=s3cret",
                                             "detail": {"password": "hunter2"}, "user": "user_8f2a91c0d7e6",
                                             "step": "free text with spaces", "fails": "3"}))
        log = row["log"]
        self.assertEqual(log["msg"], "team selection unreachable")
        self.assertEqual(log["team"], logs.tag(TEAM))
        self.assertTrue(log["team"].startswith("h:"))
        self.assertEqual(log["user"], logs.tag("user_8f2a91c0d7e6"))
        self.assertEqual(log["code"], "not_a_member")
        self.assertEqual(log["attempts"], 2)
        self.assertIs(log["error"], True)
        self.assertNotIn("step", log)
        self.assertNotIn("fails", log)
        self.assertNotIn("detail", log)
        for leak in (TEAM, "0000aaaa1111bbbb2222", "user_8f2a91c0d7e6", "hunter2", "s3cret", "token"):
            self.assertNotIn(leak, text)
        self.assertEqual(counts, {})

    def test_a_token_field_holding_an_id_is_hashed(self):
        row, _, text = published(event({"msg": "team selection unreachable", "op": TEAM}))
        self.assertEqual(row["log"]["op"], logs.tag(TEAM))
        self.assertNotIn(TEAM, text)

    def test_the_path_hashes_id_segments_and_drops_the_query(self):
        row, _, text = published(event({"msg": "x"}, url="https://api.cmux.dev/v1/invites/card/AbC123secret?x=1"))
        self.assertEqual(row["path"], "/v1/invites/card/" + logs.tag("AbC123secret"))
        row, _, text = published(event({"msg": "x"}, url="https://api.cmux.dev/v1/hands/" + TEAM + "/pair?invite=abc"))
        self.assertEqual(row["path"], "/v1/hands/" + logs.tag(TEAM) + "/pair")
        self.assertNotIn(TEAM, text)
        self.assertNotIn("invite=abc", text)
        self.assertEqual(row["method"], "POST")
        self.assertEqual(row["status"], 403)

    def test_an_email_never_prints(self):
        row, _, text = published(event({"msg": "team selection unreachable", "team": "leo@example.com", "code": "a@b.co"},
                                       url="https://api.cmux.dev/v1/users/leo@example.com"))
        self.assertNotIn("example.com", text)
        self.assertNotIn("a@b.co", text)

    def test_needles_come_from_the_event_file(self):
        with tempfile.NamedTemporaryFile("w", suffix=".json", delete=False) as f:
            json.dump({"inputs": {"needles": TEAM + ",/auth/"}}, f)
        try:
            self.assertEqual(logs.event_needles(f.name), TEAM + ",/auth/")
        finally:
            os.unlink(f.name)
        self.assertEqual(logs.event_needles("/nonexistent/event.json"), "")

    def test_the_allowlist_is_exact_ids_not_substrings(self):
        self.assertIn("team selection unreachable", logs.PUBLIC_MSGS)
        row, counts, _ = published(event({"msg": "team selection unreachable: hunter2"}))
        self.assertNotIn("log", row)
        self.assertEqual(counts, {"logs_dropped_unlisted": 1})
        self.assertNotIn("invocation without a harness marker: not metered", logs.PUBLIC_MSGS)

    def test_a_404_path_made_of_words_prints_hashed(self):
        row, _, text = published(event({"msg": "x"}, url="https://api.cmux.dev/v1/do-not-share-this/merger-plan", status=404))
        self.assertEqual(row["path"], "/v1/" + logs.tag("do-not-share-this") + "/" + logs.tag("merger-plan"))
        self.assertNotIn("share", text)
        self.assertNotIn("merger", text)
        self.assertEqual(row["status"], 404)

    def test_the_kept_count_is_boolean_and_needles_never_read_raw_event_text(self):
        secret = event({"msg": "the merger closes friday", "team": TEAM}, url="https://api.cmux.dev/v1/home/url")
        listed = event({"msg": "team selection unreachable", "team": TEAM}, url="https://api.cmux.dev/v1/auth/token")
        head, rows = logs.publish([secret, secret, listed], ["merger closes"], account=TEAM)
        self.assertIs(head["kept_any"], False)
        self.assertNotIn("kept", head)
        self.assertNotIn("printed", head)
        self.assertEqual(rows, [])
        head, rows = logs.publish([secret, secret, listed], [TEAM], account=TEAM)
        self.assertIs(head["kept_any"], True)
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["log"]["team"], logs.tag(TEAM))
        head, rows = logs.publish([secret, listed], ["/auth/"], account=TEAM)
        self.assertIs(head["kept_any"], True)
        self.assertEqual([r["path"] for r in rows], ["/v1/auth/token"])
        self.assertNotIn(TEAM, json.dumps([head, rows]))
        self.assertEqual(head["logs_dropped_unlisted"], 1)

    def test_the_stack_team_diagnostics_print(self):
        for msg in ("stack teams unreadable", "stack team sync failed", "team list membership unreachable"):
            row, counts, text = published(event({"msg": msg, "error": "Error: upstream said hunter2"}))
            self.assertEqual(row["log"], {"msg": msg, "error": True})
            self.assertNotIn("hunter2", text)
        row, _, text = published(event({"msg": "stack team sync rejected; ended", "team": TEAM, "code": "validation.invalid"}))
        self.assertEqual(row["log"], {"msg": "stack team sync rejected; ended", "team": logs.tag(TEAM), "code": "validation.invalid"})
        row, _, _ = published(event({"msg": "stack team sync rejected; ended", "code": "not a token; hunter2"}))
        self.assertNotIn("code", row["log"])
        row, _, _ = published(event({"msg": "stack team still missing after re-checks; dropped", "type": "team.updated"}))
        self.assertEqual(row["log"], {"msg": "stack team still missing after re-checks; dropped", "type": "team.updated"})

    def test_a_stack_sync_outcome_prints_only_from_its_fixed_enum(self):
        def outcome(v):
            row, _, text = published(event({"msg": "synced a stack team", "team": TEAM, "outcome": v}))
            return row["log"]["outcome"], text
        self.assertEqual(outcome("member_present")[0], "member_present")
        self.assertEqual(outcome("stack_server_not_configured")[0], "stack_server_not_configured")
        self.assertEqual(outcome("reject:validation.invalid")[0], "reject")
        got, text = outcome("the team was not found because hunter2")
        self.assertEqual(got, "other")
        self.assertNotIn("hunter2", text)
        self.assertEqual(outcome("lowercase_token_not_in_enum")[0], "other")
        self.assertEqual(outcome({"password": "hunter2"})[0], "other")


class AccountIsolationTests(unittest.TestCase):
    def test_a_foreign_team_with_the_target_in_its_url_is_not_published(self):
        foreign = event({"msg": "team selection unreachable", "team": "team_foreign"},
                        url="https://api.cmux.dev/v1/auth/" + TEAM)
        # The original public API accepts no identity scope and leaks this row via its URL hash.
        head, rows = logs.publish([foreign], [TEAM])
        self.assertEqual(rows, [])
        self.assertEqual(head["events_in_window"], 0)

    def test_scope_is_checked_before_counts_and_projection(self):
        good = event({"msg": "team selection unreachable", "team": TEAM})
        bad = event({"msg": "private text", "team": "team_foreign"})
        conflict = event({"msg": "team selection unreachable", "team": TEAM, "account": "team_foreign"})
        missing = event({"msg": "team selection unreachable"})
        head, rows = logs.publish([good, bad, conflict, missing], ["team selection unreachable"], account=TEAM)
        self.assertEqual(len(rows), 1)
        self.assertEqual(head["events_in_window"], 1)
        self.assertNotIn("logs_dropped_unlisted", head)
        self.assertEqual(rows[0]["log"]["team"], logs.tag(TEAM))

    def test_foreign_url_match_is_rejected_with_an_explicit_account(self):
        foreign = event({"msg": "team selection unreachable", "team": "team_foreign"},
                        url="https://api.cmux.dev/v1/auth/" + TEAM)
        head, rows = logs.publish([foreign], [TEAM], account=TEAM)
        self.assertEqual(rows, [])
        self.assertEqual(head["events_in_window"], 0)

    def test_conflicting_parsed_sources_and_invalid_identities_fail_closed(self):
        for value in (None, [], 42, TEAM + "-suffix"):
            with self.subTest(value=value):
                candidate = event({"msg": "team selection unreachable", "team": value})
                self.assertEqual(logs.publish([candidate], ["team selection unreachable"], account=TEAM)[1], [])
        candidate = event({"msg": "team selection unreachable", "team": TEAM})
        candidate["source"] = {"msg": "team selection unreachable", "team": "team_foreign"}
        self.assertEqual(logs.publish([candidate], ["team selection unreachable"], account=TEAM)[1], [])

    def test_account_field_and_refining_needles_keep_only_the_scoped_row(self):
        own = event({"msg": "team selection unreachable", "account": TEAM},
                    url="https://api.cmux.dev/v1/auth/token")
        other = event({"msg": "team selection unreachable", "account": "team_other"},
                      url="https://api.cmux.dev/v1/auth/token")
        head, rows = logs.publish([own, other], ["/auth/"], account=TEAM)
        self.assertEqual(len(rows), 1)
        self.assertEqual(head["events_in_window"], 1)

    def test_duplicate_serialized_identity_fails_closed(self):
        candidate = event('{"msg":"team selection unreachable","team":"team_foreign","team":"' + TEAM + '"}')
        self.assertEqual(logs.publish([candidate], ["team selection unreachable"], account=TEAM)[1], [])

    def test_main_reads_account_from_event_and_filters_before_output(self):
        own = event({"msg": "team selection unreachable", "team": TEAM})
        foreign = event({"msg": "team selection unreachable", "team": "team_foreign"})
        response = {"result": {"events": {"events": [own, foreign]}}}
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump({"inputs": {"account": TEAM, "needles": "team selection unreachable"}}, f)
            f.flush()
            args = ["logs", "--from", "2026-11-11T13:20:00Z", "--needles-from-event", f.name]
            output = io.StringIO()
            with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch.object(logs.sys, "argv", args), patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), \
                    patch.object(logs.sys, "stdout", output), patch.object(logs, "query", return_value=response) as query, \
                    patch.object(logs, "private_destination", return_value="fixture-hq-token"), \
                    patch.object(logs, "private_upload", return_value="private-pointer") as upload:
                self.assertEqual(logs.main(), 0)
            query.assert_called_once()
            text = output.getvalue()
            header, rows = upload.call_args.args[1:]
            self.assertEqual(header["events_in_window"], 1)
            self.assertEqual(rows[0]["log"]["team"], logs.tag(TEAM))
            self.assertEqual(json.loads(text), {"row_count": 1, "pointer": "private-pointer"})
            self.assertNotIn(logs.tag("team_foreign"), text)
            self.assertNotIn(TEAM, text)
            self.assertNotIn("fixture-token", text)

    def test_a_personal_tenant_step_line_keeps_its_step_and_ms(self):
        row, _, text = published(event({"msg": "personal tenant read step slow", "team": TEAM, "step": "mirrorState", "ms": 2400}))
        self.assertEqual(row["log"], {"msg": "personal tenant read step slow", "team": logs.tag(TEAM), "step": "mirrorState", "ms": 2400})
        row, _, text = published(event({"msg": "personal tenant read step failed", "team": TEAM, "step": "hunter2", "ms": 9,
                                        "error": "TypeError"}))
        self.assertEqual(row["log"]["step"], "other")
        self.assertTrue(row["log"]["error"])
        self.assertNotIn("hunter2", text)
        self.assertNotIn("TypeError", text)

    def test_main_reads_staging_only_when_asked_and_refuses_another_worker(self):
        own = event({"msg": "personal tenant read step failed", "team": TEAM, "step": "stackMembers", "ms": 5000})
        response = {"result": {"events": {"events": [own]}}}
        for service, want in (("", "cmux-api"), ("cmux-api-staging", "cmux-api-staging")):
            with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
                json.dump({"inputs": {"account": TEAM, "needles": "personal tenant read step", "service": service}}, f)
                f.flush()
                args = ["logs", "--from", "2026-11-29T11:30:00Z", "--needles-from-event", f.name]
                with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                        patch.object(logs.sys, "argv", args), patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), \
                        patch.object(logs.sys, "stdout", io.StringIO()), patch.object(logs, "query", return_value=response) as query, \
                        patch.object(logs, "private_destination", return_value="fixture-hq-token"), \
                        patch.object(logs, "private_upload", return_value="private-pointer") as upload:
                    self.assertEqual(logs.main(), 0)
                self.assertEqual(query.call_args.args[4], want)
                self.assertEqual(upload.call_args.args[1]["service"], want)
        args = ["logs", "--from", "2026-11-29T11:30:00Z", "--account", TEAM, "--needles", TEAM, "--service", "cmux-platform-staging"]
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs, "query") as query, \
                patch.object(logs, "private_destination") as destination:
            with self.assertRaisesRegex(SystemExit, "service: one of cmux-api, cmux-api-staging"):
                logs.main()
        query.assert_not_called()
        destination.assert_not_called()

    def test_main_without_account_refuses_before_query(self):
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--needles", TEAM]
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs, "query") as query:
            with self.assertRaisesRegex(SystemExit, "exact team/account id is required"):
                logs.main()
        query.assert_not_called()


    def test_push_event_never_queries_even_with_scope_and_search(self):
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--account", TEAM, "--needles", TEAM]
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "push"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs, "query") as query:
            with self.assertRaisesRegex(SystemExit, "only workflow_dispatch"):
                logs.main()
        query.assert_not_called()

    def test_empty_needles_refuse_before_query_or_publishing(self):
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--account", TEAM, "--needles", " , "]
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs, "query") as query:
            with self.assertRaisesRegex(SystemExit, "at least one search term"):
                logs.main()
        query.assert_not_called()
        with self.assertRaisesRegex(ValueError, "at least one search term"):
            logs.publish([event({"msg": "team selection unreachable", "team": TEAM})], [], account=TEAM)


class PrivateOutputTests(unittest.TestCase):
    def test_private_json_failures_survive_storage_without_public_details(self):
        failure = {"claim": 2, "outcome": "fail", "error": "private-machine could not reply"}
        payload = {"header": {"kind": "preclaim"}, "rows": [], "failures": [failure]}
        writes = []
        output = io.StringIO()

        def request(token, method, suffix, data):
            if method == "PATCH":
                return {"state": "closed"}
            if suffix == "/issues":
                return {"number": 456}
            writes.append(data["body"])
            return {"id": 789}

        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump(payload, f)
            f.flush()
            with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch.object(logs.sys, "argv", ["logs", "--private-json", f.name]), \
                    patch.object(logs.sys, "stdout", output), \
                    patch.object(logs, "private_destination", return_value="fixture-hq-token"), \
                    patch.object(logs, "hq_search", return_value={"items": []}), \
                    patch.object(logs, "hq_request", side_effect=request):
                self.assertEqual(logs.main(), 0)
        stored = [json.loads(line) for body in writes
                  for line in body.split("```jsonl\n", 1)[1].split("```", 1)[0].splitlines()]
        self.assertEqual(stored[0]["header"].get("failures"), [failure])
        self.assertNotIn("private-machine", output.getvalue())
        self.assertEqual(json.loads(output.getvalue()), {
            "row_count": 0, "pointer": "https://github.com/manaflow-ai/cmuxterm-hq/issues/456#issuecomment-789"})

    def test_private_json_mode_reuses_store_and_prints_only_pointer(self):
        payload = {"header": {"kind": "preclaim", "run": "123"}, "rows": [{"machine": "vm_private", "reply_ms": 22}]}
        output = io.StringIO()
        with tempfile.NamedTemporaryFile("w", suffix=".json") as f:
            json.dump(payload, f)
            f.flush()
            pointer = "https://github.com/manaflow-ai/cmuxterm-hq/issues/456"
            with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                    patch.object(logs.sys, "argv", ["logs", "--private-json", f.name]), \
                    patch.object(logs.sys, "stdout", output), \
                    patch.object(logs, "private_destination", return_value="fixture-hq-token"), \
                    patch.object(logs, "private_upload", return_value=pointer) as upload, \
                    patch.object(logs, "query") as query:
                self.assertEqual(logs.main(), 0)
        self.assertEqual(json.loads(output.getvalue()), {"row_count": 1, "pointer": pointer})
        self.assertEqual(upload.call_args.args, ("fixture-hq-token", payload["header"], payload["rows"]))
        query.assert_not_called()
        self.assertNotIn("vm_private", output.getvalue())

    def test_everything_matching_still_prints_only_count_and_private_pointer(self):
        rows = [event({"msg": "team selection unreachable", "team": TEAM, "code": "forbidden"})]
        response = {"result": {"events": {"events": rows}}}
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--account", TEAM, "--needles", "team selection"]
        output = io.StringIO()
        pointer = "https://github.com/manaflow-ai/cmuxterm-hq/issues/123"
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), \
                patch.object(logs.sys, "stdout", output), patch.object(logs, "query", return_value=response), \
                patch.object(logs, "private_destination", return_value="fixture-hq-token", create=True), \
                patch.object(logs, "private_upload", return_value=pointer, create=True) as upload:
            self.assertEqual(logs.main(), 0)
        text = output.getvalue()
        self.assertNotIn("team selection unreachable", text)
        self.assertNotIn("forbidden", text)
        self.assertNotIn(logs.tag(TEAM), text)
        self.assertEqual(json.loads(text), {"row_count": 1, "pointer": pointer})
        self.assertEqual(len(upload.call_args.args[2]), 1)

    def test_destination_privacy_is_verified_before_any_query(self):
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--account", TEAM, "--needles", "team selection"]
        for repo in ({"private": False, "full_name": logs.HQ_REPO},
                     {"private": True, "full_name": "someone/else"}, {}, None):
            with self.subTest(repo=repo), \
                    patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch", "HQ_GH_TOKEN": "fixture-hq-token"}), \
                    patch.object(logs.sys, "argv", args), patch.object(logs, "hq_request", return_value=repo) as request, \
                    patch.object(logs, "query") as query:
                with self.assertRaisesRegex(SystemExit, "expected private repository"):
                    logs.main()
                request.assert_called_once_with("fixture-hq-token", "GET")
                query.assert_not_called()

    def test_missing_private_credential_never_queries(self):
        with patch.dict(logs.os.environ, {"HQ_GH_TOKEN": ""}), patch.object(logs, "hq_request") as request:
            with self.assertRaisesRegex(SystemExit, "credential unavailable"):
                logs.private_destination()
            request.assert_not_called()

    def test_successful_private_identity_check_returns_only_the_token(self):
        with patch.dict(logs.os.environ, {"HQ_GH_TOKEN": "fixture-hq-token"}), \
                patch.object(logs, "hq_request", return_value={"private": True, "full_name": logs.HQ_REPO}):
            self.assertEqual(logs.private_destination(), "fixture-hq-token")

    def store(self, items=(), number=123):
        """A fake HQ: search returns items; POST /issues mints number; comments get ids 1000, 1001, ..."""
        calls = {"writes": [], "closes": [], "created": [], "queries": []}

        def search(token, query):
            self.assertEqual(token, "fixture-hq-token")
            calls["queries"].append(query)
            return {"items": list(items)}

        def request(token, method, suffix, data=None):
            self.assertEqual(token, "fixture-hq-token")
            if method == "PATCH":
                calls["closes"].append((suffix, data))
                return {"state": "closed"}
            if suffix == "/issues":
                calls["created"].append(data)
                return {"number": number}
            calls["writes"].append((suffix, data))
            return {"id": 1000 + len(calls["writes"]) - 1}

        return calls, search, request

    def test_private_parts_are_comments_on_a_new_closed_day_store(self):
        rows = [{"log": {"msg": "team selection unreachable", "team": logs.tag(TEAM)}, "i": i} for i in range(6)]
        calls, search, request = self.store()
        output = io.StringIO()
        with patch.object(logs, "hq_search", side_effect=search), patch.object(logs, "hq_request", side_effect=request), \
                patch.object(logs, "PRIVATE_PART_CHARS", 140), patch.object(logs.sys, "stdout", output), \
                patch.dict(logs.os.environ, {"GITHUB_RUN_ID": "4242"}):
            pointer = logs.private_upload("fixture-hq-token", {"count": 6}, rows)
        self.assertEqual(pointer, "https://github.com/manaflow-ai/cmuxterm-hq/issues/123#issuecomment-1000")
        self.assertEqual(output.getvalue(), "")
        day = logs.datetime.datetime.now(logs.datetime.timezone.utc).strftime("%Y-%m-%d")
        self.assertEqual([c["title"] for c in calls["created"]], [f"Worker diagnostic rows: {day}"])
        self.assertIn(f'in:title "Worker diagnostic rows: {day}"', calls["queries"][0])
        self.assertEqual(calls["closes"], [("/issues/123", {"state": "closed", "state_reason": "completed"})])
        self.assertGreater(len(calls["writes"]), 1)
        self.assertTrue(all(path == "/issues/123/comments" for path, _ in calls["writes"]))
        recovered = []
        for index, (_, data) in enumerate(calls["writes"]):
            self.assertTrue(data["body"].startswith(f"Private diagnostic rows: run 4242, part {index + 1}/"))
            payload = data["body"].split("```jsonl\n", 1)[1].split("```", 1)[0]
            self.assertLessEqual(len(payload), 140)
            recovered.extend(json.loads(line) for line in payload.splitlines())
        self.assertEqual(recovered, [{"header": {"count": 6}}, *rows])

    def test_a_second_run_that_day_reuses_the_store_and_mints_no_issue(self):
        day = logs.datetime.datetime.now(logs.datetime.timezone.utc).strftime("%Y-%m-%d")
        items = [{"number": 900, "title": f"Worker diagnostic rows: {day}", "comments": 40},
                 {"number": 5, "title": "Worker diagnostic rows: run 1234", "comments": 0},
                 {"number": 6, "title": f"Worker diagnostic rows: {day} notes", "comments": 0}]
        calls, search, request = self.store(items)
        with patch.object(logs, "hq_search", side_effect=search), patch.object(logs, "hq_request", side_effect=request):
            pointer = logs.private_upload("fixture-hq-token", {"count": 0}, [])
        self.assertEqual(pointer, "https://github.com/manaflow-ai/cmuxterm-hq/issues/900#issuecomment-1000")
        self.assertEqual((calls["created"], calls["closes"]), ([], []))
        self.assertEqual([path for path, _ in calls["writes"]], ["/issues/900/comments"])

    def test_a_full_day_store_rotates_to_the_next_numbered_issue(self):
        day = logs.datetime.datetime.now(logs.datetime.timezone.utc).strftime("%Y-%m-%d")
        items = [{"number": 900, "title": f"Worker diagnostic rows: {day}", "comments": logs.STORE_COMMENTS},
                 {"number": 901, "title": f"Worker diagnostic rows: {day} (2)", "comments": logs.STORE_COMMENTS}]
        calls, search, request = self.store(items, number=902)
        with patch.object(logs, "hq_search", side_effect=search), patch.object(logs, "hq_request", side_effect=request):
            pointer = logs.private_upload("fixture-hq-token", {"count": 0}, [])
        self.assertEqual([c["title"] for c in calls["created"]], [f"Worker diagnostic rows: {day} (3)"])
        self.assertEqual(pointer, "https://github.com/manaflow-ai/cmuxterm-hq/issues/902#issuecomment-1000")

    def test_a_refused_close_still_stores_the_rows(self):
        def request(token, method, suffix, data=None):
            if method == "PATCH":
                raise SystemExit("private log store refused: HTTP 403")
            return {"number": 77} if suffix == "/issues" else {"id": 88}

        output, err = io.StringIO(), io.StringIO()
        with patch.object(logs, "hq_search", return_value={"items": []}), \
                patch.object(logs, "hq_request", side_effect=request), \
                patch.object(logs.sys, "stdout", output), patch.object(logs.sys, "stderr", err):
            pointer = logs.private_upload("fixture-hq-token", {"count": 0}, [])
        self.assertEqual(pointer, "https://github.com/manaflow-ai/cmuxterm-hq/issues/77#issuecomment-88")
        self.assertEqual(output.getvalue(), "")
        self.assertEqual(err.getvalue().strip(), "private log record left open: private log store refused: HTTP 403")

    def test_a_close_without_a_closed_receipt_says_so(self):
        with patch.object(logs, "hq_request", return_value={"state": "open"}), \
                patch.object(logs.sys, "stderr", io.StringIO()) as err:
            self.assertFalse(logs.close_record("fixture-hq-token", 5))
        self.assertIn("no closed receipt", err.getvalue())

    def test_a_store_without_an_issue_receipt_never_writes_rows(self):
        with patch.object(logs, "hq_search", return_value={"items": []}), \
                patch.object(logs, "hq_request", return_value={}) as request:
            with self.assertRaisesRegex(SystemExit, "issue receipt"):
                logs.private_upload("fixture-hq-token", {"count": 0}, [])
        self.assertEqual(request.call_count, 1)

    def test_partial_upload_without_comment_receipt_never_succeeds(self):
        rows = [{"log": {"msg": "team selection unreachable", "team": logs.tag(TEAM)}, "i": i} for i in range(6)]
        day = logs.datetime.datetime.now(logs.datetime.timezone.utc).strftime("%Y-%m-%d")
        items = [{"number": 123, "title": f"Worker diagnostic rows: {day}", "comments": 0}]
        with patch.object(logs, "hq_search", return_value={"items": items}), \
                patch.object(logs, "hq_request", side_effect=[{"id": 1}, {}]) as request, \
                patch.object(logs, "PRIVATE_PART_CHARS", 140):
            with self.assertRaisesRegex(SystemExit, "comment receipt"):
                logs.private_upload("fixture-hq-token", {"count": 6}, rows)
        self.assertEqual(request.call_count, 2)

    def test_a_refused_search_never_falls_back(self):
        error = logs.urllib.error.HTTPError("https://api.github.com/search/issues", 403, "forbidden", {}, None)
        with patch.object(logs.urllib.request, "urlopen", side_effect=error), \
                patch.object(logs, "hq_request") as request:
            with self.assertRaisesRegex(SystemExit, "private log store refused: HTTP 403"):
                logs.private_upload("fixture-hq-token", {"count": 0}, [])
        request.assert_not_called()

    def test_failed_private_upload_has_no_public_fallback(self):
        args = ["logs", "--from", "2026-11-11T13:20:00Z", "--account", TEAM, "--needles", "team selection"]
        response = {"result": {"events": {"events": [event({"msg": "team selection unreachable", "team": TEAM})]}}}
        output = io.StringIO()
        with patch.dict(logs.os.environ, {"GITHUB_EVENT_NAME": "workflow_dispatch"}), \
                patch.object(logs.sys, "argv", args), patch.object(logs.sys, "stdin", io.StringIO("fixture-token\n")), \
                patch.object(logs.sys, "stdout", output), patch.object(logs, "query", return_value=response), \
                patch.object(logs, "private_destination", return_value="fixture-hq-token"), \
                patch.object(logs, "private_upload", side_effect=SystemExit("private store refused")):
            with self.assertRaisesRegex(SystemExit, "private store refused"):
                logs.main()
        self.assertEqual(output.getvalue(), "")


class RefusalWhyTests(unittest.TestCase):
    def test_rate_limited_refusal_names_its_quota(self):
        why = logs.refusal_why({"x-ratelimit-remaining": "0", "x-ratelimit-resource": "core",
                                "x-ratelimit-reset": "1795570000"})
        self.assertEqual(why, " (rate limited: remaining=0 resource=core reset=1795570000)")

    def test_permission_refusal_says_not_rate_limited(self):
        self.assertEqual(logs.refusal_why({"x-ratelimit-remaining": "4812", "x-ratelimit-resource": "core"}),
                         " (not rate limited: remaining=4812 resource=core)")

    def test_no_headers_or_odd_values_add_nothing(self):
        self.assertEqual(logs.refusal_why(None), "")
        self.assertEqual(logs.refusal_why({"x-ratelimit-resource": "core; token=ghs_x"}), "")


if __name__ == "__main__":
    unittest.main()
