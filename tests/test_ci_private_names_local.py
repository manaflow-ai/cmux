#!/usr/bin/env python3
"""private_names_local.py answers the checker's per-file contents reads from git: REST reads per run drop from
1 + N (files page, one contents read per changed file) to 1 (the files page)."""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location("git_fixture_env",
                                                           Path(__file__).resolve().parent / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SCRIPT = Path(__file__).resolve().parent.parent / "scripts/ci/private_names_local.py"
spec = importlib.util.spec_from_file_location("private_names_local", SCRIPT)
local = importlib.util.module_from_spec(spec)
spec.loader.exec_module(local)

CHECKER = '''
import urllib.parse
READS = []
FILES = %r
def _get(path, token, raw=False, **kw):
    READS.append(path)
    if "/files" in path:
        return [{"filename": f, "status": "modified"} for f in FILES]
    raise AssertionError("contents read went to REST: " + path)
def main(argv):
    for f in FILES:
        _get_ = globals()["_get"]
        data = _get_("/repos/o/r/contents/" + urllib.parse.quote(f) + "?ref=" + SHA, "t", raw=True)
        assert data == ("body of " + f).encode(), (f, data)
    _get_("/repos/o/r/pulls/5/files?per_page=100&page=1", "t")
    return 0
SHA = %r
'''


class PrivateNamesLocal(unittest.TestCase):
    def run_with(self, count: int):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "r.git"
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            names = [f"dir/file {i}.txt" for i in range(count)]
            for name in names:
                (repo / name).parent.mkdir(parents=True, exist_ok=True)
                (repo / name).write_text(f"body of {name}")
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", "x"], check=True)
            sha = subprocess.run([*git, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
            checker = Path(tmp) / "checker.py"
            checker.write_text(CHECKER % (names, sha))
            before = local.REST_READS, local.GIT_READS
            local.REST_READS = local.GIT_READS = 0
            code = local.main([str(checker), str(repo / ".git"), sha, "o/r", "5"])
            result = (code, local.REST_READS, local.GIT_READS)
            local.REST_READS, local.GIT_READS = before
            return result

    def test_contents_come_from_git(self):
        for count in (1, 6, 40):
            code, rest, git = self.run_with(count)
            self.assertEqual(code, 0)
            self.assertEqual(rest, 1, f"{count} files: only the files page is a REST read")
            self.assertEqual(git, count)

    def test_prefetch_uses_the_promisor_remote(self):
        # private-names.yml names its remote pr-head (the pool's git shim rewrites an origin of cmux into a fetch
        # without --depth or --filter); the batched blob fetch has to ask that remote, not origin.
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "h.git"
            git_fixture_env.init_repo(repo, "--bare")
            self.assertEqual(local.promisor_remote(str(repo)), "origin")
            subprocess.run(["git", "-C", str(repo), "remote", "add", "pr-head", "https://example.invalid/r.git"], check=True)
            subprocess.run(["git", "-C", str(repo), "config", "remote.pr-head.promisor", "true"], check=True)
            self.assertEqual(local.promisor_remote(str(repo)), "pr-head")

    def test_workflow_remote_is_not_origin(self):
        workflow = (SCRIPT.parent.parent.parent / ".github/workflows/private-names.yml").read_text()
        self.assertIn('remote add pr-head "https://github.com/', workflow)
        self.assertIn("--filter=blob:none pr-head", workflow)
        self.assertNotIn("remote add origin", workflow)


SUPERSEDE_CHECKER = '''
CHECKED = []
EVENT = %r
LIVE = %r
def event_pull_request(number, path=None, attempt=None):
    return EVENT
def _get(path, token, raw=False, **kw):
    if path == "/repos/o/r/pulls/5":
        return LIVE
    raise AssertionError("unexpected read: " + path)
def main(argv):
    CHECKED.append(argv)
    # The real checker reads the event's title and body: a private name there is a red.
    return 1 if "PRIVATE" in ((EVENT or {}).get("body") or "") + ((EVENT or {}).get("title") or "") else 0
'''


class SameHeadSupersede(unittest.TestCase):
    """2026-12-14: one commit's private-names ran 3-4 times (opened or synchronize, then a CI bot's and a review
    bot's body edits seconds later, each an `edited` event with changes.body). A run that starts after a newer
    title, body or base edit at the same head checks text the newer run checks again; it ends at once instead."""

    def run_checker(self, event, live):
        with tempfile.TemporaryDirectory() as tmp:
            checker = Path(tmp) / "checker.py"
            checker.write_text(SUPERSEDE_CHECKER % (event, live))
            loaded = []
            real_load = local.load

            def load(path):
                loaded.append(real_load(path))
                return loaded[-1]
            local.load = load
            try:
                code = local.main([str(checker), tmp, "a" * 40, "o/r", "5"])
            finally:
                local.load = real_load
            return code, loaded[0].CHECKED

    def pr(self, sha="a" * 40, title="t", body="b", base="feat-cmux-next"):
        return {"number": 5, "title": title, "body": body, "head": {"sha": sha}, "base": {"ref": base}}

    def test_a_newer_body_edit_at_the_same_head_skips_the_check(self):
        code, checked = self.run_checker(self.pr(body="b"), self.pr(body="b\n\nSummary by a review bot"))
        self.assertEqual(code, 0)
        self.assertEqual(checked, [], "a run superseded at the same head must not run the checker")

    def test_a_newer_title_or_base_edit_at_the_same_head_skips_the_check(self):
        for live in (self.pr(title="t2"), self.pr(base="main")):
            code, checked = self.run_checker(self.pr(), live)
            self.assertEqual((code, checked), (0, []))

    def test_the_newest_event_still_checks(self):
        code, checked = self.run_checker(self.pr(), self.pr())
        self.assertEqual((code, len(checked)), (0, 1))

    def test_an_edit_that_adds_a_private_name_is_checked_and_red(self):
        # The edit is its own newest event (event text == live text): it is checked, never skipped, and fails.
        edited = self.pr(body="b PRIVATE")
        code, checked = self.run_checker(edited, edited)
        self.assertEqual((code, len(checked)), (1, 1))
        # The run of the event before that edit is superseded; the edit's own run above carries the red.
        code, checked = self.run_checker(self.pr(body="b"), edited)
        self.assertEqual((code, checked), (0, []))

    def test_a_moved_head_is_not_a_same_head_supersede(self):
        code, checked = self.run_checker(self.pr(body="b"), self.pr(sha="c" * 40, body="other"))
        self.assertEqual(len(checked), 1)

    def test_an_unreadable_live_pull_request_checks(self):
        for live in (None, [], "x"):
            code, checked = self.run_checker(self.pr(), live)
            self.assertEqual(len(checked), 1)

    def test_a_missing_body_reads_as_empty(self):
        code, checked = self.run_checker(self.pr(body=None), self.pr(body=""))
        self.assertEqual(len(checked), 1)


if __name__ == "__main__":
    unittest.main()
