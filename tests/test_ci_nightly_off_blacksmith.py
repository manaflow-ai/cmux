#!/usr/bin/env python3
"""Nightly routing uses pooled capacity and never a reserved host, nor Blacksmith.

Native work takes an owned controller-managed Mac pool: the picker's idle Mac, else
our nightly-only minis (Lawrence, 2026-10-30: nightlies never use Blacksmith). Light
controls take cmux-linux, or the nightly-only minis when they read a routing key; secret-holding
Linux jobs take GitHub-hosted Ubuntu, the ephemeral runner the signing-secret rules
allow. A nightly may not name a runner-specific label or rely on the old dedicated
builder tuple.
"""

from __future__ import annotations

import functools
import re
import sys
import unittest
from pathlib import Path

import yaml

_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@functools.lru_cache(maxsize=4)
def _load_nightly_doc(expanded: bool = False) -> dict:
    text = nightly_source()
    if expanded:
        text = nightly_expand(text)
    return yaml.load(text, Loader=_SAFE_LOADER)


def _load_yaml(text: str):
    return yaml.load(text, Loader=_SAFE_LOADER)
sys.path.insert(0, str(Path(__file__).resolve().parent))
from nightly_workflow_text import expand as nightly_expand  # noqa: E402  (moved step scripts back inline)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "scripts/ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)
from runs_on_labels import resolve_labels  # noqa: E402
import workflow_jobs  # noqa: E402
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)

OVERFLOW_RECORD = '{"probe":"blacksmith-4vcpu-ubuntu-2404"}'
SWITCH_OFF = {"CI_CLOUD_OVERFLOW_SAVED": []}
# The probe's runs-on reads the record's .probe, which the resolver does not model;
# the test still checks it names no macOS label.
OVERFLOW_UNREAD: tuple[str, ...] = ()
# A Blacksmith Linux route: a literal label, or a read of one of its per-size pools (.github/runners.json `pools`).
BLACKSMITH_LINUX = re.compile(r"blacksmith-\d+vcpu-ubuntu|fromJSON\(vars\.RUNNER_POOLS\)\.linux_\d+")
LINUX_LABEL = re.compile(r"blacksmith-\d+vcpu-ubuntu-\d{4}|ubuntu-24\.04")
# The nightly jobs that hold no release secrets and need no Mac.
LIGHT_NIGHTLY_JOBS = ("resolve-nightly-cmux-tui-client", "resolve-nightly-ghostty-cli-helper",
                      "pick-nightly-build-runner", "prepare-nightly-variant-primary",
                      "prepare-nightly-variant",
                      "find-nightly-next-recovery")
# Of those, the ones on our persistent Linux pool. The other three read the routing App key or the helper lookup
# token, so they stay on the nightly-only minis.
CMUX_LINUX_JOBS = ("prepare-nightly-variant-primary", "prepare-nightly-variant")
CMUX_LINUX_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}"
# RFD 0021 route by need: the essential ones take the nightly's reserved label on attempt 1 (no PR job can ask
# for it, tests/test_ci_nightly_labels_reserved.py) and the nightly-only cmux-need-secret-nightly on a rerun or loop retry.
NIGHTLY_PINNED_JOBS = ("resolve-nightly-cmux-tui-client", "prepare-nightly-variant-primary", "prepare-nightly-variant",
                       "published-build")
NIGHTLY_PINNED_RUNS_ON = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry == '') && 'cmux-need-xl' || 'cmux-need-secret-nightly' }}"
# The pinned ones that hold the CI pool tokens as GH_TOKEN_SPARES (c-bedbdb1917, tests/test_gh_budget_wait.py):
# no credential reaches cmux-linux, which pull request jobs share, so a rerun or loop retry takes decide's
# nightly-only route instead (test_nightly_trusted_routing.py).
NIGHTLY_PINNED_CREDENTIALED_JOBS = ("resolve-nightly-cmux-tui-client", "published-build")
# An RC dry run (rc-dry/** on manaflow-ai, #80049; or an rc_dry=intel dispatch, #80173) builds on the general Mac pool,
# our own fleet: the nightly-only minis' admission takes protected refs only and refused it (run 48602701934). Every
# route that can name a nightly-only label leads with this clause (tests/test_nightly_rc_dry_publishes_nothing.py holds
# what such a run may do); the guards here read the route past it and admit no pool but mac-std in it.
RC_DRY_CLAUSE = re.compile(r"^\$\{\{ (?:startsWith\(github\.ref, 'refs/heads/rc-dry/'\)"
                           r"|\(startsWith\(github\.ref, 'refs/heads/rc-dry/'\) \|\| "
                           r"(?:startsWith\(github\.ref, 'refs/heads/rc/'\) \|\| )?inputs\.rc_dry == 'intel'\)"
                           r"|\(needs\.decide\.outputs\.rc_dry_run == 'true'\))"
                           r" && github\.repository_owner == 'manaflow-ai' && 'mac-std' \|\| ")
