#!/usr/bin/env python3
"""Tests for scripts/ci/closest-cache: closest-ancestor pick, path guard, kept DEST, gc order, never-fail pick."""
from __future__ import annotations

import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HERE = Path(__file__).resolve().parent
# CI's /tmp is ext4 (no reflink): the selection logic is what these test, so a plain copy stands in for the clone.
os.environ.setdefault("CLOSEST_CACHE_ALLOW_COPY", "1")
loader = importlib.machinery.SourceFileLoader("closest_cache", str(HERE / "closest-cache"))
spec = importlib.util.spec_from_loader("closest_cache", loader)
cc = importlib.util.module_from_spec(spec)
loader.exec_module(cc)


def sh(cwd: Path, *argv: str) -> str:
    env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t"}
    return subprocess.run(argv, cwd=cwd, check=True, capture_output=True, text=True, env=env).stdout.strip()


class ClosestCacheTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="cc-test-"))
        self.repo = self.tmp / "src"
        self.repo.mkdir()
        sh(self.repo, "git", "init", "-q", "-b", "main")
        self.shas = []
        for i in range(6):
            (self.repo / "f").write_text(str(i))
            sh(self.repo, "git", "add", "f")
            sh(self.repo, "git", "commit", "-q", "-m", f"c{i}")
            self.shas.append(sh(self.repo, "git", "rev-parse", "HEAD"))
        sh(self.repo, "git", "update-ref", "refs/remotes/origin/main", self.shas[-1])
        self.root = self.tmp / "snaps"
        self.dest = self.tmp / "dd"

    def tearDown(self):
        subprocess.run(["rm", "-rf", str(self.tmp)])

    def run_cc(self, *argv: str) -> dict:
        import contextlib
        import io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = cc.main(["--root", str(self.root), *argv, "--json"])
        self.assertEqual(rc, 0, out.getvalue())
        return json.loads(out.getvalue())

    def build(self, sha: str, content: str) -> None:
        self.dest.mkdir(exist_ok=True)
        (self.dest / "out.o").write_text(content)

    def store(self, sha: str, ns: str = "trusted", **kw) -> dict:
        self.build(sha, f"built {sha}")
        extra = [f"--{k.replace('_', '-')}={v}" for k, v in kw.items()]
        return self.run_cc("store", "--kind", "dd", "--ns", ns, "--src", str(self.dest), "--repo", str(self.repo),
                           "--head", sha, *extra)

    def pick(self, head: str, ns: str = "trusted", dest=None) -> dict:
        return self.run_cc("pick", "--kind", "dd", "--ns", ns, "--dest", str(dest or self.dest),
                           "--repo", str(self.repo), "--head", head)

    def side_commit(self) -> str:
        sh(self.repo, "git", "checkout", "-q", "-b", "side", self.shas[4])
        (self.repo / "g").write_text("x")
        sh(self.repo, "git", "add", "g")
        sh(self.repo, "git", "commit", "-q", "-m", "side")
        side = sh(self.repo, "git", "rev-parse", "HEAD")
        sh(self.repo, "git", "checkout", "-q", "main")
        return side

    def test_picks_closest_ancestor(self):
        self.store(self.shas[1])
        self.store(self.shas[3])
        subprocess.run(["rm", "-rf", str(self.dest)])
        r = self.pick(self.shas[5])
        self.assertTrue(r["hit"], r)
        self.assertEqual(r["snapshot"], self.shas[3])
        self.assertEqual(r["distance"], 2)
        self.assertEqual((self.dest / "out.o").read_text(), f"built {self.shas[3]}")
        self.assertEqual(json.loads((self.dest / cc.MARKER).read_text())["sha"], self.shas[3])

    def test_prefers_ancestor_over_closer_sibling(self):
        self.store(self.shas[0])
        side = self.side_commit()
        self.store(side, ns="pr-7")
        subprocess.run(["rm", "-rf", str(self.dest)])
        r = self.pick(self.shas[5], ns="pr-7")
        self.assertEqual(r["snapshot"], self.shas[0])  # 5 behind but an ancestor beats 2 apart
        self.assertTrue(r["ancestor"])

    def test_sibling_when_no_ancestor(self):
        side = self.side_commit()
        self.store(side, ns="pr-7")
        subprocess.run(["rm", "-rf", str(self.dest)])
        r = self.pick(self.shas[5], ns="pr-7")
        self.assertTrue(r["hit"])
        self.assertFalse(r["ancestor"])
        self.assertEqual(r["distance"], 2)

    def test_other_dest_is_not_used(self):
        self.store(self.shas[2])
        r = self.pick(self.shas[5], dest=self.tmp / "elsewhere")
        self.assertFalse(r["hit"])
        self.assertEqual(r["candidates"], 0)

    def test_keeps_dest_when_it_is_closer(self):
        self.store(self.shas[1])
        self.store(self.shas[4])  # DEST's marker now says shas[4]
        (self.dest / "out.o").write_text("local edits")
        # remove the shas[4] snapshot so the best snapshot is shas[1]
        subprocess.run(["rm", "-rf", str(self.root / "dd" / "trusted" / cc.snapshot_name(self.shas[4], str(self.dest), str(self.repo.resolve())))])
        r = self.pick(self.shas[5])
        self.assertFalse(r["hit"])
        self.assertTrue(r["kept_dest"])
        self.assertEqual((self.dest / "out.o").read_text(), "local edits")

    def test_gc_evicts_superseded_then_lru(self):
        for i in (0, 1, 2, 3):
            self.store(self.shas[i], keep=10)
            time.sleep(1.05)  # distinct created seconds
        r = self.run_cc("gc", "--kind", "dd", "--repo", str(self.repo), "--keep", "2")
        self.assertEqual(sorted(r["evicted"]), sorted(self.shas[0:2]))
        left = {s["sha"] for s in self.run_cc("list", "--kind", "dd")["snapshots"]}
        self.assertEqual(left, {self.shas[2], self.shas[3]})

    def test_gc_keeps_a_picked_older_snapshot(self):
        self.store(self.shas[0], keep=10)
        time.sleep(1.05)
        self.store(self.shas[3], keep=10)
        time.sleep(1.05)
        self.store(self.shas[4], keep=10)
        # a PR based at shas[0] picks shas[0] after the newer ones exist: it is not superseded
        meta_path = self.root / "dd" / "trusted" / cc.snapshot_name(self.shas[0], str(self.dest), str(self.repo.resolve())) / cc.META
        meta = json.loads(meta_path.read_text())
        meta["last_used"] = int(time.time()) + 5
        meta_path.write_text(json.dumps(meta))
        r = self.run_cc("gc", "--kind", "dd", "--repo", str(self.repo), "--keep", "2")
        self.assertEqual(r["evicted"], [self.shas[3]])

    def test_pick_never_fails(self):
        r = self.run_cc("pick", "--kind", "dd", "--ns", "trusted", "--dest", str(self.dest),
                        "--repo", str(self.tmp / "nope"), "--head", "deadbeef")
        self.assertFalse(r["hit"])
        self.assertIn("error", r["reason"])

    def test_store_is_idempotent(self):
        self.store(self.shas[2])
        r = self.store(self.shas[2])
        self.assertFalse(r["stored"])
        self.assertEqual(r["reason"], "already stored")

    def test_same_commit_can_seed_multiple_build_slots(self):
        sha = self.shas[-1]
        first = self.dest
        self.assertTrue(self.store(sha)["stored"])
        self.dest = self.tmp / "dd-second"
        self.assertTrue(self.store(sha)["stored"])
        rows = self.run_cc("list", "--kind", "dd")["snapshots"]
        self.assertEqual({s["built_path"] for s in rows}, {str(first), str(self.dest)})
        for slot in (first, self.dest):
            subprocess.run(["rm", "-rf", str(slot)], check=True)
            result = self.pick(sha, dest=slot)
            self.assertTrue(result["hit"], result)
            self.assertEqual(result["candidates"], 1)
            self.assertEqual((slot / "out.o").read_text(), f"built {sha}")

    def test_same_commit_and_build_path_can_seed_multiple_checkouts(self):
        sha = self.shas[-1]
        first = self.repo
        self.assertTrue(self.store(sha)["stored"])
        second = self.tmp / "second-src"
        sh(self.tmp, "git", "clone", "-q", str(first), str(second))
        self.repo = second
        self.assertTrue(self.store(sha)["stored"])
        rows = self.run_cc("list", "--kind", "dd")["snapshots"]
        self.assertEqual({s["src_path"] for s in rows}, {str(first.resolve()), str(second.resolve())})
        for checkout in (first, second):
            self.repo = checkout
            subprocess.run(["rm", "-rf", str(self.dest)], check=True)
            result = self.pick(sha)
            self.assertTrue(result["hit"], result)
            self.assertEqual(result["candidates"], 1)

    def test_legacy_commit_only_snapshot_remains_readable(self):
        sha = self.shas[-1]
        self.store(sha)
        ns = self.root / "dd" / "trusted"
        (ns / cc.snapshot_name(sha, str(self.dest), str(self.repo.resolve()))).rename(ns / sha)
        subprocess.run(["rm", "-rf", str(self.dest)], check=True)
        self.assertTrue(self.pick(sha)["hit"])

    def test_existing_snapshot_refreshes_live_build_marker(self):
        sha = self.shas[-1]
        self.store(sha)
        (self.dest / cc.MARKER).unlink()
        self.assertFalse(self.store(sha)["stored"])
        marker = json.loads((self.dest / cc.MARKER).read_text())
        self.assertEqual(marker["sha"], sha)
        self.assertEqual(marker["origin"], "build")

    def test_trusted_store_refuses_a_pr_head(self):
        side = self.side_commit()
        self.build(side, "x")
        import contextlib, io
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            rc = cc.main(["--root", str(self.root), "store", "--kind", "dd", "--ns", "trusted", "--src", str(self.dest),
                          "--repo", str(self.repo), "--head", side])
        self.assertEqual(rc, 1)
        self.assertIn("no trusted ref", err.getvalue())

    def test_trusted_pick_never_reads_a_pr_snapshot(self):
        side = self.side_commit()
        self.store(side, ns="pr-7")
        subprocess.run(["rm", "-rf", str(self.dest)])
        self.assertFalse(self.pick(side)["hit"])          # trusted reader: PR snapshots invisible
        self.assertFalse(self.pick(side, ns="pr-8")["hit"])  # another PR: invisible
        self.assertTrue(self.pick(side, ns="pr-7")["hit"])   # its own PR: visible

    def test_replays_unchanged_input_times(self):
        sh(self.repo, "git", "checkout", "-q", self.shas[3])
        (self.repo / "keep").write_text("k")  # untracked: ignored
        old = 1_600_000_000_000_000_000
        os.utime(self.repo / "f", ns=(old, old))
        self.store(self.shas[3])
        # a checkout rewrites f (same content as at shas[3]) with a new time
        (self.repo / "f").write_text("3")
        subprocess.run(["rm", "-rf", str(self.dest)])
        r = self.pick(self.shas[3])
        self.assertTrue(r["hit"])
        self.assertEqual(r["inputs"]["restored"], 1)
        self.assertEqual(os.stat(self.repo / "f").st_mtime_ns, old)
        # a changed input keeps its new time
        sh(self.repo, "git", "checkout", "-q", self.shas[5])
        before = os.stat(self.repo / "f").st_mtime_ns
        subprocess.run(["rm", "-rf", str(self.dest)])
        r = self.pick(self.shas[5])
        self.assertEqual(r["inputs"]["changed"], 1)
        self.assertEqual(os.stat(self.repo / "f").st_mtime_ns, before)


if __name__ == "__main__":
    unittest.main()
