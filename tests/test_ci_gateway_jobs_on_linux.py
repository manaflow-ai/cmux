#!/usr/bin/env python3
"""A job that only drives the build fleet runs on Linux, not on a gateway Mac.

A gateway job runs the fleet client from an RFD 0030 packed controller slot (`cmux-ci run ... --script ...`) and waits while a fleet Mac does the work;
holding a Mac mini for that wait buys nothing (Leo, 2026-11-26: "How about freeing up the Mac's from doing things
that don't need Mac's asap?"). The moved jobs fetch the controller's client with .github/actions/fleet-client
(sha256-checked against the controller's manifest) and keep the same "no client, no verdict" path.

GATEWAY_CLIENTS is the thin-client set. Every one uses the packed controller slot; a raw gateway Mac is forbidden.
"""

from __future__ import annotations

import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_YAML_SAFE_DUMPER = getattr(yaml, "CSafeDumper", yaml.SafeDumper)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


def _safe_dump_yaml(data) -> str:
    return yaml.dump(data, Dumper=_YAML_SAFE_DUMPER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
ACTION = ROOT / ".github" / "actions" / "fleet-client" / "action.yml"
# The owned Linux pool, overflowing through the switch when it is full (#75392, tests/test_ci_linux_overflow_switch_read.py).
LINUX = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}"
HARNESS_PARITY = "acpmux-harness-parity-nightly.yml#parity-fleet"

GATEWAY_CLIENTS = frozenset({
    "cmux-next-fast-tier-batch.yml#swift-fleet",  # private fallback only
    "cmux-next-head-compile.yml#compile-fleet",
    "cmux-next-swift-typecheck.yml#swift-typecheck-fleet",  # #80148 submits the pre-land typecheck from a packed slot
    # linux-pickers-gone froze these to the label, as release-compile-fleet below (#68646: they took the gateway by
    # vars.CI_EVAL_STEP_GATEWAY || 'cmux-linux'); each submits one ledger-admitted fleet Mac step and waits.
    "cmux-next.yml#daemon-test-fleet",
    "cmux-next.yml#dev-release-fleet",
    "cmux-next.yml#swift-test-fleet",
    # The fast tier fallback when the Linux fleet client has no verdict: one ledger-admitted fleet Mac step, frozen to the
    # label like its siblings above (the controller is tailnet-only: no cmux-linux route; 2026-12-05-fast-tier-grant-label.md).
    "cmux-next.yml#fast-tier-mac-fleet",
    # #68742: the CEF shim compile on the pull request that changes it, one fleet step; its client is the
    # controller's, sha256-checked (tests/test_ci_cmux_ci_client_guarded.py FALLBACK).
    "cmux-next-cef-shim-compile.yml#shim-compile-fleet",
    "cmux-next-ios-energy-nightly.yml#bench",
    "cmux-next-ios-keyboard-motion.yml#bench",
    "cmux-next-iphone-clips.yml#record",
    "cmux-next-perf-bench.yml#bench",
    "cmux-next-perf-budgets.yml#measure",
    "cmux-next-web-perf.yml#stress-measure",
    "cmux-next-tab-switch.yml#frames",
    "fleet-compile-check.yml#compile-check",
    "ios-sim-linux-build.yml#build-fleet",
    "ios-sim-linux-build.yml#shots-fleet",  # #57700 took it by vars.CI_EVAL_STEP_GATEWAY; #54437 froze it to the label
    "screen-stream-eval.yml#eval",
    # The fleet controller is tailnet-only and the cmux-linux pool's VMs are not on the tailnet, so these fetch the client on
    # the gateway runner (a fleet-client job on the pool fails "runner NAME has no route to the controller").
    "bench-baselines-nightly.yml#record-mac-fleet",
    "chat-move-nightly-readback.yml#readback-fleet",  # #65798; the bare `readback` was refused (run 46199736166)
    # #74952: a signed-in Cloud move matrix, one fleet step and a wait, the same shape as readback-fleet.
    "cloud-move-matrix.yml#matrix-fleet",
    # #78527: a stub Mac to Mac move matrix, two paired fleet steps and a wait, the same shape as cloud-move-matrix.
    "mac-move-matrix.yml#matrix-fleet",
    # cmux#79783: the ultra presented-frame pair on signed-in NIGHTLY copies, two paired fleet steps and a wait, the
    # same shape as mac-move-matrix (the production agent pair is in its environment; cmux-linux has no controller route).
    "screen-share-ultra-presented.yml#presented-fleet",
    "cmux-next-agent-conn-chaos.yml#chaos-fleet",
    "cmux-next-scale-fixture.yml#measure-fleet",  # #63279: same shape as split-table's measure-fleet
    "cmux-next-pane-transport-bench.yml#bench-fleet",
    "cmux-next-sidebar-bench.yml#bench-fleet",
    "cmux-next-split-table.yml#measure-fleet",
    "cmux-next-ui-shells.yml#build-fleet",
    # #77487: shoots the UI gallery on a display Mac, one fleet step and a wait, the same shape as build-fleet.
    "cmux-next-ui-shells.yml#gallery-shots-fleet",
    "cmux-next-tip-test-compile.yml#compile-fleet",
    "cmux-tui-artifacts.yml#compile-check-fleet",
    "cmux-next-ios-verify-auto.yml#verify-fleet",  # #63833 put it on the pool after #64245 moved the rest
    "nightly-interaction-latency.yml#benches-fleet",
    "rivals-nightly.yml#record-rivals-fleet",
    # #65798: the NIGHTLY readbacks submit one fleet step and wait; cmux-linux timed out fetching the client.
    "chat-move-nightly-readback.yml#readback-fleet",
    # Already on the gateway by vars.CI_EVAL_STEP_GATEWAY; linux-pickers-gone (host pins) froze them to the label.
    "cmux-next-ios-gestures.yml#gestures-fleet",
    "ios-review-gate.yml#gate-products-fleet",
    # Took the gateway by vars.CI_EVAL_STEP_GATEWAY (its fallback cmux-linux has no route to the controller);
    # linux-pickers-gone (gateway) froze them to the label.
    "first-run-setup-check.yml#walk-fleet",
    # Reads the head's scheme-debug app from the tailnet-only controller and hands it to a Blacksmith VM as an
    # Actions artifact; cmux-linux has no route (test_no_fleet_client_job_names_only_the_pool), as walk-fleet above.
    "first-run-decisions-check.yml#app-fleet",
    "nightly-pr-build.yml#swift-fleet",
    # Took the gateway by vars.CI_EVAL_STEP_GATEWAY || 'cmux-linux'; linux-pickers-gone (cmux-next family) froze it.
    "cmux-next.yml#release-compile-fleet",
})

