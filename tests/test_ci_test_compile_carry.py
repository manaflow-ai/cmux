#!/usr/bin/env python3
"""A push onto a ready-to-land head carries the previous head's test-compile verdict only when it was not red.

cmux#57047 (2026-11-29): fleet/test-compile failed on the labeled head 897453d76 (run 46271500973), a base
merge made head f82afd8de, the run there was skipped (heavy-at-land) and the pull request merged; every
`cmux-next swift test` tip run then failed its build until cmux#68346. scripts/ci/test_compile_carry.py.
"""

from __future__ import annotations

import importlib.util
import io
import os
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
_spec = importlib.util.spec_from_file_location("test_compile_carry", ROOT / "scripts" / "ci" / "test_compile_carry.py")
carry = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(carry)

SHA = "897453d76" + "0" * 31


def run(name: str, conclusion: str | None, status: str = "completed", started: str = "2026-11-29T14:12:01Z",
        ident: int = 1) -> dict:
    return {"name": name, "status": status, "conclusion": conclusion, "started_at": started, "id": ident}


class DecideTests(unittest.TestCase):
    def test_a_red_compile_is_not_carried(self) -> None:
        # cmux#57047's labeled head: the plan passed and the compile failed.
        word, why = carry.decide([run("fleet test-compile plan", "success"), run("fleet/test-compile", "failure")], [])
        self.assertEqual(word, "compile")
        self.assertIn("fleet/test-compile ended failure", why)

    def test_a_cancelled_timed_out_or_open_run_is_not_carried(self) -> None:
        for conclusion in ("cancelled", "timed_out", "action_required", "stale"):
            self.assertEqual(carry.decide([run("fleet/test-compile", conclusion)], [])[0], "compile", conclusion)
        self.assertEqual(carry.decide([run("fleet test-compile plan", "cancelled")], [])[0], "compile")
        for status in ("queued", "in_progress"):
            self.assertEqual(carry.decide([run("fleet/test-compile", None, status)], [])[0], "compile", status)

    def test_the_handed_off_status_decides_too(self) -> None:
        green = [run("fleet test-compile plan", "success"), run("fleet/test-compile", "success")]
        for state in ("failure", "error", "pending"):
            word, why = carry.decide(green, [{"context": carry.STATUS, "state": state}])
            self.assertEqual(word, "compile", state)
            self.assertIn(state, why)
        self.assertEqual(carry.decide(green, [{"context": carry.STATUS, "state": "success"}])[0], "carry")

    def test_a_pass_a_skip_or_no_run_is_carried(self) -> None:
        self.assertEqual(carry.decide([run("fleet/test-compile", "success")], [])[0], "carry")
        self.assertEqual(carry.decide([run("fleet test-compile plan", "skipped"), run("fleet/test-compile", "skipped")],
                                      [{"context": "cmux/land-tier", "state": "failure"}])[0], "carry")
        self.assertEqual(carry.decide([run("compile (Swift app, build fleet)", "failure")], []),
                         ("carry", "no test-compile ran on the previous head"))

    def test_each_names_newest_run_decides(self) -> None:
        old = run("fleet/test-compile", "failure", started="2026-11-29T14:12:01Z", ident=1)
        new = run("fleet/test-compile", "success", started="2026-11-29T14:40:00Z", ident=2)
        self.assertEqual(carry.decide([old, new], [])[0], "carry")
        self.assertEqual(carry.decide([dict(new, conclusion="failure"), dict(old, conclusion="success")], [])[0], "compile")

    def test_an_unread_previous_head_compiles(self) -> None:
        self.assertEqual(carry.decide(None, [])[0], "compile")
        self.assertEqual(carry.decide([], None)[0], "compile")
        self.assertEqual(carry.decide(["x"], [])[0], "compile")
        self.assertEqual(carry.decide([], ["x"])[0], "compile")


class MainTests(unittest.TestCase):
    def call(self, before: str, checks, statuses) -> tuple[str, str]:
        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(carry.head_tier, "checks_at", checks), \
                mock.patch.object(carry.head_tier, "statuses_at", statuses), \
                mock.patch.dict(os.environ, {"GITHUB_TOKEN": "t"}), redirect_stdout(out), redirect_stderr(err):
            self.assertEqual(carry.main(["--repo", "manaflow-ai/cmux", "--before", before]), 0)
        return out.getvalue().strip(), err.getvalue()

    def test_no_previous_head_compiles_without_a_read(self) -> None:
        reads = mock.Mock(side_effect=AssertionError("no read"))
        for before in ("", "0" * 40, "abc"):
            self.assertEqual(self.call(before, reads, reads)[0], "compile")

    def test_the_previous_heads_red_compiles(self) -> None:
        word, err = self.call(SHA, lambda *a: [run("fleet/test-compile", "failure")], lambda *a: [])
        self.assertEqual(word, "compile")
        self.assertIn("897453d76", err)

    def test_the_previous_heads_pass_carries(self) -> None:
        self.assertEqual(self.call(SHA, lambda *a: [run("fleet/test-compile", "success")], lambda *a: [])[0], "carry")

    def test_a_failed_read_compiles(self) -> None:
        def boom(*a):
            raise OSError("down")
        self.assertEqual(self.call(SHA, boom, lambda *a: [])[0], "compile")
        self.assertEqual(self.call(SHA, lambda *a: None, lambda *a: [])[0], "compile")


if __name__ == "__main__":
    unittest.main()
