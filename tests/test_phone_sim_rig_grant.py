"""Unit tests for scripts/ci/phone_sim_rig_grant.py (no network: a fake Stack transport)."""
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "ci"))

import phone_sim_rig_grant as g  # noqa: E402

PROJECT = g.PRODUCTION_PROJECT_ID


class FakeStack:
    def __init__(self, users, metadata=None, verified=False):
        self.users = users
        self.metadata = dict(metadata or {})
        self.verified = verified
        self.calls = []

    def __call__(self, method, url, headers, body):
        assert headers["x-stack-access-type"] == "server"
        path = url[len(g.STACK_API):]
        self.calls.append((method, path.split("?")[0], body))
        if method == "GET" and path.startswith("/users?query="):
            return 200, {}, {"items": self.users}
        if method == "GET" and path.startswith("/users/"):
            return 200, {}, {"id": path[7:], "primary_email": g.RIG_EMAIL, "primary_email_verified": self.verified,
                             "client_read_only_metadata": dict(self.metadata)}
        if method == "PATCH" and path.startswith("/users/"):
            self.metadata = body["client_read_only_metadata"]
            self.verified = body.get("primary_email_verified", self.verified)
            return 200, {}, {}
        return 404, {}, None


RIG = {"id": "u-rig", "primary_email": g.RIG_EMAIL}


class GrantTests(unittest.TestCase):
    def test_grants_plan_and_verifies_keeping_other_metadata(self):
        fake = FakeStack([RIG, {"id": "u-x", "primary_email": "someone@example.com"}], {"other": 1})
        self.assertIsNone(g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None))
        self.assertEqual(fake.metadata, {"other": 1, "cmuxVmPlan": "pro"})
        self.assertTrue(fake.verified)

    def test_never_touches_a_password(self):
        fake = FakeStack([RIG])
        g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        for _, _, body in fake.calls:
            self.assertNotIn("password", body or {})

    def test_rerun_writes_nothing(self):
        fake = FakeStack([RIG], {"cmuxVmPlan": "pro"}, verified=True)
        self.assertEqual(g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None), "pro")
        self.assertNotIn("PATCH", [c[0] for c in fake.calls])

    def test_never_creates_the_account(self):
        fake = FakeStack([])
        with self.assertRaisesRegex(g.GrantError, "makes it on its Mac first"):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)
        self.assertEqual([c[0] for c in fake.calls], ["GET"])

    def test_refuses_two_users_with_the_email(self):
        fake = FakeStack([RIG, {"id": "u-rig2", "primary_email": g.RIG_EMAIL.upper()}])
        with self.assertRaisesRegex(g.GrantError, "refusing to pick"):
            g.grant(g.Stack(PROJECT, "k", fake), log=lambda _: None)

    def test_refuses_a_person_email(self):
        with self.assertRaisesRegex(g.GrantError, "test account"):
            g.grant(g.Stack(PROJECT, "k", FakeStack([RIG])), email="leo@example.com", log=lambda _: None)

    def test_refuses_another_project(self):
        with self.assertRaisesRegex(g.GrantError, "production project"):
            g.Stack("454ecd03-1db2-4050-845e-4ce5b0cd9895", "k", FakeStack([RIG]))

    def test_refuses_outside_stack(self):
        with self.assertRaisesRegex(g.GrantError, "outside Stack"):
            g.http("GET", "https://example.com/x", {}, None)


if __name__ == "__main__":
    unittest.main()
