#!/usr/bin/env python3
"""rivals-nightly.yml: when it starts, and its "Run rivals.sh on the bench Mac" step when the cmux-ci controller refuses
the step because no live worker carries its labels. The refusal is named in a warning and the run ends with no verdict:
`refused=true` skips the page and the upload, so nothing is recorded as measured.
Run: python3 -I scripts/perf-bench/tests/test_rivals_workflow_no_worker.py"""
import os, re, stat, subprocess, tempfile, unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "rivals-nightly.yml")
REFUSALS = ("cmux-ci: controller HTTP 422: no registered worker can run this job (labels bench, measure), so it would never run",
            "cmux-ci: controller unavailable, no verdict (infra): 16 tries over 592 s, last: HTTPError: HTTP Error 503: "
            "Service Unavailable (no live runner can take this step (labels bench, measure): 1 carrier(s) gone)")


def run_step_script() -> str:
    """The bash body of the "Run rivals.sh on the bench Mac" step."""
    lines = open(WORKFLOW, encoding="utf-8").read().splitlines()
    start = next(i for i, line in enumerate(lines) if line.strip() == "- name: Run rivals.sh on the bench Mac")
    run = next(i for i in range(start, len(lines)) if lines[i].strip() == "run: |")
    indent = len(lines[run + 1]) - len(lines[run + 1].lstrip())
    body = []
    for line in lines[run + 1:]:
        if line.strip() and len(line) - len(line.lstrip()) < indent:
            break
        body.append(line[indent:])
    return "\n".join(body) + "\n"


class NoWorker(unittest.TestCase):
    def run_with_client(self, client_body: str, pending: str = ""):
        with tempfile.TemporaryDirectory() as tmp:
            client = os.path.join(tmp, "cmux-ci")
            with open(client, "w", encoding="utf-8") as f:
                f.write("#!/bin/bash\n" + client_body)
            os.chmod(client, os.stat(client).st_mode | stat.S_IEXEC)
            # R2 PUTs (put_pending) answer 200 and log their upload, so a test reads what the pending file became.
            bin_dir = os.path.join(tmp, "bin")
            os.mkdir(bin_dir)
            curl = os.path.join(bin_dir, "curl")
            with open(curl, "w", encoding="utf-8") as f:
                f.write('#!/bin/bash\ncat >/dev/null\nwhile [ $# -gt 0 ]; do [ "$1" = --upload-file ] && '
                        'cat "$2" >> "$RUNNER_TEMP/puts"; shift; done\nprintf 200\n')
            os.chmod(curl, 0o755)
            out = os.path.join(tmp, "out")
            open(out, "w").close()
            env = {"PATH": bin_dir + os.pathsep + os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp,
                   "CMUX_CI_CLIENT": client,
                   "RUNNER_TEMP": tmp, "RUNNER_NAME": "test", "GITHUB_OUTPUT": out, "GITHUB_STEP_SUMMARY": out,
                   "GITHUB_SHA": "d4927703bba1" + "0" * 28, "APPS": "cmux", "SOAK": "1", "PENDING": pending,
                   "AWS_ACCESS_KEY_ID": "x", "AWS_SECRET_ACCESS_KEY": "x", "CI_CACHE_R2_ENDPOINT": "http://127.0.0.1:9",
                   "CI_CACHE_R2_BUCKET": "b"}
            p = subprocess.run(["bash", "-c", run_step_script()], env=env, capture_output=True, text=True, timeout=60)
            puts_path = os.path.join(tmp, "puts")
            p.puts = open(puts_path, encoding="utf-8").read() if os.path.exists(puts_path) else ""
            p.outputs = open(out, encoding="utf-8").read()
            return p

    # Run 49053571424: the re-attach wait answered 404 from the controller's GitHub route (it reads only the caller's
    # own run's steps) while the earlier run's step was still queued; the step cleared the pending file and the run
    # went red with "returned no results.json".
    REATTACH_404 = ('if [ "$1" = wait ]; then echo "cmux-ci: controller HTTP 404: no such step for this run" >&2; exit 1; fi\n'
                    'if [ "$1" = status ]; then echo \'{"id": "%s", "state": "%s"}\'; exit 0; fi\n'
                    'exit 1\n')
    STEP = "2bb7c5d0382e99e38b97a39a"

    def test_a_reattach_404_on_a_queued_step_keeps_the_pending_step(self):
        for state in ("queued", "running"):
            with self.subTest(state=state):
                p = self.run_with_client(self.REATTACH_404 % (self.STEP, state), pending=self.STEP)
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                self.assertIn("queued=true", p.outputs)
                self.assertIn(f'"step": "{self.STEP}"', p.puts)
                self.assertNotIn("{}", p.puts)

    def test_a_reattach_404_on_a_gone_step_still_clears_the_pending_file(self):
        p = self.run_with_client('echo "cmux-ci: controller HTTP 404: no such step for this run" >&2; exit 1\n',
                                 pending=self.STEP)
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertNotIn("queued=true", p.outputs)
        self.assertIn("{}", p.puts)

    def test_new_measurement_has_a_bench_fallback_deadline(self):
        p = self.run_with_client('printf "%s\\n" "$@"\n')
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        args = p.stdout.splitlines()
        self.assertEqual(args[0], "run")
        for flag in ("--measurement", "--detach", "--report-check"):
            self.assertIn(flag, args)
        for flag, value in (("--class", "exclusive"), ("--label", "bench"), ("--deadline", "10m")):
            self.assertIn(flag, args)
            self.assertEqual(args[args.index(flag) + 1], value)

    def test_a_no_worker_refusal_ends_with_no_verdict_and_says_so(self):
        for refusal in REFUSALS:
            with self.subTest(refusal=refusal[:40]):
                p = self.run_with_client(f'echo "{refusal}" >&2; exit 69\n')
                self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
                self.assertRegex(p.stdout, re.compile(r"^::warning::rivals not measured: no (registered worker can run "
                                                      r"this job|live runner can take this step) \(labels bench, measure\)", re.M))
                self.assertIn("refused=true", p.outputs)
                self.assertIn("Not measured, no verdict", p.outputs)
                self.assertEqual(p.puts, "", "a refused start must leave the pending file alone")

    def test_a_refused_start_reaches_neither_the_page_nor_the_upload(self):
        text = open(WORKFLOW, encoding="utf-8").read()
        for name in ("Render the page", "Upload to R2"):
            condition = text.split(f"- name: {name}\n", 1)[1].split("\n", 1)[0]
            self.assertIn("steps.run.outputs.refused != 'true'", condition, name)

    def test_any_other_client_failure_keeps_the_old_path(self):
        p = self.run_with_client('echo "boom" >&2; exit 1\n')
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertNotIn("refused=true", p.outputs)


class Trigger(unittest.TestCase):
    def test_only_a_push_to_its_own_file_starts_it(self):
        text = open(WORKFLOW, encoding="utf-8").read()
        on = text.split("\non:\n", 1)[1].split("\npermissions:", 1)[0]
        self.assertEqual(re.findall(r"^  ([a-z_]+):", on, re.M), ["push", "workflow_dispatch"])
        self.assertIn("    paths: [.github/workflows/rivals-nightly.yml]\n", on)


if __name__ == "__main__":
    unittest.main()
