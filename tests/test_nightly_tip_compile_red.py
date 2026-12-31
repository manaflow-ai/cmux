#!/usr/bin/env python3
"""request-nightly-next.sh: a known compile red holds every descendant that has not touched the failing file.

Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to fail fast and loud".
2026-12-12: #81243 (e7423e0d) broke the CEF shim's Release compile at 21:43Z; 7448f6b4's golden compile failed on
it at 22:46Z, and the tick still promoted six newer commits whose own golden compiles were superseded (no verdict),
until the fix f3e6b583 at 00:06Z. 2026-12-13: #81610 broke optchat-chief, which no pre-nightly compile builds; six
nightlies failed at the bundle step, one after another, until e840539a touched the Chief at 02:44Z.
"""
from __future__ import annotations

import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
REQUEST = ROOT / "scripts/cmux-next/request-nightly-next.sh"

FAKE_GH = """#!/usr/bin/env bash
# gh api repos/o/r/commits/<sha>/statuses?per_page=100 --jq EXPR, answered from $STATUSES/<sha>.json
sha="${2#repos/o/r/commits/}"; sha="${sha%%/*}"
echo "$sha" >> "$STATUSES/reads"
f="$STATUSES/$sha.json"; [[ -s "$f" ]] || f=/dev/null
{ [[ -s "$f" ]] && cat "$f" || echo '[]'; } | jq -r "$4"
"""


