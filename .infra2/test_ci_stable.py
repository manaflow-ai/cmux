#!/usr/bin/env python3
"""cmux/ci_stable.py: ci-stable is created, moved forward only (force false), never moved back by an older run, and
cmux-guards.yml advances it only after the guards pass on main, never on a pull request, through publish_stable.py move."""
import runpy
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
S = runpy.run_path(str(HERE / "ci_stable.py"))
A, B, C = "a" * 40, "b" * 40, "c" * 40


class Fake:
    def __init__(self, at=None, ff=True, compare="behind"):
        self.at, self.ff, self.compare, self.calls = at, ff, compare, []

    def __call__(self, method, path, body):
        self.calls.append((method, path, body))
        if method == "GET" and "/git/ref/" in path:
            return (404, {}) if self.at is None else (200, {"object": {"sha": self.at}})
        if method == "POST":
            self.at = body["sha"]
            return 201, {}
        if method == "PATCH":
            assert body["force"] is False
            if not self.ff:
                return 422, {"message": "Update is not a fast forward"}
            self.at = body["sha"]
            return 200, {}
        if method == "GET" and "/compare/" in path:
            return 200, {"status": self.compare}
        raise AssertionError((method, path))


class Advance(unittest.TestCase):
    def test_creates_the_branch(self):
        f = Fake()
        ok, line = S["advance"]("o/r", A, f)
        self.assertTrue(ok)
        self.assertEqual(f.at, A)
        self.assertIn("created", line)

    def test_moves_forward_without_force(self):
        f = Fake(at=A)
        ok, _ = S["advance"]("o/r", B, f)
        self.assertTrue(ok)
        self.assertEqual(f.at, B)
        self.assertEqual([c for c in f.calls if c[0] == "PATCH"][0][2], {"sha": B, "force": False})

    def test_an_older_run_finishing_late_leaves_it(self):
        f = Fake(at=C, ff=False, compare="ahead")
        ok, line = S["advance"]("o/r", B, f)
        self.assertTrue(ok)
        self.assertEqual(f.at, C)
        self.assertIn("already past", line)

    def test_a_newer_run_moving_it_between_read_and_patch_is_not_a_red(self):
        # 2026-12-14 20:57:58Z: two advance jobs read the same ci-stable; the newer moved it first, the older's
        # PATCH answered 422, and comparing with the stale read ("behind") judged it "not an ancestor".
        class Racer(Fake):
            def __call__(self, method, path, body):
                if method == "PATCH":
                    self.calls.append((method, path, body))
                    self.at = C  # the newer run won the race
                    return 422, {"message": "Update is not a fast forward"}
                if method == "GET" and "/compare/" in path:
                    self.calls.append((method, path, body))
                    return 200, {"status": "ahead" if path.endswith(C) else "behind"}
                return super().__call__(method, path, body)
        f = Racer(at=A)
        ok, line = S["advance"]("o/r", B, f)
        self.assertTrue(ok, line)
        self.assertEqual(f.at, C)
        self.assertIn("already past", line)

    def test_a_diverged_branch_is_not_forced(self):
        f = Fake(at=C, ff=False, compare="diverged")
        ok, _ = S["advance"]("o/r", B, f)
        self.assertFalse(ok)
        self.assertEqual(f.at, C)

    def test_already_there(self):
        f = Fake(at=A)
        self.assertEqual(S["advance"]("o/r", A, f)[0], True)
        self.assertFalse([c for c in f.calls if c[0] == "PATCH"])

    def test_refuses_a_short_sha(self):
        self.assertFalse(S["advance"]("o/r", "abc", Fake())[0])


class Workflow(unittest.TestCase):
    def test_advance_job_runs_after_guards_on_main_only(self):
        text = (HERE.parent / ".github" / "workflows" / "cmux-guards.yml").read_text()
        job = text.split("\n  advance-ci-stable:\n", 1)[1]
        # The shards directly: the `guards` sum was one more queue hop before ci-stable moved (2026-12-09).
        self.assertIn("needs: guard-shard\n", job)
        self.assertNotIn("needs: guards\n", job)
        self.assertIn("github.ref == 'refs/heads/main'", job)
        self.assertIn("github.event_name != 'pull_request'", job)
        self.assertIn("contents: write", job)
        self.assertIn("cmux/publish_stable.py move --ref ci-stable", job)
        self.assertIn("--public cmux-public", job)
        top = text.split("\njobs:\n", 1)[0]
        self.assertIn("contents: read", top)  # write only in the advance job


if __name__ == "__main__":
    unittest.main()
