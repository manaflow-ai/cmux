"""scripts/ci/merged_compile_gate.py: a lander compiles the merge commit, not the head, before it merges.

The replay is cmux#73303 (2026-12-03). Its head 259c573e compiled on its own base, and so did #73209's. #73209 merged
first; then #73303 merged at 03:33:36Z, and the merge 5777c33f left CloudMoveCore with two `pick` parameters, so
feat-cmux-next stopped compiling until #73355. GitHub's merge commit for #73303 (head merged with the tip f920bcf9)
does not compile: the fleet's `cmux-ci compile-check --ref 5777c33f --app --release` (job 58a54568b2688d1d36de24ef)
printed the lines in FLEET_73303 and exited 1. The gate compiles that commit and refuses the merge.
"""

from __future__ import annotations

import importlib.util
import json
import os
import pathlib
import shlex
import stat
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/merged_compile_gate.py"
spec = importlib.util.spec_from_file_location("merged_compile_gate", SCRIPT)
mcg = importlib.util.module_from_spec(spec)
assert spec.loader is not None
sys.modules["merged_compile_gate"] = mcg
spec.loader.exec_module(mcg)

REPO = "manaflow-ai/cmux"
HEAD = "259c573e342e604c814ffcd814c22349abb75e05"
MERGE = "5777c33fef968beb96a600b754bdc869508e6a8f"
TIP = "f920bcf9fa4df3d5d1306f6811ba27a9a751549b"
LATER_TIP = "1" * 40
FILES_73303 = [
    "Packages/macOS/CmuxNext/Sources/CmuxNextApp/Cloud/CloudStartChat+Machine.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextCloud/Bootstrap/CloudMachineRequest.swift",
    "Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift",
    "Packages/macOS/CmuxNext/Tests/CmuxNextCloudTests/CloudSizeMatrixTests.swift",
    "cmux-tui/crates/cmux-cloud-start-core/src/create_flow/tests.rs",
    "cmux-tui/crates/cmux-tui/src/link/start_chat_cli/preflight_tests.rs",
    "web/tests/vm-size-ladder-matrix.test.ts",
    "webviews/src/agent-session/acpmux/cloudSizeMatrix.test.ts",
]
FLEET_73303 = """\
job 58a54568b2688d1d36de24ef
compile check app: failed (91 s)
compile check cmux-tui: passed (282 s)
compile check errors (3):
  [app] error: emit-module command failed with exit code 1 (use -v to see invocation)
  [app] Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift:141:50: error: invalid redeclaration of 'pick'
  [app] Packages/macOS/CmuxNext/Sources/CmuxNextCloud/MoveCore/CloudMoveCore.swift:149:18: error: cannot assign value of type 'CloudWorkPick?' to type 'CloudChatSize?'
"""
FLEET_PASS = "compile check app: passed (88 s)\ncompile check cmux-tui: passed (270 s)\n"


class FakeGitHub:
    """The REST routes the gate reads. The tip may move between reads (TIPS: one per read, the last repeats)."""

    def __init__(self, *, head=HEAD, merge=MERGE, parents=(TIP, HEAD), tips=(TIP,), compares=None, mergeable=True):
        self.head, self.merge, self.parents, self.tips = head, merge, list(parents), list(tips)
        self.compares, self.mergeable = compares or {}, mergeable
        self.routes, self.tip_reads = [], 0

    def __call__(self, route):
        self.routes.append(route)
        if route == f"repos/{REPO}/pulls/73303":
            return {"number": 73303, "state": "open", "head": {"sha": self.head}, "base": {"ref": "feat-cmux-next"},
                    "merge_commit_sha": self.merge, "mergeable": self.mergeable}
        if route == f"repos/{REPO}/branches/feat-cmux-next":
            self.tip_reads += 1
            return {"name": "feat-cmux-next", "commit": {"sha": self.tips[min(self.tip_reads, len(self.tips)) - 1]}}
        if route == f"repos/{REPO}/commits/{self.merge}":
            return {"sha": self.merge, "parents": [{"sha": p} for p in self.parents]}
        if route.startswith(f"repos/{REPO}/compare/"):
            return self.compares[route.split("/compare/", 1)[1]]
        raise RuntimeError(f"unexpected route {route}")


class FakeFleet:
    def __init__(self, answers):
        self.answers, self.calls = answers, []

    def __call__(self, args):
        self.calls.append(list(args))
        ref = args[args.index("--ref") + 1]
        return self.answers[ref]


OWN = "5" * 40


class FakeMerger:
    """Makes OWN (or raises RAISE) for the tip and head it is asked for; records each merge and each dropped ref."""

    def __init__(self, raise_=None):
        self.raise_, self.made, self.dropped = raise_, [], []

    def make(self, number, base, tip, head):
        self.made.append((number, base, tip, head))
        if self.raise_ is not None:
            raise self.raise_
        return OWN

    def drop(self, number, commit):
        self.dropped.append((number, commit))


class FakeClock:
    """The retry's clock and sleep: a sleep moves the clock, nothing waits."""

    def __init__(self):
        self.now, self.slept = 0.0, []

    def __call__(self):
        return self.now

    def sleep(self, seconds):
        self.slept.append(seconds)
        self.now += seconds


def retry(clock=None, **kw):
    clock = clock or FakeClock()
    return mcg.Retry(sleep=clock.sleep, clock=clock, **kw)


def check(gh, fleet, files=FILES_73303, merger=None, retry_=None):
    return mcg.check(REPO, 73303, HEAD, "feat-cmux-next", files, api=gh, compile_check=fleet,
                     merger=merger if merger is not None else FakeMerger(), retry=retry_ or retry())


