#!/usr/bin/env python3
"""The nightly signer's scripts move through the run's own artifact store, by digest (RFD 0265 row 4).

The pack (scripts-ci.tar, about 63 MB) went from its producer jobs to the signing jobs as a GitHub artifact
(nightly-signer-scripts-<sha>-<job>), which tests/test_ci_upload_artifact_retention.py refuses: a large kind that
is not on its allowlist. RFD 0265 puts that handoff on the native store: the producer puts the bytes with the
controller's /github/ci "put-url" op (RFD 0253), admitted by the run's own GitHub Actions OIDC token, and the
signing job reads them back with "get-url", which answers only this run's own upload. The digest the producer
recorded is the key: the store refuses other bytes on the put, the fetch re-hashes what it read and keeps
nothing else, and the existing admit step checks it again. No new secret, no GitHub artifact.

These checks run the steps' own scripts from nightly.yml (the put's scripts/nightly/signer-scripts-put.py) against a
fake route and store.
"""

from __future__ import annotations

import hashlib
import http.server
import json
import os
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
PRODUCERS = ("find-nightly-next-recovery", "prepare-live-code-variant")
CONSUMERS = {"recover-nightly-next-notarization": "find-nightly-next-recovery",
             "sign-live-code-variant": "prepare-live-code-variant"}
PUT_STEP = "Put the signer's scripts in this run's artifact store"
FETCH_STEP = "Fetch the signer's scripts from this run's artifact store by digest"
ADMIT_STEP = "Admit this run's signing scripts by their digest (no checkout, no git token)"


def jobs() -> dict:
    return (yaml.safe_load(WORKFLOW.read_text()) or {})["jobs"]


def step(job: dict, name: str) -> dict | None:
    return next((s for s in job.get("steps") or [] if s.get("name") == name), None)


def step_names(job: dict) -> list[str]:
    return [s.get("name", "") for s in job.get("steps") or []]


