"""scripts/cmux-next/cloud-composer-journey.py: the cell filter, the actionable-refusal rule, the fixtures and
the report table. The app half runs only by hand: no workflow runs it, since its cells chat with a real model."""

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("cloud_composer_journey", ROOT / "scripts/cmux-next/cloud-composer-journey.py")
journey = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(journey)


class CellFilter(unittest.TestCase):
    def test_empty_selects_every_cell(self):
        self.assertTrue(journey.selected("", "plain", "team", "bypass"))

    def test_names_and_ids(self):
        self.assertTrue(journey.selected("removed", "none", "removed", "default"))
        self.assertTrue(journey.selected("small-repo/personal/default", "small-repo", "personal", "default"))
        self.assertFalse(journey.selected("small-repo/personal/default", "small-repo", "personal", "bypass"))
        self.assertFalse(journey.selected("over-limit", "plain", "personal", "default"))

    def test_matrix_is_thirty_cells(self):
        cells = [(f, a, m) for f in journey.FOLDERS for a in journey.ACCOUNTS for m in journey.MODES]
        self.assertEqual(len(cells), 30)


class Race(unittest.TestCase):
    """--only raceN: N composer starts against N CLI starts, each paired with its machine and timed from its own start."""

    def test_only_a_race_filter_is_a_race(self):
        self.assertEqual(journey.race_count("race5"), 5)
        self.assertEqual(journey.race_count("race50"), 10)
        self.assertEqual(journey.race_count("race0"), 1)
        for other in ("", "none", "race", "race5,none", "small-repo/personal/default"):
            self.assertEqual(journey.race_count(other), 0)

    def test_one_exec_says_which_drivers_reply_the_machine_holds(self):
        command = journey.race_token_command({"composer": "42 rcaaaa", "cli": "57 rcbbbb"})
        self.assertIn('"42 rcaaaa"', command)
        self.assertIn("&& echo composer", command)
        self.assertIn("&& echo cli", command)
        self.assertTrue(command.endswith("echo up"))

    def test_a_start_is_timed_from_its_own_send_on_its_own_machine(self):
        sends = [
            {"driver": "composer", "index": 1, "began": 2.0, "card_machine": "cloud-chats-a"},
            {"driver": "cli", "index": 1, "began": 3.0, "machine": "vm_cli"},
            {"driver": "composer", "index": 2, "began": 10.0},
            {"driver": "cli", "index": 2, "began": 11.0, "machine": "", "message": "refused"},
        ]
        machines = {
            "vm_a": {"listed": 12.0, "connected": 30.0, "replied": 34.0, "title": "cloud-chats-a", "driver": "composer"},
            "vm_cli": {"listed": 40.0, "connected": 100.0, "title": "t", "driver": "cli"},
            "vm_b": {"listed": 25.0, "connected": 41.0, "replied": 50.0, "title": "cloud-chats-b", "driver": "composer"},
        }
        rows = journey.race_rows(sends, machines)
        first, cli, second, refused = rows
        self.assertEqual((first["machine"], first["paired"]), ("vm_a", "card"))
        self.assertEqual((first["listed_s"], first["connected_s"], first["replied_s"]), (10.0, 28.0, 32.0))
        self.assertEqual((cli["machine"], cli["paired"]), ("vm_cli", "answer"))
        self.assertEqual((cli["listed_s"], cli["connected_s"], cli["replied_s"]), (37.0, 97.0, None))
        # No card name: the composer machine left, in listing order, and the row says it is an estimate.
        self.assertEqual((second["machine"], second["paired"]), ("vm_b", "order"))
        self.assertEqual(second["replied_s"], 40.0)
        self.assertEqual((refused["machine"], refused["listed_s"]), ("", None))
        table = journey.race_table(rows)
        self.assertIn("| composer | 1 | 10.0 | 28.0 | 32.0 | card |", table)
        self.assertIn("| cli | 2 | - | - | - |  | refused |", table)
        self.assertIn("| **composer** | 2 of 2 replied | | | median 40.0 |", table)
        self.assertIn("| **cli** | 0 of 2 replied | | | median - |", table)