class Replay73303(unittest.TestCase):
    def test_cmux_73303_the_merge_commit_does_not_compile_so_the_merge_is_refused(self):
        fleet = FakeFleet({MERGE: (1, FLEET_73303)})
        verdict = check(FakeGitHub(), fleet)
        self.assertEqual(verdict["verdict"], "fail")
        self.assertEqual(mcg.EXIT[verdict["verdict"]], 1)
        self.assertEqual((verdict["merge"], verdict["tip"]), (MERGE, TIP))
        self.assertIn("CloudMoveCore.swift:141:50: error: invalid redeclaration of 'pick'",
                      "\n".join(verdict["errors"]))
        # the merge commit was compiled, never the head alone
        self.assertTrue(fleet.calls)
        for call in fleet.calls:
            self.assertEqual(call[call.index("--ref") + 1], MERGE)
            self.assertNotIn(HEAD, call)
        # two jobs, one per configuration: the Debug app (warm on the pool) with the cmux-tui crates (recipe 2) and
        # the test targets, and the Release app (recipe 2), the configuration the post-merge cmux-next/compile reads
        self.assertEqual(len(fleet.calls), 2)
        debug, release = fleet.calls
        self.assertIn("--app", debug)
        self.assertNotIn("--release", debug)
        self.assertEqual(release[release.index("--ref"):], ["--ref", MERGE, "--app", "--release", "--recipe-version",
                                                            "2", "--priority", "agent"])
        for call in fleet.calls:
            self.assertEqual(call[call.index("--recipe-version") + 1], "2")
        self.assertEqual(verdict["compiled"], {"--app --package CmuxNext": "fail", "--app --release": "fail"})

    def test_swift_changes_compile_the_test_targets_too(self):
        # cmux#72870 broke only a test target; CloudSizeMatrixTests.swift is one of #73303's files
        fleet = FakeFleet({MERGE: (0, FLEET_PASS)})
        self.assertEqual(check(FakeGitHub(), fleet)["verdict"], "pass")
        packages = [c[c.index("--package") + 1] for c in fleet.calls if "--package" in c]
        self.assertEqual(packages, ["CmuxNext"])

    def test_the_same_merge_compiling_passes(self):
        verdict = check(FakeGitHub(), FakeFleet({MERGE: (0, FLEET_PASS)}))
        self.assertEqual(verdict["verdict"], "pass")
        self.assertEqual(mcg.EXIT["pass"], 0)

    def test_debug_and_release_compile_at_once_on_two_fleet_macs(self):
        # The Debug job (Debug app, test targets, crates: 1180 s at d6b080b3) and the Release one (`--app --release`:
        # 575-796 s) run side by side, so the Release leg adds no wall time. Each call waits for the other at a
        # barrier: run one after the other, the first times out.
        barrier = threading.Barrier(2, timeout=10)

        class Concurrent(FakeFleet):
            def __call__(self, args):
                barrier.wait()
                return super().__call__(args)

        fleet = Concurrent({MERGE: (0, FLEET_PASS)})
        verdict = check(FakeGitHub(), fleet)
        self.assertEqual(verdict["verdict"], "pass")
        self.assertEqual(verdict["compiled"], {"--app --package CmuxNext": "pass", "--app --release": "pass"})

    def test_a_merge_that_breaks_only_the_release_build_is_refused(self):
        # A `#if DEBUG`-only symbol read from shipping code compiles in Debug and breaks the Release (nightly) build.
        release_fail = ("compile check app: failed (402 s)\n"
                        "  [app] Packages/macOS/CmuxNext/Sources/CmuxNextApp/Debug/Probe.swift:9:5: error: cannot find "
                        "'debugOnlyProbe' in scope\n")

        class ByConfiguration(FakeFleet):
            def __call__(self, args):
                self.calls.append(list(args))
                return (1, release_fail) if "--release" in args else (0, FLEET_PASS)

        verdict = check(FakeGitHub(), ByConfiguration({}))
        self.assertEqual(verdict["verdict"], "fail")
        self.assertEqual(verdict["compiled"], {"--app --package CmuxNext": "pass", "--app --release": "fail"})
        self.assertIn("cannot find 'debugOnlyProbe' in scope", "\n".join(verdict["errors"]))


class Routes(unittest.TestCase):
    def test_no_compile_input_changed_reads_nothing(self):
        gh, fleet = FakeGitHub(), FakeFleet({})
        verdict = check(gh, fleet, files=["web/tests/a.test.ts", "docs/x.md"])
        self.assertEqual(verdict["verdict"], "skip")
        self.assertEqual((gh.routes, fleet.calls), ([], []))

    def test_a_rust_only_change_compiles_the_app_with_its_crates_and_no_swift_package(self):
        fleet = FakeFleet({MERGE: (0, FLEET_PASS)})
        verdict = check(FakeGitHub(), fleet, files=["cmux-tui/crates/x/src/lib.rs"])
        self.assertEqual(verdict["verdict"], "pass")
        # No Swift changed, so no CmuxNext package; but the Release app too: the Debug job builds the crates with
        # debug assertions on, and a crate's release-only code (cfg(debug_assertions)) broke only the Nightly.
        self.assertEqual(len(fleet.calls), 2)
        debug, release = sorted(fleet.calls, key=lambda call: "--release" in call)
        self.assertIn("--app", debug)
        self.assertNotIn("--package", debug)
        self.assertNotIn("--no-cmux-tui", debug)
        self.assertEqual(release[release.index("--ref"):release.index("--ref") + 4], ["--ref", MERGE, "--app", "--release"])
        self.assertEqual(verdict["compiled"], {"--app": "pass", "--app --release": "pass"})


