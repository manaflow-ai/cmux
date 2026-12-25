#!/usr/bin/env python3
"""The port-drift ratchet (scripts/cmux-next/ffi_caller_ratchet.py) and its pre-push layer, on throwaway git repos.

The checker: a function declared in cmux-tui/crates/*/include/*.h counts as called only from a non-test Swift file
under Packages/, outside comments (a string literal counts: dlsym). Typedefs, function-pointer fields, macros and
the extern "C" wrapper are not exports. A new uncalled export fails by name, and so does one that loses its last
caller; a baseline line whose function gained a caller fails until --update drops it; --update never adds a line;
--rev reads the commit, not the working tree. On this checkout the baseline matches the measured count. An export
the app's pinned library (app-ffi-pin.json's cmux-app-ffi-<sha> source) lacks (step A) is not drift, but it must be
in the baseline, and --update writes its line: the re-pin that brings it in is then never refused (#65686,
2026-11-29). A pin that cannot be read (no file, no tag, a sha git cannot read, no git repo) judges as before.

The layer (prepush-gate.py port_drift): refuses a push that adds an uncalled export, does not blame a push for the
base's own debt, and skips a push whose Swift lines name no cmux_/acpmux_ function. A push adding an export the pin
lacks is refused until its baseline line is there; one whose pinned source has it is refused. A push that only
re-pins is not judged; one that re-pins
and adds a caller for one of two awaited exports is refused for the other.

Not a CI job (Lawrence 2026-10-23: no new CI gates, lifted 2026-11-18): run it yourself after a change to the ratchet:
  python3 -I scripts/cmux-next/tests/test_ffi_caller_ratchet.py
"""
from __future__ import annotations

import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

# tests/git_fixture_env.py turns off git's background maintenance in temp repos.
_git_fixture_env = importlib.util.spec_from_file_location(
    "git_fixture_env",
    os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "tests", "git_fixture_env.py"),
)
git_fixture_env = importlib.util.module_from_spec(_git_fixture_env)
_git_fixture_env.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/cmux-next/ffi_caller_ratchet.py"
GATE = ROOT / "scripts/cmux-next/prepush-gate.py"
HEADER = "cmux-tui/crates/cmux-demo/include/cmux_demo.h"
SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextDemo/Demo.swift"
TEST_SWIFT = "Packages/macOS/CmuxNext/Tests/CmuxNextDemoTests/DemoTests.swift"
BASELINE = "scripts/cmux-next/ffi-caller-baseline.txt"
PIN = "Packages/macOS/CmuxNext/app-ffi-pin.json"

HEADER_TEXT = textwrap.dedent("""\
    /* cmux_in_a_comment(void) is not an export. */
    #ifndef CMUX_DEMO_H
    #define CMUX_DEMO_H
    #define CMUX_DEMO_MACRO(x) ((x) + 1)
    #ifdef __cplusplus
    extern "C" {
    #endif
    typedef void (*CmuxDemoCallback)(void *context);
    typedef struct CmuxDemoThing {
      int32_t (*cmux_field_pointer)(int32_t value);
      uint32_t len;
    } CmuxDemoThing;
    uint32_t cmux_demo_called(void);
    bool cmux_demo_by_name(const uint8_t *bytes,
                           size_t len);
    void cmux_demo_comment_only(void);
    void cmux_demo_test_only(void);
    void cmux_demo_uncalled(CmuxDemoThing *thing);
    #ifdef __cplusplus
    }
    #endif
    #endif
    """)

NEW_EXPORT_HEADER = HEADER_TEXT.replace("void cmux_demo_uncalled",
                                       "int32_t cmux_demo_new(void);\nvoid cmux_demo_uncalled")

SWIFT_TEXT = textwrap.dedent("""\
    import Foundation
    // cmux_demo_comment_only() would be called here.
    /* cmux_demo_comment_only() */
    let url = "https://example.com" ; let v = cmux_demo_called()
    let symbol = dlsym(handle, "cmux_demo_by_name")
    """)

TEST_SWIFT_TEXT = "func testIt() { cmux_demo_test_only() }\n"

BASELINE_TEXT = (f"{HEADER}\tcmux_demo_comment_only\n{HEADER}\tcmux_demo_test_only\n{HEADER}\tcmux_demo_uncalled\n")


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


