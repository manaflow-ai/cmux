#!/usr/bin/env python3
"""The next nightly-next run continues a pending notarization from an earlier run.

nightly.yml hands a submission that is still in Apple's queue to later runs as
a recovery artifact. find-nightly-next-recovery.py lists the newer pending
ones, recover-nightly-next-notarization polls them and staples the newest
Accepted one, and publish-nightly publishes it only when this run's own build
was not Accepted. A recovered build must stay above every build on both feeds,
as every nightly-next publication must.
"""

import functools
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
import multiprocessing
import threading
import time

import yaml
sys.path.insert(0, str(Path(__file__).resolve().parent))  # tests/ helpers beside this file (python3 -I adds no script dir)
from nightly_workflow_text import nightly_text  # noqa: E402
import workflow_jobs  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
FINDER = ROOT / "scripts/ci/find-nightly-next-recovery.py"
REPO = "manaflow-ai/cmux"


def feed(path: Path, *builds: int) -> str:
    items = "".join(
        f'<item><enclosure sparkle:version="{b}" url="https://example.invalid/{b}.dmg"/></item>' for b in builds
    )
    path.write_text(
        '<?xml version="1.0"?><rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">'
        f"<channel>{items}</channel></rss>"
    )
    return str(path)


def run(run_id: int, **overrides) -> dict:
    value = {
        "id": run_id,
        "run_attempt": 1,
        "head_branch": "nightly-next",
        "head_sha": f"{run_id:040x}",
        "event": "push",
        "status": "completed",
        "path": ".github/workflows/nightly.yml",
        "head_repository": {"full_name": REPO},
    }
    value.update(overrides)
    return value


def artifacts(*names_expired: tuple[str, bool]) -> dict:
    return {"artifacts": [{"name": n, "expired": e} for n, e in names_expired]}


def find(runs: list[dict], run_artifacts: dict[int, dict], feeds: list[str], current: int = 500, limit: int = 3,
         optional: list[str] = ()):
    with tempfile.TemporaryDirectory() as temp:
        temp_path = Path(temp)
        responses = {f"repos/{REPO}/actions/workflows/nightly.yml/runs": {"workflow_runs": runs}}
        for run_id, value in run_artifacts.items():
            responses[f"repos/{REPO}/actions/runs/{run_id}/artifacts"] = value
        (temp_path / "responses.json").write_text(json.dumps(responses))
        bin_dir = temp_path / "bin"
        bin_dir.mkdir()
        gh = bin_dir / "gh"
        gh.write_text(
            f"#!{sys.executable}\n"
            "import json, sys\n"
            f"responses = json.load(open({str(temp_path / 'responses.json')!r}))\n"
            "assert sys.argv[1] == 'api', sys.argv\n"
            "path = sys.argv[2].split('?')[0]\n"
            "if path not in responses:\n"
            "    sys.exit(f'unexpected gh api {sys.argv[2]}')\n"
            "print(json.dumps(responses[path]))\n"
        )
        gh.chmod(0o755)
        args = [sys.executable, str(FINDER), "--repo", REPO, "--current-run-id", str(current), "--limit", str(limit)]
        for source in feeds:
            args += ["--feed", source]
        for source in optional:
            args += ["--feed-if-present", source]
        env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}")
        return subprocess.run(args, env=env, capture_output=True, text=True)


RECOVERY = "cmux-nightly-notarization-recovery-arm64-"


class FinderTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def test_lists_newer_live_pending_runs_newest_first(self):
        feeds = [feed(self.dir / "next.xml", 49401), feed(self.dir / "main.xml", 49601)]
        runs = [
            run(501),  # newer than this run
            run(499),  # published in-job: no recovery artifact
            run(498),
            run(497),  # its recovery artifact expired
            run(496),  # not above main's feed: neither it nor anything older
            run(495),
            run(493, head_branch="feat-cmux-next"),
            run(492, event="pull_request"),
            run(491, head_repository={"full_name": "fork/cmux"}),
        ]
        run_artifacts = {
            499: artifacts(("cmux-nightly-remote-daemon", False)),
            498: artifacts((RECOVERY + "aaaaaaa", False)),
            497: artifacts((RECOVERY + "bbbbbbb", True)),
            496: artifacts((RECOVERY + "ccccccc", False)),
            495: artifacts((RECOVERY + "ddddddd", False)),
        }
        result = find(runs, run_artifacts, feeds)
        self.assertEqual(result.returncode, 0, result.stderr)
        found = json.loads(result.stdout)
        self.assertEqual(
            found,
            [{"run_id": 498, "run_attempt": 1, "build": "49801", "head_sha": f"{498:040x}", "artifact": RECOVERY + "aaaaaaa"}],
        )

    def test_limit_keeps_the_newest(self):
        feeds = [feed(self.dir / "next.xml", 1)]
        runs = [run(499), run(498), run(497)]
        run_artifacts = {n: artifacts((RECOVERY + f"{n:07d}", False)) for n in (499, 498, 497)}
        result = find(runs, run_artifacts, feeds, limit=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([c["run_id"] for c in json.loads(result.stdout)], [499, 498])

    def test_attempt_is_part_of_the_build(self):
        feeds = [feed(self.dir / "next.xml", 1)]
        result = find([run(499, run_attempt=2)], {499: artifacts((RECOVERY + "a", False))}, feeds)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)[0]["build"], "49902")

    def test_unreadable_feed_fails_closed(self):
        result = find([run(499)], {499: artifacts((RECOVERY + "a", False))}, [str(self.dir / "missing.xml")])
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("cannot read feed", result.stderr)

    def test_a_new_feed_that_does_not_exist_yet_is_skipped(self):
        # cmux NEXT's feed before its first publication (cx-x7hwx).
        feeds = [feed(self.dir / "legacy.xml", 1)]
        result = find([run(499)], {499: artifacts((RECOVERY + "a", False))}, feeds, optional=[str(self.dir / "next" / "missing.xml")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout)[0]["build"], "49901")
        result = find([run(499)], {499: artifacts((RECOVERY + "a", False))}, feeds, optional=[feed(self.dir / "next.xml", 49901)])
        self.assertEqual(json.loads(result.stdout), [])

    def test_nothing_pending_is_an_empty_list(self):
        result = find([run(499)], {499: artifacts()}, [feed(self.dir / "next.xml", 1)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads(result.stdout), [])


def manifest_fixture(directory: Path, **overrides) -> Path:
    dmg = directory / "cmux-nightly-next-macos-arm64.dmg"
    dmg.write_bytes(b"signed dmg")
    import hashlib
    value = {
        "schema": 1,
        "source_run_id": "498",
        "should_publish": True,
        "channel": "nightly",
        "track": "nightly-next",
        "variant": "arm64",
        "release_tag": "nightly-next",
        "build": "49801",
        "build_sha": "c" * 40,
        "tip_sha": "d" * 40,
        "behind": "1",
        "behind_hours": "2",
        "dmg_path": dmg.name,
        "app_path": "cmux-nightly-notarization-recovery-app/cmux NEXT.app",
        "state_path": f"{dmg.name}.notarization.state",
        "immutable_path": "/Users/runner/work/cmux/cmux/cmux-nightly-next-macos-arm64-49801.dmg",
        "dmg_sha256": hashlib.sha256(b"signed dmg").hexdigest(),
        "submission_id": "fixture-id",
    }
    value.update(overrides)
    path = directory / "cmux-nightly-notarization-recovery.json"
    path.write_text(json.dumps(value))
    return path


def check_manifest(directory: Path, **overrides):
    path = manifest_fixture(directory, **overrides)
    return subprocess.run(
        [sys.executable, str(FINDER), "check-manifest", str(path), "--run-id", "498",
         "--channel", "nightly", "--release-tag", "nightly-next", "--dmg-dir", str(directory)],
        capture_output=True, text=True, stdin=subprocess.DEVNULL
    )


class CheckManifestTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.dir = Path(self.temp.name)

    def tearDown(self):
        self.temp.cleanup()

    def test_prints_sourceable_values(self):
        result = check_manifest(self.dir)
        self.assertEqual(result.returncode, 0, result.stderr)
        values = subprocess.run(
            ["bash", "-c", result.stdout + '\nprintf "%s|" "$BUILD" "$BUILD_SHA" "$APP_NAME" "$IMMUTABLE_NAME" "$SUBMISSION_ID"'],
            capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL
        ).stdout
        self.assertEqual(
            values,
            f"49801|{'c' * 40}|cmux-nightly-notarization-recovery-app/cmux NEXT.app|cmux-nightly-next-macos-arm64-49801.dmg|fixture-id|",
        )

    def test_refuses_what_it_cannot_publish(self):
        cases = {
            "an older manifest without the build commit": {"build_sha": None},
            "another run's manifest": {"source_run_id": "497"},
            "main's track": {"track": "nightly", "release_tag": "nightly"},
            "a different DMG": {"dmg_sha256": "0" * 64},
            "an escaping path": {"app_path": "../../etc"},
            "a shell-unsafe submission id": {"submission_id": "x; rm -rf /"},
        }
        for case, overrides in cases.items():
            with self.subTest(case):
                self.assertNotEqual(check_manifest(self.dir, **overrides).returncode, 0)


@functools.lru_cache(maxsize=1)
def workflow() -> dict:
    # Parsed once: nightly.yml is ~8500 lines and 36 callers each parsed it again, which made the file take
    # ~120 s against the changed-test job's 60 s bound (2026-12-08). No caller edits the result.
    return yaml.safe_load(nightly_text())


def step(job: dict, name: str) -> dict:
    return next(s for s in job["steps"] if s.get("name") == name)


# The cmux-infra overlay step (&ci-infra-scripts, #78289, #78580) in every job reads CI_INFRA_READ_TOKEN, a read-only
# token for cmux-infra's scripts/ci: no release secret. The secret checks below read every other step.
OVERLAY_TOKEN = "CI_INFRA_READ_TOKEN"
OVERLAY_STEP = "Run cmux-infra's CI scripts at ci-stable"


def is_overlay(item: dict) -> bool:
    return str(item.get("name", "")).startswith(OVERLAY_STEP) and workflow_jobs.secret_names(item) == {OVERLAY_TOKEN}


def release_secret_names(job: dict) -> set[str]:
    """The secrets JOB's steps and job-level fields read, its cmux-infra overlay step's read token left out (only
    there: a job that reads it anywhere else keeps it)."""
    rest = {key: value for key, value in job.items() if key != "steps"}
    names = workflow_jobs.secret_names(rest)
    for item in job.get("steps") or []:
        if not is_overlay(item):
            names |= workflow_jobs.secret_names(item)
    return names


def run_select(**env: str) -> dict[str, str]:
    job = workflow()["jobs"]["publish-nightly"]
    script = step(job, "Select the build to publish")["run"]
    with tempfile.TemporaryDirectory() as temp:
        output = Path(temp) / "output"
        output.touch()
        full_env = dict(os.environ, GITHUB_OUTPUT=str(output), GITHUB_ENV=str(Path(temp) / "env"), **env)
        result = subprocess.run(["bash", "-c", script], env=full_env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        return dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)


OWN = dict(
    OWN_RESULT="success",
    OWN_TREE="ok",
    OWN_PENDING="",
    OWN_VERIFIED="success",
    OWN_DMG_VERIFIED="success",
    OWN_BUILD="50001",
    OWN_BUILD_SHA="a" * 40,
    OWN_TIP_SHA="b" * 40,
    OWN_BEHIND="0",
    OWN_BEHIND_HOURS="0",
    RECOVERED="",
    RECOVERED_VERIFIED="",
    RECOVERED_RUN_ID="",
    RECOVERED_BUILD="",
    RECOVERED_BUILD_SHA="",
    RECOVERED_TIP_SHA="",
    RECOVERED_BEHIND="",
    RECOVERED_BEHIND_HOURS="",
    REPUBLISHED="",
)
RECOVERED = dict(
    RECOVERED="true",
    RECOVERED_VERIFIED="success",
    RECOVERED_RUN_ID="498",
    RECOVERED_BUILD="49801",
    RECOVERED_BUILD_SHA="c" * 40,
    RECOVERED_TIP_SHA="d" * 40,
    RECOVERED_BEHIND="1",
    RECOVERED_BEHIND_HOURS="2",
)


class WorkflowTests(unittest.TestCase):
    def test_recovery_jobs_run_only_for_published_nightly_next(self):
        jobs = workflow()["jobs"]
        for name in ("find-nightly-next-recovery", "recover-nightly-next-notarization"):
            self.assertIn(name, jobs)
            condition = jobs[name]["if"]
            self.assertIn("needs.decide.outputs.track == 'nightly-next'", condition, name)
            self.assertIn("needs.decide.outputs.should_publish == 'true'", condition, name)
            self.assertIn("needs.decide.outputs.no_publish != 'true'", condition, name)
        self.assertIn("needs.find-nightly-next-recovery.outputs.found == 'true'", jobs["recover-nightly-next-notarization"]["if"])
        # The Sparkle and notary secrets come from release-next on nightly-next.
        self.assertEqual(workflow_jobs.resolve(jobs["recover-nightly-next-notarization"]).environment,
                         {"name": "${{ needs.decide.outputs.environment }}"})
        # The finder only reads the routing App key for its owned pick (ci-routing-agent), no release secret; the
        # token spread (#64981) also hands it the cmux-bot App and the quota pool's read tokens.
        self.assertEqual(workflow_jobs.resolve(jobs["find-nightly-next-recovery"]).environment,
                         {"name": "ci-routing-agent", "deployment": False})
        self.assertEqual(release_secret_names(jobs["find-nightly-next-recovery"]), {"GLAEDA_ROUTE_APP_KEY", "CMUX_BOT_APP_KEY"})
        # #69078 reverted #64981's quota-pool read tokens here: the routing App, then cmux-bot.
        recover_text = json.dumps(jobs["recover-nightly-next-notarization"])
        self.assertNotIn("CF_R2_", recover_text)
        self.assertFalse(workflow_jobs.reads_secret(jobs["recover-nightly-next-notarization"],
                                                    "SPARKLE_PRIVATE_KEY", "NIGHTLY_SPARKLE_PRIVATE_KEY"))
        self.assertIn("nightly-next-guard.py appcast", recover_text)
        self.assertIn("CMUX_NOTARY_CONTINUE_STATE", recover_text)

    def test_publish_takes_every_build_detail_from_the_selected_source(self):
        job = workflow()["jobs"]["publish-nightly"]
        self.assertIn("recover-nightly-next-notarization", job["needs"])
        credential_indices = [index for index, item in enumerate(job["steps"])
                              if workflow_jobs.secret_names(item) and not is_overlay(item)]
        self.assertTrue(credential_indices, "publication must have a credentialed step to guard")
        tooling_index = job["steps"].index(step(job, "Checkout publication tooling at the workflow commit"))
        jit_route = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-secret-nightly' }}"
        if job["runs-on"] == jit_route:
            # cmux#80769: the one-job secret VM publishes without using the signer.
            for claim in ("Hold the whole Mac before any credential", "Hold the signing slot before any credential",
                          "claim-gate", "signing-runner-claim.sh"):
                self.assertNotIn(claim, yaml.safe_dump(job))
            self.assertLess(tooling_index, min(credential_indices))
            self.assertLess(job["steps"].index(step(job, "Select the build to publish")), min(credential_indices))
        else:
            # Older product revisions still run this publisher on an owned signing Mac.
            # Retain both generations of the claim names and their credential-order checks.
            gate = next(s for s in job["steps"] if s.get("name") in ("Hold the signing slot before any credential",
                                                                    "Hold the whole Mac before any credential"))
            gate_index = job["steps"].index(gate)
            self.assertEqual(gate_index, 0)
            helper_index = next(i for i, s in enumerate(job["steps"])
                                if s.get("name") in ("Claim the signing slot", "Claim the whole Mac for signing"))
            self.assertGreater(helper_index, tooling_index)
            self.assertLess(gate_index, min(credential_indices))
            self.assertLess(helper_index, min(credential_indices))
        self.assertEqual(step(job, "Select the build to publish")["id"], "source")
        text = yaml.safe_dump(job)
        for stale in (
            "needs.resolve-nightly-cmux-tui-client.outputs.build_sha",
            "needs.resolve-nightly-cmux-tui-client.outputs.build_short_sha",
            "needs.resolve-nightly-cmux-tui-client.outputs.tip_sha",
            "needs.resolve-nightly-cmux-tui-client.outputs.behind",
            "needs.build-nightly-app.outputs.daemon_build",
            "NOTES_HEAD: ${{ needs.decide.outputs.head_sha }}",
        ):
            occurrences = [line for line in text.splitlines() if stale in line and "OWN_" not in line]
            self.assertEqual(occurrences, [], stale)
        self.assertNotIn("NIGHTLY_BUILD", workflow_jobs.resolve(job).env)
        self.assertIn("NOTES_HEAD: ${{ steps.source.outputs.build_sha }}", text)
        # A recovered build can predate this workflow's script arguments (run
        # 38855116561), so the tooling comes from the workflow's own commit.
        tooling = step(job, "Checkout publication tooling at the workflow commit")["with"]
        self.assertEqual(tooling["ref"], "${{ github.sha }}")
        self.assertIn('"$PUBLISH_TOOLING/ci/nightly_version.py"', step(job, "Recheck the recovered build against both feeds")["run"])
        for moved in ("scripts/ci/nightly_version.py", "scripts/ci/nightly_release_notes.py", "scripts/ci/nightly-next-guard.py",
                      "scripts/prune_nightly_release_assets.py", "scripts/ci/publish-release-assets.py",
                      "scripts/ci/finalize-release.py", "scripts/ci/upload-r2-object.py", "scripts/ci/update-release-tag.py"):
            self.assertNotIn(moved, text, f"publish-nightly must run {moved} from $PUBLISH_TOOLING")
        self.assertEqual(job["outputs"]["source"], "${{ steps.source.outputs.source }}")

    def test_publish_runs_for_an_accepted_own_or_recovered_build(self):
        condition = workflow()["jobs"]["publish-nightly"]["if"]
        self.assertTrue(
            condition.startswith("always() && !cancelled() && needs.decide.result == 'success' && ")
            or condition.startswith("always() && !cancelled() && needs.decide.outputs.rc_dry_run != 'true' && needs.decide.result == 'success' && "),
            condition,
        )
        self.assertIn(
            "((needs.build-sign-notarize-nightly.result == 'success' && needs.build-sign-notarize-nightly.outputs.notary_pending != 'true' && needs.verify-signed-nightly.result == 'success' && needs.verify-final-dmg-nightly.result == 'success') || (needs.recover-nightly-next-notarization.outputs.accepted == 'true' && needs.verify-recovered-nightly-next.result == 'success') || needs.republish-nightly-next.result == 'success')",
            condition,
        )
        needs = workflow()["jobs"]["publish-nightly"]["needs"]
        self.assertNotIn("visual-gate-nightly", needs)
        self.assertNotIn("visual-gate-nightly-verdict", needs)
        # NIGHTLY_NEXT_TREE_AT_INSTALL: a build that started before its tree published (or a
        # resumed one) is this run's source only after await-nightly-tree-marker passed
        # (main's G5, moved into the run): the selection step reads it as OWN_TREE.
        job = workflow()["jobs"]["publish-nightly"]
        self.assertIn("await-nightly-tree-marker", job["needs"])
        own_tree = step(job, "Select the build to publish")["env"]["OWN_TREE"]
        self.assertIn("needs.await-nightly-tree-marker.result == 'success'", own_tree)
        self.assertIn("inputs.nightly_next_unsigned_run == ''", own_tree)
        build_outputs = workflow()["jobs"]["build-nightly-app"]["outputs"]
        self.assertIn("steps.resume.outputs.cmux_tui_commit", build_outputs["cmux_tui_commit"])

    def test_an_unmarked_own_build_is_never_the_source(self):
        with self.assertRaises(AssertionError):
            run_select(**dict(OWN, OWN_TREE="unmarked"))
        both = dict(OWN, **RECOVERED, OWN_TREE="unmarked")
        self.assertEqual(run_select(**both)["source"], "recovered")

    def test_select_prefers_this_run_s_accepted_build(self):
        self.assertEqual(run_select(**OWN)["source"], "own")
        both = dict(OWN, **RECOVERED)
        selected = run_select(**both)
        self.assertEqual(selected["source"], "own")
        self.assertEqual(selected["build_sha"], "a" * 40)

    def test_select_publishes_the_recovered_build_when_this_one_is_pending_or_failed(self):
        # A build whose secret-free verify job failed is not published either.
        for own in (dict(OWN, OWN_PENDING="true"), dict(OWN, OWN_RESULT="failure"), dict(OWN, OWN_RESULT="skipped"),
                    dict(OWN, OWN_VERIFIED="failure"),
                    dict(OWN, OWN_DMG_VERIFIED="failure")):
            selected = run_select(**dict(own, **RECOVERED))
            self.assertEqual(selected["source"], "recovered")
            self.assertEqual(selected["build"], "49801")
            self.assertEqual(selected["build_sha"], "c" * 40)
            self.assertEqual(selected["build_short_sha"], "c" * 7)
            self.assertEqual(selected["tip_sha"], "d" * 40)
            self.assertEqual(selected["behind"], "1")
            self.assertEqual(selected["behind_hours"], "2")
            self.assertEqual(selected["variant_pattern"], "cmux-nightly-recovered-variant-*")
            self.assertEqual(selected["tested_pattern"], "cmux-nightly-recovered-tested-*")

    def test_select_refuses_with_nothing_accepted(self):
        with self.assertRaises(AssertionError):
            run_select(**dict(OWN, OWN_PENDING="true"))
        # A recovered build that its verify job did not launch is not published.
        with self.assertRaises(AssertionError):
            run_select(**dict(OWN, OWN_PENDING="true", **dict(RECOVERED, RECOVERED_VERIFIED="failure")))

    def test_recovered_publication_skips_deltas_and_note_signing(self):
        jobs = workflow()["jobs"]
        for name in ("generate-nightly-deltas", "sign-release-notes"):
            self.assertIn("needs.published-build.outputs.publish_source != 'recovered'", jobs[name]["if"], name)

    def test_an_ordinary_publication_publishes_its_release_notes(self):
        # Without a status function in its `if`, GitHub skips a job when any job
        # it needs, directly or through others, was skipped. An ordinary
        # publication skips the recovery job, so the notes jobs never ran and
        # every publish reopened the failure issue (cx-urd.28).
        jobs = workflow()["jobs"]

        def ancestors(name):
            needs = jobs[name].get("needs", [])
            found = set()
            for need in [needs] if isinstance(needs, str) else needs:
                found |= {need} | ancestors(need)
            return found

        for name in ("sign-release-notes", "publish-release-notes"):
            self.assertIn("recover-nightly-next-notarization", ancestors(name), name)
            self.assertTrue(jobs[name]["if"].startswith("!cancelled() && "), jobs[name]["if"])
            self.assertIn("needs.published-build.outputs.publish_result == 'success'", jobs[name]["if"], name)

    def test_recovery_artifact_carries_what_publication_needs(self):
        job = workflow()["jobs"]["build-sign-notarize-nightly"]
        prepare = step(job, "Prepare pending notarization recovery artifact")["run"]
        for key in ("build_sha", "tip_sha", "behind", "behind_hours"):
            self.assertRegex(prepare, rf'"{key}":')
        upload = step(job, "Upload pending notarization recovery artifact")["with"]["path"]
        self.assertIn("remote-daemon-assets/cmuxd-remote-*", upload)
        self.assertIn("recovery-source-archive", upload)


def job_runs(name: str, results: dict, outputs: dict) -> bool:
    """Whether GitHub would run job `name` after jobs that ended with `results`
    and set `outputs`, from its real `if` (the subset of the expression
    language nightly.yml uses: always/cancelled/contains, ==, !=, !, &&, ||)."""
    job = workflow()["jobs"][name]
    needs = job["needs"]
    expr = job["if"]
    expr = expr.replace("always()", "True").replace("cancelled()", "False")
    expr = re.sub(r"contains\(needs\.\*\.result, '(\w+)'\)", lambda m: repr(m.group(1) in [results[n] for n in needs]), expr)
    expr = re.sub(r"needs\.([\w-]+)\.outputs\.([\w-]+)", lambda m: repr(outputs.get(m.group(1), {}).get(m.group(2), "")), expr)
    expr = re.sub(r"needs\.([\w-]+)\.result", lambda m: repr(results[m.group(1)]), expr)
    expr = re.sub(r"!(?!=)", " not ", expr).replace("&&", " and ").replace("||", " or ")
    return eval(expr, {"__builtins__": {}}, {})


class FailureIssueTests(unittest.TestCase):
    """The nightly-next failure issue opens on a failed publication and closes
    on the next good one. A recovered publication skips its deltas and notes on
    purpose, so it must not open the issue or keep it open (cx-urd.69)."""

    OUTPUTS = {"decide": {"should_publish": "true", "track": "nightly-next"}, "publish-nightly": {"tag_status": "updated"}}

    # The loop run builds, signs and publishes the feed and the GitHub release, then dispatch-published-in asks for
    # a run-scoped run of the rest of the tail (nightly_next_post_publish), which reads the published build from
    # published-build (cross_run, run_tail). Each run has its own report and close jobs: the issue opens if either
    # reports and closes if either closes.
    PUSH_JOBS = ("runner-preflight", "decide", "build-nightly-ghostty-cli-helper", "build-nightly-app", "build-nightly-remote-daemon",
                 "resolve-nightly-cmux-tui-client", "admit-nightly-next-source", "prepare-nightly-variant",
                 "build-sign-notarize-nightly",
                 "verify-signed-nightly", "verify-final-dmg-nightly", "verify-recovered-nightly-next",
                 "republish-nightly-next", "publish-nightly", "publish-nightly-next-github", "dispatch-published-in",
                 "nightly-next-variant-from-r2")
    TAIL_JOBS = ("published-build", "generate-nightly-deltas", "republish-nightly-deltas", "sign-release-notes",
                 "publish-release-notes")

    def publication(self, source, **results):
        outcome = dict.fromkeys(self.PUSH_JOBS + self.TAIL_JOBS, "success")
        outcome["republish-nightly-next"] = "skipped"
        outcome["nightly-next-variant-from-r2"] = "skipped"
        if source == "own":
            outcome["verify-recovered-nightly-next"] = "skipped"
        if source == "recovered":
            outcome.update({"generate-nightly-deltas": "skipped", "sign-release-notes": "skipped", "publish-release-notes": "skipped"})
        outcome.update(results)
        decide = self.OUTPUTS["decide"]
        published = dict(self.OUTPUTS["publish-nightly"], source=source)
        publish_outputs = {f"publish_{key}": value for key, value in published.items()}
        # The loop run: published-build passes its own jobs through (run_tail false), and the rest of the tail skips.
        push = {name: outcome[name] for name in self.PUSH_JOBS}
        push["nightly-next-one"] = "skipped"  # NIGHTLY_NEXT_ONE_JOB unset
        push["early-nightly-webviews"] = "skipped"  # one-job mode only
        push["admit-nightly-next-source"] = "skipped"  # one-job mode only (decide.one_job == 'true')
        push.update(dict.fromkeys(self.TAIL_JOBS, "skipped"))
        if decide.get("should_publish") == "true" and push["publish-nightly"] == "success":
            push["published-build"] = outcome["published-build"]
        own = dict(decide, cross_run="", run_tail="false", publish_result=push["publish-nightly"], **publish_outputs) \
            if push["published-build"] == "success" else {}
        push_outputs = {"decide": decide, "publish-nightly": published, "published-build": own}
        if not own:
            push["publish-nightly-next-github"] = "skipped"
        if not job_runs("dispatch-published-in", push, push_outputs):
            push["dispatch-published-in"] = "skipped"
        reports = job_runs("report-nightly-failure", push, push_outputs)
        closes = job_runs("close-nightly-failure-issue", push, push_outputs)
        if push["dispatch-published-in"] == "success":
            dispatch_needs = workflow()["jobs"]["dispatch-published-in"]["needs"]
            record = dict(decide, cross_run="true", run_tail="true", publish_result=push["publish-nightly"],
                          push_clean="false" if any(push[n] in ("failure", "cancelled") for n in dispatch_needs) else "true",
                          **publish_outputs)
            tail = dict.fromkeys((*self.PUSH_JOBS, "nightly-next-one", "early-nightly-webviews",
                                 "admit-nightly-next-source"), "skipped")
            tail.update({name: outcome[name] for name in self.TAIL_JOBS})
            reports |= job_runs("report-nightly-failure", tail, {"published-build": record})
            closes |= job_runs("close-nightly-failure-issue", tail, {"published-build": record})
        return reports, closes

    def test_preflight_failure_owns_its_incident(self):
        if "runner-preflight" not in workflow()["jobs"]["report-nightly-failure"]["needs"]:
            self.assertEqual(workflow()["jobs"]["decide"]["needs"], "runner-preflight")
            return
        self.assertEqual(self.publication("own", **{"runner-preflight": "failure", "publish-nightly": "skipped"}),
                         (False, False))

    def test_compatibility_artifact_failure_reaches_the_incident(self):
        jobs = workflow()["jobs"]
        if "nightly-next-variant-from-r2" in jobs["published-build"]["needs"]:
            self.assertNotIn("nightly-next-one", jobs["publish-nightly-next-github"]["needs"])
            return
        self.assertEqual(self.publication("own", **{"nightly-next-variant-from-r2": "failure"}), (True, False))

    def test_a_loop_run_dispatches_its_tail_and_closes_only_there(self):
        # The loop run never closes the issue itself: its notes and deltas run in the dispatched run.
        self.assertIn("dispatch-published-in", workflow()["jobs"]["report-nightly-failure"]["needs"])
        self.assertEqual(self.publication("own"), (False, True))
        self.assertEqual(self.publication("own", **{"dispatch-published-in": "failure"}), (True, False))
        # A failed GitHub release in the loop run keeps the tail run from closing the issue (push_clean).
        self.assertEqual(self.publication("own", **{"publish-nightly-next-github": "failure"})[1], False)

    def test_a_recovered_publication_closes_the_issue(self):
        self.assertEqual(self.publication("recovered"), (False, True))

    def test_an_ordinary_publication_closes_the_issue(self):
        self.assertEqual(self.publication("own"), (False, True))

    def test_an_ordinary_publication_without_its_notes_reports(self):
        self.assertEqual(self.publication("own", **{"sign-release-notes": "failure", "publish-release-notes": "skipped"}), (True, False))
        self.assertEqual(self.publication("own", **{"sign-release-notes": "skipped", "publish-release-notes": "skipped"}), (True, False))

    def test_a_recovered_publication_after_this_run_s_build_failed_reports(self):
        # publish-nightly also publishes a recovered build when this run's own
        # build failed; closing then would race the report of that failure.
        self.assertEqual(self.publication("recovered", **{"build-sign-notarize-nightly": "failure"}), (True, False))
        self.assertEqual(self.publication("recovered", **{"build-nightly-app": "failure", "build-sign-notarize-nightly": "skipped"}), (True, False))

    def test_a_failed_republish_fetch_reports(self):
        # publish-nightly is skipped then, and nothing else failed.
        self.assertIn("republish-nightly-next", workflow()["jobs"]["report-nightly-failure"]["needs"])
        self.assertEqual(self.publication("recovered", **{"republish-nightly-next": "failure", "publish-nightly": "skipped"})[0],
                         True)

    def test_a_recovered_publication_that_failed_its_delta_republish_reports(self):
        self.assertEqual(self.publication("recovered", **{"republish-nightly-deltas": "failure"}), (True, False))

    def test_an_already_published_recovered_build_neither_reports_nor_closes(self):
        # Another run published this build and owns the issue; this run's
        # no-op moved no marker (tag_status empty) and republished nothing.
        outcome = {"republish-nightly-deltas": "skipped"}
        self.OUTPUTS = {"decide": self.OUTPUTS["decide"], "publish-nightly": {"tag_status": "", "already_published": "true"}}
        self.assertEqual(self.publication("recovered", **outcome), (False, False))

    def test_a_refused_publication_reports_and_never_closes(self):
        self.OUTPUTS = {"decide": self.OUTPUTS["decide"],
                        "publish-nightly": {"tag_status": "", "already_published": "true", "refused": "true",
                                            "refusal_reason": "NIGHTLY_NEXT_WRITER read live is unreadable: HTTP 403"}}
        outcome = {"republish-nightly-deltas": "skipped", "sign-release-notes": "skipped", "publish-release-notes": "skipped"}
        self.assertEqual(self.publication("own", **outcome), (True, False))

    def test_a_deliberate_stand_down_neither_reports_nor_closes(self):
        self.OUTPUTS = {"decide": self.OUTPUTS["decide"],
                        "publish-nightly": {"tag_status": "", "already_published": "true", "refused": "true"}}
        outcome = {"republish-nightly-deltas": "skipped", "sign-release-notes": "skipped", "publish-release-notes": "skipped"}
        self.assertEqual(self.publication("own", **outcome), (False, False))

    def test_an_already_published_own_build_neither_reports_nor_closes(self):
        outcome = {"republish-nightly-deltas": "skipped", "sign-release-notes": "skipped",
                   "publish-release-notes": "skipped"}
        self.OUTPUTS = {"decide": self.OUTPUTS["decide"],
                        "publish-nightly": {"tag_status": "", "already_published": "true"}}
        self.assertEqual(self.publication("own", **outcome), (False, False))
        for result in ("failure", "cancelled"):
            with self.subTest(result=result):
                self.assertEqual(self.publication("own", **dict(outcome, **{"build-nightly-app": result})),
                                 (True, False))
        self.OUTPUTS["publish-nightly"]["tag_status"] = "stale"
        self.assertEqual(self.publication("own", **outcome), (True, False))


def run_recheck(build: int, next_builds: tuple, legacy_builds: tuple = (), classic_builds: tuple = (),
                *, source: str = "recovered", track: str = "nightly-next", attempt: int = 1):
    """Apply the workflow gate, then run its real recheck against local feeds.

    A local publication marker stands in for the later mutable feed writes;
    it must remain absent when the locked recheck refuses an older build.
    """
    recheck = step(workflow()["jobs"]["publish-nightly"], "Recheck the recovered build against both feeds")
    condition = recheck["if"].replace("steps.source.outputs.source", repr(source))
    condition = condition.replace("needs.decide.outputs.track", repr(track)).replace("||", "or")
    # Shared with nightly-next-one, whose steps also skip once its run left the push slot (LEFT_SLOT, unset here).
    condition = condition.replace(" && !env.LEFT_SLOT", "")
    script = recheck["run"] if eval(condition, {"__builtins__": {}}, {}) else ":"
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        for name, builds in (("next", next_builds), ("legacy", legacy_builds), ("classic", classic_builds)):
            (work / name).mkdir()
            for appcast in ("appcast.xml", "appcast-arm64.xml", "appcast-x86_64.xml"):
                feed(work / name / appcast, *builds)
        script = script.replace("https://files.cmux.com/nightly", str(work / "classic"))
        output = work / "output"
        output.touch()
        env = dict(
            os.environ,
            NIGHTLY_BUILD=str(build),
            TRACK=track,
            NIGHTLY_NEXT_FEED_BASE=str(work / "next"),
            NIGHTLY_NEXT_LEGACY_FEED_BASE=str(work / "legacy"),
            GITHUB_OUTPUT=str(output),
            GITHUB_RUN_ATTEMPT=str(attempt),
            PUBLISH_TOOLING=str(ROOT / "scripts"),
        )
        result = subprocess.run(["bash", "-c", script], cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        result.output = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)  # type: ignore[attr-defined]
        publication = work / "published-build"
        if result.returncode == 0 and result.output.get("already_published") != "true":
            publication.write_text(str(build))
        result.published_build = publication.read_text() if publication.exists() else None  # type: ignore[attr-defined]
        return result


class RecheckTests(unittest.TestCase):
    """Two runs can take the same recovered build (run 38689026338 and its
    continuation 38689412336). The second one finds its build already on the
    feed: that ends its publication as a no-op, not as a failure, while a build
    below the feed still fails."""

    def test_an_older_own_build_cannot_publish_after_a_newer_run(self):
        # Own build 49801 passed its early version check, then spent time in
        # signing/notarization while another run published build 49901. Builds run
        # side by side and publication is latest-wins, so that is a quiet no-op,
        # never a publication and never a failure (run 40825878411).
        # The one feed (cmux NIGHTLY's, hq#7156); the retired NEXT-identity feed is not read.
        for feeds in (((49901,), (), ()),):
            with self.subTest(feeds=feeds):
                result = run_recheck(49801, *feeds, source="own")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.output.get("superseded"), "true")
                self.assertEqual(result.output.get("already_published"), "true")
                self.assertIn("::notice title=Superseded::", result.stdout)
                self.assertIsNone(result.published_build)

    def test_a_newer_classic_nightly_never_supersedes_a_next_build(self):
        # Run 41815641855: classic NIGHTLY published 4181616539301 while NEXT build 4181564185501 was
        # notarizing, and the NEXT publication ended "superseded" with nothing published.
        for source in ("own", "recovered"):
            with self.subTest(source=source):
                result = run_recheck(49801, (49701,), (49601,), (49901,), source=source)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotEqual(result.output.get("superseded"), "true")
                self.assertEqual(result.published_build, "49801")

    def test_an_own_build_above_every_feed_can_publish(self):
        result = run_recheck(49801, (49701,), (49601,), (49501,), source="own")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.published_build, "49801")

    def test_an_own_build_already_published_by_another_run_writes_nothing(self):
        result = run_recheck(49801, (49801,), source="own")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("already_published"), "true")
        self.assertIsNone(result.published_build)

    def test_retry_of_a_newer_superseded_build_still_writes_nothing(self):
        result = run_recheck(49801, (49901,), source="own", attempt=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("superseded"), "true")
        self.assertIsNone(result.published_build)

    def test_classic_recovered_retry_keeps_its_already_published_no_op(self):
        result = run_recheck(49801, (49801,), track="nightly", attempt=2)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("already_published"), "true")
        self.assertIsNone(result.published_build)

    def test_classic_own_publication_keeps_its_existing_routing(self):
        result = run_recheck(49801, (49901,), source="own", track="nightly")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.published_build, "49801")

    def test_classic_recovered_publication_keeps_its_floor_check(self):
        result = run_recheck(49801, (49901,), track="nightly")
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIsNone(result.published_build)

    def test_a_build_above_every_feed_publishes(self):
        result = run_recheck(49801, (49701,), (49601,), (49501,))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotEqual(result.output.get("already_published"), "true")

    def test_a_build_another_run_already_published_is_a_no_op(self):
        result = run_recheck(49801, (49701, 49801), (49601,), (49501,))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("already_published"), "true")
        self.assertIn("already published", result.stdout)

    def test_a_nightly_next_build_below_a_feed_is_superseded_not_a_failure(self):
        for feeds in (((49901,), (), ()), ((49901,), (), (49601,)), ((49801, 49901), (), ())):
            with self.subTest(feeds=feeds):
                result = run_recheck(49801, *feeds)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.output.get("superseded"), "true", feeds)
                self.assertIsNone(result.published_build)

    def test_a_classic_build_below_a_feed_still_fails(self):
        for feeds in (((49901,), (), ()), ((49801,), (49601,), (49901,)), ((49801, 49901), (), ())):
            with self.subTest(feeds=feeds):
                result = run_recheck(49801, *feeds, track="nightly", source="recovered")
                self.assertNotEqual(result.returncode, 0, feeds)
                self.assertNotEqual(result.output.get("already_published"), "true", feeds)

    def test_a_superseded_build_is_refused_for_every_later_job_without_a_failure_reason(self):
        job = workflow()["jobs"]["publish-nightly"]
        self.assertEqual(job["outputs"]["refused"],
                         "${{ steps.gate.outputs.refused == 'true' || steps.recheck.outputs.superseded == 'true' || steps.upload_next_appcasts.outputs.publication_refused == 'true' }}")
        self.assertEqual(job["outputs"]["refusal_reason"], "${{ steps.gate.outputs.refusal_reason }}")
        report = workflow()["jobs"]["report-nightly-failure"]["if"]
        self.assertIn("needs.publish-nightly.outputs.refusal_reason != ''", report)

    def test_an_already_published_build_skips_every_later_publication_step(self):
        steps = workflow()["jobs"]["publish-nightly"]["steps"]
        names = [s.get("name") for s in steps]
        recheck = names.index("Recheck the recovered build against both feeds")
        self.assertEqual(steps[recheck].get("id"), "recheck")
        for later in steps[recheck + 1:]:
            if later.get("name") in ("Release the nightly-next publish lease",
                                     "Wipe this job's credentials and files from the owned Mac"):
                continue  # the lease taken before the recheck, and the owned Mac's wipe, run whatever it found
            self.assertIn("steps.recheck.outputs.already_published != 'true'", later.get("if", ""), later.get("name"))

    def test_an_already_published_build_republishes_no_deltas(self):
        outcome = dict.fromkeys(workflow()["jobs"]["republish-nightly-deltas"]["needs"], "success")
        outcome["generate-nightly-deltas"] = "skipped"
        outputs = {"decide": {"should_publish": "true", "track": "nightly-next"},
                   "publish-nightly": {"source": "recovered", "already_published": "true"}}
        self.assertFalse(job_runs("republish-nightly-deltas", outcome, outputs))

    def test_an_already_published_own_build_publishes_no_release_notes(self):
        for name in ("sign-release-notes", "publish-release-notes"):
            with self.subTest(job=name):
                outcome = dict.fromkeys(workflow()["jobs"][name]["needs"], "success")
                # The notes jobs read the published build from published-build (scripts/ci/nightly_published_build.py).
                outputs = {"published-build": {"should_publish": "true", "track": "nightly-next", "publish_result": "success",
                                               "publish_source": "own", "publish_already_published": "true",
                                               "run_tail": "true"},
                           "sign-release-notes": {}}
                self.assertFalse(job_runs(name, outcome, outputs))
                outputs["published-build"]["publish_already_published"] = ""
                self.assertTrue(job_runs(name, outcome, outputs))

    def test_the_recheck_holds_the_release_tag_publication_lock(self):
        # Classic and RC: the release tag's shared group. nightly-next: a group of its own run, and
        # the R2 lease taken before the recheck (a shared group cancelled a waiting publish).
        job = workflow()["jobs"]["publish-nightly"]
        lock = job["concurrency"]
        self.assertEqual(lock["group"], "release-publish-${{ needs.decide.outputs.release_tag }}"
                         "${{ needs.decide.outputs.track == 'nightly-next' && format('-run-{0}', github.run_id) || '' }}")
        self.assertFalse(lock["cancel-in-progress"])
        names = [s.get("name") for s in job["steps"]]
        self.assertLess(names.index("Take the nightly-next publish lease"),
                        names.index("Recheck the recovered build against both feeds"))