class OldMergeCommit(unittest.TestCase):
    """GitHub remakes a pull request's merge commit lazily: #73676's (74a1dc1b, 10:20:57Z) was 22 commits behind the
    tip 2c2b9f39 at 10:5xZ on 2026-12-03, with acpmux compile inputs among them. Then the gate makes its own."""

    def test_a_merge_commit_made_on_an_older_tip_with_compile_changes_since_is_remade_on_the_tip(self):
        older = "2" * 40
        gh = FakeGitHub(parents=(older, HEAD), compares={
            f"{older}...{TIP}": {"status": "ahead", "files": [{"filename": "cmux-tui/crates/acpmux/src/hub/mod.rs"}]}})
        merger, fleet = FakeMerger(), FakeFleet({OWN: (1, FLEET_73303)})
        verdict = check(gh, fleet, merger=merger)
        self.assertEqual((verdict["verdict"], verdict["merge"], verdict["made"]), ("fail", OWN, True))
        self.assertEqual(merger.made, [(73303, "feat-cmux-next", TIP, HEAD)])
        self.assertEqual(merger.dropped, [(73303, OWN)])  # the ref goes once the compile is done
        self.assertTrue(all(c[c.index("--ref") + 1] == OWN for c in fleet.calls))

    def test_an_older_tip_with_only_docs_since_compiles_githubs_merge_commit(self):
        older = "2" * 40
        gh = FakeGitHub(parents=(older, HEAD), compares={
            f"{older}...{TIP}": {"status": "ahead", "files": [{"filename": "docs/a.md"}]}})
        merger = FakeMerger()
        self.assertEqual(check(gh, FakeFleet({MERGE: (0, FLEET_PASS)}), merger=merger)["verdict"], "pass")
        self.assertEqual((merger.made, merger.dropped), ([], []))

    def test_no_merge_commit_an_unclean_one_or_one_for_another_head_is_remade(self):
        for gh in (FakeGitHub(merge=None), FakeGitHub(mergeable=False), FakeGitHub(mergeable=None),
                   FakeGitHub(parents=(TIP, "4" * 40))):
            with self.subTest(merge=gh.merge, mergeable=gh.mergeable, parents=gh.parents):
                merger = FakeMerger()
                verdict = check(gh, FakeFleet({OWN: (0, FLEET_PASS)}), merger=merger)
                self.assertEqual((verdict["verdict"], verdict["merge"]), ("pass", OWN))
                self.assertEqual(len(merger.made), 1)

    def test_a_compare_past_the_file_cap_counts_as_a_compile_change(self):
        older = "2" * 40
        many = [{"filename": f"docs/{i}.md"} for i in range(300)]
        gh = FakeGitHub(parents=(older, HEAD), compares={f"{older}...{TIP}": {"status": "ahead", "files": many}})
        merger = FakeMerger()
        self.assertEqual(check(gh, FakeFleet({OWN: (0, FLEET_PASS)}), merger=merger)["merge"], OWN)

    def test_a_head_that_does_not_merge_cleanly_is_refused(self):
        merger = FakeMerger(raise_=mcg.Conflict(["CONFLICT (content): Merge conflict in CloudMoveCore.swift"]))
        fleet = FakeFleet({})
        verdict = check(FakeGitHub(mergeable=False), fleet, merger=merger)
        self.assertEqual(verdict["verdict"], "conflict")
        self.assertEqual(mcg.EXIT["conflict"], 1)
        self.assertEqual((fleet.calls, merger.dropped), ([], []))

    def test_a_merge_that_cannot_be_made_is_no_verdict(self):
        verdict = check(FakeGitHub(merge=None), FakeFleet({}), merger=FakeMerger(raise_=RuntimeError("push denied")))
        self.assertEqual(verdict["verdict"], "unknown")
        self.assertIn("push denied", verdict["why"])


