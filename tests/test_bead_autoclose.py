#!/usr/bin/env python3
"""scripts/cmux-next/bead-autoclose.py closes the beads merged pull requests name.

Runs the script against a fake gh (canned GraphQL answers) and a fake bd
(BEADS_BD_COMMAND, which logs its arguments), with a PATH whose ssh records any
call: the test never reaches GitHub or the real board.
"""
import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/bead-autoclose.py"

MERGED = [
    {"number": 1, "title": "fix: a (cx-task1)", "mergedAt": "2026-10-10T01:00:00Z",
     "mergeCommit": {"oid": "a" * 40}, "baseRefName": "feat-cmux-next"},
    {"number": 2, "title": "feat: b (cx-epic1, cx-done1)", "mergedAt": "2026-10-10T02:00:00Z",
     "mergeCommit": {"oid": "b" * 40}, "baseRefName": "feat-cmux-next"},
    {"number": 3, "title": "fix: c part 1 (cx-multi)", "mergedAt": "2026-10-10T03:00:00Z",
     "mergeCommit": {"oid": "c" * 40}, "baseRefName": "main"},
    {"number": 4, "title": "fix: d part 1 (cx-slice)", "mergedAt": "2026-10-10T04:00:00Z",
     "mergeCommit": {"oid": "d" * 40}, "baseRefName": "feat-cmux-next", "body": "First slice."},
    {"number": 5, "title": "feat: e", "mergedAt": "2026-10-10T05:00:00Z", "mergeCommit": {"oid": "e" * 40},
     "baseRefName": "feat-cmux-next", "body": "The last piece.\n\nCloses cx-body1"},
    {"number": 6, "title": "fix: f (cx-slice2) 2/3", "mergedAt": "2026-10-10T06:00:00Z",
     "mergeCommit": {"oid": "f" * 40}, "baseRefName": "feat-cmux-next", "body": "Also see cx-other."},
]
OPEN = [{"number": 9, "title": "fix: c part 2 (cx-multi)", "baseRefName": "feat-cmux-next"}]
BEADS = {
    "cx-task1": {"status": "in_progress", "issue_type": "task", "assignee": "op-lane"},
    "cx-epic1": {"status": "open", "issue_type": "epic", "assignee": ""},
    "cx-done1": {"status": "closed", "issue_type": "task", "assignee": "op-lane"},
    "cx-multi": {"status": "open", "issue_type": "bug", "assignee": "unassigned"},
    "cx-slice": {"status": "open", "issue_type": "task", "assignee": "op-lane"},
    "cx-body1": {"status": "open", "issue_type": "task", "assignee": "op-lane"},
    "cx-slice2": {"status": "open", "issue_type": "task", "assignee": "op-lane"},
    "cx-other": {"status": "open", "issue_type": "task", "assignee": "op-lane"},
}

FAKE_GH = """#!/usr/bin/env python3
import json, os, sys
if not any(arg.startswith("q=") for arg in sys.argv):
    with open(os.environ["FAKE_GH_LOG"], "a") as fh:
        fh.write(json.dumps(sys.argv[1:]) + "\\n")
    print(json.dumps({"data": {"addComment": {"commentEdge": {"node": {"url": "comment-url"}}}}}))
    raise SystemExit
query = next(arg[2:] for arg in sys.argv if arg.startswith("q="))
src_path = os.environ["FAKE_OPEN"] if "is:open" in query else os.environ["FAKE_MERGED"]
with open(src_path) as fh:
    nodes = json.loads(fh.read())
since = next((word[len("merged:>="):] for word in query.split() if word.startswith("merged:>=")), "")
nodes = [node for node in nodes if node.get("mergedAt", since) >= since]
print(json.dumps({"data": {"search": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": nodes}}}))
"""
FAKE_BD = """#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_BD_LOG"], "a") as fh:
    fh.write(json.dumps(args) + "\\n")
with open(os.environ["FAKE_BEADS"]) as fh:
    beads = json.loads(fh.read())
if args[0] == "show":
    bead = beads.get(args[1])
    if bead is None:
        sys.exit(1)
    print(json.dumps([dict(bead, id=args[1])]))
elif args[0] == "children":
    print("[]")
elif args[0] == "list":
    print(json.dumps([{"id": bead_id, "external_ref": bead.get("external_ref", "")}
                      for bead_id, bead in beads.items()]))
elif "create" in args:
    print(json.dumps({"id": "cx-created"}))
"""
RECORDING = '#!/bin/sh\necho "$0 $*" >> "$FAKE_SSH_LOG"\nexit 1\n'


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


class BeadAutocloseTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # Pre-create shared read-only fake executables on the main thread before ThreadPoolExecutor (ETXTBSY-safe).
        cls._shared_tmp = tempfile.TemporaryDirectory(prefix="cmux-bead-autoclose-bin-")
        shared = Path(cls._shared_tmp.name)
        cls._shared_bin = shared / "bin"
        cls._shared_bin.mkdir()
        cls._fake_bd = shared / "fake-bd"
        cls._board_down = shared / "board-down"
        cls.write(cls._shared_bin / "gh", FAKE_GH)
        cls.write(cls._fake_bd, FAKE_BD)
        cls.write(cls._shared_bin / "ssh", RECORDING)
        cls.write(cls._board_down, "#!/bin/sh\nexit 255\n")

        scenarios = (
            "closes_landed",
            "explicit_closes",
            "body_and_commit",
            "open_beadless",
            "already_referenced",
            "second_run",
            "unreachable_board",
            "dry_run",
            "refuses_without_board",
        )
        workers = min(_usable_cpus(), len(scenarios), 8)
        if workers >= 2:
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                cls._results = dict(pool.map(cls._run_scenario, scenarios))
        else:
            cls._results = dict(cls._run_scenario(name) for name in scenarios)

    @classmethod
    def tearDownClass(cls):
        cls._shared_tmp.cleanup()

    @staticmethod
    def write(path, text):
        path.write_text(text)
        path.chmod(0o755)

    @classmethod
    def _exec(cls, root: Path, *args, **extra_env):
        env = {
            "PATH": f"{cls._shared_bin}{os.pathsep}{os.path.dirname(sys.executable)}{os.pathsep}/usr/bin:/bin",
            "HOME": str(root),
            "BEAD_AUTOCLOSE_STATE": str(root / "state"),
            "FAKE_OPEN": str(root / "open.json"),
            "FAKE_MERGED": str(root / "merged.json"),
            "FAKE_BEADS": str(root / "beads.json"),
            "FAKE_BD_LOG": str(root / "bd.log"),
            "FAKE_GH_LOG": str(root / "gh.log"),
            "FAKE_SSH_LOG": str(root / "ssh.log"),
        }
        env.update(extra_env)
        return subprocess.run(
            [sys.executable, "-I", str(SCRIPT), *args],
            env=env,
            text=True,
            capture_output=True,
            timeout=60,
        )

    @staticmethod
    def _read_bd_calls(bd_log: Path):
        if not bd_log.exists():
            return []
        return [json.loads(line) for line in bd_log.read_text().splitlines()]

    @classmethod
    def _run_scenario(cls, name: str):
        with tempfile.TemporaryDirectory(prefix=f"cmux-bead-autoclose-{name}-") as tmp_name:
            root = Path(tmp_name)
            bd_log, gh_log, ssh_log = root / "bd.log", root / "gh.log", root / "ssh.log"
            state = root / "state"
            (root / "merged.json").write_text(json.dumps(MERGED))
            (root / "open.json").write_text(json.dumps(OPEN))
            (root / "beads.json").write_text(json.dumps(BEADS))
            fake_bd = str(cls._fake_bd)

            if name == "closes_landed":
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                data = {"result": result, "bd": cls._read_bd_calls(bd_log), "ssh_exists": ssh_log.exists()}
            elif name == "explicit_closes":
                merged = [{"number": 7, "title": "fix: c part 2 (cx-multi)", "mergedAt": "2026-10-10T07:00:00Z",
                           "mergeCommit": {"oid": "7" * 40}, "baseRefName": "feat-cmux-next",
                           "body": "Fixes cx-multi."}]
                (root / "merged.json").write_text(json.dumps(merged))
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                data = {"result": result, "bd": cls._read_bd_calls(bd_log)}
            elif name == "body_and_commit":
                merged = [{"number": 8, "title": "fix: references", "mergedAt": "2026-10-10T08:00:00Z",
                           "mergeCommit": {"oid": "8" * 40}, "baseRefName": "feat-cmux-next",
                           "body": "Related to cx-body2.",
                           "commits": {"nodes": [{"message": "Implement cx-commit2"}]}}]
                beads = dict(BEADS, **{
                    "cx-body2": {"status": "open", "issue_type": "task", "assignee": "lane"},
                    "cx-commit2": {"status": "open", "issue_type": "task", "assignee": "lane"},
                })
                (root / "merged.json").write_text(json.dumps(merged))
                (root / "beads.json").write_text(json.dumps(beads))
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                data = {"result": result, "bd": cls._read_bd_calls(bd_log)}
            elif name == "open_beadless":
                (root / "open.json").write_text(json.dumps([{
                    "id": "pr-node", "number": 10, "title": "feat: automatic bead",
                    "body": "No tracker id yet.", "url": "https://github.com/manaflow-ai/cmux/pull/10",
                    "baseRefName": "feat-cmux-next",
                }]))
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                gh_written = gh_log.exists() and bool(gh_log.read_text().strip())
                data = {"result": result, "bd": cls._read_bd_calls(bd_log), "gh_written": gh_written}
            elif name == "already_referenced":
                beads = dict(BEADS)
                beads["cx-old1"] = {"status": "open", "issue_type": "task", "assignee": "",
                                    "external_ref": "https://github.com/manaflow-ai/cmux/pull/10"}
                (root / "beads.json").write_text(json.dumps(beads))
                (root / "open.json").write_text(json.dumps([{
                    "id": "pr-node", "number": 10, "title": "feat: automatic bead",
                    "url": "https://github.com/manaflow-ai/cmux/pull/10", "baseRefName": "feat-cmux-next",
                }]))
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd,
                                   BEAD_AUTOCLOSE_STATE=str(root / "fresh-state"))
                data = {"result": result, "bd": cls._read_bd_calls(bd_log)}
            elif name == "second_run":
                first = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                before_bd = cls._read_bd_calls(bd_log)
                second = cls._exec(root, BEADS_BD_COMMAND=fake_bd)
                after_bd = cls._read_bd_calls(bd_log)
                data = {"first": first, "second": second, "before_bd": before_bd, "after_bd": after_bd}
            elif name == "unreachable_board":
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=str(cls._board_down))
                later = cls._exec(root, BEADS_BD_COMMAND=fake_bd)
                data = {"result": result, "later": later, "bd": cls._read_bd_calls(bd_log)}
            elif name == "dry_run":
                result = cls._exec(root, "--dry-run", "--since", "2026-10-10T00:00:00Z", BEADS_BD_COMMAND=fake_bd)
                data = {"result": result, "bd": cls._read_bd_calls(bd_log), "state_exists": state.exists()}
            elif name == "refuses_without_board":
                result = cls._exec(root, "--since", "2026-10-10T00:00:00Z")
                data = {"result": result, "ssh_exists": ssh_log.exists(), "bd_exists": bd_log.exists()}
            else:
                raise AssertionError(f"unknown scenario: {name}")
            return name, data

    @staticmethod
    def bd_calls_for(calls, verb):
        return [call for call in calls if verb in call]

    def test_closes_landed_beads_and_comments_on_partial_ones(self):
        data = self._results["closes_landed"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        closes = self.bd_calls_for(data["bd"], "close")
        self.assertEqual([call[3] for call in closes], ["cx-task1", "cx-body1"], closes)
        self.assertEqual(closes[0][:4], ["--actor", "leo", "close", "cx-task1"])
        self.assertIn(f"landed {'a' * 12} (#1): fix: a (cx-task1)", closes[0][5])
        comments = {call[3]: call for call in self.bd_calls_for(data["bd"], "comment")}
        # A part or slice marker in the title is a partial landing: a comment
        # with the pull request link, never a close. Body references are handled
        # too, so the referenced bead gets the same landing comment.
        self.assertEqual(sorted(comments), ["cx-epic1", "cx-multi", "cx-other", "cx-slice", "cx-slice2"])
        self.assertIn("https://github.com/manaflow-ai/cmux/pull/4", comments["cx-slice"][4])
        self.assertIn("https://github.com/manaflow-ai/cmux/pull/6", comments["cx-slice2"][4])
        self.assertIn("https://github.com/manaflow-ai/cmux/pull/6", comments["cx-other"][4])
        self.assertEqual(comments["cx-epic1"][1], "leo")
        self.assertEqual(comments["cx-multi"][1], "leo")  # "unassigned" acts as leo
        self.assertIn("not closed", comments["cx-multi"][4])
        self.assertFalse(data["ssh_exists"], "the test reached ssh")

    def test_an_explicit_closes_line_closes_despite_other_open_pull_requests(self):
        data = self._results["explicit_closes"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[3] for call in self.bd_calls_for(data["bd"], "close")], ["cx-multi"], result.stdout)
        self.assertEqual(self.bd_calls_for(data["bd"], "comment"), [])

    def test_body_and_commit_references_are_each_handled_as_beads(self):
        data = self._results["body_and_commit"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([call[3] for call in self.bd_calls_for(data["bd"], "close")], ["cx-body2", "cx-commit2"])

    def test_open_beadless_pr_gets_a_bead_and_nothing_on_the_pr(self):
        data = self._results["open_beadless"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        creates = self.bd_calls_for(data["bd"], "create")
        self.assertEqual(len(creates), 1)
        self.assertEqual(creates[0][:3], ["--actor", "leo", "create"])
        self.assertIn("--external-ref", creates[0])
        self.assertIn("https://github.com/manaflow-ai/cmux/pull/10", creates[0])
        # The bead's external reference is the link: no comment, status line or dispatch on the PR
        # (Leo, 2026-10-29: "we want to use beads, but we don't want to waste usage").
        self.assertFalse(data["gh_written"], "wrote to GitHub")

    def test_a_pr_a_bead_already_references_gets_no_second_bead(self):
        data = self._results["already_referenced"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.bd_calls_for(data["bd"], "create"), [])

    def test_a_second_run_does_not_repeat_comments_or_closes(self):
        # The search starts at (or before) the last merge handled, so it sees that merge again.
        data = self._results["second_run"]
        first, second = data["first"], data["second"]
        self.assertEqual(first.returncode, 0, first.stderr)
        before = len(self.bd_calls_for(data["before_bd"], "close")) + len(self.bd_calls_for(data["before_bd"], "comment"))
        self.assertEqual(second.returncode, 0, second.stderr)
        after = len(self.bd_calls_for(data["after_bd"], "close")) + len(self.bd_calls_for(data["after_bd"], "comment"))
        self.assertEqual(after, before, second.stdout)

    def test_an_unreachable_board_keeps_the_merges_for_the_next_run(self):
        data = self._results["unreachable_board"]
        result, later = data["result"], data["later"]
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertNotIn("not on the board", result.stdout)
        self.assertEqual(later.returncode, 0, later.stderr)
        self.assertEqual([call[3] for call in self.bd_calls_for(data["bd"], "close")], ["cx-task1", "cx-body1"], later.stdout)

    def test_dry_run_changes_nothing(self):
        data = self._results["dry_run"]
        result = data["result"]
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("close cx-task1 as leo", result.stdout)
        self.assertEqual(self.bd_calls_for(data["bd"], "close") + self.bd_calls_for(data["bd"], "comment"), [])
        self.assertFalse(data["state_exists"])

    def test_refuses_without_a_board(self):
        data = self._results["refuses_without_board"]
        result = data["result"]
        self.assertEqual(result.returncode, 2)
        self.assertFalse(data["ssh_exists"], "the test reached ssh")
        self.assertFalse(data["bd_exists"])


if __name__ == "__main__":
    unittest.main()
