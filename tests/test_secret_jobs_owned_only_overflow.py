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
FIXED = {
    "cloud-ops-served-by-platform.yml": ["compare"], "cmux-next-base-linux.yml": ["linux"],
    "cmux-next-base-tier-kick.yml": ["kick"], "cmux-next-fast-gates.yml": ["post"],
    "cmux-next-head-compile.yml": ["report"], "cmux-next-post-merge.yml": ["plan"],
    "cmux-next-pr-autofix.yml": ["generated-exports"], "cmux-next.yml": ["generated-files-base-red"],
    "ios-link-ffi-cache-seed.yml": ["r2"], "nightly-next-launch-smoke.yml": ["pick"],
    "pr-router.yml": ["ios-fast-status", "land-tier-status", "route", "ui-proof-status"],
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
                runs = [l for l in lines if l.startswith("    runs-on:")]
                self.assertTrue(runs, f"{name}:{key} has no runs-on")
                self.assertIsNone(VENDOR.search(runs[0]), f"{name}:{key} routes a secret job to overflow: {runs[0].strip()}")

    def test_every_secret_job_reads_no_vendor_label(self):
        bad = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            for key, lines in jobs(path.read_text()).items():
                if (path.name, key) in PENDING_MAC or (path.name, key) in IN_79854:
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


if __name__ == "__main__":
    unittest.main()
