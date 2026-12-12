#!/usr/bin/env python3
"""rivals-nightly.yml's "Run rivals.sh on the bench Mac" step when the cmux-ci controller refuses the step because no
registered worker carries its labels: the step itself fails and names the refusal in an error annotation, so the red
reads as an infrastructure failure, not one against the commit under test, instead of passing quietly and leaving
"Render the page" red with "returned no results.json".
Run: python3 -I scripts/perf-bench/tests/test_rivals_workflow_no_worker.py"""
import os, re, stat, subprocess, tempfile, unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", ".."))
WORKFLOW = os.path.join(ROOT, ".github", "workflows", "rivals-nightly.yml")
REFUSAL = "cmux-ci: 422 no registered worker can run this job (labels bench, measure)"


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
    def run_with_client(self, client_body: str):
        with tempfile.TemporaryDirectory() as tmp:
            client = os.path.join(tmp, "cmux-ci")
            with open(client, "w", encoding="utf-8") as f:
                f.write("#!/bin/bash\n" + client_body)
            os.chmod(client, os.stat(client).st_mode | stat.S_IEXEC)
            out = os.path.join(tmp, "out")
            open(out, "w").close()
            env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": tmp, "CMUX_CI_CLIENT": client,
                   "RUNNER_TEMP": tmp, "RUNNER_NAME": "test", "GITHUB_OUTPUT": out, "GITHUB_STEP_SUMMARY": out,
                   "GITHUB_SHA": "d4927703bba1" + "0" * 28, "APPS": "cmux", "SOAK": "1", "PENDING": "",
                   "AWS_ACCESS_KEY_ID": "x", "AWS_SECRET_ACCESS_KEY": "x", "CI_CACHE_R2_ENDPOINT": "http://127.0.0.1:9",
                   "CI_CACHE_R2_BUCKET": "b"}
            return subprocess.run(["bash", "-c", run_step_script()], env=env, capture_output=True, text=True, timeout=60)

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

    def test_a_no_worker_refusal_fails_the_step_with_an_infra_annotation(self):
        p = self.run_with_client(f'echo "{REFUSAL}" >&2; exit 1\n')
        self.assertNotEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertRegex(p.stdout, re.compile(r"^::error::cmux-ci infra error: no registered worker can run this job "
                                              r"\(labels bench, measure\)", re.M))

    def test_any_other_client_failure_keeps_the_old_path(self):
        p = self.run_with_client('echo "boom" >&2; exit 1\n')
        self.assertEqual(p.returncode, 0, p.stdout + p.stderr)
        self.assertNotIn("infra error", p.stdout)


if __name__ == "__main__":
    unittest.main()
