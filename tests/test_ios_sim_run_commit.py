#!/usr/bin/env python3
"""ios-sim-run sends a full SHA and refuses evidence of another commit.

`ios-sim-run --ref 8c41bc0188f5` (a short SHA) went to a slot, whose host fetches only a full SHA from GitHub: the run
died with no result, and the fleet fallback failed too (msb-ios-metal, 2026-12-22). scripts/ci/ios_sim_run.py now
resolves a commit id to its full SHA before either route, and refuses (exit 65) a step whose SUMMARY.md names another
commit, checked out or built into the app (`- app commit:`, Info.plist CmuxMobileSourceCommit).
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ios_sim_run  # noqa: E402

A = "a" * 40
B = "b" * 40


def fake_git(stdout: str, returncode: int = 0):
    def run(argv, **_):
        return subprocess.CompletedProcess(argv, returncode, stdout=stdout, stderr="")
    return run


class ResolveRefTests(unittest.TestCase):
    def test_a_short_sha_becomes_full(self) -> None:
        self.assertEqual(ios_sim_run.resolve_ref("aaaaaaaaaaaa", run=fake_git(A + "\n")), A)

    def test_a_commit_id_that_names_nothing_is_refused(self) -> None:
        with self.assertRaises(ValueError):
            ios_sim_run.resolve_ref("deadbeef", run=fake_git("", 1))

    def test_a_branch_is_left_as_given(self) -> None:
        self.assertEqual(ios_sim_run.resolve_ref("origin/feat-cmux-next", run=fake_git("unused")), "origin/feat-cmux-next")

    def test_the_resolved_ref_replaces_both_spellings(self) -> None:
        self.assertEqual(ios_sim_run.with_ref(["--ref", "abc", "--arg", "test"], A), ["--ref", A, "--arg", "test"])
        self.assertEqual(ios_sim_run.with_ref(["--ref=abc", "--arg", "test"], A), [f"--ref={A}", "--arg", "test"])

    def test_this_checkouts_head_resolves(self) -> None:
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        self.assertEqual(ios_sim_run.resolve_ref(head[:12]), head)


class WrongBuildTests(unittest.TestCase):
    def evidence(self, summary: str) -> Path:
        d = Path(tempfile.mkdtemp())
        path = d / "evidence.zip"
        with zipfile.ZipFile(path, "w") as z:
            z.writestr("SUMMARY.md", summary)
        return path

    def test_the_same_commit_passes(self) -> None:
        path = self.evidence(f"# step\n\n- commit: {A}\n- app commit: {A}\n")
        self.assertIsNone(ios_sim_run.wrong_build(path, A))

    def test_another_checkout_is_refused(self) -> None:
        why = ios_sim_run.wrong_build(self.evidence(f"- commit: {B}\n"), A)
        self.assertIn("checked out", why or "")

    def test_an_app_of_another_commit_is_refused(self) -> None:
        why = ios_sim_run.wrong_build(self.evidence(f"- commit: {A}\n- app commit: {B}\n"), A)
        self.assertIn("built from", why or "")

    def test_a_patched_app_is_not_the_commit(self) -> None:
        why = ios_sim_run.wrong_build(self.evidence(f"- commit: {A}\n- app commit: {A}+patch-0123456789ab\n"), A)
        self.assertIsNone(why, "a step run from a patch says so in its own receipt; only a different full SHA is wrong")

    def test_no_evidence_or_a_branch_ref_is_not_judged(self) -> None:
        self.assertIsNone(ios_sim_run.wrong_build(Path("/nonexistent/evidence.zip"), A))
        self.assertIsNone(ios_sim_run.wrong_build(self.evidence(f"- commit: {B}\n"), "origin/feat-cmux-next"))

    def test_the_refusal_exit_is_not_a_no_verdict_exit(self) -> None:
        # A no-verdict exit would send the step on to the fleet as if the slot had failed.
        self.assertNotIn(ios_sim_run.WRONG_BUILD_EXIT, ios_sim_run.SLOT_NO_VERDICT)


class EveryBuildNamesItsCommitTests(unittest.TestCase):
    def test_the_sim_step_stamps_and_reports_the_apps_commit(self) -> None:
        source = (ROOT / "scripts/ci/cmux-next-ios-sim.sh").read_text()
        self.assertIn('build_settings+=("CMUX_MOBILE_SOURCE_COMMIT=$(git rev-parse HEAD)")', source)
        self.assertIn('[[ -f "$app/Info.plist" ]] && app_commit="$(/usr/libexec/PlistBuddy -c \'Print :CmuxMobileSourceCommit\'', source)
        self.assertIn('note "- app commit: $app_commit"', source)
        self.assertIn('"CMUX_MOBILE_SOURCE_COMMIT=$(git -C "$base_src" rev-parse HEAD)"', source,
                      "the base app names the base's commit, not the head's")

    def test_ios_live_stamps_both_its_builds(self) -> None:
        host = (ROOT / "scripts/ios-live/host.sh").read_text()
        self.assertIn('stamp="$(git -C "$src" rev-parse HEAD)"', host)
        self.assertIn('stamp+="+patch-', host)
        self.assertIn('CMUX_MOBILE_SOURCE_COMMIT="$stamp" healing_build', host)
        self.assertIn('"CMUX_MOBILE_SOURCE_COMMIT=$stamp"', host)
        live = (ROOT / "scripts/live-code/ios-sim.sh").read_text()
        self.assertIn('${CMUX_MOBILE_SOURCE_COMMIT:+"CMUX_MOBILE_SOURCE_COMMIT=$CMUX_MOBILE_SOURCE_COMMIT"}', live)

    def test_ios_live_resolves_a_commit_id_before_up_and_test(self) -> None:
        client = (ROOT / "scripts/ios-live/ios-live").read_text()
        self.assertIn('up) ref="$(full_ref "${1:-origin/feat-cmux-next}")" || exit 1;', client)
        self.assertIn('--ref) ref="$(full_ref "${2:?--ref SHA}")" || exit 1 ;;', client)
        start = client.index("full_ref() {")
        body = client[start:client.index("\n}\n", start) + 3]
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        script = 'die() { echo "$*" >&2; exit 1; }\n' + body + 'full_ref "$1"\n'
        out = subprocess.run(["bash", "-c", script, "bash", head[:10]], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(out.stdout.strip(), head)
        out = subprocess.run(["bash", "-c", script, "bash", "origin/feat-cmux-next"], cwd=ROOT, capture_output=True, text=True)
        self.assertEqual(out.stdout.strip(), "origin/feat-cmux-next")
        out = subprocess.run(["bash", "-c", script, "bash", "0000000bad"], cwd=ROOT, capture_output=True, text=True)
        self.assertNotEqual(out.returncode, 0)


if __name__ == "__main__":
    unittest.main()