class MergeOnto(unittest.TestCase):
    """cmux#79929 (2026-12-13): GitHub's merge commit 1884fd62b189 was made on 7f910789bde9 while the tip was
    1a0e51633c64, and the lane host running the gate could not push refs/cmux-ci/merge-check (lane-gh pushes branches
    only), so the gate tried three times and exited 75. Now the build VM merges the head onto the live tip
    (`cmux-ci compile-check --merge-onto`): nothing is pushed, and a refused push is not tried again."""

    older = "2" * 40

    def stale(self, **kw):
        return FakeGitHub(parents=(self.older, HEAD), compares={
            f"{self.older}...{TIP}": {"status": "ahead", "files": [{"filename": FILES_73303[2]}]}}, **kw)

    def test_a_stale_github_merge_compiles_the_head_merged_onto_the_tip_in_the_vm(self):
        merger, fleet = FakeMerger(), FakeFleet({HEAD: (0, FLEET_PASS)})
        verdict = mcg.check(REPO, 73303, HEAD, "feat-cmux-next", FILES_73303, api=self.stale(), compile_check=fleet,
                            merger=merger, retry=retry(), onto=lambda: True)
        self.assertEqual((verdict["verdict"], verdict["merge"], verdict["made"]), ("pass", HEAD, False))
        self.assertEqual((merger.made, merger.dropped), ([], []))  # no merge commit made, no ref pushed or deleted
        self.assertEqual(len(fleet.calls), 2)
        for call in fleet.calls:
            self.assertEqual(call[call.index("--ref") + 1], HEAD)
            self.assertEqual(call[-2:], ["--merge-onto", "feat-cmux-next"])
        self.assertEqual(verdict["compiled"], {"--app --package CmuxNext": "pass", "--app --release": "pass"})

    def test_a_fresh_github_merge_still_compiles_githubs_commit_and_never_asks_the_client(self):
        asked = []
        verdict = mcg.check(REPO, 73303, HEAD, "feat-cmux-next", FILES_73303, api=FakeGitHub(),
                            compile_check=FakeFleet({MERGE: (0, FLEET_PASS)}), merger=FakeMerger(), retry=retry(),
                            onto=lambda: asked.append(1) or True)
        self.assertEqual((verdict["verdict"], verdict["merge"], asked), ("pass", MERGE, []))

    def test_a_local_conflict_refuses_before_any_compile(self):
        class Conflicting(FakeMerger):
            def conflicts(self, number, base, tip, head):
                raise mcg.Conflict(["CONFLICT (content): Merge conflict in CloudMoveCore.swift"])

        fleet = FakeFleet({})
        verdict = mcg.check(REPO, 73303, HEAD, "feat-cmux-next", FILES_73303, api=self.stale(), compile_check=fleet,
                            merger=Conflicting(), retry=retry(), onto=lambda: True)
        self.assertEqual((verdict["verdict"], fleet.calls), ("conflict", []))

    def test_the_tip_the_vm_names_is_the_one_read_after_the_compile(self):
        named = "6" * 40
        out = FLEET_PASS + f"==> --merge-onto tip: {named}\n"
        gh = self.stale(tips=(TIP, named))
        verdict = mcg.check(REPO, 73303, HEAD, "feat-cmux-next", FILES_73303, api=gh,
                            compile_check=FakeFleet({HEAD: (0, out)}), merger=FakeMerger(), retry=retry(),
                            onto=lambda: True)
        # TIP...named would need a compare this fake does not have: the VM's tip equals the tip read after
        self.assertEqual((verdict["verdict"], verdict["tip"]), ("pass", named))

    def test_a_refused_push_is_not_tried_again(self):
        clock = FakeClock()
        merger = FakeMerger(raise_=mcg.PushRefused("git push of the merge commit: git push: refs/cmux-ci/merge-check/"
                                                   "79929/x: only branches"))
        verdict = check(self.stale(), FakeFleet({}), merger=merger, retry_=retry(clock))
        self.assertEqual(verdict["verdict"], "unknown")
        self.assertEqual((len(merger.made), clock.slept), (1, []))
        self.assertNotIn("retried", verdict)

    def test_refusals_are_told_from_a_flaky_push(self):
        for text in ("git push: refs/cmux-ci/merge-check/1/a: only branches",
                     "remote: Write access to repository not granted.", "! [remote rejected] x (permission denied)",
                     "The requested URL returned error: 403"):
            self.assertTrue(mcg.PUSH_REFUSED.search(text), text)
        for text in ("fatal: unable to access: Could not resolve host: github.com", "early EOF", "timed out"):
            self.assertFalse(mcg.PUSH_REFUSED.search(text), text)

    def test_the_cli_asks_the_client_once_and_sends_merge_onto(self):
        with tempfile.TemporaryDirectory() as d:
            d = pathlib.Path(d)
            gh = self.stale()
            answers = {r: gh(r) for r in (f"repos/{REPO}/pulls/73303", f"repos/{REPO}/branches/feat-cmux-next",
                                          f"repos/{REPO}/commits/{MERGE}", f"repos/{REPO}/compare/{self.older}...{TIP}")}
            for name, text in (("gh", "#!/usr/bin/env python3\nimport json, sys\n"
                                      f"answers = json.loads({json.dumps(json.dumps(answers))})\n"
                                      "print(json.dumps(answers[sys.argv[2]]))\n"),
                               ("cmux-ci", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FLEET_LOG\"\n"
                                           "case \"$*\" in *--help*) echo '  --merge-onto BRANCH'; exit 0;; esac\n"
                                           f"printf '%s' {shlex.quote(FLEET_PASS)}\n")):
                (d / name).write_text(text)
                (d / name).chmod(0o755)
            env = {**os.environ, "PATH": f"{d}{os.pathsep}{os.environ['PATH']}", "FLEET_LOG": str(d / "fleet.log")}
            done = subprocess.run([sys.executable, str(SCRIPT), "--repo", REPO, "--pr", "73303", "--head", HEAD,
                                   "--base", "feat-cmux-next", "--changed-files", "-", "--cmux-ci", str(d / "cmux-ci"),
                                   "--repo-dir", ""],
                                  input="\n".join(FILES_73303) + "\n", env=env, capture_output=True, text=True,
                                  timeout=60)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            log = (d / "fleet.log").read_text().splitlines()
            self.assertEqual(sum("--help" in line for line in log), 1)
            sent = [line for line in log if "--help" not in line]
            self.assertEqual(len(sent), 2)
            self.assertTrue(all(f"--ref {HEAD}" in line and line.endswith("--merge-onto feat-cmux-next") for line in sent))


class Stale(unittest.TestCase):
    def test_a_moved_head_is_stale(self):
        merger = FakeMerger()
        self.assertEqual(check(FakeGitHub(head="3" * 40), FakeFleet({}), merger=merger)["verdict"], "stale")
        self.assertEqual(merger.made, [])

    def test_a_tip_that_changes_this_prs_files_during_the_compile_is_stale(self):
        # the #73209 / #73303 race: another pull request lands while this one's merge compiles
        gh = FakeGitHub(tips=(TIP, LATER_TIP), compares={
            f"{TIP}...{LATER_TIP}": {"status": "ahead", "files": [{"filename": FILES_73303[2]}]}})
        verdict = check(gh, FakeFleet({MERGE: (0, FLEET_PASS)}))
        self.assertEqual(verdict["verdict"], "stale")
        self.assertIn(LATER_TIP, verdict["why"])

    def test_a_tip_that_changes_other_compile_files_during_the_compile_passes(self):
        # several Swift merges an hour: a compile of minutes must not go stale on every one
        gh = FakeGitHub(tips=(TIP, LATER_TIP), compares={
            f"{TIP}...{LATER_TIP}": {"status": "ahead",
                                     "files": [{"filename": "Packages/macOS/CmuxNext/Sources/Other/Other.swift"}]}})
        self.assertEqual(check(gh, FakeFleet({MERGE: (0, FLEET_PASS)}))["verdict"], "pass")

    def test_a_tip_that_moves_past_the_compare_cap_is_read_from_the_clone(self):
        # #73676 (2026-12-03): the tip moved by 300+ files in the 27 min its compile took; the compare API lists
        # 300, so it could not say whether this pull request's files were among them. The clone's diff can.
        class Local(FakeMerger):
            def files_between(self, base, old, new):
                return [f"docs/{i}.md" for i in range(400)] + ["cmux-tui/crates/acpmux/src/hub/mod.rs"]
        many = [{"filename": f"docs/{i}.md"} for i in range(300)]

        def gh():
            return FakeGitHub(tips=(TIP, LATER_TIP),
                              compares={f"{TIP}...{LATER_TIP}": {"status": "ahead", "files": many}})
        verdict = check(gh(), FakeFleet({MERGE: (0, FLEET_PASS)}), merger=Local())
        self.assertEqual(verdict["verdict"], "pass")
        self.assertEqual(verdict["compiled"], {"--app --package CmuxNext": "pass", "--app --release": "pass"})
        self.assertEqual(check(gh(), FakeFleet({MERGE: (0, FLEET_PASS)}))["verdict"], "stale")  # no clone: the cap

    def test_a_tip_that_rewrites_history_during_the_compile_is_stale(self):
        gh = FakeGitHub(tips=(TIP, LATER_TIP), compares={f"{TIP}...{LATER_TIP}": {"status": "diverged", "files": []}})
        self.assertEqual(check(gh, FakeFleet({MERGE: (0, FLEET_PASS)}))["verdict"], "stale")

    def test_a_tip_with_only_docs_during_the_compile_passes(self):
        gh = FakeGitHub(tips=(TIP, LATER_TIP), compares={
            f"{TIP}...{LATER_TIP}": {"status": "ahead", "files": [{"filename": "docs/a.md"}]}})
        self.assertEqual(check(gh, FakeFleet({MERGE: (0, FLEET_PASS)}))["verdict"], "pass")


