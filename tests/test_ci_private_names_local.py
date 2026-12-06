#!/usr/bin/env python3
"""private_names_local.py answers the checker's per-file contents reads from git: REST reads per run drop from
1 + N (files page, one contents read per changed file) to 1 (the files page)."""
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest import mock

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

    def test_file_list_comes_from_git_not_rest(self):
        # run 46630106464 (2026-12-01): GET pulls/N/files was 403 on all three tokens past the read bound; a rerun
        # turned it green. With BASE_SHA set the list is the merge-base diff, and no REST read is made at all.
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "r"
            subprocess.run(["git", "init", "-q", str(repo)], check=True)
            git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@t"]
            (repo / "keep.txt").write_text("one\n")
            (repo / "old name.txt").write_text("same body\n" * 20)
            (repo / "gone.txt").write_text("bye\n")
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", "base"], check=True)
            base = subprocess.run([*git, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
            (repo / "keep.txt").write_text("one\nadded line\n")
            (repo / "new.txt").write_text("fresh\n")
            (repo / "gone.txt").unlink()
            (repo / "old name.txt").rename(repo / "new name.txt")
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", "head"], check=True)
            head = subprocess.run([*git, "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
            got = {f["filename"]: f for f in local.files_from_git(str(repo / ".git"), base, head)}
            self.assertEqual({k: v["status"] for k, v in got.items()},
                             {"keep.txt": "modified", "new.txt": "added", "gone.txt": "removed", "new name.txt": "renamed"})
            self.assertIn("+added line", got["keep.txt"]["patch"])
            self.assertIn("+fresh", got["new.txt"]["patch"])
            self.assertEqual(got["new name.txt"]["previous_filename"], "old name.txt")
            self.assertNotIn("patch", got["new name.txt"])  # a pure rename has no hunk
            self.assertIsNone(local.files_from_git(str(repo / ".git"), "", head))
            checker = Path(tmp) / "checker.py"
            checker.write_text(
                "def _get(path, token, raw=False, **kw):\n"
                "    raise AssertionError('REST read: ' + path)\n"
                "def main(argv):\n"
                "    files = _get('/repos/o/r/pulls/5/files?per_page=100&page=1', 't')\n"
                "    return 0 if len(files) == 4 else 1\n")
            with mock.patch.dict(os.environ, {"BASE_SHA": base}):
                before = local.REST_READS, local.GIT_READS
                local.REST_READS = local.GIT_READS = 0
                code = local.main([str(checker), str(repo / ".git"), head, "o/r", "5"])
                rest = local.REST_READS
                local.REST_READS, local.GIT_READS = before
            self.assertEqual((code, rest), (0, 0))

    def test_workflow_remote_is_not_origin(self):
        workflow = (SCRIPT.parent.parent.parent / ".github/workflows/private-names.yml").read_text()
        self.assertIn('remote add pr-head "https://github.com/', workflow)
        self.assertIn("--filter=blob:none pr-head", workflow)
        self.assertNotIn("remote add origin", workflow)


if __name__ == "__main__":
    unittest.main()
