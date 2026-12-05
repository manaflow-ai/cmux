#!/usr/bin/env python3
"""scripts/ci/rotation_storer_guard.py, and the detector: every workflow that rotates and seals runs it first.

The class (cmuxterm-hq docs/handbook/rotation-with-no-one-to-store-it.md): a rotation takes effect at once, and its
sealed copy waits for a person with secrets write to `put` it. A bot-dispatched run of cloud-capture-provision.yml
(cmux run 46317135814, 2026-11-29) rotated the capture account with nobody to store it and signed every development
probe out. So any job here that uploads a `sealed-secrets` artifact must run the guard, under the same condition as
the upload, before every step of that mode that holds a secret. A workflow that only copies existing values (nothing
in a live system changes, so a late `put` signs nobody out) says so in a header line
`# rotation-storer-guard: exempt (REASON)`.

Run: python3 tests/test_rotation_storer_guard.py
"""
from __future__ import annotations

import io
import json
import os
import re
import sys
import unittest
import urllib.error
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import rotation_storer_guard as guard  # noqa: E402

GUARD = "scripts/ci/rotation_storer_guard.py"
EXEMPT_RE = re.compile(r"^#\s*rotation-storer-guard:\s*exempt\s*\((.{10,})\)\s*$", re.M)


def _cond(step: dict) -> str:
    return " ".join(str(step.get("if", "")).split())


def _holds_secret(step: dict) -> bool:
    return "secrets." in json.dumps({k: step.get(k) for k in ("env", "with", "run")})


def _uploads_bundle(step: dict) -> bool:
    return "upload-artifact" in str(step.get("uses", "")) and (step.get("with") or {}).get("name") == "sealed-secrets"


def problems(name: str, text: str) -> list[str]:
    """Why this workflow's rotation could run with nobody to store it; [] when it cannot."""
    doc = yaml.safe_load(text) or {}
    out = []
    for job_id, job in (doc.get("jobs") or {}).items():
        steps = (job or {}).get("steps") or []
        uploads = [s for s in steps if _uploads_bundle(s)]
        if not uploads:
            continue
        if EXEMPT_RE.search(text):
            continue
        for upload in uploads:
            mode = _cond(upload)
            guards = [i for i, s in enumerate(steps) if GUARD in str(s.get("run", ""))
                      and _cond(s) in ("", mode)]
            if not guards:
                out.append(f"{name} job {job_id}: uploads sealed-secrets (if: {mode or 'always'}) but runs no "
                           f"{GUARD} step under that condition")
                continue
            g = guards[0]
            step = steps[g]
            if "github.triggering_actor" not in json.dumps(step.get("env") or {}):
                out.append(f"{name} job {job_id}: the guard step must get ACTOR from github.triggering_actor")
            for i, s in enumerate(steps[:g]):
                if _holds_secret(s) and _cond(s) in ("", mode):
                    out.append(f"{name} job {job_id}: step {s.get('name', i)!r} holds a secret before the rotation "
                               f"guard in the same mode; move the guard above it")
    return out


