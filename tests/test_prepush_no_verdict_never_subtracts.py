#!/usr/bin/env python3
"""A pre-push gate layer that subtracts the base's findings never subtracts a run that gave no verdict.

Codex on #40840 found two cases in the single-host fallback layer (tests/test_ci_single_host_fallbacks.py pins
those): a scan that did not run at the base was subtracted as old debt, and output of the wrong shape compared equal
on both sides. The class is every layer that diffs the head's findings against the base's: when the check crashes or
times out the same way on both sides, the diff is empty and the push passes a check that never judged it. Each test
here is that case for one layer: the check crashes alike at the base and the head, and the push must be refused.

Not in CI (tests/test-execution.d/ci.toml: manual; no new CI tests, Lawrence 2026-10-23, lifted 2026-11-18): run it yourself after
changing a subtracting layer of scripts/cmux-next/prepush-gate.py (a few seconds, no build).
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import multiprocessing
import multiprocessing.util
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
from pathlib import Path

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
_git_fixture_spec = importlib.util.spec_from_file_location(
    "git_fixture_env", os.path.join(os.path.dirname(os.path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = importlib.util.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = ROOT / "scripts" / "cmux-next"
CRASH = "raise RuntimeError('the check crashed before it judged anything')\n"


def load_gate():
    gate = sys.modules.get('prepush_gate')  # one module object per file, whichever test loads it first (tests/test_script_module_loads.py)
    if gate is None:
        spec = importlib.util.spec_from_file_location('prepush_gate', SCRIPTS / "prepush-gate.py")
        gate = importlib.util.module_from_spec(spec)
        sys.modules['prepush_gate'] = gate
        spec.loader.exec_module(gate)
    return gate


_PREPUSH_REPO_TEMPLATE = None


def _get_prepush_repo_template() -> Path:
    global _PREPUSH_REPO_TEMPLATE
    if _PREPUSH_REPO_TEMPLATE is not None:
        return _PREPUSH_REPO_TEMPLATE
    base = Path(tempfile.mkdtemp(prefix="cmux-prepush-nv-tpl-"))
    owner_pid = os.getpid()
    multiprocessing.util.Finalize(
        None,
        lambda p=base, pid=owner_pid: shutil.rmtree(p, ignore_errors=True) if os.getpid() == pid else None,
        exitpriority=0,
    )
    repo = base / "repo"
    repo.mkdir()
    env = git_fixture_env.fixture_env({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
    def _git(*args: str) -> None:
        subprocess.run(
            ["git", "-C", str(repo), "-c", "user.name=fixture",
             "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True, env=env, timeout=60,
        )
    _git("init", "-q")
    for key, value in git_fixture_env.OPT_OUT:
        _git("config", key, value)
    _PREPUSH_REPO_TEMPLATE = repo
    return repo


class NoVerdictNeverSubtracts(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if getattr(cls, "_setup_done", False):
            return
        cls.gate = load_gate()
        cls.gate.load_push_range(ROOT, SCRIPTS)  # gate_own reads it from sys.modules
        cls._setup_done = True

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.repo = Path(self.tmp.name) / "repo"
        shutil.copytree(_get_prepush_repo_template(), self.repo, symlinks=True)
        self.installed = Path(self.tmp.name) / "installed"
        self.installed.mkdir()

    def git(self, *args: str) -> str:
        # No GIT_* from the caller (a pre-push hook's GIT_DIR would aim this at the pushing repository), then
        # the helper's maintenance opt-out back on top.
        env = git_fixture_env.fixture_env({k: v for k, v in os.environ.items() if not k.startswith("GIT_")})
        return subprocess.run(["git", "-C", str(self.repo), "-c", "user.name=fixture",
                               "-c", "user.email=fixture@example.invalid", "-c", "commit.gpgsign=false", *args],
                              check=True, capture_output=True, text=True, env=env).stdout.strip()

    def write(self, relative: str, text: str) -> None:
        path = self.repo / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")

    def commit(self, message: str) -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--no-gpg-sign", "-m", message)
        return self.git("rev-parse", "HEAD")

    def install(self, relative: str, source: str) -> None:
        """SOURCE as the hook's installed copy of RELATIVE, and a placeholder at the head (a commit not older than
        the check)."""
        (self.installed / Path(relative).name).write_text(source, encoding="utf-8")
        self.write(relative, "# the pushed copy; the hook runs the installed one\n")

    def quiet(self, call, *args, **kwargs):
        with contextlib.redirect_stderr(io.StringIO()):
            return call(*args, **kwargs)

    def assertRefusedWithNoVerdict(self, found: list[str], what: str) -> None:
        self.assertTrue(found, f"{what}: a check that crashed alike on both sides passed the push")
        self.assertTrue(any(isinstance(f, self.gate.NoVerdict) for f in found), found)

    def assertToolIntegerNoVerdict(self, call, what: str) -> None:
        with self.assertRaises(self.gate.ToolOutputNoVerdict) as raised:
            call()
        self.assertIn("5000 digits", str(raised.exception), what)

    def reserved_repo(self) -> tuple[str, str]:
        self.install(self.gate.RESERVED_SCRIPT, CRASH)
        self.write(self.gate.RESERVED_LIST, "[]\n")
        self.write(self.gate.RESERVED_SURFACES, "{}\n")
        base = self.commit("base")
        self.write(self.gate.RESERVED_SURFACES, '{"changed": true}\n')
        return base, self.commit("head")

    def test_the_ghostty_reserved_keys_layer(self) -> None:
        base, head = self.reserved_repo()
        found = self.quiet(self.gate.reserved_keys, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "reserved keys")

    def test_the_ui_font_layer(self) -> None:
        # Its --inputs answer still works, so the layer runs; the check itself crashes on both passes.
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\n" + CRASH)
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "ui font")

    def test_the_scanner_layer(self) -> None:
        # A scanner run from the trees, as the real ones are; it crashes the same way in both.
        self.write("scripts/cmux-next/fake-check.py", CRASH)
        self.write("webviews/a.ts", "export const a = 1\n")
        base = self.commit("base")
        self.write("webviews/a.ts", "export const a = 2\n")
        head = self.commit("head")
        scanners = (("Fake check", ["python3", "-I", "{s}/fake-check.py", "{root}"], ("webviews/",)),)
        original = self.gate.SCANNERS
        self.gate.SCANNERS = scanners
        try:
            found = dict(self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False))
        finally:
            self.gate.SCANNERS = original
        self.assertIn("Fake check", found, "a scanner that crashed alike on both sides passed the push")
        self.assertRefusedWithNoVerdict(found["Fake check"], "scanner")

    def test_a_scanner_base_that_crashed_subtracts_nothing(self) -> None:
        # The base crashes after printing a finding the head also has: what a crashed run printed is not its findings.
        self.write("scripts/cmux-next/fake-check.py",
                   "import pathlib, sys\nprint('webviews/a.ts:1: [fake] a finding')\n"
                   "if 'two' not in (pathlib.Path(sys.argv[1]) / 'webviews/a.ts').read_text():\n" + "    " + CRASH
                   + "raise SystemExit(1)\n")
        # Line 1, the finding's line, is the same on both sides, so only the base's crash can tell them apart.
        self.write("webviews/a.ts", "// a finding here\nexport const a = 1\n")
        base = self.commit("base")
        self.write("webviews/a.ts", "// a finding here\nexport const a = 'two'\n")
        head = self.commit("head")
        original = self.gate.SCANNERS
        self.gate.SCANNERS = (("Fake check", ["python3", "-I", "{s}/fake-check.py", "{root}"], ("webviews/",)),)
        try:
            found = dict(self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False))
        finally:
            self.gate.SCANNERS = original
        self.assertIn("Fake check", found, "a finding was subtracted against a base run that crashed")
        self.assertTrue(any("[fake] a finding" in f for f in found["Fake check"]), found)

    def fake_scanner(self, source: str, prefixes=("webviews/",)):
        """SCANNERS as one fake scanner (scripts/cmux-next/fake-check.py with SOURCE), restored after the test."""
        self.write("scripts/cmux-next/fake-check.py", source)
        original = self.gate.SCANNERS
        self.gate.SCANNERS = (("Fake check", ["python3", "-I", "{s}/fake-check.py", "{root}"], prefixes),)
        self.addCleanup(setattr, self.gate, "SCANNERS", original)

    def scanner_push(self) -> tuple[str, str]:
        self.write("webviews/a.ts", "// a finding here\nexport const a = 1\n")
        base = self.commit("base")
        self.write("webviews/a.ts", "// a finding here\nexport const a = 2\n")
        return base, self.commit("head")

    def test_a_scanner_that_exits_outside_its_verdict_codes_refuses(self) -> None:
        # Codex on #40880 (F1): the process-scan checker with a bad baseline row exits 2 ("bad baseline row") on both
        # revisions, prints the same line on both, and gate() returned []: exit 2 counted as a verdict.
        script = SCRIPTS / "check-no-process-scan.py"
        self.write("scripts/cmux-next/check-no-process-scan.py", script.read_text(encoding="utf-8"))
        self.write("scripts/cmux-next/process-scan-baseline.tsv", "cmux-tui/x.rs\tnot-a-count\tkeep\treason\n")
        self.write("cmux-tui/x.rs", "fn a() {}\n")
        base = self.commit("base")
        self.write("cmux-tui/x.rs", "fn a() { let _ = 1; }\n")
        head = self.commit("head")
        name = next(n for n, _, _ in self.gate.SCANNERS if "process scanning" in n)
        original = self.gate.SCANNERS
        self.gate.SCANNERS = tuple(row for row in original if row[0] == name)
        self.addCleanup(setattr, self.gate, "SCANNERS", original)
        found = dict(self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False))
        self.assertIn(name, found, "a scanner that refused to judge (exit 2) on both sides passed the push")
        self.assertRefusedWithNoVerdict(found[name], "process scan exit 2")

    def test_a_scanner_killed_by_a_signal_refuses(self) -> None:
        self.fake_scanner("import os, signal\nprint('webviews/a.ts:1: [fake] half a report')\n"
                          "os.kill(os.getpid(), signal.SIGKILL)\n")
        base, head = self.scanner_push()
        found = dict(self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False))
        self.assertIn("Fake check", found, "a scanner killed by a signal on both sides passed the push")
        self.assertRefusedWithNoVerdict(found["Fake check"], "signal")

    def test_a_scanner_finding_on_both_sides_still_subtracts(self) -> None:
        # The verdict codes take nothing away from old debt: exit 1 with the same finding at the base passes.
        self.fake_scanner("print('webviews/a.ts:1: [fake] old debt')\nraise SystemExit(1)\n")
        base, head = self.scanner_push()
        self.assertEqual(dict(self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)), {})

    # Leo 2026-11-22: a gate refuses only for the pusher's own diff. A NoVerdict is never subtracted (above), but one
    # whose cause is outside the diff (the check gave no verdict at the base too) carries that cause, and on a hook
    # run main() warns with it and lets the push through (own_refusals). One the push's change caused still refuses,
    # and every other run (CI's --base/--head and --commits, which take the check code from the pushed head on both
    # sides) refuses any no verdict, as before (#50633 review B1/B3).

    def test_a_scanner_that_crashes_alike_on_both_sides_warns_and_passes(self) -> None:
        self.fake_scanner(CRASH)
        base, head = self.scanner_push()
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        self.assertRefusedWithNoVerdict(dict(found)["Fake check"], "crash alike")
        refused, warned = self.gate.own_refusals(found, hook=True)
        self.assertEqual(refused, [], "a check broken without the push refused it")
        self.assertEqual(len(warned), 1, warned)
        self.assertIn("WARNING: Fake check", warned[0])
        self.assertIn("no verdict at the base either", warned[0])
        self.assertNotIn("push is refused", warned[0], "the warning that lets the push through says it is refused")
        self.assertEqual(self.gate.own_refusals(found, hook=False), (found, []), "off a hook run it must refuse")

    def test_a_scanner_the_push_crashes_still_refuses(self) -> None:
        # The base judges; only the pushed file crashes the scanner: the push's own change stopped it.
        self.fake_scanner("import pathlib, sys\n"
                          "if '2' in (pathlib.Path(sys.argv[1]) / 'webviews/a.ts').read_text():\n    " + CRASH)
        base, head = self.scanner_push()
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        refused, warned = self.gate.own_refusals(found, hook=True)
        self.assertEqual(warned, [])
        self.assertRefusedWithNoVerdict(dict(refused)["Fake check"], "a crash the push caused")

    def short_timeout(self) -> None:
        original = self.gate.loaded_timeout
        self.gate.loaded_timeout = lambda seconds: 1.0
        self.addCleanup(setattr, self.gate, "loaded_timeout", original)

    def test_a_scanner_that_judged_the_base_and_times_out_at_the_head_refuses(self) -> None:
        # #50633 review B2: a timeout at the head counts as outside the diff only when the base run of the same check
        # gave no verdict too. Here the base judged and only the pushed file hangs the scanner, through run().
        self.short_timeout()
        self.fake_scanner("import pathlib, sys, time\n"
                          "if '2' in (pathlib.Path(sys.argv[1]) / 'webviews/a.ts').read_text():\n    time.sleep(60)\n")
        base, head = self.scanner_push()
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        refused, warned = self.gate.own_refusals(found, hook=True)
        self.assertEqual(warned, [], "a timeout the push caused was warned about and let through")
        self.assertRefusedWithNoVerdict(dict(refused)["Fake check"], "a timeout the push caused")
        self.assertTrue(any("timed out" in r for r in dict(refused)["Fake check"]), refused)

    def test_a_scanner_that_judged_the_base_and_is_killed_at_the_head_refuses(self) -> None:
        self.fake_scanner("import os, pathlib, signal, sys\n"
                          "if '2' in (pathlib.Path(sys.argv[1]) / 'webviews/a.ts').read_text():\n"
                          "    os.kill(os.getpid(), signal.SIGKILL)\n")
        base, head = self.scanner_push()
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        refused, warned = self.gate.own_refusals(found, hook=True)
        self.assertEqual(warned, [])
        self.assertRefusedWithNoVerdict(dict(refused)["Fake check"], "a kill the push caused")

    def test_a_scanner_that_times_out_on_both_sides_warns_and_passes(self) -> None:
        self.short_timeout()
        self.fake_scanner("import time\ntime.sleep(60)\n")
        base, head = self.scanner_push()
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        refused, warned = self.gate.own_refusals(found + [("Other", ["webviews/a.ts:1: [other] a real finding"])],
                                                 hook=True)
        self.assertEqual(refused, [("Other", ["webviews/a.ts:1: [other] a real finding"])],
                         "a real finding beside a timeout must still refuse")
        self.assertEqual(len(warned), 1, warned)
        self.assertIn("timed out", warned[0])

    def test_the_reserved_keys_layer_crashing_alike_warns(self) -> None:
        base, head = self.reserved_repo()
        found = self.quiet(self.gate.reserved_keys, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "reserved keys")
        self.assertEqual(self.gate.own_refusals([(self.gate.RESERVED_CHECK, found)], hook=True)[0], [])

    def run_main(self, push_range=None, argv: list[str] | None = None, hook: bool = False) -> tuple[int, str]:
        """main() with PUSH_RANGE in place of push_range.py: a hook run (--pre-push with the installed copy, off
        GitHub Actions) when HOOK, else CI's --base/--head run (ARGV, by default HEAD against itself)."""
        if push_range is not None:
            original = self.gate.load_push_range
            push_range.manual_range = push_range.given_range  # _main reads it before it takes --base's given_range
            push_range.pushed_ranges = lambda repo, lines, remote: (push_range.given_range(repo, "HEAD", "HEAD"), [])
            self.gate.load_push_range = lambda repo, scripts: push_range
            self.addCleanup(setattr, self.gate, "load_push_range", original)
        self.addCleanup(setattr, self.gate, "HOOK_RUN", False)
        self.commit_any()
        if hook:
            argv = ["--pre-push", "--trusted-scripts-dir", str(self.installed)]
        argv = ["--repo", str(self.repo), "--no-guardrails",
                *(argv or ["--head", "HEAD", "--base", "HEAD"])]
        environ = {k: v for k, v in os.environ.items() if k != "GITHUB_ACTIONS"}
        out = io.StringIO()
        with (unittest.mock.patch.dict(os.environ, environ, clear=True), unittest.mock.patch("sys.stdin", io.StringIO("")),
              contextlib.redirect_stdout(out), contextlib.redirect_stderr(out)):
            try:
                code = self.gate.main(argv)
            except SystemExit as error:  # a CannotDecide off a hook run: SystemExit(message), exit 1
                print(error.code)
                code = 1
        return code, out.getvalue()

    def commit_any(self) -> None:
        self.write("any.txt", "any\n")
        self.commit("any")

    class Unbounded:
        @staticmethod
        def given_range(repo, base, head):
            raise ValueError("refs/heads/x: nothing tells which commits are this push's own; run `git fetch origin`")

    def cannot_decide(self):
        gate = self.gate

        class Broken:
            @staticmethod
            def given_range(repo, base, head):
                raise gate.CannotDecide("prepush-gate: lint-tools.lock is missing; rerun scripts/install-git-hooks.sh")
        return Broken

    def test_an_unbounded_hook_push_warns_and_passes(self) -> None:
        code, out = self.run_main(self.Unbounded, hook=True)
        self.assertEqual(code, 0, out)
        self.assertIn("goes through UNCHECKED", out)
        self.assertIn("git fetch origin", out)

    def test_an_unbounded_ci_run_still_fails(self) -> None:
        code, out = self.run_main(self.Unbounded)
        self.assertEqual(code, 1, out)
        self.assertNotIn("UNCHECKED", out)

    def test_a_hook_gate_that_cannot_decide_warns_and_passes(self) -> None:
        code, out = self.run_main(self.cannot_decide(), hook=True)
        self.assertEqual(code, 0, out)
        self.assertIn("lint-tools.lock is missing", out)
        self.assertIn("goes through UNCHECKED", out)

    def test_a_ci_gate_that_cannot_decide_still_fails(self) -> None:
        code, out = self.run_main(self.cannot_decide())
        self.assertEqual(code, 1, out)
        self.assertIn("lint-tools.lock is missing", out)
        self.assertNotIn("UNCHECKED", out)

    def test_a_ci_run_with_a_no_verdict_fails(self) -> None:
        # CI's --base/--head run: the scanner crashes alike on both sides, which a hook run warns about. Here it fails.
        self.fake_scanner(CRASH)
        base, head = self.scanner_push()
        code, out = self.run_main(argv=["--only", "scanners", "--base", base, "--head", head])
        self.assertEqual(code, 1, out)
        self.assertIn("push refused", out)
        self.assertNotIn("goes through unchecked", out)

    def test_a_ci_run_of_a_push_that_breaks_its_checker_fails(self) -> None:
        # B1: off a hook run the check code is the pushed head's on both sides, so a push that breaks the checker
        # makes it stop at the base too ("no verdict at the base either"). CI must still fail it.
        self.fake_scanner("print('webviews/a.ts:1: [fake] old debt')\nraise SystemExit(1)\n")
        self.write("webviews/a.ts", "// a finding here\nexport const a = 1\n")
        base = self.commit("base")
        self.write("scripts/cmux-next/fake-check.py", CRASH)  # the push breaks the checker
        self.write("webviews/a.ts", "// a finding here\nexport const a = 2\n")
        head = self.commit("head")
        found = self.quiet(self.gate.gate, self.repo, base, head, {"scanners"}, False)
        self.assertTrue(all(r.outside for r in dict(found)["Fake check"]), "the fixture is the review's case")
        code, out = self.run_main(argv=["--only", "scanners", "--base", base, "--head", head])
        self.assertEqual(code, 1, out)
        self.assertIn("Fake check", out)
        self.assertNotIn("UNCHECKED", out)

    def test_a_deleted_input_is_the_push_s_own_and_refuses(self) -> None:
        found = self.gate.deleted_input_refusals("Some check", ["a.json"])
        self.assertEqual(self.gate.own_refusals([("Some check", found)], hook=True), ([("Some check", found)], []))

    def test_gate_own_never_takes_a_no_verdict_off(self) -> None:
        # A merge: the upstream range's run crashes the same way as the push's own, and must not take its refusal off.
        base, upstream = self.reserved_repo()
        self.write("own.txt", "own\n")
        head = self.commit("own")
        own = sys.modules[self.gate.PUSH_RANGE_MODULE].OwnRange(head=head, base=upstream, before=((base, upstream),))
        found = dict(self.quiet(self.gate.gate_own, self.repo, own, {"reserved"}, False, self.installed))
        self.assertIn(self.gate.RESERVED_CHECK, found, "the upstream run's crash took the push's own crash off")
        self.assertRefusedWithNoVerdict(found[self.gate.RESERVED_CHECK], "gate_own")


    # #41818 review: a gate that passes what it could not read. Each layer below kept only its finding lines from a
    # tool run, or read "no output" as "no findings", so a tool that could not read the file (a parse error, a bad
    # config, a crash, a timeout) passed the push. Each must now give a refusal no base run can take off.

    def fake_tool(self, name: str, body: str) -> Path:
        tool = Path(self.tmp.name) / name
        tool.write_text("#!/usr/bin/env python3\nimport sys\n" + body, encoding="utf-8")
        tool.chmod(0o755)
        return tool

    def swift_tree(self) -> Path:
        tree = Path(self.tmp.name) / "tree"
        (tree / "Sources").mkdir(parents=True)
        (tree / "Sources" / "A.swift").write_text("let a = (\n", encoding="utf-8")
        return tree

    def assertNoVerdictText(self, out: str, what: str) -> None:
        self.assertTrue(self.gate.no_verdict(1 if out else 0, out), f"{what}: a run that could not read the file "
                                                                    f"passed as no findings: {out!r}")

    def test_ast_grep_that_errors_with_no_list_is_no_verdict(self) -> None:
        # A config error: exit 1, nothing on stdout. `stdout or "[]"` read it as no matches.
        tool = self.fake_tool("ast-grep", "print('Error: Cannot parse rule sgconfig.yml', file=sys.stderr)\n"
                                          "raise SystemExit(1)\n")
        tree = self.swift_tree()
        out = self.gate.ast_grep(tool, tree / "sgconfig.yml", tree, ["Sources/A.swift"])
        self.assertNoVerdictText(out, "ast-grep")

    def test_ast_grep_that_crashes_is_no_verdict(self) -> None:
        tool = self.fake_tool("ast-grep", "print('[]')\nraise SystemExit(101)\n")
        tree = self.swift_tree()
        self.assertNoVerdictText(self.gate.ast_grep(tool, tree / "sgconfig.yml", tree, ["Sources/A.swift"]), "ast-grep")

    def test_ast_grep_that_prints_json_of_the_wrong_shape_is_no_verdict(self) -> None:
        # #41827 review (F1): valid JSON that is not a list of matches (an error object, a match with no file) made
        # m["file"] raise TypeError and crash the gate instead of refusing.
        tree = self.swift_tree()
        for printed in ('{"error": "rule sgconfig.yml failed"}', '[{"ruleId": "x"}]',
                        '[{"file": "Sources/A.swift", "range": {"start": {}}, "ruleId": "x", "message": "m"}]'):
            with self.subTest(printed=printed):
                tool = self.fake_tool("ast-grep", f"print({printed!r})\n")
                out = self.gate.ast_grep(tool, tree / "sgconfig.yml", tree, ["Sources/A.swift"])
                self.assertNoVerdictText(out, "ast-grep wrong-shape JSON")

    def test_ast_grep_clean_and_matching_runs_still_judge(self) -> None:
        tree = self.swift_tree()
        clean = self.fake_tool("ast-grep", "print('[]')\n")
        self.assertEqual(self.gate.ast_grep(clean, tree / "sgconfig.yml", tree, ["Sources/A.swift"]), "")
        match = ('[{"file": "Sources/A.swift", "range": {"start": {"line": 0}}, "ruleId": "no-try-bang", '
                 '"message": "no try!"}]')
        found = self.fake_tool("ast-grep", f"print({match!r})\nraise SystemExit(1)\n")
        out = self.gate.ast_grep(found, tree / "sgconfig.yml", tree, ["Sources/A.swift"])
        self.assertEqual(out, "Sources/A.swift:1: [no-try-bang] no try!")
        self.assertFalse(self.gate.no_verdict(1, out), out)

    def test_swiftformat_that_cannot_parse_the_file_is_no_verdict(self) -> None:
        tool = self.fake_tool("swiftformat", "print('error: Unexpected end of file at 2:1 in Sources/A.swift.', "
                                             "file=sys.stderr)\nraise SystemExit(70)\n")
        tree = self.swift_tree()
        out = self.gate.swiftformat(tool, tree / "swiftformat.conf", tree, ["Sources/A.swift"])
        self.assertNoVerdictText(out, "SwiftFormat")

    def test_swiftlint_that_cannot_read_its_config_is_no_verdict(self) -> None:
        tool = self.fake_tool("swiftlint", "print('Could not read configuration: swiftlint.yml', file=sys.stderr)\n"
                                           "raise SystemExit(1)\n")
        tree = self.swift_tree()
        out = self.gate.swiftlint(tool, tree / "swiftlint.yml", tree, ["Sources/A.swift"])
        self.assertNoVerdictText(out, "SwiftLint")

    def test_swiftlint_serious_violations_still_judge(self) -> None:
        tool = self.fake_tool("swiftlint", "print('Sources/A.swift:1:9: error: Syntax Violation: x (rule)')\n"
                                           "raise SystemExit(2)\n")
        tree = self.swift_tree()
        out = self.gate.swiftlint(tool, tree / "swiftlint.yml", tree, ["Sources/A.swift"])
        self.assertIn("Sources/A.swift:1:9", out)
        self.assertFalse(self.gate.no_verdict(1, out), out)

    def test_rustfmt_that_times_out_is_no_verdict(self) -> None:
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        (tree / "cmux-tui/crates/x/src").mkdir(parents=True)
        (tree / "cmux-tui/crates/x/src/lib.rs").write_text("fn a() {}\n", encoding="utf-8")
        config = Path(self.tmp.name) / "rustfmt.toml"
        config.write_text("", encoding="utf-8")
        (self.repo / "cmux-tui").mkdir()
        hang = subprocess.TimeoutExpired(["rustfmt"], 60)
        with self.rustfmt_on_path(), mock.patch.object(self.gate.subprocess, "run", side_effect=hang):
            out = self.quiet(self.gate.rustfmt, self.repo, config, tree, ["cmux-tui/crates/x/src/lib.rs"])
        self.assertNoVerdictText(out, "rustfmt")

    @contextlib.contextmanager
    def rustfmt_on_path(self):
        """Put a filesystem rustfmt fixture on PATH before mocking its run, so the gate's availability precheck is
        exercised on a machine with or without a real install (#41945 review, F3/F4)."""
        from unittest import mock  # noqa: PLC0415
        folder = Path(self.tmp.name) / "rustfmt-fixture"
        folder.mkdir(exist_ok=True)
        fake = folder / "rustfmt"
        fake.write_text("fixture\n", encoding="utf-8")
        fake.chmod(0o644)
        with mock.patch.dict(os.environ, {"PATH": str(folder)}):
            yield

    def test_a_whats_new_validator_that_crashes_refuses(self) -> None:
        # The validator at the head raises on the highlight (not a ValueError, so not a finding): it fell open.
        self.write("scripts/whats-new/digest.py", "def parse(name, text):\n    raise KeyError('category')\n\n\n"
                                                  "def entry_problems(entry):\n    return []\n")
        self.write("scripts/whats-new/validate.py", "")
        self.write(self.gate.HIGHLIGHTS_DIR + "a.md", "title: A\n\nOne.\n")
        base = self.commit("base")
        self.write(self.gate.HIGHLIGHTS_DIR + "a.md", "title: B\n\nTwo.\n")
        head = self.commit("head")
        found = self.quiet(self.gate.highlight_problems, self.repo, base, head)
        self.assertRefusedWithNoVerdict(found, "highlights")

    def test_a_whats_new_result_of_the_wrong_shape_refuses(self) -> None:
        # #41827 review: the result was checked to be a dict, not its values. A problem that is not a string raised
        # TypeError in the loop after the try and crashed the gate instead of refusing.
        self.write("scripts/whats-new/digest.py", "def parse(name, text):\n    return text\n\n\n"
                                                  "def entry_problems(entry):\n    return [{'not': 'a string'}]\n")
        self.write("scripts/whats-new/validate.py", "")
        self.write(self.gate.HIGHLIGHTS_DIR + "a.md", "title: A\n\nOne.\n")
        base = self.commit("base")
        self.write(self.gate.HIGHLIGHTS_DIR + "a.md", "title: B\n\nTwo.\n")
        head = self.commit("head")
        found = self.quiet(self.gate.highlight_problems, self.repo, base, head)
        self.assertRefusedWithNoVerdict(found, "highlights wrong shape")

    def test_a_cargo_locks_checker_that_crashes_refuses(self) -> None:
        from unittest import mock  # noqa: PLC0415
        self.install(self.gate.CARGO_LOCKS_SCRIPT, CRASH)
        self.write("cmux-tui/Cargo.toml", "[workspace]\n")
        base = self.commit("base")
        self.write("cmux-tui/Cargo.toml", "[workspace]\nmembers = []\n")
        head = self.commit("head")
        with mock.patch.object(self.gate.shutil, "which", return_value="/usr/bin/cargo"):
            found = self.quiet(self.gate.cargo_lock_drift, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "cargo locks")


    # #41827 review: a checker's "findings" exit with no finding the gate can read is no verdict, not a pass.

    def test_swiftformat_exit_1_with_no_finding_line_is_no_verdict(self) -> None:
        tool = self.fake_tool("swiftformat", "print('Source input did not pass lint check.', file=sys.stderr)\n"
                                             "raise SystemExit(1)\n")
        tree = self.swift_tree()
        out = self.gate.swiftformat(tool, tree / "swiftformat.conf", tree, ["Sources/A.swift"])
        self.assertNoVerdictText(out, "SwiftFormat exit 1, no finding")

    def test_swiftlint_violations_exit_with_no_located_line_is_no_verdict(self) -> None:
        tool = self.fake_tool("swiftlint", "print('Done linting! Found 1 violation, 1 serious in 1 file.')\n"
                                           "raise SystemExit(2)\n")
        tree = self.swift_tree()
        out = self.gate.swiftlint(tool, tree / "swiftlint.yml", tree, ["Sources/A.swift"])
        self.assertNoVerdictText(out, "SwiftLint exit 2, no located finding")

    def rustfmt_failing(self, stderr: bytes) -> str:
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        (tree / "cmux-tui/crates/x/src").mkdir(parents=True, exist_ok=True)
        (tree / "cmux-tui/crates/x/src/lib.rs").write_text("fn a() {}\n", encoding="utf-8")
        config = Path(self.tmp.name) / "rustfmt.toml"
        config.write_text("", encoding="utf-8")
        (self.repo / "cmux-tui").mkdir(exist_ok=True)
        done = subprocess.CompletedProcess(["rustfmt"], 101, stdout=b"", stderr=stderr)
        with self.rustfmt_on_path(), mock.patch.object(self.gate.subprocess, "run", return_value=done):
            return self.quiet(self.gate.rustfmt, self.repo, config, tree, ["cmux-tui/crates/x/src/lib.rs"])

    def test_rustfmt_that_panics_is_no_verdict(self) -> None:
        out = self.rustfmt_failing(b"thread 'main' panicked at src/formatting.rs:1:1\n")
        self.assertNoVerdictText(out, "rustfmt panic")

    def test_rustfmt_missing_from_the_toolchain_still_warns_and_passes(self) -> None:
        out = self.rustfmt_failing(b"error: 'rustfmt' is not installed for the toolchain '1.90.0'\n")
        self.assertEqual(out, "")

    # #41945 review (P1): the "is rustfmt there" probe read PATH entries from the gate's own folder, but rustfmt runs in
    # cmux-tui/, so with PATH=. or an empty entry the two disagreed: a rustfmt in cmux-tui/ that fails was never
    # looked for, and the layer warned "no rustfmt on PATH" and passed. The lookup is now made from cmux-tui/ and the
    # file it finds is the one run.

    def rustfmt_from_path(self, path_value: str, in_scope: bool, in_gate_cwd: bool) -> str:
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        (tree / "cmux-tui/crates/x/src").mkdir(parents=True, exist_ok=True)
        (tree / "cmux-tui/crates/x/src/lib.rs").write_text("fn a() {}\n", encoding="utf-8")
        config = Path(self.tmp.name) / "rustfmt.toml"
        config.write_text("", encoding="utf-8")
        scope = self.repo / "cmux-tui"
        gate_cwd = Path(self.tmp.name) / "gate-cwd"
        for folder, wanted in ((scope, in_scope), (gate_cwd, in_gate_cwd)):
            folder.mkdir(parents=True, exist_ok=True)
            fake = folder / "rustfmt"
            if wanted:
                # A rustfmt that crashes: run, it is no verdict; never looked for, the layer passes.
                fake.write_text("#!/bin/sh\necho \"thread 'main' panicked at src/lib.rs:1:1\" >&2\nexit 101\n")
                fake.chmod(0o755)
            elif fake.exists():
                fake.unlink()
        saved = os.getcwd()
        os.chdir(gate_cwd)
        try:
            with mock.patch.dict(os.environ, {"PATH": path_value}):
                return self.quiet(self.gate.rustfmt, self.repo, config, tree, ["cmux-tui/crates/x/src/lib.rs"])
        finally:
            os.chdir(saved)

    def test_a_rustfmt_found_through_a_relative_path_entry_is_the_one_run(self) -> None:
        for path_value in (".", "", ":/nonexistent", "./"):
            with self.subTest(path=path_value):
                out = self.rustfmt_from_path(path_value, in_scope=True, in_gate_cwd=False)
                self.assertNoVerdictText(out, f"PATH={path_value!r}, a crashing rustfmt in cmux-tui/")

    def test_a_rustfmt_only_in_the_gates_own_folder_is_not_the_one_run(self) -> None:
        # The other direction: PATH=. names the gate's folder to the probe, but rustfmt runs in cmux-tui/, where there
        # is none; that is "no rustfmt here", which warns, not a launch failure.
        self.assertEqual(self.rustfmt_from_path(".", in_scope=False, in_gate_cwd=True), "")

    def test_rustfmt_launch_paths_are_absolute_with_a_relative_repo(self) -> None:
        """dep-fleet-6 F1: --repo . must not make a PATH binary or rustfmt config relative to cmux-tui/."""
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        source_path = tree / "cmux-tui/crates/x/src/lib.rs"
        source_path.parent.mkdir(parents=True)
        source = b"fn a() {}\n"
        source_path.write_bytes(source)
        (self.repo / "cmux-tui/crates/x").mkdir(parents=True)
        config = self.repo / "cmux-tui/rustfmt.toml"
        config.write_text("", encoding="utf-8")
        fake = self.repo / "cmux-tui/rustfmt"
        fake.write_text("fixture\n", encoding="utf-8")
        fake.chmod(0o644)
        caller = Path(self.tmp.name) / "caller"
        caller.mkdir()
        saved = Path.cwd()
        try:
            os.chdir(caller)
            relative_repo = Path(os.path.relpath(self.repo, caller))
            relative_config = Path(os.path.relpath(config, caller))
            done = subprocess.CompletedProcess([], 0, stdout=source, stderr=b"")
            with mock.patch.dict(os.environ, {"PATH": "."}), mock.patch.object(
                    self.gate.subprocess, "run", return_value=done) as launched:
                out = self.quiet(self.gate.rustfmt, relative_repo, relative_config, tree,
                                 ["cmux-tui/crates/x/src/lib.rs"])
        finally:
            os.chdir(saved)
        self.assertEqual(out, "")
        call_args, kwargs = launched.call_args
        command = call_args[0]
        self.assertTrue(Path(command[0]).is_absolute(), command)
        self.assertTrue(Path(command[command.index("--config-path") + 1]).is_absolute(), command)
        self.assertTrue(Path(kwargs["cwd"]).is_absolute(), kwargs)

    def test_relative_repo_runs_the_rustfmt_proxy_with_its_config(self) -> None:
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        source = tree / "cmux-tui/src/lib.rs"
        source.parent.mkdir(parents=True)
        source.write_text("fn a() {}\n")
        scope = self.repo / "cmux-tui"
        scope.mkdir()
        (scope / "rustfmt.toml").write_text("expected config\n")
        proxy = scope / "rustup"
        proxy.write_text(f"#!{sys.executable}\nimport pathlib, sys\n"
                         "assert pathlib.Path(sys.argv[0]).name == 'rustfmt', sys.argv\n"
                         "config = pathlib.Path(sys.argv[sys.argv.index('--config-path') + 1])\n"
                         "assert config.read_text() == 'expected config\\n'\n"
                         "sys.stdout.write(sys.stdin.read())\n")
        proxy.chmod(0o755)
        (scope / "rustfmt").symlink_to("rustup")
        saved = Path.cwd()
        try:
            os.chdir(self.repo)
            for path in (".", "", "./", ":/nonexistent"):
                with self.subTest(path=path), mock.patch.dict(os.environ, {"PATH": path}):
                    result = self.gate.rustfmt(Path("."), Path("cmux-tui/rustfmt.toml"), tree,
                                               ["cmux-tui/src/lib.rs"])
                    self.assertEqual(result, "")
        finally:
            os.chdir(saved)

    def test_formatters_run_relative_tools_and_configs_from_another_cwd(self) -> None:
        tree = self.swift_tree()
        saved = Path.cwd()
        try:
            os.chdir(self.tmp.name)
            for layer, flag, output in (("ast_grep", "-c", "[]"), ("swiftformat", "--config", ""),
                                        ("swiftlint", "--config", "")):
                with self.subTest(layer=layer):
                    config = tree / (layer + ".conf")
                    config.write_text("expected config\n")
                    tool = self.fake_tool(layer, "from pathlib import Path\n"
                                          f"assert Path(sys.argv[sys.argv.index({flag!r}) + 1]).read_text() == "
                                          "'expected config\\n'\n" + f"print({output!r})\n")
                    result = getattr(self.gate, layer)(tool.relative_to(self.tmp.name),
                                                       config.relative_to(self.tmp.name),
                                                       tree.relative_to(self.tmp.name), ["Sources/A.swift"])
                    self.assertEqual(result, "")
        finally:
            os.chdir(saved)

    def test_relative_repo_makes_rustfmt_launch_paths_absolute(self) -> None:
        from unittest import mock  # noqa: PLC0415
        tree = Path(self.tmp.name) / "tree"
        source = tree / "cmux-tui/src/lib.rs"
        source.parent.mkdir(parents=True)
        source.write_text("fn a() {}\n", encoding="utf-8")
        (self.repo / "cmux-tui").mkdir()
        config = self.repo / "cmux-tui/rustfmt.toml"
        config.write_text("", encoding="utf-8")
        fake = self.repo / "cmux-tui/rustfmt"
        fake.write_text("fixture\n", encoding="utf-8")
        caller = Path(self.tmp.name) / "caller"
        caller.mkdir()
        saved = Path.cwd()
        try:
            os.chdir(caller)
            relative_repo = Path(os.path.relpath(self.repo, caller))
            relative_config = Path(os.path.relpath(config, caller))
            done = subprocess.CompletedProcess([], 0, stdout=b"fn a() {}\n", stderr=b"")
            with mock.patch.dict(os.environ, {"PATH": "."}), mock.patch.object(
                    self.gate.subprocess, "run", return_value=done) as launched:
                result = self.quiet(self.gate.rustfmt, relative_repo, relative_config, tree,
                                    ["cmux-tui/src/lib.rs"])
        finally:
            os.chdir(saved)
        self.assertEqual(result, "")
        command = launched.call_args.args[0]
        self.assertTrue(Path(command[0]).is_absolute(), command)
        self.assertTrue(Path(command[command.index("--config-path") + 1]).is_absolute(), command)
        self.assertTrue(Path(launched.call_args.kwargs["cwd"]).is_absolute(), launched.call_args)

    def test_a_cargo_locks_exit_1_with_no_stale_line_refuses(self) -> None:
        from unittest import mock  # noqa: PLC0415
        self.install(self.gate.CARGO_LOCKS_SCRIPT, "print('checking 30 workspaces')\nraise SystemExit(1)\n")
        self.write("cmux-tui/Cargo.toml", "[workspace]\n")
        base = self.commit("base")
        self.write("cmux-tui/Cargo.toml", "[workspace]\nmembers = []\n")
        head = self.commit("head")
        with mock.patch.object(self.gate.shutil, "which", return_value="/usr/bin/cargo"):
            found = self.quiet(self.gate.cargo_lock_drift, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "cargo locks exit 1, no stale line")

    def test_a_reserved_keys_exit_1_with_no_finding_refuses(self) -> None:
        self.install(self.gate.RESERVED_SCRIPT, "raise SystemExit(1)\n")
        self.write(self.gate.RESERVED_LIST, "[]\n")
        self.write(self.gate.RESERVED_SURFACES, "{}\n")
        base = self.commit("base")
        self.write(self.gate.RESERVED_SURFACES, '{"changed": true}\n')
        head = self.commit("head")
        found = self.quiet(self.gate.reserved_keys, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "reserved keys exit 1, no finding")

    def test_a_ui_font_exit_1_with_only_its_summary_refuses(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\nprint('ui font: 1 finding(s).')\n"
                                               "raise SystemExit(1)\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "ui font exit 1, only its summary")

    def test_a_ui_font_exit_0_with_a_nonzero_summary_refuses(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\nprint('ui font: 1 finding(s).')\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "ui font exit 0 with a nonzero summary")

    def test_a_ui_font_5000_digit_summary_count_is_no_verdict(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\nprint('ui font: " + "9" * 5000 + " finding(s).')\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        with self.assertRaises(self.gate.ToolOutputNoVerdict) as raised:
            self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertIn("5000 digits", str(raised.exception))

    def test_tool_output_location_line_is_bounded(self) -> None:
        huge = "9" * 5000
        self.assertToolIntegerNoVerdict(
            lambda: self.gate.normalize(f"Sources/A.swift:{huge}: finding", self.repo), "location line")

    def test_tool_output_ratchet_count_is_bounded(self) -> None:
        huge = "9" * 5000
        self.assertToolIntegerNoVerdict(
            lambda: self.gate._ratchet_rows(f"A.swift\t{huge}\n", (0,), 1), "ratchet count")

    def test_tool_output_diff_hunk_line_is_bounded(self) -> None:
        from unittest import mock  # noqa: PLC0415
        huge = "9" * 5000
        with mock.patch.object(self.gate, "git", return_value=f"+++ b/A.swift\n@@ -1 +{huge} @@\n".encode()):
            self.assertToolIntegerNoVerdict(
                lambda: self.gate.conflict_markers(self.repo, "base", "head"), "diff hunk line")

    def test_tool_output_cat_file_size_is_bounded(self) -> None:
        from unittest import mock  # noqa: PLC0415
        huge = "9" * 5000
        scripts = self.tmp.name + "/trusted"
        Path(scripts).mkdir()
        for name in self.gate.TRUSTED_COPIES:
            (Path(scripts) / name).write_bytes(b"")
        with mock.patch.object(self.gate, "DEFAULT_BASE_REFS", ("ref",)), \
                mock.patch.object(self.gate, "rev_ok", return_value=True), \
                mock.patch.object(self.gate.git_batch, "run", return_value=type("Result", (), {
                    "stdout": f"oid blob {huge}\n".encode()
                })()):
            self.assertToolIntegerNoVerdict(
                lambda: self.gate.stale_hook_warning(self.repo, Path(scripts)), "cat-file size")

    def test_tool_output_arch_line_is_bounded(self) -> None:
        from unittest import mock  # noqa: PLC0415
        huge = "9" * 5000
        module = type("Arch", (), {"push_refusals": lambda *_: (
            [("row", f"arch-ratchet: bad\n  A.swift:{huge}: text")], [])})()
        with mock.patch.object(self.gate, "_load_script", return_value=module):
            self.assertToolIntegerNoVerdict(
                lambda: self.gate.advisory_arch(self.repo, []), "arch line")

    def test_tool_output_advisory_line_is_bounded(self) -> None:
        huge = "9" * 5000
        self.assertToolIntegerNoVerdict(
            lambda: self.gate._record_findings("layer", self.repo, [("name", [f"A.swift:{huge}: text"])])
            , "advisory line")

    def test_tool_output_process_pid_is_bounded(self) -> None:
        from unittest import mock  # noqa: PLC0415
        huge = "9" * 5000
        process = type("Result", (), {"stdout": f"{huge} 1\n"})()
        with mock.patch.object(self.gate.subprocess, "run", return_value=process):
            self.assertToolIntegerNoVerdict(lambda: self.gate._descendants(1), "process PID")

    # #41888 review (F2): the reserved-key and UI-font layers took any nonempty output as findings, so a checker that
    # printed "could not read checker input" on both revisions subtracted to [] and the push passed.

    def test_a_reserved_keys_line_in_no_finding_shape_refuses(self) -> None:
        self.install(self.gate.RESERVED_SCRIPT, "print('could not read checker input')\nraise SystemExit(1)\n")
        self.write(self.gate.RESERVED_LIST, "[]\n")
        self.write(self.gate.RESERVED_SURFACES, "{}\n")
        base = self.commit("base")
        self.write(self.gate.RESERVED_SURFACES, '{"changed": true}\n')
        head = self.commit("head")
        found = self.quiet(self.gate.reserved_keys, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "reserved keys, unreadable output alike on both sides")

    def test_a_ui_font_line_in_no_finding_shape_refuses(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\nprint('could not read checker input')\n"
                                               "print('ui font: 1 finding(s).')\nraise SystemExit(1)\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "ui font, unreadable output alike on both sides")

    # #41945 review (F1): any nonempty exit-0 answer to --inputs was taken as the paths the check reads, so a
    # diagnostic there became the changed-path set, matched no changed file, and the check was skipped (passed).
    # Only an answer whose every line is a repository path is the check's inputs; else the check runs.

    def test_a_ui_font_inputs_answer_that_is_not_repo_paths_runs_the_check(self) -> None:
        for answer in ("could not list INPUTS: config missing", "Traceback (most recent call last):", "error",
                       "/abs/inputs/", "../outside/", "webviews/../src/", "webviews/src/"):
            with self.subTest(answer=answer):
                self.install(self.gate.UI_FONT_SCRIPT,
                             "import sys\n"
                             f"if '--inputs' in sys.argv:\n    print({answer!r})\n    raise SystemExit(0)\n"
                             "if '--base' in sys.argv:\n    print('webviews/src/a.css: names Inter')\n"
                             "    print('ui font: 1 finding(s).')\n    raise SystemExit(1)\n"
                             "print('ui font: ok')\n")
                self.write("webviews/src/a.css", "a {}\n")
                base = self.commit(f"base {answer}")
                self.write("webviews/src/a.css", "b {}\n")
                head = self.commit(f"head {answer}")
                found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
                # webviews/src/ is a path the push changes, so the check runs there too (the control row).
                self.assertEqual(found, ["webviews/src/a.css: names Inter"],
                                 f"--inputs answer {answer!r}: the check was skipped instead of judging the push")

    def test_a_ui_font_inputs_answer_of_nested_repo_paths_still_skips_an_unrelated_push(self) -> None:
        # The real answer names a file inside a folder it also names (desktop.css under webviews/src/): it is a path
        # list, so a push that changes none of them still skips the check.
        ran = Path(self.tmp.name) / "ui-font-ran"
        self.install(self.gate.UI_FONT_SCRIPT,
                     "import sys\nif '--inputs' in sys.argv:\n"
                     "    print('webviews/src/\\nwebviews/src/pages/shared/desktop.css\\nschemas/pin.json')\n"
                     f"    raise SystemExit(0)\nopen({str(ran)!r}, 'a').write('ran\\n')\nprint('ui font: ok')\n")
        self.write("webviews/src/pages/shared/desktop.css", "a {}\n")
        self.write("schemas/pin.json", "{}\n")
        self.write("other.txt", "a\n")
        base = self.commit("base")
        self.write("other.txt", "b\n")
        head = self.commit("head")
        self.assertEqual(self.quiet(self.gate.ui_font, self.repo, base, head, self.installed), [])
        self.assertFalse(ran.exists(), "a push that changes none of the check's inputs ran it")

    # #41945 review (F2): every line starting `ui font:` was dropped before the shape check, so a diagnostic in that
    # prefix (`ui font: could not read ...`) with exit 0 read as a clean run. Only its two summary lines are dropped.

    def test_a_ui_font_diagnostic_in_its_summary_prefix_refuses(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\n"
                                               "print('ui font: could not read schemas/type-scale/type-scale.json')\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        found = self.quiet(self.gate.ui_font, self.repo, base, head, self.installed)
        self.assertRefusedWithNoVerdict(found, "ui font, a `ui font:` diagnostic with exit 0")

    def test_a_ui_font_clean_run_still_passes(self) -> None:
        self.install(self.gate.UI_FONT_SCRIPT, "import sys\nif '--inputs' in sys.argv:\n    print('webviews/')\n"
                                               "    raise SystemExit(0)\nprint('ui font: ok')\n")
        self.write("webviews/a.css", "a {}\n")
        base = self.commit("base")
        self.write("webviews/a.css", "b {}\n")
        head = self.commit("head")
        self.assertEqual(self.quiet(self.gate.ui_font, self.repo, base, head, self.installed), [])

    # #41851 review (F1): escaped() read lines[index] before checking INDEX against the file (a negative index read
    # the last line; one past the end raised IndexError in the comment walk and crashed the gate) and read any path
    # ast-grep named, inside the tree or not. An escape it cannot place in the tree escapes nothing.

    def test_ast_grep_match_outside_the_file_or_tree_is_still_a_finding(self) -> None:
        tree = self.swift_tree()
        # No final newline: line -1 is the escaped line itself.
        (tree / "Sources" / "A.swift").write_text("let a = try! b() // crash-allow: reviewed", encoding="utf-8")
        (Path(self.tmp.name) / "Outside.swift").write_text("let a = try! b() // crash-allow: reviewed",
                                                           encoding="utf-8")
        for file, line in (("Sources/A.swift", 5), ("Sources/A.swift", -1), ("../Outside.swift", 0),
                           (str(Path(self.tmp.name) / "Outside.swift"), 0)):
            with self.subTest(file=file, line=line):
                match = json.dumps([{"file": file, "range": {"start": {"line": line}}, "ruleId": "no-try-bang",
                                     "message": "no try!"}])
                tool = self.fake_tool("ast-grep", f"print({match!r})\nraise SystemExit(1)\n")
                out = self.gate.ast_grep(tool, tree / "sgconfig.yml", tree, ["Sources/A.swift"])
                self.assertEqual(out, f"{file}:{line + 1}: [no-try-bang] no try!")

    def test_ast_grep_escape_on_the_line_still_escapes(self) -> None:
        tree = self.swift_tree()
        (tree / "Sources" / "A.swift").write_text("let a = try! b() // crash-allow: reviewed\n", encoding="utf-8")
        match = json.dumps([{"file": "Sources/A.swift", "range": {"start": {"line": 0}}, "ruleId": "no-try-bang",
                             "message": "no try!"}])
        tool = self.fake_tool("ast-grep", f"print({match!r})\nraise SystemExit(1)\n")
        self.assertEqual(self.gate.ast_grep(tool, tree / "sgconfig.yml", tree, ["Sources/A.swift"]), "")

    def test_real_finding_lines_still_subtract(self) -> None:
        # The shapes the two checkers print: old debt on both sides is not the push's.
        self.install(self.gate.RESERVED_SCRIPT, "print('action-surfaces.json: a.b takes Ghostty\\'s cmd+d (split, "
                                                "reserved for split)')\nraise SystemExit(1)\n")
        self.write(self.gate.RESERVED_LIST, "[]\n")
        self.write(self.gate.RESERVED_SURFACES, "{}\n")
        base = self.commit("base")
        self.write(self.gate.RESERVED_SURFACES, '{"changed": true}\n')
        head = self.commit("head")
        self.assertEqual(self.quiet(self.gate.reserved_keys, self.repo, base, head, self.installed), [])



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    unexpected = [str(t) for t in result.unexpectedSuccesses]
    return (result.testsRun, len(result.skipped), len(result.expectedFailures), failures, errors, unexpected)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_PREPUSH_NO_VERDICT_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    NoVerdictNeverSubtracts.setUpClass()
    _get_prepush_repo_template()
    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    total_expected_failures = 0
    all_failures = []
    all_errors = []
    all_unexpected = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, exp_fail, failures, errors, unexpected in pool.imap_unordered(
            _run_case_worker, work, chunksize=1
        ):
            total_run += tests_run
            total_skipped += skipped
            total_expected_failures += exp_fail
            all_failures.extend(failures)
            all_errors.extend(errors)
            all_unexpected.extend(unexpected)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    for test_id in all_unexpected:
        sys.stderr.write("=" * 70 + "\n")
        sys.stderr.write(f"UNEXPECTED SUCCESS: {test_id}\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors or all_unexpected:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        if total_expected_failures:
            parts.append(f"expected failures={total_expected_failures}")
        if all_unexpected:
            parts.append(f"unexpected successes={len(all_unexpected)}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    infos = []
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_expected_failures:
        infos.append(f"expected failures={total_expected_failures}")
    if infos:
        sys.stderr.write(f"OK ({', '.join(infos)})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
