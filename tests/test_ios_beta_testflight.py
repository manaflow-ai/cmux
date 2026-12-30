#!/usr/bin/env python3
# test-category: guard why=TestFlight notes stay tester-facing while release source tracking survives.
"""cmux β (com.cmux.app.beta, App Store Connect 6843544087), the public TestFlight beta: its RC workflows and rules.

.github/workflows/ios-beta-testflight.yml cuts a release candidate for the team's internal group, and
.github/workflows/ios-beta-promote.yml puts a build the team checked in front of the public, through Beta App Review.
What these hold (Aziz, 2026-12-06: "ensure that it only runs on trigger by us since we will be doing RCs for it";
each RC goes to the team first, then that same build goes public):

- both workflows run only on workflow_dispatch (their push trigger only registers them), every job skips
  otherwise, and a `guard` job that every other job needs runs first: an admin or a maintainer, never a bot;
- the build workflow never reaches the public: no public choice, no external group, no Beta App Review;
- the promotion never archives, signs or uploads, and refuses a build that is not processed and in the team's group;
- project.yml's Beta configuration is cmux β's identity (bundle, name, profiles), AppStore's build otherwise;
- scripts/ci/ios_beta_testflight.py: the people check, the version and RC rules, the build number, the note.
"""
from __future__ import annotations

import datetime as dt
import importlib.util
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("ios_beta_testflight", ROOT / "scripts/ci/ios_beta_testflight.py")
b = importlib.util.module_from_spec(SPEC)
sys.modules["ios_beta_testflight"] = b
SPEC.loader.exec_module(b)

BUILD_WORKFLOW = ROOT / ".github/workflows/ios-beta-testflight.yml"
PROMOTE_WORKFLOW = ROOT / ".github/workflows/ios-beta-promote.yml"
NOW = dt.datetime(2026, 12, 6, 4, 15, 0, tzinfo=dt.timezone.utc)
SHA = "0123456789abcdef0123456789abcdef01234567"


def load(path: Path) -> dict:
    doc = workflow_jobs.document(path)
    doc["on"] = doc.pop(True, doc.get("on"))  # YAML 1.1 reads the bare key `on` as true
    return doc