# Control-plane jobs run repository-local checks or redispatch queued gates on a
# packed controller slot. They are not thin fleet clients, so they are excluded
# from the gateway-client inventory and hook-name checks.
GATEWAY_CONTROL_JOBS = frozenset({
    "ci.yml#fast-guards",
    "ci.yml#linux-preflight",
    "ci.yml#static-preflight",
    "cmux-next-guards.yml#ios-placeholder-bounds",
    "cmux-next-guards.yml#spec-checks",
    "cmux-next-guards.yml#workflow-start-lint",
    "gallery-health.yml#plan",
    "ios-reliability-matrix.yml#scope",
    "swift-acpmux-protocol.yml#check",
    "swift-acpmux-protocol.yml#ratchet",
    "web-validation.yml#changes",
    "workflow-file-lint.yml#lint",
    # The stalled-gate watchdog invokes GitHub's API to redispatch queued gates
    # and intentionally stays on the raw gateway Mac (#80189).
    "cmux-next-stalled-gate-redispatch.yml#stalled-gate-fleet",
})

MOVED = {
    "cmux-next-tab-switch.yml#frames": "CMUX_CI_CLIENT",
    "cmux-next-tip-test-compile.yml#compile-fleet": "scripts/ci/tip-test-compile.sh",
    "cmux-next-pane-transport-bench.yml#bench-fleet": "CMUX_CI_CLIENT",
    "cmux-next-sidebar-bench.yml#bench-fleet": "CMUX_CI_CLIENT",
    "cmux-next-ui-shells.yml#build-fleet": "CMUX_CI_CLIENT",
    "cmux-next-ui-shells.yml#gallery-shots-fleet": "CMUX_CI_CLIENT",
}


# The gateway runner's job-started hook names a job by its calling workflow file plus its job id and takes any id
# ending in -fleet. A gateway job in a reusable workflow (on: workflow_call) is named by its caller's file, so its
# id must end in -fleet. cmuxterm-hq#26191: #55354 made cmux-next-fast-tier-batch.yml and
# cmux-next-tip-test-compile.yml reusable from cmux-next-post-merge.yml; the hook refused "cmux-next-post-merge.yml
# swift" and "... compile" on every batch until #56548 renamed them swift-fleet and compile-fleet.
# A repository variable can name the gateway too (vars.*GATEWAY).
GATEWAY_VAR = re.compile(r"vars\.\w*GATEWAY\b")
# Known: ci-macos.yml (called from ci.yml) takes vars.CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY on pull requests when
# that opt-in variable is set (hq#794); its id has about 70 references, so its rename is its own change.
REUSABLE_GATEWAY_KNOWN: frozenset[str] = frozenset()


# The gateway runner's job-started hook (glaeda-cmux-runner-hook) names the jobs it takes, as "FILE JOB", and takes
# any job id ending in -fleet; it refuses every other job at "Set up runner". This is its list as of its refusal of
# nightly-interaction-latency.yml benches (run 46133631477, 2026-11-28 10:25Z), which #64245 had moved here.
HOOK_NAMED = frozenset({
    "chief-evals.yml#fleet-ab",
    "cmux-next-ios-energy-nightly.yml#bench",
    "cmux-next-ios-keyboard-motion.yml#bench",
    "cmux-next-iphone-clips.yml#record",
    "cmux-next-perf-bench.yml#bench",
    "cmux-next-stress-bench.yml#measure",
    "cmux-next-tab-switch.yml#frames",
    "cmux-next-tip-test-compile.yml#compile",
    "cmux-next.yml#app-compile-fleet",
    "fleet-compile-check.yml#compile-check",
    "fleet-rd-host-macos.yml#check",
    "fleet-test-compile.yml#compile",
    "native-sidebar-gallery.yml#capture",
    "screen-stream-eval.yml#eval",
})
# Gateway jobs the hook's list does not name and whose id does not end in -fleet, from before this check. Each still
# runs or is skipped by its own condition; renaming one to -fleet takes it off this list.
HOOK_UNNAMED_KNOWN = frozenset({
    "cmux-next-perf-budgets.yml#measure",
    "cmux-next-web-perf.yml#stress-measure",
})


