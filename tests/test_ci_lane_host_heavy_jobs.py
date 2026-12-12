"""The cmux-tui build jobs that timed out on agent-host runners ask for a pool VM (docs/ci/cmux-next-workflow-notes/
2026-11-29-lane-host-heavy.md): bare `cmux-fleet-linux-x64` also starts on fs-agent-lane lhr runners, which starve a long build
to its timeout. A job that runs docker asks for one too: an lhr runner is a container with no docker (2026-11-29
backend.yml deploy-development, "Unable to locate executable file: docker", runs 46261470087, 46264312851, 46270327448).

`cmux-lane-host-linux` itself runs small 4 GiB spare-capacity containers on agent lane VMs (~6 jobs/min, no Docker, no
heavy builds). On 2026-12-12, cmux#79859 routed ci-infra-overlay.yml's high-frequency fetch-public (~35/min) to it
(queuing 3,074 jobs, median 47 min, oldest 151 min), and cmux#76066 routed 19 GiB Rust acpmux builds to it. So
`cmux-lane-host-linux` is locked to a shrink-only allowlist of lightweight Python/git/API jobs (timeout <= 15 min, no
cargo/docker/swift/xcodebuild steps).
"""
from __future__ import annotations

import functools
import re
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

GUARD = "[deterministic guard]"
WORKFLOWS = ROOT / ".github" / "workflows"
HEAVY = {"cloud-journey-pr.yml": ("journey", "seed"), "cloudflare-relay.yml": ("cloudflare-relay",),
         "migrate-journey-pr.yml": ("migrate",)}
POOL_ASK = """fromJSON('["cmux-linux","cmux-has-netem"]')"""  # the GCP pair runs no VMs (test_ci_netem_route_owned.py)
BARE = re.compile(r"'cmux-fleet-linux-x64' }}|^cmux-fleet-linux-x64$")
DOCKER_RUN = re.compile(r"(^|[\s;&|(])docker\s+(build|run|buildx|compose|push|pull|login|load|image)")
HEAVY_STEP_RUN = re.compile(
    r"(^|[\s;&|(])(?:cargo\s+(?:build|test|check|clippy|nextest|run)|"
    r"docker\s+(?:build|run|buildx|compose|push|pull|login|load|image)|"
    r"swift\s+(?:build|test)|xcodebuild\b)"
)
HEAVY_USES = ("docker/", "./.github/actions/setup-cmux-tui-rust")

LANE_HOST_LABEL = "cmux-lane-host-linux"
LANE_HOST_MAX_TIMEOUT_MINUTES = 15

# Shrink-only allowlist of lightweight Python/git/API jobs allowed on cmux-lane-host-linux.
# Do NOT add new workflows or jobs here; use cmux-linux, cmux-ctl-linux-x64, or cmux-need-build-l instead.
LANE_HOST_ALLOWED_JOBS: frozenset[tuple[str, str]] = frozenset({
    ("ci-guards.yml", "guard-status"),
    ("ci-guards.yml", "workflow-guard-history"),
    ("ci-guards.yml", "workflow-guard-source-lints"),
    ("ci-guards.yml", "workflow-guard-submodule-forward-only"),
    ("ci-web.yml", "react-apps-check"),
    ("ci-web.yml", "web-status"),
    ("ci-web.yml", "web-subarea-scope"),
    ("ci-web.yml", "webviews-test-durations"),
    ("cmux-next-guards.yml", "fast-check-route"),
    ("cmux-next-hot-verify.yml", "plan"),
    ("cmux-next-hot-verify.yml", "request"),
    ("cmux-next-hot-verify.yml", "rust"),
    ("cmux-next-hot-verify.yml", "target"),
    ("cmux-next-hot-verify.yml", "web"),
})


def uses_docker(job: dict) -> bool:
    return any("docker/" in str(s.get("uses", "")) or DOCKER_RUN.search(str(s.get("run", "")))
               for s in job.get("steps") or [] if isinstance(s, dict))


def uses_heavy_build(job: dict) -> bool:
    return any(
        any(h in str(s.get("uses", "")) for h in HEAVY_USES) or HEAVY_STEP_RUN.search(str(s.get("run", "")))
        for s in job.get("steps") or [] if isinstance(s, dict)
    )


def timeout_exceeds(timeout_value, limit: int = LANE_HOST_MAX_TIMEOUT_MINUTES) -> bool:
    if isinstance(timeout_value, (int, float)):
        return timeout_value > limit
    if isinstance(timeout_value, str):
        nums = [int(n) for n in re.findall(r"\b\d+\b", timeout_value)]
        return any(n > limit for n in nums)
    return False


@functools.lru_cache(maxsize=8)
def _workflow_docs(directory: Path) -> dict[str, dict]:
    return {p.name: workflow_jobs.document(p) or {} for p in sorted(directory.glob("*.y*ml"))}


