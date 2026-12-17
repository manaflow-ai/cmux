"""A cmux job that hard-codes an owned-Mac label carries a reason, or it asks the pool or a placement job.

2026-12-16: all 31 owned cmux-mac runners were busy and six cmux-ci lint-macos jobs (40 s of clippy) queued 15+ min while a
Blacksmith macOS job started in 22 s. Leo, 2026-12-15: "IT'S NOT PAID BECAUSE WE'RE SPONSORED BY BLACKSMITH ... THERE'S NO
REASON TO TURN IT OFF." A runs-on that names cmux-mac, mac-std, mac-light, mac-xl or mac-gui has no placement job to move it
when the owned Macs are full, so each such job is listed in OWNED_MAC with why it needs one of our Macs (an Xcode pin above
Blacksmith's image, a signing key, a simulator, a GUI session, warm per-runner state). A new job that needs none of those goes
through macos-placement or asks RUNNER_POOLS (cmux-need-mac26-6c). The list only shrinks: drop a row when its job moves.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OWNED_LABEL = re.compile(r"(?<![A-Za-z0-9_.-])(?:cmux-mac|mac-std|mac-light|mac-xl|mac-gui)(?![A-Za-z0-9_.-])")
# (workflow file, job id) -> why the job needs one of our Macs.
OWNED_MAC: dict[tuple[str, str], str] = {
    ('agent-brands.yml', 'swift-test'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('auth-refresh-tests.yml', 'auth-refresh-tests'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('auto-resume-nightly-notarization.yml', 'wait-and-staple'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('auto-resume-nightly-notarization.yml', 'staple-outer'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('billing.yml', 'ios-billing'): "runs an iOS simulator, which Blacksmith's image has not at the pinned Xcode",
    ('cloud-chat-proof.yml', 'proof-staging'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cloud-chat-proof.yml', 'proof-prod'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cmux-next-base-autofix.yml', 'action-exports'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-batch.yml', 'regen'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-batch.yml', 'build'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('cmux-next-car-guards.yml', 'mac'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-crash-notice.yml', 'notice'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('cmux-next-dev-daily.yml', 'sign'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cmux-next-dev-daily.yml', 'sign-blacksmith'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('cmux-next-dev-daily.yml', 'verify'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cmux-next-frame-pacing.yml', 'bench'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cmux-next-ios-kit.yml', 'kit-sim-pool-mac'): "runs an iOS simulator, which Blacksmith's image has not at the pinned Xcode",
    ('cmux-next-ios-pagedlist-stress.yml', 'stress'): "runs an iOS simulator, which Blacksmith's image has not at the pinned Xcode",
    ('cmux-next-perf-budgets.yml', 'blacksmith-mac'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-pr-autofix.yml', 'action-exports'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-pr-pipeline-ios-batch.yml', 'ios-macos'): "runs an iOS simulator, which Blacksmith's image has not at the pinned Xcode",
    ('cmux-next-pr-pipeline-mac-batch.yml', 'mac'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-shell-integration.yml', 'zsh-head-watch'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next-terminal.yml', 'rust-terminal'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next.yml', 'swift-test'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next.yml', 'daemon-test'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-next.yml', 'generated-files'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('cmux-tui-artifacts.yml', 'macos-cross-runtime-x86_64'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('cmux-tui.yml', 'macos'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('fast-checks.yml', 'checks-mac'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('ios-app-store.yml', 'upload-and-validate'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('ios-appstore-upload.yml', 'upload'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('ios-beta-testflight.yml', 'archive'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('ios-beta-testflight.yml', 'upload'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('ios-cmux-testflight.yml', 'archive'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('ios-cmux-testflight.yml', 'upload'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('ios-internal-nightly.yml', 'archive'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('ios-internal-nightly.yml', 'upload'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('ios-testflight.yml', 'upload'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('iroh-release-gate.yml', 'tailscale-version-skew'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('measure-swift-typecheck.yml', 'typecheck'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('nightly-next-canary.yml', 'canary'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly-next-launch-smoke.yml', 'smoke'): 'needs a GUI session',
    ('nightly.yml', 'runner-preflight'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('nightly.yml', 'promote-nightly-next'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('nightly.yml', 'build-nightly-ghostty-cli-helper'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('nightly.yml', 'build-nightly-inputs'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('nightly.yml', 'build-nightly-app'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'build-nightly-remote-daemon'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('nightly.yml', 'attest-nightly-remote-daemon'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('nightly.yml', 'resolve-nightly-cmux-tui-client'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'report-nightly-shelf-red'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('nightly.yml', 'pack-nightly-dmg-kit'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'verify-signed-nightly'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'verify-recovered-nightly-next'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'nightly-next-prebuild'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('nightly.yml', 'nightly-next-build'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('nightly.yml', 'nightly-next-hedge'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('pr-pipeline.yml', 'ios-macos'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('pr-pipeline.yml', 'mac'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('pr-pipeline.yml', 'mac-fallback'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('rc-rosetta-smoke.yml', 'launch'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('relay-tls.yml', 'diagnostic-presentation'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('release.yml', 'build-ghostty-cli-helper'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
    ('release.yml', 'build-universal'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('release.yml', 'build-sign-notarize'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('release.yml', 'build-sign-notarize-blacksmith'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('reload-build.yml', 'build'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('resume-nightly-notarization.yml', 'resume'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('stable-next.yml', 'sign'): 'signs, notarizes or holds a keychain: the key stays on owned machines',
    ('stable-next.yml', 'smoke-27'): 'keeps warm per-runner state (cargo target, mirror checkout) or reads an owned machine',
    ('terminal-hang-diagnostics.yml', 'phase-attribution'): "builds with the Xcode pin (scripts/ci/xcode-pins.txt), which Blacksmith's image is below",
}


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


if __name__ == "__main__":
    unittest.main()
