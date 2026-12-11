#!/usr/bin/env python3
"""A commit is promoted to nightly-next exactly when its nightly's FFI pin step will pass.

nightly-next run 47244232364 (2026-12-04, 1933f5b8) failed at the nightly's op-pin check: its committed pin lagged its
FFI sources while cmux-app-ffi-f4a57be3, the release of those sources, had been published for 13 minutes. #73593 made
the nightly pin that release in its own tree (nightly-app-ffi-tip-pin.sh); request-nightly-next.sh's ffi_pin_current
still asked only the committed pin, so it refused (or, on a direct dispatch, never saw) the commits the nightly can
build. It now asks the tip-pin script itself (--rev REV --check-only: no write, no wait).
"""
from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/nightly-app-ffi-tip-pin.sh"
REQUEST = ROOT / "scripts/cmux-next/request-nightly-next.sh"
STALE = "1933f5b81822bffe192096364a34ef7bbc6eb4f3"  # pinned 5a9f7df8b9c2; its FFI sources last changed at f4a57be3
RELEASE = "f4a57be3c9db041cf32b3bad14b9e310cde0c2b7"
CHECKSUM = "0b09e2f6a4fe7be6f59a03891afc721c26c42c7b11ed0b2d88df764cf6c81c31"


def have(*shas: str) -> bool:
    return all(subprocess.run(["git", "-C", str(ROOT), "cat-file", "-e", f"{s}^{{commit}}"],
                              capture_output=True).returncode == 0 for s in shas)


@unittest.skipUnless(have(STALE, RELEASE), "needs the 2026-12-03/04 history")
class CheckOnlyTest(unittest.TestCase):
    def run_check(self, published: bool) -> subprocess.CompletedProcess:
        base = Path(self.enterContext(tempfile.TemporaryDirectory()))
        if published:
            tag = base / f"cmux-app-ffi-{RELEASE}"
            tag.mkdir()
            (tag / "SOURCE_SHA").write_text(RELEASE + "\n")
            (tag / "SHA256SUMS").write_text(f"{CHECKSUM}  CCmuxAppFFI.xcframework.zip\n")
        env = {**os.environ, "CMUX_APP_FFI_RELEASE_BASE": base.as_uri(), "CMUX_NIGHTLY_APP_FFI_POLL_SECONDS": "1",
               "CMUX_NIGHTLY_APP_FFI_WAIT_SECONDS": "5"}
        before = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"], capture_output=True, text=True).stdout
        run = subprocess.run(["bash", str(SCRIPT), "--rev", STALE, "--check-only"], env=env, capture_output=True,
                             text=True, timeout=120)
        after = subprocess.run(["git", "-C", str(ROOT), "status", "--porcelain"], capture_output=True, text=True).stdout
        self.assertEqual(before, after, "--check-only writes nothing")
        return run

    def test_a_lagging_pin_with_its_release_published_is_promotable(self) -> None:
        run = self.run_check(published=True)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertIn(RELEASE, run.stdout)

    def test_a_lagging_pin_without_its_release_is_refused_without_waiting(self) -> None:
        run = self.run_check(published=False)
        self.assertEqual(run.returncode, 1, run.stdout + run.stderr)

    def test_rev_without_check_only_pins_nothing(self) -> None:
        run = subprocess.run(["bash", str(SCRIPT), "--rev", STALE], capture_output=True, text=True)
        self.assertEqual(run.returncode, 2)


class WiringTest(unittest.TestCase):
    def test_promotion_asks_the_nightly_pin_step(self) -> None:
        text = REQUEST.read_text()
        body = text[text.index("ffi_pin_current() {"):]
        body = body[:body.index("\n}\n")]
        self.assertIn("nightly-app-ffi-tip-pin.sh", body)
        self.assertIn("--check-only", body)
        self.assertIn('--rev "$1"', body)

    def test_golden_compile_is_asked_before_the_ffi_pin(self) -> None:
        """The golden read is one cached status; the FFI pin walks two crate graphs (ask-5042ba4087).

        Most commits a busy tick refuses have no golden compile yet, and each paid for the FFI check first.
        """
        text = REQUEST.read_text()
        body = text[text.index("request() {"):]
        body = body[:body.index("\n}\n")]
        self.assertLess(body.index("golden_allows_promotion \"$1\""), body.index("ffi_pin_current \"$1\""))


class TreeKeyCacheTest(unittest.TestCase):
    """Every request call keyed each commit above nightly-next again; a tick asking ten commits did it ten times."""

    def test_every_tree_key_goes_through_the_cached_helper(self) -> None:
        text = REQUEST.read_text()
        helper = text[text.index("tree_key() {"):]
        helper = helper[:helper.index("\n}\n")]
        rest = text.replace(helper, "")
        calls = [l for l in rest.splitlines() if "cmux_tui_tree_key.py" in l and not l.lstrip().startswith("#")]
        self.assertEqual([l for l in calls if "git hash-object" not in l], [])

    def _run(self, cache: Path, repo: Path, sha: str) -> str:
        text = REQUEST.read_text()
        start = text.index('tree_key_cache=""')
        end = text.index("\n}\n", text.index("tree_key() {")) + 3
        script = f'repo_root={repo}\n' + text[start:end] + f'tree_key {sha}\n'
        run = subprocess.run(["bash", "-c", script], capture_output=True, text=True, cwd=repo,
                             env={**os.environ, "GH_TICK_CACHE": str(cache)})
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout.strip()

    def test_a_key_is_computed_once_per_commit_and_key_script(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            repo, cache, count = tmp_path / "repo", tmp_path / "cache", tmp_path / "count"
            (repo / "scripts/ci").mkdir(parents=True)
            key_script = repo / "scripts/ci/cmux_tui_tree_key.py"
            key_script.write_text(f"open({str(count)!r}, 'a').write('x')\nprint('a' * 40)\n")
            sha = "1" * 40
            self.assertEqual(self._run(cache, repo, sha), "a" * 40)
            self.assertEqual(self._run(cache, repo, sha), "a" * 40)
            self.assertEqual(count.read_text(), "x")
            # A key script that keys differently reads none of the old one's answers.
            key_script.write_text(f"open({str(count)!r}, 'a').write('x')\nprint('b' * 40)\n")
            self.assertEqual(self._run(cache, repo, sha), "b" * 40)
            self.assertEqual(count.read_text(), "xx")


class TipPinDeepenTests(unittest.TestCase):
    def test_a_shallow_checkout_deepens_only_its_own_commit(self) -> None:
        """A whole-remote deepen fetches every branch: 40-64 min in the golden compile (2026-12-06)."""
        lines = [l.strip() for l in SCRIPT.read_text(encoding="utf-8").splitlines() if ("--deepen" in l or "--shallow-since" in l) and not l.strip().startswith("#")]
        self.assertTrue(lines, "the tip-pin script no longer deepens a shallow checkout")
        for line in lines:
            self.assertRegex(line, r'(--deepen=\d+|--shallow-since="\$1") "\$remote" "\$(tip|\(git rev-parse "\$rev"\))"', line)


if __name__ == "__main__":
    unittest.main()