def is_mint(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("actions/create-github-app-token@")


def is_pool_mint(step: dict) -> bool:
    """The CI pool's read-only token steps (scripts/ci/ci_pool_tokens.py and the pool pick before the App mint): the
    same class as the cmux-bot read mint, so no secret the people check must come before."""
    return "ci_pool_tokens.py" in str(step.get("run", "")) or step.get("id") == "app-pool"


# The one environment a job that holds only the read-only cmux-bot mint may name (#75796, for
# tests/test_supplychain_security.py, which wants every dispatchable job holding a credential in an environment).
# ci-routing-agent has no protection rules, no reviewers and no secrets, so it gates nothing and adds nothing: the
# guard still runs at once and still holds no secret but the read-only mint. Any other environment fails.
# cmux#76071 cuts the dead merge_group trigger (RFD 0217 R27), so the list may or may not still name it.
ROUTING_ONLY = tuple("${{ !contains(fromJSON('[" + events + "]'), github.event_name) && 'ci-routing-agent' || '' }}"
                     for events in ('"pull_request","merge_group"', '"pull_request"'))


def holds_only_the_routing_environment(job: dict) -> bool:
    environment = workflow_jobs.environment_spec(job)
    return environment is None or environment in [{"name": routing} for routing in ROUTING_ONLY]


def steps_text(job: dict) -> str:
    return "\n".join(str(step.get("run", "")) + str(step.get("with", "")) for step in job.get("steps", []))


class Workflows(unittest.TestCase):
    def check_dispatch_only(self, path: Path) -> dict:
        doc = load(path)
        self.assertEqual(set(doc["on"]), {"workflow_dispatch", "push"}, path.name)
        self.assertEqual(doc["on"]["push"], {"branches": ["rc/cnx-ios-builder"]}, path.name)
        jobs = doc["jobs"]
        self.assertIn("guard", jobs, path.name)
        self.assertNotIn("needs", jobs["guard"], f"{path.name}: the guard runs first")
        for name, job in jobs.items():
            condition = str(job.get("if", ""))
            self.assertIn("github.event_name == 'workflow_dispatch'", condition, f"{path.name}:{name} runs on push")
            self.assertIn("github.ref == 'refs/heads/rc/cnx-ios-builder'", condition, f"{path.name}:{name}")
            self.assertNotIn("always()", condition, f"{path.name}:{name}")
            if name != "guard":
                needs = job.get("needs")
                needs = [needs] if isinstance(needs, str) else needs or []
                self.assertIn("guard", needs, f"{path.name}:{name} does not wait for the guard")
                self.assertIn("needs.guard.result == 'success'", condition, f"{path.name}:{name}")
            self.assertIn("timeout-minutes", job, f"{path.name}:{name}")
        return doc

    def test_both_run_only_on_dispatch_behind_the_guard(self):
        self.check_dispatch_only(BUILD_WORKFLOW)
        self.check_dispatch_only(PROMOTE_WORKFLOW)

    def test_the_guard_checks_the_people_who_started_the_run(self):
        for path, command in ((BUILD_WORKFLOW, "guard --ref"), (PROMOTE_WORKFLOW, "guard-promote --build-number")):
            guard = load(path)["jobs"]["guard"]
            text = steps_text(guard)
            self.assertIn(f"ios_beta_testflight.py {command}", text, path.name)
            env = {k: v for step in guard["steps"] for k, v in (step.get("env") or {}).items()}
            self.assertEqual(env.get("ACTOR"), "${{ github.actor }}", path.name)
            self.assertEqual(env.get("TRIGGERING_ACTOR"), "${{ github.triggering_actor }}", path.name)
            self.assertTrue(holds_only_the_routing_environment(guard), f"{path.name}: the guard holds no secret")

    def test_the_build_reaches_only_the_team(self):
        doc = load(BUILD_WORKFLOW)
        inputs = doc["on"]["workflow_dispatch"]["inputs"]
        self.assertEqual(set(inputs), {"sha", "branch", "version", "rc", "what_to_test", "base"})
        self.assertEqual(inputs["branch"]["default"], "feat-cmux-next")
        self.assertNotIn("distribute", inputs, "the team checks every build before the public gets it")
        text = BUILD_WORKFLOW.read_text()
        for word in ("betaAppReviewSubmissions", "--public-group", "IOS_BETA_PUBLIC_GROUP", "submit"):
            self.assertNotIn(word, text)
        distribute = doc["jobs"]["distribute"]
        self.assertIn("upload", distribute["needs"])
        self.assertIn("needs.upload.result == 'success'", distribute["if"])
        self.assertIn("ios_beta_testflight.py distribute", steps_text(distribute))
        self.assertIn("--team-group \"$TEAM_GROUP\"", steps_text(distribute))
        step = next(s for s in distribute["steps"] if "distribute" in str(s.get("run", "")))
        self.assertEqual(step["env"]["TEAM_GROUP"], "${{ vars.IOS_BETA_TEAM_GROUP || 'cmux team' }}")
        self.assertEqual(step["env"]["BUILD_NUMBER"], "${{ needs.stamp.outputs.build_number }}")
        # The hand-off is its own job, so re-running it never uploads the build number again.
        self.assertNotIn("ios_beta_testflight.py distribute", steps_text(doc["jobs"]["upload"]))

    def test_every_job_with_a_secret_checks_who_started_this_attempt_first(self):
        # "Re-run failed jobs" keeps a passed guard and runs the failed job as whoever clicked. The one secret
        # before that check is the repository's cmux-bot App key, minting a read-only token for the check itself.
        for path in (BUILD_WORKFLOW, PROMOTE_WORKFLOW):
            for name, job in load(path)["jobs"].items():
                steps = job["steps"]
                secret_steps = [i for i, step in enumerate(steps)
                                if "secrets." in str(step) and not is_mint(step) and not is_pool_mint(step)]
                if workflow_jobs.environment_spec(job) is None:
                    self.assertFalse(secret_steps, f"{path.name}:{name} reads a secret outside an environment")
                    continue
                if not secret_steps and holds_only_the_routing_environment(job):
                    # Only the read-only mint (its permissions are all read: the quota test below), in an
                    # environment that holds nothing: no secret to order the people check before.
                    mints = [step for step in steps if is_mint(step)]
                    for mint in mints:
                        perms = {k: v for k, v in mint["with"].items() if k.startswith("permission-")}
                        self.assertTrue(perms and set(perms.values()) == {"read"}, f"{path.name}:{name}: {perms}")
                    continue
                people = [i for i, step in enumerate(steps) if "ios_beta_testflight.py people" in str(step.get("run", ""))]
                self.assertTrue(people, f"{path.name}:{name} never checks the people")
                self.assertLess(people[0], secret_steps[0], f"{path.name}:{name} reads a secret before the people check")
                self.assertNotIn("secrets.", str(workflow_jobs.effective_env(None, job)).replace("secrets.ASC_API_KEY_ID", "")
                                 .replace("secrets.ASC_API_ISSUER_ID", ""), f"{path.name}:{name}")
                env = steps[people[0]]["env"]
                self.assertEqual(env["TRIGGERING_ACTOR"], "${{ github.triggering_actor }}", f"{path.name}:{name}")
                self.assertEqual(env["ACTOR"], "${{ github.actor }}", f"{path.name}:{name}")

    def test_github_reads_go_on_the_apps_quota_with_the_run_token_as_the_fallback(self):
        # Run 47609659356's guard stopped on the repository's spent GITHUB_TOKEN quota.
        for path in (BUILD_WORKFLOW, PROMOTE_WORKFLOW):
            for name, job in load(path)["jobs"].items():
                steps = job["steps"]
                for index, step in enumerate(steps):
                    if is_mint(step):
                        self.assertTrue(step["continue-on-error"], f"{path.name}:{name}: a failed mint falls back")
                        self.assertEqual(step["with"]["private-key"], "${{ secrets.CMUX_BOT_APP_KEY }}")
                        perms = {k: v for k, v in step["with"].items() if k.startswith("permission-")}
                        self.assertTrue(perms and set(perms.values()) == {"read"}, f"{path.name}:{name}: {perms}")
                        self.assertFalse({"owner", "repositories"} & set(step["with"]), "this repository only")
                    if "ios_beta_testflight.py" not in str(step.get("run", "")):
                        continue
                    if not any(f"ios_beta_testflight.py {cmd}" in step["run"] for cmd in ("guard", "people", "notes", "stamp")):
                        self.assertNotIn("GH_TOKEN", step.get("env", {}), f"{path.name}:{name}:{step['name']}")
                        continue
                    self.assertEqual(step["env"]["GH_TOKEN"], "${{ steps.app.outputs.token }}", f"{path.name}:{name}")
                    self.assertEqual(step["env"]["GH_FALLBACK_TOKEN"], "${{ github.token }}", f"{path.name}:{name}")
                    mint = [s for s in steps[:index] if s.get("id") in ("app", "app-mint") and is_mint(s)]
                    self.assertTrue(mint and is_mint(mint[-1]), f"{path.name}:{name}:{step['name']} has no mint")

    def test_the_build_signs_cmux_beta_with_its_own_identity(self):
        doc = load(BUILD_WORKFLOW)
        upload, archive = doc["jobs"]["upload"], doc["jobs"]["archive"]
        self.assertEqual(upload["env"]["ASC_APP_ID"], "${{ vars.IOS_BETA_APP_ID || '6843544087' }}")
        self.assertEqual(archive["env"]["APP_ID"], "${{ vars.IOS_BETA_APP_ID || '6843544087' }}")
        self.assertEqual(upload["env"]["CMUX_MOBILE_PROFILE_NAME"], "cmux Beta CI")
        self.assertEqual(upload["env"]["CMUX_MOBILE_CONTENT_EXTENSION_PROFILE_NAME"], "cmux Beta CI Notification Content")
        self.assertEqual(upload["env"]["CMUX_MOBILE_SERVICE_EXTENSION_PROFILE_NAME"], "cmux Beta CI Notification Service")
        self.assertEqual(upload["environment"], "release")
        signer = steps_text(upload)
        self.assertIn("--config Beta --ref \"$SHA\" --app-id \"$ASC_APP_ID\" --bundle-id com.cmux.app.beta "
                      "--app-name \"cmux β\"", signer)
        self.assertIn("asc_ensure_signing.py --bundle-id com.cmux.app.beta", signer)
        archiver = steps_text(archive)
        self.assertIn("--config Beta --bundle-id com.cmux.app.beta", archiver)
        self.assertIn("--unsigned --no-asc", archiver)
        self.assertNotIn("environment", archive, "the archive builds the RC's code with no secret")
        self.assertNotIn("secrets.", str(archive))
        for name in ("6783338052", "6791408425", "6757092429", "6830475502", "com.cmux.app ", "dev.cmux.app.internal"):
            self.assertNotIn(name, BUILD_WORKFLOW.read_text() + PROMOTE_WORKFLOW.read_text(), name)

    def test_jobs_that_read_github_have_room_to_wait_out_a_spent_limit(self):
        wait = b.API_WAIT_S // 60
        for path in (BUILD_WORKFLOW, PROMOTE_WORKFLOW):
            for name, job in load(path)["jobs"].items():
                if any("ios_beta_testflight.py guard" in str(s.get("run", "")) or "ios_beta_testflight.py people"
                       in str(s.get("run", "")) for s in job.get("steps", [])):
                    self.assertGreater(job["timeout-minutes"], wait, f"{path.name}:{name}")

    def test_inputs_reach_shell_only_through_env(self):
        for path in (BUILD_WORKFLOW, PROMOTE_WORKFLOW):
            for name, job in load(path)["jobs"].items():
                for step in job.get("steps", []):
                    self.assertNotIn("${{ inputs.", str(step.get("run", "")), f"{path.name}:{name}:{step.get('name')}")

    def test_promotion_never_builds_and_refuses_before_it_changes_anything(self):
        doc = load(PROMOTE_WORKFLOW)
        self.assertEqual(set(doc["on"]["workflow_dispatch"]["inputs"]), {"build_number", "what_to_test"})
        self.assertEqual(set(doc["jobs"]), {"guard", "promote"})
        text = PROMOTE_WORKFLOW.read_text()
        for word in ("testflight-build.sh", "xcodebuild", "asc_ensure_signing", "IOS_DISTRIBUTION_CERTIFICATE",
                     "upload-artifact", "download-artifact", "codesign"):
            self.assertNotIn(word, text)
        promote = doc["jobs"]["promote"]
        self.assertEqual(workflow_jobs.environment_spec(promote), {"name": "release"})
        step = next(s for s in promote["steps"] if "promote" in str(s.get("run", "")))
        self.assertEqual(step["env"]["TEAM_GROUP"], "${{ vars.IOS_BETA_TEAM_GROUP || 'cmux team' }}")
        self.assertEqual(step["env"]["PUBLIC_GROUP"], "${{ vars.IOS_BETA_PUBLIC_GROUP || 'Public Beta' }}")
        self.assertEqual(step["env"]["APP_ID"], "${{ vars.IOS_BETA_APP_ID || '6843544087' }}")

    def test_the_doc_warns_that_an_rc_push_publishes_the_mac_nightly(self):
        # The first cmux β rc/ pushes started Mac nightly runs that publish rc/** to the Mac RC channel; they were
        # cancelled by hand. While nightly.yml runs on rc/** pushes, the doc must say to push with [skip ci].
        nightly = load(ROOT / ".github/workflows/nightly.yml")["on"].get("push") or {}
        if any(branch == "rc/**" for branch in nightly.get("branches", [])):
            self.assertIn("[skip ci]", (ROOT / "cmux-next-ios/verify/public-beta.md").read_text())


class BetaConfiguration(unittest.TestCase):
    PROJECT = yaml.safe_load((ROOT / "cmux-next-ios/project.yml").read_text())

    def test_identity(self):
        self.assertEqual(self.PROJECT["configs"]["Beta"], "release")
        beta = self.PROJECT["settings"]["configs"]["Beta"]
        self.assertEqual(beta["CMUX_MOBILE_APP_BUNDLE_ID"], "com.cmux.app.beta")
        self.assertEqual(beta["CMUX_MOBILE_DISPLAY_NAME"], "cmux β")
        self.assertEqual(beta["CMUX_MOBILE_INSTANCE_LABEL"], "BETA")
        self.assertEqual(beta["CMUX_MOBILE_APP_PROFILE"], "cmux Beta CI")
        self.assertEqual(beta["CMUX_MOBILE_CONTENT_EXTENSION_PROFILE"], "cmux Beta CI Notification Content")
        self.assertEqual(beta["CMUX_MOBILE_SERVICE_EXTENSION_PROFILE"], "cmux Beta CI Notification Service")
        b.parse_version(beta["MARKETING_VERSION"])

    def test_appstores_build_otherwise(self):
        settings = self.PROJECT["settings"]["configs"]
        beta, store = settings["Beta"], settings["AppStore"]
        for key in ("SWIFT_ACTIVE_COMPILATION_CONDITIONS", "SWIFT_OPTIMIZATION_LEVEL", "CMUX_MOBILE_API_BASE",
                    "CMUX_MOBILE_CLOUD_API_BASE", "CMUX_MOBILE_TAG"):
            self.assertEqual(beta.get(key), store.get(key), key)
        for target in ("CmuxMobileApp", "CmuxMobileNotificationContent", "CmuxMobileNotificationService"):
            configs = self.PROJECT["targets"][target]["settings"]["configs"]
            self.assertEqual(configs["Beta"], configs["AppStore"], target)

    def test_export_compliance_is_answered_for_every_configuration(self):
        info = self.PROJECT["targets"]["CmuxMobileApp"]["info"]["properties"]
        self.assertIs(info.get("ITSAppUsesNonExemptEncryption"), False)

    def test_testflight_build_takes_the_beta_configuration_on_the_production_backend(self):
        script = (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text()
        self.assertIn("  TestFlight|AppStore|Beta)\n", script)
        self.assertIn("[[ $config == AppStore ]] && submittable=1", script, "Beta is TestFlight only")


class SignerFloor(unittest.TestCase):
    """testflight-build.sh's version and build floor, run against a stand-in asc. Run 47610668649's signer exited
    in it with no message: the runner's asc (2.1.0) answers a paginated list with nothing in it as `"data": null`,
    which the floor's parsers read as a list, and cmux β's record had no TestFlight train and no build yet."""

    def floor(self, answer: str, marketing: str = "1.0.0", number: str = "20261206050153.1"):
        script = (ROOT / "cmux-next-ios/scripts/testflight-build.sh").read_text()
        block = re.search(r'^log "versions"\n.*?^echo "version \$marketing.*?\n', script, re.M | re.S).group(0)
        stub = f"""asc_() {{ echo '{answer}'; }}
log() {{ printf '\\n==> %s\\n' "$*"; }}
json() {{ python3 -I -c "$1" 2>/dev/null; }}
die() {{ echo "error: $*" >&2; exit 1; }}
build_number_re='^[0-9]+(\\.[0-9]+)?$'
app_id=6843544087 app_name="cmux β" submittable=0 marketing=$1 build_number=$2
"""
        return subprocess.run(["bash", "-c", "set -euo pipefail\n" + stub + block, "_", marketing, number],
                              capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_a_record_with_no_train_and_no_build_takes_the_first_rc(self):
        for empty in ('{"data":null,"links":{}}', '{"data":[],"links":{}}'):
            run = self.floor(empty)
            self.assertEqual(run.returncode, 0, (empty, run.stderr))
            self.assertIn("version 1.0.0 (20261206050153.1); floor 0", run.stdout)

    def test_an_answer_it_cannot_read_stops_with_a_message(self):
        run = self.floor("Error: something App Store Connect said")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("error: could not read cmux β's TestFlight versions from App Store Connect", run.stderr)


class People(unittest.TestCase):
    def test_admins_and_maintainers_only(self):
        roles = {"aziz": "admin", "lawrence": "maintain", "dev": "write", "reader": "read"}.get
        self.assertEqual(b.check_people(["aziz", "aziz"], roles), [])
        self.assertEqual(b.check_people(["lawrence", "aziz"], roles), [])
        self.assertEqual(len(b.check_people(["dev"], roles)), 1)
        self.assertEqual(len(b.check_people(["stranger"], roles)), 1)
        # A person re-running someone else's dispatch is checked too.
        self.assertEqual(len(b.check_people(["aziz", "dev"], roles)), 1)

    def test_never_a_bot(self):
        roles = lambda login: "admin"  # noqa: E731
        self.assertIn("bot", b.check_people(["github-actions[bot]"], roles)[0])
        self.assertIn("bot", b.check_people(["aziz", "cmux-bot[bot]"], roles)[0])
        self.assertEqual(b.check_people(["", ""], roles), ["no actor named"])

    def fake_api(self, *, role="admin", on_branch=True, tag_sha=SHA):
        calls = []

        def api(path):
            calls.append(path)
            if "/collaborators/" in path:
                return {"role_name": role}
            if path.startswith(f"repos/{b.REPO}/compare/"):
                return {"status": "ahead" if on_branch else "diverged", "behind_by": 0 if on_branch else 3}
            if path == f"repos/{b.REPO}/git/ref/tags/v-beta-1":
                return {"ref": "refs/tags/v-beta-1"}
            if path == f"repos/{b.REPO}/commits/refs/tags/v-beta-1":
                return {"sha": tag_sha}
            if path == f"repos/{b.REPO}/commits/{SHA}":
                return {"sha": SHA}
            return None
        return api, calls

    def test_guard_resolves_a_commit_or_a_tag_on_the_branch(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"GITHUB_OUTPUT": f"{tmp}/o"}):
            api, _ = self.fake_api()
            self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["aziz"], api), 0)
            api, _ = self.fake_api()
            self.assertEqual(b.cmd_guard("v-beta-1", "1.1.0", "2", ["aziz"], api), 0)
            self.assertEqual(Path(f"{tmp}/o").read_text().splitlines(), [f"sha={SHA}", f"sha={SHA}"])

    def test_an_rc_branch_may_hold_the_commit(self):
        api, calls = self.fake_api()
        with tempfile.TemporaryDirectory() as tmp, mock.patch.dict(os.environ, {"GITHUB_OUTPUT": f"{tmp}/o"}):
            self.assertEqual(b.cmd_guard(SHA, "1.0.0", "1", ["aziz"], api, branch="rc/cmux-beta"), 0)
        self.assertIn(f"repos/{b.REPO}/compare/{SHA}...rc/cmux-beta?per_page=1", calls)
        self.assertEqual(b.check_branch("rc/cmux-beta-1.0.0"), [])
        for branch in ("feature/x", "rc/", "rc/a b", "refs/heads/rc/x", ""):
            self.assertTrue(b.check_branch(branch), branch)

    def test_people_alone(self):
        api, _ = self.fake_api()
        self.assertEqual(b.cmd_people(["aziz", "aziz"], api), 0)
        api, _ = self.fake_api(role="write")
        self.assertEqual(b.cmd_people(["aziz", "dev"], api), 1)
        self.assertEqual(b.cmd_people(["aziz", "renovate[bot]"], api), 1)

    def test_guard_refuses_before_reading_the_commit_when_the_person_may_not(self):
        api, calls = self.fake_api(role="write")
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["dev"], api), 1)
        self.assertFalse(any("/commits/" in c or "/compare/" in c for c in calls))

    def test_guard_refuses_a_commit_off_the_branch_a_branch_name_and_bad_inputs(self):
        api, _ = self.fake_api(on_branch=False)
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["aziz"], api), 1)
        api, _ = self.fake_api()
        self.assertEqual(b.cmd_guard("feat-cmux-next", "1.1.0", "1", ["aziz"], api), 1)
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["aziz"], api, branch="main"), 1)
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["aziz"], api, branch="rc/../main"), 1)
        self.assertEqual(b.cmd_guard(SHA, "1.1", "1", ["aziz"], api), 1)
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "0", ["aziz"], api), 1)
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1000", ["aziz"], api), 1)

    def test_a_commit_github_does_not_have_is_refused_not_a_crash(self):
        def run(argv, **kwargs):
            path = argv[2]
            if "/commits/" in path:
                return mock.Mock(returncode=1, stdout="", stderr=f"gh: No commit found for SHA: {SHA} (HTTP 422)")
            if "/collaborators/" in path:
                return mock.Mock(returncode=0, stdout='{"role_name": "admin"}', stderr="")
            return mock.Mock(returncode=1, stdout="", stderr="gh: Server Error (HTTP 500)")

        api = lambda path: b.gh_api(path, runner=run)  # noqa: E731
        self.assertEqual(b.cmd_guard(SHA, "1.1.0", "1", ["aziz"], api), 1)
        with self.assertRaises(RuntimeError):  # anything else is an outage, never read as "no such commit"
            api(f"repos/{b.REPO}/compare/{SHA}...feat-cmux-next")

    def test_a_spent_rate_limit_is_waited_out_not_read_as_a_refusal(self):
        answers = [mock.Mock(returncode=1, stdout="", stderr="gh: API rate limit exceeded for installation. If you "
                             "reach out to GitHub Support for help, please include the request ID X (HTTP 403)"),
                   mock.Mock(returncode=0, stdout='{"role_name": "admin"}', stderr="")]
        reset = mock.Mock(returncode=0, stdout='{"resources": {"core": {"remaining": 0, "reset": %d}}}' % (10**10),
                          stderr="")
        calls, slept = [], []

        def run(argv, **kwargs):
            calls.append(argv[2])
            return reset if argv[2] == "rate_limit" else answers.pop(0)

        found = b.gh_api(f"repos/{b.REPO}/collaborators/aziz/permission", runner=run, sleep=slept.append,
                         clock=lambda: 0.0, max_wait=600, tokens=["app"])
        self.assertEqual(found, {"role_name": "admin"})
        self.assertEqual(slept, [600], "waits for the reset, no longer than it may")

    def test_a_refusal_that_is_not_a_rate_limit_is_not_waited_on(self):
        def run(argv, **kwargs):
            if argv[2] == "rate_limit":
                return mock.Mock(returncode=0, stdout='{"resources": {"core": {"remaining": 4000, "reset": 1}}}')
            return mock.Mock(returncode=1, stdout="", stderr="gh: Resource not accessible by integration (HTTP 403)")

        slept = []
        with self.assertRaises(RuntimeError):
            b.gh_api(f"repos/{b.REPO}/collaborators/aziz/permission", runner=run, sleep=slept.append,
                     tokens=["app", "run"])
        self.assertEqual(slept, [])

    def test_the_wait_ends_at_its_bound(self):
        clock = iter(range(0, 10000, 100))

        def run(argv, **kwargs):
            if argv[2] == "rate_limit":
                return mock.Mock(returncode=0, stdout="{}")
            return mock.Mock(returncode=1, stdout="", stderr="gh: You have exceeded a secondary rate limit (HTTP 403)")

        with self.assertRaises(RuntimeError):
            b.gh_api("repos/x", runner=run, sleep=lambda s: None, clock=lambda: next(clock), max_wait=300,
                     tokens=["app", "run"])

    def test_the_run_token_answers_when_the_apps_quota_is_spent_or_it_may_not_read(self):
        for refusal in ("gh: API rate limit exceeded for installation ID 1 (HTTP 403)",
                        "gh: Resource not accessible by integration (HTTP 403)"):
            asked, slept = [], []

            def run(argv, env=None, **kwargs):
                token = (env or {}).get("GH_TOKEN")
                if argv[2] == "rate_limit":
                    return mock.Mock(returncode=0, stdout='{"resources": {"core": {"remaining": 9, "reset": 1}}}')
                asked.append(token)
                if token == "app":
                    return mock.Mock(returncode=1, stdout="", stderr=refusal)
                return mock.Mock(returncode=0, stdout='{"role_name": "maintain"}', stderr="")

            found = b.gh_api("repos/x/collaborators/aziz/permission", runner=run, sleep=slept.append,
                             tokens=["app", "run"])
            self.assertEqual(found, {"role_name": "maintain"}, refusal)
            self.assertEqual((asked, slept), (["app", "run"], []), refusal)

    def test_with_every_quota_spent_it_waits_for_the_soonest_reset_then_asks_the_app_again(self):
        resets = {"app": 1000 + 300, "run": 1000 + 900}
        answers = {"app": [mock.Mock(returncode=1, stdout="", stderr="gh: API rate limit exceeded (HTTP 403)"),
                           mock.Mock(returncode=0, stdout='{"role_name": "admin"}', stderr="")],
                   "run": [mock.Mock(returncode=1, stdout="", stderr="gh: Resource not accessible by integration "
                                     "(HTTP 403)")]}
        asked, slept = [], []

        def run(argv, env=None, **kwargs):
            token = env["GH_TOKEN"]
            if argv[2] == "rate_limit":
                spent = token == "app" or not answers["run"]
                return mock.Mock(returncode=0, stdout=json.dumps(
                    {"resources": {"core": {"remaining": 0 if spent else 5, "reset": resets[token]}}}))
            asked.append(token)
            return answers[token].pop(0)

        with mock.patch.object(b.time, "time", return_value=1000):
            found = b.gh_api("repos/x/collaborators/aziz/permission", runner=run, sleep=slept.append,
                             clock=lambda: 0.0, tokens=["app", "run"])
        self.assertEqual(found, {"role_name": "admin"})
        self.assertEqual(asked, ["app", "run", "app"])
        self.assertEqual(slept, [305], "the App's reset, though the run token may not read at all")

    def test_a_wait_past_the_jobs_end_fails_now_naming_the_reset(self):
        # JOB_END_EPOCH (scripts/ci/job_deadline.py): a real wait the runner would cut off mid-sleep is a named red
        # now, not a cancelled job with no verdict (tests/test_ratelimit_waits_honor_deadline.py).
        now = int(b.time.time())

        def run(argv, **kwargs):
            if argv[2] == "rate_limit":
                return mock.Mock(returncode=0, stdout=json.dumps({"resources": {"core": {"remaining": 0, "reset": now}}}))
            return mock.Mock(returncode=1, stdout="", stderr="gh: API rate limit exceeded for installation (HTTP 403)")

        # The second clock read is the only wait: should the deadline go unread, the call sleeps those few seconds
        # once, then its bound has passed and it raises RuntimeError, not SystemExit.
        clock = iter([0.0, 0.0, 100.0, 100.0]).__next__
        with mock.patch.dict(os.environ, {"JOB_END_EPOCH": str(now + 60)}), \
                mock.patch("sys.stderr", new_callable=io.StringIO) as err, self.assertRaises(SystemExit) as stop:
            b.gh_api("repos/x/collaborators/aziz/permission", runner=run, clock=clock, max_wait=30, tokens=["app"])
        self.assertEqual(stop.exception.code, 1)
        self.assertIn("rate-limited until", err.getvalue())
        self.assertIn("gh api repos/x/collaborators/aziz/permission", err.getvalue())

    def test_tokens_are_the_apps_then_the_runs(self):
        self.assertEqual(b.api_tokens({"GH_TOKEN": "app", "GH_FALLBACK_TOKEN": "run"}), ["app", "run"])
        self.assertEqual(b.api_tokens({"GH_TOKEN": "", "GH_FALLBACK_TOKEN": "run"}), ["run"])
        self.assertEqual(b.api_tokens({"GH_TOKEN": "run", "GH_FALLBACK_TOKEN": "run"}), ["run"])
        self.assertEqual(b.api_tokens({}), [""])

    def test_a_failed_mint_puts_every_gh_call_on_the_run_token(self):
        with mock.patch.dict(b.os.environ, {"GH_TOKEN": "", "GH_FALLBACK_TOKEN": "run", "ACTOR": "aziz",
                                            "TRIGGERING_ACTOR": "aziz"}), \
                mock.patch.object(b, "cmd_people", return_value=0) as people:
            self.assertEqual(b.main(["people"]), 0)
            self.assertEqual(b.os.environ["GH_TOKEN"], "run", "ios_internal_notes' gh calls read GH_TOKEN")
        people.assert_called_once()

    def test_promote_guard(self):
        api, _ = self.fake_api()
        self.assertEqual(b.cmd_guard_promote("20261206041500.1", ["aziz"], api), 0)
        self.assertEqual(b.cmd_guard_promote("1.1.0; rm", ["aziz"], api), 1)
        api, _ = self.fake_api(role="triage")
        self.assertEqual(b.cmd_guard_promote("20261206041500.1", ["dev"], api), 1)


