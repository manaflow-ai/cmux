"""feat-cmux-next's bot and PR-control jobs lead with our own GCP Linux runners; Blacksmith is overflow behind a switch.

Leo, 2026-11-19, on Blacksmith: "stop ... relying on it". The rulebook: "Any build or test: Linux first (`cmux-ci`;
GCP and Freestyle, both first-class), then owned Macs; Blacksmith is an overflow switch nothing depends on."

On 2026-11-22 at 08:47Z blacksmith-4vcpu-ubuntu-2404 held 121 queued jobs (oldest 103 min) while the persistent GCP
pool had about 300 idle runners: most of that queue was this branch's `risk evidence` and `merge freeze`
(pull_request_target, so the base branch's copy runs), whose runs-on named only a Blacksmith size. main's copies already
lead with the one-job GCP JIT label (tests/test_ci_write_token_jit_label.py on main); this is the same rule here.

Every job marked `# ephemeral-required` (a write token or App key) leads, right after the fork branches, with a
one-job GCP JIT label (cmuxterm-hq runner_pool.py JIT_ONLY_LABELS: no persistent runner carries them) behind that
label's own switch variable; `=1` puts the job back on the Blacksmith selector after it, which is the overflow.

Where the switch is written out (goal linux-pickers-gone: no Linux `runs-on` reads a variable), the job names one
one-job JIT label as a literal right after the fork branches, as on main (cmux#58325): cmux-need-secret for a
token or key (cmux-need-secret-repair for a heavy one, so the owned hosts never book its memory for the light
cmux-need-secret jobs: cmux-next-base-autofix.yml's autofix, 22.4 GiB), cmux-need-gate-control for untrusted input, cmux-need-gate-queue for the queue-management jobs
only. A literal is never a persistent-pool label.

A pr-control or gate literal may follow the overflow switch (`vars.CI_OVERFLOW_LINUX || 'cmux-need-gate-control'`)
when the job holds no secret. The CI owner's call (2026-12-07): "ephemeral-required: untrusted
input" is met by the overflow label, a fresh VM per job. tests/test_ci_overflow_holds_no_secret.py refuses a secret
on such a runs-on.

A one-job owned label written as owned_linux_spill.rung() (`github.run_attempt == 1 && 'LABEL' || 'nscloud-...'`) is read
here as attempt 1 sees it (unrung): the lead rule judges the owned label; the re-run's Namespace label (a fresh VM per job,
no owned or persistent runner registers nscloud-*) is judged by tests/test_ci_owned_linux_spill.py. Leo, 2026-12-08, on
secret jobs overflowing: "yes, pls do so for blacksmith/namespace". The CI test and gate secrets that exposes to Namespace
on a re-run: CI_CACHE_R2_*, CI_POOL_TOKEN_1..5, CMUX_CI_POOL_KEYS, CMUX_BOT_APP_KEY, GLAEDA_ROUTE_APP_KEY,
CMUX_PR_AUTOFIX_APP_ID/KEY, PR_MEDIA_PRIVATE_TERMS. Deploy, release and signing jobs (owned_linux_spill.keeps_owned,
the secret-deploy and secret-nightly labels) keep their label on every attempt.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
from owned_linux_spill import unrung  # noqa: E402  (attempt 1's label; the Namespace re-run is owned_linux_spill's)
WORKFLOWS = ROOT / ".github" / "workflows"
FORK_BRANCH = "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || "
FORK_PR = re.compile(r"(?:github\.event_name == 'pull_request' && )?github\.event\.pull_request\.head\.repo\.full_name "
                     r"!= github\.repository && 'blacksmith-[0-9]+vcpu-ubuntu-2404' \|\| ")
# switch variable -> the one JIT label it may turn off
SWITCHES = {
    "CI_REPAIR_SKIP_FLEET": "cmux-need-secret-repair",
    "CI_PR_CONTROL_SKIP_FLEET": "cmux-need-gate-control",
}
# A literal JIT label with no switch: the label's warm floor and the runner_pool reconciler are its fallback. The gate
# label lost its CI_GATE_SKIP_FLEET switch with goal linux-pickers-gone (no variable picks a Linux runner).
LITERAL_LEAD = re.compile(r"(?:vars\.CI_OVERFLOW_LINUX \|\| (?='cmux-need-gate))?"
                          r"'(cmux-need-(?:secret-repair|secret|gate-control|gate-queue|gate))' }}")
QUEUE_LABEL = "cmux-need-gate-queue"
QUEUE_WORKFLOWS: frozenset[str] = frozenset()
FORK_HOSTED = ("github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != "
               "github.repository && 'ubuntu-24.04' || ")
LEAD = re.compile(r"(?:\([^()]*\) && )?vars\.(CI_[A-Z_]+_SKIP_FLEET) != '1' && '(cmux-need-(?:secret|gate|build-l|build-highmem|quiet-m|throwaway-m)[a-z-]*)' \|\| ")
# workflow -> (marked lines that do not lead with a JIT label yet, why). A count, so a new unmoved job still fails.
EXCEPTIONS = {
    "cmux-next.yml": (2, "the push/PR control arms (tests/test_cmux_next_pr_control_on_jit.py)"),
    "machine-vault-e2e.yml": (2, "a macOS job (adds a macOS user as root) and the Linux machine_join job (about 60 sudo "
                              "calls; owned JIT runners have no sudo, run 47957250763): one-job VMs with root"),
    "screen-share-remote-commands-timing.yml": (1, "a macOS job (grants Accessibility as root): no GCP Linux JIT label can run it"),
    "relay-tls.yml": (1, "a macOS job (adds a System keychain trust root): no GCP Linux JIT label can run it"),
    "ios-e2e.yml": (2, "a macOS job and the Linux backend (each joins the tailnet as a fresh host; the backend runs "
                        "Docker and sudo, which owned JIT runners refuse, run 47393547622): hosted one-job labels"),
    # #70115 marked these one-job macOS runs-on lines `# ephemeral-required`; a GCP Linux JIT label cannot run them.
    "ci-macos.yml": (1, "a macOS job whose last fallback is a hosted macOS 15 image (the SDK 15 Ghostty helper Xcode)"),
    "cmux-next-frame-pacing.yml": (1, "a macOS job (bench_memory.py uses sudo): no GCP Linux JIT label can run it"),
    "cmux-tui-team-signed.yml": (2, "macOS sign jobs outside SIGNING_JOBS (signing-runner-claim.sh): no Linux JIT label"),
    "ios-asc-subscription-records.yml": (1, "leads with the one-job nightly JIT label on the first attempt, the Linux pool on a retry; no skip switch"),
}


# cmux#79871: a secret-holding job's re-run stays owned (`run_attempt == 1 && 'cmux-need-secret' || 'cmux-linux'`),
# never a vendor label. Attempt 1 still leads with the one-job JIT label; read it as that label, as unrung() does.
OWNED_RERUN = re.compile(r"\(?github\.run_attempt == 1 && ('cmux-need-[a-z-]+') \|\| 'cmux-linux'\)?")


def owned_unrung(runs_on: str) -> str:
    return OWNED_RERUN.sub(lambda match: match.group(1), unrung(runs_on))


def after_fork_branches(runs_on: str) -> str | None:
    if not runs_on.startswith(FORK_BRANCH):
        return None
    rest = runs_on[len(FORK_BRANCH):].removeprefix(FORK_HOSTED)
    fork = FORK_PR.match(rest)
    return rest[fork.end():] if fork else rest


def marked_jobs() -> list[tuple[str, int, str]]:
    found = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), start=1):
            stripped = line.strip()
            if stripped.startswith("runs-on:") and "# ephemeral-required" in stripped:
                found.append((path.name, number, owned_unrung(stripped.removeprefix("runs-on:").split(" # ", 1)[0].strip())))
    return found



class WriteTokenJitLabelTests(unittest.TestCase):
    def test_marker_scan_is_not_vacuous(self) -> None:
        self.assertGreater(len(marked_jobs()), 25)

    def test_every_ephemeral_required_job_leads_with_a_jit_label(self) -> None:
        failures = []
        unmoved: dict[str, int] = {}
        for name, number, runs_on in marked_jobs():
            rest = after_fork_branches(runs_on)
            literal = LITERAL_LEAD.fullmatch(rest) if rest is not None else None
            if literal is not None:
                if literal.group(1) == QUEUE_LABEL and name not in QUEUE_WORKFLOWS:
                    failures.append(f"{name}:{number} names the queue label outside the queue-management jobs")
                continue
            matched = LEAD.match(rest) if rest is not None else None
            if matched is None:
                unmoved[name] = unmoved.get(name, 0) + 1
                if name not in EXCEPTIONS:
                    failures.append(f"{name}:{number} does not lead with a JIT label: {runs_on}")
            elif SWITCHES.get(matched.group(1)) != matched.group(2):
                failures.append(f"{name}:{number} leads with {matched.group(2)} under {matched.group(1)}")
        for name, (count, why) in EXCEPTIONS.items():
            if name in unmoved and unmoved[name] > count:
                failures.append(f"{name}: {unmoved[name]} unmoved marked jobs, {count} excepted ({why})")
        self.assertEqual(failures, [])

    def test_the_exceptions_are_still_needed(self) -> None:
        unmoved: dict[str, int] = {}
        for name, _, runs_on in marked_jobs():
            rest = after_fork_branches(runs_on)
            if rest is None or (LEAD.match(rest) is None and LITERAL_LEAD.fullmatch(rest) is None):
                unmoved[name] = unmoved.get(name, 0) + 1
        for name, (count, _) in EXCEPTIONS.items():
            self.assertEqual(unmoved.get(name, 0), count, f"{name}: update its exception count")

    def test_the_lead_reading_refuses_a_blacksmith_first_selector(self) -> None:
        rest = after_fork_branches(FORK_BRANCH + "contains(fromJSON('[\"blacksmith-4vcpu-ubuntu-2404\"]'), "
                                   "vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}")
        self.assertIsNone(LEAD.match(rest or ""))
        self.assertIsNone(LITERAL_LEAD.fullmatch(rest or ""))

    def test_a_literal_lead_is_never_a_persistent_pool_label(self) -> None:
        self.assertIsNone(LITERAL_LEAD.fullmatch("'cmux-linux' }}"))
        owned = after_fork_branches(owned_unrung(FORK_BRANCH + "github.run_attempt == 1 && 'cmux-need-secret' || 'cmux-linux' }}"))
        self.assertIsNotNone(LITERAL_LEAD.fullmatch(owned or ""))
        self.assertIsNone(LITERAL_LEAD.fullmatch(owned_unrung("'cmux-linux' }}")))
        self.assertIsNotNone(LITERAL_LEAD.fullmatch(after_fork_branches(FORK_BRANCH + FORK_HOSTED + "'cmux-need-secret' }}") or ""))
        self.assertIsNotNone(LITERAL_LEAD.fullmatch("vars.CI_OVERFLOW_LINUX || 'cmux-need-gate-control' }}"))
        # The secret label never takes the overflow switch.
        self.assertIsNone(LITERAL_LEAD.fullmatch("vars.CI_OVERFLOW_LINUX || 'cmux-need-secret' }}"))


if __name__ == "__main__":
    unittest.main()
