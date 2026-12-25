"""A cmux job that hard-codes an owned-Mac label carries a reason, or it asks the pool or a placement job.

2026-12-16: all 31 owned cmux-mac runners were busy and six cmux-ci lint-macos jobs (40 s of clippy) queued 15+ min while a
Blacksmith macOS job started in 22 s. Leo, 2026-12-15: "IT'S NOT PAID BECAUSE WE'RE SPONSORED BY BLACKSMITH ... THERE'S NO
REASON TO TURN IT OFF." A runs-on that names cmux-mac, mac-std, mac-light, mac-xl or mac-gui has no placement job to move it
when the owned Macs are full, so each such job is listed in OWNED_MAC with why it needs one of our Macs (an Xcode pin above
Blacksmith's image, a signing key, a simulator, a GUI session, warm per-runner state). A new job that needs none of those goes
through macos-placement or asks RUNNER_POOLS (cmux-need-mac26-6c). The list only shrinks: drop a row when its job moves.
"""
from __future__ import annotations

import base64
import datetime
import gzip
import json
import os
import re
import subprocess
import sys
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OWNED_LABEL = re.compile(r"(?<![A-Za-z0-9_.-])(?:cmux-mac|mac-std|mac-light|mac-xl|mac-gui)(?![A-Za-z0-9_.-])")
XCODE = "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below"
SIGN = "signs, notarizes or holds a keychain: the key stays on owned machines"
SIM = "runs an iOS simulator, which Blacksmith's image has not at the pinned Xcode"
WARM = "keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine"
GUI = "needs a GUI session"
# reason -> (workflow file, job id) rows. Reasons come from job-body keywords and are not hand-verified.
_ROWS: dict[str, list[tuple[str, str]]] = {
    XCODE: [
        ('agent-brands.yml', 'swift-test'), ('cmux-next-base-autofix.yml', 'action-exports'), ('cmux-next-batch.yml', 'regen'),
        ('cmux-next-car-guards.yml', 'mac'), ('cmux-next-perf-budgets.yml', 'blacksmith-mac'),
        ('cmux-next-pr-autofix.yml', 'action-exports'), ('cmux-next-pr-pipeline-mac-batch.yml', 'mac'),
        ('cmux-next-shell-integration.yml', 'zsh-head-watch'), ('cmux-next-terminal.yml', 'rust-terminal'),
        ('cmux-next.yml', 'swift-test'), ('cmux-next.yml', 'daemon-test'), ('cmux-next.yml', 'generated-files'),
        ('ios-beta-testflight.yml', 'archive'), ('ios-cmux-testflight.yml', 'archive'), ('ios-internal-nightly.yml', 'archive'),
        ('iroh-release-gate.yml', 'tailscale-version-skew'), ('measure-swift-typecheck.yml', 'typecheck'),
        ('nightly.yml', 'runner-preflight'), ('nightly.yml', 'promote-nightly-next'),
        ('nightly.yml', 'build-nightly-ghostty-cli-helper'), ('nightly.yml', 'nightly-next-hedge'),
        ('pr-pipeline.yml', 'ios-macos'), ('pr-pipeline.yml', 'mac'), ('pr-pipeline.yml', 'mac-fallback'),
        ('rc-rosetta-smoke.yml', 'launch'), ('relay-tls.yml', 'diagnostic-presentation'),
        ('release.yml', 'build-ghostty-cli-helper'), ('terminal-hang-diagnostics.yml', 'phase-attribution'),
    ],
    SIGN: [
        ('auth-refresh-tests.yml', 'auth-refresh-tests'), ('auto-resume-nightly-notarization.yml', 'wait-and-staple'),
        ('auto-resume-nightly-notarization.yml', 'staple-outer'), ('cloud-chat-proof.yml', 'proof-staging'),
        ('cloud-chat-proof.yml', 'proof-prod'), ('cmux-next-dev-daily.yml', 'sign'), ('cmux-next-dev-daily.yml', 'verify'),
        ('cmux-next-frame-pacing.yml', 'bench'), ('cmux-tui-artifacts.yml', 'macos-cross-runtime-x86_64'),
        ('ios-app-store.yml', 'upload-and-validate'), ('ios-appstore-upload.yml', 'upload'), ('ios-beta-testflight.yml', 'upload'),
        ('ios-cmux-testflight.yml', 'upload'), ('ios-internal-nightly.yml', 'upload'), ('ios-testflight.yml', 'upload'),
        ('nightly-next-canary.yml', 'canary'), ('nightly.yml', 'build-nightly-app'),
        ('nightly.yml', 'resolve-nightly-cmux-tui-client'), ('nightly.yml', 'pack-nightly-dmg-kit'),
        ('nightly.yml', 'verify-signed-nightly'), ('nightly.yml', 'verify-recovered-nightly-next'),
        ('nightly.yml', 'nightly-next-prebuild'), ('release.yml', 'build-universal'), ('release.yml', 'build-sign-notarize'),
        ('release.yml', 'build-sign-notarize-blacksmith'), ('reload-build.yml', 'build'),
        ('resume-nightly-notarization.yml', 'resume'), ('stable-next.yml', 'sign'),
    ],
    SIM: [
        ('billing.yml', 'ios-billing'), ('cmux-next-ios-kit.yml', 'kit-sim-pool-mac'),
        ('cmux-next-ios-pagedlist-stress.yml', 'stress'), ('cmux-next-pr-pipeline-ios-batch.yml', 'ios-macos'),
    ],
    WARM: [
        ('cmux-next-batch.yml', 'build'), ('cmux-next-crash-notice.yml', 'notice'), ('cmux-next-dev-daily.yml', 'sign-blacksmith'),
        ('cmux-tui.yml', 'macos'), ('fast-checks.yml', 'checks-mac'), ('nightly.yml', 'build-nightly-inputs'),
        ('nightly.yml', 'build-nightly-remote-daemon'), ('nightly.yml', 'attest-nightly-remote-daemon'),
        ('nightly.yml', 'report-nightly-shelf-red'), ('nightly.yml', 'nightly-next-build'), ('stable-next.yml', 'smoke-27'),
    ],
    GUI: [('nightly-next-launch-smoke.yml', 'smoke')],
}
# (workflow file, job id) -> why the job needs one of our Macs.
OWNED_MAC: dict[tuple[str, str], str] = {row: why for why, rows in _ROWS.items() for row in rows}