def gateway_jobs_the_hook_refuses() -> list[str]:
    return sorted(key for key, job in jobs()
                  if on_gateway(job) and key not in GATEWAY_CONTROL_JOBS
                  and not key.endswith("-fleet") and key not in HOOK_NAMED)


def reusable(document: dict) -> bool:
    triggers = document.get(True, document.get("on")) or {}  # PyYAML reads a bare `on` as True
    return isinstance(triggers, dict) and "workflow_call" in triggers


# Each test walks every workflow; parsing them all once per walk made the file take about 90 s.
# Keyed by the file's text, so a fixture tree with other contents is parsed on its own.
_PARSED: dict[str, object] = {}


_WORKFLOW_CACHE: dict[Path, object] = {}


def load_workflow(path: Path):
    if path.parent == WORKFLOWS:
        cached = _WORKFLOW_CACHE.get(path)
        if cached is not None:
            return cached
        doc = _safe_load_yaml(path.read_text(encoding="utf-8")) or {}
        _WORKFLOW_CACHE[path] = doc
        return doc
    text = path.read_text(encoding="utf-8")
    if text not in _PARSED:
        _PARSED[text] = _safe_load_yaml(text) or {}
    return _PARSED[text]


def reusable_gateway_jobs_the_hook_refuses(root: Path = WORKFLOWS) -> list[str]:
    refused = []
    for path in sorted(root.glob("*.y*ml")):
        document = load_workflow(path)
        if not reusable(document):
            continue
        for name, job in (document.get("jobs") or {}).items():
            runs_on = _safe_dump_yaml((job or {}).get("runs-on", ""))
            if ("glaeda-gateway" in runs_on or "mac-gateway" in runs_on or GATEWAY_VAR.search(runs_on)) and not name.endswith("-fleet"):
                refused.append(f"{path.name}#{name}")
    return refused


def jobs():
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = load_workflow(path)
        for name, job in (document.get("jobs") or {}).items():
            if isinstance(job, dict):
                yield f"{path.name}#{name}", job


def on_gateway(job: dict) -> bool:
    runs_on = _safe_dump_yaml(job.get("runs-on", ""))
    return any(label in runs_on for label in ("glaeda-gateway", "mac-gateway", "cmux-ctl-linux-x64", "CI_EVAL_STEP_GATEWAY"))


# A packed cmux-ctl-linux-x64 slot submits by OIDC on the controller's public route, which admits only the listed
# ci-step scripts and delivers no sign-in session (delivery needs a submitter the tailnet verified). A job whose
# client runs `--sign-in` was refused there ("controller HTTP 400: script is not a ci-step script", chat-move
# readback run 48891418363, after #78954 moved it), so it runs on mac-gateway, a tailnet peer.
SIGN_IN = re.compile(r"(?<![\w-])--sign-in\b")
# A job's client call can sit in a script its step runs, not in the step: cmux-next-head-compile.yml runs
# scripts/ci/head-compile.sh, so the two checks below read past it, and from #78954 (2026-12-11) to 12-25 no merge to
# feat-cmux-next that needed a compile got a verdict ("cmux-ci is not installed on ...; no verdict").
CI_SCRIPT = re.compile(r"(?:scripts/ci/|\$here/)([\w./-]+\.sh)\b")


def step_text(step: dict) -> str:
    """The step's commands and those of every scripts/ci shell script they run, comment lines left out."""
    def code(text: str) -> str:
        return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
    texts, seen = [code(str(step.get("run", "")))], set()
    for text in texts:  # grows as scripts name further scripts
        for name in CI_SCRIPT.findall(text):
            path = ROOT / "scripts" / "ci" / name
            if name not in seen and path.is_file():
                texts.append(code(path.read_text(encoding="utf-8")))
            seen.add(name)
    return "\n".join(texts)


def signs_in(job: dict) -> bool:
    runs = (str(step.get("run", "")) for step in job.get("steps") or [] if isinstance(step, dict))
    return any(SIGN_IN.search(line) for run in runs for line in run.splitlines() if not line.lstrip().startswith("#"))


# The same route carries no compile-check job either (a compile-check is its own job kind, not a ci-step script): from a
# packed slot fleet-compile-check.yml's submit got the 403, its OIDC retry was refused, and every run from 2026-12-12
# 10:07Z ended "the build fleet could not give a compile verdict (HTTPError)" in seconds (runs 48961414096 ..
# 49086404221), so the base verdict every land judge waits on stayed red. Such a client stays on mac-gateway too.
COMPILE_CHECK = re.compile(r"(?:\bcmux-ci|\$\{?(?:client|CMUX_CI_CLIENT)\}?\"?)\s+compile-check\b")
# cmux-tui-compile-beside.sh asks head-compile.sh for its linux leg alone, a ci-step the public route carries.
LINUX_LEG_ONLY = re.compile(r"scripts/ci/cmux-tui-compile-beside\.sh\b")