class Plan(unittest.TestCase):
    def test_the_first_rc(self):
        number, _ = b.plan("1.1.0", 1, ["1.0"], {}, [], NOW)
        self.assertEqual(number, "20261206041500.1")

    def test_never_below_the_highest_version(self):
        with self.assertRaisesRegex(ValueError, "below 1.2.0"):
            b.plan("1.1.0", 1, [], {"1.2.0": ["20261206000000.1"]}, [], NOW)
        with self.assertRaisesRegex(ValueError, "below 1.5"):
            b.plan("1.1.0", 1, ["1.5"], {}, [], NOW)

    def test_each_rc_above_the_versions_last(self):
        trains = {"1.1.0": ["20261206000000.1", "20261206010000.2"]}
        self.assertEqual(b.plan("1.1.0", 3, [], trains, [], NOW)[0], "20261206041500.3")
        with self.assertRaisesRegex(ValueError, "RC 3"):
            b.plan("1.1.0", 2, [], trains, [], NOW)
        # A new version starts its RCs again.
        self.assertEqual(b.plan("1.2.0", 1, [], trains, [], NOW)[0], "20261206041500.1")

    def test_the_build_number_climbs_when_the_clock_does_not(self):
        number, _ = b.plan("1.1.0", 2, [], {"1.1.0": ["20261206041500.1"]}, ["20261206041500.1"], NOW)
        self.assertEqual(number, "20261206041501.2")

    def test_the_build_number_fits_app_store_connect(self):
        number, _ = b.plan("1.1.0", 999, [], {}, [], NOW)
        self.assertLessEqual(len(number), 18)
        self.assertRegex(number, b.LANE_BUILD)

    def test_parallel_people_invites_and_newest_beta_ref(self):
        import threading

        role_barrier = threading.Barrier(2, timeout=5.0)
        def role_of(login: str) -> str:
            role_barrier.wait()
            return "admin" if login == "alice" else "triage"

        problems = b.check_people(["alice", "bob"], role_of)
        self.assertEqual(len(problems), 1)
        self.assertIn("bob", problems[0])

        inv_barrier = threading.Barrier(3, timeout=5.0)
        asc = FakeAsc(testers=[("t1", "NOT_INVITED"), ("t2", "NOT_INVITED"), ("t3", "NOT_INVITED"), ("t4", "INSTALLED")])
        real_call = asc.call
        def gated_call(method, path, body=None, seconds=90):
            if path == "/v1/betaTesterInvitations":
                inv_barrier.wait()
            return real_call(method, path, body, seconds)
        asc.call = gated_call
        self.assertEqual(b.invite_team(asc, b.APP_ID, asc.groups[0]), (3, 0, 1))

        wave_barrier = threading.Barrier(4, timeout=5.0)
        want_sha = "a" * 40
        def fake_api(path: str):
            if "/workflows/" in path:
                return {"workflow_runs": [{"id": 10}, {"id": 9}, {"id": 8}, {"id": 7}]}
            wave_barrier.wait()
            if "/runs/9/" in path:
                return {"jobs": [{"name": f"Archive Beta configuration (unsigned, no secrets) | source 20261206041500.1 {want_sha}"}]}
            return {"jobs": []}

        got = b.newest_beta_ref({"data": [{"attributes": {"version": "20261206041500.1"}}]}, api=fake_api)
        self.assertEqual(got, want_sha)