RC_DRY_POOL = "mac-std"
# RC_DRY_CLAUSE's body, read inside the one whole expression gh_expressions finds (a regex over the text cuts at a }}).
RC_DRY_LEAD = re.compile(r" (?:startsWith\(github\.ref, 'refs/heads/rc-dry/'\)"
                         r"|\(startsWith\(github\.ref, 'refs/heads/rc-dry/'\) \|\| "
                         r"(?:startsWith\(github\.ref, 'refs/heads/rc/'\) \|\| )?inputs\.rc_dry == 'intel'\)"
                         r"|\(needs\.decide\.outputs\.rc_dry_run == 'true'\))"
                         r" && github\.repository_owner == 'manaflow-ai' && 'mac-std' \|\| ")


def without_rc_dry(runs_on: str) -> str:
    """runs-on past its leading rc-dry clause (exactly RC_DRY_CLAUSE, which names only RC_DRY_POOL); unchanged without one."""
    def past_clause(expression: gh_expressions.Match) -> str:
        body = expression.group(1)
        lead = RC_DRY_LEAD.match(body) if expression.start() == 0 else None
        return expression.group(0) if lead is None else "${{ " + body[lead.end():] + "}}"
    return gh_expressions.EXPRESSION.sub(past_clause, runs_on)


NIGHTLY_ONLY_LABELS = ("glaeda-nightly-only-m4pro", "mac-nightly-only")
NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt == 1 && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch' && inputs.nightly_next_loop_retry == '') && 'cmux-need-xl' || vars.CI_NIGHTLY_ONLY_RUNNER || '{lbl}' }}}}"
    for lbl in NIGHTLY_ONLY_LABELS
)
NIGHTLY_PINNED_CREDENTIALED_RUNS_ON = NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS[0]
# The same route where a one-job nightly-next run (cmux#77941) takes the one-job secret Linux VM instead of the
# reserved label on its first attempt: both owned labels no pull request job can name. Exactly one of the two.
NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS = tuple(
    v.replace(
        "&& 'cmux-need-xl' ||",
        "&& (needs.decide.outputs.track == 'nightly-next' && needs.decide.outputs.one_job == 'true' && "
        "'cmux-need-secret-nightly' || 'cmux-need-xl') ||", 1)
    for v in NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS
)
NIGHTLY_PINNED_ONE_JOB_RUNS_ON = NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS[0]

# A runs-on term that can put a nightly job on our own fleet: the owned nightly slot or side lane, the cmux-linux
# pool, or a picker's owned output (pick-nightly-build-runner, pick-nightly-sign-runner).
FLEET_ROUTE = re.compile(r"vars\.CI_NIGHTLY_ONLY_RUNNER|vars\.CI_NIGHTLY_NEXT_BUILD_RUNNER|vars\.CI_SIDE_LANE_RUNNER|vars\.CI_LIGHT_LANE_RUNNER"
                         r"|'cmux-linux'"
                         r"|needs\.[\w-]+\.outputs\.(?:owned|owned_pool|sign_owned|sign_owned_pool|mini_runner|runs_on|helper|dedicated)\b"
                         r"|matrix\.")
# nightly.yml jobs whose only route is still Blacksmith Linux. Empty since nightlies left Blacksmith entirely
# (Lawrence, 2026-10-30; tests/test_nightly_never_blacksmith.py): the signer route's jobs, the publication jobs and
# the sign pick take GitHub-hosted Ubuntu, the rest our own runners. It stays as a ratchet: a nightly job that rides
# Blacksmith Linux alone fails test_no_new_nightly_job_rides_blacksmith_linux_alone.
BLACKSMITH_LINUX_ONLY_DEBT: frozenset[str] = frozenset()

# These publication controls run on the nightly-only pool. The failure reporter
# uses the bot App to file incidents, so it needs the routing environment.
PUBLICATION_POOL_JOBS = (
    "visual-gate-nightly-verdict", "report-visual-gate-nightly",
    "report-nightly-failure",
    "close-nightly-failure-issue",
)

SINGLE_HOST = re.compile(r"cmux82|glaeda-runner-[a-z0-9][a-z0-9-]*", re.IGNORECASE)
OLD_NIGHTLY_RUNNER = re.compile(r"CI_NIGHTLY_(?:NEXT_)?TRUSTED_(?:POOL|RUNNER)")
# The cmux-tui nightly calls the shared package builder, which keeps its own
# fallbacks for other callers; the nightly must override every runner input.
TUI_NIGHTLY_RUNNER_INPUTS = (
    "macos_runner",
    "macos_retry_runner",
    "linux_runner",
    "linux_arm64_runner",
    "windows_runner",
)


