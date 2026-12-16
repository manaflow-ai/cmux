"""Offline replay of the RC final verifier's two-row receipt."""
from dataclasses import replace
from pathlib import Path
import sys
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
from rc_tested_dmg import RCDMG, matches_tested_dmg  # noqa: E402


class TestedDMG(unittest.TestCase):
    def setUp(self):
        self.pin = RCDMG("rc/v2.0.0", "a" * 40, "123401", "arm64", 1234, 4, 81, 97, "b" * 64)
        repo = {"full_name": "manaflow-ai/cmux"}
        identity = dict(head_sha="a" * 40, head_branch="rc/v2.0.0", run_attempt=4)
        self.run = dict(identity, id=1234, event="push", path=".github/workflows/nightly.yml",
                        repository=repo, head_repository=repo, conclusion="cancelled")
        self.job = dict(identity, id=81, run_id=1234, name="Verify final nightly DMG (arm64)",
                        status="completed", conclusion="success")
        self.asset = dict(id=97, state="uploaded", name="cmux-rc-macos-arm64-123401.dmg",
                          url="https://api.github.com/repos/manaflow-ai/cmux/releases/assets/97",
                          digest="sha256:" + "b" * 64)
        self.rows = ["b" * 64 + "  cmux-rc-macos-arm64-123401.dmg", "b" * 64 + "  cmux-rc-macos-arm64.dmg"]

    def matches(self, **changes):
        inputs = dict(pin=self.pin, run=self.run, job=self.job, asset=self.asset,
                      tested="\n".join(self.rows) + "\n")
        return matches_tested_dmg(**{**inputs, **changes})

    def test_successful_verifier_survives_unrelated_run_cancellation(self):
        self.assertTrue(self.matches())
        self.assertTrue(self.matches(tested="\n".join(reversed(self.rows))))

    def test_wrong_selection_never_falls_forward(self):
        for key, value in dict(source_sha="c" * 40, build="123402", variant="universal",
                               run_id=1235, verifier_attempt=5, verifier_job_id=82,
                               branch="rc/v2.0.1", asset_id=98, sha256="d" * 64).items():
            with self.subTest(key=key):
                self.assertFalse(self.matches(pin=replace(self.pin, **{key: value})))

    def test_foreign_run_or_missing_verifier(self):
        for field, value in dict(event="pull_request", path="other.yml", head_repository=None,
                                 repository={"full_name": "other/cmux"}, run_attempt=True).items():
            with self.subTest(field=field):
                self.assertFalse(self.matches(run={**self.run, field: value}))
        for field, value in dict(name="Verify final nightly DMG (x86_64)", run_attempt=1,
                                 status="queued", conclusion="skipped", head_sha="f" * 40).items():
            with self.subTest(field=field):
                self.assertFalse(self.matches(job={**self.job, field: value}))
        self.assertFalse(self.matches(job=None))

    def test_replaced_asset_wrong_archive_hash_or_rolling_alias(self):
        for field, value in dict(id=98, state="new", digest="sha256:" + "c" * 64,
                                 url="https://example.org/97", name="cmux-rc-macos-arm64.dmg").items():
            with self.subTest(field=field):
                self.assertFalse(self.matches(asset={**self.asset, field: value}))

    def test_missing_duplicated_extra_or_conflicting_checksum(self):
        archive, alias = self.rows
        for rows in ([], [archive], [alias], [archive, archive], [archive, alias, alias],
                     [archive, alias.replace("b" * 64, "c" * 64)], [archive, "../" + alias]):
            with self.subTest(rows=rows):
                self.assertFalse(self.matches(tested="\n".join(rows)))


if __name__ == "__main__":
    unittest.main()