class FakeAsc:
    """cmux β in App Store Connect, answered by path; records every call."""

    def __init__(self, *, build_state="VALID", internal="READY_FOR_BETA_TESTING", external="READY_FOR_BETA_SUBMISSION",
                 record=(b.APP_NAME, b.BUNDLE_ID), team_all=True, linked=(), whats_new=None, number="20261206041500.1",
                 testers=None, refuse_invite=(), setup=True, submission_conflict=False, review_lag=0):
        self.calls = []
        self.setup, self.submission_conflict, self.review_lag = setup, submission_conflict, review_lag
        self.testers = [{"id": i, "attributes": {"state": state}} for i, state in
                        (testers if testers is not None else [("t1", "NOT_INVITED"), ("t2", "INSTALLED")])]
        self.refuse_invite = set(refuse_invite)
        self.record, self.internal, self.external = record, internal, external
        self.number = number
        self.build = {"id": "b1", "attributes": {"version": number, "processingState": build_state,
                                                 "usesNonExemptEncryption": None, "expired": False}}
        self.compliance = None
        self.groups = [
            {"id": "team", "attributes": {"name": b.TEAM_GROUP, "isInternalGroup": True, "hasAccessToAllBuilds": team_all}},
            {"id": "public", "attributes": {"name": b.PUBLIC_GROUP, "isInternalGroup": False,
                                            "publicLink": "https://testflight.apple.com/join/example"}}]
        self.linked = {"team": list(linked), "public": []}
        self.localization = None if whats_new is None else {"id": "l1", "attributes": {"locale": "en-US", "whatsNew": whats_new}}

    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]

    def call(self, method, path, body=None, seconds=90):
        self.calls.append((method, path, body))
        if method == "PATCH" and path == "/v1/builds/b1":
            self.compliance = body["data"]["attributes"]["usesNonExemptEncryption"]
        elif path == "/v1/betaBuildLocalizations" and method == "POST":
            self.localization = {"id": "l1", "attributes": {"locale": "en-US", "whatsNew": body["data"]["attributes"]["whatsNew"]}}
        elif path == "/v1/betaBuildLocalizations/l1" and method == "PATCH":
            self.localization["attributes"]["whatsNew"] = body["data"]["attributes"]["whatsNew"]
        elif path.startswith("/v1/betaGroups/") and method == "POST":
            self.linked[path.split("/")[3]].append({"id": body["data"][0]["id"]})
        elif path == "/v1/betaAppReviewSubmissions" and method == "POST":
            if self.submission_conflict:
                self.external = "WAITING_FOR_BETA_REVIEW"
                raise RuntimeError("App Store Connect POST /v1/betaAppReviewSubmissions answered 409 ['ENTITY_ERROR']")
            self.external = "WAITING_FOR_BETA_REVIEW" if not self.review_lag else self.external
        elif path == "/v1/betaTesterInvitations" and method == "POST":
            tester = body["data"]["relationships"]["betaTester"]["data"]["id"]
            assert body["data"]["relationships"]["app"]["data"]["id"] == b.APP_ID
            if tester in self.refuse_invite:
                raise RuntimeError("App Store Connect POST /v1/betaTesterInvitations answered 409 ['STATE_ERROR']")
            next(t for t in self.testers if t["id"] == tester)["attributes"]["state"] = "INVITED"
        else:
            raise AssertionError(f"unexpected {method} {path}")
        return {}

    def get(self, path, **query):
        self.calls.append(("GET", path, query))
        if path == f"/v1/apps/{b.APP_ID}":
            return {"data": {"attributes": {"name": self.record[0], "bundleId": self.record[1]}}}
        if path.endswith("/betaGroups"):
            return {"data": self.groups}
        if path == "/v1/builds":
            return {"data": [self.build] if query.get("filter[version]") == self.number else []}
        if path == "/v1/builds/b1":
            return {"data": {"attributes": {"usesNonExemptEncryption": self.compliance}}}
        if path == "/v1/builds/b1/betaBuildLocalizations":
            return {"data": [self.localization] if self.localization else []}
        if path == "/v1/builds/b1/buildBetaDetail":
            if self.review_lag and any(p == "/v1/betaAppReviewSubmissions" for _, p, _ in self.writes()):
                self.review_lag -= 1
                if not self.review_lag:
                    self.external = "WAITING_FOR_BETA_REVIEW"
            return {"data": {"attributes": {"internalBuildState": self.internal, "externalBuildState": self.external}}}
        if path == f"/v1/apps/{b.APP_ID}/betaAppLocalizations":
            assert "password" not in str(query).lower()
            full = {"locale": "en-US", "description": "The cmux iPhone app.", "feedbackEmail": "x@example.com"}
            return {"data": [{"attributes": full if self.setup else {"locale": "en-US", "description": ""}}]}
        if path == f"/v1/apps/{b.APP_ID}/betaAppReviewDetail":
            assert "password" not in str(query).lower(), "the demo account's password is never read"
            names = ("contactFirstName", "contactLastName", "contactPhone", "contactEmail", "demoAccountName")
            attrs = {k: ("x" if self.setup else "") for k in names}
            return {"data": {"attributes": {**attrs, "demoAccountRequired": True}}}
        if path == "/v1/betaGroups/team/betaTesters":
            assert "email" not in query.get("fields[betaTesters]", ""), "the run never reads testers' emails"
            return {"data": self.testers}
        if path.startswith("/v1/betaGroups/") and path.endswith("/relationships/builds"):
            return {"data": self.linked[path.split("/")[3]]}
        raise AssertionError(f"unexpected GET {path}")


