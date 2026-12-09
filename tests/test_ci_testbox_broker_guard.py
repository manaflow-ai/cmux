#!/usr/bin/env python3
"""Guard the Blacksmith Testbox broker trust boundary.

`blacksmith testbox warmup` resolves the workflow definition and the hydrated
source from one `--ref`, so a lane that hydrates a candidate branch also *runs*
that branch's copy of this workflow, before `begin-testbox` writes the Testbox
auth token. The lane avoids that by hydrating `main` only.

These checks fail the moment an edit reintroduces the old shape: a ref other
than `refs/heads/main`, a candidate-selecting input, repository code executing
ahead of the token, or an unpinned action.
"""

import pathlib
import re
import unittest

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-testbox-warmup.yml"
GUARD_WORKFLOW = ROOT / ".github" / "workflows" / "testbox-broker-guard.yml"
JOB = "cmux-tui-rust"
BEGIN_TESTBOX = "useblacksmith/begin-testbox"
WARM_TARGET_DISKS = {
    "cmux-tui-target-v2-main": "/home/runner/cmux-tui-target/main",
    "cmux-tui-target-v2-next": "/home/runner/cmux-tui-target/next",
}


def load_job() -> dict:
    document = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
    return document, document["jobs"][JOB]


def assert_literal_sticky_disk_keys(document: dict, path) -> None:
    # Workflows put steps in jobs and composite actions put them in runs.
    for container in [*document.get("jobs", {}).values(), document.get("runs", {})]:
        for step in container.get("steps", []):
            if str(step.get("uses", "")).startswith("useblacksmith/stickydisk@"):
                key = step.get("with", {}).get("key")
                if not isinstance(key, str) or not key or "${{" in key:
                    raise AssertionError(f"{path} gives a sticky disk a missing or computed key")


class TestboxBrokerGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.document, self.job = load_job()
        self.steps = self.job["steps"]
        self.begin_index = next(
            index
            for index, step in enumerate(self.steps)
            if BEGIN_TESTBOX in str(step.get("uses", ""))
        )

    def test_guard_is_dispatch_only(self) -> None:
        # The trust-boundary checks run in the routed CI guard matrix. Keep
        # this workflow available for an explicit diagnostic run without
        # spending a Blacksmith job on every pull request and main push.
        guard_document = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
        triggers = guard_document[True]
        self.assertEqual(list(triggers), ["workflow_dispatch"])

    def test_only_manual_dispatch_with_no_candidate_selector(self) -> None:
        # yaml.safe_load turns a bare `on:` key into True.
        triggers = self.document[True]
        self.assertEqual(list(triggers), ["workflow_dispatch"])
        inputs = triggers["workflow_dispatch"]["inputs"]
        self.assertEqual(
            sorted(inputs),
            ["testbox_id"],
            "an input that names a source ref or SHA would let a caller hydrate "
            "a revision the reviewed environment never approved",
        )

    def test_a_ref_guard_runs_before_the_token_bearing_action(self) -> None:
        guard = self.steps[: self.begin_index]
        self.assertTrue(guard, "begin-testbox must not be the first step")
        scripts = "\n".join(str(step.get("run", "")) for step in guard)
        self.assertIn('"$DISPATCH_REF" == "refs/heads/main"', scripts)
        self.assertIn("exit 1", scripts)

    def test_no_repository_code_runs_before_the_token(self) -> None:
        for step in self.steps[: self.begin_index]:
            uses = str(step.get("uses", ""))
            self.assertFalse(
                uses.startswith("./"),
                f"local composite action {uses!r} runs before begin-testbox",
            )
            run = str(step.get("run", ""))
            self.assertNotRegex(
                run,
                r"(^|\s)\./",
                "a repository script must not execute before begin-testbox",
            )

    def test_every_checkout_pins_the_dispatched_commit(self) -> None:
        checkouts = [
            step for step in self.steps if "actions/checkout" in str(step.get("uses", ""))
        ]
        self.assertTrue(checkouts, "the job must check out the hydration commit")
        for step in checkouts:
            self.assertEqual(step["with"]["ref"], "${{ github.sha }}")
            self.assertIs(step["with"]["persist-credentials"], False)

    def test_actions_are_pinned_to_commit_shas(self) -> None:
        for step in self.steps:
            uses = str(step.get("uses", ""))
            if not uses or uses.startswith("./"):
                continue
            self.assertRegex(
                uses,
                r"@[0-9a-f]{40}$",
                f"{uses!r} must be pinned to a full commit SHA",
            )

    def test_the_job_keeps_its_reviewed_environment_and_least_privilege(self) -> None:
        self.assertEqual(self.job["environment"]["name"], "blacksmith-testbox-trusted")
        self.assertEqual(self.job["permissions"], {"contents": "read"})
        self.assertEqual(self.document["permissions"], {})

    def test_the_keepalive_reads_the_token_only_from_a_main_controlled_script(self) -> None:
        keepalive = self.steps[-1]
        self.assertIn("keepalive", keepalive["name"].lower())
        self.assertEqual(
            keepalive["run"].strip(),
            "./scripts/blacksmith-testbox-keepalive.sh",
        )
        script = ROOT / "scripts" / "blacksmith-testbox-keepalive.sh"
        self.assertTrue(script.is_file())
        self.assertIn("/tmp/.testbox", script.read_text(encoding="utf-8"))

    def test_only_the_testbox_job_mounts_the_warm_target_disk(self) -> None:
        # The warm target snapshot holds build output of candidate code synced
        # onto earlier boxes. It must never feed CI, release, or nightly
        # builds, so this job is the only one in the repository that names
        # the key, and it mounts the disk after the trust guards.
        mounts = [
            (index, step)
            for index, step in enumerate(self.steps)
            if "useblacksmith/stickydisk" in str(step.get("uses", ""))
        ]
        self.assertEqual(len(mounts), len(WARM_TARGET_DISKS))
        for index, step in mounts:
            self.assertGreater(index, self.begin_index)
            self.assertEqual(step["with"]["path"], WARM_TARGET_DISKS[step["with"]["key"]])
            # A family disk a box never used must not overwrite a newer snapshot.
            self.assertEqual(step["with"]["commit"], "on-change")
        self.assertEqual({step["with"]["key"] for _, step in mounts}, set(WARM_TARGET_DISKS))
        for path in sorted((ROOT / ".github").rglob("*.y*ml")):
            if path == WORKFLOW:
                continue
            text = path.read_text(encoding="utf-8")
            self.assertNotIn(
                "cmux-tui-target",
                text,
                f"{path.relative_to(ROOT)} must not mount the Testbox warm target disk",
            )
            # A computed key could still resolve to the Testbox key, so any
            # other sticky disk must use a literal key.
            if "useblacksmith/stickydisk@" in text:
                assert_literal_sticky_disk_keys(yaml.safe_load(text), path.relative_to(ROOT))

    def test_computed_keys_are_checked_on_the_action_that_uses_them(self) -> None:
        disk = {"uses": "useblacksmith/stickydisk@sha", "with": {"key": "fast-checks"}}
        cache = {"uses": "actions/cache@sha", "with": {"key": "deps-${{ runner.os }}"}}
        for document in (
            {"jobs": {"test": {"steps": [disk, cache]}}},
            {"runs": {"using": "composite", "steps": [disk, cache]}},
        ):
            with self.subTest(document=document):
                disk["with"]["key"] = "fast-checks"
                assert_literal_sticky_disk_keys(document, "fixture")
                disk["with"]["key"] = "${{ inputs.disk }}"
                with self.assertRaisesRegex(AssertionError, "computed key"):
                    assert_literal_sticky_disk_keys(document, "fixture")

    def test_diagnostic_guard_uses_runner_python_without_setup_action(self) -> None:
        document = yaml.safe_load(GUARD_WORKFLOW.read_text(encoding="utf-8"))
        steps = document["jobs"]["guard"]["steps"]
        self.assertFalse(
            any("actions/setup-python" in str(step.get("uses", "")) for step in steps),
            "the diagnostic guard must not download setup-python",
        )
        prepare = next(step for step in steps if step.get("name") == "Prepare guard Python")
        self.assertIn("python3 -m venv", prepare["run"])
        self.assertIn("PyYAML==6.0.3", prepare["run"])
        validate = next(
            step
            for step in steps
            if step.get("name") == "Validate Blacksmith Testbox broker trust boundary"
        )
        self.assertIn("$TESTBOX_GUARD_PYTHON", validate["run"])

    def test_every_begin_testbox_job_runs_on_a_blacksmith_label(self) -> None:
        # begin-testbox reads metadata_port from a Blacksmith VM's kernel command line; any other runner fails
        # it at "Discover metadata service". Twice on 2026-12-09 (runs 48287716188, 48335697124) the warmup
        # took cmux-linux-32vcpu, a non-Blacksmith runner served it, and main went red until #78644.
        offenders = []
        for path in sorted((ROOT / ".github" / "workflows").glob("*.y*ml")):
            jobs = (yaml.safe_load(path.read_text(encoding="utf-8")) or {}).get("jobs") or {}
            for name, job in jobs.items():
                steps = job.get("steps") or []
                if not any(str(step.get("uses", "")).startswith(BEGIN_TESTBOX + "@") for step in steps):
                    continue
                label = job.get("runs-on")
                if not (isinstance(label, str) and label.startswith("blacksmith-")):
                    offenders.append(f"{path.name}:{name}: runs-on {label!r}")
                for step in steps:
                    runner_label = (step.get("env") or {}).get("RUNNER_LABEL")
                    if runner_label is not None and runner_label != label:
                        offenders.append(f"{path.name}:{name}: RUNNER_LABEL {runner_label!r} != runs-on {label!r}")
        self.assertEqual(offenders, [], "a begin-testbox job runs only on a Blacksmith runner")

    def test_the_runner_label_is_declared_for_actionlint(self) -> None:
        label = self.job["runs-on"]
        config = (ROOT / ".github" / "actionlint.yaml").read_text(encoding="utf-8")
        self.assertRegex(config, rf"(?m)^\s*-\s*{re.escape(label)}\s*$")


if __name__ == "__main__":
    unittest.main()