class Fixture:
    def __init__(self) -> None:
        self.dir = Path(tempfile.mkdtemp(prefix="ffi-caller-ratchet-test-"))
        # fixture_env drops what git clears entering another repository (GIT_DIR, GIT_INDEX_FILE, ...), so a hook's
        # GIT_DIR cannot point git at the outer repository, and keeps the maintenance opt-out pairs.
        self.env = git_fixture_env.fixture_env()
        git_fixture_env.init_repo(self.dir, "-b", "main", env=self.env)
        self.git("config", "user.name", "t")
        self.git("config", "user.email", "t@example.com")
        self.write("scripts/cmux-next/ffi_caller_ratchet.py", SCRIPT.read_text())
        self.write(HEADER, HEADER_TEXT)
        self.write(SWIFT, SWIFT_TEXT)
        self.write(TEST_SWIFT, TEST_SWIFT_TEXT)
        self.write(BASELINE, BASELINE_TEXT)

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.dir), *args], check=True, capture_output=True, text=True,
                              env=self.env).stdout.strip()

    def write(self, path: str, text: str) -> None:
        file = self.dir / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def commit(self, message: str = "c") -> str:
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", message)
        return self.git("rev-parse", "HEAD")

    def pin(self, sha: str, *, url: str | None = None) -> None:
        """Pin the app to the cmux-app-ffi release built from sha (or write this url as is)."""
        url = url or (f"https://github.com/manaflow-ai/cmux/releases/download/cmux-app-ffi-{sha}/"
                      "CCmuxAppFFI.xcframework.zip")
        self.write(PIN, json.dumps({"url": url, "checksum": "0" * 64}))

    def check(self, *args: str) -> tuple[int, str]:
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--repo", str(self.dir), *args],
                                capture_output=True, text=True)
        return result.returncode, result.stdout + result.stderr

    def cleanup(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)


class CheckerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()
        self.addCleanup(self.fx.cleanup)

    def test_parses_only_the_exported_functions(self) -> None:
        module = load("ffi_caller_ratchet_under_test", SCRIPT)
        self.assertEqual(module.header_functions(HEADER_TEXT),
                         ["cmux_demo_called", "cmux_demo_by_name", "cmux_demo_comment_only", "cmux_demo_test_only",
                          "cmux_demo_uncalled"])

    def test_baseline_matching_the_tree_passes(self) -> None:
        code, out = self.fx.check("--report")
        self.assertEqual(code, 0, out)
        self.assertIn("2 of 5 exported functions have a Swift caller; 3 have none", out)

    def test_comment_and_test_target_mentions_are_not_callers(self) -> None:
        self.fx.write(BASELINE, f"{HEADER}\tcmux_demo_uncalled\n")
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn("cmux_demo_comment_only is exported", out)
        self.assertIn("cmux_demo_test_only is exported", out)

    def test_a_new_uncalled_export_fails_by_name_with_the_fix(self) -> None:
        self.fx.write(HEADER, HEADER_TEXT.replace("void cmux_demo_uncalled", "int32_t cmux_demo_new(void);\nvoid "
                                                  "cmux_demo_uncalled"))
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn(f"cmux_demo_new is exported in {HEADER} and no Swift outside a test target calls it", out)
        self.assertIn("step B", out)
        self.assertEqual(out.count("is exported in"), 1, out)

    def test_losing_the_last_caller_fails(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT.replace("cmux_demo_called()", "0"))
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn("cmux_demo_called is exported", out)

    def test_a_listed_function_that_gains_a_caller_must_leave_the_baseline(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT + "cmux_demo_uncalled(nil)\n")
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn("cmux_demo_uncalled", out)
        self.assertIn("now has a Swift caller", out)
        code, out = self.fx.check("--update")
        self.assertEqual(code, 0, out)
        self.assertIn("baseline 3 -> 2 entries", out)
        self.assertNotIn("cmux_demo_uncalled", (self.fx.dir / BASELINE).read_text())
        self.assertEqual(self.fx.check()[0], 0)

    def test_update_never_adds_a_line(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT.replace("cmux_demo_called()", "0"))
        code, out = self.fx.check("--update")
        self.assertEqual(code, 1, out)
        self.assertIn("--update never adds it", out)
        self.assertNotIn("cmux_demo_called", (self.fx.dir / BASELINE).read_text())

    def test_rev_reads_the_commit_not_the_working_tree(self) -> None:
        good = self.fx.commit()
        self.fx.write(SWIFT, "")
        self.assertEqual(self.fx.check()[0], 1)
        code, out = self.fx.check("--rev", good)
        self.assertEqual(code, 0, out)

    def test_a_step_a_export_must_be_listed_and_update_lists_it(self) -> None:
        self.fx.pin(self.fx.commit("pinned source"))
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        found = [line for line in out.splitlines() if line.startswith("ffi-caller-ratchet: ")]
        self.assertEqual(len(found), 1, out)
        self.assertIn(f"cmux_demo_new ({HEADER}) is not exported by the pinned app library (cmux-app-ffi-", found[0])
        self.assertIn("not in the baseline, so the re-pin that brings it in would be refused", found[0])
        self.assertIn("--update", found[0])
        self.assertNotIn("is exported in", out)
        code, out = self.fx.check("--update")
        self.assertEqual(code, 0, out)
        self.assertIn("baseline 3 -> 4 entries (1 awaiting the pin added)", out)
        self.assertIn(f"{HEADER}\tcmux_demo_new\n", (self.fx.dir / BASELINE).read_text())
        code, out = self.fx.check()
        self.assertEqual(code, 0, out)
        self.assertIn("ffi-caller-ratchet: ok: 6 exported functions, 4 with no Swift caller, all in the baseline", out)
        code, out = self.fx.check("--report")
        self.assertEqual(code, 0, out)
        self.assertIn("4 have none; 1 of those are not in the pinned app library yet", out)

    def test_a_repin_of_a_listed_step_a_export_passes(self) -> None:
        # #65686 (2026-11-29): the release bot's re-pin brought 7 step A exports into the app library; none was in
        # the baseline, so the merge went red here while its base passed, and the pin sat 143 min behind main.
        self.fx.pin(self.fx.commit("pinned source"))
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        self.assertEqual(self.fx.check("--update")[0], 0)
        self.fx.pin(self.fx.commit("step A merged, listed"))
        code, out = self.fx.check()
        self.assertEqual(code, 0, out)
        self.assertIn("ok: 6 exported functions, 4 with no Swift caller, all in the baseline", out)

    def test_once_the_pin_has_the_export_it_is_drift(self) -> None:
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        self.fx.pin(self.fx.commit("source with the export"))
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn(f"ffi-caller-ratchet: cmux_demo_new is exported in {HEADER} and no Swift outside a test target"
                      " calls it (port drift)", out)
        self.assertNotIn("ffi-caller-ratchet-note: ", out)

    def test_a_pin_that_cannot_be_read_judges_as_before(self) -> None:
        cases = {
            "missing": (None, f"{PIN} is missing"),
            "no tag": ("https://example.com/CCmuxAppFFI.xcframework.zip", f"the url in {PIN} names no cmux-app-ffi-"),
            "unreadable sha": ("https://example.com/cmux-app-ffi-" + "ab" * 20 + "/x.zip",
                               "git cannot read the pinned source of cmux-app-ffi-" + "ab" * 20),
        }
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        for case, (url, why) in cases.items():
            with self.subTest(case):
                (self.fx.dir / PIN).unlink(missing_ok=True)
                if url is not None:
                    self.fx.pin("", url=url)
                code, out = self.fx.check()
                self.assertEqual(code, 1, out)
                self.assertIn("ffi-caller-ratchet: cmux_demo_new is exported in", out)
                self.assertIn(f"ffi-caller-ratchet-note: {why}", out)
                self.assertIn("judged without the pin", out)

    def test_a_pinned_source_only_on_origin_is_fetched_not_skipped(self) -> None:
        # CI's push checkout is shallow (fetch-depth 2), so the pinned commit is often not in it. Judging without the
        # pin there made test_this_checkout_matches_its_baseline skip on feat-cmux-next while every PR failed it
        # (#43920's re-pin to #43039's step A, 2026-11-15): the checker fetches the pinned commit from origin first.
        self.fx.commit("base")
        upstream = Path(tempfile.mkdtemp(prefix="ffi-caller-ratchet-origin-"))
        self.addCleanup(shutil.rmtree, upstream, True)
        origin = git_fixture_env.clone_repo(self.fx.dir, upstream / "origin.git", "--bare", env=self.fx.env)
        subprocess.run(["git", "-C", str(origin), "config", "uploadpack.allowAnySHA1InWant", "true"], check=True,
                       env=self.fx.env)
        pinned = self.fx.commit("pinned source")
        self.fx.git("push", "-q", str(origin), f"{pinned}:refs/heads/pinned")
        self.fx.git("reset", "-q", "--hard", "HEAD~1")
        self.fx.git("reflog", "expire", "--expire=now", "--all")
        self.fx.git("gc", "-q", "--prune=now")
        self.fx.git("remote", "add", "origin", f"file://{origin}")
        with self.assertRaises(subprocess.CalledProcessError):
            self.fx.git("cat-file", "-e", pinned)
        self.fx.pin(pinned)
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertNotIn("judged without the pin", out)
        self.assertIn("cmux_demo_new", out)
        self.assertIn("is not exported by the pinned app library", out)
        # A developer's full clone (prepush-gate runs this on it) must not become shallow from the fetch.
        self.assertEqual(self.fx.git("rev-parse", "--is-shallow-repository"), "false")

    def test_a_shallow_checkout_like_ci_fetches_the_pin(self) -> None:
        # The push run's own state: a fetch-depth 2 clone whose pin names an older commit it does not hold.
        pinned = self.fx.commit("pinned source")
        self.fx.commit("later")
        tip = self.fx.commit("tip")
        upstream = Path(tempfile.mkdtemp(prefix="ffi-caller-ratchet-origin-"))
        self.addCleanup(shutil.rmtree, upstream, True)
        origin = git_fixture_env.clone_repo(self.fx.dir, upstream / "origin.git", "--bare", env=self.fx.env)
        subprocess.run(["git", "-C", str(origin), "config", "uploadpack.allowAnySHA1InWant", "true"], check=True,
                       env=self.fx.env)
        shallow = upstream / "shallow"
        git_fixture_env.clone_repo(f"file://{origin}", shallow, "--depth=2", env=self.fx.env)
        self.assertEqual(subprocess.run(["git", "-C", str(shallow), "rev-parse", "HEAD"], capture_output=True,
                                        text=True, check=True).stdout.strip(), tip)
        self.assertNotEqual(subprocess.run(["git", "-C", str(shallow), "cat-file", "-e", pinned],
                                           capture_output=True).returncode, 0)
        (shallow / PIN).parent.mkdir(parents=True, exist_ok=True)
        (shallow / PIN).write_text(json.dumps({"url": f"https://example.com/cmux-app-ffi-{pinned}/x.zip"}))
        (shallow / HEADER).write_text(NEW_EXPORT_HEADER)
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--repo", str(shallow)], capture_output=True,
                                text=True)
        out = result.stdout + result.stderr
        self.assertEqual(result.returncode, 1, out)
        self.assertNotIn("judged without the pin", out)
        self.assertIn("cmux_demo_new (", out)
        self.assertIn("is not exported by the pinned app library", out)

    def test_a_repo_that_is_no_git_repo_judges_as_before(self) -> None:
        self.fx.pin(self.fx.commit("pinned source"))
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        shutil.rmtree(self.fx.dir / ".git")
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn("ffi-caller-ratchet: cmux_demo_new is exported in", out)
        self.assertIn("ffi-caller-ratchet-note: git cannot read the pinned source", out)

    def test_no_note_when_nothing_new_is_judged(self) -> None:
        code, out = self.fx.check()  # no pin file, but every uncalled export is listed
        self.assertEqual(code, 0, out)
        self.assertNotIn("ffi-caller-ratchet-note: ", out)

    def test_baseline_and_update_keep_their_rules_with_a_pin(self) -> None:
        self.fx.pin(self.fx.commit("pinned source"))
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        before = (self.fx.dir / BASELINE).read_text()
        code, out = self.fx.check("--update")
        self.assertEqual(code, 0, out)
        self.assertIn("baseline 3 -> 4 entries (1 awaiting the pin added)", out)
        self.assertIn("cmux_demo_new", (self.fx.dir / BASELINE).read_text())
        # A listed function that gains a caller still has to leave, and --update still never adds a line.
        self.fx.write(SWIFT, SWIFT_TEXT.replace("cmux_demo_called()", "cmux_demo_uncalled(nil)"))
        code, out = self.fx.check()
        self.assertEqual(code, 1, out)
        self.assertIn("cmux_demo_uncalled", out)
        self.assertIn("now has a Swift caller", out)
        self.assertIn("cmux_demo_called is exported", out)  # in the pinned source, so drift
        code, out = self.fx.check("--update")
        self.assertEqual(code, 1, out)
        self.assertIn("--update never adds it", out)
        baseline = (self.fx.dir / BASELINE).read_text()
        self.assertNotIn("cmux_demo_uncalled", baseline)
        self.assertNotIn("cmux_demo_called", baseline)
        self.assertIn("cmux_demo_new", baseline)  # still awaiting the pin: its line stays until step B
        self.assertNotEqual(before, baseline)

    def assert_report_matches_baseline(self, code: int, out: str, listed: int) -> None:
        """--report's uncalled count is the baseline: a step A export the pin lacks is listed too, so the count holds
        with or without the pinned source. An unlisted export fails by name; a checkout that cannot read the pin
        (a shallow one) and has one skips."""
        note = next((line for line in out.splitlines() if "judged without the pin" in line), None)
        if note:
            self.skipTest(note)
        self.assertEqual(code, 0, out)
        match = re.search(r"; (\d+) have none; (\d+) of those are not in the pinned app library yet", out)
        self.assertIsNotNone(match, out)
        self.assertEqual(int(match.group(1)), listed, out)

    def test_this_checkout_matches_its_baseline(self) -> None:
        result = subprocess.run([sys.executable, "-I", str(SCRIPT), "--report"], capture_output=True, text=True)
        listed = [line for line in (ROOT / BASELINE).read_text().splitlines() if line and not line.startswith("#")]
        self.assert_report_matches_baseline(result.returncode, result.stdout + result.stderr, len(listed))

    def test_the_baseline_match_holds_with_a_step_a_header_with_or_without_the_pin(self) -> None:
        self.fx.pin(self.fx.commit("pinned source"))
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        self.assertEqual(self.fx.check("--update")[0], 0)
        self.assert_report_matches_baseline(*self.fx.check("--report"), 4)  # 3 listed before + step A's line
        (self.fx.dir / PIN).unlink()
        self.assert_report_matches_baseline(*self.fx.check("--report"), 4)


class GateLayerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.fx = Fixture()
        self.addCleanup(self.fx.cleanup)
        self.gate = load("cmux_next_prepush_gate_under_test", GATE)
        self.base = self.fx.commit("base")

    def drift(self, head: str) -> list[str]:
        return self.gate.port_drift(self.fx.dir, self.base, head)

    def test_a_push_that_adds_an_uncalled_export_is_refused(self) -> None:
        self.fx.write(HEADER, HEADER_TEXT.replace("void cmux_demo_uncalled", "int32_t cmux_demo_new(void);\nvoid "
                                                  "cmux_demo_uncalled"))
        found = self.drift(self.fx.commit("add an export"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_new is exported", found[0])

    def test_a_push_that_removes_the_last_caller_is_refused(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT.replace("cmux_demo_called()", "0"))
        found = self.drift(self.fx.commit("drop the caller"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_called", found[0])

    def test_the_bases_own_debt_is_not_the_pushs(self) -> None:
        self.fx.write(BASELINE, "")  # the base already fails: three uncalled exports, none listed
        self.base = self.fx.commit("base with debt")
        self.fx.write(HEADER, HEADER_TEXT + "/* cmux_demo_called */\n")
        self.assertEqual(self.drift(self.fx.commit("touch the header")), [])

    def test_a_comment_wrapping_the_last_caller_is_judged(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT.replace("let url", "/*\nlet url").replace('let symbol', '*/\nlet symbol'))
        found = self.drift(self.fx.commit("comment out the caller"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_called", found[0])

    def test_drift_already_on_the_integration_branch_is_not_a_merges(self) -> None:
        # Upstream lost cmux_demo_called's caller (a base red); a branch merges it in with an unrelated header edit.
        self.fx.write(SWIFT, SWIFT_TEXT.replace("cmux_demo_called()", "0"))
        tip = self.fx.commit("upstream drift")
        self.fx.git("update-ref", "refs/remotes/origin/feat-cmux-next", tip)
        self.fx.write(HEADER, HEADER_TEXT + "/* cmux_demo_note */\n")
        head = self.fx.commit("branch work on top")
        self.assertEqual(self.drift(head), [])
        # Without the tip ref the same push is refused for it.
        self.fx.git("update-ref", "-d", "refs/remotes/origin/feat-cmux-next")
        self.assertEqual(len(self.drift(head)), 1)

    def test_a_push_adding_an_export_the_pin_lacks_is_refused_until_it_is_listed(self) -> None:
        self.fx.pin(self.base)
        self.base = self.fx.commit("pin the app to the base")
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        found = self.drift(self.fx.commit("step A: a new export"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_new (", found[0])
        self.assertIn("--update", found[0])
        self.fx.write(BASELINE, (self.fx.dir / BASELINE).read_text() + f"{HEADER}\tcmux_demo_new\n")
        self.assertEqual(self.drift(self.fx.commit("step A: listed")), [])

    def test_a_push_whose_pinned_source_has_the_export_is_refused(self) -> None:
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        source = self.fx.commit("the export, published")
        self.fx.write(HEADER, HEADER_TEXT)
        self.fx.pin(source)
        self.base = self.fx.commit("base pinned to it")
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        found = self.drift(self.fx.commit("the export, no caller"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_new is exported", found[0])

    def test_a_repin_alone_is_not_refused(self) -> None:
        # The export was step A's and its caller is step B's: a re-pin (the bot's, or by hand) cannot add it.
        self.fx.pin(self.base)
        self.fx.write(HEADER, NEW_EXPORT_HEADER)
        self.base = self.fx.commit("step A merged, pin still old")
        self.fx.pin(self.base)
        self.assertEqual(self.drift(self.fx.commit("re-pin only")), [])

    def test_a_repin_with_a_caller_for_one_of_two_awaited_exports_is_refused_for_the_other(self) -> None:
        self.fx.pin(self.base)
        self.fx.write(HEADER, NEW_EXPORT_HEADER.replace("int32_t cmux_demo_new(void);",
                                                        "int32_t cmux_demo_new(void);\nint32_t cmux_demo_other(void);"))
        self.base = self.fx.commit("step A merged with two exports, pin still old")
        self.fx.pin(self.base)
        self.fx.write(SWIFT, SWIFT_TEXT + "let n = cmux_demo_new()\n")
        found = self.drift(self.fx.commit("re-pin and step B for one of them"))
        self.assertEqual(len(found), 1, found)
        self.assertIn("cmux_demo_other is exported", found[0])

    def test_a_swift_push_naming_no_ffi_function_skips_the_check(self) -> None:
        self.fx.write(SWIFT, SWIFT_TEXT + "let plain = 1\n")
        head = self.fx.commit("plain swift")
        self.gate.run = lambda *a, **k: self.fail("the checker ran for a push it cannot affect")
        self.assertEqual(self.drift(head), [])


class Wave10ScandirAndPoolTests(unittest.TestCase):
    @staticmethod
    def _load_mod():
        import importlib.util

        script = Path(__file__).resolve().parents[1] / "ffi_caller_ratchet.py"
        spec = importlib.util.spec_from_file_location("wave10_ffi_mod", script)
        assert spec is not None and spec.loader is not None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        return mod, script

    def test_python39_ast_and_managed_fork_pool_lifecycle(self) -> None:
        import ast
        from unittest import mock

        mod, script = self._load_mod()
        ast.parse(script.read_text(encoding="utf-8"), str(script), feature_version=(3, 9))

        fake_ok = mock.MagicMock()
        fake_ctx = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_ok
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
            with mod._managed_fork_pool(2) as pool:
                self.assertIs(pool, fake_ok)
        fake_ok.close.assert_called_once()
        fake_ok.terminate.assert_not_called()
        fake_ok.join.assert_called_once()

        fake_err = mock.MagicMock()
        fake_ctx.Pool.return_value = fake_err
        with mock.patch.object(mod.multiprocessing, "get_context", return_value=fake_ctx):
            with self.assertRaises(KeyboardInterrupt):
                with mod._managed_fork_pool(2) as pool:
                    self.assertIs(pool, fake_err)
                    raise KeyboardInterrupt("stop")
        fake_err.terminate.assert_called_once()
        fake_err.close.assert_not_called()
        fake_err.join.assert_called_once()

    def test_swift_callers_skips_symlinked_dir_matching_swift_ext(self) -> None:
        mod, _ = self._load_mod()
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "Packages/macOS/App/Sources/App"
            ext = root / "ext_dir"
            src.mkdir(parents=True)
            ext.mkdir()
            (ext / "Hidden.swift").write_text("let _ = cmux_hidden_fn()\n", encoding="utf-8")
            (src / "Linked.swift").symlink_to(ext)
            (src / "Real.swift").write_text("let _ = cmux_real_fn()\n", encoding="utf-8")
            found = mod.swift_callers(mod.Tree(root, None), {"cmux_hidden_fn", "cmux_real_fn"})
            self.assertEqual(found, {"cmux_real_fn"})


if __name__ == "__main__":
    unittest.main()
