#!/usr/bin/env python3
"""scripts/cmux-next/release-notes.py: highlights attach to the first build that adds them,
commit subjects fill the history, the index keeps the newest builds, and signatures verify."""
import base64, json, os, subprocess, sys, tempfile, unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
import functools
import multiprocessing
import threading
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next", "release-notes.py")
VALIDATOR = os.path.join(os.path.dirname(SCRIPT), "..", "whats-new", "validate.py")


def run(cwd, *args):
    return subprocess.run([sys.executable, SCRIPT, *args], cwd=cwd, capture_output=True, text=True, check=True).stdout


def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True, check=True).stdout.strip()




_FORK_CLASSES = {}
_FORK_METHODS = []
_FORK_RESULTS = {}
_FORK_STARTED = False


def _usable_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        with open("/sys/fs/cgroup/cpu.max") as fh:
            quota, period = fh.read().split()[:2]
        if quota != "max":
            cpus = min(cpus, max(1, int(quota) // max(1, int(period))))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _fork_case(cls_name):
    def decorator(fn):
        _FORK_METHODS.append((cls_name, fn.__name__))

        @functools.wraps(fn)
        def wrapper(self):
            if not getattr(self, "_running_in_pool", False):
                key = (cls_name, fn.__name__)
                if key in _FORK_RESULTS:
                    outcome = _FORK_RESULTS[key]
                    if outcome is None:
                        return
                    kind, detail = outcome
                    if kind == "skip":
                        self.skipTest(detail)
                    self.fail(detail)
            return fn(self)

        return wrapper

    return decorator


def _replay_fork_result(self, result):
    key = (type(self).__name__, self._testMethodName)
    if getattr(self, "_running_in_pool", False) or key not in _FORK_RESULTS:
        return None
    orig_result = result
    if result is None:
        result = self.defaultTestResult()
        start_run = getattr(result, "startTestRun", None)
        if start_run is not None:
            start_run()
    result.startTest(self)
    try:
        outcome = _FORK_RESULTS[key]
        if outcome is None:
            result.addSuccess(self)
        elif outcome[0] == "skip":
            result.addSkip(self, outcome[1])
        else:
            try:
                self.fail(outcome[1])
            except self.failureException:
                result.addFailure(self, sys.exc_info())
    finally:
        result.stopTest(self)
        if orig_result is None:
            stop_run = getattr(result, "stopTestRun", None)
            if stop_run is not None:
                stop_run()
    return result


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if res.unexpectedSuccesses:
        problems.extend(f"unexpected success: {test}" for test in res.unexpectedSuccesses)
    if problems:
        return item, ("fail", "\n".join(problems))
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    return item, None


def _ensure_fork_pool():
    global _FORK_STARTED
    if _FORK_STARTED or not _FORK_METHODS or sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    work = [item for item in _FORK_METHODS if not getattr(_FORK_CLASSES.get(item[0]), "__unittest_skip__", False)]
    workers = min(len(work), _usable_cpus(), 8)
    if workers <= 1:
        return
    _FORK_STARTED = True
    try:
        ctx = multiprocessing.get_context("fork")
        pool = ctx.Pool(processes=workers)
        try:
            results = pool.map(_run_fork_case, work, chunksize=1)
        except BaseException:
            pool.terminate()
            pool.join()
            raise
        else:
            pool.close()
            pool.join()
    except (OSError, ValueError):
        return
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class ReleaseNotesTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is ReleaseNotesTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    @_fork_case("ReleaseNotesTests")
    def test_pr_body_description_is_plain_and_deterministic(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        body = """## Summary\n\nInternal implementation details.\n\n## Changelog\n\nFixed: [Tabs](https://cmux.com/tabs) keep their position after restart\n\n## Testing\n\n- not user copy\n"""
        self.assertEqual(notes.pr_description(body), "Tabs keep their position after restart.")
        self.assertEqual(
            notes.pr_description(
                "## Summary\n\nInternal implementation details that must stay hidden.\n"
                "\n## Changelog\n\nFixed: Tabs keep their position after a restart,\n"
                "across every workspace window."
            ),
            "Tabs keep their position after a restart, across every workspace window.",
        )
        self.assertEqual(notes.pr_description("## Changelog\n\nnone\n"), "")
        for placeholder in ("Fixed: none", "Fixed: N/A", "Fixed:", "N/A"):
            with self.subTest(placeholder=placeholder):
                self.assertEqual(notes.pr_description("## Summary\n" + placeholder, "Tabs stay put"), "Tabs stay put.")
        self.assertEqual(
            notes.pr_description("## Summary\n\nTabs stay put after restart. The next sentence is implementation detail."),
            "Tabs stay put after restart.",
        )
        for punctuation in (".", "!", "?", "。", "！", "？"):
            with self.subTest(punctuation=punctuation):
                self.assertEqual(notes.pr_description(
                    f"## Changelog\n\nFixed: Tabs stay put{punctuation} Another sentence. A third sentence."),
                    f"Tabs stay put{punctuation}")
        self.assertEqual(notes.pr_description("", "Tabs stay put. Extra detail."), "Tabs stay put.")
        self.assertEqual(notes.pr_description("## Summary\n\n\"Tabs stay put.\" More detail."), "\"Tabs stay put.\"")
        self.assertEqual(
            notes.pr_description("## Summary\n\nTabs restore e.g. pinned panes after restart."),
            "Tabs restore e.g. pinned panes after restart.",
        )
        self.assertEqual(
            notes.pr_description("## Summary\n\nChoose “Keep tabs.” after restart."),
            "Choose “Keep tabs.” after restart.",
        )
        self.assertEqual(
            notes.pr_description("## Summary\n\nSee https://cmux-platform.example/run/123 for details." , "Tabs stay put"),
            "Tabs stay put.",
        )
        self.assertEqual(
            notes.pr_description("## Summary\n\nThe run is on gcp-codex-lane-2.us-west1.c.example.internal." , "Tabs stay put"),
            "Tabs stay put.",
        )
        self.assertEqual(
            notes.pr_description("## Changelog\n\nFixed: The run is 0123456789abcdef0123 and uses cmux-platform." , "Tabs stay put"),
            "Tabs stay put.",
        )
        self.assertEqual(
            notes.pr_description("## Summary\n\nImplementation details.\n\n## Changelog\n\nnone", "Tabs stay put"),
            "Tabs stay put.",
        )
        self.assertEqual(
            notes.pr_description("## Summary\n\nTabs stay put after a restart,\nacross every workspace window."),
            "Tabs stay put after a restart, across every workspace window.",
        )
        self.assertEqual(
            notes.pr_description("## Changelog\n\nFixed: Tabs stay put after a restart,\nacross every workspace window."),
            "Tabs stay put after a restart, across every workspace window.",
        )

    @_fork_case("ReleaseNotesTests")
    def test_summary_lines_carry_no_work_tracking_codes_or_infrastructure(self):
        # Leo 2026-11-02, on What's New rows: "why is the what's new the 0 information density one".
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_codes", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        self.assertEqual(
            notes.summary_entry("P0 RESIZE KEYS K4: Ctrl-Shift-J/K move a row edge one exact step (#31001)"),
            ("changed", "Ctrl-Shift-J/K move a row edge one exact step"))
        self.assertIsNone(notes.summary_entry("P0 RESIZE F1 part 1 of 2 (#31002)"))
        self.assertEqual(notes.summary_entry("Chrome glyphs come from one bitmap (REOPEN-F7 part A2)"),
                         ("changed", "Chrome glyphs come from one bitmap"))
        self.assertEqual(notes.summary_entry("Cmux NEXT agent pane: a file drag rings the composer"),
                         ("changed", "A file drag rings the composer"))
        self.assertIsNone(notes.summary_entry("Start the Native link in ad hoc builds"))
        self.assertIsNone(notes.summary_entry("Cancelled, skipped and superseded runs are not counted as failing"))
        # No filler under a title: a PR body with nothing usable gives no description.
        self.assertEqual(notes.pr_description("", "The run uses cosmic-gray."), "")

    @_fork_case("ReleaseNotesTests")
    def test_description_safety_and_sentence_boundaries(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        unsafe = (
            "See https://private.example/changes for details.",
            "See private.example/changes for details.",
            "The run uses cosmic-gray.",
            "The session is 01234567-89ab-cdef-0123-456789abcdef.",
            "The session is aid-0123456789abcdef.",
            "Tabs stay put after work in cmux-platform.",
        )
        for text in unsafe:
            for heading in ("Summary\n", "Changelog\nFixed:"):
                with self.subTest(text=text, heading=heading):
                    description = notes.pr_description(f"## {heading} {text}", "Tabs stay put")
                    self.assertEqual(description, "Tabs stay put.")
            # Never the filler line (Leo 2026-11-02, "the 0 information density one").
            self.assertEqual(notes.pr_description("", text), "")
        for text in (
            "Tabs restore e.g. pinned panes after restart.",
            "Tabs restore i.e. reopen after restart.",
            "Tabs restore e.g. pinned panes etc. after restart.",
            "Tabs restore e.g. pinned panes, i.e. saved panes, etc. after restart.",
            "'Tabs stay put.'",
            '"Tabs stay put."',
            "“Tabs stay put.”",
            "‘Tabs stay put.’",
            'Choose "Keep tabs." after restart.',
            "Choose “Keep tabs.” after restart.",
            "Choose 'Keep tabs.' after restart.",
            "Choose ‘Keep tabs.’ after restart.",
            "Don't close tabs after choosing 'Keep tabs.' on restart.",
            "Don't close tabs after choosing ‘Keep tabs.’ on restart.",
            "Zoom stays at 1.5 after restart.",
            "Tabs wait... then restore after restart.",
        ):
            with self.subTest(text=text):
                description = notes.pr_description(f"## Summary\n{text} More detail.")
                self.assertEqual(description, text)
                args = type("Args", (), {"short": "1.0.0-nightly.1", "date": "2026-10-30"})()
                digest = notes.summary_whats_new_digest(args, [
                    {"group": "fixed", "title": "Tabs stay put", "description": description}])
                self.assertIsNotNone(digest)
                self.assertEqual(digest["entries"][0]["summary"]["en"], text)

    @_fork_case("ReleaseNotesTests")
    def test_private_sources_are_rejected_before_markdown_normalization(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        unsafe = (
            "The run is on cmux12s-mac-mini.",
            "See //10.0.0.1/private for details.",
            "See [the run](https://private.example/run) for details.",
            "The value is session_id_abcdefghij.",
            "See [the run](https://cmux.com.private.example/run) for details.",
            "See [the run](https://github.com/manaflow-ai-private/cmux) for details.",
        )
        for text in unsafe:
            for prefix in ("## Summary\n", "## Changelog\nFixed: "):
                with self.subTest(text=text, prefix=prefix):
                    self.assertEqual(notes.pr_description(prefix + text, "Tabs stay put"), "Tabs stay put.")

    @_fork_case("ReleaseNotesTests")
    def test_sentence_ending_no_and_etc_stop_description_extraction(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        for text, first in (
            ("Choose yes or no. Tabs restore. Panes remain.", "Choose yes or no."),
            ("Restore tabs, panes, etc. Keep your layout. Resume work.", "Restore tabs, panes, etc."),
        ):
            with self.subTest(text=text):
                self.assertEqual(notes.pr_description("## Summary\n" + text), first)
                self.assertEqual(notes.pr_description("## Summary\n" + first), first)

    @_fork_case("ReleaseNotesTests")
    def test_complete_quoted_sentences_still_end_description_extraction(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        for opening, closing in (("'", "'"), ('"', '"'), ("‘", "’"), ("“", "”")):
            with self.subTest(opening=opening):
                first = f"{opening}Tabs stay put.{closing}"
                self.assertEqual(notes.pr_description(
                    f"## Summary\n{first} {opening}Panes stay open.{closing} More detail."), first)
                self.assertEqual(notes.pr_description(
                    f"## Summary\nDon't close tabs. {opening}Keep tabs.{closing}"), "Don't close tabs.")

    @_fork_case("ReleaseNotesTests")
    def test_public_links_remain_allowed(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        self.assertEqual(
            notes.pr_description("## Summary\nSee [the changelog](https://github.com/manaflow-ai/cmux/pull/12345) for details."),
            "See the changelog for details.",
        )

    @_fork_case("ReleaseNotesTests")
    def test_pr_body_timeout_returns_media_style_empty_fallback(self):
        import importlib.util
        from unittest import mock
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        with mock.patch.object(notes.subprocess, "run", side_effect=notes.subprocess.TimeoutExpired("gh", 10)):
            body = notes.pr_body(123, None)
        self.assertEqual(body, "")
        self.assertEqual(notes.pr_description(body, "Tabs stay put"), "Tabs stay put.")
        with mock.patch.object(notes.subprocess, "run", side_effect=FileNotFoundError("gh")):
            self.assertEqual(notes.pr_body(123, None), "")
        with mock.patch.object(notes.subprocess, "run") as run:
            self.assertEqual(notes.pr_body(123, None, deadline=0), "")
            run.assert_not_called()

    @_fork_case("ReleaseNotesTests")
    def test_pr_body_outage_obeys_shared_budget(self):
        import importlib.util
        from unittest import mock
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        elapsed = 0

        def timeout(*args, **kwargs):
            nonlocal elapsed
            elapsed += kwargs["timeout"]
            raise notes.subprocess.TimeoutExpired("gh", kwargs["timeout"])

        with mock.patch.object(notes.time, "monotonic", side_effect=lambda: elapsed), \
                mock.patch.object(notes.subprocess, "run", side_effect=timeout) as run:
            for number in range(200):
                body = notes.pr_body(number, None, deadline=25)
                self.assertEqual(notes.pr_description(body, "Tabs stay put"), "Tabs stay put.")
            self.assertEqual(elapsed, 25)
            self.assertEqual([call.kwargs["timeout"] for call in run.call_args_list], [10, 10, 5])

    @_fork_case("ReleaseNotesTests")
    def test_backend_descriptions_are_internal_and_summary_digest_uses_description(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        self.assertTrue(notes.internal_change("fix: encode snapshot cutoff for Postgres"))
        self.assertFalse(notes.internal_change("fix: tabs keep their position"))
        args = type("Args", (), {"short": "1.0.0-nightly.1", "date": "2026-10-30"})()
        digest = notes.summary_whats_new_digest(args, [{"group": "fixed", "title": "Tabs keep their position", "description": "They stay put after restart."}])
        self.assertEqual(digest["entries"][0]["summary"]["en"], "They stay put after restart.")

    @_fork_case("ReleaseNotesTests")
    def test_build_pr_descriptions_are_embedded_and_backend_items_are_hidden(self):
        since = self.head
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "fix: tabs keep their position after restart (#123)")
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "fix: encode snapshot cutoff for Postgres (#124)")
        head = git(self.repo, "rev-parse", "HEAD")
        fixture = os.path.join(self.repo, "pr-fixture.json")
        with open(fixture, "w") as out:
            json.dump({"bodies": {
                "123": "<!-- generated -->\n## Changelog\n\nFixed: [Tabs](https://cmux.com/tabs) keep their position after restart. More detail. Even more detail.",
                "124": "## Summary\n\nInternal database cutoff plumbing.",
            }, "files": {}}, out)
        notes_dir = os.path.join(self.repo, "pr-notes")
        env = {**os.environ, "CMUX_RELEASE_NOTES_PR_FIXTURE": fixture}
        result = subprocess.run(
            [sys.executable, SCRIPT, "build", "--build", "9", "--short", "1.0.0-nightly.9", "--date", "2026-10-30",
             "--head", head, "--since", since, "--out", notes_dir, "--pr-descriptions"],
            cwd=self.repo, env=env, capture_output=True, text=True, check=True,
        )
        self.assertTrue(result.stdout.strip())
        with open(os.path.join(notes_dir, "9.json")) as source:
            notes = json.load(source)
        by_pr = {item["pr"]: item for item in notes["items"]}
        self.assertEqual(by_pr[123]["description"], "Tabs keep their position after restart.")
        self.assertTrue(by_pr[124]["internal"])
        self.assertEqual([line["title"] for line in notes["summary"]], ["Tabs keep their position after restart"])
        self.assertEqual(notes["whatsNew"]["entries"][0]["summary"]["en"], "Tabs keep their position after restart.")

    @_fork_case("ReleaseNotesTests")
    def test_invalid_descriptions_fall_back_without_dropping_the_change(self):
        since = self.head
        title = "Tabs keep their position after restart"
        git(self.repo, "commit", "-q", "--allow-empty", "-m", f"fix: {title} (#123)")
        head = git(self.repo, "rev-parse", "HEAD")
        fixture = os.path.join(self.repo, "invalid-description-fixture.json")
        notes_dir = os.path.join(self.repo, "invalid-description-notes")
        invalid = [f"Resolves {reference}." for reference in (
            "#12345", "issue 12345", "PR #12345", "pull request 12345", "cx-abc123")]
        invalid += [
            "- fix: keep tabs in place",  # Plain copy is still a commit subject after stripping the bullet.
            "- fix(tabs): keep tabs in place",
            "Fixed: none", "Fixed: N/A", "Fixed: n/a", "Fixed:", "N/A", "Summary: N/A",
            "The run is on cmux12s-mac-mini.",
            "See //10.0.0.1/private for details.",
            "See [the run](https://private.example/run) for details.",
            "The value is session_id_abcdefghij.",
        ]
        for description in invalid:
            for section in ("## Summary\n", "## Changelog\nFixed: "):
                with self.subTest(description=description, section=section):
                    with open(fixture, "w") as out:
                        json.dump({"bodies": {"123": f"{section}{description}"}}, out)
                    subprocess.run(
                        [sys.executable, SCRIPT, "build", "--build", "9", "--short", "1.0.0-nightly.9",
                         "--date", "2026-10-30", "--head", head, "--since", since, "--out", notes_dir,
                         "--pr-descriptions"], cwd=self.repo,
                        env={**os.environ, "CMUX_RELEASE_NOTES_PR_FIXTURE": fixture},
                        capture_output=True, text=True, check=True,
                    )
                    with open(os.path.join(notes_dir, "9.json")) as source:
                        notes = json.load(source)
                    expected = title + "."
                    self.assertEqual(notes["items"][0]["description"], expected)
                    self.assertEqual(notes["summary"][0]["description"], expected)
                    entries = notes["whatsNew"]["entries"]
                    self.assertEqual(len(entries), 1)
                    self.assertEqual(entries[0]["id"], "summary-0")
                    self.assertEqual(entries[0]["summary"]["en"], expected)

    @_fork_case("ReleaseNotesTests")
    def test_digest_rejects_invalid_description_without_dropping_valid_title(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        args = type("Args", (), {"short": "1.0.0-nightly.1", "date": "2026-10-30"})()
        digest = notes.summary_whats_new_digest(args, [{
            "group": "fixed", "title": "Tabs stay put", "description": "fix: keep tabs in place."}])
        self.assertIsNotNone(digest)
        self.assertEqual(digest["entries"][0]["summary"]["en"], "Tabs stay put.")

    @_fork_case("ReleaseNotesTests")
    def test_low_density_rows_never_reach_the_digest(self):
        # Leo 2026-11-02, "the 0 information density one": work-stream codes, a code-only subject,
        # a summary that is a piece of its title, and every pipeline line read as "improved".
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_density", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        self.assertEqual(
            notes.summary_entry("P0 RESIZE KEYS K4: Ctrl-Shift-J/K move a row edge one exact step (#32001)"),
            ("changed", "Ctrl-Shift-J/K move a row edge one exact step"))
        self.assertEqual(
            notes.summary_entry("Cmux-tui + app: hidden terminals no longer wake the app (SWITCH FRAMES SF-5 B) (#3)"),
            ("fixed", "Hidden terminals no longer wake the app"))
        self.assertEqual(notes.summary_entry("Chrome glyphs keep size and scale (REOPEN-F7 part A2)"),
                         ("changed", "Chrome glyphs keep size and scale"))
        self.assertIsNone(notes.summary_entry("P0 RESIZE F1 part 1 of 2 (#32002)"))
        self.assertEqual(notes.summary_entry("Pick a model (GPT-5 only) per chat"),
                         ("changed", "Pick a model (GPT-5 only) per chat"))
        # A code-only subject takes its pull request's description as its line.
        subject = "P0 RESIZE F1 part 1 of 2 (#32002)"
        lines = notes.summarize_changes([subject], descriptions={
            subject: "Closing a pane no longer tears down its terminal during the close animation."})
        self.assertEqual(lines, [{"group": "fixed",
                                  "title": "Closing a pane no longer tears down its terminal during the close animation"}])
        for piece in ("And name the check that refuses it", "(alternates) to Cloud", "8 under the run", "Size and scale"):
            self.assertTrue(notes.is_fragment(piece), piece)
        for whole in ("Not one globe.", "macOS windows keep their shadow", "Turn it on from the Command Palette"):
            self.assertFalse(notes.is_fragment(whole), whole)
        # The validator refuses the codes in a curated entry.
        validate = notes._description_validator()
        for text in ("P0 RESIZE keys move a row.", "Glyphs share a bitmap (REOPEN-F7).", "Panes close faster, part 1 of 2."):
            problems = validate.Problems("entry")
            validate.check_text(problems, "summary", text, "summary", "en")
            self.assertTrue(problems.items, text)

    @_fork_case("ReleaseNotesTests")
    def test_long_digest_title_fallback_never_makes_a_fragment_the_summary(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_descriptions", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        args = type("Args", (), {"short": "1.0.0-nightly.1", "date": "2026-10-30"})()
        title = "Sidebar rows keep their order, even when a workspace is renamed while another one is dragged"
        for description in (None, "", "fix: keep rows in place.", "See issue #12345."):
            with self.subTest(description=description):
                line = {"group": "fixed", "title": title}
                if description is not None:
                    line["description"] = description
                digest = notes.summary_whats_new_digest(args, [line])
                self.assertIsNotNone(digest)
                self.assertEqual(len(digest["entries"]), 1)
                entry = digest["entries"][0]
                self.assertEqual(entry["title"]["en"], "Sidebar rows keep their order")
                # "Even when …" is the rest of the sentence, not one of its own: the summary is the
                # whole line, which the page shows as the one title (Leo 2026-11-02: "the 0
                # information density one", on rows whose line was a piece of the title).
                self.assertEqual(entry["summary"]["en"], title + ".")
        description = "Your layout stays stable as you rename workspaces."
        digest = notes.summary_whats_new_digest(args, [
            {"group": "fixed", "title": title, "description": description}])
        self.assertEqual(digest["entries"][0]["summary"]["en"], description)

    @_fork_case("ReleaseNotesTests")
    def test_digest_titles_are_unique_when_long_lines_share_a_first_clause(self):
        # Review of #22099: short_title cuts both lines to "Sidebar rows keep their order",
        # and the pre-publish check rejects a digest that shows one title twice.
        import argparse, importlib.util
        script = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "scripts", "cmux-next", "release-notes.py")
        spec = importlib.util.spec_from_file_location("release_notes_digest", script)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        lines = [
            {"group": "fixed", "title": "Sidebar rows keep their order, even when a workspace is renamed while another one is dragged"},
            {"group": "fixed", "title": "Sidebar rows keep their order, after a relaunch restores every window and each of its workspaces"},
        ]
        args = argparse.Namespace(short="1.0.0-nightly.1", date="2026-10-19")
        digest = notes.summary_whats_new_digest(args, lines)
        titles = [entry["title"]["en"].lower() for entry in digest["entries"]]
        self.assertEqual(len(titles), len(set(titles)), titles)

    @_fork_case("ReleaseNotesTests")
    def test_short_title_never_cuts_inside_parentheses(self):
        # Leo 2026-11-01: What's New showed "Routing follow-ups (trim recovered route" over
        # "Prepared presets only, cap before split).", one line cut at a comma inside its parens.
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_parens", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        line = "Routing follow-ups (trim recovered route, prepared presets only, cap before split)"
        self.assertIsNone(notes.short_title(line, 60))
        self.assertEqual(
            notes.short_title("Routing follow-ups (trim route, presets only), and the cap moves before the split in every pass", 60),
            "Routing follow-ups (trim route, presets only)",
        )

    def setUp(self):
        self.repo = tempfile.mkdtemp()
        git(self.repo, "init", "-q")
        git(self.repo, "config", "user.email", "t@example.com")
        git(self.repo, "config", "user.name", "t")
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "base")
        self.base = git(self.repo, "rev-parse", "HEAD")
        os.makedirs(os.path.join(self.repo, "release-notes/next/highlights"))
        with open(os.path.join(self.repo, "release-notes/next/highlights/update-card.md"), "w") as f:
            f.write("title: Updates you barely notice\naction: palette.checkForUpdates | Try it\n\nRestart when you want.\n")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-q", "-m", "updates: the R114 card")
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "sidebar: tidy")
        self.head = git(self.repo, "rev-parse", "HEAD")

    def build(self, since, build="2"):
        out = os.path.join(self.repo, "out")
        run(self.repo, "build", "--build", build, "--short", f"1.0.0-nightly.{build}", "--date", "2026-10-04",
            "--head", self.head, "--since", since, "--out", out)
        with open(os.path.join(out, f"{build}.json")) as f:
            return json.load(f)

    @_fork_case("ReleaseNotesTests")
    def test_a_highlight_attaches_to_the_build_that_adds_it(self):
        notes = self.build(self.base)
        self.assertEqual([h["title"] for h in notes["highlights"]], ["Updates you barely notice"])
        self.assertEqual(notes["highlights"][0]["action"], {"id": "palette.checkForUpdates", "title": "Try it"})
        self.assertEqual(notes["highlights"][0]["body"], "Restart when you want.")
        self.assertEqual(notes["changes"], ["sidebar: tidy", "updates: the R114 card"])

    @_fork_case("ReleaseNotesTests")
    def test_notes_name_their_commit_and_the_time_they_were_made(self):
        # The Updated card names the build by both (Leo 2026-10-26: "it just says updated to nightly").
        notes = self.build(self.base)
        self.assertEqual(notes["head"], self.head)
        self.assertRegex(notes["builtAt"], r"^2\d{3}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

    @_fork_case("ReleaseNotesTests")
    def test_a_later_build_has_no_highlight_only_changes(self):
        added = git(self.repo, "rev-parse", "HEAD~1")
        notes = self.build(added, build="3")
        self.assertEqual(notes["highlights"], [])
        self.assertEqual(notes["changes"], ["sidebar: tidy"])

    @_fork_case("ReleaseNotesTests")
    def test_added_then_reverted_highlight_is_absent_from_notes_and_digest(self):
        path = "release-notes/next/highlights/reverted-tray.md"
        with open(os.path.join(self.repo, path), "w") as f:
            f.write("title: Reverted tray\naction: palette.checkForUpdates | Try it\n\nA reverted feature.\n")
        git(self.repo, "add", path)
        git(self.repo, "commit", "-q", "-m", "feat: Add tray highlight")
        git(self.repo, "revert", "--no-edit", "HEAD")
        self.head = git(self.repo, "rev-parse", "HEAD")
        # The checkout can contain an untracked stale copy; the source tree wins.
        with open(os.path.join(self.repo, path), "w") as f:
            f.write("title: Stale tray\n\nDo not publish this.\n")
        for since in (self.base, ""):
            with self.subTest(since=since):
                notes = self.build(since)
                self.assertEqual([h["id"] for h in notes["highlights"]], ["update-card"])
                self.assertEqual([e["id"] for e in notes["whatsNew"]["entries"]], ["update-card"])
                self.assert_valid_digest(notes["whatsNew"])

    @_fork_case("ReleaseNotesTests")
    def test_a_long_summary_line_without_a_clause_stays_out_of_the_digest(self):
        since = self.head
        git(self.repo, "commit", "-q", "--allow-empty", "-m",
            "feat: Keep favorite destinations within easy reach across all of your open windows")
        self.head = git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="5")
        # The line stays out; with nothing else to say, the build carries the generic entry.
        self.assertEqual([e["id"] for e in notes["whatsNew"]["entries"]], ["fixes-and-improvements"])

    @_fork_case("ReleaseNotesTests")
    def test_summary_only_build_generates_a_valid_digest(self):
        since = self.head
        for subject in (
            # A digest title keeps a whole line of at most 60 characters (#21873).
            "feat: Keep favorite destinations within easy reach",
            "fix: Preserve the selected tab when another window closes",
            "perf: Make switching between open windows smoother",
        ):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")

        notes = self.build(since, build="4")
        self.assertEqual(notes["highlights"], [])
        document = notes["whatsNew"]
        self.assertEqual([entry["category"] for entry in document["entries"]], ["new", "fixed", "improved"])
        self.assertTrue(all(len(entry["title"]["en"]) <= 60 for entry in document["entries"]))
        self.assertLessEqual(len(document["headline"]["en"]), 90)
        self.assertTrue(all(entry["docs"] == "https://cmux.com/docs/changelog" for entry in document["entries"]))
        self.assert_valid_digest(document)

    @_fork_case("ReleaseNotesTests")
    def test_highlight_digest_wins_over_summary_fallback(self):
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "fix: Preserve the selected tab when another window closes")
        self.head = git(self.repo, "rev-parse", "HEAD")

        notes = self.build(self.base, build="5")
        self.assertTrue(notes["summary"])
        self.assertEqual([entry["id"] for entry in notes["whatsNew"]["entries"]], ["update-card"])
        self.assertEqual(notes["whatsNew"]["entries"][0]["tryIt"], {"action": "palette.checkForUpdates"})
        self.assert_valid_digest(notes["whatsNew"])

    @_fork_case("ReleaseNotesTests")
    def test_empty_summary_gets_the_generic_digest_with_the_range_link(self):
        # claude-sr2, 2026-10-27: a span with nothing user-facing publishes "Fixes and improvements"
        # linking the span's commits, instead of failing publish-nightly (runs 40357660985, 40232558078).
        since = self.head
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "ci: Refresh build cache")
        self.head = git(self.repo, "rev-parse", "HEAD")

        notes = self.build(since, build="6")
        self.assertEqual(notes["summary"], [])
        self.assertEqual(notes["highlights"], [])
        document = notes["whatsNew"]
        self.assertEqual(document["headline"], {"en": "Fixes and improvements"})
        [entry] = document["entries"]
        self.assertEqual((entry["id"], entry["title"]["en"]), ("fixes-and-improvements", "Fixes and improvements"))
        self.assertEqual(entry["docs"], f"https://github.com/manaflow-ai/cmux/compare/{since}...{self.head}")
        self.assert_valid_digest(document)
        self.assertFalse(os.path.exists(os.path.join(self.repo, "out", "community-6.md")))

    @_fork_case("ReleaseNotesTests")
    def test_the_generic_digest_without_a_start_links_the_head_commits(self):
        import argparse, importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_generic", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        args = argparse.Namespace(short="1.0.0-nightly.13", date="2026-10-04", head="a" * 40, since="")
        [entry] = notes.generic_whats_new_digest(args)["entries"]
        self.assertEqual(entry["docs"], "https://github.com/manaflow-ai/cmux/commits/" + "a" * 40)

    def assert_valid_digest(self, document):
        path = os.path.join(self.repo, document["version"] + ".json")
        with open(path, "w") as f:
            json.dump(document, f)
        result = subprocess.run([sys.executable, VALIDATOR, path], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    @_fork_case("ReleaseNotesTests")
    def test_the_index_keeps_the_newest_builds_first(self):
        out = os.path.join(self.repo, "out")
        self.build(self.base, build="2")
        run(self.repo, "index", "--notes", os.path.join(out, "2.json"), "--out", os.path.join(out, "index.json"))
        self.build(self.base, build="3")
        run(self.repo, "index", "--notes", os.path.join(out, "3.json"), "--previous", os.path.join(out, "index.json"),
            "--keep", "1", "--out", os.path.join(out, "index.json"))
        with open(os.path.join(out, "index.json")) as f:
            self.assertEqual([b["build"] for b in json.load(f)["builds"]], ["3"])

    @_fork_case("ReleaseNotesTests")
    def test_metadata_only_pr_list_skips_file_history(self):
        import importlib.util
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location("release_notes_metadata", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "fix: preserve focus (#302)")
        self.head = git(self.repo, "rev-parse", "HEAD")

        def repo_git(*args):
            return subprocess.run(["git", *args], cwd=self.repo, capture_output=True,
                                  text=True, check=True).stdout

        with patch.object(notes, "git", side_effect=repo_git) as calls:
            expected = [(s, a) for s, a, _ in notes.span_commits(self.base, self.head, limit=None)]
            self.assertEqual(calls.call_count, 2)
            for limit in (None, 1, 0):
                calls.reset_mock()
                self.assertEqual(notes.commits_with_authors(self.base, self.head, limit=limit),
                                 expected[:limit])
                self.assertEqual(calls.call_count, 1)
                self.assertNotIn("--name-only", calls.call_args.args)

    @_fork_case("ReleaseNotesTests")
    def test_bounded_span_path_scan_counts_filtered_commits(self):
        import importlib.util
        from unittest.mock import patch
        spec = importlib.util.spec_from_file_location("release_notes_bounded_paths", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        since = self.head
        for filename, subject in (("old.txt", "fix: old (#403)"),
                                  ("visible.txt", "fix: visible (#404)"),
                                  ("filtered.txt", "drop fixture (#405)")):
            with open(os.path.join(self.repo, filename), "w") as f:
                f.write(subject)
            git(self.repo, "add", filename)
            git(self.repo, "commit", "-q", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")

        def repo_git(*args):
            return subprocess.run(["git", *args], cwd=self.repo, capture_output=True,
                                  text=True, check=True).stdout

        with patch.object(notes, "git", side_effect=repo_git) as calls, \
                patch.object(notes, "private_text", side_effect=lambda s: None if s.startswith("drop fixture") else s):
            expected = notes.span_details(since, self.head, limit=None)[:1]
            self.assertEqual(expected[0][2], ["visible.txt"])
            calls.reset_mock()
            self.assertEqual(notes.span_details(since, self.head, limit=1), expected)
            path_call = next(c.args for c in calls.call_args_list if "--name-only" in c.args)
            self.assertIn("--max-count=2", path_call)
            calls.reset_mock()
            self.assertEqual(notes.span_details(since, self.head, limit=0), [])
            self.assertEqual(calls.call_count, 1)

    @_fork_case("ReleaseNotesTests")
    def test_appcast_uses_one_path_scan_and_keeps_full_pr_list(self):
        import argparse
        import contextlib
        import importlib.util
        import io
        from pathlib import Path
        from unittest.mock import Mock, patch
        spec = importlib.util.spec_from_file_location("release_notes_appcast_scan", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        since = self.head
        for subject in ("fix: keep selection (#401)", "fix: preserve focus (#402)",
                        "fix: preserve focus again (#402)"):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")

        def repo_git(*args):
            return subprocess.run(["git", *args], cwd=self.repo, capture_output=True,
                                  text=True, check=True).stdout

        update = Mock()
        fake = type(sys)("nightly_release_notes")
        fake.update_appcasts = update
        args = argparse.Namespace(since=since, head=self.head, build="8", appcasts=self.repo,
                                  feeds=["appcast.xml"])
        with patch.object(notes, "git", side_effect=repo_git) as calls, \
                patch.object(notes, "MAX_CHANGES", 1), \
                patch.dict(sys.modules, {"nightly_release_notes": fake}), \
                patch.object(sys, "path", list(sys.path)), contextlib.redirect_stdout(io.StringIO()):
            # Explicitly model the previous cap on summary subjects, but never the PR list.
            old_subjects = [s for s, _, paths in notes.span_commits(since, self.head, limit=1)
                            if not notes.tooling_only(paths)]
            expected = notes.summary_text(notes.summarize_changes(old_subjects)) or "Maintenance and internal improvements."
            calls.reset_mock()
            notes.appcast(args)
            self.assertEqual(calls.call_count, 2)
            self.assertEqual(sum("--name-only" in c.args for c in calls.call_args_list), 1)
            path_call = next(c.args for c in calls.call_args_list if "--name-only" in c.args)
            self.assertIn("--max-count=1", path_call)
            update.assert_called_once_with(Path(self.repo), "8", expected, ("appcast.xml",),
                                           since=since, pull_requests=[402, 401])

    @_fork_case("ReleaseNotesTests")
    def test_prs_lists_each_pr_in_the_span_once_newest_first(self):
        since = self.head
        for subject in ("fix(sidebar): keep the row (#101)", "safe-push train: merge abc", "feat: a tab moves (#102)",
                        "fix(sidebar): keep the row, again (#101)"):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")
        self.assertEqual(run(self.repo, "prs", "--head", self.head, "--since", since, "--repo", "o/r"), (
            "### PRs in this build\n\n"
            "- [#101](https://github.com/o/r/pull/101) fix(sidebar): keep the row, again by t\n"
            "- [#102](https://github.com/o/r/pull/102) feat: a tab moves by t\n"
            "\n1 commit without a PR number not listed.\n"))

    def private_names_file(self, redacts=True):
        # A stand-in for the private checker: the real list never enters this repo.
        path = os.path.join(self.repo, f"fake_private_names_{redacts}.py")
        with open(path, "w") as f:
            f.write("import re\nTEXT_MATCH = re.compile(r'(?i)\\bzorblax\\w*')\n"
                    "def found_in_text(text):\n    return bool(text) and TEXT_MATCH.search(text) is not None\n")
            if redacts:
                f.write("def redact(text):\n    return TEXT_MATCH.sub('[private]', text or '')\n")
        return path

    def private_span(self):
        since = self.head
        for subject in ("fix: route zorblax-gateway calls (#201)", "feat: a tab moves (#202)"):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", subject)
        git(self.repo, "-c", "user.name=Zorblax Bot", "commit", "-q", "--allow-empty", "-m", "fix: quiet (#203)")
        self.head = git(self.repo, "rev-parse", "HEAD")
        return since

    @_fork_case("ReleaseNotesTests")
    def test_prs_redacts_private_names_with_the_checker_file(self):
        since = self.private_span()
        result = subprocess.run([sys.executable, SCRIPT, "prs", "--head", self.head, "--since", since, "--repo", "o/r",
                                 "--private-names", self.private_names_file()],
                                cwd=self.repo, capture_output=True, text=True, check=True)
        self.assertNotIn("zorblax", result.stdout.lower())
        self.assertEqual(result.stdout.splitlines()[2:5], [
            "- [#203](https://github.com/o/r/pull/203) fix: quiet by [private] Bot",
            "- [#202](https://github.com/o/r/pull/202) feat: a tab moves by t",
            "- [#201](https://github.com/o/r/pull/201) fix: route [private]-gateway calls by t"])
        self.assertNotIn("warning", result.stderr)

    @_fork_case("ReleaseNotesTests")
    def test_prs_drops_commits_a_detect_only_checker_flags_and_reads_the_env(self):
        since = self.private_span()
        env = dict(os.environ, CMUX_RELEASE_PRIVATE_NAMES=self.private_names_file(redacts=False))
        out = subprocess.run([sys.executable, SCRIPT, "prs", "--head", self.head, "--since", since, "--repo", "o/r"],
                             cwd=self.repo, capture_output=True, text=True, check=True, env=env).stdout
        self.assertNotIn("zorblax", out.lower())
        # The flagged subject's commit is left out; a flagged author name is left off.
        self.assertEqual(out.splitlines()[2:], ["- [#203](https://github.com/o/r/pull/203) fix: quiet",
                                                "- [#202](https://github.com/o/r/pull/202) feat: a tab moves"
                                                " by t"])

    @_fork_case("ReleaseNotesTests")
    def test_prs_without_the_checker_file_warns_and_does_not_filter(self):
        since = self.private_span()
        env = {k: v for k, v in os.environ.items() if k != "CMUX_RELEASE_PRIVATE_NAMES"}
        result = subprocess.run([sys.executable, SCRIPT, "prs", "--head", self.head, "--since", since],
                                cwd=self.repo, capture_output=True, text=True, check=True, env=env)
        self.assertIn("zorblax-gateway", result.stdout)
        self.assertIn("not filtered for private names", result.stderr)

    @_fork_case("ReleaseNotesTests")
    def test_prs_caps_the_list_and_counts_the_rest(self):
        since = self.head
        for number in range(1, 6):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", f"fix: change {number} (#{number})")
        self.head = git(self.repo, "rev-parse", "HEAD")
        lines = run(self.repo, "prs", "--head", self.head, "--since", since, "--limit", "2").splitlines()
        self.assertEqual(lines[2:], ["- [#5](https://github.com/manaflow-ai/cmux/pull/5) fix: change 5 by t",
                                     "- [#4](https://github.com/manaflow-ai/cmux/pull/4) fix: change 4 by t",
                                     "- and 3 more"])

    @_fork_case("ReleaseNotesTests")
    def test_prs_counts_past_the_change_cap_and_escapes_mentions(self):
        # The release body names up to 300 PRs, a busy day's whole build (Leo 2026-11-26: "do we display
        # which prs go into which nightly"); 40 cut most of them.
        since = self.head
        for number in range(1, 306):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", f"fix: thanks @someone <x> {number} (#{number})")
        self.head = git(self.repo, "rev-parse", "HEAD")
        lines = run(self.repo, "prs", "--head", self.head, "--since", since).splitlines()
        self.assertEqual(lines[2], "- [#305](https://github.com/manaflow-ai/cmux/pull/305) fix: thanks &#64;someone &lt;x> 305 by t")
        self.assertEqual(lines[-1], "- and 5 more")

    @_fork_case("ReleaseNotesTests")
    def test_items_name_their_area_and_the_notes_name_their_span(self):
        # "What's in this build" groups the PRs by area, and `cmux nightly which` needs where a build starts.
        for path, subject in (("webviews/src/chat.ts", "Chat keeps its scroll (#701)"),
                              ("cmux-tui/crates/cmux-tui/src/main.rs", "Panes split evenly (#702)"),
                              ("Packages/macOS/CmuxNext/Sources/A.swift", "Sidebar rows stay put (#703)"),
                              ("cmux-next-ios/CmuxMobileKit/B.swift", "iPhone keyboard stays open (#704)"),
                              ("tests/test_x.py", "Cover the sidebar (#705)")):
            os.makedirs(os.path.join(self.repo, os.path.dirname(path)), exist_ok=True)
            with open(os.path.join(self.repo, path), "w") as f:
                f.write(subject)
            git(self.repo, "add", ".")
            git(self.repo, "commit", "-q", "-m", subject)
        since, self.head = self.head, git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="5")
        self.assertEqual(notes["since"], {"build": "", "head": since})
        self.assertEqual({i["pr"]: i.get("area") for i in notes["items"]},
                         {701: "Agent chat", 702: "Terminal and CLI", 703: "Mac app", 704: "iOS", 705: "Tooling"})

    @_fork_case("ReleaseNotesTests")
    def test_notes_keep_every_item_past_the_old_cap(self):
        since = self.head
        for number in range(1, 251):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", f"Change {number} (#{number})")
        self.head = git(self.repo, "rev-parse", "HEAD")
        self.assertEqual(len(self.build(since, build="6")["items"]), 250)

    @_fork_case("ReleaseNotesTests")
    def test_items_are_every_commit_with_area_url_and_merge_time(self):
        # Build 4572038238101 carried exactly MAX_CHANGES (200) items: the cap dropped PRs from the notes.
        since = self.head
        for number in range(1, 206):
            git(self.repo, "commit", "-q", "--allow-empty", "-m", f"fix: change {number} (#{number})")
        self.head = git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="7")
        self.assertEqual(len(notes["items"]), 205)
        self.assertEqual(len(notes["changes"]), 205)
        newest = notes["items"][0]
        self.assertEqual(newest["pr"], 205)
        self.assertEqual(newest["url"], "https://github.com/manaflow-ai/cmux/pull/205")
        self.assertRegex(newest["mergedAt"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")
        self.assertEqual(notes["since"], {"build": "", "head": since})
        self.assertRegex(notes["publishedAt"], r"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$")

    @_fork_case("ReleaseNotesTests")
    def test_a_build_without_a_start_keeps_the_cap_and_no_since(self):
        out = os.path.join(self.repo, "out")
        run(self.repo, "build", "--build", "3", "--short", "1.0.0-nightly.3", "--date", "2026-10-04",
            "--head", self.head, "--out", out)
        with open(os.path.join(out, "3.json")) as f:
            notes = json.load(f)
        self.assertNotIn("since", notes)

    @_fork_case("ReleaseNotesTests")
    def test_since_names_the_previous_build_from_the_index_and_published_at_passes_through(self):
        since = self.head
        git(self.repo, "commit", "-q", "--allow-empty", "-m", "feat: a tab moves (#102)")
        self.head = git(self.repo, "rev-parse", "HEAD")
        index = os.path.join(self.repo, "prev-index.json")
        with open(index, "w") as f:
            json.dump({"version": 1, "builds": [{"build": "41", "head": since}, {"build": "40", "head": "f" * 40}]}, f)
        out = os.path.join(self.repo, "out")
        run(self.repo, "build", "--build", "42", "--short", "1.0.0-nightly.42", "--date", "2026-10-04",
            "--head", self.head, "--since", since, "--out", out, "--previous-index", index,
            "--published-at", "2026-11-26T00:42:00Z", "--repo", "o/r")
        with open(os.path.join(out, "42.json")) as f:
            notes = json.load(f)
        self.assertEqual(notes["since"], {"build": "41", "head": since})
        self.assertEqual(notes["publishedAt"], "2026-11-26T00:42:00Z")
        self.assertEqual(notes["items"][0]["url"], "https://github.com/o/r/pull/102")

    @_fork_case("ReleaseNotesTests")
    def test_pr_index_keeps_each_prs_first_build(self):
        notes_path = os.path.join(self.repo, "n.json")
        previous = os.path.join(self.repo, "prev-pr-index.json")
        out = os.path.join(self.repo, "pr-index.json")
        with open(previous, "w") as f:
            json.dump({"version": 1, "prs": {"101": {"build": "40", "shortVersion": "1.0.0-nightly.40",
                                                     "publishedAt": "2026-11-25T00:00:00Z"}}}, f)
        with open(notes_path, "w") as f:
            json.dump({"build": "41", "shortVersion": "1.0.0-nightly.41", "publishedAt": "2026-11-26T00:00:00Z",
                       "items": [{"title": "a", "pr": 101}, {"title": "b", "pr": 102}, {"title": "c"}]}, f)
        run(self.repo, "pr-index", "--notes", notes_path, "--previous", previous, "--out", out)
        with open(out) as f:
            index = json.load(f)
        self.assertEqual(index, {"version": 1, "prs": {
            "101": {"build": "40", "shortVersion": "1.0.0-nightly.40", "publishedAt": "2026-11-25T00:00:00Z"},
            "102": {"build": "41", "shortVersion": "1.0.0-nightly.41", "publishedAt": "2026-11-26T00:00:00Z"}}})
        # No previous copy: the build's own PRs alone.
        run(self.repo, "pr-index", "--notes", notes_path, "--out", out)
        with open(out) as f:
            self.assertEqual(sorted(json.load(f)["prs"]), ["101", "102"])

    @_fork_case("ReleaseNotesTests")
    def test_prs_is_empty_for_an_empty_span(self):
        self.assertEqual(run(self.repo, "prs", "--head", self.head, "--since", self.head), "")

    @_fork_case("ReleaseNotesTests")
    def test_signatures_verify_and_tampering_fails(self):
        out = os.path.join(self.repo, "out")
        self.build(self.base)
        key = os.path.join(self.repo, "k.pem")
        subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", key], check=True, capture_output=True)
        der = subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout
        public = base64.b64encode(der[-32:]).decode()
        notes = os.path.join(out, "2.json")
        run(self.repo, "sign", "--key", key, notes)
        self.assertIn("verified", run(self.repo, "verify", "--public-key", public, notes))
        with open(notes, "a") as f:
            f.write(" ")
        result = subprocess.run([sys.executable, SCRIPT, "verify", "--public-key", public, notes], cwd=self.repo, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)

    @_fork_case("ReleaseNotesTests")
    def test_verify_rejects_non_canonical_base64_and_sign_envelope_roundtrip(self):
        out = os.path.join(self.repo, "out")
        self.build(self.base)
        key = os.path.join(self.repo, "k.pem")
        subprocess.run(["openssl", "genpkey", "-algorithm", "ed25519", "-out", key], check=True, capture_output=True)
        der = subprocess.run(["openssl", "pkey", "-in", key, "-pubout", "-outform", "DER"], check=True, capture_output=True).stdout
        public = base64.b64encode(der[-32:]).decode()
        notes = os.path.join(out, "2.json")
        run(self.repo, "sign", "--key", key, notes)
        sig_path = notes + ".sig"
        with open(sig_path, encoding="utf-8") as f:
            sig = f.read().strip()
        # Non-canonical base64 padding bits in detached signature must be refused.
        alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
        perturbed = sig[:85] + alphabet[alphabet.index(sig[85]) ^ 1] + sig[86:]
        with open(sig_path, "w", encoding="utf-8") as f:
            f.write(perturbed + "\n")
        bad = subprocess.run([sys.executable, SCRIPT, "verify", "--public-key", public, notes], cwd=self.repo, capture_output=True, text=True)
        self.assertNotEqual(bad.returncode, 0)

        # Hybrid envelope sign/verify roundtrip (including purpose and expiry checks).
        payload = os.path.join(out, "flags.payload.json")
        envelope = os.path.join(out, "flags.envelope.json")
        with open(payload, "w", encoding="utf-8") as f:
            json.dump({"schema": 1, "purpose": "cmux-feature-flags", "version": 1,
                       "expires_at": 4102444800, "default": {"DisabledFeatures": []}, "cohorts": {}}, f)
        run(self.repo, "sign-envelope", "--key", key, "--public-key", public, "--payload", payload, "--out", envelope)
        self.assertIn("verified", run(self.repo, "verify-envelope", "--public-key", public,
                                      "--purpose", "cmux-feature-flags", envelope))
        wrong = subprocess.run([sys.executable, SCRIPT, "verify-envelope", "--public-key", public,
                                "--purpose", "cmux-config-ring", envelope], cwd=self.repo, capture_output=True, text=True)
        self.assertNotEqual(wrong.returncode, 0)
        # Generated PQ partner keys file must match web-ota-pointer.py's {"id", "key", "required"} schema.
        import importlib.util
        rn_spec = importlib.util.spec_from_file_location("release_notes_pq_schema", SCRIPT)
        rn_mod = importlib.util.module_from_spec(rn_spec)
        rn_spec.loader.exec_module(rn_mod)
        ptr_path = os.path.join(os.path.dirname(SCRIPT), "web-ota-pointer.py")
        ptr_spec = importlib.util.spec_from_file_location("web_ota_ptr_pq_schema", ptr_path)
        ptr_mod = importlib.util.module_from_spec(ptr_spec)
        ptr_spec.loader.exec_module(ptr_mod)
        fake_pq = base64.b64encode(bytes([0x42]) * 2592).decode("ascii")
        keys_path = rn_mod._keys_file_for_content_key(out, public, pq_public_key=fake_pq, pq_required=True)
        partners = ptr_mod.load_partners(keys_path)
        self.assertEqual(len(partners), 1)
        [(pq_id, pq_raw, required)] = next(iter(partners.values()))
        self.assertEqual(len(pq_raw), 2592)
        self.assertTrue(required)
        self.assertEqual(len(pq_id), 16)

    def commits(self, *subjects):
        since = self.head
        for subject in subjects:
            git(self.repo, "commit", "-q", "--allow-empty", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")
        return since

    @_fork_case("ReleaseNotesTests")
    def test_user_facing_commits_give_a_whats_new_digest(self):
        # 2026-10-20: the digest summary lost its period, the validator wants whole sentences, so
        # every summary-built entry was dropped and the update card read "What's new in this build".
        since = self.commits("fix(sidebar): pinned avatars match row avatars in the compact rail",
                             "feat(next): click a background task to see everything it ran")
        notes = self.build(since, build="6")
        entries = (notes.get("whatsNew") or {}).get("entries", [])
        self.assertEqual([e["title"]["en"] for e in entries],
                         ["Click a background task to see everything it ran",
                          "Pinned avatars match row avatars in the compact rail"])
        for entry in entries:
            self.assertTrue(entry["summary"]["en"].endswith("."), entry)

    @_fork_case("ReleaseNotesTests")
    def test_agent_and_prompt_ids_never_reach_the_summary(self):
        since = self.commits("feat(next): nested groups up to 3 levels with one machine per tree (a283)",
                             "Hover card: move the card's scroll view by the wheel delta directly (u3320)")
        notes = self.build(since, build="7")
        titles = [line["title"] for line in notes["summary"]]
        self.assertTrue(titles, notes["summary"])
        for title in titles:
            self.assertNotRegex(title, r"\((?:a|u)\d+\)")

    def touch(self, subject, *paths):
        """A commit that changes `paths`, with `subject`."""
        for path in paths:
            full = os.path.join(self.repo, path)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "a") as f:
                f.write(subject + "\n")
        git(self.repo, "add", *paths)
        git(self.repo, "commit", "-q", "-m", subject)
        self.head = git(self.repo, "rev-parse", "HEAD")

    @_fork_case("ReleaseNotesTests")
    def test_release_tooling_never_reaches_the_summary(self):
        # Leo's update to nightly 4037632091801 (2026-10-26) read "Fixed: validate release headings
        # within their day": #25533 changed only the release-notes checker and its test.
        since = self.head
        self.touch("fix(changelog): validate release headings within their day (#25533)",
                   "webviews/src/pages/changelog/notesCheck.ts", "webviews/test/changelog-notes-check.test.ts")
        # Any subject: every file it touches is CI or tooling.
        self.touch("fix: headings of one day stay in order (#9001)",
                   "webviews/src/pages/changelog/notesCheck.ts", "webviews/test/changelog-notes-check.test.ts")
        self.touch("fix: feeds check twice as often (#9002)", ".github/workflows/next.yml", "scripts/ci/tests/feed.test.sh")
        self.touch("fix(sidebar): rows keep their order after a rename (#9003)",
                   "webviews/src/pages/sidebar/Rows.tsx", "webviews/test/sidebar-rows.test.ts")
        notes = self.build(since, build="10")
        self.assertEqual([line["title"] for line in notes["summary"]], ["Rows keep their order after a rename"])
        self.assertEqual([(i["pr"], i.get("internal", False)) for i in notes["items"]],
                         [(9003, False), (9002, True), (9001, True), (25533, True)])
        self.assertNotIn("internal", notes["items"][0])
        entries = (notes.get("whatsNew") or {}).get("entries", [])
        self.assertEqual([e["title"]["en"] for e in entries], ["Rows keep their order after a rename"])

    @_fork_case("ReleaseNotesTests")
    def test_odd_subjects_and_file_names_keep_their_own_paths(self):
        # A subject with separators in it, and file names with spaces, a newline and a tab: each
        # commit keeps its own files.
        since = self.head
        self.touch("fix: rows \x1e keep \x1f order (#9101)", "webviews/src/pages/sidebar/A B.tsx")
        self.touch("fix: tabs keep their names (#9102)", "scripts/ci/tests/odd\nname.py", "tests/odd\tname.py")
        # A file named like the next commit's hash cannot take that commit's files.
        self.touch("fix: panes keep their size (#9103)", "tests/" + self.head)
        notes = self.build(since, build="11")
        self.assertEqual([(i["pr"], i.get("internal", False)) for i in notes["items"]],
                         [(9103, True), (9102, True), (9101, False)])
        self.assertEqual(len(notes["changes"]), 3)

    @_fork_case("ReleaseNotesTests")
    def test_tooling_paths(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("release_notes_paths", SCRIPT)
        notes = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(notes)
        for paths in (["webviews/src/pages/changelog/notesCheck.ts", "webviews/test/changelog-notes-check.test.ts"],
                      [".github/workflows/ci.yml"], ["scripts/cmux-next/release-notes.py", "tests/test_x.py"],
                      ["docs/ci/runners.md", "AGENTS.md"], ["README.ja.md", "CONTRIBUTING.md", "PLAN.md"], ["scripts/cmux-next/perf-cron.py"],
                      ["scripts/install-git-hooks.sh"], ["scripts/cmux-next/guardrails.py"],
                      ["scripts/cmux-next/check-app-bundle.sh"], ["webviews/scripts/check-glass-never-opaque.ts"],
                      ["scripts/ci/tests/ensure-web-bundles.test.sh"], ["scripts/measure/split-spring.sh"],
                      ["Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/A.swift"],
                      ["release-notes/next/highlights/x.md"], ["webviews/src/pages/changelog/changelog.gallery.ts"]):
            self.assertTrue(notes.tooling_only(paths), paths)
        for paths in ([], ["webviews/src/pages/changelog/UpdateSurfaces.tsx", "webviews/test/updated-card-summary.test.tsx"],
                      ["Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/UpdateHighlights.swift"],
                      ["webviews/src/pages/changelog/Localizable.xcstrings"],
                      # #25001 fixed the agent pane by changing only the script that bundles it.
                      ["scripts/cmux-next/build-agent-pane-web.sh"], ["scripts/build-sign-upload.sh"],
                      # The Embed CEF phase builds the browser from these; CI builds and stages what ships with these.
                      ["scripts/cmux-next/fetch-ublock.sh"], ["scripts/cmux-next/merge-cef-universal.sh"],
                      ["scripts/cmux-next/cef-manifest.json"], ["scripts/ci/cmux-remote-browser-host-build.sh"],
                      ["scripts/ci/ensure-web-bundles.sh"], ["scripts/ci/macos-cross.sh"],
                      ["scripts/ci/stage-agent-detector.sh"], ["scripts/whats-new/sync-app-bundle.py"],
                      # The app bundles it: About opens Third-Party Licenses.
                      ["THIRD_PARTY_LICENSES.md"], ["CHANGELOG.md"]):
            self.assertFalse(notes.tooling_only(paths), paths)

    @_fork_case("ReleaseNotesTests")
    def test_a_move_counts_at_both_ends(self):
        # A shipping file moved into tests/ is not a tooling-only commit.
        self.touch("feat: tab rows (#9201)", "webviews/src/pages/sidebar/Rows.tsx")
        since = self.head
        os.makedirs(os.path.join(self.repo, "tests"), exist_ok=True)
        git(self.repo, "mv", "webviews/src/pages/sidebar/Rows.tsx", "tests/Rows.tsx")
        git(self.repo, "commit", "-q", "-m", "fix: rows move (#9202)")
        self.head = git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="12")
        self.assertEqual([(i["pr"], i.get("internal", False)) for i in notes["items"]], [(9202, False)])

    def check(self, notes_path):
        summary = os.path.join(self.repo, "step-summary.md")
        result = subprocess.run([sys.executable, SCRIPT, "check", "--notes", notes_path], cwd=self.repo,
                                capture_output=True, text=True, env={**os.environ, "GITHUB_STEP_SUMMARY": summary})
        result.summary = ""
        if os.path.exists(summary):
            with open(summary) as f:
                result.summary = f.read()
        return result

    @_fork_case("ReleaseNotesTests")
    def test_check_publishes_a_build_with_no_entries_with_the_generic_one_and_a_warning(self):
        since = self.commits("ci: tick the nightly", "test(next): a red test")
        self.build(since, build="8")
        result = self.check(os.path.join(self.repo, "out", "8.json"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        link = f"https://github.com/manaflow-ai/cmux/compare/{since}...{self.head}"
        self.assertIn("::warning title=Generic What's New entry::", result.stdout)
        self.assertIn(link, result.stdout)
        self.assertIn("### Generic What's New entry", result.summary)
        self.assertIn(link, result.summary)

    @_fork_case("ReleaseNotesTests")
    def test_check_still_fails_when_every_highlight_is_malformed(self):
        # A highlight with neither a try-it action nor a docs link fails validation and is dropped;
        # with no summary line to stand in, the build keeps no digest and the gate fails as before.
        since = self.head
        with open(os.path.join(self.repo, "release-notes/next/highlights/faster-tabs.md"), "w") as f:
            f.write("title: Faster tabs\n\nTabs open faster.\n")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-q", "-m", "docs: the faster tabs highlight")
        self.head = git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="14")
        self.assertNotIn("whatsNew", notes)
        result = self.check(os.path.join(self.repo, "out", "14.json"))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("no What's New entries", result.stderr)
        self.assertNotIn("::warning", result.stdout)

    @_fork_case("ReleaseNotesTests")
    def test_check_fails_a_malformed_digest(self):
        since = self.commits("ci: tick the nightly")
        notes = self.build(since, build="15")
        notes["whatsNew"]["entries"][0]["docs"] = "http://cmux.com/not-https"
        path = os.path.join(self.repo, "out", "15.json")
        with open(path, "w") as f:
            json.dump(notes, f)
        result = self.check(path)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("docs must be an https URL", result.stderr)

    @_fork_case("ReleaseNotesTests")
    def test_a_highlight_sharing_the_generic_id_is_not_taken_for_it(self):
        # Review of #25987: a real highlight named fixes-and-improvements.md gets the generic
        # entry's id; check treats it as a normal entry (no warning), even with tryIt and no docs.
        since = self.head
        with open(os.path.join(self.repo, "release-notes/next/highlights/fixes-and-improvements.md"), "w") as f:
            f.write("title: Fixes and improvements\naction: palette.checkForUpdates | Try it\n\nTabs open faster.\n")
        git(self.repo, "add", ".")
        git(self.repo, "commit", "-q", "-m", "docs: a highlight")
        self.head = git(self.repo, "rev-parse", "HEAD")
        notes = self.build(since, build="16")
        [entry] = notes["whatsNew"]["entries"]
        self.assertEqual((entry["id"], entry.get("docs")), ("fixes-and-improvements", None))
        result = self.check(os.path.join(self.repo, "out", "16.json"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("ok: 1 What's New entries: Fixes and improvements", result.stdout)
        self.assertNotIn("::warning", result.stdout)
        self.assertEqual(result.summary, "")

    @_fork_case("ReleaseNotesTests")
    def test_check_passes_a_build_with_entries(self):
        since = self.commits("feat(next): click a background task to see everything it ran")
        notes = self.build(since, build="9")
        self.assertNotIn("fixes-and-improvements", [e["id"] for e in notes["whatsNew"]["entries"]])
        result = self.check(os.path.join(self.repo, "out", "9.json"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("ok: 1 What's New entries: Click a background task to see everything it ran", result.stdout)
        self.assertNotIn("::warning", result.stdout)
        self.assertEqual(result.summary, "")



class ReleaseNotesFetchSpanTests(unittest.TestCase):

    @classmethod
    def setUpClass(cls):
        if cls is ReleaseNotesFetchSpanTests:
            _ensure_fork_pool()

    def run(self, result=None):
        replayed = _replay_fork_result(self, result)
        if replayed is not None:
            return replayed
        return super().run(result)

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.source = os.path.join(self.tmp.name, "source")
        git_fixture_env.init_repo(self.source, "-b", "main")
        git(self.source, "config", "user.email", "t@example.com")
        git(self.source, "config", "user.name", "t")
        self.commits = [self.commit("base")]
        for i in range(4):
            self.commits.append(self.commit("main " + str(i)))
        self.clone = os.path.join(self.tmp.name, "clone")

    def commit(self, message):
        git(self.source, "commit", "-q", "--allow-empty", "-m", message)
        return git(self.source, "rev-parse", "HEAD")

    def fetch(self, head, since=None):
        script = os.path.join(os.path.dirname(SCRIPT), "fetch-release-notes-span.sh")
        args = ["bash", script, "origin", head, "nightly-next"]
        if since is not None:
            args.append(since)
        env = git_fixture_env.fixture_env({
            **os.environ, "CMUX_NOTES_GIT_MIRRORS": "",
            "ORIGIN_NET_TRIES": "1", "RELEASE_NOTES_FETCH_DEPTH": "10",
        })
        result = subprocess.run(args, cwd=self.clone, env=env,
                                text=True, capture_output=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    @_fork_case("ReleaseNotesFetchSpanTests")
    def test_full_local_span_needs_no_remote(self):
        git_fixture_env.clone_repo(self.source, self.clone)
        git(self.clone, "remote", "set-url", "origin", os.path.join(self.tmp.name, "absent"))
        result = self.fetch(self.commits[-1], self.commits[0])
        self.assertIn("span already complete locally", result.stderr)

    @_fork_case("ReleaseNotesFetchSpanTests")
    def test_prefetched_shallow_span_needs_no_second_fetch(self):
        git_fixture_env.clone_repo("file://" + self.source, self.clone, "--depth=3")
        self.assertEqual(git(self.clone, "rev-parse", "--is-shallow-repository"), "true")
        git(self.clone, "remote", "set-url", "origin", os.path.join(self.tmp.name, "absent"))
        result = self.fetch(self.commits[-1], self.commits[-3])
        self.assertIn("span already complete locally", result.stderr)
        self.assertEqual(git(self.clone, "rev-list", "--count",
                             self.commits[-3] + ".." + self.commits[-1]), "2")
        self.assertEqual(git(self.clone, "rev-parse", "--is-shallow-repository"), "true")

    @_fork_case("ReleaseNotesFetchSpanTests")
    def test_missing_since_uses_existing_fetch(self):
        git_fixture_env.clone_repo("file://" + self.source, self.clone, "--depth=2")
        result = self.fetch(self.commits[-1], self.commits[0])
        self.assertNotIn("span already complete locally", result.stderr)
        self.assertEqual(git(self.clone, "rev-list", "--count",
                             self.commits[0] + ".." + self.commits[-1]), "4")

    @_fork_case("ReleaseNotesFetchSpanTests")
    def test_shared_merge_base_with_cut_side_branch_still_fetches(self):
        since = self.commits[-2]
        git(self.source, "checkout", "-q", "-b", "side", since)
        for i in range(5):
            self.commit("side " + str(i))
        git(self.source, "checkout", "-q", "main")
        git(self.source, "merge", "--no-ff", "-q", "side", "-m", "merge side")
        head = git(self.source, "rev-parse", "HEAD")
        expected = git(self.source, "rev-list", "--count", since + ".." + head)
        git_fixture_env.clone_repo("file://" + self.source, self.clone, "--depth=3")
        self.assertEqual(git(self.clone, "merge-base", since, head), since)
        self.assertNotEqual(git(self.clone, "rev-list", "--count", since + ".." + head), expected)
        result = self.fetch(head, since)
        self.assertNotIn("span already complete locally", result.stderr)
        self.assertEqual(git(self.clone, "rev-list", "--count", since + ".." + head), expected)

    @_fork_case("ReleaseNotesFetchSpanTests")
    def test_mutable_tag_still_reads_remote(self):
        git(self.source, "tag", "nightly-next", self.commits[0])
        git_fixture_env.clone_repo(self.source, self.clone)
        git(self.source, "tag", "-f", "nightly-next", self.commits[-2])
        result = self.fetch(self.commits[-1])
        self.assertNotIn("span already complete locally", result.stderr)
        self.assertEqual(git(self.clone, "rev-parse", "refs/tags/nightly-next"), self.commits[-2])


_FORK_CLASSES.update({"ReleaseNotesTests": ReleaseNotesTests, "ReleaseNotesFetchSpanTests": ReleaseNotesFetchSpanTests})


if __name__ == "__main__":
    unittest.main()