class RealMerger(unittest.TestCase):
    """Merger in a real clone with a bare origin: the merge commit is the tip and head merged, pushed to a custom
    ref and dropped; a conflict raises Conflict."""

    def setUp(self):
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def _git_env(self):
        return {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}

    def git(self, *args, cwd):
        return subprocess.run(["git", "-c", "core.hooksPath=/dev/null", *args], cwd=cwd, check=True,
                              capture_output=True, text=True, env=self._git_env()).stdout.strip()

    def fixture(self, d, *, tip_b):
        """Base a=1 b=1; the pull request sets b; the tip sets a=2, and b to TIP_B when given (a conflict)."""
        env = self._git_env()
        origin, work = d / "origin.git", d / "work"
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "--bare", str(origin)], check=True, env=env)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", "-b", "feat-cmux-next", str(work)], check=True, env=env)
        for args in (("config", "user.email", "t@example.invalid"), ("config", "user.name", "t"),
                     ("remote", "add", "origin", str(origin))):
            self.git(*args, cwd=work)
        (work / "a.swift").write_text("let a = 1\n")
        (work / "b.swift").write_text("let b = 1\n")
        self.git("add", "-A", cwd=work)
        self.git("commit", "-qm", "base", cwd=work)
        (work / "b.swift").write_text("let b = 1\nlet c = 1\n")
        self.git("commit", "-qam", "pr", cwd=work)
        head = self.git("rev-parse", "HEAD", cwd=work)
        self.git("push", "-q", "origin", f"{head}:refs/pull/7/head", cwd=work)
        self.git("checkout", "-q", "HEAD~1", cwd=work)
        (work / "a.swift").write_text("let a = 2\n")
        if tip_b is not None:
            (work / "b.swift").write_text(tip_b)
        self.git("commit", "-qam", "tip", cwd=work)
        tip = self.git("rev-parse", "HEAD", cwd=work)
        self.git("push", "-q", "origin", f"{tip}:refs/heads/feat-cmux-next", cwd=work)
        return origin, work, tip, head

    def test_the_merge_is_made_pushed_to_a_custom_ref_and_dropped(self):
        with tempfile.TemporaryDirectory() as d:
            origin, work, tip, head = self.fixture(pathlib.Path(d), tip_b=None)
            merger = mcg.Merger(str(work))
            with mock.patch.dict(os.environ, {
                "GIT_AUTHOR_NAME": "cmux merge check",
                "GIT_AUTHOR_EMAIL": "merge-check@cmux.invalid",
                "GIT_COMMITTER_NAME": "cmux merge check",
                "GIT_COMMITTER_EMAIL": "merge-check@cmux.invalid",
            }):
                made = merger.make(7, "feat-cmux-next", tip, head)
            self.assertEqual(self.git("rev-list", "--parents", "-n1", made, cwd=work).split()[1:], [tip, head])
            self.assertEqual(self.git("show", f"{made}:a.swift", cwd=work), "let a = 2")
            self.assertEqual(self.git("show", f"{made}:b.swift", cwd=work), "let b = 1\nlet c = 1")
            ref = f"refs/cmux-ci/merge-check/7/{made}"
            self.assertIn(ref, self.git("ls-remote", str(origin), cwd=work))
            identity = "--format=%an <%ae>%n%cn <%ce>"
            self.assertEqual(self.git("show", "-s", identity, ref, cwd=origin),
                             self.git("show", "-s", identity, tip, cwd=work))
            self.assertEqual(self.git("show", "-s", "--format=%at %ct", ref, cwd=origin), "1700000000 1700000000")
            self.assertEqual(merger.make(7, "feat-cmux-next", tip, head), made)  # same tip and head, same commit
            merger.drop(7, made)
            self.assertNotIn(ref, self.git("ls-remote", str(origin), cwd=work))

    def test_files_between_lists_every_path_and_refuses_a_rewritten_tip(self):
        with tempfile.TemporaryDirectory() as d:
            origin, work, tip, head = self.fixture(pathlib.Path(d), tip_b=None)
            merger = mcg.Merger(str(work))
            base = self.git("rev-parse", f"{tip}~1", cwd=work)
            self.assertEqual(merger.files_between("feat-cmux-next", base, tip), ["a.swift"])
            self.assertIsNone(merger.files_between("feat-cmux-next", head, tip))  # tip does not descend from head

    def test_a_conflict_raises_and_pushes_nothing(self):
        with tempfile.TemporaryDirectory() as d:
            origin, work, tip, head = self.fixture(pathlib.Path(d), tip_b="let b = 3\n")
            with self.assertRaises(mcg.Conflict):
                mcg.Merger(str(work)).make(7, "feat-cmux-next", tip, head)
            self.assertNotIn("merge-check", self.git("ls-remote", str(origin), cwd=work))


