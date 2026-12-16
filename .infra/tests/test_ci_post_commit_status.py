"""scripts/ci/post_commit_status.py and its callers: a commit status post that GitHub refuses for the App's rate
limit waits for the reset within a bound, and past it turns no job red unless the status it carries is a red.

cmux run 48441054371 (2026-12-10 01:20Z, feat-cmux-next d11cdd48): every web bundle built, and the report job's
`gh api -X POST .../statuses/$SHA` got "API rate limit exceeded for installation ID 175618676" and exited 1, so
feat-cmux-next read a base red for a success post that never went out. NOW blamed the merged PR (#78717)."""
from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind (Local Network prompt): tools/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parent.parent
HELPER = ROOT / "scripts/ci/post_commit_status.py"
MATRIX_STATUS = ROOT / "scripts/ci/web-bundle-matrix-status.sh"
SHA = "a" * 40
RATE_BODY = b'{"message":"API rate limit exceeded for installation ID 175618676."}'


class FakeGitHub:
    """Answers POST /repos/o/r/statuses/<sha> from a list of (status, headers, body), the last one repeating."""

    def __init__(self, answers):
        self.answers, self.calls = list(answers), []
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):  # noqa: N802
                n = int(self.headers.get("Content-Length") or 0)
                fake.calls.append((self.path, json.loads(self.rfile.read(n) or b"{}"), self.headers.get("Authorization")))
                status, headers, body = fake.answers[min(len(fake.calls) - 1, len(fake.answers) - 1)]
                self.send_response(status)
                for k, v in headers.items():
                    self.send_header(k, v)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *a):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def rate_limited(reset_in: int = 3600):
    return (403, {"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(int(time.time()) + reset_in)}, RATE_BODY)


def env_for(api: str, tmp: str, **extra: str) -> dict[str, str]:
    env = {k: v for k, v in os.environ.items()
           if k not in ("GH_HTTP_DEADLINE_S", "GH_HTTP_DEADLINE_AT", "JOB_END_EPOCH", "GITHUB_ENV")}
    env.update({"GITHUB_API_URL": api, "GH_TOKEN": "t0ken", "GITHUB_REPOSITORY": "o/r",
                "GITHUB_STEP_SUMMARY": str(Path(tmp) / "summary.md"), "POST_STATUS_BUDGET_S": "0"})
    env.update(extra)
    return env


class MatrixStatusPost(unittest.TestCase):
    def run_status(self, answers, result: str, **extra: str):
        fake = FakeGitHub(answers)
        self.addCleanup(fake.close)
        with tempfile.TemporaryDirectory() as tmp:
            env = env_for(fake.url, tmp, SHA=SHA, RESULT=result, JOB="j", FILE="f.ts", LINE="3",
                          RUN_URL="https://example.invalid/run/1", **extra)
            done = subprocess.run(["bash", "-e", str(MATRIX_STATUS)], env=env, capture_output=True, text=True,
                                  timeout=60, cwd=ROOT)
        return done, fake.calls

    def test_a_rate_limited_success_post_warns_and_turns_nothing_red(self) -> None:
        done, calls = self.run_status([rate_limited()], "success")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("::warning", done.stdout + done.stderr)
        self.assertRegex(done.stdout + done.stderr, r"rate-limited until \d\d:\d\dZ")
        self.assertEqual(len(calls), 1)

    def test_a_rate_limited_failure_post_stays_red(self) -> None:
        # A posted `failure` is the train's only refusal (request-nightly-next.sh web_matrix_green): one that never
        # goes out lets the red commit through, so the job stays red, named.
        done, _ = self.run_status([rate_limited()], "failure")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertIn("::error", done.stdout + done.stderr)

    def test_a_limit_that_ends_inside_the_bound_posts(self) -> None:
        done, calls = self.run_status([(403, {"retry-after": "1"}, RATE_BODY), (201, {}, b"{}")], "success",
                                      POST_STATUS_BUDGET_S="30")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(len(calls), 2)
        path, body, auth = calls[-1]
        self.assertEqual(path, f"/repos/o/r/statuses/{SHA}")
        self.assertEqual((body["state"], body["context"]), ("success", "cmux-next/web-bundle-matrix"))
        self.assertEqual(auth, "Bearer t0ken")
        self.assertNotIn("::warning", done.stdout + done.stderr)

    def test_a_permission_refusal_stays_red_even_for_success(self) -> None:
        done, calls = self.run_status([(403, {}, b'{"message":"Resource not accessible by integration"}')], "success",
                                      POST_STATUS_BUDGET_S="30")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(len(calls), 1)

    def test_the_failure_description_names_the_red(self) -> None:
        done, calls = self.run_status([(201, {}, b"{}")], "failure")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(calls[0][1]["description"], "red in j: f.ts:3")


RAW_POST = re.compile(r"gh api\b[^\n]*?repos/[^\s\"']*/statuses/\$")


def workflow_steps(text: str):
    """(job, step name, step text) for each `- name:` step of a workflow."""
    job, starts, lines = "", [], text.splitlines()
    for i, line in enumerate(lines):
        if re.match(r"^  [A-Za-z0-9_-]+:\s*$", line):
            starts.append((i, "job", line.strip(" :")))
        elif re.match(r"^      - (name|uses|run):", line):
            starts.append((i, "step", line.split(":", 1)[1].strip()))
    for k, (i, kind, name) in enumerate(starts):
        if kind == "job":
            job = name
            continue
        end = starts[k + 1][0] if k + 1 < len(starts) else len(lines)
        yield job, name, "\n".join(lines[i:end])


class EveryStatusPostSurvivesTheRateLimit(unittest.TestCase):
    """The class: a step that posts a commit status with one raw `gh api` call fails its job when the shared App
    budget is spent. scripts/ci shell posts go through post_commit_status.py; a workflow step that posts raw either
    blocks nothing (continue-on-error) or carries its own rate-limit wait (named below, with where it waits)."""

    OWN_WAIT = {
        # Tries the App token, the CI pool's and GITHUB_TOKEN, and waits for the soonest x-ratelimit-reset within
        # POST_WAIT_SECONDS; a missing fast-gates verdict must stay red so a rerun posts it.
        ("cmux-next-fast-gates.yml", "Post the cmux-next/fast-gates status"),
    }

    def test_no_shell_script_posts_a_status_raw(self) -> None:
        raw = [p.name for p in sorted((ROOT / "scripts/ci").glob("*.sh")) if RAW_POST.search(p.read_text(encoding="utf-8"))]
        self.assertEqual(raw, [], "post commit statuses through scripts/ci/post_commit_status.py")

    def test_the_matrix_status_goes_through_the_helper(self) -> None:
        text = MATRIX_STATUS.read_text(encoding="utf-8")
        self.assertIn("post_commit_status.py", text)
        self.assertTrue(HELPER.is_file())

    def test_no_red_making_workflow_step_posts_a_status_raw(self) -> None:
        bare = []
        for wf in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for job, name, body in workflow_steps(wf.read_text(encoding="utf-8")):
                if not RAW_POST.search(body) or re.search(r"^\s+continue-on-error:\s*true\b", body, re.M):
                    continue
                if (wf.name, name) in self.OWN_WAIT:
                    continue
                bare.append(f"{wf.name} {job}: {name}")
        self.assertEqual(bare, [], "a raw status post in a red-making step: use post_commit_status.py, or "
                                   "continue-on-error when the status blocks nothing")


if __name__ == "__main__":
    unittest.main()