def lane_host_violations(
    directory: Path = WORKFLOWS,
    allowed: frozenset[tuple[str, str]] = LANE_HOST_ALLOWED_JOBS,
) -> dict[tuple[str, str], list[str]]:
    docs = _workflow_docs(directory)
    tree = workflow_jobs.Workflows(docs)
    violations: dict[tuple[str, str], list[str]] = {}
    for wf_name, doc in docs.items():
        for job_id, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict) or "runs-on" not in job:
                continue
            labels, _unresolved = workflow_jobs.runs_on_values(job, wf_name, tree)
            if LANE_HOST_LABEL not in labels:
                continue
            reasons: list[str] = []
            if (wf_name, job_id) not in allowed:
                reasons.append(
                    f"unallowlisted job targets {LANE_HOST_LABEL!r} (shrink-only allowlist; "
                    "route builds to cmux-linux / cmux-need-build-l and high-frequency jobs off agent hosts)"
                )
            if uses_heavy_build(job):
                reasons.append(
                    f"heavy build/docker step on {LANE_HOST_LABEL!r} (4 GiB container, no Docker, no cargo/swift builds)"
                )
            if timeout_exceeds(job.get("timeout-minutes")):
                reasons.append(
                    f"timeout-minutes ({job.get('timeout-minutes')!r}) exceeds {LANE_HOST_MAX_TIMEOUT_MINUTES} min "
                    f"on {LANE_HOST_LABEL!r}"
                )
            if reasons:
                violations[(wf_name, job_id)] = reasons
    return violations


class LaneHostHeavyJobs(unittest.TestCase):
    def test_each_heavy_job_asks_for_a_pool_vm(self):
        docs = _workflow_docs(WORKFLOWS)
        for name, ids in HEAVY.items():
            jobs = docs[name]["jobs"]
            for job_id in ids:
                with self.subTest(f"{name}#{job_id}"):
                    runs_on = str(jobs[job_id]["runs-on"])
                    self.assertIn(POOL_ASK, runs_on)
                    self.assertNotRegex(runs_on, r"'cmux-fleet-linux-x64' }}")

    def test_no_docker_job_runs_on_the_bare_fleet_label(self):
        seen = 0
        for name, doc in _workflow_docs(WORKFLOWS).items():
            if not name.endswith(".yml"):
                continue
            jobs = doc.get("jobs") or {}
            for job_id, job in jobs.items():
                if not isinstance(job, dict) or not uses_docker(job):
                    continue
                seen += 1
                with self.subTest(f"{name}#{job_id}"):
                    self.assertIsNone(BARE.search(str(job.get("runs-on", ""))),
                                      f"runs docker on bare cmux-fleet-linux-x64; ask for {POOL_ASK}")
        self.assertGreater(seen, 5, "the docker-step scan found the deploy jobs")

    def test_no_unapproved_or_heavy_job_targets_lane_host_linux(self):
        violations = lane_host_violations(WORKFLOWS)
        # One subTest per offending job so base reds can never mask a new cmux-lane-host-linux abuser.
        for (wf_name, job_id), reasons in sorted(violations.items()):
            with self.subTest(job=f"{wf_name}#{job_id}"):
                self.fail(f"{GUARD} {wf_name}#{job_id}: {'; '.join(reasons)}")

    def test_lane_host_guard_rejects_unallowlisted_and_heavy_jobs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "ci-infra-overlay.yml").write_text(
                "on: workflow_call\njobs:\n  fetch-public:\n"
                "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-lane-host-linux' }}\n"
                "    timeout-minutes: 5\n    steps:\n      - run: git fetch\n",
                encoding="utf-8",
            )
            (root / "cmux-tui-spec.yml").write_text(
                "on: pull_request\njobs:\n  acpmux-tests:\n"
                "    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-lane-host-linux' }}\n"
                "    timeout-minutes: ${{ github.event_name == 'pull_request' && 40 || 70 }}\n"
                "    steps:\n      - run: cargo test -p acpmux --lib\n",
                encoding="utf-8",
            )
            (root / "matrix-abuse.yml").write_text(
                "on: pull_request\njobs:\n  m:\n"
                "    strategy:\n      matrix:\n        r: [cmux-linux, cmux-lane-host-linux]\n"
                "    runs-on: ${{ matrix.r }}\n"
                "    timeout-minutes: 5\n    steps:\n      - run: echo hi\n",
                encoding="utf-8",
            )
            (root / "ci-guards.yml").write_text(
                "on: pull_request\njobs:\n"
                "  guard-status:\n"
                "    runs-on: cmux-lane-host-linux\n"
                "    timeout-minutes: 10\n"
                "    steps:\n      - run: python3 -c 'print(1)'\n"
                "  workflow-guard-history:\n"
                "    runs-on: cmux-lane-host-linux\n"
                "    timeout-minutes: 30\n"
                "    steps:\n      - run: cargo build\n",
                encoding="utf-8",
            )
            found = lane_host_violations(root)
        self.assertIn(("ci-infra-overlay.yml", "fetch-public"), found)
        self.assertIn(("cmux-tui-spec.yml", "acpmux-tests"), found)
        self.assertEqual(len(found[("cmux-tui-spec.yml", "acpmux-tests")]), 3)
        self.assertIn(("matrix-abuse.yml", "m"), found)
        self.assertIn(("ci-guards.yml", "workflow-guard-history"), found)
        self.assertEqual(len(found[("ci-guards.yml", "workflow-guard-history")]), 2)
        self.assertNotIn(("ci-guards.yml", "guard-status"), found)


if __name__ == "__main__":
    unittest.main()