class Quiet(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        patcher = mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(self.dir / "o"), "GITHUB_STEP_SUMMARY": str(self.dir / "s")})
        patcher.start()
        self.addCleanup(patcher.stop)


class Distribute(Quiet):
    def test_team_only_with_what_to_test_and_compliance(self):
        note = self.dir / "note.txt"
        note.write_text("Terminal keeps its scroll position.")
        asc = FakeAsc()
        self.assertEqual(b.cmd_distribute(b.APP_ID, "20261206041500.1", note, b.TEAM_GROUP, asc=asc, sleep=lambda s: None), 0)
        self.assertIs(asc.compliance, False)
        self.assertEqual(asc.localization["attributes"]["whatsNew"], note.read_text().strip())
        paths = [c[1] for c in asc.writes()]
        self.assertNotIn("/v1/betaAppReviewSubmissions", paths)
        self.assertFalse(any("/betaGroups/public" in p for p in paths), "the build never reaches the public group")

    def test_invites_the_team_testers_not_invited_yet(self):
        note = self.dir / "note.txt"
        note.write_text("x")
        asc = FakeAsc(testers=[("t1", "NOT_INVITED"), ("t2", "INVITED"), ("t3", "INSTALLED"), ("t4", "NOT_INVITED")],
                      refuse_invite={"t4"})
        self.assertEqual(b.cmd_distribute(b.APP_ID, "20261206041500.1", note, b.TEAM_GROUP, asc=asc, sleep=lambda s: None), 0)
        invites = [body["data"]["relationships"]["betaTester"]["data"]["id"] for m, p, body in asc.writes()
                   if p == "/v1/betaTesterInvitations"]
        self.assertEqual(invites, ["t1", "t4"])
        self.assertEqual([t["attributes"]["state"] for t in asc.testers], ["INVITED", "INVITED", "INSTALLED", "NOT_INVITED"])
        summary = (self.dir / "s").read_text()
        self.assertIn("testers invited now 1, already invited 2, NOT INVITED 1", summary)
        # Invited once the team can install the build: App Store Connect refuses an invite before that.
        paths = [p for _, p, _ in asc.calls]
        self.assertLess(paths.index("/v1/builds/b1/buildBetaDetail"), paths.index("/v1/betaTesterInvitations"))

    def test_refuses_another_record_and_an_empty_note(self):
        note = self.dir / "note.txt"
        note.write_text("x")
        with self.assertRaises(SystemExit):
            b.cmd_distribute(b.APP_ID, "20261206041500.1", note, b.TEAM_GROUP, asc=FakeAsc(record=("cmux", "com.cmux.app")))
        note.write_text("  ")
        with self.assertRaises(SystemExit):
            b.cmd_distribute(b.APP_ID, "20261206041500.1", note, b.TEAM_GROUP, asc=FakeAsc())