def git(repo: Path, *args: str) -> str:
    return subprocess.run(["git", *args], cwd=repo, check=True, capture_output=True, text=True,
                          env={**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t",
                               "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}).stdout.strip()


def commit(repo: Path, path: str, text: str) -> str:
    (repo / path).parent.mkdir(parents=True, exist_ok=True)
    (repo / path).write_text(text)
    git(repo, "add", "-A")
    git(repo, "commit", "-qm", path)
    return git(repo, "rev-parse", "HEAD")


class RedAncestorHoldTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.repo, self.statuses, self.bin = base / "repo", base / "statuses", base / "bin"
        for d in (self.repo, self.statuses, self.bin):
            d.mkdir()
        (self.bin / "gh").write_text(FAKE_GH)
        (self.bin / "gh").chmod(0o755)
        git(self.repo, "init", "-q")
        self.base = commit(self.repo, "Packages/CEFShim/src/browser_host_main.mm", "ok\n")
        commit(self.repo, "Native/OptChat/optchat-chief/src/machine_limits.rs", "ok\n")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def status(self, sha: str, context: str, state: str, description: str = "") -> None:
        f = self.statuses / f"{sha}.json"
        rows = json.loads(f.read_text()) if f.exists() else []
        rows.insert(0, {"context": context, "state": state, "description": description})
        f.write_text(json.dumps(rows))

    def holds(self, sha: str, promoted: str, cache: Path | None = None) -> tuple[bool, str]:
        text = REQUEST.read_text()
        block = text[text.index("TIP_RED_CONTEXT="):text.index('golden_reason=""')]
        script = ("set -euo pipefail\nrepo=o/r\npromoted=" + promoted + "\n" + block
                  + f'if red_ancestor_holds {sha}; then echo "HELD $red_hold_reason"; else echo FREE; fi\n')
        env = {**os.environ, "PATH": f"{self.bin}:{os.environ['PATH']}", "STATUSES": str(self.statuses)}
        if cache:
            env["GH_TICK_CACHE"] = str(cache)
        run = subprocess.run(["bash", "-c", script], cwd=self.repo, capture_output=True, text=True, env=env)
        self.assertEqual(run.returncode, 0, run.stderr)
        return run.stdout.startswith("HELD"), run.stdout.strip()

    def test_a_golden_red_holds_descendants_with_no_verdict_until_the_file_is_touched(self) -> None:
        promoted = git(self.repo, "rev-parse", "HEAD")
        broke = commit(self.repo, "Packages/CEFShim/src/browser_host_main.mm", "broken\n")
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure",
                    "Packages/CEFShim/src/browser_host_main.mm:132:3: error: no matching function for call to 'CefPostDelayedTask'")
        bystander = commit(self.repo, "docs/b.md", "b\n")
        held, why = self.holds(bystander, promoted)
        self.assertTrue(held, why)
        self.assertIn(red[:12], why)
        self.assertIn("Packages/CEFShim/src", why)
        fix = commit(self.repo, "Packages/CEFShim/src/browser_host_main.mm", "fixed\n")
        self.assertEqual(self.holds(fix, promoted), (False, "FREE"))
        after = commit(self.repo, "docs/c.md", "c\n")
        self.assertEqual(self.holds(after, promoted)[0], False)
        self.assertTrue(broke)

    def test_a_golden_success_nearer_than_the_red_ends_it(self) -> None:
        promoted = git(self.repo, "rev-parse", "HEAD")
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure", "Packages/CEFShim/src/browser_host_main.mm:1:1: error: x")
        green = commit(self.repo, "docs/b.md", "b\n")
        self.status(green, "nightly-golden/compile", "success", "compiled")
        self.assertFalse(self.holds(commit(self.repo, "docs/c.md", "c\n"), promoted)[0])

    def test_a_nightly_red_on_nightly_next_holds_until_the_crate_file_is_touched(self) -> None:
        promoted = commit(self.repo, "docs/a.md", "a\n")
        self.status(promoted, "nightly-next/tip-compile-red", "failure",
                    "Native/OptChat/optchat-chief/src/machine_limits.rs:124:18: error[E0609]: no field `load1`")
        golden = commit(self.repo, "docs/b.md", "b\n")
        # The golden compile does not build the bundled crates: its green does not clear a bundle red.
        self.status(golden, "nightly-golden/compile", "success", "compiled")
        held, why = self.holds(commit(self.repo, "docs/c.md", "c\n"), promoted)
        self.assertTrue(held, why)
        self.assertIn("machine_limits.rs", why)
        fix = commit(self.repo, "Native/OptChat/optchat-chief/src/machine_limits.rs", "fixed\n")
        self.assertFalse(self.holds(fix, promoted)[0])

    def test_a_red_that_names_no_repo_file_holds_only_its_own_commit(self) -> None:
        promoted = git(self.repo, "rev-parse", "HEAD")
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure", "/Users/x/cache/cef.h:1:1: error: static assertion failed")
        self.assertFalse(self.holds(commit(self.repo, "docs/b.md", "b\n"), promoted)[0])

    def test_reds_below_nightly_next_are_not_read(self) -> None:
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure", "Packages/CEFShim/src/browser_host_main.mm:1:1: error: x")
        promoted = commit(self.repo, "docs/b.md", "b\n")
        self.assertFalse(self.holds(commit(self.repo, "docs/c.md", "c\n"), promoted)[0])

    def test_a_tick_reads_each_commit_once(self) -> None:
        promoted = git(self.repo, "rev-parse", "HEAD")
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure", "Packages/CEFShim/src/browser_host_main.mm:1:1: error: x")
        walk = [commit(self.repo, f"docs/{i}.md", "x\n") for i in range(6)]
        cache = Path(self.tmp.name) / "cache"
        # The tick's one read of the walk (promoted..tip) leaves status/<sha>.json for each walked commit.
        (cache / "status").mkdir(parents=True)
        for sha in git(self.repo, "rev-list", f"{promoted}..HEAD").split():
            (cache / "status" / f"{sha}.json").write_text("[]")
        for sha in reversed(walk):  # the tick walks newest first
            self.assertTrue(self.holds(sha, promoted, cache)[0])
        reads = (self.statuses / "reads").read_text().split()
        self.assertEqual(len(reads), len(set(reads)), reads)

    def test_a_tick_does_not_read_commits_outside_its_walk(self) -> None:
        promoted = git(self.repo, "rev-parse", "HEAD")
        red = commit(self.repo, "docs/a.md", "a\n")
        self.status(red, "nightly-golden/compile", "failure", "Packages/CEFShim/src/browser_host_main.mm:1:1: error: x")
        tip = commit(self.repo, "docs/b.md", "b\n")
        cache = Path(self.tmp.name) / "cache"
        (cache / "status").mkdir(parents=True)
        (cache / "status" / f"{tip}.json").write_text("[]")
        # red is not in the walk's read: no REST read, no verdict, so nothing holds tip.
        self.assertFalse(self.holds(tip, promoted, cache)[0])
        self.assertNotIn(red, (self.statuses / "reads").read_text().split())

    def test_off_switch(self) -> None:
        promoted = commit(self.repo, "docs/a.md", "a\n")
        self.status(promoted, "nightly-next/tip-compile-red", "failure", "docs/a.md:1:1: error: x")
        os.environ["NIGHTLY_NEXT_RED_HOLD"] = "0"
        try:
            self.assertFalse(self.holds(commit(self.repo, "docs/b.md", "b\n"), promoted)[0])
        finally:
            del os.environ["NIGHTLY_NEXT_RED_HOLD"]


class WiringTest(unittest.TestCase):
    def test_request_asks_the_red_hold_before_the_ffi_pin(self) -> None:
        body = REQUEST.read_text()
        body = body[body.index("request() { # <sha>"):]
        self.assertLess(body.index('red_ancestor_holds "$1"'), body.index('ffi_pin_current "$1"'))


if __name__ == "__main__":
    unittest.main()