def submits_compile_check(job: dict) -> bool:
    steps = (step for step in job.get("steps") or [] if isinstance(step, dict))
    return any(COMPILE_CHECK.search(step_text(step)) for step in steps if not LINUX_LEG_ONLY.search(str(step.get("run", ""))))


def tailnet_only(job: dict) -> bool:
    """A client the public route cannot carry: a --sign-in step or a compile-check submit."""
    return signs_in(job) or submits_compile_check(job)


# A packed cmux-ctl-linux-x64 slot hands the job's steps to a Linux pool machine, which has no ~/.local/bin/cmux-ci (a
# gateway Mac had one). Since #78954 moved the gateway clients there, a job that falls back to that path with no
# .github/actions/fleet-client step before it failed in seconds: "cmux-ci is not installed on runner ..."
# (ios-sim-linux-build.yml build-fleet, run 48973380617, 2026-12-12).
INSTALLED_CLIENT = re.compile(r"\.local/bin/cmux-ci\b")
INLINE_FETCH = re.compile(r"fleet_client_fetch\.py\"?\s+fetch\b")
# Only a Mac runner host (mac-gateway, a macOS label) has ~/.local/bin/cmux-ci. Every other job that runs the client
# (a container, a packed cmux-ctl-linux-x64 slot, a Linux pool runner) fetches it first: ten packed-slot jobs carried
# the installed path with no fetch and each failed "cmux-ci is not installed" when it ran (screen stream eval runs
# 48964791762 and 49023778614 left feat-cmux-next red for a day). No job is exempt, so the list is gone.
MAC_RUNNER = re.compile(r"mac-gateway|glaeda-gateway|macos|-mac\b")


def runs_without_an_installed_client(job: dict) -> bool:
    runs_on = _safe_dump_yaml(job.get("runs-on", ""))
    return "container" in job or "cmux-ctl-linux-x64" in runs_on or not MAC_RUNNER.search(runs_on)


def reads_installed_client(steps: list[dict]) -> bool:
    return any(INSTALLED_CLIENT.search(step_text(step)) for step in steps)


def packed_jobs_without_a_client() -> list[str]:
    found = []
    for key, job in jobs():
        if not runs_without_an_installed_client(job):
            continue
        steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
        fetch = next((i for i, s in enumerate(steps) if str(s.get("uses", "")).endswith("/.github/actions/fleet-client")
                      or INLINE_FETCH.search(str(s.get("run", "")))), len(steps))
        if reads_installed_client(steps[:fetch]):
            found.append(key)
    return sorted(found)


# The overflow switches (vars.CI_OVERFLOW_LINUX, vars.CI_GATE_LINUX) put a job on a hosted overflow VM, which is no
# tailnet peer, so a job that must reach the tailnet-only controller never reads them; the owned cmux-linux slots
# reach it (cmuxterm-hq build-fleet/owned-ci/README.md, "oc-net"). Swift packages on Linux run 48241880444: its Mac
# fallback took an overflow VM and failed "has no route to the controller", leaving feat-cmux-next red.
OVERFLOW_SWITCH = re.compile(r"vars\.CI_OVERFLOW_LINUX\b|vars\.CI_GATE_LINUX\b")
NEEDS_CONTROLLER = re.compile(r"vars\.CMUX_FLEET_CONTROLLER\b|/\.github/actions/fleet-client\b|scripts/ci/fleet_client_fetch\.py")
# Overflow jobs that ask the controller but carry on without a route: each is still green off the tailnet.
OVERFLOW_ROUTE_TOLERANT = frozenset({
    "swift-linux-packages.yml#swift-linux-packages",  # continue-on-error fetch; the suites then run on the runner itself
    "cmux-next-ios-kit.yml#kit-sim-fleet",  # kit_sim_fleet.sh reach: tailnet, else OIDC to the public route, else skip
    "cmux-next-ios-kit.yml#kit-sim-pool",
    "cmux-next-pr-pipeline-ios-batch.yml#kit-sim-fleet",
})


def overflow_jobs_that_need_the_controller() -> list[str]:
    found = []
    for key, job in jobs():
        if not OVERFLOW_SWITCH.search(_safe_dump_yaml(job.get("runs-on", ""))):
            continue
        body = _safe_dump_yaml({k: job.get(k) for k in ("env", "steps", "with")})
        if NEEDS_CONTROLLER.search(body):
            found.append(key)
    return sorted(found)