class Store:
    """A fake /github/ci route, OIDC issuer and object store: one run's uploads, keyed by sha256."""

    def __init__(self) -> None:
        self.objects: dict[str, bytes] = {}
        self.records: dict[str, int] = {}
        self.calls: list[dict] = []
        self.serve_bytes: bytes | None = None  # bytes the store answers instead of the upload (a swap)
        self.answer_size: int | None = None
        store = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *args) -> None:
                pass

            def reply(self, code: int, body: bytes, kind: str = "application/json") -> None:
                self.send_response(code)
                self.send_header("Content-Type", kind)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                if self.path.startswith("/oidc"):
                    assert self.headers["Authorization"] == "bearer request-token", self.headers["Authorization"]
                    assert "audience=cmux-fleet-client" in self.path, self.path
                    return self.reply(200, json.dumps({"value": "run-oidc"}).encode())
                if self.path.startswith("/store/"):
                    key = self.path.removeprefix("/store/")
                    body = store.serve_bytes if store.serve_bytes is not None else store.objects.get(key)
                    return self.reply(200, body, "application/octet-stream") if body is not None else self.reply(404, b"")
                self.reply(404, b"")

            def do_PUT(self) -> None:
                key = self.path.removeprefix("/store/")
                body = self.rfile.read(int(self.headers["Content-Length"]))
                if hashlib.sha256(body).hexdigest() != key.removeprefix("sha256:"):
                    return self.reply(400, b"checksum")
                store.objects[key] = body
                self.reply(200, b"")

            def do_POST(self) -> None:
                if self.headers.get("Authorization") != "Bearer run-oidc":
                    return self.reply(401, b"token")
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                store.calls.append(body)
                base = f"http://127.0.0.1:{self.server.server_port}/store/{body.get('key')}"
                if body.get("op") == "put-url":
                    store.records[body["key"]] = body["size"]
                    return self.reply(200, json.dumps({"key": body["key"], "url": base,
                                                       "headers": {"x-amz-checksum-sha256": "x"}}).encode())
                if body.get("op") == "get-url":
                    if body["key"] not in store.records:
                        return self.reply(404, b"no such upload for this run")
                    size = store.answer_size if store.answer_size is not None else store.records[body["key"]]
                    return self.reply(200, json.dumps({"key": body["key"], "url": base, "size": size}).encode())
                self.reply(400, b"op")

        self.server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.base = f"http://127.0.0.1:{self.server.server_port}"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class SignerScriptsByDigestTest(unittest.TestCase):
    def setUp(self) -> None:
        self.jobs = jobs()

    def test_no_github_artifact_carries_the_signer_scripts(self) -> None:
        for name in (*PRODUCERS, *CONSUMERS):
            for s in self.jobs[name].get("steps") or []:
                uses, with_ = str(s.get("uses", "")), s.get("with") or {}
                if "upload-artifact" in uses or "download-artifact" in uses:
                    self.assertNotIn("signer-scripts", str(with_.get("name", "")),
                                     f"{name}: the signer's scripts still go through a GitHub artifact")

    def test_producers_put_the_pack_with_the_runs_token(self) -> None:
        for name in PRODUCERS:
            job = self.jobs[name]
            names = step_names(job)
            self.assertIn(PUT_STEP, names, f"{name}: no put of the pack")
            self.assertLess(names.index("Pack the signer's scripts and license source facts"), names.index(PUT_STEP))
            self.assertEqual((job.get("permissions") or {}).get("id-token"), "write", f"{name}: no id-token: write")
            self.assertEqual(job["outputs"]["scripts_sha256"], "${{ steps.scripts-pack.outputs.sha256 }}")

    def test_consumers_fetch_by_the_producers_digest_before_the_admit(self) -> None:
        for name, producer in CONSUMERS.items():
            job = self.jobs[name]
            names = step_names(job)
            self.assertIn(FETCH_STEP, names, f"{name}: no fetch by digest")
            self.assertLess(names.index(FETCH_STEP), names.index(ADMIT_STEP))
            fetch = step(job, FETCH_STEP)
            self.assertEqual(fetch["env"]["WANT_SHA256"], f"${{{{ needs.{producer}.outputs.scripts_sha256 }}}}")
            self.assertEqual((job.get("permissions") or {}).get("id-token"), "write", f"{name}: no id-token: write")

    def test_the_pack_is_this_runs_own_bytes(self) -> None:
        # The route refuses a digest another run uploaded ("pack this run's own"): two nightlies of one commit
        # would pack the same bytes, so the pack carries its run.
        pack = step(self.jobs[PRODUCERS[0]], "Pack the signer's scripts and license source facts")
        self.assertIn(".signer/pack-run", pack["run"])
        self.assertIn("GITHUB_RUN_ID", pack["run"])

    def run_step(self, script: str, env: dict) -> subprocess.CompletedProcess:
        # The step runs in the job's checkout: the put calls scripts/nightly/signer-scripts-put.py from there.
        return subprocess.run(["bash", "-c", script], env={**os.environ, **env}, capture_output=True, text=True,
                              timeout=60, cwd=ROOT)

    def round_trip_env(self, store: Store, tmp: Path, digest: str) -> dict:
        return {"RUNNER_TEMP": str(tmp), "ACTIONS_ID_TOKEN_REQUEST_URL": store.base + "/oidc?api-version=2.0",
                "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "request-token", "CMUX_CI_PUBLIC_URL": store.base + "/github/ci",
                "SHA256": digest, "WANT_SHA256": digest}

    def test_put_then_fetch_round_trips_the_exact_bytes(self) -> None:
        put = step(self.jobs[PRODUCERS[0]], PUT_STEP)["run"]
        fetch = step(self.jobs["recover-nightly-next-notarization"], FETCH_STEP)["run"]
        store = Store()
        self.addCleanup(store.close)
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            (tmp / "signer-kit").mkdir()
            data = os.urandom(300_000)
            (tmp / "signer-kit/scripts-ci.tar").write_bytes(data)
            digest = hashlib.sha256(data).hexdigest()
            env = self.round_trip_env(store, tmp, digest)
            done = self.run_step(put, env)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual(store.objects["sha256:" + digest], data)
            self.assertNotIn(store.base + "/store", done.stdout + done.stderr, "the signed URL is printed")
            done = self.run_step(fetch, env)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            self.assertEqual((tmp / "nightly-scripts/scripts-ci.tar").read_bytes(), data)
            self.assertEqual([c["op"] for c in store.calls], ["put-url", "get-url"])

    def test_put_refuses_a_pack_that_is_not_its_recorded_digest(self) -> None:
        put = step(self.jobs[PRODUCERS[0]], PUT_STEP)["run"]
        store = Store()
        self.addCleanup(store.close)
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            (tmp / "signer-kit").mkdir()
            (tmp / "signer-kit/scripts-ci.tar").write_bytes(b"changed after the pack")
            done = self.run_step(put, self.round_trip_env(store, tmp, "0" * 64))
            self.assertNotEqual(done.returncode, 0)
            self.assertEqual(store.calls, [], "asked to upload bytes that are not the recorded digest")

    def test_fetch_keeps_nothing_the_store_swapped_or_grew(self) -> None:
        put = step(self.jobs[PRODUCERS[0]], PUT_STEP)["run"]
        fetch = step(self.jobs["sign-live-code-variant"], FETCH_STEP)["run"]
        for case in ("swapped", "longer than put"):
            with self.subTest(case), tempfile.TemporaryDirectory() as d:
                store = Store()
                self.addCleanup(store.close)
                tmp = Path(d)
                (tmp / "signer-kit").mkdir()
                data = os.urandom(4096)
                (tmp / "signer-kit/scripts-ci.tar").write_bytes(data)
                digest = hashlib.sha256(data).hexdigest()
                env = self.round_trip_env(store, tmp, digest)
                self.assertEqual(self.run_step(put, env).returncode, 0)
                store.serve_bytes = os.urandom(4096) if case == "swapped" else data + b"x"
                done = self.run_step(fetch, env)
                self.assertNotEqual(done.returncode, 0, case)
                self.assertFalse((tmp / "nightly-scripts/scripts-ci.tar").exists(), f"{case}: kept unchecked bytes")

    def test_fetch_refuses_a_size_past_the_store_bound(self) -> None:
        fetch = step(self.jobs["recover-nightly-next-notarization"], FETCH_STEP)["run"]
        store = Store()
        self.addCleanup(store.close)
        with tempfile.TemporaryDirectory() as d:
            tmp = Path(d)
            digest = "a" * 64
            store.records["sha256:" + digest] = 1
            store.answer_size = (512 << 20) + 1
            done = self.run_step(fetch, self.round_trip_env(store, tmp, digest))
            self.assertNotEqual(done.returncode, 0)
            self.assertFalse((tmp / "nightly-scripts/scripts-ci.tar").exists())

    def test_fetch_without_a_recorded_digest_leaves_the_admit_its_mirror(self) -> None:
        # A producer that packed nothing (SIGNER_PACK=skip) records no digest; the admit then reads the host's
        # verified git mirror, as before.
        # A step's own env is not in its `if`, so the condition names the producer's output.
        for name, producer in CONSUMERS.items():
            fetch = step(self.jobs[name], FETCH_STEP)
            self.assertEqual(fetch.get("if"), f"needs.{producer}.outputs.scripts_sha256 != ''")


if __name__ == "__main__":
    unittest.main()
