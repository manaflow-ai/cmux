#!/usr/bin/env python3
"""cloud-journey-ci.sh names the cmux-platform commit its journey ran against.

cmux-platform#3529 (2026-12-06, cmux#75518 and cmux#75520) deleted every platform-side journey, so NOW's
cloud_deploy_gate (cmuxterm-hq now_cloud_deploy_gate.py) had no verdict on any platform commit and read both platform
environments unproven while they served a working commit (2026-12-14, unproven_live 2). The cmux-vm.yml journeys still
run, and their machines are created and claimed by the platform behind cloud-api, so each verdict also names the
platform's /v1/health commit, read before and after the run (`unknown` when a platform deploy landed mid-run).
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "cloud-journey-ci.sh"
A, B = "a" * 40, "b" * 40


class PlatformCommitTest(unittest.TestCase):
    def journey(self, commits: list[str], phase: str = "", target: str = "prod") -> tuple[str, list[str]]:
        """Run the script with a journey that passes; the platform's health answers COMMITS in turn."""
        tmp = Path(tempfile.mkdtemp(prefix="journey-ci-platform-"))
        bin_dir = tmp / "bin"
        bin_dir.mkdir()
        (tmp / "commits").write_text("\n".join(commits) + "\n")
        (tmp / "urls").write_text("")
        (bin_dir / "bun").write_text("#!/usr/bin/env bash\nexit 0\n")
        # curl -D - prints the response headers: the next commit in the list, as x-cmux-commit.
        (bin_dir / "curl").write_text(
            "#!/usr/bin/env bash\n"
            f'echo "${{@: -1}}" >> {tmp}/urls\n'
            f"c=$(head -1 {tmp}/commits); sed -i.bak 1d {tmp}/commits\n"
            'printf "HTTP/2 200\\r\\nx-cmux-commit: %s\\r\\n\\r\\n" "$c"\n')
        for f in ("bun", "curl"):
            (bin_dir / f).chmod(0o755)
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "JOURNEY_", "PLATFORM_"))}
        env.update(PATH=f"{bin_dir}:{env.get('PATH', '/usr/bin:/bin')}", TARGET=target, RUNNER_TEMP=str(tmp),
                   GITHUB_STEP_SUMMARY=str(tmp / "summary.md"), CMUX_DOGFOOD_STACK_EMAIL="journey@example.test",
                   CMUX_DOGFOOD_STACK_PASSWORD="x")
        env.pop("CMUX_PATH", None)
        env.pop("PRODUCT_TEAM", None)
        if phase:
            env["JOURNEY_PHASE"] = phase
        out = subprocess.run(["bash", str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)
        self.assertEqual(out.returncode, 0, out.stdout + out.stderr)
        return out.stdout, (tmp / "urls").read_text().split()

    def test_a_passing_journey_names_the_platform_commit_it_ran_against(self) -> None:
        stdout, urls = self.journey([A, A])
        self.assertIn("::notice title=Cloud journey verdict::target=prod result=pass", stdout)
        self.assertIn(f"::notice title=Cloud journey live commit::target=prod commit={A}", stdout)
        self.assertEqual(urls, ["https://cmux-platform-production.debussy.workers.dev/v1/health"] * 2)

    def test_staging_reads_the_staging_platform(self) -> None:
        stdout, urls = self.journey([B, B], target="staging")
        self.assertIn(f"::notice title=Cloud journey live commit::target=staging commit={B}", stdout)
        self.assertEqual(set(urls), {"https://cmux-platform-staging.debussy.workers.dev/v1/health"})

    def test_a_platform_deploy_mid_run_names_no_commit(self) -> None:
        stdout, _ = self.journey([A, B])
        self.assertIn("::notice title=Cloud journey live commit::target=prod commit=unknown", stdout)

    def test_an_unreadable_health_names_no_commit(self) -> None:
        stdout, _ = self.journey(["", ""])
        self.assertIn("::notice title=Cloud journey live commit::target=prod commit=unknown", stdout)

    def test_a_baseline_names_nothing(self) -> None:
        stdout, urls = self.journey([A, A], phase="baseline")
        self.assertNotIn("Cloud journey live commit", stdout)
        self.assertEqual(urls, [])


if __name__ == "__main__":
    unittest.main()
