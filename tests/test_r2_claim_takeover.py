"""R2_CLAIM_TAKEOVER: a write-once cmux-tui prefix whose claimer died is completed when the checksums match."""
import unittest
from pathlib import Path

WF = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-tui-artifacts.yml"


class ClaimTakeover(unittest.TestCase):
    def test_an_expired_claim_with_matching_checksums_is_completed_not_failed(self):
        text = WF.read_text()
        start = text.index("adopt_after_conflict() {")
        body = text[start:text.index("adopt_published \"$directory\" \"$prefix\"", start)]
        self.assertIn("R2_CLAIM_TAKEOVER", body)
        self.assertIn('cmp -s "$RUNNER_TEMP/published-claim" "$claim"', body)
        self.assertLess(body.index("upload_object \"$file\""), body.index("manifest.json\" \"$prefix\""))
        self.assertIn("checksums differ", body)


if __name__ == "__main__":
    unittest.main()