def run_continue_step(notary: str) -> subprocess.CompletedProcess[str]:
    """Run the real continuation step against one candidate that
    find-nightly-next-recovery staged under recovery/498/, with the manifest
    check, the feed check and notarize-nightly-dmg.sh stubbed. The stub
    notarizer reports Apple's verdict and exits as `notary` says. No gh stub:
    the signer job makes no GitHub call (RFD 0217)."""
    script = step(workflow()["jobs"]["recover-nightly-next-notarization"], "Continue the newest accepted pending notarization")["run"]
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        app_tar = work / "app.tar.gz"
        (work / "app" / "cmux NEXT.app").mkdir(parents=True)
        subprocess.run(["tar", "-C", str(work / "app"), "-czf", str(app_tar), "."], check=True)
        bin_dir = work / "bin"
        ci = work / "scripts/ci"
        bin_dir.mkdir()
        ci.mkdir(parents=True)
        (work / "recovery/498").mkdir(parents=True)
        shutil.copy(app_tar, work / "recovery/498/cmux-nightly-notarization-recovery-app.tar.gz")
        stubs = {
            bin_dir / "gh": "echo 'the signer job made a gh call' >&2; exit 97\n",
            ci / "find-nightly-next-recovery.py": (
                "printf '%s\\n' BUILD=49801 BUILD_SHA=c TIP_SHA=d BEHIND=1 BEHIND_HOURS=2 SUBMISSION_ID=fixture-id "
                "STATE_NAME=state 'APP_NAME=\"cmux-nightly-notarization-recovery-app/cmux NEXT.app\"' "
                "DMG_NAME=next.dmg IMMUTABLE_NAME=next-49801.dmg\n"
            ),
            ci / "nightly_version.py": "exit 0\n",
            ci / "nightly_next_canary_mode.py": "exit 0\n",
            ci / "notarize-nightly-dmg.sh": (
                'case "$FIXTURE_NOTARY" in\n'
                '  accepted-then-failed) echo notary_status=Accepted >> "$GITHUB_OUTPUT"; exit 1 ;;\n'
                '  invalid) echo notary_status=Invalid >> "$GITHUB_OUTPUT"; exit 1 ;;\n'
                '  unreadable) exit 1 ;;\n'
                'esac\n'
            ),
        }
        for path, body in stubs.items():
            path.write_text("#!/usr/bin/env bash\n" + body)
            path.chmod(0o755)
        (bin_dir / "python3").write_text(f'#!/usr/bin/env bash\ncase "$1" in\n  scripts/ci/*) exec bash "$@" ;;\nesac\nexec {sys.executable} "$@"\n')
        (bin_dir / "python3").chmod(0o755)
        env = dict(
            os.environ,
            PATH=f"{bin_dir}:{os.environ['PATH']}",
            FIXTURE_NOTARY=notary,
            CANDIDATES=json.dumps([{"run_id": 498, "artifact": RECOVERY + "aaaaaaa"}]),
            GITHUB_REPOSITORY=REPO,
            GITHUB_OUTPUT=str(work / "output"),
            GITHUB_ENV=str(work / "env"),
            GITHUB_STEP_SUMMARY=str(work / "summary"),
            NIGHTLY_NEXT_FEED_BASE="https://example.invalid/next",
            NIGHTLY_NEXT_LEGACY_FEED_BASE="https://example.invalid/legacy",
            CHANNEL="nightly",
            SIGN_CHANNEL="next",
            CHANNEL_RELEASE_TAG="nightly-next",
        )
        result = subprocess.run(["bash", "-c", script], cwd=work, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        result.output = (work / "output").read_text()  # type: ignore[attr-defined]
        return result


def run_stage_step(refuse: str = "") -> tuple[subprocess.CompletedProcess[str], Path, str]:
    """Run find-nightly-next-recovery's staging step for candidates 498 and 499
    with gh and the lineage check stubbed; the lineage check refuses the build
    SHA in `refuse`. Returns the result, a copy of the staged dir and the
    step's output."""
    script = step(workflow()["jobs"]["find-nightly-next-recovery"], "Stage the pending notarizations for the signer")["run"]
    temp = Path(tempfile.mkdtemp())
    work = temp / "work"
    bin_dir = temp / "bin"
    ci = work / "scripts/ci"
    bin_dir.mkdir(parents=True)
    ci.mkdir(parents=True)
    stubs = {
        bin_dir / "gh": 'dir="${@: -1}"; mkdir -p "$dir"; echo app > "$dir/cmux-nightly-notarization-recovery-app.tar.gz"\n',
        ci / "find-nightly-next-recovery.py": 'run="${4:?}"; printf "%s\\n" "BUILD=4980${run: -1}" "BUILD_SHA=sha$run"\n',
        ci / "nightly-next-recovery-lineage.sh": f'[ "$3" = {refuse!r} ] && {{ echo "refuse fixture"; exit 1; }}; echo ok\n',
    }
    for path, body in stubs.items():
        path.write_text("#!/usr/bin/env bash\n" + body)
        path.chmod(0o755)
    (bin_dir / "python3").write_text(f'#!/usr/bin/env bash\ncase "$1" in\n  scripts/ci/*) exec bash "$@" ;;\nesac\nexec {sys.executable} "$@"\n')
    (bin_dir / "python3").chmod(0o755)
    candidates = [{"run_id": 499, "artifact": RECOVERY + "bbbbbbb"}, {"run_id": 498, "artifact": RECOVERY + "aaaaaaa"}]
    env = dict(
        os.environ,
        PATH=f"{bin_dir}:{os.environ['PATH']}",
        CANDIDATES=json.dumps(candidates),
        STAGE_DIR=str(temp / "stage"),
        GITHUB_REPOSITORY=REPO,
        GITHUB_OUTPUT=str(temp / "output"),
        CHANNEL="nightly",
        CHANNEL_RELEASE_TAG="nightly-next",
    )
    result = subprocess.run(["bash", "-c", script], cwd=work, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
    output = (temp / "output").read_text() if (temp / "output").exists() else ""
    return result, temp / "stage", output


class StageStepTests(unittest.TestCase):
    """RFD 0217: the signer job holds no GitHub token, so the pool job
    find-nightly-next-recovery downloads each candidate and checks its lineage
    first; the signer gets only the survivors, in the finder's order."""

    def test_every_candidate_whose_lineage_holds_is_staged_in_order(self):
        result, stage, output = run_stage_step()
        self.addCleanup(shutil.rmtree, stage.parent)
        self.assertEqual(result.returncode, 0, result.stderr)
        staged = json.loads((stage / "staged.json").read_text())
        self.assertEqual([c["run_id"] for c in staged], [499, 498])
        self.assertIn("staged=" + json.dumps(staged), output)
        self.assertTrue((stage / "499/cmux-nightly-notarization-recovery-app.tar.gz").is_file())
        self.assertTrue((stage / "498/manifest.env").is_file())

    def test_a_refused_lineage_is_not_handed_to_the_signer(self):
        result, stage, output = run_stage_step(refuse="sha499")
        self.addCleanup(shutil.rmtree, stage.parent)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::notice title=Recovery refused::run 499: build 49809: refuse fixture; skipping", result.stdout)
        self.assertFalse((stage / "499").exists())
        self.assertEqual([c["run_id"] for c in json.loads((stage / "staged.json").read_text())], [498])

    def test_the_signer_job_mints_no_github_token(self):
        recover = workflow()["jobs"]["recover-nightly-next-notarization"]
        text = json.dumps(recover)
        for token in ("GH_TOKEN", "GH_APP_TOKEN", "CMUX_RELEASE_APP_KEY", "gh_app_token.sh", "gh_budget_wait.sh"):
            self.assertNotIn(token, text)
        cont = step(recover, "Continue the newest accepted pending notarization")
        self.assertEqual(cont["env"]["CANDIDATES"], "${{ needs.find-nightly-next-recovery.outputs.staged }}")


class ContinueStepTests(unittest.TestCase):
    """Run 38677509707 skipped five builds Apple had accepted, saying Apple did
    not accept them: the bundle notice check after acceptance had failed. The
    skip must say which happened, and still move on to the next candidate."""

    def test_a_check_failing_after_acceptance_is_an_error_not_apple_s(self):
        result = run_continue_step("accepted-then-failed")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::error::run 498: Apple accepted submission fixture-id, but a check after acceptance failed", result.stdout)
        self.assertNotIn("did not accept", result.stdout)
        self.assertIn("accepted=false", result.output)

    def test_a_submission_apple_did_not_accept_names_its_status(self):
        result = run_continue_step("invalid")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::notice::run 498: Apple did not accept submission fixture-id (status Invalid); skipping", result.stdout)
        self.assertNotIn("::error::", result.stdout)
        self.assertIn("accepted=false", result.output)

    def test_a_submission_whose_verdict_is_unknown_says_so(self):
        result = run_continue_step("unreadable")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("::notice::run 498: Apple's verdict on submission fixture-id is unknown", result.stdout)
        self.assertNotIn("::error::", result.stdout)
        self.assertIn("accepted=false", result.output)


FAKE_GH = """#!/usr/bin/env bash
# gh api repos/R/actions/variables/NAME --jq .value, answered from $FAKE_VARS.
name="${2##*/}"
if [ -e "$FAKE_VARS/$name.error" ]; then echo "HTTP 500: server error" >&2; exit 1; fi
if [ ! -e "$FAKE_VARS/$name" ]; then echo "HTTP 404: Not Found" >&2; exit 1; fi
cat "$FAKE_VARS/$name"
"""


def run_gate(variables: dict, *, token: str = "app-token", track: str = "nightly-next", source: str = "own"):
    """Run the real Final publication gate against a fake gh: each key of
    variables is a live cmux variable; the value None makes it unreadable."""
    gate = step(workflow()["jobs"]["publish-nightly"], "Final publication gate")
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        (work / "bin").mkdir()
        (work / "vars").mkdir()
        gh = work / "bin" / "gh"
        gh.write_text(FAKE_GH)
        gh.chmod(0o755)
        for name, value in variables.items():
            (work / "vars" / (name if value is not None else f"{name}.error")).write_text(value or "")
        output = work / "output"
        output.touch()
        # The signed app carries the Computer Use helper (publish-require-computer-use-helper.sh refuses one that
        # does not, or one it cannot read).
        app = work / "signed/cmux NIGHTLY.app"
        helper = app / "Contents/Library/cmux NIGHTLY Helper.app/Contents/MacOS/cmux-screen-sharing"
        helper.parent.mkdir(parents=True)
        helper.write_bytes(b"\0")
        helper.chmod(0o755)
        env = dict(
            os.environ,
            PATH=f"{work / 'bin'}:{os.environ['PATH']}",
            CHANNEL_APP_PATH=str(app),
            FAKE_VARS=str(work / "vars"),
            TRACK=track,
            SOURCE=source,
            NIGHTLY_BUILD="49801",
            BUILD_SHA="a" * 40,
            WRITER_TOKEN=token,
            GITHUB_REPOSITORY=REPO,
            CHANNEL_RELEASE_TAG="nightly-next",
            GITHUB_OUTPUT=str(output),
            GITHUB_STEP_SUMMARY=str(work / "summary"),
            RUNNER_TEMP=str(work),
            PUBLISH_TOOLING=str(ROOT / "scripts"),
            # This run's webview checks passed on the build commit, and the known-bad list is empty
            # (tests/test_nightly_publish_guard.py drives both checks).
            WEBVIEW_CHECK="success",
            WEBVIEW_CHECK_SHA="a" * 40,
            # The gate re-reads an unreadable variable after 5, 15 and 30 s; the fake gh answers the same each time,
            # so the wait is 50 s of nothing for test_an_unreadable_writer_refuses (the file ran 120 s against 60).
            WRITER_READ_BACKOFF_SECONDS="0 0 0",
            SHELF_CHECK="success",
            SHELF_CHECK_SHA="a" * 40,
            NIGHTLY_KNOWN_BAD_LIST_FILE=str(work / "known-bad.json"),
        )
        (work / "known-bad.json").write_text('{"pairs": []}')
        result = subprocess.run(["bash", "-c", gate["run"]], cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        result.output = dict(line.split("=", 1) for line in output.read_text().splitlines() if "=" in line)  # type: ignore[attr-defined]
        return result


class WriterGateTests(unittest.TestCase):
    """cx-f76kf: one explicit writer, NIGHTLY_NEXT_WRITER (mac, linux or none).
    The Mac pipeline publishes nightly-next only while it reads mac live right
    before the first write; anything else refuses (refused=true, exit 0, not a
    failure). Unset means mac. The transition-week NIGHTLY_NEXT_HOLD is retired
    and no longer read."""

    def assert_refused(self, result, why: str, deliberate: bool = False):
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.output.get("refused"), "true", result.stdout)
        self.assertIn(why, result.stdout)
        # A fault names its reason (the failure issue opens); a deliberate
        # stand-down by an operator does not.
        if deliberate:
            self.assertNotIn("refusal_reason", result.output, result.stdout)
        else:
            self.assertIn(why, result.output.get("refusal_reason", ""), result.stdout)

    def test_mac_publishes(self):
        for writer in ("mac", "mac\n"):
            with self.subTest(writer=writer):
                result = run_gate({"NIGHTLY_NEXT_WRITER": writer})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("refused", result.output)

    def test_an_unset_writer_is_mac(self):
        result = run_gate({})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("refused", result.output)
        self.assertIn("NIGHTLY_NEXT_WRITER is unset, which means mac", result.stdout)

    def test_a_value_that_looks_like_unset_refuses(self):
        # Only a 404 means unset; no value read live can stand in for it.
        for writer in ("<unset>", "unset"):
            with self.subTest(writer=writer):
                self.assert_refused(run_gate({"NIGHTLY_NEXT_WRITER": writer}), "not mac")
        self.assert_refused(run_gate({"NIGHTLY_NEXT_WRITER": ""}), "'<empty>', not mac")

    def test_the_retired_hold_is_not_read(self):
        # Even an unreadable or set NIGHTLY_NEXT_HOLD no longer stops a publication.
        for hold in ("1", None):
            with self.subTest(hold=hold):
                result = run_gate({"NIGHTLY_NEXT_WRITER": "mac", "NIGHTLY_NEXT_HOLD": hold})
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("refused", result.output)

    def test_any_other_writer_refuses(self):
        for writer in ("linux", "none", "", "Mac", "macos"):
            with self.subTest(writer=writer):
                self.assert_refused(run_gate({"NIGHTLY_NEXT_WRITER": writer}), "not mac",
                                    deliberate=writer in ("linux", "none"))

    def test_an_unreadable_writer_refuses(self):
        self.assert_refused(run_gate({"NIGHTLY_NEXT_WRITER": None}), "NIGHTLY_NEXT_WRITER read live is unreadable")
        self.assert_refused(run_gate({"NIGHTLY_NEXT_WRITER": "mac"}, token=""), "could not be minted")

    def test_a_recovered_build_is_refused_before_its_lineage_check(self):
        result = run_gate({"NIGHTLY_NEXT_WRITER": "linux"}, source="recovered")
        self.assert_refused(result, "not mac", deliberate=True)
        self.assertNotIn("Recovered build not checked", result.stdout)

    def test_the_main_track_reads_no_writer(self):
        result = run_gate({}, token="", track="nightly")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn("refused", result.output)

    def test_decide_builds_nightly_next_only_for_the_mac_writer(self):
        decide = workflow()["jobs"]["decide"]
        text = json.dumps(decide)
        self.assertIn("${{ vars.NIGHTLY_NEXT_WRITER || 'mac' }}", text)
        self.assertIn("track === 'nightly-next' && shouldPublish && !notaryDispatchInput && nextWriter !== 'mac'", text)
        self.assertIn("!nextNotWriter ? 'true'", text)
        # The retired hold is read nowhere: not at decide, not by the final gate.
        everything = json.dumps(workflow())
        for reader in ("vars.NIGHTLY_NEXT_HOLD", "process.env.NIGHTLY_NEXT_HOLD", "var NIGHTLY_NEXT_HOLD"):
            self.assertNotIn(reader, everything)

    def test_the_token_mint_cannot_fail_the_run(self):
        mint = step(workflow()["jobs"]["publish-nightly"], "Mint release App token")
        self.assertTrue(mint["continue-on-error"])
        self.assertIn("needs.decide.outputs.track == 'nightly-next'", mint["if"])


class ShellSnippetTests(unittest.TestCase):
    """Run 37876356169: a `python3 -c '...'` one-liner in these jobs had
    backslash-escaped quotes, which bash single quotes keep, so Python raised
    a SyntaxError as soon as a candidate existed. Run each one as bash does."""

    CANDIDATES = json.dumps([{"run_id": 498, "run_attempt": 1, "build": "49801", "head_sha": "a" * 40, "artifact": "cmux-nightly-notarization-recovery-arm64-aaaaaaa"}])

    def snippets(self):
        jobs = workflow()["jobs"]
        found = []
        for name in ("find-nightly-next-recovery", "recover-nightly-next-notarization"):
            for item in jobs[name]["steps"]:
                found += re.findall(r"python3 (?:-I )?-c '[^']*'", item.get("run", ""))
        return found

    def test_every_inline_python_runs_under_bash(self):
        snippets = self.snippets()
        self.assertEqual(len(snippets), 6, snippets)
        outputs = []
        for snippet in snippets:
            result = subprocess.run(["bash", "-c", snippet], input=self.CANDIDATES, capture_output=True, text=True,
                                    timeout=60)
            self.assertEqual(result.returncode, 0, f"{snippet}\n{result.stderr}")
            outputs.append(result.stdout)
        self.assertIn("- run 498 build 49801\n", outputs)
        self.assertIn("498\tcmux-nightly-notarization-recovery-arm64-aaaaaaa\n", outputs)



def republisher():
    import importlib.util
    spec = importlib.util.spec_from_file_location("republish_verified", ROOT / "scripts/ci/republish-verified-nightly.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def decide_harness():
    # Imported by name: the test module pytest (and test_nightly_next_arm64_only.py) already holds.
    if str(ROOT / "tests") not in sys.path:
        sys.path.insert(0, str(ROOT / "tests"))
    import test_ci_nightly_push_throttle
    return test_ci_nightly_push_throttle


class RepublishSourceTests(unittest.TestCase):
    """nightly_next_republish_run: only a completed nightly-next push whose build passed both verify jobs."""

    @classmethod
    def setUpClass(cls):
        cls.republish = republisher()

    def setUp(self):
        self.sha = "a" * 40
        self.build_sha = "b" * 40
        self.run = {"id": 123, "run_attempt": 1, "repository": {"id": 9, "full_name": REPO},
                    "head_repository": {"full_name": REPO}, "head_sha": self.sha, "head_branch": "nightly-next",
                    "path": ".github/workflows/nightly.yml", "event": "push", "status": "completed",
                    "conclusion": "failure"}
        windows = {"build-nightly-app": ("10:42", "10:55"), "build-nightly-remote-daemon": ("10:42", "10:43"),
                   "build-nightly-ghostty-cli-helper": ("10:42", "10:44"),
                   self.republish.SIGNER: ("11:15", "12:06"), self.republish.SIGNED_CHECK: ("12:06", "12:09"),
                   self.republish.DMG_CHECK: ("12:07", "12:13"), self.republish.TREE_MARKER: ("10:55", "10:56")}
        self.jobs = [{"name": name, "run_attempt": 1, "conclusion": "success",
                      "started_at": f"2026-11-04T{start}:00Z", "completed_at": f"2026-11-04T{end}:59Z"}
                     for name, (start, end) in windows.items()]
        made = {"cmux-nightly-variant-arm64": "12:06", "cmux-nightly-tested-arm64": "12:13",
                "cmux-nightly-remote-daemon": "10:42", "cmux-next-source-archive": "10:44",
                "nightly-next-dsyms-" + self.build_sha: "10:55"}
        self.artifacts = [{"id": i, "name": name, "expired": False, "digest": "sha256:" + "c" * 64,
                           "created_at": f"2026-11-04T{at}:30Z", "workflow_run": {
                               "id": 123, "head_sha": self.sha, "head_branch": "nightly-next",
                               "repository_id": 9, "head_repository_id": 9}}
                          for i, (name, at) in enumerate(made.items(), 1)]

    def receipt(self):
        return self.republish.validate(self.run, self.jobs, self.artifacts, REPO, "123", "1")

    def test_a_verified_push_hands_over_its_build_and_artifacts(self):
        receipt = self.receipt()
        self.assertEqual(receipt["build"], "12301")
        self.assertEqual(receipt["build_sha"], self.build_sha)
        self.assertEqual(set(receipt["artifacts"]), {"cmux-nightly-variant-arm64", "cmux-nightly-tested-arm64",
                                                     "cmux-nightly-remote-daemon", "cmux-next-source-archive"})

    def test_an_untrusted_or_live_source_is_refused(self):
        for field, value in (("event", "workflow_dispatch"), ("event", "pull_request"), ("head_branch", "main"),
                             ("run_attempt", 2), ("path", ".github/workflows/evil.yml"), ("status", "in_progress"),
                             ("head_repository", {"full_name": "fork/cmux"})):
            with self.subTest(field=field, value=value):
                original = dict(self.run)
                self.run[field] = value
                with self.assertRaises(SystemExit):
                    self.receipt()
                self.run = original

    def test_a_failed_or_other_attempt_verify_job_refuses(self):
        for name in (self.republish.SIGNER, self.republish.SIGNED_CHECK, self.republish.DMG_CHECK):
            for field, value in (("conclusion", "failure"), ("conclusion", "skipped"), ("run_attempt", 2)):
                with self.subTest(name=name, field=field, value=value):
                    job = next(j for j in self.jobs if j["name"] == name)
                    original = dict(job)
                    job[field] = value
                    with self.assertRaises(SystemExit):
                        self.receipt()
                    job.update(original)

    def test_an_unpassed_tree_marker_refuses_and_a_skipped_one_does_not(self):
        marker = next(j for j in self.jobs if j["name"] == self.republish.TREE_MARKER)
        marker["conclusion"] = "skipped"
        self.receipt()
        for value in ("failure", "cancelled", None):
            with self.subTest(value=value):
                marker["conclusion"] = value
                with self.assertRaises(SystemExit):
                    self.receipt()

    def test_artifacts_must_come_from_their_producer_with_a_digest(self):
        for name in ("cmux-nightly-variant-arm64", "cmux-nightly-tested-arm64", "cmux-nightly-remote-daemon"):
            for change in ({"expired": True}, {"digest": ""}, {"created_at": "2026-11-04T09:00:00Z"},
                           {"workflow_run": {"id": 456}}):
                with self.subTest(name=name, change=change):
                    artifact = next(a for a in self.artifacts if a["name"] == name)
                    original = json.loads(json.dumps(artifact))
                    artifact.update(change)
                    with self.assertRaises(SystemExit):
                        self.receipt()
                    artifact.clear()
                    artifact.update(original)

    def test_optional_artifacts_may_be_absent_but_never_ambiguous(self):
        self.artifacts = [a for a in self.artifacts if a["name"] != "cmux-next-source-archive"]
        self.assertNotIn("cmux-next-source-archive", self.receipt()["artifacts"])
        tested = next(a for a in self.artifacts if a["name"] == "cmux-nightly-tested-arm64")
        self.artifacts.append(dict(tested, id=99))
        with self.assertRaises(SystemExit):
            self.receipt()

    def test_source_archive_output_is_the_tarball_not_the_artifact(self):
        # The artifact always carries the license trees; the tarball only while the source offered one.
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / "variant/source-archive"
            (archive / "ghostty-licenses").mkdir(parents=True)
            self.assertFalse(self.republish.has_source_tarball(Path(tmp)))
            (archive / "cmux-next-source-abc.tar.gz").write_bytes(b"tar")
            self.assertTrue(self.republish.has_source_tarball(Path(tmp)))
        with tempfile.TemporaryDirectory() as tmp:
            self.assertFalse(self.republish.has_source_tarball(Path(tmp)))

    def test_no_compiled_source_receipt_refuses(self):
        self.artifacts = [a for a in self.artifacts if not a["name"].startswith("nightly-next-dsyms-")]
        with self.assertRaises(SystemExit):
            self.receipt()

    def layout(self, root: Path, build="12301", tested_dmgs=None):
        import hashlib
        variant, tested = root / "variant", root / "tested"
        variant.mkdir(parents=True)
        tested.mkdir()
        prefix = "cmux-nightly-next-macos"
        for name in (f"{prefix}-arm64.dmg", f"{prefix}-arm64-{build}.dmg"):
            (variant / name).write_bytes(b"verified dmg")
        (variant / "appcast-arm64.xml").write_text("<rss/>")
        (variant / f"cmuxd-remote-manifest-{build}.json").write_text(json.dumps({"appVersion": f"0.1.0-nightly.{build}"}))
        digest = hashlib.sha256(b"verified dmg").hexdigest()
        names = tested_dmgs if tested_dmgs is not None else [f"{prefix}-arm64.dmg", f"{prefix}-arm64-{build}.dmg"]
        (tested / "tested-arm64.sha256").write_text("".join(f"{digest}  {n}\n" for n in names))
        return prefix

    def test_every_dmg_must_be_one_the_verify_job_tested(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = self.layout(Path(tmp))
            self.assertEqual(self.republish.check_bytes(Path(tmp), "12301", prefix), 2)
        with tempfile.TemporaryDirectory() as tmp:
            prefix = self.layout(Path(tmp), tested_dmgs=["cmux-nightly-next-macos-arm64.dmg"])
            with self.assertRaises(SystemExit):
                self.republish.check_bytes(Path(tmp), "12301", prefix)
        with tempfile.TemporaryDirectory() as tmp:
            prefix = self.layout(Path(tmp))
            (Path(tmp) / "variant/cmux-nightly-next-macos-arm64.dmg").write_bytes(b"swapped")
            with self.assertRaises(SystemExit):
                self.republish.check_bytes(Path(tmp), "12301", prefix)

    def test_a_daemon_from_another_build_refuses(self):
        with tempfile.TemporaryDirectory() as tmp:
            prefix = self.layout(Path(tmp))
            (Path(tmp) / "variant/cmuxd-remote-manifest-12301.json").write_text(json.dumps({"appVersion": "0.1.0-nightly.999"}))
            with self.assertRaises(SystemExit):
                self.republish.check_bytes(Path(tmp), "12301", prefix)

    def test_plan_and_restore_run_metadata_compares_and_downloads_concurrently(self):
        import hashlib
        import threading
        import zipfile
        from unittest import mock

        meta_barrier = threading.Barrier(3, timeout=5.0)
        cmp_barrier = threading.Barrier(4, timeout=5.0)
        tip = "d" * 40

        def concurrent_api(path, token):
            if path.endswith("/attempts/1"):
                meta_barrier.wait()
                return self.run
            if "/jobs?" in path:
                meta_barrier.wait()
                return {"total_count": len(self.jobs), "jobs": self.jobs}
            if "/artifacts?" in path:
                meta_barrier.wait()
                return {"total_count": len(self.artifacts), "artifacts": self.artifacts}
            if "/compare/" in path:
                cmp_barrier.wait()
                return {"status": "ahead", "ahead_by": 2,
                        "base_commit": {"commit": {"committer": {"date": "2026-11-04T10:00:00Z"}}}}
            if path.endswith(f"/commits/{tip}"):
                cmp_barrier.wait()
                return {"commit": {"committer": {"date": "2026-11-04T12:00:00Z"}}}
            self.fail(f"unexpected API path: {path}")

        env = {"GITHUB_REPOSITORY": REPO, "GH_TOKEN": "test", "GITHUB_REF": "refs/heads/nightly-next",
               "GITHUB_SHA": tip, "GITHUB_EVENT_NAME": "workflow_dispatch"}
        with mock.patch.dict(os.environ, env), \
                mock.patch.object(self.republish.download, "api_json", side_effect=concurrent_api):
            receipt = self.republish.plan("123", "1")
        self.assertEqual(receipt["build"], "12301")
        self.assertEqual((receipt["behind"], receipt["behind_hours"]), ("2", "2.0"))

        prefix = "cmux-nightly-next-macos"
        dmg_bytes = b"verified dmg payload"
        dmg_digest = hashlib.sha256(dmg_bytes).hexdigest()
        dl_barrier = threading.Barrier(4, timeout=5.0)

        def concurrent_download(artifact, token, dest, connections):
            dl_barrier.wait()
            with zipfile.ZipFile(dest, "w") as archive:
                name = artifact["name"]
                if name == "cmux-nightly-variant-arm64":
                    archive.writestr(f"{prefix}-arm64.dmg", dmg_bytes)
                    archive.writestr(f"{prefix}-arm64-12301.dmg", dmg_bytes)
                    archive.writestr("appcast-arm64.xml", "<rss/>")
                elif name == "cmux-nightly-tested-arm64":
                    archive.writestr("tested-arm64.sha256",
                                     f"{dmg_digest}  {prefix}-arm64.dmg\n{dmg_digest}  {prefix}-arm64-12301.dmg\n")
                elif name == "cmux-nightly-remote-daemon":
                    archive.writestr("cmuxd-remote-manifest-12301.json",
                                     json.dumps({"appVersion": "0.1.0-nightly.12301"}))
                else:
                    archive.writestr("cmux-next-source-12301.tar.gz", b"tar")
            artifact["size_in_bytes"] = Path(dest).stat().st_size
            artifact["digest"] = "sha256:" + hashlib.sha256(Path(dest).read_bytes()).hexdigest()

        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"GH_TOKEN": "test"}), \
                mock.patch.object(self.republish.download, "download", side_effect=concurrent_download):
            count = self.republish.restore(receipt, Path(tmp), prefix)
            self.assertEqual(count, 2)
            self.assertTrue(self.republish.has_source_tarball(Path(tmp)))


class RepublishDecideTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.decisions = decide_harness()

    def decide(self, ref="refs/heads/nightly-next", event="workflow_dispatch", **extra):
        return self.decisions.run_decide(event=event, ref=ref, tag_sha=self.decisions.HEAD_SHA,
                                         extra_env={"REPUBLISH_RUN": "41815641855", "REPUBLISH_ATTEMPT": "1", **extra})

    def test_republish_builds_nothing_and_publishes(self):
        outputs = self.decide()["outputs"]
        self.assertEqual(outputs["republish_run"], "41815641855")
        self.assertEqual(outputs["republish_attempt"], "1")
        # should_build gates publish-nightly; continue_only skips every build job.
        self.assertEqual(outputs["should_build"], "true")
        self.assertEqual(outputs["continue_only"], "true")
        self.assertEqual(outputs["should_publish"], "true")
        self.assertEqual(outputs["no_publish"], "false")

    def test_republish_outside_nightly_next_or_with_another_mode_refuses(self):
        for ref, event, extra in (("refs/heads/main", "workflow_dispatch", {}),
                                  ("refs/heads/nightly-next", "push", {}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"CONTINUE_ONLY": "true"}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"FAST_BUILD": "true"}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"NOTARY_PROBE": "true"}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"UNSIGNED_RUN": "1", "UNSIGNED_ATTEMPT": "1"}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"REPUBLISH_ATTEMPT": ""}),
                                  ("refs/heads/nightly-next", "workflow_dispatch", {"REPUBLISH_RUN": "12; rm"})):
            with self.subTest(ref=ref, event=event, extra=extra):
                outputs = self.decide(ref=ref, event=event, **extra)["outputs"]
                self.assertIn("failed", outputs)
                self.assertNotIn("should_build", outputs)

    def test_an_ordinary_dispatch_republishes_nothing(self):
        outputs = self.decisions.run_decide(event="workflow_dispatch", ref="refs/heads/nightly-next")["outputs"]
        self.assertEqual(outputs["republish_run"], "")
        self.assertEqual(outputs["continue_only"], "false")