class NoVerdict(unittest.TestCase):
    def test_a_fleet_that_gives_no_verdict_is_unknown(self):
        for answer in ((2, "controller unreachable\n"), (1, "queue timeout\n"), (124, "")):
            with self.subTest(answer=answer):
                verdict = check(FakeGitHub(), FakeFleet({MERGE: answer}))
                self.assertEqual(verdict["verdict"], "unknown")
                self.assertEqual(mcg.EXIT["unknown"], 75)

    def test_an_old_merge_commit_with_no_checkout_is_unknown(self):
        verdict = mcg.check(REPO, 73303, HEAD, "feat-cmux-next", FILES_73303, api=FakeGitHub(merge=None),
                            compile_check=FakeFleet({}))
        self.assertEqual(verdict["verdict"], "unknown")

    def test_a_failed_github_read_is_unknown(self):
        def broken(route):
            raise RuntimeError("gh api: HTTP 502")
        self.assertEqual(check(broken, FakeFleet({}))["verdict"], "unknown")

    def test_a_named_client_that_is_not_there_is_no_client(self):
        # tests/test_gh_merge_green.py names an absent client; with the host's cmux-ci it compiled a fixture.
        with tempfile.TemporaryDirectory() as d:
            changed = pathlib.Path(d) / "changed"
            changed.write_text("\n".join(FILES_73303) + "\n")
            done = subprocess.run([sys.executable, str(SCRIPT), "--repo", REPO, "--pr", "73303", "--head", HEAD,
                                   "--base", "feat-cmux-next", "--changed-files", str(changed),
                                   "--cmux-ci", str(pathlib.Path(d) / "no-cmux-ci")],
                                  capture_output=True, text=True, timeout=60,
                                  env={**os.environ, "PATH": "/usr/bin:/bin"})
            self.assertEqual(done.returncode, 75, done.stdout + done.stderr)
            self.assertEqual(json.loads(done.stdout.splitlines()[-1])["why"], "no cmux-ci client on PATH")


class Sequenced:
    """A fleet whose answers for one job run in order (the last repeats); records every call."""

    def __init__(self, *answers):
        self.answers, self.calls, self.lock = list(answers), [], threading.Lock()

    def __call__(self, args):
        with self.lock:
            self.calls.append(list(args))
            key = " ".join(args[args.index("--app"):args.index("--recipe-version")])
            n = sum(1 for c in self.calls if " ".join(c[c.index("--app"):c.index("--recipe-version")]) == key)
        return self.answers[min(n, len(self.answers)) - 1]


class FlakyMerger(FakeMerger):
    """Fails to push the merge commit FAILS times (the build service's \"invalid credentials\"), then makes OWN."""

    def __init__(self, fails):
        super().__init__()
        self.fails = fails

    def make(self, number, base, tip, head):
        self.made.append((number, base, tip, head))
        if len(self.made) <= self.fails:
            raise RuntimeError("git push of the merge commit: remote: invalid credentials")
        return OWN


PUSH_FAILED = (75, "cmux-build: git push to the build service failed\nremote: invalid credentials\n")


