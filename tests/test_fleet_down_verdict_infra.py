"""A build-fleet 'down' verdict (the controller did not answer) is annotated infra, never a bare compile red.

land-judge and base-red-watch (leo-workspace) read the "infra: build fleet down" text as a flake. Leo, 2026-12-01:
"focus on cicd unfucking for today". The job still fails: no verdict is never a pass.
"""
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-next-fast-gates.yml"


class DownIsInfra(unittest.TestCase):
    def test_both_compile_rows_name_down_as_infra_and_still_fail(self):
        text = WF.read_text()
        for title in ("Swift compile (infra)", "Swift test compile (infra)"):
            i = text.index(f"title={title}::infra: build fleet down")
            self.assertIn("exit 1", text[i:i + 700], title)
            self.assertIn('"$word" == down', text[i - 400:i], title)


if __name__ == "__main__":
    unittest.main()
