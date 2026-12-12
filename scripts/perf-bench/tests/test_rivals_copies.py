#!/usr/bin/env python3
"""rivals.py's bundle copies never pile up in the bench cache (fleet, 2026-11-29): each round copied a vendor bundle
(Claude.app, Chrome) with `cp -R` into `<cache>/rivals-copies/`, and once launched a copy carries `com.apple.macl`, so
App Management refused its removal and `rm -rf` failed without a word. Full read-only copies stayed on cmux8s,
cmux9s and cmux-austin-mini-0 until their disks filled. Now a copy is an APFS clone (`cp -c`: it shares the cache's
blocks, so one that cannot be removed costs no data), each run's copies sit in one folder of their own, and a run
first sweeps the folders of runs that are gone.
Run: python3 -I scripts/perf-bench/tests/test_rivals_copies.py"""
import os, stat, subprocess, sys, tempfile, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
import rivals  # noqa: E402


def read_only_bundle(parent, name="Fake.app"):
    """A bundle laid out as the bench cache keeps it: every file and folder without write permission."""
    app = os.path.join(parent, name)
    os.makedirs(os.path.join(app, "Contents", "MacOS"))
    with open(os.path.join(app, "Contents", "MacOS", "Fake"), "wb") as handle:
        handle.write(b"\0" * 4096)
    for root, dirs, files in os.walk(app, topdown=False):
        for item in files + dirs:
            os.chmod(os.path.join(root, item), stat.S_IRUSR | stat.S_IXUSR)
    os.chmod(app, stat.S_IRUSR | stat.S_IXUSR)
    return app


def dead_pid():
    child = subprocess.Popen(["true"])
    child.wait()
    return child.pid


class Copies(unittest.TestCase):
    def setUp(self):
        self.cache = tempfile.mkdtemp()
        self.addCleanup(rivals.make_writable_and_remove, self.cache)

    def test_a_copy_is_an_apfs_clone(self):
        calls = []
        real = rivals.subprocess.run

        def run(argv, **kwargs):
            calls.append(list(argv))
            return real(argv, **kwargs)

        rivals.subprocess.run = run
        self.addCleanup(setattr, rivals.subprocess, "run", real)
        source = read_only_bundle(self.cache)
        dest = os.path.join(self.cache, "copy", "Fake.app")
        os.makedirs(os.path.dirname(dest))
        rivals.copy_bundle(source, dest)
        self.assertTrue(os.path.isfile(os.path.join(dest, "Contents", "MacOS", "Fake")))
        if sys.platform == "darwin":
            self.assertEqual(calls[0][:3], ["cp", "-c", "-R"], "a full copy costs the bundle's size per round")

    def test_a_copy_is_writable_before_its_launch(self):
        """App Management refuses a chmod inside a launched copy, so the copy is made writable before it runs, and
        only an unlink (still allowed) is left for its removal (fleet, 2026-12-06)."""
        source = read_only_bundle(self.cache)
        dest = os.path.join(self.cache, "copy", "Fake.app")
        os.makedirs(os.path.dirname(dest))
        rivals.copy_bundle(source, dest)
        for root, dirs, files in os.walk(dest):
            for item in [root] + [os.path.join(root, name) for name in dirs + files]:
                self.assertTrue(os.stat(item).st_mode & stat.S_IWUSR, f"read-only after the copy: {item}")
        self.assertFalse(os.stat(os.path.join(source, "Contents")).st_mode & stat.S_IWUSR, "the cache stays read-only")

    def test_each_run_copies_into_its_own_folder(self):
        self.assertEqual(rivals.run_copies(self.cache, 4242), os.path.join(self.cache, "rivals-copies", "4242"))

    def test_a_run_sweeps_the_copies_of_runs_that_are_gone(self):
        gone = rivals.run_copies(self.cache, dead_pid())
        live = rivals.run_copies(self.cache, os.getpid())
        for folder in (gone, live):
            os.makedirs(os.path.join(folder, "claude-r1"))
            read_only_bundle(os.path.join(folder, "claude-r1"), "Claude.app")
        # A copy of the old layout (`<app>-r<round>-<pid>` straight in rivals-copies) is swept as well.
        old = os.path.join(self.cache, "rivals-copies", f"claude-r1-{dead_pid()}")
        os.makedirs(old)
        read_only_bundle(old, "Claude.app")
        kept = rivals.sweep_copies(self.cache)
        self.assertFalse(os.path.exists(gone), "a finished run's read-only copies stayed")
        self.assertFalse(os.path.exists(old), "an old-layout copy stayed")
        self.assertTrue(os.path.exists(live), "a running bench's copies were removed")
        self.assertEqual(kept, [], "nothing it could not remove")

    def test_removal_says_whether_the_copy_is_gone(self):
        folder = os.path.join(self.cache, "x")
        os.makedirs(folder)
        read_only_bundle(folder)
        self.assertTrue(rivals.make_writable_and_remove(folder))
        self.assertFalse(os.path.exists(folder))


if __name__ == "__main__":
    unittest.main()
