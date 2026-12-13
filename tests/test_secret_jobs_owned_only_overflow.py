"""A job that holds a long-lived secret never routes to a vendor runner: no overflow variable read and no
nscloud-/blacksmith- literal in its runs-on. A pair listed in PENDING_MAC is a documented gap, not an allowance for others."""
import re
import unittest
from pathlib import Path

WORKFLOWS = Path(__file__).resolve().parents[1] / ".github" / "workflows"

# job -> why it still reads a vendor label (owner decision pending; this list only shrinks)
PENDING_MAC = {
    ("cmux-next-pair-e2e-vm.yml", "pair-e2e"): "macos_26 pool is a Blacksmith label",
    ("ios-link-ffi-cache-seed.yml", "seed"): "macos_26 pool is a Blacksmith label",
    ("ios-cmux-testflight.yml", "upload"): "signing runner: MACOS_RUNNER_26 is a Blacksmith label",
    ("ios-internal-nightly.yml", "upload"): "signing runner: MACOS_RUNNER_26 is a Blacksmith label",
    ("nightly.yml", "build-nightly-app"): "trusted pick may return a vendor label",
}
# fixed by cmux#79854 (unmerged when this landed); drop each pair once that PR is in
IN_79854 = {("cmux-machine-channel.yml", "plan"), ("cmux-machine-channel.yml", "request-image-roll"),
            ("cmux-next-media.yml", "hand-off"), ("nightly-speed.yml", "speed")}
PENDING_MAC[("machine-vault-e2e.yml", "machine_join")] = "needs root on a disposable VM; owned runners are not disposable"
# Routes feat-cmux-next merged after this test was written, each a settled decision; this list only shrinks.
SPILL = "re-run spills to Namespace (cmux#80167; Leo, 2026-12-08: \"I think it's fine to go to blacksmith or namespace at the least\")"
BASE_ROUTED = {pair: SPILL for pair in (
    ("bench-baselines-nightly.yml", "record"), ("ci-compile-attribution.yml", "report"),
    ("ci-compile-attribution.yml", "fix"), ("ci-pr-superseded-cancel.yml", "cancel"), ("ci.yml", "changes"),
    ("cmux-next-base-autofix.yml", "push-preflight"), ("cmux-next-base-autofix.yml", "target-graph"),
    ("cmux-next-base-autofix.yml", "ghosttykit-checksum"), ("cmux-next-dev-kick.yml", "kick"),
    ("cmux-next-generated-catch-up.yml", "catch-up"), ("cmux-next-package-deps-heal.yml", "heal"),
    ("stale-agent-prs.yml", "stale-agent-prs"),
    ("web-bundle-matrix.yml", "report"),
)}
BASE_ROUTED[("cmux-next-pr-autofix.yml", "generated-exports")] = "reads the Linux overflow switch on feat-cmux-next"
BASE_ROUTED[("cmux-next.yml", "generated-files-base-red")] = "pull_request-only overflow read after its CI_LINUX_SPLIT (cmux#79936)"
BASE_ROUTED[("pr-router.yml", "route")] = "gate switch tail (tests/test_ci_namespace_overflow_read.py NS_GATE_JOBS)"
FIXED = {
    "ui-proof-stale-sweep.yml": ["sweep"], "docs-deploy-reusable.yml": ["deploy"],
    "cloud-ops-served-by-platform.yml": ["compare"], "cmux-next-base-linux.yml": ["linux"],
    "cmux-next-base-tier-kick.yml": ["kick"], "cmux-next-fast-gates.yml": ["post"],
    "cmux-next-head-compile.yml": ["report"], "cmux-next-post-merge.yml": ["plan"],
    "ios-link-ffi-cache-seed.yml": ["r2"],
    "pr-router.yml": ["ios-fast-status", "land-tier-status", "ui-proof-status"],
    "test-ios.yml": ["runner"], "backend.yml": ["preview"], "cmux-tui-artifacts.yml": ["publish"],
    "gallery-advisory.yml": ["comment"],
}
SECRET = re.compile(r"\bsecrets\.(?!GITHUB_TOKEN\b)[A-Za-z0-9_]+|\bsecrets:\s*inherit\b")
VENDOR = re.compile(r"CI_OVERFLOW|CI_GATE_LINUX|'(?:nscloud|blacksmith)-")


def jobs(text):
    out, cur, injobs = {}, None, False
    for line in text.splitlines():
        if re.match(r"^jobs:", line):
            injobs = True
        elif injobs and (m := re.match(r"^  ([\w-]+):\s*$", line)):
            cur = m.group(1)
            out[cur] = []
        elif injobs and cur:
            out[cur].append(line)
    return out


class SecretJobsStayOwned(unittest.TestCase):
    def test_fixed_jobs_hold_secrets_and_read_no_vendor_label(self):
        for name, keys in FIXED.items():
            body = jobs((WORKFLOWS / name).read_text())
            for key in keys:
                lines = body[key]
                # nightly-next-launch-smoke.yml pick was listed here but holds no secret (actions: read only), so it
                # keeps the overflow read it had before cmux#79871 (tests/test_ci_owned_linux_spill.py).
                self.assertTrue(any(SECRET.search(l) for l in lines), f"{name}:{key} holds no secret: drop it here")
                runs = [l for l in lines if l.startswith("    runs-on:")]
                self.assertTrue(runs, f"{name}:{key} has no runs-on")
                self.assertIsNone(VENDOR.search(runs[0]), f"{name}:{key} routes a secret job to overflow: {runs[0].strip()}")

    def test_every_secret_job_reads_no_vendor_label(self):
        bad = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            for key, lines in jobs(path.read_text()).items():
                if (path.name, key) in PENDING_MAC or (path.name, key) in IN_79854 or (path.name, key) in BASE_ROUTED:
                    continue
                if not any(SECRET.search(l) for l in lines):
                    continue
                for l in lines:
                    if l.startswith("    runs-on:") and VENDOR.search(l.split(" # ")[0]):
                        bad.append(f"{path.name}:{key}")
        self.assertEqual(bad, [], "secret-holding jobs that read a vendor label")

    def test_pending_list_names_real_jobs(self):
        for (name, key) in PENDING_MAC:
            self.assertIn(key, jobs((WORKFLOWS / name).read_text()), f"{name}:{key} is gone; drop it from PENDING_MAC")
        for (name, key) in BASE_ROUTED:
            self.assertIn(key, jobs((WORKFLOWS / name).read_text()), f"{name}:{key} is gone; drop it from BASE_ROUTED")


if __name__ == "__main__":
    unittest.main()
