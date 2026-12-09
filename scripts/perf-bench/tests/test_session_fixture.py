#!/usr/bin/env python3
"""session_fixture.py's plan and cache key: the counts a fixture holds are fixed by its size, a schema constant of the
daemon's store changes the key and nothing else of the checkout does, and eviction removes only this cache's folders.
Run: python3 -I scripts/perf-bench/tests/test_session_fixture.py"""
import importlib.util, os, shutil, sys, tempfile, time, unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, ".."))
spec = importlib.util.spec_from_file_location("session_fixture", os.path.join(HERE, "..", "session_fixture.py"))
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


class Plan(unittest.TestCase):
    def test_counts_of_15000(self):
        counts = m.plan_counts(15000)
        self.assertEqual(counts["workspaces"], 15000)
        self.assertEqual(counts["terminals"], 9000)
        self.assertEqual(counts["command_terminals"], 150)
        self.assertEqual(counts["pinned"], 150)
        self.assertEqual(counts["archived"], 1500)
        self.assertEqual(counts["groups"], m.GROUPS)
        self.assertGreater(counts["chats"] + counts["chats_other_mac"], 10000)
        self.assertGreater(counts["chromium_pages"], 0)
        self.assertGreater(counts["webkit_pages"], 0)
        self.assertGreater(counts["new_tab"], 0)
        self.assertGreater(counts["app_pages"], 0)
        self.assertGreater(counts["panes"], 15000)

    def test_a_workspace_of_several_panes_starts_with_a_terminal(self):
        # Its create-terminal names the pane every split is made from; a later tab of a split pane is never a terminal.
        for shape in m.SHAPES:
            if len(shape) > 1:
                self.assertEqual(shape[0][0], "term", shape)
            for pane in shape[1:]:
                self.assertNotIn("term", pane[1:], shape)

    def test_a_command_runs_only_in_a_first_terminal(self):
        for number in range(1, 2001):
            plan = m.workspace_plan(number)
            if plan["command"]:
                self.assertEqual(plan["panes"][0][0], "term")

    def test_the_1500_fixture_is_the_15000_one_cut_short(self):
        small = [m.workspace_plan(n) for n in range(1, 1501)]
        self.assertEqual(small, [m.workspace_plan(n) for n in range(1, 1501)])
        self.assertEqual(m.plan_counts(1500)["terminals"], 900)


class Key(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="session-fixture-test-")
        self.addCleanup(shutil.rmtree, self.root)
        self.src = os.path.join(self.root, "cmux-tui", "crates", "cmux-tui-core", "src")
        write(os.path.join(self.src, "workspace_registry.rs"),
              "pub(crate) const SCHEMA_VERSION: i64 = 15;\npub(crate) const RESOURCE_API_FRONTEND_PROJECTION_SCHEMA_VERSION: u32 = 2;\n")
        write(os.path.join(self.src, "session_journal.rs"), "const JOURNAL_RECORD_SCHEMA_VERSION: u32 = 1;\nfn x() {}\n")

    def key(self, tag="split-spring", workspaces=15000):
        return m.fixture_key(m.key_inputs(tag, workspaces, root=self.root))

    def test_reads_every_schema_constant(self):
        found = m.schema_versions(self.root)
        self.assertEqual(found["workspace_registry.rs"],
                         ["SCHEMA_VERSION=15", "RESOURCE_API_FRONTEND_PROJECTION_SCHEMA_VERSION=2"])
        self.assertEqual(found["session_journal.rs"], ["JOURNAL_RECORD_SCHEMA_VERSION=1"])

    def test_a_schema_bump_is_a_new_key_and_other_code_is_not(self):
        before = self.key()
        write(os.path.join(self.src, "other.rs"), "fn changed() {}\n")
        self.assertEqual(self.key(), before)
        write(os.path.join(self.src, "workspace_registry.rs"), "pub(crate) const SCHEMA_VERSION: i64 = 16;\n")
        self.assertNotEqual(self.key(), before)

    def test_size_and_tag_are_in_the_key(self):
        self.assertTrue(self.key().startswith("ws15000-"))
        self.assertNotEqual(self.key(workspaces=1500), self.key())
        self.assertNotEqual(self.key(tag="other"), self.key())


class Evict(unittest.TestCase):
    def test_keeps_the_newest_and_never_a_folder_it_did_not_name(self):
        root = tempfile.mkdtemp(prefix="session-fixture-cache-")
        self.addCleanup(shutil.rmtree, root)
        names = [f"ws1500-{i:016x}" for i in range(6)]
        for age, name in enumerate(names):
            write(os.path.join(root, name, "ok"), "{}")
            stamp = time.time() - 1000 * (len(names) - age)
            os.utime(os.path.join(root, name, "ok"), (stamp, stamp))
        write(os.path.join(root, "someone-else", "ok"), "{}")
        m.evict(root, keep=2)
        self.assertEqual(sorted(os.listdir(root)), sorted(names[-2:] + ["someone-else"]))


if __name__ == "__main__":
    unittest.main()