# Keep these replay cases with the canonical retrying gate when syncing an older
# in-tree test copy that removed them alongside its different gate implementation.
class RetriesNoVerdict(unittest.TestCase):
    """cmux#76452, #76597, #76603 (2026-12-07): the gate gave no verdict (exit 75) because its push to the build
    service failed, and each lander merged past it with LAND_JUDGE_OVERRIDE. An infra no-verdict is the gate's to
    retry, not the lander's to judge."""

    def test_a_fleet_job_with_no_verdict_runs_again_and_its_pass_counts(self):
        clock = FakeClock()
        fleet = Sequenced(PUSH_FAILED, (0, FLEET_PASS))
        verdict = check(FakeGitHub(), fleet, retry_=retry(clock))
        self.assertEqual(verdict["verdict"], "pass", verdict)
        self.assertEqual(len(fleet.calls), 4)  # Debug and Release, each once more
        self.assertEqual(clock.slept, [mcg.NO_VERDICT_BACKOFF_S[0]])
        self.assertEqual(len(verdict["retried"]), 1)

    def test_only_the_leg_with_no_verdict_runs_again(self):
        class OneLeg(Sequenced):
            def __call__(self, args):
                if "--release" not in args:
                    with self.lock:
                        self.calls.append(list(args))
                    return 0, FLEET_PASS
                return super().__call__(args)
        fleet = OneLeg(PUSH_FAILED, (0, FLEET_PASS))
        verdict = check(FakeGitHub(), fleet)
        self.assertEqual(verdict["verdict"], "pass", verdict)
        self.assertEqual(sum("--release" in c for c in fleet.calls), 2)
        self.assertEqual(sum("--release" not in c for c in fleet.calls), 1)

    def test_a_red_leg_refuses_at_once_without_a_retry(self):
        class RedAndNone(Sequenced):
            def __call__(self, args):
                with self.lock:
                    self.calls.append(list(args))
                return (1, FLEET_73303) if "--release" in args else PUSH_FAILED
        clock = FakeClock()
        fleet = RedAndNone()
        verdict = check(FakeGitHub(), fleet, retry_=retry(clock))
        self.assertEqual(verdict["verdict"], "fail")
        self.assertEqual((len(fleet.calls), clock.slept), (2, []))

    def test_no_verdict_after_every_try_is_unknown_within_the_budget(self):
        clock = FakeClock()
        fleet = Sequenced(PUSH_FAILED)
        verdict = check(FakeGitHub(), fleet, retry_=retry(clock))
        self.assertEqual(verdict["verdict"], "unknown")
        self.assertEqual(len(fleet.calls), 2 * mcg.NO_VERDICT_ATTEMPTS)
        self.assertEqual(clock.slept, list(mcg.NO_VERDICT_BACKOFF_S[:mcg.NO_VERDICT_ATTEMPTS - 1]))
        self.assertEqual(mcg.EXIT[verdict["verdict"]], 75)

    def test_no_retry_starts_past_the_budget(self):
        clock = FakeClock()
        fleet = Sequenced(PUSH_FAILED)
        verdict = check(FakeGitHub(), fleet, retry_=retry(clock, budget=30))
        self.assertEqual((verdict["verdict"], len(fleet.calls), clock.slept), ("unknown", 2, []))

    def test_a_merge_commit_whose_push_failed_is_made_again(self):
        merger = FlakyMerger(fails=1)
        fleet = FakeFleet({OWN: (0, FLEET_PASS)})
        verdict = check(FakeGitHub(merge=None), fleet, merger=merger)
        self.assertEqual((verdict["verdict"], verdict["merge"]), ("pass", OWN), verdict)
        self.assertEqual(len(merger.made), 2)
        self.assertIn("invalid credentials", verdict["retried"][0])
        self.assertEqual(merger.dropped, [(73303, OWN)])

    def test_a_failed_github_read_is_read_again(self):
        gh, reads = FakeGitHub(), []

        def flaky(route):
            reads.append(route)
            if len(reads) == 1:
                raise RuntimeError("gh api: HTTP 502")
            return gh(route)
        self.assertEqual(check(flaky, FakeFleet({MERGE: (0, FLEET_PASS)}))["verdict"], "pass")

    def test_a_conflict_stale_head_or_fail_is_never_retried(self):
        clock = FakeClock()
        self.assertEqual(check(FakeGitHub(head="0" * 40), FakeFleet({}), retry_=retry(clock))["verdict"], "stale")
        merger = FakeMerger(raise_=mcg.Conflict(["CONFLICT (content): a.swift"]))
        self.assertEqual(check(FakeGitHub(merge=None), FakeFleet({}), merger=merger,
                               retry_=retry(clock))["verdict"], "conflict")
        self.assertEqual((len(merger.made), clock.slept), (1, []))

    def test_a_retry_that_could_outrun_the_budget_does_not_start(self):
        # A compiling retry counts COMPILE_TIMEOUT_S: a gate run stays inside NO_VERDICT_BUDGET_S, never 3 x 40 min.
        clock = FakeClock()
        fleet = Sequenced(PUSH_FAILED)
        verdict = check(FakeGitHub(), fleet, retry_=retry(clock, budget=mcg.COMPILE_TIMEOUT_S + 30))
        self.assertEqual((verdict["verdict"], len(fleet.calls), clock.slept), ("unknown", 2, []))
        # A first try that timed out (COMPILE_TIMEOUT_S) is not run again: one more would end past the default budget.
        clock, timed_out = FakeClock(), []

        def slow(args):
            timed_out.append(args)
            clock.now += mcg.COMPILE_TIMEOUT_S / 2  # two legs in parallel: one timeout of wall time per try
            return 124, "cmux-ci compile-check: timed out"
        verdict = check(FakeGitHub(), slow, retry_=retry(clock))
        self.assertEqual((verdict["verdict"], len(timed_out), clock.slept), ("unknown", 2, []))
        self.assertLessEqual(clock.now, mcg.NO_VERDICT_BUDGET_S)

    def test_a_negative_or_non_finite_backoff_is_never_slept(self):
        self.assertEqual(mcg.Retry(backoff=[-5, float("nan"), float("inf"), 2]).backoff, [0.0, 2.0])
        self.assertEqual(mcg.retry_from_env({"MERGED_COMPILE_NO_VERDICT_BACKOFF_S": "-1,inf"}).backoff, [0.0])
        clock = FakeClock()
        verdict = check(FakeGitHub(), Sequenced(PUSH_FAILED, (0, FLEET_PASS)), retry_=retry(clock, backoff=[-60]))
        self.assertEqual((verdict["verdict"], clock.slept), ("pass", [0.0]))

    def test_a_failed_read_after_the_compile_reads_the_tip_again_without_compiling_again(self):
        gh = FakeGitHub()

        def flaky(route):
            if route.endswith("/branches/feat-cmux-next") and gh.tip_reads == 1:
                gh.tip_reads += 1  # the read after the compile fails once
                raise RuntimeError("gh api: HTTP 502")
            return gh(route)
        fleet = FakeFleet({MERGE: (0, FLEET_PASS)})
        verdict = check(flaky, fleet)
        self.assertEqual(verdict["verdict"], "pass", verdict)
        self.assertEqual(len(fleet.calls), 2)  # Debug and Release once: the compile is not run again
        self.assertIn("after the compile", verdict["retried"][0])

    def test_a_fleet_job_that_timed_out_is_not_sent_again(self):
        # It may still be queued or running: a resend adds load when the fleet has none to spare.
        for answer in ((124, "cmux-ci compile-check: timed out after 2400 s"), (1, "cmux-ci: queue timeout")):
            with self.subTest(answer=answer):
                clock = FakeClock()
                fleet = Sequenced(answer, (0, FLEET_PASS))
                verdict = check(FakeGitHub(), fleet, retry_=retry(clock))
                self.assertEqual((verdict["verdict"], len(fleet.calls), clock.slept), ("unknown", 2, []))

    def test_a_cause_no_new_try_can_change_is_not_retried(self):
        clock = FakeClock()
        verdict = check(FakeGitHub(merge=None), FakeFleet({}), merger=mcg.Merger(""), retry_=retry(clock))
        self.assertEqual((verdict["verdict"], clock.slept), ("unknown", []), verdict)
        self.assertIn("no cmux checkout", verdict["why"])

        def missing(route):
            raise RuntimeError(f"gh api {route}: HTTP 404: Not Found")
        self.assertEqual(check(missing, FakeFleet({}), retry_=retry(clock))["verdict"], "unknown")
        self.assertEqual(clock.slept, [])

    def test_a_failed_delete_of_the_merge_check_ref_keeps_the_verdict(self):
        class StuckDrop(FakeMerger):
            def drop(self, number, commit):
                super().drop(number, commit)
                raise subprocess.TimeoutExpired(["git", "push"], 120)
        merger = StuckDrop()
        verdict = check(FakeGitHub(merge=None), FakeFleet({OWN: (0, FLEET_PASS)}), merger=merger)
        self.assertEqual((verdict["verdict"], merger.dropped), ("pass", [(73303, OWN)]))

    def test_the_cli_retries_and_exits_75_only_after_the_last_try(self):
        with tempfile.TemporaryDirectory() as d:
            d = pathlib.Path(d)
            gh = FakeGitHub()
            answers = {r: gh(r) for r in (f"repos/{REPO}/pulls/73303", f"repos/{REPO}/branches/feat-cmux-next",
                                          f"repos/{REPO}/commits/{MERGE}")}
            for name, text in (("gh", "#!/usr/bin/env python3\nimport json, sys\n"
                                      f"answers = json.loads({json.dumps(json.dumps(answers))})\n"
                                      "print(json.dumps(answers[sys.argv[2]]))\n"),
                               ("cmux-ci", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FLEET_LOG\"\n"
                                           "echo 'remote: invalid credentials'; exit 75\n")):
                (d / name).write_text(text)
                (d / name).chmod(0o755)
            env = {**os.environ, "PATH": f"{d}{os.pathsep}{os.environ['PATH']}", "FLEET_LOG": str(d / "fleet.log"),
                   "MERGED_COMPILE_NO_VERDICT_BACKOFF_S": "0"}
            done = subprocess.run([sys.executable, str(SCRIPT), "--repo", REPO, "--pr", "73303", "--head", HEAD,
                                   "--base", "feat-cmux-next", "--changed-files", "-", "--cmux-ci", str(d / "cmux-ci")],
                                  input="\n".join(FILES_73303) + "\n", env=env, capture_output=True, text=True,
                                  timeout=60)
            self.assertEqual(done.returncode, 75, done.stdout + done.stderr)
            self.assertEqual(len((d / "fleet.log").read_text().splitlines()), 2 * mcg.NO_VERDICT_ATTEMPTS)
            self.assertIn(f"after {mcg.NO_VERDICT_ATTEMPTS} tries", json.loads(done.stdout.splitlines()[-1])["why"])