def runs_on_text(job: dict, where: str) -> str:
    """The job's runs-on as its one cell; a matrix nothing resolves, or more than one cell, fails."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None or len(cells) != 1:
        raise AssertionError(f"{where}: runs-on does not resolve to one value: {cells!r}")
    return cells[0]


def nightly_workflows() -> list[Path]:
    paths = set(WORKFLOWS.glob("*nightly*.yml")) | set(WORKFLOWS.glob("*notarization*.yml"))
    return sorted(paths)


def code_lines(path: Path):
    for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
        if line.lstrip().startswith("#"):
            continue
        yield number, line.split(" # ", 1)[0]


class NightlyPooledRoutingTests(unittest.TestCase):
    def test_resolver_and_recovery_use_overflow_without_current_placement(self) -> None:
        import yaml
        from nightly_expr_eval import evaluate, parse_expression
        jobs = _load_nightly_doc()["jobs"]
        # The resolver holds the CI pool tokens as GH_TOKEN_SPARES and the recovery finder reads the routing App
        # key, so off its first attempt each takes the nightly-only minis. Never hosted Ubuntu or Blacksmith,
        # except a fork's hosted Ubuntu.
        for name in ("resolve-nightly-cmux-tui-client", "find-nightly-next-recovery"):
            expression = parse_expression(runs_on_text(jobs[name], name).removeprefix("${{").removesuffix("}}"))
            for attempt in (1, 2, 3):
                context = {"github.repository_owner": "manaflow-ai", "github.run_attempt": attempt,
                           "needs.decide.outputs.track": "nightly-next",
                           "vars.LINUX_RUNNER": "blacksmith-16vcpu-ubuntu-2404",
                           "vars.RUNNER_POOLS": '{"linux_16":"blacksmith-16vcpu-ubuntu-2404","linux_32":"blacksmith-32vcpu-ubuntu-2404"}' }
                with self.subTest(job=name, attempt=attempt):
                    self.assertIn(evaluate(expression, context), NIGHTLY_ONLY_LABELS)
                    context["needs.decide.outputs.track"] = "nightly"
                    self.assertIn(evaluate(expression, context), NIGHTLY_ONLY_LABELS)
                    context["github.repository_owner"] = "fork-owner"
                    self.assertEqual(evaluate(expression, context), "ubuntu-24.04")

    def test_loop_retries_use_the_same_linux_pool_as_reruns(self) -> None:
        import yaml
        from nightly_expr_eval import evaluate, parse_expression
        jobs = _load_nightly_doc()["jobs"]
        for name in NIGHTLY_PINNED_JOBS:
            expression = parse_expression(runs_on_text(jobs[name], name).removeprefix("${{").removesuffix("}}"))
            # A job holding the CI pool tokens retries on the nightly-only minis, never the shared cmux-linux pool.
            retry_pools = NIGHTLY_ONLY_LABELS if name in NIGHTLY_PINNED_CREDENTIALED_JOBS else ("cmux-need-secret-nightly",)
            for event, attempt, retry, expected in (
                ("push", 1, "", ("cmux-need-xl",)),
                ("schedule", 1, "", ("cmux-need-xl",)),
                ("workflow_dispatch", 1, "", ("cmux-need-xl",)),
                ("push", 2, "", retry_pools),
                ("workflow_dispatch", 1, "1", retry_pools),
                ("workflow_dispatch", 1, "2", retry_pools),
            ):
                context = {"github.event_name": event, "github.run_attempt": attempt,
                           "github.repository_owner": "manaflow-ai", "inputs.nightly_next_loop_retry": retry}
                with self.subTest(job=name, event=event, attempt=attempt, retry=retry):
                    self.assertIn(evaluate(expression, context), expected)
                    context["github.repository_owner"] = "fork-owner"
                    self.assertEqual(evaluate(expression, context), "ubuntu-24.04")

    def test_mini_jobs_install_gh_before_their_gh_calls(self) -> None:
        import yaml
        jobs = _load_nightly_doc()["jobs"]
        for name, first_gh_step in (("resolve-nightly-cmux-tui-client", "Wait through GitHub API rate limits in this job's gh calls"),
                                    ("find-nightly-next-recovery", "List newer pending nightly-next notarizations")):
            steps = jobs[name]["steps"]
            names = [step.get("name") for step in steps]
            with self.subTest(job=name):
                ensure = next(i for i, step in enumerate(steps)
                              if step.get("run") == "bash scripts/ci/nightly-steps/ensure-gh.sh")
                # Every runner: a mini may lack gh too (the script installs it with Homebrew there).
                self.assertNotIn("if", steps[ensure])
                self.assertLess(ensure, names.index("Wait through GitHub API rate limits in this job's gh calls"))
                self.assertLess(ensure, names.index(first_gh_step))
        script = (ROOT / "scripts/ci/nightly-steps/ensure-gh.sh").read_text()
        # Linux takes the .deb without root: an owned cmux-need-secret* runner has no sudo.
        self.assertIn("apt-get download -q gh", script)
        self.assertIn("dpkg-deb -x", script)
        self.assertIn("HOMEBREW_NO_AUTO_UPDATE=1 \"$brew\" install gh", script)
        self.assertIn("https://cli.github.com/packages", script)
        self.assertIn("::error", script)
        # The pinned, sha256-checked release comes before Homebrew and apt (docs/ci/nightly-decouple.md).
        self.assertLess(script.index("pinned_gh && exit 0"), script.index("install gh"))

    def test_nightly_workflows_are_discovered(self) -> None:
        names = {path.name for path in nightly_workflows()}
        for required in ("nightly.yml", "auto-resume-nightly-notarization.yml"):
            self.assertIn(required, names)

    def test_nightly_jobs_use_pools_not_single_hosts(self) -> None:
        failures = [
            f"{path.name}:{number}: {line.strip()}"
            for path in nightly_workflows()
            for number, line in code_lines(path)
            if SINGLE_HOST.search(line)
        ]
        self.assertEqual(failures, [], "nightly workflows must not depend on a single host")

    def test_nightly_jobs_do_not_read_the_retired_dedicated_runner_tuple(self) -> None:
        failures = [
            f"{path.name}:{number}: {line.strip()}"
            for path in nightly_workflows()
            for number, line in code_lines(path)
            if OLD_NIGHTLY_RUNNER.search(line) and "runs-on:" in line
        ]
        self.assertEqual(failures, [], "nightly workflows must not use the retired dedicated runner tuple")

    def test_nightlies_skip_the_benchmark_mini(self) -> None:
        """cmux71s is the dedicated benchmark mini (since 2026-10-20, a153).

        Its runners are off and must stay idle, so no nightly job may name it or
        any pool it carries: the std PR/side/session pools and the shared
        side-lane or daemon variables (which an operator may point at a std
        pool). Nightly macOS work uses only the signer Mac's trusted tuple or the
        light side lane (light-class minis; cmux71s is std class).
        """
        forbidden = re.compile(r"cmux71s|vars\.(CI_NEXT_DAEMON_POOL|CI_NEXT_PROMOTE_POOL|CI_PIN_DAEMON_POOL)\b")
        failures = []
        for path in nightly_workflows():
            for number, line in code_lines(path):
                if forbidden.search(line):
                    failures.append(f"{path.name}:{number}: {line.strip()}")
        self.assertEqual(failures, [], "nightly jobs must never reach the benchmark mini cmux71s")

    def test_native_nightlies_follow_owned_pool_then_our_nightly_builders(self) -> None:
        text = nightly_expand(nightly_source())
        job = text[text.index("\n  build-nightly-app:"):]
        runs_on = re.search(r"^    runs-on: (.+)$", job, re.MULTILINE).group(1)
        # nightly-next: an idle owned Mac (pick-nightly-build-runner), else the plain nightly-only pool.
        self.assertIn("needs.pick-nightly-build-runner.outputs.owned", runs_on)
        self.assertNotIn("needs.pick-nightly-build-runner.outputs.blacksmith", runs_on)
        self.assertNotIn("vars.MACOS_RUNNER_26", runs_on)
        self.assertNotIn("RUNNER_POOLS", runs_on)
        self.assertTrue(runs_on.endswith(tuple(f"|| vars.CI_NIGHTLY_ONLY_RUNNER || '{lbl}' }}}}" for lbl in NIGHTLY_ONLY_LABELS)), runs_on)

    def test_secret_bearing_nightlies_use_the_trusted_owned_pool(self) -> None:
        text = nightly_expand(nightly_source())
        # After their owned pick, only the signer's label: a trusted-only mini that runs no pull request job.
        owned = ("|| 'glaeda-trusted-next-signing' }}", "|| 'mac-trusted-signing' }}")
        for name in ("build-sign-notarize-nightly", "recover-nightly-next-notarization"):
            runs_on = re.search(r"^    runs-on: (.+)$", text[text.index(f"\n  {name}:"):], re.MULTILINE).group(1)
            with self.subTest(job=name):
                self.assertNotIn("blacksmith", runs_on)
                self.assertNotIn("RUNNER_POOLS", runs_on)
                self.assertNotIn("MACOS_RUNNER", runs_on)
                self.assertNotIn("vars.CI_SEED_TRUSTED_POOL", runs_on)
                self.assertTrue(runs_on.endswith(owned), runs_on)

    def test_prepare_runs_on_linux_and_executes_no_mach_o(self) -> None:
        """prepare-nightly-variant only moves and reads files, so it runs on Linux or an owned Mac.

        The cmux-tui client install (it runs the client), Apple's strip and the
        capability probes run in build-nightly-app; the theme picker regression
        and the diff sidecar handshake (they run Mach-O) run on the signed app
        in verify-signed-nightly. llvm-lipo thins, which gives Apple lipo's bytes.
        """
        import yaml
        document = _load_nightly_doc(expanded=True)
        jobs = document["jobs"]
        # Our persistent Linux pool, never Blacksmith; a fork takes hosted Ubuntu.
        for name in ("prepare-nightly-variant-primary", "prepare-nightly-variant"):
            with self.subTest(job=name):
                self.assertEqual(workflow_jobs.runs_on_cells(jobs[name]), [NIGHTLY_PINNED_RUNS_ON])
        moved_out = ("install-cmux-tui-client.sh", "strip-release-bundle.sh", "write-cmux-tui-version.sh",
                     "check-daemon-capabilities.sh", "test_bundled_ghostty_theme_picker_helper.sh",
                     "verify-diff-sidecar-artifact.sh", "select-ci-xcode.sh", "ditto ", "otool", "codesign")
        for name in ("prepare-nightly-variant-primary", "prepare-nightly-variant"):
            runs = "\n".join(step.get("run", "") for step in jobs[name]["steps"])
            names = [step.get("name", "") for step in jobs[name]["steps"]]
            with self.subTest(job=name):
                for needle in moved_out:
                    self.assertNotIn(needle, runs)
                self.assertIn("Put llvm-lipo on PATH as lipo", names)
                self.assertIn("Require the cmux-tui client build-nightly-app bundled", names)
                self.assertIn("thin-app-bundle.sh", runs)
                self.assertIn("verify_app_libintl.py", runs)
        build = "\n".join(step.get("run", "") for step in jobs["build-nightly-app"]["steps"])
        for needle in ("install-cmux-tui-client.sh", "write-cmux-tui-version.sh", "check-daemon-capabilities.sh"):
            self.assertIn(needle, build)
        steps = [step.get("name") for step in jobs["build-nightly-app"]["steps"]]
        self.assertLess(steps.index("Strip unsigned nightly app before transfer"), steps.index("Bundle the cmux-tui client"))
        self.assertLess(steps.index("Bundle the cmux-tui client"), steps.index("Archive unsigned nightly app"))
        verify = "\n".join(step.get("run", "") for step in jobs["verify-signed-nightly"]["steps"])
        self.assertIn("test_bundled_ghostty_theme_picker_helper.sh", verify)
        self.assertIn("verify-diff-sidecar-artifact.sh", verify)
        helper = "\n".join(step.get("run", "") for step in jobs["build-nightly-ghostty-cli-helper"]["steps"])
        self.assertIn("strip -S -x nightly-helper/ghostty", helper)


    def test_light_nightly_overflow_never_takes_blacksmith_without_a_fleet_pick(self) -> None:
        """A job keeps the label it was created with after the overflow switch clears.

        On 2026-10-28 the light nightly jobs, created while the overflow record was
        set, waited hours on blacksmith-6vcpu-macos-26 after the switch had cleared,
        and the NEXT feed fell more than two hours behind. They hold no release
        secrets, so with the record set or not they take cmux-linux, or our
        nightly-only minis when they read the routing App key, never hosted Ubuntu
        or Blacksmith (Lawrence, 2026-10-30; only a fork's fallback names hosted
        Ubuntu). The prepare steps run on Linux or a Mac (Apple's lipo, the Mac's tar).
        """
        import yaml
        jobs = _load_nightly_doc(expanded=True)["jobs"]
        owned = set(NIGHTLY_ONLY_LABELS)
        # The one nightly mini's light runners while vars.CI_NIGHTLY_MINI is set (tests/test_nightly_one_mini.py).
        one_mini = {"glaeda-nightly-mini"}
        for name in LIGHT_NIGHTLY_JOBS:
            with self.subTest(job=name):
                runs_on = runs_on_text(jobs[name], name)
                if name in NIGHTLY_PINNED_CREDENTIALED_JOBS and name != "resolve-nightly-cmux-tui-client":
                    self.assertRegex(runs_on, RC_DRY_CLAUSE)
                    self.assertIn(without_rc_dry(runs_on),
                                  (*NIGHTLY_PINNED_CREDENTIALED_RUNS_ON_VARIANTS, *NIGHTLY_PINNED_ONE_JOB_RUNS_ON_VARIANTS))
                elif name in CMUX_LINUX_JOBS:
                    self.assertEqual(runs_on, NIGHTLY_PINNED_RUNS_ON if name in NIGHTLY_PINNED_JOBS else CMUX_LINUX_RUNS_ON)
                else:
                    # rc-dry/** first (#80049), then the fork's fallback, then the nightly-only minis.
                    self.assertRegex(runs_on, RC_DRY_CLAUSE)
                    expected_tails = tuple(f"|| vars.CI_NIGHTLY_ONLY_RUNNER || '{lbl}' }}}}" for lbl in NIGHTLY_ONLY_LABELS)
                    self.assertTrue(runs_on.endswith(expected_tails), runs_on)
                self.assertNotIn("blacksmith", runs_on)
                self.assertNotIn("RUNNER_POOLS", runs_on)
                self.assertNotIn("LINUX_RUNNER", runs_on)
                self.assertNotIn("macos", runs_on)
                labels = resolve_labels(runs_on, variables={"CI_CLOUD_OVERFLOW_SAVED": [OVERFLOW_RECORD],
                                                            "CI_NIGHTLY_ONLY_RUNNER": sorted(owned),
                                                            "CI_NIGHTLY_MINI": sorted(one_mini)}, silent=("needs",))
                self.assertTrue(labels)
                for label in labels:
                    self.assertIsInstance(label, str, f"{name} can take an unread label {label!r}")
                    # The nightly's reserved label (RFD 0021) is our own GCP pool, never Blacksmith; a rerun takes the
                    # nightly-only cmux-need-secret-nightly (our owned scaler), never the shared cmux-linux.
                    pinned = {"cmux-need-xl", "cmux-need-secret-nightly"} if name in NIGHTLY_PINNED_JOBS else set()
                    # An rc-dry/** run takes the general owned Mac pool (RC_DRY_CLAUSE), never Blacksmith or hosted.
                    self.assertTrue(label in {"ubuntu-24.04", "cmux-linux", RC_DRY_POOL} | owned | one_mini | pinned,
                                    f"{name} can take {label!r}")
                held = workflow_jobs.secret_names(jobs[name])
                self.assertNotIn(workflow_jobs.ALL_SECRETS, held)
                self.assertEqual({s for s in held if s.startswith(("APPLE", "CMUX_RELEASE_APP_KEY"))}, set())
        for name in ("prepare-nightly-variant-primary", "prepare-nightly-variant"):
            steps = {step.get("name"): step for step in jobs[name]["steps"]}
            with self.subTest(job=name):
                self.assertTrue(steps["Put llvm-lipo on PATH as lipo"]["if"].startswith("runner.os == 'Linux' && "))
                restore = steps["Restore unsigned nightly products"]["run"]
                self.assertIn('if [ "$RUNNER_OS" = Linux ]; then', restore)

    def test_nightly_never_queues_on_unverified_generic_fleet_label(self) -> None:
        """Fleet admission supplies unique reservations, never an unserved pool label."""
        import yaml
        jobs = _load_nightly_doc(expanded=True)["jobs"]
        for name, job in jobs.items():
            with self.subTest(job=name):
                cells = workflow_jobs.runs_on_cells(job or {})
                self.assertIsNotNone(cells, f"{name}: runs-on has a matrix value nothing resolves")
                for runs_on in cells:
                    self.assertNotIn("cmux-fleet-linux-x64", runs_on)

    def test_no_new_nightly_job_rides_blacksmith_linux_alone(self) -> None:
        """No pins: a nightly job needs a fleet route ahead of its Blacksmith Linux label.

        The light-job test above only checked that these jobs stay on Linux, so decide's literal
        blacksmith-32vcpu-ubuntu-2404 pin passed it. This ratchets BLACKSMITH_LINUX_ONLY_DEBT down."""
        import yaml
        jobs = _load_nightly_doc(expanded=True)["jobs"]
        import json
        light = json.loads((ROOT / ".github/runners.json").read_text()).get("hosted_light_jobs", {})
        unresolved = sorted(name for name, job in jobs.items() if workflow_jobs.runs_on_cells(job or {}) is None)
        self.assertEqual(unresolved, [], "these nightly jobs' runs-on has a matrix value nothing resolves")
        # Each matrix cell of a runs-on is its own route: one leg alone on Blacksmith Linux is a pin.
        alone = {name for name, job in jobs.items()
                 if any(BLACKSMITH_LINUX.search(runs_on)
                        and not FLEET_ROUTE.search(runs_on)
                        and not (f"nightly.yml#{name}" in light
                                 and "github.run_attempt == 1 && 'ubuntu-24.04'" in runs_on)
                        for runs_on in workflow_jobs.runs_on_cells(job or {}))}
        self.assertEqual(sorted(alone - BLACKSMITH_LINUX_ONLY_DEBT), [],
                         "these nightly jobs can only take Blacksmith Linux: give them a fleet route first")
        self.assertEqual(sorted(BLACKSMITH_LINUX_ONLY_DEBT - alone), [],
                         "these jobs left Blacksmith-only routing (or are gone): drop them from the debt list")
        self.assertIn("decide", jobs)
        self.assertNotIn("decide", BLACKSMITH_LINUX_ONLY_DEBT)

    def test_publication_controls_use_declared_light_routing_without_stale_dependencies(self) -> None:
        import json
        import yaml
        jobs = _load_nightly_doc(expanded=True)["jobs"]
        declared = json.loads((ROOT / ".github/runners.json").read_text())["hosted_light_jobs"]
        for name in PUBLICATION_POOL_JOBS:
            with self.subTest(job=name):
                # On the nightly-only minis now, so never a hosted light job.
                self.assertNotIn(f"nightly.yml#{name}", declared)
                self.assertNotIn("pick-nightly-build-runner", jobs[name]["needs"])
                job = jobs[name]
                if job.get("uses"):
                    # A same-run reusable workflow (#80787): its one job runs on the runner_label its caller passes,
                    # so that value is the route; the callee may not pick a runner of its own.
                    callee = workflow_jobs.jobs(ROOT / str(job["uses"]).removeprefix("./"))
                    self.assertEqual([workflow_jobs.runs_on(callee_job) for callee_job in callee.values()],
                                     ["${{ inputs.runner_label }}"])
                    runs_on = str((job.get("with") or {}).get("runner_label") or "")
                    self.assertTrue(runs_on.startswith("${{"), runs_on)
                else:
                    runs_on = runs_on_text(job, name)
                self.assertNotIn("needs.pick-nightly-build-runner.outputs.", runs_on)
                environment = workflow_jobs.resolve(job).environment
                if name == "report-nightly-failure":
                    self.assertEqual(environment, {"name": "ci-routing-agent", "deployment": False})
                    self.assertEqual(workflow_jobs.secret_names(job) - {"GITHUB_TOKEN"}, {"CMUX_BOT_APP_KEY"})
                else:
                    self.assertIsNone(environment)

    def test_no_job_takes_a_mac_only_while_the_overflow_switch_is_on(self) -> None:
        """The overflow switch never sends a job to a macOS label it would not take otherwise.

        GitHub fixes a job's label when it creates the job, so a macOS label the
        switch adds strands every job created during a flap on the macOS queue.
        """
        import yaml
        record = {"CI_CLOUD_OVERFLOW_SAVED": [OVERFLOW_RECORD]}
        checked, unread = 0, set()
        for path in sorted(WORKFLOWS.glob("*.y*ml")):
            jobs = (_load_yaml(path.read_text(encoding="utf-8")) or {}).get("jobs") or {}
            for name, job in jobs.items():
                job = job or {}
                key = f"{path.name}#{name}"
                # Each matrix cell (`${{ matrix.runner }}` read as its values) is a route of its own.
                cells = workflow_jobs.runs_on_cells(job)
                # A matrix nothing resolves may route through the switch: it fails unless audited by name.
                if cells is None:
                    if workflow_jobs.audited_matrix(path.name, name) is None:
                        self.fail(f"{key}: runs-on has a matrix value nothing resolves")
                    continue
                cells = [runs_on for runs_on in cells if "CI_CLOUD_OVERFLOW_SAVED" in runs_on]
                if not cells:
                    continue
                checked += 1
                if key in OVERFLOW_UNREAD:
                    unread.add(key)
                    for runs_on in cells:
                        self.assertIn("ubuntu", runs_on)
                        self.assertNotIn("macos", runs_on)
                    continue
                for runs_on in cells:
                    with self.subTest(job=key, runs_on=runs_on):
                        on = {label for label in resolve_labels(runs_on, variables=record) if isinstance(label, str)}
                        off = {label for label in resolve_labels(runs_on, variables=SWITCH_OFF) if isinstance(label, str)}
                        self.assertFalse({label for label in on - off if "macos" in label.lower()},
                                         f"{path.name}#{name}: the overflow switch adds a macOS label")
        # CI v2 R5 (#75070) folded the switch out of every runs-on, so none reads it today; a job that reads it again
        # is checked above. The resolver still catches a macOS overflow (test_the_overflow_rules_fail_on_a_mac_overflow).
        self.assertEqual(unread, set(OVERFLOW_UNREAD), "an OVERFLOW_UNREAD entry no longer names a job")

    def test_the_overflow_rules_fail_on_a_mac_overflow(self) -> None:
        mac = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
               "vars.CI_CLOUD_OVERFLOW_SAVED && 'blacksmith-6vcpu-macos-26' || vars.LINUX_RUNNER || "
               "'blacksmith-4vcpu-ubuntu-2404' }}")
        on = resolve_labels(mac, variables={"CI_CLOUD_OVERFLOW_SAVED": [OVERFLOW_RECORD]})
        self.assertIn("blacksmith-6vcpu-macos-26", on - resolve_labels(mac, variables=SWITCH_OFF))

    def test_the_canary_takes_cmux_mac_behind_the_overflow_switch(self) -> None:
        import yaml
        jobs = _load_yaml((WORKFLOWS / "nightly-next-canary.yml").read_text(encoding="utf-8"))["jobs"]
        # The one own-branch Mac label (docs/design/ci-v2.md); CI v2 R5 (#75070) folded the unset vars.CI_OVERFLOW_MAC
        # switch out, so no manaflow-ai route names Blacksmith at all.
        canary = runs_on_text(jobs["canary"], "canary")
        self.assertTrue(canary.endswith("|| 'cmux-mac' }}"), canary)
        self.assertNotRegex(canary, BLACKSMITH_LINUX)
        self.assertNotIn("blacksmith", canary.lower())
        for name in ("pick", "verdict"):
            with self.subTest(job=name):
                self.assertRegex(runs_on_text(jobs[name], name), r"'cmux-linux' }}$")

    def test_promotion_requests_never_wait_on_blacksmith(self) -> None:
        """The jobs that start a NEXT nightly are part of the nightly path.

        A feat-cmux-next push asks main to promote nightly-next from
        cmux-next.yml and cmux-tui-artifacts.yml (`request-nightly-next`). On
        Blacksmith those requests queued behind its pool like the nightly's own
        jobs, so no nightly started. They take LINUX_RUNNER, which the overflow
        switch moves off a stalled Blacksmith label, never a single host.
        """
        for name in ("cmux-next.yml", "cmux-tui-artifacts.yml"):
            text = (WORKFLOWS / name).read_text(encoding="utf-8")
            if "\n  request-nightly-next:" not in text:
                continue
            job = text[text.index("\n  request-nightly-next:") + 1:]
            following = re.search(r"\n  [A-Za-z0-9_-]+:\n", job[1:])
            job = job[: following.start() + 1] if following else job
            runs_on = re.search(r"^    runs-on: (.+)$", job, re.MULTILINE).group(1)
            with self.subTest(workflow=name):
                self.assertNotRegex(runs_on, SINGLE_HOST)

    @unittest.skipUnless((WORKFLOWS / "cmux-next.yml").exists(), "no cmux-next on this branch")
    def test_finished_push_runs_start_a_nightly_next_with_a_thirty_minute_catch_up(self) -> None:
        """Every finished feat-cmux-next push run asks for a NEXT nightly.

        A push whose own request was cancelled by the next push, or whose
        request waited on a stalled pool, asked for nothing. The tick closes
        that gap from events and every 30 minutes (the dedicated builder is
        a light mini, plans/cmux-next/nightly-builder-DESIGN.md). It starts when a
        cmux-next or cmux-tui artifacts push run on feat-cmux-next completes,
        whatever its conclusion, and can be started by hand. GitHub runs
        `workflow_run` only from the default branch, so the file must exist
        on main too.
        """
        path = WORKFLOWS / "nightly-next-tick.yml"
        self.assertTrue(path.exists(), "nightly-next-tick.yml must exist")
        text = path.read_text(encoding="utf-8")
        self.assertRegex(text, r"(?m)^\s+schedule:\s*$")
        self.assertRegex(text, r'(?m)^\s+- cron: "7,37 \* \* \* \*"$')
        # The simple design: the timer takes the tip and asks for it; no per-commit tree walk.
        self.assertNotIn("workflow_run:", text)
        # A comment may name the retired chain; no command may run it.
        code = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
        self.assertNotIn("request-nightly-next.sh", code)
        self.assertIn("workflow_dispatch:", text)
        self.assertIn("heads/feat-cmux-next", text)
        self.assertIn("promote_nightly_next_sha=", text)
        # #76838: the tick reads the promote run's answer off the nightly-next ref over git (no REST watch), and a
        # promotion that never lands still fails the tick at its bound.
        self.assertIn('git ls-remote "$remote" refs/heads/nightly-next', text)
        self.assertRegex(text, r'nightly-next did not reach \$sha within \$\{PROMOTE_WAIT_SECONDS\}s.*\n\s+exit 1\n')
        self.assertIn("cancel-in-progress: false", text)

    def test_no_workflow_reads_the_retired_decide_runner_variable(self) -> None:
        """CI_NIGHTLY_DECIDE_RUNNER named a Blacksmith pool and is deleted."""
        for path in sorted(WORKFLOWS.glob("*.yml")):
            with self.subTest(workflow=path.name):
                self.assertNotIn("CI_NIGHTLY_DECIDE_RUNNER", path.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
