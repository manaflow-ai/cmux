"""The hosted light-job credential guard (scripts/ci/hosted_light_policy.py), RFD 0106 row R3.

These tests moved here unchanged from the deleted test_runner_routing_table.py so the guard keeps its coverage.
"""

from __future__ import annotations

import json
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))
import hosted_light_policy as hlp  # noqa: E402
import workflow_jobs  # noqa: E402,F401


class HostedLightPolicyTests(unittest.TestCase):
    def test_nightly_reservation_requires_exact_scope_and_label(self):
        term = ("github.repository == 'manaflow-ai/cmux' && "
                "needs.decide.outputs.track == 'nightly-next' && github.run_attempt == 1 && "
                "vars.CI_NIGHTLY_ONLY_RUNNER == 'glaeda-nightly-only-m4pro' && vars.CI_NIGHTLY_ONLY_RUNNER")
        self.assertTrue(hlp.nightly_reservation(term))
        for old, new in (("manaflow-ai/cmux", "another/repo"), ("nightly-next", "nightly"),
                         ("github.run_attempt == 1", "github.run_attempt >= 1"),
                         ("glaeda-nightly-only-m4pro", "glaeda-unregistered"),
                         ("vars.CI_NIGHTLY_ONLY_RUNNER == 'glaeda-nightly-only-m4pro' && ", "")):
            with self.subTest(old=old, new=new):
                self.assertFalse(hlp.nightly_reservation(term.replace(old, new)))

    def test_portable_bootstrap_exception_requires_read_only_secretless_route(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            key = "controls.yml#portable-placement"
            policy.write_text(json.dumps({
                "job_classes": {"portable-checks": {"needs": "any"}},
                "portable_light_jobs": {key: {"class": "portable-checks", "reason": "placement"}}}))
            route = ("${{ github.run_attempt == 1 && 'ubuntu-24.04' || "
                     "fromJSON(vars.RUNNER_POOLS).linux_2 }}")
            job = {"runs-on": route, "permissions": {"contents": "read"},
                   "steps": [{"run": "python3 scripts/ci/side_lane_placement.py"}]}
            for changed, accepted in (({}, True), ({"permissions": {"contents": "write"}}, False),
                                      ({"environment": "release"}, False),
                                      ({"runs-on": route.replace("github.run_attempt == 1", "vars.CI_LIGHT_LANE_RUNNER || github.run_attempt == 1")}, False),
                                      ({"runs-on": route.replace("github.run_attempt == 1", "vars.CI_SIDE_LANE_RUNNER || github.run_attempt == 1")}, False),
                                      ({"runs-on": route.replace("github.run_attempt == 1 && 'ubuntu-24.04' || ", "")}, False),
                                      ({"runs-on": route.replace(" || fromJSON(vars.RUNNER_POOLS).linux_2", "")}, False)):
                with self.subTest(changed=changed):
                    (workflows / "controls.yml").write_text(yaml.safe_dump({
                        "jobs": {"portable-placement": workflow_jobs.copy_job(job, changed)}}, width=10000))
                    problems, allowed = hlp.hosted_light_policy(policy, workflows)
                    self.assertEqual(not problems, accepted, problems)
                    self.assertEqual(bool(allowed), accepted)

    def test_reserved_bootstrap_keeps_declared_hosted_overflow_and_retries(self):
        term = ("github.repository == 'manaflow-ai/cmux' && github.ref == 'refs/heads/nightly-next' && "
                "github.run_attempt == 1 && vars.CI_NIGHTLY_ONLY_RUNNER == 'glaeda-nightly-only-m4pro' && "
                "vars.CI_NIGHTLY_ONLY_RUNNER")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            policy.write_text(json.dumps({
                "job_classes": {"portable-checks": {"needs": "any"}},
                "hosted_light_jobs": {"nightly.yml#decide": {"class": "portable-checks", "reason": "routing"}}}))
            for guard, accepted in ((term, True), (term.replace(" == 1", " >= 1"), False)):
                route = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || " + guard +
                         " || github.run_attempt == 1 && 'ubuntu-24.04' || 'blacksmith-32vcpu-ubuntu-2404' }}")
                (workflows / "nightly.yml").write_text("jobs:\n  decide:\n    runs-on: " + route + "\n")
                problems, allowed = hlp.hosted_light_policy(policy, workflows)
                self.assertEqual(not problems, accepted)
                self.assertEqual(bool(allowed), accepted)

    def test_hosted_light_policy_is_central_and_rejects_release_and_hosted_mac(self):
        route = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && 'ubuntu-24.04' || 'blacksmith-16vcpu-ubuntu-2404' }}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                "hosted_light_jobs": {"nightly.yml#decide": {"class": "portable-checks", "reason": "routing"}}}))
            path = workflows / "nightly.yml"
            baseline = {"runs-on": route, "environment": "ci-routing-agent", "steps": [{"run": "python3 decide.py"}]}
            for change, error in (({}, False), ({"environment": "release"}, True),
                                  ({"environment": {"name": "ci-routing-agent"}}, True),
                                  ({"environment": {"name": "ci-routing-agent", "deployment": False}}, False),
                                  # ci.yml's router: the routing environment off pull requests, none on them.
                                  ({"environment": "${{ github.event_name != 'pull_request' && 'ci-routing-agent' || '' }}"}, False),
                                  ({"environment": "${{ github.event_name != 'pull_request' && 'release' || '' }}"}, True),
                                  ({"environment": "${{ vars.ROUTING_ENVIRONMENT }}"}, True),
                                  ({"runs-on": route.replace("16vcpu", "8vcpu")}, False),
                                  ({"runs-on": route.replace("16vcpu", "4vcpu")}, True),
                                  ({"runs-on": route.replace(" || 'blacksmith-16vcpu", " || vars.CI_CLOUD_OVERFLOW_SAVED && 'blacksmith-16vcpu-ubuntu-2404' || 'blacksmith-8vcpu")}, False),
                                  ({"runs-on": route.replace(" || 'blacksmith-16vcpu", " || vars.OTHER && 'blacksmith-16vcpu-ubuntu-2404' || 'blacksmith-8vcpu")}, True),
                                  # ci.yml's router: the fork pull request branch, then hosted, then the ephemeral mirror.
                                  ({"runs-on": route.replace("'ubuntu-24.04' || github.run_attempt", "'ubuntu-24.04' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'blacksmith-4vcpu-ubuntu-2404' || github.run_attempt").replace(" || 'blacksmith-16vcpu", " || contains(fromJSON('[\"blacksmith-8vcpu-ubuntu-2404\",\"blacksmith-16vcpu-ubuntu-2404\"]'), vars.LINUX_RUNNER) && vars.LINUX_RUNNER || 'blacksmith-16vcpu")}, False),
                                  ({"runs-on": route.replace(" || 'blacksmith-16vcpu", " || contains(fromJSON('[\"glaeda-std\"]'), vars.LINUX_RUNNER) && vars.LINUX_RUNNER || 'blacksmith-16vcpu")}, True),
                                  ({"runs-on": route.replace(" || 'blacksmith-16vcpu", " || vars.LINUX_RUNNER || 'blacksmith-16vcpu")}, True),
                                  # Any job may retry on the reconciled pool (Leo, 2026-11-19: "if 99.99999% of the code is
                                  # ours, there's literally nothing to be concerned about"); a secret it never declared is
                                  # still refused (the declared one: the trusted selector test below).
                                  ({"runs-on": route.replace("'blacksmith-16vcpu-ubuntu-2404'", "fromJSON(vars.RUNNER_POOLS).linux")}, False),
                                  ({"runs-on": route.replace("'blacksmith-16vcpu-ubuntu-2404'", "fromJSON(vars.RUNNER_POOLS).linux"),
                                    "env": {"KEY": "${{ secrets.GLAEDA_ROUTE_APP_KEY }}"}}, True),
                                  ({"env": {"KEY": "${{ secrets.CMUX_RELEASE_APP_KEY }}"}}, True),
                                  ({"steps": [{"run": "codesign app"}]}, True),
                                  ({"runs-on": route.replace("github.run_attempt == 1 && 'ubuntu-24.04'", "'macos-26'")}, True),
                                  ({"runs-on": route.replace("github.run_attempt == 1 &&", "github.run_attempt > 0 &&")}, True),
                                  ({"runs-on": route.replace(" || 'blacksmith-16vcpu-ubuntu-2404'", " || 'unserved-fleet' || 'blacksmith-16vcpu-ubuntu-2404'")}, True)):
                import yaml
                # The identical line on undeclared signing work must not inherit the exception.
                path.write_text(yaml.safe_dump({"jobs": {"decide": {**baseline, **change},
                    "undeclared": {"runs-on": route}}}, sort_keys=False, width=10000))
                problems, allowed = hlp.hosted_light_policy(policy, workflows)
                with self.subTest(change=change):
                    self.assertEqual(bool(problems), error, problems)
                    self.assertEqual(len(allowed), 0 if error else 1)
                    if not error:
                        number = int(allowed[0].rsplit(":", 1)[1])
                        self.assertEqual(path.read_text().splitlines()[number - 1].strip(), "runs-on: " + workflow_jobs.single_runs_on({**baseline, **change}))
            policy.write_text(json.dumps({"job_classes": {}, "hosted_light_jobs": {}}))
            self.assertEqual(hlp.hosted_light_policy(policy, workflows), ([], []))

    def test_hosted_light_policy_accepts_next_only_hosted_fallback(self):
        import yaml
        route = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || needs.decide.outputs.track == 'nightly-next' && (needs.decide.outputs.early_attempt == format('{0}', github.run_attempt) && needs.decide.outputs.early_resolve_runner) || needs.decide.outputs.track == 'nightly-next' && github.run_attempt == 1 && 'ubuntu-24.04' || vars.LINUX_RUNNER == 'blacksmith-16vcpu-ubuntu-2404' && 'blacksmith-16vcpu-ubuntu-2404' || 'blacksmith-32vcpu-ubuntu-2404' }}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); workflows = root / "workflows"; workflows.mkdir()
            policy = root / "runners.json"
            policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                "hosted_light_jobs": {"nightly.yml#resolve": {"class": "portable-checks", "reason": "routing"}}}))
            (workflows / "nightly.yml").write_text(yaml.safe_dump({"jobs": {"resolve": {
                "runs-on": route, "steps": [{"run": "python3 resolve.py"}]}}}, sort_keys=False, width=10000))
            problems, allowed = hlp.hosted_light_policy(policy, workflows)
            self.assertEqual(problems, [])
            self.assertEqual(len(allowed), 1)

    def test_hosted_light_policy_takes_the_trusted_selector_retry(self):
        # A reusable workflow cannot fromJSON a variable, so its light job may retry on the reviewed
        # CI_TRUSTED_RUNNER selector (resolve-runners.yml#resolve), with its declared secrets too.
        import yaml
        route = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && 'ubuntu-24.04' || "
                 "contains(fromJSON('[\"blacksmith-2vcpu-ubuntu-2404\",\"blacksmith-4vcpu-ubuntu-2404\"]'), "
                 "vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}")
        widened = route.replace('\"blacksmith-2vcpu-ubuntu-2404\",', '\"self-hosted\",\"blacksmith-2vcpu-ubuntu-2404\",')
        pooled = route.replace(" || contains(", " || fromJSON(vars.RUNNER_POOLS).linux || contains(").split(" || contains(")[0] + " }}"
        for runs_on, env, accepted in ((route, {}, True), (route, {"T": "${{ secrets.T }}"}, True),
                                       (pooled, {"T": "${{ secrets.T }}"}, True), (widened, {}, False)):
            with self.subTest(runs_on=runs_on, env=env), tempfile.TemporaryDirectory() as directory:
                root = Path(directory); workflows = root / "workflows"; workflows.mkdir()
                policy = root / "runners.json"
                policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                    "hosted_light_jobs": {"resolve-runners.yml#resolve": {
                        "class": "portable-checks", "reason": "resolver", "allowed_secrets": ["T"]}}}))
                (workflows / "resolve-runners.yml").write_text(yaml.safe_dump({"jobs": {"resolve": {
                    "runs-on": runs_on, "steps": [{"run": "python3 resolve.py", "env": env}]}}},
                    sort_keys=False, width=10000))
                problems, allowed = hlp.hosted_light_policy(policy, workflows)
                self.assertEqual(not problems, accepted, problems)
                self.assertEqual(len(allowed), int(accepted))

    def test_hosted_light_policy_checks_inherited_workflow_environment(self):
        import yaml
        route = "${{ github.run_attempt == 1 && 'ubuntu-24.04' || 'blacksmith-16vcpu-ubuntu-2404' }}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                "hosted_light_jobs": {"nightly.yml#decide": {"class": "portable-checks", "reason": "routing", "allowed_secrets": ["GLAEDA_ROUTE_APP_KEY"]}}}))
            workflow = {"jobs": {"decide": {"runs-on": route, "environment": "ci-routing-agent",
                                           "steps": [{"run": "python3 decide.py"}]}}}
            for value, forbidden in (("${{ secrets.CMUX_RELEASE_APP_KEY }}", True),
                                     ("${{ secrets.APPLE_SIGNING_CERTIFICATE }}", True),
                                     ("${{ secrets.GLAEDA_ROUTE_APP_KEY }}", False),
                                     ("production", False)):
                with self.subTest(inherited_value=value):
                    (workflows / "nightly.yml").write_text(yaml.safe_dump(
                        {**workflow, "env": {"INHERITED_KEY": value}}, sort_keys=False, width=10000))
                    problems, allowed = hlp.hosted_light_policy(policy, workflows)
                    self.assertEqual(bool(problems), forbidden, problems)
                    self.assertEqual(len(allowed), 0 if forbidden else 1)

    def test_hosted_light_secret_allowlist_is_per_job_and_rejects_dynamic_access(self):
        import yaml
        route = "${{ github.run_attempt == 1 && 'ubuntu-24.04' || 'blacksmith-16vcpu-ubuntu-2404' }}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            declarations = {"nightly.yml#picker": {"class": "portable-checks", "reason": "routing",
                                                 "allowed_secrets": ["GLAEDA_ROUTE_APP_KEY", "APPLE_SIGNING_CERTIFICATE"]},
                            "nightly.yml#report": {"class": "portable-checks", "reason": "reporting"}}
            policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                                         "hosted_light_jobs": declarations}))
            cases = (("${{ secrets.GLAEDA_ROUTE_APP_KEY }}", False),
                     ("${{ secrets['GLAEDA_ROUTE_APP_KEY'] }}", False),
                     ("${{ secrets['APPLE_SIGNING_CERTIFICATE'] }}", True),
                     ("${{ format('}}{0}', secrets['APPLE_SIGNING_CERTIFICATE']) }}", True),
                     ("${{ format('it''s }}{0}', secrets.NEW_CREDENTIAL) }}", True),
                     ("${{ secrets.NEW_CREDENTIAL }}", True),
                     ("${{ secrets['NEW_CREDENTIAL'] }}", True),
                     ("${{ secrets[vars.KEY_NAME] }}", True),
                     ("${{ toJSON(secrets) }}", True),
                     ("${{ secrets.* }}", True),
                     ("${{ 'secrets.NEW_CREDENTIAL' }}", False),
                     ("${{ needs.build.outputs.secrets }}", False))
            for value, forbidden in cases:
                for inherited in (False, True):
                    with self.subTest(value=value, inherited=inherited):
                        job = {"runs-on": route, "environment": "ci-routing-agent"}
                        document = {"jobs": {"picker": workflow_jobs.copy_job(job), "report": workflow_jobs.copy_job(job)}}
                        if inherited:
                            document["env"] = {"TOKEN": value}
                        else:
                            document["jobs"]["picker"]["env"] = {"TOKEN": value}
                        (workflows / "nightly.yml").write_text(yaml.safe_dump(document, sort_keys=False, width=10000))
                        problems, allowed = hlp.hosted_light_policy(policy, workflows)
                        self.assertEqual(any("nightly.yml#picker" in p for p in problems), forbidden, problems)
                        report_forbidden = inherited and value not in ("${{ 'secrets.NEW_CREDENTIAL' }}", "${{ needs.build.outputs.secrets }}")
                        self.assertEqual(any("nightly.yml#report" in p for p in problems), report_forbidden, problems)
                        self.assertEqual(len(allowed), 2 - int(forbidden) - int(report_forbidden))

    def test_published_in_cannot_be_declared_as_hosted_light(self):
        import yaml
        route = "${{ github.run_attempt == 1 && 'ubuntu-24.04' || 'blacksmith-16vcpu-ubuntu-2404' }}"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            workflows = root / "workflows"
            workflows.mkdir()
            policy = root / "runners.json"
            policy.write_text(json.dumps({"job_classes": {"portable-checks": {"needs": "any"}},
                "hosted_light_jobs": {"nightly.yml#published-in": {
                    "class": "portable-checks", "reason": "publication metadata"}}}))
            (workflows / "nightly.yml").write_text(yaml.safe_dump({"jobs": {
                "published-in": {"runs-on": route, "permissions": {"pull-requests": "write"},
                                 "steps": [{"run": "python3 annotate_prs.py"}]}}}, width=10000))
            problems, allowed = hlp.hosted_light_policy(policy, workflows)
            self.assertEqual(allowed, [])
            self.assertTrue(any("credentialed publication routes" in problem for problem in problems), problems)


if __name__ == "__main__":
    unittest.main()