class Promote(Quiet):
    NOTE = "Terminal keeps its scroll position."
    LEGACY_LEAD = f"cmux β 1.1.0 RC 1, feat-cmux-next {SHA[:12]}."

    def test_promotes_a_build_the_team_has(self):
        asc = FakeAsc(whats_new=self.NOTE)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 0)
        writes = [(m, p) for m, p, _ in asc.writes()]
        self.assertEqual(writes, [("POST", "/v1/betaGroups/public/relationships/builds"),
                                  ("POST", "/v1/betaAppReviewSubmissions")])
        self.assertEqual(asc.localization["attributes"]["whatsNew"], self.NOTE, "no text given: the note stays")

    def test_new_text_replaces_legacy_metadata_and_copy(self):
        asc = FakeAsc(whats_new=f"{self.LEGACY_LEAD}\n\n{self.NOTE}")
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", "Try the new terminal.", b.TEAM_GROUP,
                                       b.PUBLIC_GROUP, asc=asc), 0)
        self.assertEqual(asc.localization["attributes"]["whatsNew"], "Try the new terminal.")

    def test_promoting_an_older_build_removes_generated_metadata_without_new_copy(self):
        current = f"{self.LEGACY_LEAD}\n\nChanges since the last cmux β build (ffffffffffff):\n\n{self.NOTE}"
        asc = FakeAsc(whats_new=current)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 0)
        self.assertEqual(asc.localization["attributes"]["whatsNew"],
                         f"Changes since the last cmux β build:\n\n{self.NOTE}")

    def test_plain_copy_and_user_written_hex_text_survive_promotion(self):
        note = "Try reconnecting.\n\nReport an example such as abcdef012345 if it appears in your terminal."
        asc = FakeAsc(whats_new=note)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 0)
        self.assertEqual(asc.localization["attributes"]["whatsNew"], note)

    def test_only_the_generated_intro_loses_its_baseline(self):
        note = (f"{self.LEGACY_LEAD}\n\nNo app changes since the last cmux β build (ffffffffffff).\n\n"
                "An example value (abcdef012345) remains part of these instructions.")
        self.assertEqual(b.promoted_note(note, None),
                         "No app changes since the last cmux β build.\n\n"
                         "An example value (abcdef012345) remains part of these instructions.")

    def test_a_group_that_links_the_build_counts(self):
        asc = FakeAsc(team_all=False, linked=[{"id": "b1"}], whats_new=self.NOTE)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 0)

    def assert_refused(self, asc, number="20261206041500.1", text=None):
        self.assertEqual(b.cmd_promote(b.APP_ID, number, text, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 1)
        self.assertEqual(asc.writes(), [], "a refusal changes nothing")

    def test_refuses_a_build_still_processing_or_missing(self):
        self.assert_refused(FakeAsc(build_state="PROCESSING", internal="PROCESSING", whats_new=self.NOTE))
        self.assert_refused(FakeAsc(whats_new=self.NOTE), number="20261206041500.2")

    def test_refuses_a_build_not_in_the_team_group(self):
        self.assert_refused(FakeAsc(team_all=False, whats_new=self.NOTE))
        self.assert_refused(FakeAsc(internal="MISSING_EXPORT_COMPLIANCE", whats_new=self.NOTE))

    def test_refuses_a_rejected_build_and_a_build_without_a_note(self):
        self.assert_refused(FakeAsc(external="BETA_REJECTED", whats_new=self.NOTE))
        self.assert_refused(FakeAsc())

    def test_refuses_while_the_beta_review_setup_is_missing(self):
        asc = FakeAsc(whats_new=self.NOTE, setup=False)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 1)
        self.assertEqual(asc.writes(), [])

    def test_a_refused_submission_reads_the_state_instead_of_crashing(self):
        asc = FakeAsc(whats_new=self.NOTE, submission_conflict=True)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc,
                                       sleep=lambda s: None), 0)

    def test_waits_for_the_state_to_catch_up(self):
        asc = FakeAsc(whats_new=self.NOTE, review_lag=3)
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc,
                                       sleep=lambda s: None), 0)
        self.assertEqual(asc.external, "WAITING_FOR_BETA_REVIEW")

    def test_a_build_already_in_review_is_not_submitted_twice(self):
        asc = FakeAsc(whats_new=self.NOTE, external="WAITING_FOR_BETA_REVIEW")
        self.assertEqual(b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.TEAM_GROUP, b.PUBLIC_GROUP, asc=asc), 0)
        self.assertNotIn("/v1/betaAppReviewSubmissions", [p for _, p, _ in asc.writes()])

    def test_refuses_the_wrong_groups(self):
        asc = FakeAsc(whats_new=self.NOTE)
        with self.assertRaises(SystemExit):
            b.cmd_promote(b.APP_ID, "20261206041500.1", None, b.PUBLIC_GROUP, b.TEAM_GROUP, asc=asc)
        self.assertEqual(asc.writes(), [])