def owned_jobs(text: str) -> list[str]:
    """Job ids whose runs-on (the key and its continuation lines) names an owned-Mac label."""
    jobs: list[str] = []
    job = None
    in_jobs = in_runs_on = False
    for line in text.splitlines():
        code = re.sub(r"(^|\s)#.*$", "", line)
        if re.match(r"^jobs:\s*$", code):
            in_jobs = True
            continue
        if not in_jobs:
            continue
        m = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", code)
        if m:
            job, in_runs_on = m.group(1), False
            continue
        if re.match(r"^    runs-on:", code):
            in_runs_on = True
        elif re.match(r"^    [A-Za-z_-]+:", code):
            in_runs_on = False
        if in_runs_on and job and OWNED_LABEL.search(code) and job not in jobs:
            jobs.append(job)
    return jobs


class OwnedMacLabels(unittest.TestCase):
    def test_the_detector_reads_a_job(self) -> None:
        text = "jobs:\n  a:\n    runs-on: [cmux-mac, cmux-s]\n  b:\n    runs-on: ubuntu-24.04\n  c:\n    # cmux-mac\n    runs-on: x\n"
        self.assertEqual(owned_jobs(text), ["a"])

    def test_every_owned_mac_job_has_a_reason(self) -> None:
        found = {(p.name, job) for p in sorted((ROOT / ".github" / "workflows").glob("*.y*ml"))
                 for job in owned_jobs(p.read_text(encoding="utf-8"))}
        self.assertEqual(sorted(found - set(OWNED_MAC)), [],
                         "a job names an owned-Mac label with no reason: route it through macos-placement or RUNNER_POOLS "
                         "(cmux-need-mac26-6c), or list it in OWNED_MAC with why it needs our Mac")
        self.assertEqual(sorted(set(OWNED_MAC) - found), [], "OWNED_MAC lists a job that no longer names an owned-Mac label")

    def test_stable_smoke_27_stays_on_the_gui_pool_on_a_re_run(self) -> None:
        text = (ROOT / ".github" / "workflows" / "stable-next.yml").read_text(encoding="utf-8")
        job = re.search(r"^  smoke-27:\n(.*?)^  [a-z0-9-]+:\n", text, re.M | re.S)
        runs_on = re.findall(r"^    runs-on: (.*)$", job.group(1), re.M)
        pins = dict(line.split() for line in (ROOT / "scripts/ci/xcode-pins.txt").read_text(encoding="utf-8").splitlines()
                    if line.strip() and not line.startswith("#"))
        label = f"glaeda-gui-std-xcode-{pins['27']}"
        self.assertEqual(runs_on, ["${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || "
                                   f"vars.CI_PR_POOL_OWNED == '1' && '{label}' || 'mac-gui' }}}}"],
                         "smoke-27 needs macOS 27, a GUI session and no M6 (its first step refuses one), on every attempt; "
                         "the label carries the Xcode pin, so a bump of xcode-pins.txt changes it here too")
        self.assertIn("never uses an M6 mini", job.group(1), "the label steers the job; the chip check stays")
        self.assertEqual(re.findall(r"^          LABEL: (.*)$", text, re.M), [label], "plan checks the label smoke-27 asks")

    def test_stable_plan_is_red_only_when_no_runner_carries_the_label(self) -> None:
        text = (ROOT / ".github" / "workflows" / "stable-next.yml").read_text(encoding="utf-8")
        step = text.split("- name: The smoke-27 label has a runner\n", 1)[1]
        script = textwrap.dedent(step.split("<<'PY'\n", 1)[1].split("          PY\n", 1)[0])

        def run(age_min: float, *rows: tuple[str, str]) -> tuple[int, str]:
            at = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=age_min)
            doc = {"schema": "runner-state/v1", "repository": "manaflow-ai/cmux", "complete": True,
                   "generated_at": at.isoformat(), "repository_runners": [],
                   "runner_groups": {"g": [{"name": f"r{i}", "status": s, "labels": [l]} for i, (l, s) in enumerate(rows)]}}
            raw = base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()
            done = subprocess.run([sys.executable, "-c", script], cwd=ROOT, capture_output=True, text=True, timeout=60,
                                  env={"PATH": os.environ["PATH"], "CI_RUNNER_STATE": raw, "LABEL": "gui-27"})
            return done.returncode, done.stdout

        code, out = run(1, ("gui-28", "online"))
        self.assertEqual(code, 1)
        self.assertIn("::error title=cmux NEXT Stable::no runner carries gui-27", out)
        self.assertEqual(run(1, ("gui-27", "online"), ("gui-27", "offline")), (0, "gui-27: 1 of 2 runners online\n"))
        code, out = run(1, ("gui-27", "offline"))
        self.assertEqual((code, out.startswith("::warning")), (0, True), out)
        code, out = run(60, ("gui-28", "online"))
        self.assertEqual((code, out.startswith("::warning")), (0, True), out)


if __name__ == "__main__":
    unittest.main()