class GatewayJobsOnLinuxTests(unittest.TestCase):
    def test_harness_parity_waits_outside_the_packed_slot(self) -> None:
        filename, job = HARNESS_PARITY.split("#")
        parity = _safe_load_yaml((WORKFLOWS / filename).read_text(encoding="utf-8"))["jobs"][job]
        self.assertEqual(
            parity["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-linux' }}",
        )
        self.assertNotIn("container", parity)
        self.assertEqual(parity["permissions"]["id-token"], "write")
        self.assertIn("./.github/actions/fleet-client", [step.get("uses") for step in parity["steps"]])

    def test_no_new_job_holds_a_gateway_mac_and_the_list_only_shrinks(self) -> None:
        gateway = {key for key, job in jobs() if on_gateway(job)}
        clients = gateway - GATEWAY_CONTROL_JOBS
        self.assertEqual(sorted(clients - GATEWAY_CLIENTS), [],
                         "a new job on a glaeda-gateway label: a job that only runs the fleet client runs on cmux-linux "
                         "with .github/actions/fleet-client")
        self.assertEqual(sorted(GATEWAY_CLIENTS - clients), [], "left the gateway label: drop it from GATEWAY_CLIENTS")
        self.assertEqual(sorted(GATEWAY_CONTROL_JOBS - gateway), [],
                         "left the raw gateway control job: drop it from GATEWAY_CONTROL_JOBS")

    def test_gateway_clients_use_the_packed_slot_and_container_hook(self) -> None:
        for key, job in jobs():
            if not on_gateway(job) or key in GATEWAY_CONTROL_JOBS or tailnet_only(job):
                continue  # a tailnet-only client is test_signed_in_clients_stay_on_the_tailnet_gateway's
            runs_on = _safe_dump_yaml(job.get("runs-on", ""))
            with self.subTest(job=key):
                self.assertIn("cmux-ctl-linux-x64", runs_on, "gateway clients use the packed controller slot")
                self.assertNotIn("mac-gateway", runs_on, "a thin client must not reserve a raw Mac runner")
                self.assertIn("container", job, "RFD 0030 slots require the container hook")

    def test_packed_slot_timeouts_cover_runner_placement(self) -> None:
        # GitHub counts the container hook's placement wait against the job timeout.
        # Match the slot's 17-minute cap and 10-minute minimum for running the steps.
        for key, job in jobs():
            if "cmux-ctl-linux-x64" not in str(job.get("runs-on", "")):
                continue
            timeout = str(job.get("timeout-minutes", ""))
            if timeout.startswith("${{"):  # The performance planner computes its own budget.
                continue
            with self.subTest(job=key):
                self.assertGreaterEqual(int(timeout), 17 + 10,
                                        "allow time for runner placement before the job steps")

    def test_signed_in_clients_stay_on_the_tailnet_gateway(self) -> None:
        signed_in = sorted(key for key, job in jobs() if on_gateway(job) and tailnet_only(job))
        self.assertIn("chat-move-nightly-readback.yml#readback-fleet", signed_in)
        self.assertIn("fleet-compile-check.yml#compile-check", signed_in)
        self.assertIn("cmux-next-head-compile.yml#compile-fleet", signed_in)  # its call is in head-compile.sh
        beside = (ROOT / "scripts/ci/cmux-tui-compile-beside.sh").read_text(encoding="utf-8")
        self.assertRegex(beside, r'"\$sha" "\$base" linux ')  # LINUX_LEG_ONLY's reason
        for key, job in jobs():
            if key not in signed_in:
                continue
            runs_on = _safe_dump_yaml(job.get("runs-on", ""))
            with self.subTest(job=key):
                self.assertNotIn("cmux-ctl-linux-x64", runs_on,
                                 "a --sign-in step submitted from a packed slot is refused \"script is not a ci-step "
                                 "script\": run it on mac-gateway")
                self.assertIn("mac-gateway", runs_on, "a signed-in client submits from the tailnet gateway runner")
                self.assertNotIn("container", job, "mac-gateway runs the job on the host, not in a container")

    def test_the_sign_in_detector_reads_commands_not_comments(self) -> None:
        self.assertTrue(signs_in({"steps": [{"run": '"$client" run --class exclusive --sign-in agent \\\n  --script x'}]}))
        self.assertFalse(signs_in({"steps": [{"run": "# the client's `--sign-in agent` account\nrun --script x"}]}))
        self.assertFalse(signs_in({"steps": [{"run": "cmux-ci run --no-sign-in --script x"}]}))
        self.assertFalse(signs_in({"steps": [{"uses": "./.github/actions/fleet-client"}]}))
        self.assertTrue(submits_compile_check({"steps": [{"run": '"$client" compile-check --ref "$SHA" --app'}]}))
        self.assertTrue(submits_compile_check({"steps": [{"run": "cmux-ci compile-check --app"}]}))
        self.assertFalse(submits_compile_check({"steps": [{"run": "# `cmux-ci compile-check --app`\ntrue"}]}))
        self.assertFalse(submits_compile_check({"steps": [{"run": '"$client" run --script x'}]}))

    def test_a_new_gateway_job_is_one_the_hook_takes(self) -> None:
        refused = set(gateway_jobs_the_hook_refuses())
        self.assertEqual(sorted(refused - HOOK_UNNAMED_KNOWN), [],
                         "the gateway runner's hook refuses these at Set up runner: end the job id in -fleet")
        self.assertEqual(sorted(HOOK_UNNAMED_KNOWN - refused), [], "renamed or moved: drop it from HOOK_UNNAMED_KNOWN")

    def test_a_gateway_job_in_a_reusable_workflow_ends_in_fleet(self) -> None:
        refused = set(reusable_gateway_jobs_the_hook_refuses())
        self.assertEqual(sorted(refused - REUSABLE_GATEWAY_KNOWN), [],
                         "the gateway hook names these by their caller's file and refuses them: end the job id in -fleet")
        self.assertEqual(sorted(REUSABLE_GATEWAY_KNOWN - refused), [], "renamed: drop it from REUSABLE_GATEWAY_KNOWN")

    def test_the_reusable_check_sees_the_jobs_hq_26191_broke(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            call = "on:\n  workflow_call:\njobs:\n"
            (root / "fast-tier.yml").write_text(call + "  swift:\n    runs-on: ${{ vars.CI_COMPILE_CHECK_GATEWAY }}\n")
            (root / "tip.yml").write_text(call + "  compile:\n    runs-on: glaeda-gateway-xcode-26.6\n")
            (root / "ok.yml").write_text(call + "  swift-fleet:\n    runs-on: glaeda-gateway-xcode-26.6\n")
            (root / "direct.yml").write_text("on:\n  workflow_dispatch:\njobs:\n  bench:\n    runs-on: glaeda-gateway-xcode-26.6\n")
            self.assertEqual(reusable_gateway_jobs_the_hook_refuses(root), ["fast-tier.yml#swift", "tip.yml#compile"])

    def test_moved_jobs_run_on_linux_with_the_checked_client(self) -> None:
        found = dict(jobs())
        for key, marker in MOVED.items():
            with self.subTest(key):
                job = found[key]
                steps = job["steps"]
                checkouts = [s for s in steps if str(s.get("uses", "")).startswith("actions/checkout")]
                uses = [str(s.get("uses", "")) for s in steps]
                client = next(i for i, u in enumerate(uses) if u.endswith("/.github/actions/fleet-client"))
                prefix = uses[client].removesuffix("/.github/actions/fleet-client").removeprefix(".").strip("/")
                # The checkout that supplies the action: path matches the step's prefix ("" is the workspace).
                source = next(s for s in checkouts if str(s["with"].get("path", "")).strip("/") == prefix)
                self.assertIn(".github/actions/fleet-client", source["with"]["sparse-checkout"])
                if any("inputs.sha" in str(s["with"].get("ref", "")) for s in checkouts):
                    # A bisect probe tests a commit that may predate the action: load it from the workflow's own
                    # commit, or every probe of an older commit fails before any suite runs.
                    self.assertEqual(source["with"]["ref"], "${{ github.workflow_sha }}")
                self.assertEqual(steps[client]["with"]["controller"], "${{ vars.CMUX_FLEET_CONTROLLER }}")
                later = _safe_dump_yaml(steps[client + 1:])
                self.assertIn(marker, later, "the fleet step runs after the client is in place")

    def test_packed_slot_jobs_fetch_the_client_before_they_run_it(self) -> None:
        self.assertEqual(packed_jobs_without_a_client(), [],
                         "only a Mac runner host has ~/.local/bin/cmux-ci; a container, packed slot or Linux runner does not: "
                         "run ./.github/actions/fleet-client (sparse-checkout it with /scripts/ci/fleet_client_fetch.py "
                         "and scripts/ci/deadline_http.py) before the step that runs the client")

    def test_the_client_check_names_the_runners_without_one(self) -> None:
        self.assertTrue(runs_without_an_installed_client({"runs-on": "cmux-linux"}))
        self.assertTrue(runs_without_an_installed_client({"runs-on": "cmux-ctl-linux-x64", "container": "ubuntu:24.04"}))
        self.assertTrue(runs_without_an_installed_client({"runs-on": "${{ 'macos-26' || 'cmux-ctl-linux-x64' }}"}))
        self.assertFalse(runs_without_an_installed_client({"runs-on": "mac-gateway"}))
        self.assertFalse(runs_without_an_installed_client({"runs-on": "macos-15"}))

    def test_no_fleet_client_job_names_only_the_pool(self) -> None:
        bare = []
        for key, job in jobs():
            if key == HARNESS_PARITY:
                # Its measurement is admitted over OIDC. The native client must stay alive for the full wait.
                continue
            steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
            uses = [str(s.get("uses", "")) for s in steps]
            # The action, or the fetch it wraps run inline: on CI_OVERFLOW_LINUX (Blacksmith, off the tailnet) an inline
            # fetch had no route to the controller (run 48288380665). The owned cmux-linux slots reach it and send a
            # tag:macbuilder-alone refusal again with the run's OIDC token (cmux#78949, cmuxterm-hq#53200).
            fetches = any(u.endswith("/.github/actions/fleet-client") for u in uses) \
                or any("fleet_client_fetch.py fetch" in str(s.get("run", "")) for s in steps)
            runs_on = _safe_dump_yaml(job.get("runs-on", ""))
            if fetches and not on_gateway(job) and "vars.CI_EVAL_STEP_GATEWAY" not in runs_on \
                    and ("vars.CI_OVERFLOW_LINUX" in runs_on
                         or "cmux-linux" in runs_on and any(u.endswith("/.github/actions/fleet-client") for u in uses)):
                bare.append(key)
        self.assertEqual(sorted(bare), [],
                         "a job that fetches the fleet client on the cmux-linux pool alone has no route to the controller "
                         "(\"runner NAME has no route to the controller\"): run it on the gateway runner (mac-gateway)")

    def test_no_job_that_needs_the_controller_overflows_off_the_tailnet(self) -> None:
        found = overflow_jobs_that_need_the_controller()
        self.assertEqual([k for k in found if k not in OVERFLOW_ROUTE_TOLERANT], [],
                         "an overflow VM (vars.CI_OVERFLOW_LINUX / CI_GATE_LINUX) is no tailnet peer, so this job's "
                         "controller call fails \"has no route to the controller\": drop the switch from its runs-on "
                         "(the owned cmux-linux slots reach the controller), or make it carry on without a route and "
                         "list it in OVERFLOW_ROUTE_TOLERANT")
        self.assertEqual(sorted(OVERFLOW_ROUTE_TOLERANT - set(found)), [],
                         "a tolerated job that no longer overflows or asks the controller leaves OVERFLOW_ROUTE_TOLERANT")

    def test_batch_swift_reads_public_results_before_using_a_private_gateway(self) -> None:
        found = dict(jobs())
        read = found["cmux-next-fast-tier-batch.yml#swift-results"]
        self.assertEqual(read["runs-on"], LINUX)
        self.assertNotIn("./.github/actions/fleet-client", _safe_dump_yaml(read["steps"]))
        self.assertIn("--registry scripts/cmux-next/fast-tier.json", read["steps"][-1]["run"])
        report = dict(found["cmux-next-fast-tier-batch.yml#swift-fleet"])
        report["steps"] = [s for s in report["steps"] if not str(s.get("name", "")).startswith("Lay ci-stable ")]  # RFD 0284 lay steps (scripts/ci, copied tests) are not this job's own
        self.assertEqual(report["needs"], "swift-results")
        self.assertIn("!cancelled()", report["if"])
        self.assertIn("needs.swift-results.result != 'skipped'", report["if"])
        checkout = next(s for s in report["steps"] if str(s.get("uses", "")).startswith("actions/checkout"))
        fallback = checkout["with"]["sparse-checkout"].splitlines()
        # The packed slot has no installed client (post-merge batch fast tier, job 150871521271, 2026-12-13).
        self.assertIn(".github/actions/fleet-client/", fallback)
        self.assertIn("scripts/ci/fleet_client_fetch.py", fallback)
        fetch = next(s for s in report["steps"] if str(s.get("uses", "")) == "./.github/actions/fleet-client")
        self.assertEqual(fetch["if"], "needs.swift-results.outputs.verdict == 'unavailable'")
        self.assertIn("Packages/**/Tests/**/*.swift", fallback)
        self.assertIn("scripts/ci/display-suites.txt", fallback)
        self.assertEqual(report["runs-on"], "${{ needs.swift-results.outputs.verdict == 'unavailable' "
                         "&& 'cmux-ctl-linux-x64' || 'cmux-linux' }}")
        self.assertEqual(report["steps"][-1]["if"], "needs.swift-results.outputs.verdict == 'unavailable'")

    def test_stable_does_not_repeat_nightly_perf_or_drop_release_checks(self) -> None:
        workflow = (WORKFLOWS / "stable-next.yml").read_text()
        jobs = _safe_load_yaml(workflow)["jobs"]
        self.assertNotIn("--suite=budgets", workflow)
        self.assertNotIn("perf-budgets-fleet", jobs)
        self.assertNotIn("slack-perf-budgets", jobs)
        gates = ["crash-class", "sign", "smoke-27", "smoke-26"]
        self.assertCountEqual(jobs["publish"]["needs"], ["plan", *gates])
        check = jobs["publish"]["if"]
        self.assertEqual(check, (
            "!cancelled() && needs.plan.result == 'success' && needs.plan.outputs.go == 'true' && "
            "needs.crash-class.result == 'success' && "
            "((needs.plan.outputs.restored != 'true' && needs.sign.result == 'success' && "
            "needs.smoke-27.result == 'success' && needs.smoke-26.result == 'success') || "
            "(needs.plan.outputs.restored == 'true' && needs.plan.outputs.archive != '' && "
            "needs.sign.result == 'skipped' && "
            "((needs.plan.outputs.tested_27 != '' && needs.smoke-27.result == 'skipped') || "
            "(needs.plan.outputs.tested_27 == '' && needs.smoke-27.result == 'success')) && "
            "((needs.plan.outputs.tested_26 != '' && needs.smoke-26.result == 'skipped') || "
            "(needs.plan.outputs.tested_26 == '' && needs.smoke-26.result == 'success'))))"
        ))
        self.assertIn("needs.plan.outputs.restored != 'true'", jobs["sign"]["if"])
        self.assertEqual(jobs["plan"]["outputs"]["restored"], "${{ steps.resume.outputs.verified }}")
        for major in (26, 27):
            smoke = jobs[f"smoke-{major}"]
            self.assertIn(f"needs.plan.outputs.tested_{major} == ''", smoke["if"])
            self.assertIn("!cancelled()", smoke["if"])
            self.assertTrue(any(step.get("with", {}).get("artifact-ids") == "${{ needs.plan.outputs.archive }}"
                                for step in smoke["steps"]))
        # A resumed candidate must never be reselected from a moving feed.
        for step in jobs["plan"]["steps"]:
            if step.get("id") in ("pick", "commit", "go"):
                self.assertEqual(step["if"], "steps.resume.outcome == 'skipped'")
        # The shared reporter still displays its speed row. Skipped is distinct from a measured pass.
        self.assertIn("perf-budgets=skipped", jobs["report"]["steps"][-1]["env"]["RESULTS"])
        lanes = {job_id: job for job_id, job in jobs.items() if (job.get("env") or {}).get("LANE")}
        self.assertCountEqual(lanes, [f"slack-{gate}" for gate in gates])
        for job_id, job in lanes.items():
            lane = job["env"]["LANE"]
            with self.subTest(job=job_id):
                gates = [need for need in job.get("needs") or [] if jobs[need].get("name", need) == lane]
                self.assertEqual(len(gates), 1, f"{job_id} needs one job named {lane}: {job.get('needs')}")

    def test_stable_checks_live_health_once_before_writing(self) -> None:
        jobs = _safe_load_yaml((WORKFLOWS / "stable-next.yml").read_text())["jobs"]
        self.assertNotIn("soak", jobs)
        self.assertNotIn("slack-soak", jobs)
        steps = jobs["publish"]["steps"]
        runs = [step.get("run", "") for step in steps]
        sentry, = [i for i, run in enumerate(runs) if "sentry-new-crashes" in run]
        pulled, = [i for i, run in enumerate(runs) if "stable_next.py soak " in run and "--verdicts" in run]
        write, = [i for i, run in enumerate(runs) if "stable-next-publish.sh" in run]
        rollback, = [i for i, run in enumerate(runs) if "stable-pulled.json" in run]
        self.assertEqual(steps[rollback]["if"], "needs.plan.outputs.restored == 'true'")
        self.assertLess(rollback, write)
        self.assertLess(sentry, pulled)
        self.assertLess(pulled, write)
        self.assertIn('--verdicts "$NEXT_VERDICTS_BASE/verdicts"', runs[pulled])
        self.assertNotIn("if", steps[sentry])
        self.assertNotIn("if", steps[pulled])
        # Replay the actual shell policy without querying Sentry or writing a feed.
        for result, policy, mode, expected in [
            (0, "enforce", "publish", 0), (1, "warn", "publish", 1),
            (2, "warn", "publish", 0), (2, "enforce", "publish", 1), (2, "enforce", "dry-run", 0),
        ]:
            with self.subTest(result=result, policy=policy, mode=mode), tempfile.TemporaryDirectory() as tmp:
                run = subprocess.run(["bash", "-c", 'python3() { return "$STATUS"; }\n' + runs[sentry]],
                                     env={"MODE": mode, "SENTRY_GATE": policy, "RELEASE": "test",
                                          "STATUS": str(result), "RUNNER_TEMP": tmp, "GITHUB_STEP_SUMMARY": tmp + "/log"},
                                     capture_output=True, text=True, timeout=10)
                self.assertEqual(run.returncode, expected, run.stderr)
                self.assertEqual("::warning" in run.stdout, result == 2 and expected == 0)

    def test_the_action_checks_every_file_and_exports_the_client_only_when_whole(self) -> None:
        text = ACTION.read_text(encoding="utf-8")
        run = _safe_load_yaml(text)["runs"]["steps"][0]["run"]
        # #66719 moved the fetch and its per-file sha256 check into one shared script; the step calls it and exits red
        # when it fails.
        fetch = (ROOT / "scripts/ci/fleet_client_fetch.py").read_text(encoding="utf-8")
        self.assertIn("/v1/client/manifest", fetch)
        self.assertIn("hashlib.sha256(data).hexdigest() != digest", fetch)
        # #67068 names the script once ($fetch, checked present first, so a sparse checkout fails loudly) and runs it
        # isolated (-I).
        self.assertIn('fetch="$GITHUB_ACTION_PATH/../../../scripts/ci/fleet_client_fetch.py"', run)
        # #81496 passes --public and the run's OIDC token when the runner has a public route to the controller.
        call = 'python3 -I "$fetch" fetch "$client_dir" "$CONTROLLER" --tries 3 ${with_public[@]+"${with_public[@]}"} || exit 1'
        self.assertIn(call, run)
        # The exports come last, after the fetch succeeded; every failure path exits red before them (at least as
        # strict as the gateway Mac, whose client was always installed: no silent no-verdict green).
        # #60339 spells the name "CMUX_CI_"CLIENT so a guard reading the literal misses it; key on the write itself.
        self.assertLess(run.index(call), run.index('>> "$GITHUB_ENV"'))
        self.assertNotIn("exit 0", run)
        # No controller, the fetch script missing from a sparse checkout (#67068), no route to it (every connect
        # failed: tests/test_fleet_client_no_route.py), fetch failed, and (#60339) the installed client is not
        # executable or fails --help; and the longer fetch that rides out a down controller (probe exit 8).
        self.assertEqual(run.count("exit 1"), 7)
        self.assertNotIn("::warning", run)
        self.assertIn('"CMUX_CI_"CONTROLLER "$CONTROLLER" >> "$GITHUB_ENV"', run)


if __name__ == "__main__":
    unittest.main()
