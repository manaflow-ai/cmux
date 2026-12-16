"""pin-cmux-tui.sh memoizes tree keys in CMUX_TUI_TREE_KEY_CACHE (set by scripts/reload.sh).

A reload computed the same keys about ten times; the cache must return exactly what the key
script returns, be addressed by commit, key-script blob and inputs-list blob, never keep a
failure, and stay off when the variable is unset.
"""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PIN = ROOT / "scripts/cmux-next/pin-cmux-tui.sh"
KEY_PY = ROOT / "scripts/ci/cmux_tui_tree_key.py"


def git(*args):
    return subprocess.run(["git", "-C", str(ROOT), *args], check=True, capture_output=True, text=True).stdout.strip()


class TreeKeyMemo(unittest.TestCase):
    def run_pin(self, cache, *args):
        env = dict(os.environ)
        env.pop("CMUX_TUI_TREE_KEY_CACHE", None)
        if cache is not None:
            env["CMUX_TUI_TREE_KEY_CACHE"] = cache
        return subprocess.run(["bash", str(PIN), "key", *args], cwd=ROOT, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)

    def test_cached_keys_match_the_script_and_are_addressed_by_commit_and_blobs(self):
        head = git("rev-parse", "HEAD")
        tag = git("hash-object", str(KEY_PY), str(ROOT / "scripts/cmux-next/cmux-tui-tree-inputs.txt")).replace("\n", "-") + "-"
        with tempfile.TemporaryDirectory() as cache:
            for version in ("v2", "v2-legacy", "v1"):
                want = subprocess.run(["python3", str(KEY_PY), "--version", version, head], cwd=ROOT,
                                      capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL).stdout.strip()
                miss = self.run_pin(cache, "--version", version)
                entry = Path(cache) / f"{tag}{version}-{head}"
                self.assertEqual(entry.read_text().strip(), want)
                hit = self.run_pin(cache, "--version", version)
                self.assertEqual((miss.returncode, miss.stdout.strip()), (0, want))
                self.assertEqual((hit.returncode, hit.stdout.strip()), (0, want))
            # A damaged entry is recomputed, not trusted.
            entry = Path(cache) / f"{tag}v2-{head}"
            entry.write_text("not-a-key\n")
            again = self.run_pin(cache)
            self.assertEqual(again.stdout.strip(), entry.read_text().strip())
            self.assertRegex(again.stdout.strip(), r"^[0-9a-f]{40}$")

    def test_failures_match_uncached_and_are_not_kept(self):
        with tempfile.TemporaryDirectory() as cache:
            cached = self.run_pin(cache, "--rev", "no-such-rev-for-memo-test")
            plain = self.run_pin(None, "--rev", "no-such-rev-for-memo-test")
            self.assertNotEqual(cached.returncode, 0)
            self.assertEqual((cached.returncode, cached.stdout), (plain.returncode, plain.stdout))
            self.assertEqual([p for p in os.listdir(cache) if not p.startswith(".")], [])

    def test_unset_or_empty_cache_writes_nothing(self):
        with tempfile.TemporaryDirectory() as home:
            for value in (None, ""):
                out = self.run_pin(value)
                self.assertEqual(out.returncode, 0, out.stderr)
            self.assertEqual(os.listdir(home), [])

    def test_reload_sets_the_cache_only_when_the_caller_did_not(self):
        text = (ROOT / "scripts/reload.sh").read_text()
        self.assertIn('[[ -z "${CMUX_TUI_TREE_KEY_CACHE+x}" ]]', text)
        self.assertIn('export CMUX_TUI_TREE_KEY_CACHE="$cmux_tui_key_cache/cmux-tui-tree-keys"', text)


if __name__ == "__main__":
    unittest.main()