class Cli(unittest.TestCase):
    """The command gh-merge-green runs: fake `gh` and `cmux-ci` executables, the exit code and one JSON line."""

    def write(self, path, text):
        path.write_text(text)
        path.chmod(path.stat().st_mode | stat.S_IEXEC)

    def test_cmux_73303_cli_exits_1_and_names_the_error(self):
        with tempfile.TemporaryDirectory() as d:
            d = pathlib.Path(d)
            gh = FakeGitHub()
            answers = {r: gh(r) for r in (f"repos/{REPO}/pulls/73303", f"repos/{REPO}/branches/feat-cmux-next",
                                          f"repos/{REPO}/commits/{MERGE}")}
            files = [{"filename": f} for f in FILES_73303]
            self.write(d / "gh", "#!/usr/bin/env python3\nimport json, sys\n"
                       f"answers = json.loads({json.dumps(json.dumps(answers))})\n"
                       f"files = json.loads({json.dumps(json.dumps(files))})\n"
                       "assert sys.argv[1] == 'api', sys.argv\n"
                       "route = sys.argv[2]\n"
                       "print(json.dumps(files if route.startswith('repos/manaflow-ai/cmux/pulls/73303/files') "
                       "else answers[route]))\n")
            self.write(d / "cmux-ci", "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FLEET_LOG\"\n"
                       f"case \"$*\" in *--app*) printf '%s' {shlex.quote(FLEET_73303)}; exit 1;; esac\n"
                       "printf 'compile check CmuxNext: passed (200 s)\\n'\n")
            changed = d / "changed"
            changed.write_text("\n".join(FILES_73303) + "\n")
            env = {**os.environ, "PATH": f"{d}{os.pathsep}{os.environ['PATH']}", "FLEET_LOG": str(d / "fleet.log")}
            # with the file list given (gh-merge-green), and read from GitHub (a lander running it by hand)
            for given in (["--changed-files", str(changed)], []):
                with self.subTest(given=given):
                    done = subprocess.run([sys.executable, str(SCRIPT), "--repo", REPO, "--pr", "73303", "--head",
                                           HEAD, "--base", "feat-cmux-next", *given, "--cmux-ci", str(d / "cmux-ci")],
                                          env=env, capture_output=True, text=True, timeout=60)
                    self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
                    verdict = json.loads(done.stdout.strip().splitlines()[-1])
                    self.assertEqual((verdict["verdict"], verdict["merge"]), ("fail", MERGE))
                    self.assertIn("invalid redeclaration of 'pick'", done.stderr)
                    self.assertIn(f"--ref {MERGE}", (d / "fleet.log").read_text())

    def test_an_unreviewed_forks_compile_change_is_refused_without_compiling(self):
        with tempfile.TemporaryDirectory() as d:
            d = pathlib.Path(d)
            self.write(d / "cmux-ci", "#!/bin/sh\ntouch \"$FLEET_LOG\"\nexit 0\n")
            env = {**os.environ, "FLEET_LOG": str(d / "fleet.log")}
            for files, code in ((FILES_73303, 4), (["docs/a.md"], 0)):
                with self.subTest(files=files):
                    done = subprocess.run([sys.executable, str(SCRIPT), "--repo", REPO, "--pr", "73303", "--head", HEAD,
                                           "--base", "feat-cmux-next", "--changed-files", "-", "--untrusted-fork",
                                           "--cmux-ci", str(d / "cmux-ci")], input="\n".join(files) + "\n",
                                          env=env, capture_output=True, text=True, timeout=60)
                    self.assertEqual(done.returncode, code, done.stdout + done.stderr)
            self.assertFalse((d / "fleet.log").exists())




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_MERGED_COMPILE_GATE_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    classes = []
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            methods = loader.getTestCaseNames(obj)
            if methods:
                classes.append(obj)
                for method in methods:
                    work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    setup_mod = globals().get("setUpModule")
    teardown_mod = globals().get("tearDownModule")
    setup_classes = []
    if callable(setup_mod):
        setup_mod()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    try:
        for cls in classes:
            cls.setUpClass()
            setup_classes.append(cls)
        ctx = _mp.get_context("fork")
        with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
            for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
                total_run += ran
                all_failures.extend(fails)
                all_errors.extend(errs)
                total_skipped += sk
                total_xfail += xf
                total_xpass += xp
    finally:
        for cls in reversed(setup_classes):
            try:
                cls.tearDownClass()
            finally:
                cls.doClassCleanups()
        if callable(teardown_mod):
            teardown_mod()
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
