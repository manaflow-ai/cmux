"""scripts/ci/test_reds.py runner_hook_infra: a job its container hook could not place (the controller refused the
lease, no machine took it, the worker went silent mid-step) is the infrastructure's red, re-run, never the change's.
The two logs are excerpts of 2026-12-10 jobs that were stopped as their own red on exactly these lines."""
import importlib.util
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("test_reds", ROOT / "scripts/ci/test_reds.py")
reds = importlib.util.module_from_spec(spec)
spec.loader.exec_module(reds)

HOOK = "/opt/runner-slots/bin/runner-hook.sh"
LEASE_503 = f"""2026-12-10T00:16:29.0719593Z ##[group]Run '{HOOK}'
2026-12-10T00:16:29.3834979Z cmux runner-hook: the job's container image "ubuntu:24.04" is not started: its steps run on a pool machine as they are
2026-12-10T00:21:45.0636945Z ##[error]cmux runner-hook: the controller refused the job's lease: controller answered 503: ci-step source not ready: the controller is preparing the repository at 28a949eecf2b (waiting for the repository cache, 7m6s so far)
2026-12-10T00:21:45.0695992Z ##[error]Process completed with exit code 1.
2026-12-10T00:21:45.0936263Z ##[error]Executing the custom container implementation failed. Please contact your self hosted runner administrator.
"""
NO_MACHINE = f"""2026-12-10T00:57:29.9207258Z ##[group]Run '{HOOK}'
2026-12-10T00:57:33.2709626Z cmux runner-hook: asked the controller for a machine (job 26c6708d5347dbedbcd8aca5)
2026-12-10T00:58:34.4699427Z cmux runner-hook: waiting for a machine: job 26c6708d5347dbedbcd8aca5 is queued (61 s)
2026-12-10T00:58:35.9404029Z ##[error]cmux runner-hook: no machine took the job within 60 s; the lease request 26c6708d5347dbedbcd8aca5 is cancelled and the job is re-run as infra
2026-12-10T00:58:35.9430873Z ##[error]Process completed with exit code 1.
2026-12-10T00:58:36.0516849Z ##[group]Run python3 tools/agent-guards/test_gate_export_holds_embeds.py
2026-12-10T00:58:36.1234429Z ##[error]cmux runner-hook: the runner sent no session state: prepare_job did not finish, so there is no machine to run this step on
"""
WORKER_LOST = f"""2026-12-10T00:40:00.0000000Z ##[group]Run python3 tools/agent-guards/test_polling_guard.py
2026-12-10T00:50:00.0000000Z ##[error]cmux runner-hook: worker lost: the pool machine stopped answering mid-step (silent for 52 s). The step's result is unknown, the job fails, and its lease is released.
"""
FAILED = {"conclusion": "failure", "steps": [{"name": "Initialize containers", "conclusion": "failure"}]}


class RunnerHookInfra(unittest.TestCase):
    def test_a_refused_lease_is_infra(self):
        why = reds.lost_runner(FAILED, (), LEASE_503)
        self.assertIsNotNone(why)
        self.assertIn("refused the job's lease", why)

    def test_no_machine_in_time_is_infra(self):
        self.assertIn("no machine took the job", reds.lost_runner(FAILED, (), NO_MACHINE) or "")

    def test_a_worker_lost_mid_step_is_infra_even_with_a_failed_step(self):
        job = {"conclusion": "failure", "steps": [{"name": "Run polling guard", "conclusion": "failure"}]}
        self.assertIn("worker lost", reds.lost_runner(job, (), WORKER_LOST) or "")

    def test_a_test_quoting_the_words_keeps_its_verdict(self):
        job = {"conclusion": "failure", "steps": [{"name": "tests", "conclusion": "failure"}]}
        quoted = ("2026-12-10T00:00:00.0000000Z AssertionError: '##[error]cmux runner-hook: no machine took the job "
                  "within 60 s' != ''\n2026-12-10T00:00:01.0000000Z ##[error]Process completed with exit code 1.\n")
        self.assertIsNone(reds.lost_runner(job, (), quoted))

    def test_a_passed_job_is_never_infra(self):
        self.assertIsNone(reds.lost_runner({"conclusion": "success", "steps": []}, (), LEASE_503))

    def test_another_hook_line_keeps_its_verdict(self):
        job = {"conclusion": "failure", "steps": [{"name": "tests", "conclusion": "failure"}]}
        said = "2026-12-10T00:00:00.0000000Z ##[error]cmux runner-hook: the step exited 1\n"
        self.assertIsNone(reds.lost_runner(job, (), said))


if __name__ == "__main__":
    unittest.main()
