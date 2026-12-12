"""Unit tests for scripts/ci/cloud_probe_team_grant.py (no network: a fake Stack transport)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "ci"))

import cloud_probe_team_grant as g  # noqa: E402

PROJECT = g.PRODUCTION_PROJECT_ID


class FakeStack:
    def __init__(self, teams, members, metadata=None):
        self.teams, self.members = teams, members
        self.metadata = dict(metadata or {})
        self.users = {}
        self.calls = []

    def __call__(self, method, url, headers, body):
        assert headers["x-stack-access-type"] == "server"
        path = url[len(g.STACK_API):]
        self.calls.append((method, path.split("?")[0]))
        if method == "GET" and path.startswith("/users?query="):
            return 200, {}, {"items": [{"id": "u-probe", "primary_email": "cmux-cloud-capture-test@manaflow.dev"},
                                       {"id": "u-person", "primary_email": "someone@example.com"}]}
        if method == "GET" and path.startswith("/teams?user_id="):
            return 200, {}, {"items": self.teams if "u-probe" in path else [{"id": "t-other", "display_name": g.TEAM_NAME}]}
        if method == "GET" and path.startswith("/users?team_id="):
            return 200, {}, {"items": self.members}
        if method == "GET" and path.startswith("/users/"):
            return 200, {}, {"client_read_only_metadata": dict(self.users.get(path[7:], {}))}
        if method == "PATCH" and path.startswith("/users/"):
            self.users[path[7:]] = body["client_read_only_metadata"]
            return 200, {}, {}
        if method == "GET" and path.startswith("/teams/"):
            return 200, {}, {"id": path[7:], "display_name": g.TEAM_NAME, "client_read_only_metadata": dict(self.metadata)}
        if method == "PATCH" and path.startswith("/teams/"):
            self.metadata = body["client_read_only_metadata"]
            return 200, {}, {}
        return 404, {}, None


class GrantTests(unittest.TestCase):
    def setUp(self):
        self.saved = g.TEAM_ID
        g.TEAM_ID = g.cmux_team_id(PROJECT, "t-probe")

    def tearDown(self):
        g.TEAM_ID = self.saved

    def probe_team(self):
        return [{"id": "t-probe", "display_name": g.TEAM_NAME}, {"id": "t-own", "display_name": "cmux cloud capture"}]

    def test_grants_and_keeps_other_metadata(self):
        fake = FakeStack(self.probe_team(), [{"primary_email": "cmux-cloud-capture-test@manaflow.dev"}], {"other": 1})
        before = g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        self.assertIsNone(before)
        self.assertEqual(fake.metadata, {"other": 1, "cmuxVmPlan": "pro"})

    def test_rerun_writes_nothing(self):
        fake = FakeStack(self.probe_team(), [{"primary_email": "cmux-cloud-capture-test@manaflow.dev"}], {"cmuxVmPlan": "pro"})
        g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        self.assertNotIn(("PATCH", "/teams/t-probe"), fake.calls)

    def test_refuses_a_team_with_a_person(self):
        fake = FakeStack(self.probe_team(), [{"primary_email": "cmux-cloud-capture-test@manaflow.dev"},
                                            {"primary_email": "someone@example.com"}])
        with self.assertRaises(g.GrantError):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        self.assertFalse(any(m == "PATCH" for m, _ in fake.calls))

    def test_refuses_a_team_with_another_id(self):
        g.TEAM_ID = "team_00000000000000000000"
        fake = FakeStack(self.probe_team(), [{"primary_email": "cmux-cloud-capture-test@manaflow.dev"}])
        with self.assertRaises(g.GrantError):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)

    def test_refuses_another_project(self):
        with self.assertRaises(g.GrantError):
            g.Stack("454ecd03-1db2-4050-845e-4ce5b0cd9895", "k", FakeStack([], []))

    def readback(self):
        return ("cloud-mvp-readback", None, "t-readback", g.cmux_team_id(PROJECT, "t-readback"))

    def test_grants_the_readback_team_by_its_stack_id(self):
        teams = self.probe_team() + [{"id": "t-readback", "display_name": "any name"}]
        fake = FakeStack(teams, [{"primary_email": "cmux-cloud-capture-journey@manaflow.dev"}])
        g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None, target=self.readback())
        self.assertIn(("PATCH", "/teams/t-readback"), fake.calls)
        self.assertNotIn(("PATCH", "/teams/t-probe"), fake.calls)

    def test_refuses_a_readback_team_with_a_person(self):
        teams = self.probe_team() + [{"id": "t-readback", "display_name": "any name"}]
        fake = FakeStack(teams, [{"primary_email": "someone@example.com"}])
        with self.assertRaises(g.GrantError):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None, target=self.readback())
        self.assertFalse(any(m == "PATCH" for m, _ in fake.calls))

    def test_refuses_a_readback_team_none_of_the_test_accounts_is_on(self):
        fake = FakeStack(self.probe_team(), [{"primary_email": "cmux-cloud-capture-test@manaflow.dev"}])
        with self.assertRaises(g.GrantError):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None, target=self.readback())

    def test_grants_a_member_user_record_with_no_plan(self):
        fake = FakeStack(self.probe_team(), [{"id": "u-probe", "primary_email": "cmux-cloud-capture-test@manaflow.dev"}])
        fake.users["u-probe"] = {"other": 1}
        self.assertEqual(g.grant_members(g.Stack(PROJECT, "k", fake), log=lambda _: None), 1)
        self.assertEqual(fake.users["u-probe"], {"other": 1, "cmuxVmPlan": "pro"})

    def test_keeps_a_member_user_record_that_holds_a_plan(self):
        fake = FakeStack(self.probe_team(), [{"id": "u-probe", "primary_email": "cmux-cloud-capture-test@manaflow.dev"}])
        fake.users["u-probe"] = {"cmuxVmPlan": "free"}
        self.assertEqual(g.grant_members(g.Stack(PROJECT, "k", fake), log=lambda _: None), 0)
        self.assertNotIn(("PATCH", "/users/u-probe"), fake.calls)

    def test_refuses_member_grant_when_a_person_is_on_the_team(self):
        fake = FakeStack(self.probe_team(), [{"id": "u-probe", "primary_email": "cmux-cloud-capture-test@manaflow.dev"},
                                            {"id": "u-person", "primary_email": "someone@example.com"}])
        with self.assertRaises(g.GrantError):
            g.grant_members(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        self.assertFalse(any(m == "PATCH" for m, _ in fake.calls))

    def test_readback_cmux_id_is_its_stack_ids(self):
        self.assertEqual(g.cmux_team_id(PROJECT, g.READBACK_STACK_TEAM), g.READBACK_TEAM_ID)

    def test_cmux_id_matches_platform(self):
        self.assertEqual(g.cmux_team_id("p", "s"), "team_" + __import__("hashlib").sha256(b"stack-team:p:s").hexdigest()[:20])


if __name__ == "__main__":
    unittest.main()
