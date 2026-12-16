#!/usr/bin/env python3
"""cmux/public_scan.py: a hit whose line is already in public cmux at the same path (digits aside) is excused; a new
line, a line public elsewhere only, and a run with no public checkout still refuse."""
import runpy
import subprocess
import tempfile
import unittest
from pathlib import Path

S = runpy.run_path(str(Path(__file__).with_name("public_scan.py")), run_name="public_scan_test")


class Excused(unittest.TestCase):
    def setUp(self):
        self.pub = Path(tempfile.mkdtemp())
        (self.pub / "scripts/ci").mkdir(parents=True)
        (self.pub / "scripts/ci/a.py").write_text('HOST = "box-7"\n"counts": 3,\n')

    def test_same_line_same_path_is_excused(self):
        self.assertTrue(S["excused"]('HOST = "box-7"', S["public_lines"](self.pub, "scripts/ci/a.py")))

    def test_a_count_change_is_still_the_same_line(self):
        self.assertTrue(S["excused"]('"counts": 12,', S["public_lines"](self.pub, "scripts/ci/a.py")))

    def test_a_new_line_refuses(self):
        self.assertFalse(S["excused"]('HOST = "box-8x"', S["public_lines"](self.pub, "scripts/ci/a.py")))

    def test_another_path_refuses(self):
        self.assertFalse(S["excused"]('HOST = "box-7"', S["public_lines"](self.pub, "scripts/ci/b.py")))

    def test_no_public_checkout_refuses(self):
        self.assertFalse(S["excused"]('HOST = "box-7"', S["public_lines"](None, "scripts/ci/a.py")))


class StagedCopies(unittest.TestCase):
    def test_each_staged_copy_reads_its_public_test(self):
        self.assertEqual(S["public_path"]("staged/tests/test_x.py"), "tests/test_x.py")
        self.assertEqual(S["public_path"]("staged/tests/test_x.py.pr-76370.staged"), "tests/test_x.py")
        self.assertEqual(S["public_path"]("scripts/ci/a.py"), "scripts/ci/a.py")
        self.assertEqual(S["public_path"]("tests/a.staged"), "tests/a.staged")


class PrivateNames(unittest.TestCase):
    """cmux#78831 (2026-12-10): three comment lines synced from #3792 named a runner pool host that public cmux's
    private-names check (cmuxterm-hq tools/agent-guards/private_names.py) refuses, while this scan, which reads only
    public_body_guard and the fleet registry, passed them. --private-names FILE applies that list here too."""

    def setUp(self):
        d = Path(tempfile.mkdtemp())
        self.names = d / "private_names.py"
        self.names.write_text('import re\nMATCH = re.compile(r"pool-zz-\\d", re.I)\n')

    def test_a_private_name_line_is_a_hit(self):
        match = S["load_names"](self.names)
        self.assertEqual(S["name_hits"]("# both on pool-zz-2)", match), ["a private name (cmuxterm-hq private_names)"])

    def test_a_clean_line_is_not(self):
        self.assertEqual(S["name_hits"]("# both on one pool machine)", S["load_names"](self.names)), [])

    def test_no_list_reads_nothing(self):
        self.assertEqual(S["name_hits"]("# both on pool-zz-2)", None), [])

    def test_an_unreadable_list_refuses(self):
        with self.assertRaises(SystemExit):
            S["load_names"](self.names.with_name("missing.py"))


class HostShapes(unittest.TestCase):
    """cmux#78838: numbered aliases and runner labels the registry lacks reached public cmux through the pin."""

    def test_shapes(self):
        for line in ("glaeda-runner-cmux13-glaeda-3", "cmux67s-mac-mini-glaeda", "aws-m4pro-4"):
            self.assertTrue(S["HOST_SHAPES"].search(line), line)
        for line in ("glaeda-runner-host13-glaeda-3", "the cmux app", "cmux35"):
            self.assertFalse(S["HOST_SHAPES"].search(line), line)


class BatchBlobs(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.git("init", "-q", "-b", "main")

    def git(self, *args, inp=None):
        return subprocess.run(["git", "-C", str(self.repo), *args], input=inp,
                              capture_output=True, check=True).stdout

    def blob(self, data):
        return self.git("hash-object", "-w", "--stdin", inp=data).decode().strip()

    def test_duplicate_lines_share_checks_but_keep_each_path_and_location(self):
        from unittest.mock import Mock, patch

        public = self.repo / "public"
        for rel, text in (
            ("tools/public_body_guard.py", "# fixture\n"),
            ("vendor/leo-workspace/machines/fleet-registry.json", "{}\n"),
            ("cmux/tests/a.py", "same\nitem 1\nsame\nitem 1\n"),
            ("cmux/tests/b.py", "item 1\nsame\nitem 2\nitem 1\n"),
            ("public/tests/a.py", "item 1\n"),
        ):
            path = self.repo / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git("add", ".")
        self.git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "lines")
        sha = self.git("rev-parse", "HEAD").decode().strip()
        guard = Mock()
        guard.leaks.side_effect = lambda line, **kw: [line] if line.startswith("item ") else []
        counts = {}
        with patch.dict("sys.modules", public_body_guard=guard):
            hits = S["hits"](self.repo, sha, public, counts)
        self.assertEqual(hits, ["tests/b.py:1: item 1", "tests/b.py:3: item 2", "tests/b.py:4: item 1"])
        self.assertEqual(counts["excused"], 2)
        self.assertEqual(guard.leaks.call_count, 3)

        # Even the same commit may be checked with different rules in the next invocation.
        guard.leaks.side_effect = lambda line, **kw: ["changed"] if line == "same" else []
        with patch.dict("sys.modules", public_body_guard=guard):
            self.assertEqual(S["hits"](self.repo, sha), [
                "tests/a.py:1: changed", "tests/a.py:3: changed", "tests/b.py:2: changed"])

    def test_batch_preserves_exact_bytes_order_empty_and_repeated_objects(self):
        values = [b"first\n", b"\x00\xff\nlast", b"", b"first\n"]
        ids = [self.blob(data) for data in values]
        self.assertEqual(list(S["batch_blobs"](self.repo, iter(ids))), values)
        self.assertEqual(list(S["batch_blobs"](self.repo, [])), [])

    def test_batch_refuses_missing_or_non_blob_objects(self):
        good = self.blob(b"ok")
        tree = self.git("mktree", inp=b"").decode().strip()
        for bad in ("0" * 40, tree):
            with self.subTest(bad=bad):
                reader = S["batch_blobs"](self.repo, [good, bad])
                self.assertEqual(next(reader), b"ok")
                with self.assertRaises(ValueError):
                    next(reader)

    def test_a_batch_read_failure_holds_publication(self):
        # Make a minimal committed scanner and one published blob, then force the
        # checked reader to fail. An unread source can never be a clean scan.
        from unittest.mock import patch

        for rel, text in (
            ("tools/public_body_guard.py", "def names(path): return set()\ndef leaks(*a, **kw): return []\n"),
            ("vendor/leo-workspace/machines/fleet-registry.json", "{}\n"),
            ("cmux/scripts/ci/example.py", "VALUE = 1\n"),
        ):
            path = self.repo / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        self.git("add", ".")
        self.git("-c", "user.name=fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "-qm", "fixture")
        sha = self.git("rev-parse", "HEAD").decode().strip()
        self.assertEqual(S["hits"](self.repo, sha), [])
        with patch.dict(S["hits"].__globals__, {"batch_blobs": lambda *a: (_ for _ in ()).throw(ValueError("bad blob"))}):
            self.assertTrue(S["hits"](self.repo, sha))


if __name__ == "__main__":
    unittest.main()
