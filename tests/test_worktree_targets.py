#!/usr/bin/env python3
"""scripts/cmux_worktree.py targets frees the Cargo target folders of checkouts whose branch is done.

On 2026-12-06 agent worktrees' cmux-tui targets (22-60 GB each) filled a person's Mac twice, down to
151 MB, and people deleted them by hand. A target is regenerable, but never one an agent is using:
`targets` frees only a checkout whose HEAD landed or whose pull request merged or closed at HEAD, that
no process works in, that nobody used for N hours and whose cargo lock nobody holds, and it deletes
only the target folder. `add` runs it in the background, at most every few hours.
"""

from __future__ import annotations

import fcntl
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "scripts" / "cmux_worktree.py"
GITHUB = "https://github.com/acme/cmux.git"

_spec = importlib.util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
git_fixture_env = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(git_fixture_env)


def git(cwd: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(cwd), *args], text=True, capture_output=True, check=True,
                          env=git_fixture_env.fixture_env()).stdout.strip()


def age(path: Path, hours: float) -> None:
    when = time.time() - hours * 3600
    for item in [path, *path.rglob("*")]:
        os.utime(item, (when, when), follow_symlinks=False)


class Farm:
    """A clone with worktrees beside it, an origin that looks like GitHub, and a fake gh that answers per branch."""

    def __init__(self, tmp: Path):
        self.tmp = tmp
        self.farm = tmp / "farm"
        self.repo = self.farm / "main"
        self.origin = tmp / "origin.git"
        self.seed = tmp / "cache" / "seed"
        self.bin = tmp / "bin"
        self.prs: dict = {}
        git_fixture_env.init_repo(self.origin, "--bare", "-q")
        git_fixture_env.init_repo(self.repo, "-q", "-b", "main")
        for key, value in (("user.email", "t@example.com"), ("user.name", "t"), ("core.hooksPath", "/dev/null")):
            git(self.repo, "config", key, value)
        (self.repo / "cmux-tui").mkdir()
        (self.repo / "cmux-tui" / "Cargo.lock").write_text("# lock\n")
        (self.repo / ".gitignore").write_text("target/\n")
        git(self.repo, "add", "-A")
        git(self.repo, "commit", "-qm", "base")
        git(self.repo, "remote", "add", "origin", str(self.origin))
        git(self.repo, "push", "-q", "origin", "main")
        git(self.repo, "fetch", "-q", "origin")
        # From here on origin "is" GitHub: nothing fetches again, and gh is the fake below.
        git(self.repo, "config", "remote.origin.url", GITHUB)
        self.bin.mkdir()
        gh = self.bin / "gh"
        gh.write_text("#!/usr/bin/env python3\n"
                      "import json, sys\n"
                      f"prs = json.load(open({str(tmp / 'prs.json')!r}))\n"
                      "args = sys.argv[1:]\n"
                      "print(json.dumps(prs.get(args[args.index('--head') + 1], [])))\n")
        gh.chmod(0o755)
        self.write_prs()

    def write_prs(self) -> None:
        (self.tmp / "prs.json").write_text(json.dumps(self.prs))

    def worktree(self, name: str, commit: bool = False) -> Path:
        path = self.farm / name
        git(self.repo, "worktree", "add", "-q", "-b", name, str(path), "origin/main")
        if commit:
            (path / f"{name}.txt").write_text("work\n")
            git(path, "add", "-A")
            git(path, "commit", "-qm", name)
        return path

    def head(self, path: Path) -> str:
        return git(path, "rev-parse", "HEAD")

    def target(self, checkout: Path, hours_old: float = 48) -> Path:
        target = checkout / "cmux-tui" / "target"
        (target / "debug" / "incremental" / "acpmux-1").mkdir(parents=True)
        (target / "debug" / ".fingerprint").mkdir()
        (target / "CACHEDIR.TAG").write_text("Signature: 8a477f597d28d172789f06886806bc55\n")
        (target / "debug" / ".cargo-lock").write_text("")
        (target / "debug" / "incremental" / "acpmux-1" / "query-cache.bin").write_bytes(b"x" * 65536)
        age(target, hours_old)
        gdir = Path(git(checkout, "rev-parse", "--path-format=absolute", "--git-dir"))
        for name in ("index", "HEAD", "logs/HEAD"):
            if (gdir / name).exists():
                when = time.time() - hours_old * 3600
                os.utime(gdir / name, (when, when))
        return target

    def env(self, **extra) -> dict:
        env = git_fixture_env.fixture_env()
        env["PATH"] = os.pathsep.join([str(self.bin), env.get("PATH", "/usr/bin:/bin")])
        env["CMUX_WORKTREE_TARGETS_GC"] = "0"
        env.update(extra)
        return env

    def tool(self, *args: str, **env) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(TOOL), "-C", str(self.repo), "--seed-dir", str(self.seed),
                               *args], text=True, capture_output=True, env=self.env(**env), timeout=120)

    def verdicts(self, *args: str) -> dict:
        result = self.tool("targets", "--json", "--landing", "origin/main", *args)
        if result.returncode != 0:
            raise AssertionError(result.stderr)
        return {Path(e["checkout"]).name: e for e in json.loads(result.stdout)}


class TargetsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.f = Farm(Path(self.temp.name).resolve())

    def test_frees_only_done_idle_unused_checkouts_and_only_their_target(self) -> None:
        f = self.f
        landed = f.worktree("landed")
        merged = f.worktree("merged", commit=True)
        closed = f.worktree("closed", commit=True)
        open_pr = f.worktree("open-pr", commit=True)
        after = f.worktree("after-pr", commit=True)
        no_pr = f.worktree("no-pr", commit=True)
        recent = f.worktree("recent", commit=True)
        f.prs = {
            "merged": [{"number": 11, "state": "MERGED", "headRefOid": f.head(merged)}],
            "closed": [{"number": 12, "state": "CLOSED", "headRefOid": f.head(closed)}],
            "open-pr": [{"number": 13, "state": "OPEN", "headRefOid": f.head(open_pr)}],
            "after-pr": [{"number": 14, "state": "MERGED", "headRefOid": git(after, "rev-parse", "HEAD~1")}],
            "recent": [{"number": 15, "state": "MERGED", "headRefOid": f.head(recent)}],
        }
        f.write_prs()
        (after / "after.txt").write_text("more\n")
        git(after, "add", "-A")
        git(after, "commit", "-qm", "after the PR")
        (merged / "notes.md").write_text("untracked, kept\n")
        targets = {path.name: f.target(path) for path in (landed, merged, closed, open_pr, after, no_pr)}
        targets["recent"] = f.target(recent, hours_old=0.5)

        listed = f.verdicts()
        expect = {"landed": "free", "merged": "free", "closed": "free", "open-pr": "keep", "after-pr": "keep",
                  "no-pr": "keep", "recent": "keep"}
        self.assertEqual({name: listed[name]["verdict"] for name in expect}, expect, listed)
        self.assertIn("PR #11 merged", listed["merged"]["reason"])
        self.assertIn("PR #13 is open", listed["open-pr"]["reason"])
        self.assertIn("commits after PR #14", listed["after-pr"]["reason"])
        self.assertIn("used 0.", listed["recent"]["reason"])
        self.assertGreater(listed["landed"]["bytes"], 0)
        self.assertTrue(all(t.exists() for t in targets.values()), "listing deleted a target")

        applied = f.verdicts("--apply")
        for name in ("landed", "merged", "closed"):
            self.assertEqual(applied[name]["verdict"], "freed", applied[name])
            self.assertFalse(targets[name].exists(), name)
            self.assertTrue((f.farm / name / "cmux-tui" / "Cargo.lock").exists(), "a tracked file went")
        self.assertEqual((merged / "notes.md").read_text(), "untracked, kept\n")
        for name in ("open-pr", "after-pr", "no-pr", "recent"):
            self.assertTrue(targets[name].exists(), name)
        self.assertEqual(git(merged, "status", "--porcelain"), "?? notes.md")
        self.assertIn(str(merged), git(f.repo, "worktree", "list"), "a worktree went")

    def test_a_checkout_a_process_works_in_is_kept(self) -> None:
        f = self.f
        busy = f.worktree("busy")
        target = f.target(busy)
        sleeper = subprocess.Popen(["sleep", "60"], cwd=busy / "cmux-tui")
        self.addCleanup(lambda: (sleeper.kill(), sleeper.wait()))
        verdict = f.verdicts("--apply")["busy"]
        self.assertEqual(verdict["verdict"], "keep")
        self.assertIn("in use", verdict["reason"])
        self.assertIn(str(sleeper.pid), verdict["reason"])
        self.assertTrue(target.exists())

    def test_a_target_cargo_is_building_in_is_kept(self) -> None:
        f = self.f
        building = f.worktree("building")
        target = f.target(building)
        fd = os.open(target / "debug" / ".cargo-lock", os.O_RDWR)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX)
        age(target, 48)
        # The holder is this test process, whose cwd is elsewhere: only the lock stands in the way.
        verdict = f.verdicts("--apply")["building"]
        self.assertEqual(verdict["verdict"], "keep", verdict)
        self.assertIn("cargo is building", verdict["reason"])
        self.assertTrue((target / "debug" / "incremental").exists())

    def test_same_origin_checkouts_beside_the_clone_count_but_not_trunk_detached_or_the_main_one(self) -> None:
        f = self.f
        clone = f.farm / "standalone"
        trunk = f.farm / "trunk-clone"
        other = f.farm / "other-project"
        for path, url in ((clone, GITHUB), (trunk, GITHUB), (other, "https://github.com/acme/elsewhere.git")):
            subprocess.run(["git", "clone", "-q", "-b", "main", str(f.origin), str(path)], check=True, env=f.env())
            git(path, "config", "remote.origin.url", url)
            (path / "cmux-tui").mkdir(exist_ok=True)
        git(clone, "checkout", "-q", "-b", "feature")
        detached = f.farm / "detached"
        git(f.repo, "worktree", "add", "-q", "--detach", str(detached), "origin/main")
        f.target(f.repo)
        for path in (clone, trunk, other, detached):
            f.target(path)
        listed = f.verdicts()
        self.assertEqual(listed["standalone"]["verdict"], "free", listed["standalone"])
        self.assertEqual(listed["trunk-clone"]["verdict"], "keep")
        self.assertIn("on main itself", listed["trunk-clone"]["reason"])
        self.assertEqual(listed["detached"]["verdict"], "keep")
        self.assertNotIn("other-project", listed)
        self.assertNotIn("main", listed, "the main checkout is never looked at")

    def test_add_frees_done_targets_in_the_background_at_most_every_few_hours(self) -> None:
        f = self.f
        landed = f.worktree("landed")
        target = f.target(landed)
        added = f.tool("add", "-b", "fresh", str(f.farm / "fresh"), "origin/main", CMUX_WORKTREE_TARGETS_GC="1")
        self.assertEqual(added.returncode, 0, added.stderr)
        stamp = f.seed.with_name(f.seed.name + ".targets-gc")
        log = stamp.with_name(stamp.name + ".log")
        deadline = time.time() + 60
        while time.time() < deadline and "freed" not in (log.read_text() if log.exists() else ""):
            time.sleep(0.2)
        self.assertFalse(target.exists(), log.read_text() if log.exists() else "no log")
        self.assertTrue(stamp.exists())
        before = log.read_text()
        again = f.target(landed)
        f.tool("add", "-b", "fresh2", str(f.farm / "fresh2"), "origin/main", CMUX_WORKTREE_TARGETS_GC="1")
        time.sleep(1)
        self.assertTrue(again.exists(), "a second add within the interval ran it again")
        self.assertEqual(log.read_text(), before)


if __name__ == "__main__":
    unittest.main()
