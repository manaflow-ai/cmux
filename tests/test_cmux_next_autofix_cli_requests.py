"""The base autofix rewrites the CLI request fixture whenever the action export it is made from changes.

cmux-tui/spec/fixtures/cli-action-requests.json lists the action.run requests the CLI encodes, one per
CLI action in plans/cmux-next/action-surfaces.json (cmux-tui cli/tests/action_argument_contract.rs); the
app's ArgumentActionContractTests validate each against its catalog. #61161 removed accounts.connect and
accounts.remove; the base autofix regenerated the export without them (0ed36ace9d18, 2026-11-28) and
nothing rewrote the fixture, so `the_cli_request_fixture_is_what_the_cli_encodes` and
ArgumentActionContractTests.everyRequestTheCLIEncodesValidatesAgainstTheCatalog stayed red on
feat-cmux-next ("the CLI runs 'accounts connect', which the app has no action for").
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
AREAS = ROOT / "scripts/cmux-next/autofix-areas.sh"
AUTOFIX = ROOT / "scripts/cmux-next/base-autofix.sh"
WORKFLOW = ROOT / ".github/workflows/cmux-next-base-autofix.yml"
BLESS = "CMUX_UPDATE_CLI_ACTION_REQUESTS=1"


def areas(*paths: str) -> dict[str, str]:
    out = subprocess.run(["bash", str(AREAS)], cwd=ROOT, input="".join(p + "\n" for p in paths),
                         check=True, capture_output=True, text=True).stdout
    return dict(line.split("=", 1) for line in out.split())


class AutofixCliRequests(unittest.TestCase):
    def test_the_action_export_turns_on_the_repair(self) -> None:
        # 0ed36ace9d18's change: the export alone.
        self.assertEqual(areas("plans/cmux-next/action-surfaces.json").get("clirequests"), "true")

    def test_the_cli_encoder_and_the_fixture_do_too(self) -> None:
        for path in ("cmux-tui/crates/cmux-tui/src/cli/app.rs",
                     "cmux-tui/crates/cmux-tui/src/cli/tests/action_argument_contract.rs",
                     "cmux-tui/spec/fixtures/cli-action-requests.json"):
            self.assertEqual(areas(path).get("clirequests"), "true", path)

    def test_an_unrelated_change_does_not(self) -> None:
        self.assertEqual(areas("README.md").get("clirequests"), "false")

    def test_the_repair_writes_the_fixture_with_the_tests_own_writer(self) -> None:
        script = AUTOFIX.read_text()
        self.assertIn("--cli-requests) cli_requests=1; shift ;;", script)
        block = script[script.index("if (( cli_requests ))"):]
        block = block[:block.index("\nfi\n")]
        self.assertIn(BLESS, block)
        self.assertIn("action_argument_contract::the_cli_request_fixture_is_what_the_cli_encodes", block)
        self.assertIn("cmux-tui/spec/fixtures/cli-action-requests.json", block)

    def test_the_cargo_repairs_job_passes_the_flag(self) -> None:
        workflow = WORKFLOW.read_text()
        self.assertRegex(workflow, re.escape("grep -qx 'clirequests=true' <<<\"$areas\" && flags+=(--cli-requests)"))


if __name__ == "__main__":
    unittest.main()
