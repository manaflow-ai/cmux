#!/usr/bin/env python3
"""Every macOS job that joins the tailnet gives the runner back its own DNS right after the join.

tailscale/github-action v4 sets a Mac runner's DNS to 100.100.100.100 when the tailnet has MagicDNS on
(configureDNSOnMacOS), whatever `args: --accept-dns=false` says, and with --accept-dns=false that resolver answers
no public name. ios-e2e.yml's mac-ios-e2e then failed the libtailscale fetch on "Could not resolve host: github.com"
(run 46603788832, 2026-12-01) and could not read files.cmux.com (runs 46986922167, 47142737742: stuck in the
same-tree cmux-tui wait and cancelled), so feat-cmux-next's iOS E2E had no verdict for days.

So in every job whose runs-on names macOS, the step after each tailscale/github-action step runs
scripts/ci/macos-tailnet-keep-dns.sh, with the join's own `if:`.

Run with workflow files as arguments to check only those files.
"""

from __future__ import annotations

import sys
import shutil
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOWS = ROOT / ".github/workflows"
SCRIPT = ROOT / "scripts/ci/macos-tailnet-keep-dns.sh"
KEEP = "scripts/ci/macos-tailnet-keep-dns.sh"


def on_macos(job: dict) -> bool:
    return "macos" in workflow_jobs.runs_on(job).lower()


_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def problems(path: Path) -> list[str]:
    raw = path.read_text(encoding="utf-8")
    if "\\" not in raw and "tailscale/github-action@" not in raw:
        return []
    document = yaml.load(raw, Loader=_YAML_LOADER) or {}
    found = []
    for name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict) or not on_macos(job):
            continue
        steps = [s for s in job.get("steps") or [] if isinstance(s, dict)]
        for index, step in enumerate(steps):
            if not str(step.get("uses", "")).startswith("tailscale/github-action@"):
                continue
            label = step.get("name") or step.get("id") or "(unnamed)"
            after = steps[index + 1] if index + 1 < len(steps) else {}
            if KEEP not in str(after.get("run", "")):
                found.append(f"{path.name}: job {name} step {label} joins the tailnet on macOS and the next step does "
                             f"not run {KEEP}: the action leaves the runner on 100.100.100.100, which resolves no "
                             "public name (ios-e2e.yml runs 46603788832, 47142737742)")
            elif str(after.get("if", "")).strip() != str(step.get("if", "")).strip():
                found.append(f"{path.name}: job {name}: the step after {label} runs {KEEP} under a different `if:` "
                             "than the join; give it the join's own condition")
    return found


class MacosTailnetKeepsDns(unittest.TestCase):
    def test_every_macos_join_restores_dns(self):
        found = [p for path in sorted(WORKFLOWS.glob("*.yml")) for p in problems(path)]
        self.assertEqual(found, [], "\n".join(found))

    def test_script_resets_only_the_tailnet_resolver_and_checks_names(self):
        text = SCRIPT.read_text()
        self.assertIn('"100.100.100.100 "', text)
        self.assertIn("-setdnsservers \"$service\" empty", text)
        self.assertIn("getaddrinfo", text)

    def write(self, text: str) -> Path:
        folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder, ignore_errors=True)
        path = folder / "w.yml"
        path.write_text(text)
        return path

    def test_flags_a_macos_join_with_no_restore(self):
        path = self.write("""
jobs:
  mac:
    runs-on: macos-26
    steps:
      - name: Join tailnet
        uses: tailscale/github-action@abc
        with: {args: --accept-dns=false}
      - run: make
""")
        self.assertEqual(len(problems(path)), 1)

    def test_flags_a_restore_under_another_condition(self):
        path = self.write(f"""
jobs:
  mac:
    runs-on: macos-26
    steps:
      - name: Join
        if: steps.t.outputs.existing == 'false'
        uses: tailscale/github-action@abc
      - run: ./{KEEP}
""")
        self.assertIn("different `if:`", problems(path)[0])

    def test_accepts_a_restored_join_and_ignores_linux(self):
        path = self.write(f"""
jobs:
  mac:
    runs-on: macos-26
    steps:
      - uses: tailscale/github-action@abc
      - run: ./{KEEP}
  linux:
    runs-on: ubuntu-24.04
    steps:
      - uses: tailscale/github-action@abc
""")
        self.assertEqual(problems(path), [])


if __name__ == "__main__":
    if len(sys.argv) > 1:
        issues = [p for arg in sys.argv[1:] for p in problems(Path(arg))]
        print("\n".join(issues) or "ok")
        sys.exit(1 if issues else 0)
    unittest.main()
