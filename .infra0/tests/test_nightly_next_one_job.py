#!/usr/bin/env python3
"""nightly-next can build, sign, notarize and publish in one job on one Mac (nightly-next-one).

Leo, 2026-11-12: "Why isn't it just like the single machine does the thing end to end? I thought we were
already doing that, and then we stopped doing that." Unless the repository variable NIGHTLY_NEXT_ONE_JOB is
explicitly set to `off`, a nightly-next push (or the loop's retry) runs decide and resolve, then one job on the
trusted signing runner that compiles warm, prepares, signs,
notarizes, verifies and writes the feed in one workspace: no artifact hop of the app. The split
build/sign pipeline jobs skip in that mode. Setting the variable to `off` keeps the split path available.
"""
from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
sys.path.insert(0, str(ROOT / "scripts/ci"))

import signing_runner  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

JOB = "nightly-next-one"
GATE_ON = "needs.decide.outputs.one_job == 'true'"
GATE_OFF = "needs.decide.outputs.one_job != 'true'"
PREBUILD_GATE = f" && ({GATE_OFF} || vars.NIGHTLY_NEXT_PREBUILD == 'on')"
# The jobs that start the split pipeline: everything else on its path needs one of them to succeed.
PIPELINE_ROOTS = (
    "pick-nightly-build-runner", "build-nightly-app", "build-nightly-remote-daemon", "build-nightly-inputs",
    "resolve-nightly-ghostty-cli-helper", "check-nightly-webviews", "find-nightly-next-recovery",
    "route-visual-gate-nightly",
)
# The split pipeline's jobs: each one, with the one-job gate on, is skipped (a root, or it needs a root's success).
PIPELINE_JOBS = PIPELINE_ROOTS + (
    "build-nightly-ghostty-cli-helper", "prepare-nightly-variant-primary", "prepare-nightly-variant",
    "build-sign-notarize-nightly", "verify-signed-nightly",
    "verify-final-dmg-nightly", "await-nightly-tree-marker",
    "recover-nightly-next-notarization", "verify-recovered-nightly-next", "publish-nightly",
)
# Artifact names that carry the app itself between jobs or runs.
APP_ARTIFACT = re.compile(r"unsigned-app|prepared-app|signed-app|signed-unnotarized|release-archive|"
                          r"notarization-recovery|unsigned-resume")


def workflow() -> dict:
    # inline_scripts(): decide's github-script is read back from scripts/ci/nightly-steps/decide.cjs.
    sys.path.insert(0, str(ROOT / "tests"))
    from nightly_workflow_text import inline_scripts
    return workflow_jobs.document(inline_scripts(nightly_source()))


# The nightly-steps checkouts a step may call a moved inline body from: the build checkout, the workflow commit's
# publication tooling (.publish-tooling, a checkout of this same tree's scripts), and the deltas job's copy of it.
NIGHTLY_STEPS_PREFIXES = ("bash scripts/ci/nightly-steps/", "bash .publish-tooling/scripts/ci/nightly-steps/",
                          "bash .nightly-next-deltas/.publish-tooling/scripts/ci/nightly-steps/")


def run_body(step: dict) -> str:
    """Return a moved nightly step's script body when its checkout prefix is used."""
    run = str(step.get("run") or "")
    m = re.fullmatch(
        r'\s*bash\s+(?:"\$PUBLISH_TOOLING/ci/nightly-steps/(?P<tooling>[\w.-]+\.sh)"|'
        r'\.nightly-next-deltas/\.publish-tooling/scripts/ci/nightly-steps/(?P<deltas>[\w.-]+\.sh)|'
        r'\.publish-tooling/scripts/ci/nightly-steps/(?P<mirror>[\w.-]+\.sh)|'
        r'scripts/ci/nightly-steps/(?P<plain>[\w.-]+\.sh))\s*',
        run,
    )
    if not m:
        return run
    name = m.group("tooling") or m.group("deltas") or m.group("mirror") or m.group("plain")
    return (ROOT / "scripts/ci/nightly-steps" / name).read_text(encoding="utf-8")


def one_line(value) -> str:
    return re.sub(r"\s+", " ", str(value or "")).strip()


class NightlyNextOneJobTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.doc = workflow()
        cls.jobs = cls.doc["jobs"]
        cls.job = cls.jobs.get(JOB) or {}

    def test_the_job_exists_and_is_gated_on_decides_one_job_output(self) -> None:
        self.assertTrue(self.job, f"nightly.yml has no {JOB} job")
        self.assertIn(GATE_ON, one_line(self.job.get("if")))
        needs = self.job.get("needs")
        self.assertIn("decide", needs)
        self.assertIn("resolve-nightly-cmux-tui-client", needs)
        decide = self.jobs["decide"]
        self.assertEqual(one_line(decide["outputs"].get("one_job")), "${{ steps.decide.outputs.one_job }}")
        step = next(s for s in decide["steps"] if s.get("id") == "decide")
        self.assertEqual(step["env"].get("NIGHTLY_NEXT_ONE_JOB"), "${{ vars.NIGHTLY_NEXT_ONE_JOB || 'on' }}")
        script = step["with"]["script"]
        # Only the variable's exact value `on`, only on nightly-next's push or the loop's retry, only a build
        # that publishes.
        match = re.search(r"const oneJob = (.+?);\n", script)
        self.assertIsNotNone(match, "decide does not compute oneJob")
        expr = match.group(1)
        for term in ("isNextRef", "track === 'nightly-next'", "shouldPublish", "!notaryPaused", "!notaryTest",
                     "!continueOnly", "!unsignedResume", "process.env.NIGHTLY_NEXT_ONE_JOB === 'on'",
                     "context.eventName === 'push' || Boolean(process.env.LOOP_RETRY)"):
            self.assertIn(term, expr)
        self.assertIn("core.setOutput('one_job', oneJob ? 'true' : 'false')", script)
        # The pipelined build-then-sign hand-off is gone (plans/nightly-one-job.md): nothing else reads oneJob.
        self.assertNotIn("const pipeline", script)

    def test_it_runs_on_the_one_job_label(self) -> None:
        runs_on = one_line(workflow_jobs.runs_on(self.job))
        # A current-attempt pin must retain the trusted signer label. A stale or missing pin leaves the
        # job eligible for any trusted signer.
        self.assertIn("pick-nightly-next-signer", self.job.get("needs") or [])
        self.assertIn(
            runs_on,
            {
                "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                "needs.pick-nightly-next-signer.outputs.attempt == github.run_attempt && "
                f"startsWith(needs.pick-nightly-next-signer.outputs.pin, '[\"{lbl}\",') && "
                f"fromJSON(needs.pick-nightly-next-signer.outputs.pin) || '{lbl}' }}}}"
                for lbl in ("glaeda-trusted-next-signing", "mac-trusted-signing")
            },
        )
        self.assertEqual(workflow_jobs.environment_spec(self.job), {"name": "${{ needs.decide.outputs.environment }}"})

    def test_signer_shadow_compare_waits_in_its_own_job_not_on_the_signer(self) -> None:
        # The shadow notarizes, so it finishes minutes after the live job reaches this point (run 49545050424: the
        # 5 s wait read "not finished"). The signer only records; signer-shadow-compare waits, off the signer.
        record = next(step for step in self.job["steps"]
                      if step.get("name") == "Record the live signed app for the signer shadow compare")
        self.assertTrue(record["continue-on-error"])
        self.assertEqual(record["timeout-minutes"], 2)
        self.assertEqual(record["with"]["mode"], "record")
        self.assertNotIn("controller", record["with"])
        outputs = self.job["outputs"]
        self.assertEqual(outputs["shadow_step"], "${{ steps.%s.outputs.step }}" % record["id"])
        self.assertEqual(outputs["shadow_live"], "${{ steps.%s.outputs.manifest }}" % record["id"])
        later = self.jobs["signer-shadow-compare"]
        self.assertTrue(later["continue-on-error"])
        self.assertIn(JOB, later["needs"])
        self.assertIn("vars.NIGHTLY_SIGNER_SHADOW == 'on'", later["if"])
        self.assertNotIn("glaeda-trusted-next-signing", workflow_jobs.runs_on(later))
        self.assertEqual(later["permissions"], {"contents": "read", "id-token": "write"})
        self.assertNotIn("secrets.", str(later))
        compare = later["steps"][-1]
        self.assertEqual(compare["with"]["mode"], "compare")
        self.assertGreater(later["timeout-minutes"], 20)

    def test_signer_shadow_comparison_handles_unfinished_jobs_under_bash_errexit(self) -> None:
        compare = self.jobs["signer-shadow-compare"]["steps"][-1]
        action = yaml.safe_load((ROOT / compare["uses"] / "action.yml").read_text())
        body = next(step["run"] for step in action["runs"]["steps"] if "inputs.mode == 'compare'" in step["if"])
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            client = root / "client"
            client.write_text('#!/bin/bash\necho "$@" > args\nexit "$WAIT_EXIT"\n')
            client.chmod(0o755)
            (root / "scripts/ci").mkdir(parents=True)
            (root / "scripts/ci/timeout.sh").write_text((ROOT / "scripts/ci/timeout.sh").read_text())
            (root / "scripts/signed-app-manifest.py").write_text(
                'import os, sys\nprint("compared", sys.argv[1])\nsys.exit(int(os.environ["COMPARE_EXIT"]))\n'
            )
            env = dict(os.environ, RUNNER_TEMP=tmp, LIVE_APP="", LIVE_LINE="signed-app-manifest: eJw=",
                       STEP_ID="shadow-id", CMUX_CI_CLIENT=str(client),
                       GITHUB_STEP_SUMMARY=str(root / "summary"), DEADLINE=compare["with"]["deadline"])
            for wait, manifest, expected, message in (
                (2, 0, 0, "not finished"), (3, 0, 0, "controller unreachable"),
                (1, 0, 1, "shadow step shadow-id failed"), (0, 0, 0, "compared compare"),
                (0, 1, 1, "parity MISMATCH"),
            ):
                with self.subTest(wait=wait, manifest=manifest):
                    result = subprocess.run(["bash", "-eo", "pipefail", "-c", body], cwd=root,
                                            env=dict(env, WAIT_EXIT=str(wait), COMPARE_EXIT=str(manifest)),
                                            text=True, capture_output=True, timeout=10)
                    self.assertEqual(result.returncode, expected, result.stderr)
                    self.assertIn("wait shadow-id --deadline 20m --full-log", (root / "args").read_text())
                    self.assertIn(message, result.stdout)
                    self.assertEqual("compared compare" in result.stdout, wait == 0)

    def check_encrypted_retry(self, step: dict) -> None:
        # No download on the signing path. A failed-job retry can recover only
        # this push's attempt-one ciphertext, never a caller-supplied artifact.
        self.assertEqual(step["uses"], "actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131")
        self.assertEqual(one_line(step["if"]), (
            "github.run_attempt > 1 && env.NIGHTLY_BUILD == format('{0}01', github.run_id) && "
            "github.repository == 'manaflow-ai/cmux' && github.event_name == 'push' && "
            "github.ref == 'refs/heads/nightly-next' && needs.decide.outputs.track == 'nightly-next' && "
            "needs.decide.outputs.should_publish == 'true' && needs.decide.outputs.no_publish != 'true' && "
            "steps.nightly-product.outputs.hit == 'true' && !env.LEFT_SLOT"))
        self.assertEqual(step["with"], {
            "name": "nightly-sealed-arm64-${{ github.run_id }}-1",
            "path": "${{ runner.temp }}/nightly-checkpoint-${{ github.run_attempt }}",
        })
        following = self.job["steps"][self.job["steps"].index(step) + 1]
        self.assertEqual(following["id"], "checkpoint")
        self.assertEqual(following["if"], "steps.checkpoint-download.outcome == 'success' && !env.LEFT_SLOT")
        self.assertFalse(following.get("continue-on-error"))
        self.assertEqual(following["run"], 'node "$PUBLISH_TOOLING/nightly/signed-checkpoint.cjs" restore')
        for name in ("Codesign apps", "Notarize app ticket through final DMG"):
            sign = next(s for s in self.job["steps"] if s.get("name") == name)
            self.assertEqual(sign["if"], "steps.checkpoint.outputs.restored != 'true' && !env.LEFT_SLOT")

    def test_reject_unbound_checkpoint_downloads(self) -> None:
        # This guard ships before the product workflow. Exercise its negative
        # cases on either revision, including the one without the optional hop.
        download = next((s for s in self.job["steps"] if s.get("id") == "checkpoint-download"), None)
        if download is None:
            self.assertFalse(any("nightly-sealed-arm64" in str(s) for s in self.job["steps"]))
            return
        for change in ({"name": "cmux-signed-app"}, {"run-id": "1"}, {"path": "."}):
            with self.subTest(change=change), self.assertRaises(AssertionError):
                self.check_encrypted_retry({**download, "with": {**download["with"], **change}})
        with self.assertRaises(AssertionError):
            self.check_encrypted_retry({**download, "if": "always()"})

    def test_no_artifact_carries_the_app_into_or_out_of_it(self) -> None:
        for step in self.job.get("steps") or []:
            if "signer shadow" in str(step.get("name") or "").lower():
                continue
            uses = str(step.get("uses") or "")
            if step.get("id") == "checkpoint-download":
                self.check_encrypted_retry(step)
            else:
                self.assertNotIn("download-artifact", uses, f"{step.get('name')}: unexpected artifact download")
            run = str(step.get("run") or "")
            self.assertNotRegex(run, r"download-run-artifact|fetch_run_artifact|resume-unsigned-nightly",
                                f"{step.get('name')}: the one job fetches no artifact")
            if "upload-artifact" in uses:
                name = str((step.get("with") or {}).get("name") or "")
                path = str((step.get("with") or {}).get("path") or "")
                self.assertNotRegex(name, APP_ARTIFACT, f"{step.get('name')} uploads the app")
                self.assertNotRegex(path, r"\.app\b|cmux-nightly-unsigned|prepared-app|signed-app",
                                    f"{step.get('name')} uploads the app")

    def test_signer_shadow_handoff_is_explicitly_default_off_and_before_secrets(self) -> None:
        steps = self.job.get("steps") or []
        names = [str(step.get("name") or "") for step in steps]
        package = names.index("Package unsigned app for signer shadow")
        digest = names.index("Record unsigned app digest for signer shadow")
        upload = names.index("Upload unsigned app for signer shadow")
        retry = names.index("Retry unsigned app upload for signer shadow")
        first_secret = next(
            i for i, step in enumerate(steps)
            if self.SIGNING_SECRET.search(json.dumps(step))
        )
        self.assertLess(package, digest)
        self.assertLess(digest, upload)
        self.assertLess(upload, retry)
        self.assertLess(retry, first_secret)
        for index in (package, digest, upload, retry):
            condition = one_line(steps[index].get("if"))
            self.assertIn("vars.NIGHTLY_SIGNER_SHADOW == 'on'", condition)
            self.assertIn("!env.LEFT_SLOT", condition)
        self.assertEqual(steps[upload].get("continue-on-error"), True)
        self.assertEqual((steps[upload].get("with") or {}).get("retention-days"), 1)
        self.assertEqual((steps[retry].get("with") or {}).get("overwrite"), True)

    def test_it_holds_its_own_concurrency_group_and_never_cancels_a_started_run(self) -> None:
        # The push slot (docs/ci/nightly-workflow-notes.md#note-19): a loop run's nightly-next-one takes
        # nightly-next-one-push-<host>, any other run's is scoped to the run; tests/test_nightly_next_push_slot_at_build.py.
        concurrency = dict(self.job.get("concurrency") or {})
        # A manual dispatch decide sends down the one-Mac path is a loop run too (one_job).
        concurrency["group"] = str(concurrency.get("group", "")).replace(" || needs.decide.outputs.one_job == 'true')", ")")
        # Either side of cmux#79289: before it the push slot reads the event itself; after, decide's push_like.
        concurrency["group"] = concurrency["group"].replace(
            "(github.event_name == 'push' || inputs.nightly_next_loop_retry != '')",
            "needs.decide.outputs.push_like == 'true'")
        self.assertEqual(concurrency, {
            # One slot per signer Mac: docs/ci/nightly-workflow-notes.md#note-33. No picked host: the run's own slot,
            # never a shared 'a fleet host' one, so no run queues behind one Mac.
            "group": "${{ github.ref == 'refs/heads/nightly-next' && needs.decide.outputs.push_like == 'true' && "
                     "((vars.NIGHTLY_NEXT_SLOTS == '2' || "
                     "vars.NIGHTLY_NEXT_SLOTS == '3' || vars.NIGHTLY_NEXT_SLOTS == '4') && true && "
                     "format('nightly-next-one-push-{0}', "
                     "needs.pick-nightly-next-signer.outputs.attempt == github.run_attempt && "
                     "needs.pick-nightly-next-signer.outputs.host || github.run_id) || 'nightly-next-one-push') || "
                     "format('nightly-next-one-{0}', github.run_id) }}",
            "cancel-in-progress": False})

    def test_it_is_admitted_as_a_signing_job(self) -> None:
        self.assertIn(JOB, signing_runner.SIGNING_JOBS["nightly.yml"])
        steps = self.job.get("steps") or []
        self.assertEqual(steps[0].get("id"), "claim-gate", "the whole-Mac claim gate is the first step")
        claim = next(
            i for i, step in enumerate(steps)
            if step.get("id") == "claim-gate" or "signing-runner-claim.sh" in str(step.get("run") or "")
        )
        first_secret = next(
            i for i, step in enumerate(steps)
            if any(
                self.SIGNING_SECRET.search(blob)
                for blob in (
                    str(step.get("run") or ""),
                    json.dumps(step.get("env") or {}),
                    json.dumps(step.get("with") or {}),
                )
            )
        )
        self.assertLess(claim, first_secret, "the claim script runs before any secret is in reach")

    def test_it_keeps_the_split_paths_checks(self) -> None:
        names = [str(s.get("name") or "") for s in self.job.get("steps") or []]
        for name in ("Import signing cert", "Codesign apps", "Notarize app ticket through final DMG",
                     "Delete signing keychain after the DMG signature", "Gate distribution with syspolicy_check",
                     "Generate Sparkle appcasts (nightly)", "Verify version surfaces",
                     "Verify bundled CLI commands run from the bundle alone",
                     "Verify signed diff sidecar protocol contract",
                     "Verify signed app entitlements",
                     "Run bundled Ghostty theme picker helper regression", "Verify signed app SSH daemon contract",
                     "Verify final DMG artifact", "Launch smoke from a fresh home",
                     "Require every DMG to match a tested digest", "Take the nightly-next publish lease",
                     "Recheck the recovered build against both feeds", "Guard nightly-next publication",
                     "Final publication gate", "Upload nightly-next appcasts to R2",
                     "Read the live nightly-next feed back", "Release the nightly-next publish lease",
                     "Finish the webview checks before any signing secret", "Wait for the build commit's tree-commit marker"):
            self.assertIn(name, names)
        notarize = next(s for s in self.job["steps"] if s.get("name") == "Notarize app ticket through final DMG")
        # The app inside the shipped DMG needs its own staple, so a copy taken from the DMG (Sparkle,
        # nightly-update) passes Gatekeeper with no online lookup. One round ("false") cannot do that:
        # stapling writes into the bundle, and the bundle in the submitted DMG is fixed by its hash,
        # so run 48510828754 failed the mounted-app stapler validate. Keep the DMG around the stapled app.
        self.assertEqual(notarize["env"]["CMUX_STAPLE_APP_IN_DMG"], "true")
        verify = next(s for s in self.job["steps"] if s.get("name") == "Verify final DMG artifact")
        self.assertEqual(verify["env"]["CMUX_STAPLE_APP_IN_DMG"], notarize["env"]["CMUX_STAPLE_APP_IN_DMG"])
        split_notarize = next(
            s for s in self.jobs["build-sign-notarize-nightly"]["steps"]
            if s.get("name") == "Notarize app ticket through final DMG"
        )
        self.assertIn("'false' || 'true'", split_notarize["env"]["CMUX_STAPLE_APP_IN_DMG"])
        # A slow notarization fails the job (the loop retries it) instead of handing an artifact to a later run.
        self.assertEqual(notarize["env"]["CMUX_NOTARY_PENDING_ON_TIMEOUT"], "false")

    def test_it_joins_the_acpmux_build_before_release(self) -> None:
        steps = self.job.get("steps") or []
        names = [str(step.get("name") or "") for step in steps]
        join = names.index("Finish building in-tree acpmux for the compilation cache")
        release = names.index("Build nightly app (Release)")
        self.assertLess(join, release, "nightly-next-one must join acpmux before the Release build")
        self.assertEqual(steps[join].get("run"), "bash scripts/ci/nightly-steps/app-build-in-tree-acpmux.sh join")
        self.assertIn("steps.nightly-product.outputs.hit != 'true'", one_line(steps[join].get("if")))
        split_steps = self.jobs["build-nightly-app"].get("steps") or []
        split_join = next(step for step in split_steps
                          if step.get("name") == "Finish building in-tree acpmux for the compilation cache")
        self.assertEqual(split_join.get("run"), steps[join].get("run"))

    def test_budget_wrapper_uses_the_available_tooling_checkout(self) -> None:
        split_steps = self.jobs["build-nightly-app"].get("steps") or []
        split_budget = next(step for step in split_steps
                            if step.get("name") == "Wait through GitHub API rate limits in this job's gh calls")
        self.assertEqual(split_budget.get("run"),
                         "if [ -f scripts/ci/gh_budget_wait.sh ]; then bash scripts/ci/gh_budget_wait.sh --install; fi")
        one_budget = next(step for step in self.job["steps"]
                          if step.get("name") == "Wait through GitHub API rate limits in this job's gh calls")
        self.assertEqual(one_budget.get("run"), "bash .publish-tooling/scripts/ci/gh_budget_wait.sh --install")

    def test_the_split_pipeline_skips_in_one_job_mode(self) -> None:
        for name in PIPELINE_ROOTS:
            condition = one_line(self.jobs[name].get("if"))
            if condition.startswith("${{") and condition.endswith("}}"):
                condition = condition[3:-2].strip()
            # pick-nightly-build-runner also runs in one-job mode when NIGHTLY_NEXT_PREBUILD is on (cmux#79788,
            # tests/test_nightly_prebuild_sticky_builder.py); with that variable unset its gate is GATE_OFF.
            gate = PREBUILD_GATE if name == "pick-nightly-build-runner" else f" && {GATE_OFF}"
            self.assertEqual(condition.count(gate), 1, f"{name} if has no{gate}")
            # Unchanged with the variable unset: the gate is the only mention, one top-level conjunct.
            before = condition.replace(gate, "")
            self.assertNotIn("one_job", before)
            self.assertNotIn("||", re.sub(r"\([^()]*\)", "", re.sub(r"\([^()]*\)", "", before)),
                             f"{name}: an `||` outside parentheses would bind looser than the appended gate")
        # Every other split job needs a root (or a job that does) and checks its success, so it skips too.
        skipped = set(PIPELINE_ROOTS)
        changed = True
        while changed:
            changed = False
            for name in PIPELINE_JOBS:
                if name in skipped:
                    continue
                needs = self.jobs[name].get("needs") or []
                needs = [needs] if isinstance(needs, str) else needs
                condition = one_line(self.jobs[name].get("if"))
                if any(need in skipped and (f"needs.{need}.result == 'success'" in condition
                                            or f"needs.{need}.outputs" in condition
                                            or "!cancelled()" not in condition and "always()" not in condition)
                       for need in needs):
                    skipped.add(name)
                    changed = True
        self.assertEqual(sorted(set(PIPELINE_JOBS) - skipped), [])

    def test_the_jobs_after_the_feed_read_the_one_job(self) -> None:
        for name in ("published-build", "dispatch-published-in", "retry-nightly-next", "report-nightly-failure",
                     "attest-nightly-remote-daemon"):
            job = self.jobs[name]
            self.assertIn(JOB, job["needs"], f"{name} does not need {JOB}")
            self.assertIn(f"needs.{JOB}.", one_line(job.get("if")), f"{name} if does not read {JOB}")
        retry = one_line(self.jobs["retry-nightly-next"]["if"])
        self.assertIn(f"needs.{JOB}.result != 'success'", retry)
        # The one job publishes the outputs publish-nightly and build-nightly-app give the record.
        outputs = self.job.get("outputs") or {}
        for name in ("already_published", "behind", "behind_hours", "build", "build_sha", "downloads", "refused",
                     "source", "source_archive", "tag_status", "tested_pattern", "tip_sha", "variant_pattern",
                     "daemon_build", "daemon_version", "feed_check", "refusal_reason", "feed_written"):
            self.assertIn(name, outputs)

    # Build-time code and the app's own code share this job with the signing and publication secrets, so each set
    # of secrets is fenced by a stray-process check, and nothing from the bundle runs while signing secrets exist.
    # The Sparkle key's step runs after the bundle's checks (they run beside the keyless deltas), behind its own check.
    STRAY_CHECKS = ("Refuse stray processes before secrets", "Refuse stray processes before secrets (publication)",
                    "Refuse stray processes before the Sparkle key")
    SPARKLE_SECRET = re.compile(r"secrets\.(SPARKLE_|NIGHTLY_SPARKLE_)")
    SIGNING_SECRET = re.compile(r"secrets\.(APPLE_|ASC_API_|SPARKLE_|NIGHTLY_SPARKLE_)")
    PUBLICATION_SECRET = re.compile(r"secrets\.(CMUX_RELEASE_APP_|NIGHTLY_NEXT_R2_)|steps\.writer-token\.")
    FINAL_DMG_JOIN = "Finish verifying the final DMG"
    # The steps that execute the built app or a binary from its bundle (verify-signed-nightly's and
    # verify-final-dmg-nightly's, which run without secrets in the split path).
    BUNDLE_RUNNERS = (
        "Verify version surfaces", "Verify bundled CLI commands run from the bundle alone",
        "Verify signed diff sidecar protocol contract", "Verify signed app entitlements",
        "Run bundled Ghostty theme picker helper regression", "Verify signed app SSH daemon contract",
        "Verify final DMG artifact", "Launch smoke from a fresh home",
    )

    def test_the_final_dmg_is_verified_beside_its_upload_and_before_the_smoke(self) -> None:
        # The deployed workflow verifies synchronously. The parallel workflow must collect the verifier's
        # verdict before the smoke can read the shared mount.
        steps = self.job.get("steps") or []
        names = [str(s.get("name") or "") for s in steps]
        start, hand, smoke, deltas = (names.index(n) for n in (
            "Verify final DMG artifact", "Hand the final DMG to the macOS matrix job",
            "Launch smoke from a fresh home", "Wait for the nearest deltas and the notes fetch"))
        self.assertLess(start, hand)
        self.assertLess(hand, smoke)
        self.assertLess(smoke, deltas)
        self.assertEqual(one_line(steps[start].get("if")), "${{ !env.LEFT_SLOT }}")
        self.assertNotIn("continue-on-error", steps[start])
        verify = one_line(steps[start].get("run"))
        one_job = 'bash "$PUBLISH_TOOLING/ci/nightly-steps/one-job.sh"'
        if verify == f"{one_job} final-dmg-verify-start":
            self.assertEqual(names.count(self.FINAL_DMG_JOIN), 1)
            join = names.index(self.FINAL_DMG_JOIN)
            self.assertLess(hand, join)
            self.assertLess(join, smoke)
            self.assertEqual(one_line(steps[join].get("if")), "${{ !env.LEFT_SLOT }}")
            self.assertEqual(one_line(steps[join].get("run")), f"{one_job} final-dmg-verify-join")
            self.assertNotIn("continue-on-error", steps[join])
        else:
            self.assertNotIn(self.FINAL_DMG_JOIN, names)
            self.assertEqual(
                verify,
                f'{one_job} final-dmg && bash "$PUBLISH_TOOLING/ci/nightly-steps/verify-final-dmg.sh"',
            )

    def test_deltas_join_stops_only_an_unfinished_size_report_before_sparkle(self) -> None:
        steps = self.job["steps"]
        names = [step.get("name") for step in steps]
        self.assertLess(names.index("Wait for the nearest deltas and the notes fetch"),
                        names.index("Refuse stray processes before the Sparkle key"))
        helper = ROOT / "scripts/ci/nightly-steps/one-job.sh"
        for finished in (False, True):
            with self.subTest(finished=finished), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                state = root / "nightly-helper-builds"
                state.mkdir()
                (state / "size-budget.pid").write_text("123\n", encoding="utf-8")
                if finished:
                    (state / "size-budget.status").write_text("0\n", encoding="utf-8")
                ci = root / "ci"
                ci.mkdir()
                # Real shell path, fake supervisor: never signal a real PID from a fixture.
                (ci / "background_build.py").write_text(
                    "import pathlib,sys\n"
                    "pathlib.Path(sys.argv[3], 'calls').write_text(' '.join(sys.argv[1:]))\n",
                    encoding="utf-8",
                )
                steps_dir = root / "nightly-steps"
                steps_dir.mkdir()
                (steps_dir / "final-dmg-mount.sh").write_text("test \"$1\" = detach\n", encoding="utf-8")
                (steps_dir / "one-job.sh").write_bytes(helper.read_bytes())
                result = subprocess.run(
                    ["bash", str(steps_dir / "one-job.sh"), "deltas-join"],
                    env={**os.environ, "RUNNER_TEMP": tmp, "PUBLISH_TOOLING": tmp},
                    capture_output=True, text=True, timeout=10,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                calls = state / "calls"
                if finished:
                    self.assertFalse(calls.exists())
                else:
                    self.assertEqual(calls.read_text(encoding="utf-8"), f"stop --state {state} size-budget")

    def test_stray_processes_are_refused_before_each_set_of_secrets(self) -> None:
        steps = self.job.get("steps") or []
        names = [s.get("name") for s in steps]
        blobs = [yaml.safe_dump(s) for s in steps]
        first, second, sparkle = (names.index(n) for n in self.STRAY_CHECKS)
        bundle_runners = self.BUNDLE_RUNNERS
        if self.FINAL_DMG_JOIN in names:
            bundle_runners += (self.FINAL_DMG_JOIN,)
        for index in (first, second, sparkle):
            self.assertIn("refuse_stray_processes.py", run_body(steps[index]))
            self.assertNotIn("secrets.", blobs[index])
        signing = [i for i, b in enumerate(blobs) if self.SIGNING_SECRET.search(b)]
        # The base warm checkout mints a read-only installation token before the first build fence. It uses the
        # same App credentials as publication, but cannot publish and is deliberately scoped to contents: read.
        warm_fetch = [i for i, step in enumerate(steps) if step.get("id") == "warm-fetch-token"]
        self.assertEqual(len(warm_fetch), 1)
        warm_index = warm_fetch[0]
        self.assertLess(warm_index, first)
        self.assertIs(steps[warm_index].get("continue-on-error"), True)
        self.assertIn("permission-contents: read", blobs[warm_index])
        # The Nightly source adoption (nightly_next_signer_admission.py, from the workflow commit's tooling) takes the
        # R2 publication keys before the build: its own stray-process check sits right before it, and nothing from
        # the build checkout runs between them.
        adopt_fences = [i for i, step in enumerate(steps) if step.get("id") == "adopt-source-fence"]
        adopt = [i for i, step in enumerate(steps) if step.get("id") == "adopt-source"]
        self.assertEqual(len(adopt), 1)
        adopt_index = adopt[0]
        self.assertLess(adopt_index, first)
        self.assertEqual(adopt_fences, [adopt_index - 1])
        fence = steps[adopt_fences[0]]
        self.assertEqual(one_line(fence.get("if")), "needs.admit-nightly-next-source.result == 'success'")
        self.assertEqual(one_line(fence.get("run")), 'python3 "$PUBLISH_TOOLING/ci/refuse_stray_processes.py"')
        self.assertNotIn("continue-on-error", fence)
        self.assertNotIn("steps.writer-token.", blobs[adopt_index - 1])
        self.assertNotIn("secrets.", blobs[adopt_index - 1])
        adoption = steps[adopt_index]
        self.assertEqual(one_line(adoption.get("if")), "steps.adopt-source-fence.outcome == 'success'")
        self.assertNotIn("continue-on-error", adoption)
        # The adoption runs the workflow commit's tooling: inline, or its moved body from .publish-tooling.
        adoption_run = one_line(adoption.get("run"))
        self.assertTrue('"$PUBLISH_TOOLING/' in adoption_run or adoption_run.startswith("bash .publish-tooling/"),
                        adoption_run)
        self.assertIn('"$PUBLISH_TOOLING/ci/nightly_next_signer_admission.py" adopt ', run_body(adoption))
        r2_env = {
            "AWS_ACCESS_KEY_ID": "${{ secrets.NIGHTLY_NEXT_R2_ACCESS_KEY_ID }}",
            "AWS_SECRET_ACCESS_KEY": "${{ secrets.NIGHTLY_NEXT_R2_SECRET_ACCESS_KEY }}",
            "R2_ENDPOINT": "https://${{ secrets.NIGHTLY_NEXT_R2_ACCOUNT_ID }}.r2.cloudflarestorage.com",
        }
        for key, value in r2_env.items():
            self.assertEqual(adoption.get("env", {}).get(key), value)
        self.assertEqual(set(re.findall(r"secrets\.(\w+)", blobs[adopt_index])),
                         set(re.findall(r"secrets\.(\w+)", " ".join(r2_env.values()))))
        self.assertNotIn("steps.writer-token.", blobs[adopt_index])
        publication = [i for i, b in enumerate(blobs)
                       if self.PUBLICATION_SECRET.search(b)
                       and ("permission-contents: write" in b or "steps.writer-token." in b)
                       and i != warm_index]
        self.assertTrue(signing and publication)
        self.assertLess(first, min(signing), "the first check precedes the first signing secret")
        # The publication fence precedes the first step that materializes publication credentials. Anchored
        # aliases may expand to setup steps before that credential-bearing step, so adjacency is not guaranteed.
        self.assertLess(second, min(publication), "the second check precedes the publication secrets")
        # The post-feed deltas are their own job now (nightly-next-deltas, ask-c0123d25e8): past the publication
        # check this job holds no signing secret, and the release no longer waits for the deltas.
        # One exception: the pre-warming .pkg's notarization (docs/ci/nightly-workflow-notes/
        # 2026-11-30-nightly-next-pkg-in-one.md) runs the workflow commit's tooling behind its own stray check,
        # with no step from the bundle after the publication check.
        late = [i for i in signing if i > second]
        pkg = [i for i in late if steps[i].get("id") == "one-pkg"]
        self.assertEqual([names[i] for i in late if i not in pkg], [])
        for i in pkg:
            fence = steps[i - 1]
            self.assertEqual(fence.get("id"), "one-pkg-fence")
            self.assertIn("refuse_stray_processes.py", run_body(fence))
            self.assertIn('"$PUBLISH_TOOLING/ci/nightly-steps/next-pkg.sh"', run_body(steps[i]))
            self.assertNotIn("APPLE_CERTIFICATE", blobs[i])
            self.assertFalse([n for n in names[second:i] if n in bundle_runners])
        hand = steps[names.index("Hand the deltas job its inputs")]
        self.assertIs(hand.get("continue-on-error"), True)
        self.assertNotIn("secrets.", yaml.safe_dump(hand))
        self.assertIn("steps.upload_next_appcasts.outputs.feed_written == 'true'", one_line(hand.get("if")))
        self.assertIn("!env.LEFT_SLOT", one_line(hand.get("if")))

        runners = [names.index(n) for n in bundle_runners]
        before = [i for i in signing if i < sparkle]
        after = [i for i in signing if i > sparkle and i not in pkg]
        # Past the Sparkle check only the Sparkle key: the one secret whose step follows the bundle's checks
        # (the pre-feed appcast).
        self.assertTrue(after)
        for index in after:
            self.assertRegex(blobs[index], self.SPARKLE_SECRET, names[index])
            self.assertIsNone(re.search(r"secrets\.(APPLE_|ASC_API_)", blobs[index]), names[index])
        self.assertGreater(sparkle, max(runners), "the Sparkle check comes after the last step that runs the bundle")
        # The bases/notes fetch overlaps notarization. Delta construction needs the final immutable DMG.
        for name in ("Start the nearest bases and the notes fetch (no key, no token)",
                     "Start the nearest deltas and the notes fetch (no key, no token)"):
            self.assertIsNone(re.search(r"secrets\.|steps\.[a-z-]*token", blobs[names.index(name)]), name)
        for index in runners:
            # Nothing from the bundle runs while the signing secrets are in the job, and the publication check
            # comes after the last of them, so nothing such a step left behind meets the publication secrets.
            self.assertGreater(index, max(before), names[index])
            self.assertLess(index, sparkle, names[index])
            self.assertLess(index, second, names[index])

    def test_the_deltas_follow_the_feed_in_their_own_job(self) -> None:
        # Leo (ask-c0123d25e8): "why so long that they didnt publish either tho cuz it's been 5h". The ~5 min of
        # deltas after the feed (run 45575194160: 283 s build, 17 s upload) no longer hold nightly-next-one, so
        # published-build and the GitHub release start when it ends. The job needs the feed, signs the deltas with
        # the Sparkle key behind its own stray-process check, runs no bundle code, and never fails the run.
        jobs = workflow()["jobs"]
        outputs = jobs["nightly-next-one"].get("outputs") or {}
        for name in ("deltas_build", "deltas_dmg", "deltas_dmg_release", "deltas_appcast", "deltas_min_system"):
            self.assertIn(name, outputs)
        one_steps = jobs["nightly-next-one"].get("steps") or []
        hand = next(step for step in one_steps if step.get("name") == "Hand the deltas job its inputs")
        self.assertEqual(hand.get("id"), "deltas-inputs")
        self.assertEqual(
            hand.get("run"),
            "bash scripts/ci/nightly-steps/inline-27-hand-the-deltas-job-its-inputs.sh",
        )
        hand_script = (ROOT / "scripts/ci/nightly-steps/inline-27-hand-the-deltas-job-its-inputs.sh").read_text(
            encoding="utf-8"
        )
        for name in ("build", "dmg", "dmg_release", "appcast", "min_system"):
            self.assertIn(f'echo "{name}=', run_body(hand))
        job = jobs["nightly-next-deltas"]
        self.assertIn("nightly-next-one", job.get("needs") or [])
        self.assertIn("needs.nightly-next-one.outputs.feed_written == 'true'", one_line(job.get("if")))
        self.assertIn("needs.nightly-next-one.outputs.left != 'true'", one_line(job.get("if")))
        self.assertIs(job.get("continue-on-error"), True)
        self.assertNotIn("concurrency", job, "never cancelled")
        runs_on = workflow_jobs.runs_on(job)
        self.assertEqual(runs_on, workflow_jobs.runs_on(jobs["nightly-next-one"]))
        env = workflow_jobs.effective_env(None, job)
        self.assertEqual(env.get("CMUX_CI_XCODE_APP"), "${{ vars.CMUX_CI_XCODE_APP_MACOS_26 }}")
        # The SDK major follows the pinned Xcode, so a 27.2 pin requires SDK 27.
        self.assertEqual(
            env.get("CMUX_CI_REQUIRED_MACOS_SDK_MAJOR"),
            "${{ contains(vars.CMUX_CI_XCODE_APP_MACOS_26, 'Xcode_27') && '27' || '26' }}",
        )
        self.assertNotIn("nightly-next-deltas", str(jobs["published-build"].get("needs")))
        self.assertNotIn("nightly-next-deltas", str(jobs["wake-nightly-next-tick"].get("needs")))
        steps = job.get("steps") or []
        names = [s.get("name") for s in steps]
        blobs = [yaml.safe_dump(s) for s in steps]
        select = names.index("Select Xcode for nightly-next deltas")
        sdk = names.index("Select the SDK of the selected Xcode")
        read_r2 = names.index("Read the build's DMG from R2")
        download = names.index("Download the build's DMG")
        stray = names.index("Refuse stray processes before secrets (deltas)")
        build = names.index("Build the nightly-next deltas after the feed")
        upload = names.index("Upload the deltas and give the live item its deltas")
        # "Hold the whole Mac before any credential" until cmux#79086 named it for the signing slot.
        self.assertIn(names[0], ("Hold the signing slot before any credential", "Hold the whole Mac before any credential"))
        self.assertEqual(steps[select].get("working-directory"), ".nightly-next-deltas")
        self.assertIn("select-ci-xcode.sh", run_body(steps[select]))
        self.assertLess(select, sdk)
        self.assertLess(sdk, stray)
        self.assertIn("refuse_stray_processes.py", run_body(steps[stray]))
        secrets = [i for i, b in enumerate(blobs) if "secrets." in b]
        # The pinned CI-infra bootstrap runs once, after the job's last checkout (cmux-infra
        # cmux/live_ref_steps.py), and reads no secret (tests/test_nightly_overlay_tokenless.py).
        bootstrap_matches = [
            i for i, name in enumerate(names) if name.startswith("Run cmux-infra's CI scripts")
        ]
        self.assertEqual(len(bootstrap_matches), 1)
        bootstrap = bootstrap_matches[0]
        self.assertEqual(secrets, [read_r2, build, upload])
        self.assertLess(0, bootstrap)
        self.assertEqual(
            set(re.findall(r"secrets\.([A-Za-z0-9_]+)", blobs[read_r2])),
            {"NIGHTLY_NEXT_R2_ACCESS_KEY_ID", "NIGHTLY_NEXT_R2_SECRET_ACCESS_KEY", "NIGHTLY_NEXT_R2_ACCOUNT_ID"},
        )
        self.assertIn("deltas-dmg-from-r2.sh", str(steps[read_r2].get("run")))
        self.assertIn("--download-to", run_body(steps[read_r2]))
        self.assertEqual((steps[read_r2].get("env") or {}).get("DMG_SHA256"),
                         "${{ needs.nightly-next-one.outputs.deltas_dmg_sha256 }}")
        self.assertIs(steps[read_r2].get("continue-on-error"), True)
        self.assertEqual(one_line(steps[download].get("if")), f"steps.{steps[read_r2]['id']}.outcome != 'success'")
        self.assertLess(read_r2, download)
        self.assertLess(download, stray)
        self.assertLess(stray, build)
        self.assertRegex(blobs[build], self.SPARKLE_SECRET)
        self.assertIsNone(re.search(r"secrets\.(APPLE_|ASC_API_)", blobs[build]))
        self.assertIn("appcast-with-nearest-deltas.sh after-feed", run_body(steps[build]))
        self.assertIn("republish-deltas-upload-next-appcasts.sh", run_body(steps[upload]))
        self.assertEqual((steps[upload].get("env") or {}).get("DELTAS_ONLY_WHILE_NEWEST"), "1")
        wipe = names.index("Wipe this job's credentials and temp files")
        remove = names.index("Remove this job's checkout, DMG and deltas")
        readback = names.index("Check the published feed offers deltas")
        self.assertLess(upload, readback)
        self.assertLess(readback, wipe)
        self.assertNotIn("if", steps[readback], "readback requires successful upload")
        self.assertNotIn("Check the published feed offers deltas", [s.get("name") for s in jobs["wake-nightly-next-tick"]["steps"]])
        self.assertLess(wipe, remove)
        self.assertEqual(steps[wipe].get("working-directory"), ".nightly-next-deltas")
        self.assertEqual(steps[wipe].get("run"), 'bash "$PUBLISH_TOOLING/ci/nightly-steps/one-job.sh" wipe')
        self.assertEqual(one_line(steps[wipe].get("if")), "always()")
        prebuilt = next(s for s in steps if s.get("name") == "Point the deltas job at the keyless prebuild")
        self.assertLess(names.index(prebuilt['name']), build)
        self.assertIn('echo "NIGHTLY_NEXT_PREBUILT=$HOME/.cmux-nightly-next-prebuilt" >> "$GITHUB_ENV"', run_body(prebuilt))
        self.assertIn('echo "TMPDIR=$RUNNER_TEMP" >> "$GITHUB_ENV"', run_body(prebuilt),
                      "mktemp keys must be inside the final wipe even after an interrupted signer")
        # Its own directory only: the kept build workspace beside it stays as nightly-next-one left it.
        for step in steps:
            path = (step.get("with") or {}).get("path")
            if path and "download-artifact@" not in step.get("uses", ""):
                self.assertTrue(str(path).startswith(".nightly-next-deltas"), step.get("name"))

    def test_delta_artifact_cannot_replace_signing_code_or_shell_startup(self) -> None:
        job = workflow()["jobs"]["nightly-next-deltas"]
        self.assertEqual(workflow_jobs.effective_env(None, job).get("BASH_ENV"), "/dev/null")
        steps = job["steps"]
        download = next(s for s in steps if s.get("name") == "Download the build's DMG")
        self.assertEqual(download["with"]["path"], "${{ steps.delta-input.outputs.path }}")
        stage = next(s for s in steps if s.get("name") == "Stage only the expected DMG")
        # Execute the real staging command with a hostile artifact tree; only the DMG may enter the checkout.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source, checkout = root / "artifact", root / "checkout"
            source.mkdir()
            checkout.mkdir()
            (source / "scripts").mkdir()
            (source / "scripts/sign.sh").write_text("untrusted")
            (source / "startup.sh").write_text("untrusted")
            (checkout / "scripts").mkdir()
            trusted = checkout / "scripts/sign.sh"
            trusted.write_text("trusted")
            dmg = source / "build-300.dmg"
            dmg.write_bytes(b"immutable DMG")
            env = {**os.environ, "BASH_ENV": "/dev/null", "DELTA_INPUT": str(source),
                   "NIGHTLY_DMG_IMMUTABLE": dmg.name}
            def run(name):
                return subprocess.run(["bash", "-e", "-c", stage["run"]], cwd=checkout,
                                      env={**env, "NIGHTLY_DMG_IMMUTABLE": name}, capture_output=True, stdin=subprocess.DEVNULL)
            self.assertEqual(run(dmg.name).returncode, 0)
            self.assertEqual((checkout / dmg.name).read_bytes(), b"immutable DMG")
            self.assertEqual(trusted.read_text(), "trusted")
            self.assertFalse((checkout / "startup.sh").exists())
            (source / "link.dmg").symlink_to(dmg)
            for name in ("link.dmg", "../outside.dmg", "scripts/sign.sh", "missing.dmg", "-option.dmg"):
                with self.subTest(name=name):
                    self.assertNotEqual(run(name).returncode, 0)

    def test_a_newer_push_takes_the_mac_after_the_feed(self) -> None:
        # Leo, 2026-11-25: "Just keep the train going like 24/7, constantly." Once the feed is written and
        # nightly-next moved on, the size report and the deltas (6-7 min of the signing Mac) skip.
        steps = self.job["steps"]
        names = [s.get("name") for s in steps]
        hand = names.index("Hand the Mac to a newer nightly-next push after the feed")
        self.assertIs(steps[hand].get("continue-on-error"), True)
        self.assertIn("feed_written == 'true'", one_line(steps[hand].get("if")))
        self.assertIn("newer-push-waiting.sh", steps[hand]["run"])
        for name in ("Bundle size budget", "Refuse stray processes before the notary key",
                     "Hand the deltas job its inputs"):
            self.assertGreater(names.index(name), hand, name)
            self.assertIn("!env.NEWER_PUSH_WAITING", one_line(steps[names.index(name)].get("if")), name)
        pkg = names.index("Build, sign, notarize and upload the pre-warming .pkg")
        self.assertGreater(pkg, names.index("Refuse stray processes before the notary key"))
        self.assertIn("steps.one-pkg-fence.outcome == 'success'", one_line(steps[pkg].get("if")))
        # Read the live ref after uploads that are still needed when a new push arrives mid-upload.
        for name in ("Upload nightly variant artifacts", "Upload nightly variant artifacts (retry)",
                     "Upload tested DMG digests", "Upload tested DMG digests (retry)",
                     "Upload SSH daemon assets", "Upload SSH daemon assets (retry)",
                     "Keep the nightly-next dSYMs for publication", "Keep the cmux-tui client dSYMs for Sentry"):
            self.assertLess(names.index(name), hand, name)
            self.assertNotIn("NEWER_PUSH_WAITING", one_line(steps[names.index(name)].get("if")), name)

    def test_newer_push_waiting_reads_the_moved_ref(self) -> None:
        script = ROOT / "scripts/ci/nightly-steps/newer-push-waiting.sh"
        with tempfile.TemporaryDirectory() as tmp:
            remote = Path(tmp) / "remote.git"
            git_fixture_env.init_repo(remote, "--bare")
            work = Path(tmp) / "work"
            git_fixture_env.init_repo(work)
            git = ["git", "-C", str(work), "-c", "user.name=t", "-c", "user.email=t@t"]
            ref = "refs/heads/nightly-next"
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "a"], check=True)
            subprocess.run(git + ["push", "-q", str(remote), f"HEAD:{ref}"], check=True)
            tip = subprocess.check_output(git + ["rev-parse", "HEAD"], text=True).strip()
            env_file = Path(tmp) / "env"

            def probe(url: Path) -> str:
                env_file.write_text("")
                env = {**os.environ, "TIP_SHA": tip, "REPOSITORY": "x/y",
                       "NIGHTLY_NEXT_REMOTE": str(url), "GITHUB_ENV": str(env_file), "GIT_TRACE_PACKET": "1"}
                result = subprocess.run(["bash", str(script)], check=True, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
                if url == remote:
                    self.assertRegex(result.stderr, r"ls-remote> ref-prefix refs/heads/")
                return env_file.read_text()

            self.assertEqual(probe(remote), "")
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", "new push"], check=True)
            # The glob passed to ls-remote also matches this suffix on a different branch.
            subprocess.run(git + ["push", "-q", str(remote), f"HEAD:refs/heads/example/{ref}"], check=True)
            self.assertEqual(probe(remote), "")
            subprocess.run(git + ["push", "-q", str(remote), f"HEAD:{ref}"], check=True)
            self.assertEqual(probe(remote), "NEWER_PUSH_WAITING=1\n")
            self.assertEqual(probe(Path(tmp) / "missing.git"), "")

    def test_the_feed_waits_on_no_delta_when_the_deltas_follow_it(self) -> None:
        # The item is written full-only then, so the wait before the Sparkle key stops an unfinished prebuild
        # instead of waiting for it (one-job.sh deltas-join), with the same switch. Why: note-31
        steps = self.job.get("steps") or []
        names = [s.get("name") for s in steps]
        wait = steps[names.index("Wait for the nearest deltas and the notes fetch")]
        generate = steps[names.index("Generate Sparkle appcasts (nightly)")]
        switch = (generate.get("env") or {}).get("NIGHTLY_NEXT_DELTAS_AFTER_FEED")
        self.assertTrue(switch)
        self.assertEqual((wait.get("env") or {}).get("NIGHTLY_NEXT_DELTAS_AFTER_FEED"), switch)
        self.assertIn("deltas-join", run_body(wait))

    def test_the_bash32_parse_runs_beside_the_compile_and_ends_before_secrets(self) -> None:
        # The parse reads no build output, so the compile does not wait for it.
        steps = self.job.get("steps") or []
        names = [str(step.get("name") or "") for step in steps]
        start = names.index("Start the bash 3.2 parse of the signing and notarize scripts")
        join = names.index("Parse signing and notarize scripts with /bin/bash 3.2")
        compile_step = next(i for i, n in enumerate(names) if n.startswith("Build nightly app"))
        webview = names.index("Finish the webview checks before any signing secret")
        self.assertLess(start, compile_step)
        self.assertGreater(join, compile_step)
        self.assertEqual(join, webview + 1)
        self.assertIn("background_build.py start", run_body(steps[start]))
        self.assertIn("bash32-parse", run_body(steps[start]))
        self.assertIn("background_build.py join", run_body(steps[join]))
        self.assertIn("bash32-parse", run_body(steps[join]))
        self.assertNotIn("continue-on-error", steps[join])
        # Before the stray-process check that guards the signing secrets, and before the certificate import.
        self.assertLess(join, names.index("Refuse stray processes before secrets"))
        self.assertLess(join, next(i for i, n in enumerate(names) if n.startswith("Import signing cert")))

    def test_the_language_packs_upload_beside_the_download_and_land_before_the_feed(self) -> None:
        steps = self.job.get("steps") or []
        names = [str(step.get("name") or "") for step in steps]
        start = names.index("Start the language packs beside the download publish")
        download = names.index("Publish the nightly-next download to R2")
        join = names.index("Publish the language packs")
        feed = names.index("Upload nightly-next appcasts to R2")
        self.assertLess(start, download)
        self.assertLess(download, join)
        self.assertLess(join, feed)
        self.assertRegex(run_body(steps[start]), r'background_build\.py"? start .* language-packs -- ')
        self.assertIn("publish-language-packs.sh", run_body(steps[start]))
        self.assertRegex(run_body(steps[join]), r'background_build\.py"? join .* language-packs')
        self.assertNotIn("continue-on-error", steps[join])
        self.assertEqual(steps[start].get("if"), steps[join].get("if"))

    def test_keyless_bases_overlap_notary_then_deltas_use_finished_dmg(self) -> None:
        steps = self.job.get("steps") or []
        names = [str(step.get("name") or "") for step in steps]
        bases = names.index("Start the nearest bases and the notes fetch (no key, no token)")
        start = names.index("Start the nearest deltas and the notes fetch (no key, no token)")
        notarize = names.index("Notarize app ticket through final DMG")
        keychain = names.index("Delete signing keychain after the DMG signature")
        verify = names.index("Verify final DMG artifact")
        join = names.index("Wait for the nearest deltas and the notes fetch")
        self.assertLess(bases, notarize)
        self.assertLess(notarize, keychain)
        self.assertLess(keychain, start)
        self.assertLess(start, verify)
        self.assertLess(verify, join)
        self.assertIn("bases-start", run_body(steps[bases]))
        self.assertEqual(steps[bases].get("if"), steps[start].get("if"))
        step = steps[start]
        self.assertIn("deltas-start", run_body(step))
        self.assertNotIn("steps.notarize-nightly.outputs", step.get("if", ""))
        self.assertEqual((step.get("env") or {}).get("SHOULD_PUBLISH"), "${{ needs.decide.outputs.should_publish }}")

    def test_a_warm_mac_skips_the_zig_package_restore_and_installs_zig_once(self) -> None:
        # "Cache Zig packages" restored 647 MB over the Mac's kept ~/.cache/zig in 69-81 s (runs 43390156751,
        # 43395323737), and "Install compilation dependencies" downloaded ghostty-next's Zig again (20 s) after
        # "Install Zig" had put it in CMUX_VT_ZIG.
        steps = self.job.get("steps") or []
        names = [str(s.get("name") or "") for s in steps]
        probe = names.index("Read whether the kept Zig package cache is complete")
        restore = names.index("Cache Zig packages")
        mark = names.index("Mark the kept Zig package cache complete")
        self.assertLess(probe, restore)
        self.assertLess(names.index("Build the cmux-next source archive"), mark)
        self.assertIn("steps.zig-kept.outputs.kept != 'true'", one_line(steps[restore].get("if")))
        # Restore only: its post-job save uploaded 169 MB in 15-74 s per run (runs 47521795528, 47542281950,
        # 47549413613) into a 10 GB repository cache that evicted it within hours; no restore ever hit it.
        self.assertTrue(steps[restore]["uses"].startswith("actions/cache/restore@"))
        # RC uses the same archive but only NEXT reads and writes the kept-cache marker.
        archive = steps[names.index("Build the cmux-next source archive")]
        self.assertNotIn("continue-on-error", archive)
        # The marker waits for the successful archive step and its warm-cache prerequisites (cmux#77506 widened
        # the mark on feat-cmux-next to include rc alongside nightly-next).
        self.assertIn(
            one_line(steps[mark].get("if")),
            "success() && inputs.nightly_next_unsigned_run == '' && "
            "((needs.decide.outputs.track == 'nightly-next' || needs.decide.outputs.track == 'rc') && "
            "needs.decide.outputs.fast_build != 'true') && !env.LEFT_SLOT",
        )
        key = "zig-packages-${{ hashFiles('ghostty/build.zig.zon', 'ghostty/build.zig.zon.json') }}"
        self.assertEqual(steps[restore]["with"]["key"], key)
        self.assertEqual(steps[probe]["env"]["KEY"], key)
        self.assertEqual(steps[mark]["env"]["KEY"], key)
        split = workflow()["jobs"]["build-nightly-ghostty-cli-helper"]["steps"]
        zig_install_script = (ROOT / "scripts/ci/nightly-steps/inline-03-install-zig.sh").read_text(encoding="utf-8")
        cache = 'export ZIG_TARBALL_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/cmux/zig-tarballs"'
        self.assertLess(zig_install_script.index(cache), zig_install_script.index("./scripts/install-zig-ci.sh"))
        for install_steps in (steps, split):
            install = run_body(next(s for s in install_steps if s.get("name") == "Install Zig"))
            cache = 'export ZIG_TARBALL_CACHE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/cmux/zig-tarballs"'
            self.assertLess(install.index(cache), install.index("./scripts/install-zig-ci.sh"))
        self.assertGreater(int(workflow_jobs.effective_env(None, self.job)["ZIG_DOWNLOAD_BUDGET_SECONDS"]), 480)
        split_restore = next(s for s in split if s.get("name") == "Cache Zig packages")
        self.assertEqual(split_restore["with"], steps[restore]["with"])
        self.assertEqual(one_line(split_restore["if"]), "inputs.nightly_next_unsigned_run == ''")
        deps = one_line(steps[names.index("Install compilation dependencies")]["run"])
        self.assertEqual(deps, "bash scripts/ci/nightly-steps/one-job-compile-deps.sh")
        script = (ROOT / "scripts/ci/nightly-steps/one-job-compile-deps.sh").read_text(encoding="utf-8")
        self.assertIn('if [ -x "${CMUX_VT_ZIG:-}" ]; then', script)
        for command in ("./scripts/install-rust-ci.sh", "ZIG_PUBLISH_ENV=CMUX_VT_ZIG ./scripts/install-zig-ci.sh",
                        "./scripts/download-prebuilt-ghosttykit.sh"):
            self.assertIn(command, script)
        self.assertLess(names.index("Install Zig"), names.index("Install compilation dependencies"))

    def test_the_kept_zig_cache_marker(self) -> None:
        script = ROOT / "scripts/ci/nightly-steps/zig-cache-kept.sh"
        key = "zig-packages-" + "a" * 64
        with tempfile.TemporaryDirectory() as tmp:
            cache, out = Path(tmp) / "zig", Path(tmp) / "out"

            def run(mode: str, value: str) -> str:
                out.write_text("")
                env = {**os.environ, "CMUX_KEPT_ZIG_CACHE": str(cache), "KEY": value, "GITHUB_OUTPUT": str(out)}
                subprocess.run(["bash", str(script), mode], env=env, check=True, capture_output=True, stdin=subprocess.DEVNULL)
                return out.read_text().strip()

            self.assertEqual(run("check", key), "kept=false", "no cache yet")
            (cache / "p").mkdir(parents=True)
            self.assertEqual(run("check", key), "kept=false", "packages but no marker")
            run("mark", key)
            self.assertEqual(run("check", key), "kept=true")
            self.assertEqual(run("check", "zig-packages-" + "b" * 64), "kept=false", "another Ghostty revision")
            self.assertEqual(run("check", "zig-packages-"), "kept=false", "an empty hashFiles")
            run("mark", "zig-packages-")
            self.assertEqual(run("check", key), "kept=true", "an invalid key marks nothing")

    def test_the_published_record_reads_the_one_job(self) -> None:
        needs = {
            "decide": {"result": "success", "outputs": {"track": "nightly-next"}},
            "resolve-nightly-cmux-tui-client": {"result": "success", "outputs": {"build_sha": "a" * 40}},
            "build-nightly-app": {"result": "skipped", "outputs": {}},
            "publish-nightly": {"result": "skipped", "outputs": {}},
            JOB: {"result": "success", "outputs": {"build": "4321", "tag_status": "updated", "daemon_build": "4321",
                                                   "daemon_version": "1.2.3-nightly.4321"}},
        }
        with tempfile.TemporaryDirectory() as tmp:
            record = Path(tmp) / "record.json"
            env = dict(os.environ, NEEDS=json.dumps(needs), RUN_ID="1", RUN_ATTEMPT="1", SHA="b" * 40,
                       RECORD_FILE=str(record))
            subprocess.run([sys.executable, str(ROOT / "scripts/ci/nightly_published_build.py"), "pack"],
                           check=True, env=env, capture_output=True, stdin=subprocess.DEVNULL)
            rec = json.loads(record.read_text())
        self.assertEqual(rec["publish_result"], "success")
        self.assertEqual(rec["publish_build"], "4321")
        self.assertEqual(rec["publish_tag_status"], "updated")
        self.assertEqual(rec["daemon_version"], "1.2.3-nightly.4321")
        self.assertEqual(rec["resolve_build_sha"], "a" * 40)


if __name__ == "__main__":
    unittest.main()