class Args(unittest.TestCase):
    def test_defaults_parse(self):
        args = journey.parse_args(["--cli", "/bin/true", "--out", "/tmp/ccj-test"])
        self.assertTrue(args.tag.startswith("ccj-"))
        self.assertEqual(args.parallel, 1)

    def test_sets_every_field_matrix_reads(self):
        # Matrix (cloud-chat-matrix.py) is the composer's base class: a field it reads that the composer's
        # parse_args never sets fails the whole journey at launch (run 46487330322, `cache_claude_login`).
        import re
        source = (ROOT / "scripts/cmux-next/cloud-chat-matrix.py").read_text()
        body = source[source.index("class Matrix"):]
        body = body[:body.index("\ndef ", body.index("class Matrix")) if "\ndef " in body else len(body)]
        read = set(re.findall(r"\bargs\.([a-z_]+)", body))
        args = journey.parse_args(["--cli", "/bin/true", "--out", "/tmp/ccj-test"])
        self.assertEqual(sorted(name for name in read if not hasattr(args, name)), [])

    def test_app_needs_its_backend(self):
        with self.assertRaises(SystemExit):
            journey.parse_args(["--app", "/x.app", "--out", "/tmp/ccj-test"])

    def test_answer_prompt_holds_its_token(self):
        prompt, token = journey.answer_prompt("cjabc")
        self.assertIn("cjabc", prompt)
        self.assertTrue(token.endswith(" cjabc"))


class Actionable(unittest.TestCase):
    def test_bare_retry_is_not(self):
        for message in ("", "Retry", "Something went wrong.", "Cloud start failed", "try again"):
            self.assertFalse(journey.actionable(message), message)

    def test_a_message_that_says_what_to_do_is(self):
        self.assertTrue(journey.actionable(
            "Projects is too big to copy to a Cloud machine: pick the project folder inside it"))


class Fixtures(unittest.TestCase):
    def test_each_kind(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            self.assertIsNone(journey.fixture("none", root))
            parent = journey.fixture("parent", root)
            self.assertEqual(sorted(p.name for p in parent.iterdir() if (p / ".git").exists()), ["api", "tools", "web"])
            self.assertFalse((journey.fixture("plain", root) / ".git").exists())
            over = journey.fixture("over-limit", root)
            self.assertGreater((over / "disk.img").stat().st_size, 20 * 1024 ** 3)


class Report(unittest.TestCase):
    def test_grid_marks_red_cells(self):
        text = journey.grid([
            {"folder": "plain", "account": "personal", "mode": "default", "result": "pass", "outcome": "started",
             "machines_made": ["vm_a"], "machines_left": []},
            {"folder": "parent", "account": "team", "mode": "bypass", "outcome": "refused", "mode_chip": "Mode",
             "result": "fail: refused AFTER leasing a machine (vm_b)", "machines_made": ["vm_b"], "machines_left": []},
        ])
        self.assertIn("| plain | personal | default | pass |", text)
        self.assertIn("**RED**: refused AFTER leasing a machine (vm_b)", text)



class Options(unittest.TestCase):
    def test_sweep_vm_ids_and_the_untrusted_cell_parse(self):
        args = journey.parse_args(["--cli", "/x/cmux", "--out", "/tmp/out", "--sweep-vm-ids", "vm_0123456789abcdef0123", "--untrusted-cell"])
        self.assertEqual(args.sweep_vm_ids, "vm_0123456789abcdef0123")
        self.assertTrue(args.untrusted_cell)

    def test_the_untrusted_cell_must_be_refused_naming_this_mac(self):
        problems: list[str] = []
        journey.untrusted_rules(journey.UNTRUSTED, "started", "", problems)
        self.assertEqual(len(problems), 1)
        problems = []
        journey.untrusted_rules(journey.UNTRUSTED, "refused", "Trust it on this Mac first.", problems)
        self.assertEqual(problems, [])
        journey.untrusted_rules("small-repo", "started", "", problems)
        self.assertEqual(problems, [])

if __name__ == "__main__":
    unittest.main()


class Ownership(unittest.TestCase):
    """Only a machine this run made is ever deleted (review F1: a machine the person started meanwhile is theirs)."""

    def test_a_machine_with_no_evidence_is_seen_never_owned(self):
        owned, seen = journey.owned_and_seen(set(), {"vm_old"}, {"vm_old", "vm_person"})
        self.assertEqual(owned, [])
        self.assertEqual(seen, ["vm_person"])

    def test_the_run_owns_only_what_it_made(self):
        owned, seen = journey.owned_and_seen({"vm_ours"}, {"vm_old"}, {"vm_old", "vm_ours", "vm_person"})
        self.assertEqual(owned, ["vm_ours"])
        self.assertEqual(seen, ["vm_person"])

    def test_a_machine_there_before_the_cell_is_never_owned(self):
        owned, _ = journey.owned_and_seen({"vm_old"}, {"vm_old"}, {"vm_old"})
        self.assertEqual(owned, [])

    def test_the_sweep_deletes_what_is_owned_and_keeps_what_would_not_go(self):
        class Fake:
            owned = {"vm_a", "vm_b"}
            killed: list[str] = []

            def kill(self, machine):
                self.killed.append(machine)
                return machine == "vm_a"

        fake = Fake()
        self.assertEqual(journey.sweep(fake), ["vm_b"])
        self.assertEqual(sorted(fake.killed), ["vm_a", "vm_b"])
        self.assertEqual(fake.owned, {"vm_b"})