class RepublishWorkflowTests(unittest.TestCase):
    def test_the_dispatch_names_the_run_and_attempt(self):
        raw = workflow()
        inputs = raw[True]["workflow_dispatch"]["inputs"]
        for name in ("nightly_next_republish_run", "nightly_next_republish_attempt"):
            self.assertEqual(inputs[name]["type"], "string")
            self.assertEqual(inputs[name]["default"], "")
        self.assertIn("Republish nightly-next run {0} attempt {1}", raw["run-name"])
        env = step(raw["jobs"]["decide"], "Decide whether a nightly build is needed")["env"]
        self.assertEqual(env["REPUBLISH_RUN"], "${{ inputs.nightly_next_republish_run }}")
        self.assertEqual(env["REPUBLISH_ATTEMPT"], "${{ inputs.nightly_next_republish_attempt }}")

    def test_the_fetch_job_holds_no_secret_and_runs_only_for_a_republish(self):
        job = workflow()["jobs"]["republish-nightly-next"]
        self.assertNotIn("environment", job)
        self.assertEqual(release_secret_names(job), set())
        self.assertEqual(job["permissions"], {"actions": "read", "contents": "read"})
        for clause in ("needs.decide.outputs.republish_run != ''", "needs.decide.outputs.track == 'nightly-next'",
                       "needs.decide.outputs.should_publish == 'true'", "needs.decide.outputs.no_publish != 'true'"):
            self.assertIn(clause, job["if"])
        fetch = step(job, "Fetch the source run's verified build")
        self.assertIn("scripts/ci/republish-verified-nightly.py", fetch["run"])
        self.assertEqual(fetch["env"]["SOURCE_RUN"], "${{ needs.decide.outputs.republish_run }}")
        names = {s["with"]["name"] for s in job["steps"] if "upload-artifact" in s.get("uses", "")}
        self.assertEqual(names, {"cmux-nightly-republished-variant-arm64", "cmux-nightly-republished-tested-arm64",
                                 "cef-runtime-pack", "language-packs"})

    def test_a_republish_never_starts_a_notarization_recovery(self):
        self.assertIn("needs.decide.outputs.republish_run == ''", workflow()["jobs"]["find-nightly-next-recovery"]["if"])

    def test_publish_takes_the_republished_build_through_every_guard(self):
        job = workflow()["jobs"]["publish-nightly"]
        self.assertIn("republish-nightly-next", job["needs"])
        self.assertIn("|| needs.republish-nightly-next.result == 'success')", job["if"])
        selected = run_select(**dict(OWN, OWN_RESULT="skipped", REPUBLISHED="success", REPUBLISHED_RUN_ID="41815641855",
                                     REPUBLISHED_BUILD="4181564185501", REPUBLISHED_BUILD_SHA="d" * 40,
                                     REPUBLISHED_TIP_SHA="e" * 40, REPUBLISHED_BEHIND="3",
                                     REPUBLISHED_BEHIND_HOURS="4.5"))
        self.assertEqual(selected["source"], "recovered")
        self.assertEqual(selected["build"], "4181564185501")
        self.assertEqual(selected["build_sha"], "d" * 40)
        self.assertEqual(selected["run_id"], "41815641855")
        self.assertEqual(selected["variant_pattern"], "cmux-nightly-republished-variant-*")
        self.assertEqual(selected["tested_pattern"], "cmux-nightly-republished-tested-*")
        # A failed fetch is nothing to publish.
        with self.assertRaises(AssertionError):
            run_select(**dict(OWN, OWN_RESULT="skipped", REPUBLISHED="failure"))
        # The lineage and webview gate read the run the published build came from.
        self.assertEqual(step(job, "Final publication gate")["env"]["RECOVERED_RUN_ID"], "${{ steps.source.outputs.run_id }}")
        self.assertEqual(run_select(**dict(OWN, **RECOVERED, OWN_RESULT="failure"))["run_id"], "498")
        self.assertEqual(run_select(**OWN)["run_id"], "")
        self.assertEqual(job["outputs"]["source_archive"], "${{ steps.source.outputs.source_archive }}")

        # Every guard stays as it is for any other build: none of them names the republish.
        for kept in ("Take the nightly-next publish lease", "Recheck the recovered build against both feeds",
                     "Require every DMG to match a tested digest", "Final publication gate"):
            self.assertNotIn("republish", json.dumps(step(job, kept)), kept)


    def test_a_republished_build_publishes_the_pack_its_source_signed(self):
        republished = dict(OWN, OWN_RESULT="skipped", REPUBLISHED="success", REPUBLISHED_RUN_ID="41815641855",
                           REPUBLISHED_BUILD="4181564185501", REPUBLISHED_BUILD_SHA="d" * 40,
                           REPUBLISHED_TIP_SHA="e" * 40, REPUBLISHED_BEHIND="3", REPUBLISHED_BEHIND_HOURS="4.5")
        for switch, source, want in (("", "true", "true"), ("1", "false", "false"), ("1", "true", "true"), ("", "false", "false")):
            with self.subTest(switch=switch, source=source):
                selected = run_select(**dict(republished, CEF_ON_DEMAND=switch, REPUBLISHED_CEF=source))
                self.assertEqual(selected["cef"], want)
        # Any other build follows the switch as before.
        self.assertEqual(run_select(**dict(OWN, CEF_ON_DEMAND="1"))["cef"], "true")
        self.assertEqual(run_select(**dict(OWN, CEF_ON_DEMAND=""))["cef"], "false")
        self.assertEqual(run_select(**dict(OWN, **RECOVERED, OWN_RESULT="failure", CEF_ON_DEMAND="1"))["cef"], "true")
        job = workflow()["jobs"]["publish-nightly"]
        for name in ("Download the Chromium runtime pack", "Publish the Chromium runtime pack"):
            self.assertIn("steps.source.outputs.cef == 'true'", step(job, name)["if"])
            self.assertNotIn("CMUX_NEXT_CEF_ON_DEMAND", step(job, name)["if"])
        self.assertEqual(workflow()["jobs"]["republish-nightly-next"]["outputs"]["cef"], "${{ steps.fetch.outputs.cef }}")

    def test_a_republished_build_without_a_source_tarball_publishes_none(self):
        republished = dict(OWN, OWN_RESULT="skipped", REPUBLISHED="success", REPUBLISHED_RUN_ID="41815641855",
                           REPUBLISHED_BUILD="4181564185501", REPUBLISHED_BUILD_SHA="d" * 40,
                           REPUBLISHED_TIP_SHA="e" * 40, REPUBLISHED_BEHIND="3", REPUBLISHED_BEHIND_HOURS="4.5")
        # The switch stays the switch; a republish only drops an archive its source never made.
        for switch, source, want in (("1", "true", "true"), ("1", "false", "false"), ("", "true", "false"), ("", "false", "false")):
            with self.subTest(switch=switch, source=source):
                selected = run_select(**dict(republished, PUBLISH_SOURCE_ARCHIVE=switch, REPUBLISHED_SOURCE_ARCHIVE=source))
                self.assertEqual(selected["source_archive"], want)
        self.assertEqual(run_select(**dict(OWN, PUBLISH_SOURCE_ARCHIVE="1"))["source_archive"], "true")
        self.assertEqual(run_select(**dict(OWN, **RECOVERED, OWN_RESULT="failure", PUBLISH_SOURCE_ARCHIVE="1"))["source_archive"],
                         "true")
        github = workflow()["jobs"]["publish-nightly-next-github"]
        for name in ("Download the cmux-next source archive", "Take the recovered build's source archive",
                     "Publish the cmux-next source archive"):
            self.assertIn("needs.published-build.outputs.publish_source_archive == 'true'", step(github, name)["if"])
            self.assertNotIn("CMUX_NEXT_PUBLISH_SOURCE_ARCHIVE", step(github, name)["if"])
        self.assertEqual(workflow()["jobs"]["republish-nightly-next"]["outputs"]["source_archive"],
                         "${{ steps.fetch.outputs.source_archive }}")


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_NIGHTLY_NEXT_RECOVERY_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('RepublishSourceTests', 'ContinueStepTests', 'StageStepTests', 'ShellSnippetTests')))
    unittest.main()