class Detector(unittest.TestCase):
    def test_every_rotation_that_seals_runs_the_guard_first(self):
        found = []
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            found += problems(path.name, path.read_text())
        self.assertEqual(found, [], "\n".join(found))

    def test_the_two_known_rotations_are_guarded_not_exempt(self):
        for name in ("cloud-capture-provision.yml", "internal-token-staging.yml"):
            text = (WORKFLOWS / name).read_text()
            self.assertIn(GUARD, text, name)
            self.assertIsNone(EXEMPT_RE.search(text), name)

    def test_detector_refuses_an_unguarded_rotation(self):
        wf = """
jobs:
  rotate:
    steps:
      - name: Mint
        env: {T: "${{ secrets.T }}"}
        run: mint
      - uses: actions/upload-artifact@x
        with: {name: sealed-secrets, path: p}
"""
        self.assertTrue(problems("x.yml", wf))
        self.assertEqual(problems("x.yml", "# rotation-storer-guard: exempt (copies values; nothing changes)\n" + wf), [])

    def test_detector_refuses_a_guard_after_the_rotation(self):
        wf = """
jobs:
  rotate:
    steps:
      - name: Mint
        env: {T: "${{ secrets.T }}"}
        run: mint
      - name: Guard
        env: {ACTOR: "${{ github.triggering_actor }}"}
        run: python3 scripts/ci/rotation_storer_guard.py --store-repo a/b --what T
      - uses: actions/upload-artifact@x
        with: {name: sealed-secrets, path: p}
"""
        self.assertTrue(any("before the rotation guard" in p for p in problems("x.yml", wf)))

    def test_detector_allows_a_read_only_mode_before_the_guard(self):
        wf = """
jobs:
  rotate:
    steps:
      - name: Read only
        if: inputs.id_only
        env: {T: "${{ secrets.T }}"}
        run: read
      - name: Guard
        if: "!inputs.id_only"
        env: {ACTOR: "${{ github.triggering_actor }}"}
        run: python3 scripts/ci/rotation_storer_guard.py --store-repo a/b --what T
      - name: Mint
        if: "!inputs.id_only"
        env: {T: "${{ secrets.T }}"}
        run: mint
      - uses: actions/upload-artifact@x
        if: "!inputs.id_only"
        with: {name: sealed-secrets, path: p}
"""
        self.assertEqual(problems("x.yml", wf), [])


class Verdict(unittest.TestCase):
    def test_a_bot_is_refused(self):
        ok, msg = guard.verdict("quota-goblin-9008[bot]", "manaflow-ai/cmuxterm-hq", "X", None)
        self.assertFalse(ok)
        self.assertIn("Nothing was rotated", msg)

    def test_no_dispatcher_is_refused(self):
        self.assertFalse(guard.verdict("", "a/b", "X", None)[0])

    def test_a_person_below_admin_is_refused(self):
        for role in ("write", "maintain", "read", "triage", "none"):
            self.assertFalse(guard.verdict("someone", "a/b", "X", role)[0], role)

    def test_an_admin_passes(self):
        self.assertTrue(guard.verdict("someone", "a/b", "X", "admin")[0])

    def test_a_person_whose_role_github_will_not_say_passes_with_the_store_named(self):
        ok, msg = guard.verdict("someone", "other/repo", "X", None)
        self.assertTrue(ok)
        self.assertIn("sealed_secrets.py put", msg)


class Main(unittest.TestCase):
    def run_main(self, actor, argv, opener=None):
        env = {"ACTOR": actor, "GH_TOKEN": "t"}
        buf = io.StringIO()
        with mock.patch.dict(os.environ, env, clear=False), redirect_stdout(buf):
            if opener is not None:
                with mock.patch.object(guard.urllib.request, "urlopen", opener):
                    code = guard.main(argv)
            else:
                code = guard.main(argv)
        return code, buf.getvalue()

    def test_bot_refused_without_any_github_call(self):
        def boom(*a, **k):
            raise AssertionError("no GitHub call for a bot")
        code, out = self.run_main("x[bot]", ["--store-repo", "a/b", "--what", "X"], boom)
        self.assertEqual(code, 1)
        self.assertIn("::error::", out)

    def test_capture_target_resolves_its_store_repo(self):
        self.assertEqual(guard.store_repo_for("capture"), "manaflow-ai/cmuxterm-hq")
        self.assertEqual(guard.store_repo_for("journey"), "manaflow-ai/cmux")

    def test_role_read_from_github(self):
        class Resp(io.BytesIO):
            def __enter__(self):
                return self

            def __exit__(self, *a):
                return False

        def write_role(req, timeout):
            self.assertIn("/repos/a/b/collaborators/someone/permission", req.full_url)
            return Resp(b'{"permission": "write", "role_name": "write"}')

        code, _ = self.run_main("someone", ["--store-repo", "a/b", "--what", "X"], write_role)
        self.assertEqual(code, 1)

    def test_unreadable_role_falls_back_to_the_bot_check(self):
        def nope(req, timeout):
            raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, None)
        code, out = self.run_main("someone", ["--store-repo", "a/b", "--what", "X"], nope)
        self.assertEqual(code, 0)
        self.assertIn("did not say", out)


if __name__ == "__main__":
    unittest.main()
