"""base_red_excuse judges a macOS leg that handed itself to the warm route by the fallback build of the same run
(warm_handoff_verdict), never by a base comparison and never by a blanket excuse. cmux#77993 at f823adcc (2026-12-13)
stopped red_not_excused six times on 'build / build aarch64-apple-darwin' in cmux-tui artifacts run 49171985375: job
151265153902's one error was the crowded-runner guard handing the leg to darwin-fallback-plan, whose
'build-darwin-fallback / build aarch64-apple-darwin' (job 151268087345) built it green in the same run. The base ran on
an uncrowded host, so no base verdict could ever match it. The log lines are job 151265153902's own."""
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import base_red_excuse as bre  # noqa: E402

REPO = "manaflow-ai/cmux"
RUN = 49171985375
NAME = "build / build aarch64-apple-darwin"
FALLBACK = "build-darwin-fallback / build aarch64-apple-darwin"
STEP = "Hand a crowded owned macOS leg to the warm route"
# The echoed script line names the fallback too: only the ##[error] lines count (error-quoted-from-an-echoed-script).
LOG = "\n".join([
    "2026-12-13T22:29:42.0323427Z \x1b[36;1m  echo \"::error title=crowded owned host, macOS leg sent to the warm "
    "route::$verdict, before its restores; darwin-fallback-plan rebuilds aarch64-apple-darwin on the warm route in "
    "this run (vars.CMUX_TUI_DARWIN_CROWDED_LOAD, 0 turns this off).\"\x1b[0m",
    "2026-12-13T22:29:42.2478622Z crowded: load 145.6 on 96 cores (1.52 per core, threshold 0.5)",
    "2026-12-13T22:29:42.2485484Z ##[error]crowded: load 145.6 on 96 cores (1.52 per core, threshold 0.5), before its "
    "restores; darwin-fallback-plan rebuilds aarch64-apple-darwin on the warm route in this run "
    "(vars.CMUX_TUI_DARWIN_CROWDED_LOAD, 0 turns this off).",
    "2026-12-13T22:29:42.2492799Z ##[error]Process completed with exit code 1.",
])
COLD_LOG = "\n".join([
    "2026-12-13T10:00:00.0000000Z ##[error]no kept warm tree and no R2 cargo entry on this owned runner; a cold build "
    "here ran 57 min (run 48157395094). darwin-fallback-plan rebuilds aarch64-apple-darwin on the warm route in this "
    "run (RFD 0021).",
    "2026-12-13T10:00:00.0000001Z ##[error]Process completed with exit code 1.",
])


def job(steps=((STEP, "failure"),)):
    return {"id": 151265153902, "run_id": RUN, "run_attempt": 1, "name": NAME, "conclusion": "failure",
            "steps": [{"name": "Set up job", "conclusion": "success"}]
            + [{"name": name, "conclusion": conclusion} for name, conclusion in steps]}


class Jobs:
    def __init__(self, jobs):
        self.jobs, self.reads = jobs, []

    def json(self, path, paginate=False):
        self.reads.append(path)
        page = {"jobs": self.jobs}
        return [page] if paginate else page


def fallback(status="completed", conclusion="success", attempt=1, name=FALLBACK):
    return {"id": 151268087345, "run_id": RUN, "run_attempt": attempt, "name": name, "status": status,
            "conclusion": conclusion}


def verdict(jobs, head=None, log=LOG):
    head = head or job()
    target = bre.warm_handoff_target(head, log)
    if target is None:
        return None
    return bre.warm_handoff_verdict(REPO, NAME, head, target, Jobs(jobs))


class WarmHandoffTarget(unittest.TestCase):
    def test_reads_the_77993_crowded_handoff(self):
        self.assertEqual(bre.warm_handoff_target(job(), LOG), "aarch64-apple-darwin")

    def test_reads_the_cold_handoff(self):
        cold = job(steps=(("Hand a cold owned macOS leg to the warm route", "failure"),))
        self.assertEqual(bre.warm_handoff_target(cold, COLD_LOG), "aarch64-apple-darwin")

    def test_an_echoed_script_line_alone_is_no_handoff(self):
        self.assertIsNone(bre.warm_handoff_target(job(), LOG.splitlines()[0]))

    def test_another_error_beside_the_handoff_is_no_handoff(self):
        log = LOG + "\n2026-12-13T22:29:43.0000000Z ##[error]error[E0425]: cannot find value `x` in this scope"
        self.assertIsNone(bre.warm_handoff_target(job(), log))

    def test_another_failed_step_is_no_handoff(self):
        self.assertIsNone(bre.warm_handoff_target(job(steps=((STEP, "failure"), ("Build", "failure"))), LOG))

    def test_a_job_of_another_target_is_no_handoff(self):
        other = dict(job(), name="build / build x86_64-apple-darwin")
        self.assertIsNone(bre.warm_handoff_target(other, LOG))


class WarmHandoffVerdict(unittest.TestCase):
    def test_a_green_fallback_in_the_same_run_is_the_verdict(self):
        said = verdict([job(), fallback()])
        self.assertTrue(said.startswith(f"excused '{NAME}': "), said)
        self.assertIn(FALLBACK, said)
        self.assertIn(str(RUN), said)

    def test_a_red_fallback_stays_red(self):
        with self.assertRaises(bre.Refused) as caught:
            verdict([job(), fallback(conclusion="failure")])
        self.assertIn("failure", str(caught.exception))

    def test_a_running_fallback_is_no_verdict_yet(self):
        with self.assertRaises(bre.Refused):
            verdict([job(), fallback(status="in_progress", conclusion=None)])

    def test_a_skipped_fallback_built_nothing(self):
        with self.assertRaises(bre.Refused):
            verdict([job(), fallback(conclusion="skipped")])

    def test_no_fallback_job_is_refused(self):
        with self.assertRaises(bre.Refused):
            verdict([job(), fallback(name="build-darwin-fallback / build x86_64-apple-darwin")])

    def test_the_newest_attempt_of_the_fallback_answers(self):
        with self.assertRaises(bre.Refused):
            verdict([job(), fallback(), fallback(attempt=2, conclusion="failure")])

    def test_read_head_judges_it_before_any_base_read(self):
        source = Path(bre.__file__).read_text()
        body = source[source.index("def read_head("):source.index("    view = failed_view(job, head_log")]
        self.assertIn("warm_handoff_verdict(repo, name, job, target, github)", body)


if __name__ == "__main__":
    unittest.main()