class Notes(unittest.TestCase):
    def test_the_persons_copy_is_the_whole_note(self):
        text = "Welcome to the cmux beta.\n\nTry reconnecting to your Mac."
        self.assertEqual(b.compose("1.1.0", 2, SHA, f"  {text}\n"), text)

    def test_a_persons_text_stays_within_apples_character_limit(self):
        note = b.compose("1.1.0", 1, SHA, "🖥️" * 5000)
        self.assertTrue(note.startswith("🖥️"))
        self.assertLessEqual(b.notes_lib.ui_len(note), b.NOTE_LIMIT)
        self.assertNotIn("RC", note)
        self.assertNotIn(SHA[:12], note)

    def test_the_default_note_lists_changes_since_the_last_beta(self):
        commits = [{"oid": "c1", "subject": "Terminal keeps its scroll position (#1)", "files": ["cmux-next-ios/App/x.swift"]}]
        intro, groups = b.changes(SHA, "f" * 40, commits, {})
        self.assertEqual(intro, "Changes since the last cmux β build:")
        self.assertTrue(groups)
        note = b.compose("1.1.0", 2, SHA, None, intro, groups)
        self.assertTrue(note.startswith(intro), note)
        self.assertIn("Terminal keeps its scroll position", note)
        for private in ("RC 2", "feat-cmux-next", SHA[:12], "ffffffffffff"):
            self.assertNotIn(private, note)
        intro, _ = b.changes(SHA, None, commits, {})
        self.assertTrue(intro.startswith("The first cmux β build."))

    def test_no_changes_and_first_build_do_not_expose_source_details(self):
        for base, expected in (("f" * 40, "No app changes since the last cmux β build."),
                               (None, "The first cmux β build.")):
            with self.subTest(base=base):
                intro, groups = b.changes(SHA, base, [], {})
                self.assertEqual(b.compose("1.1.0", 2, SHA, None, intro, groups), expected)

    def test_upload_fallback_is_user_copy_and_keeps_an_existing_note(self):
        step = next(step for step in load(BUILD_WORKFLOW)["jobs"]["upload"]["steps"]
                    if step.get("name") == "What to Test")
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            env = dict(os.environ, RUNNER_TEMP=temp, VERSION="1.1.0", RC="2", SHA=SHA)
            for existing in (None, "Try reconnecting to your Mac.\n"):
                with self.subTest(existing=existing):
                    if existing:
                        (root / "notes/what-to-test.txt").write_text(existing)
                    result = subprocess.run(["bash", "-c", step["run"]], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    note = (root / "what-to-test.txt").read_text()
                    self.assertTrue(note.strip())
                    for private in ("RC 2", "feat-cmux-next", SHA[:12]):
                        self.assertNotIn(private, note)
                    if existing:
                        self.assertEqual(note, existing)


class SourceReceipts(unittest.TestCase):
    NUMBER = "20261206041500.2"
    LEGACY = f"cmux β 1.1.0 RC 2, feat-cmux-next {SHA[:12]}.\n\nTry reconnecting."

    def asc_builds(self, note="Try reconnecting."):
        return {"data": [{"id": "newest", "attributes": {"version": self.NUMBER},
                          "relationships": {"betaBuildLocalizations": {"data": [{"id": "new-note"}]}}}],
                "included": [{"id": "new-note", "type": "betaBuildLocalizations",
                              "attributes": {"locale": "en-US", "whatsNew": note}}]}

    def receipt_boundary(self, *, number=None, sha=SHA, present=True, jobs_by_run=None):
        calls = []
        job = {"name": f"Archive Beta configuration (unsigned, no secrets) | source {number or self.NUMBER} {sha}"}
        jobs_by_run = jobs_by_run if jobs_by_run is not None else {23: [job] if present else []}

        def api(path):
            calls.append(path)
            if path == (f"repos/{b.REPO}/actions/workflows/ios-beta-testflight.yml/runs"
                        "?event=workflow_dispatch&branch=rc%2Fcnx-ios-builder&per_page=20"):
                return {"workflow_runs": [{"id": run_id, "head_sha": "e" * 40} for run_id in jobs_by_run]}
            for run_id, jobs in jobs_by_run.items():
                if path == f"repos/{b.REPO}/actions/runs/{run_id}/jobs?filter=all&per_page=100":
                    return {"jobs": jobs}
            self.fail(f"unexpected request outside the beta builder's dispatched runs: {path}")

        return api, calls

    def test_exact_build_receipt_recovers_source_without_public_metadata(self):
        api, calls = self.receipt_boundary()
        self.assertEqual(b.newest_beta_ref(self.asc_builds(), api=api), SHA)
        self.assertEqual(len(calls), 2, "read the build's archive job, not the builder branch's head SHA")

    def test_mismatched_or_invalid_receipt_never_uses_another_source(self):
        for change in ({"number": "20261206041500.1"}, {"number": self.NUMBER + "0"},
                       {"sha": "not-a-commit"}, {"sha": SHA[:12]}):
            with self.subTest(change=change):
                api, _ = self.receipt_boundary(**change)
                self.assertIsNone(b.newest_beta_ref(self.asc_builds(), api=api))

    def test_a_newer_run_for_another_build_does_not_hide_the_processed_builds_source(self):
        prefix = "Archive Beta configuration (unsigned, no secrets) | source"
        api, calls = self.receipt_boundary(jobs_by_run={
            24: [{"name": f"{prefix} 20261206050000.3 {'f' * 40}"}],
            23: [{"name": f"{prefix} {self.NUMBER} {SHA}"}]})
        self.assertEqual(b.newest_beta_ref(self.asc_builds(), api=api), SHA)
        self.assertEqual(len(calls), 3)

    def test_a_legacy_build_without_a_receipt_keeps_its_baseline(self):
        api = mock.Mock()
        self.assertEqual(b.newest_beta_ref(self.asc_builds(self.LEGACY), api=api), SHA[:12])
        api.assert_not_called()

    def test_no_receipt_or_legacy_metadata_has_no_baseline(self):
        api, _ = self.receipt_boundary(present=False)
        self.assertIsNone(b.newest_beta_ref(self.asc_builds(), api=api))

    def test_a_nonfirst_builds_legacy_note_is_not_the_latest_builds_source(self):
        data = self.asc_builds()
        data["data"].append({"id": "old", "attributes": {"version": "20261206041500.1"},
                             "relationships": {"betaBuildLocalizations": {"data": [{"id": "old-note"}]}}})
        data["included"].append({"id": "old-note", "type": "betaBuildLocalizations",
                                  "attributes": {"locale": "en-US", "whatsNew": self.LEGACY}})
        api, _ = self.receipt_boundary(present=False)
        self.assertIsNone(b.newest_beta_ref(data, api=api))

    def test_no_asc_build_needs_no_github_lookup(self):
        api = mock.Mock()
        self.assertIsNone(b.newest_beta_ref({"data": []}, api=api))
        api.assert_not_called()


if __name__ == "__main__":
    unittest.main()
