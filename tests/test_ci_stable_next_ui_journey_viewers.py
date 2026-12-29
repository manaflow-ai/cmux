#!/usr/bin/env python3
"""The stable UI journey's viewer steps fail on a blank viewer (scripts/ci/stable_next_ui_journey.py).

Lawrence, 2026-12-02, on 1.0.0-nightly.4680110030101: a Markdown file tab and the diff viewer showed only
their address bar. The journey now opens a Markdown file and a diff on the real signed app and reads each
viewer page's DOM node count (renderers.profile); a page that only draws its frame stays under the bound.
The code and text editor page is read the same way; the image and PDF tabs (WebKit) by their document
(browser.page.eval). This checks each step's verdict offline against fake socket replies: a blank page fails, a
rendered one passes, hidden or other pages never count, and the fixtures hold the content the bounds assume.
"""
from __future__ import annotations

import importlib.util
import json
import os
import struct
import zlib
import shutil
import subprocess
import sys
import tempfile
import types
import unittest
import unittest.mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import stable_next_ui_journey as ui  # noqa: E402
import multiprocessing
import threading
import time


class FakeJourney(ui.Journey):
    """A journey whose socket answers from PAGES (renderers.list) and NODES (renderers.profile by browser)."""

    def __init__(self, pages, nodes, env=None):
        super().__init__(process=None, socket_path=Path("/nonexistent"), env=env or {}, app=Path("/nonexistent.app"),
                         out=None, report={})
        self.pages, self.nodes, self.calls = pages, nodes, []

    def call(self, method, params=None, timeout=30.0):
        self.calls.append((method, params))
        if method == "renderers.list":
            return {"pages": self.pages}
        if method == "renderers.profile":
            browser = (params or {}).get("browser")
            if browser not in self.nodes:
                return {"error": f"no live page {browser}"}
            return {"browser": browser, "metrics": {"Nodes": self.nodes[browser]}}
        return {"error": f"unexpected {method}"}


def page(browser, host, hidden=False):
    return {"browser": browser, "url": f"cmux-page://{host}/", "hidden": hidden, "renderer_clients": []}


def _install_virtual_clock(case: unittest.TestCase) -> None:
    """Advance ui.time's sleep/monotonic deterministically without touching the shared time module."""
    now = [0.0]
    own_time = types.SimpleNamespace(**{k: getattr(ui.time, k) for k in dir(ui.time) if not k.startswith("_")})
    own_time.monotonic = lambda: now[0]
    own_time.sleep = lambda seconds: now.__setitem__(0, now[0] + max(0.0, float(seconds)))
    patcher = unittest.mock.patch.object(ui, "time", own_time)
    patcher.start()
    case.addCleanup(patcher.stop)


class ViewerStepTests(unittest.TestCase):
    def setUp(self):
        self._timeout = ui.VIEWER_TIMEOUT
        ui.VIEWER_TIMEOUT = 0.2
        _install_virtual_clock(self)

    def tearDown(self):
        ui.VIEWER_TIMEOUT = self._timeout

    def verdict(self, journey, name="markdown", host="cmux.markdown", opened={"ran": True}, minimum=ui.MARKDOWN_MIN_NODES):
        journey.viewer_step(name, host, opened, minimum)
        return journey.steps[-1]

    def test_blank_markdown_page_fails(self):
        # 72 nodes: what the nightly's markdown page held for a short document, far over an empty <main>.
        step = self.verdict(FakeJourney([page(3, "cmux.markdown")], {3: 72}))
        self.assertFalse(step["ok"])
        self.assertEqual(step["detail"]["page"]["nodes"], 72)

    def test_rendered_markdown_page_passes(self):
        step = self.verdict(FakeJourney([page(3, "cmux.markdown")], {3: ui.MARKDOWN_MIN_NODES + 50}))
        self.assertTrue(step["ok"], step)

    def test_no_viewer_page_fails(self):
        step = self.verdict(FakeJourney([page(1, "cmux.agent")], {1: 5000}))
        self.assertFalse(step["ok"])
        self.assertIsNone(step["detail"]["page"])

    def test_hidden_page_never_counts(self):
        # An earlier markdown page, hidden behind the new one, must not stand in for a blank shown page.
        journey = FakeJourney([page(2, "cmux.markdown", hidden=True), page(5, "cmux.markdown")], {2: 9000, 5: 10})
        self.assertFalse(self.verdict(journey)["ok"])

    def test_newest_shown_page_is_read(self):
        journey = FakeJourney([page(4, "cmux.diff"), page(9, "cmux.diff")], {4: 9000, 9: 30})
        step = self.verdict(journey, "diff", "cmux.diff", minimum=ui.DIFF_MIN_NODES)
        self.assertFalse(step["ok"])
        self.assertEqual(step["detail"]["page"]["browser"], 9)

    def test_profiler_off_fails(self):
        journey = FakeJourney([page(3, "cmux.markdown")], {})
        step = self.verdict(journey)
        self.assertFalse(step["ok"])
        self.assertIn("no live page", step["detail"]["page"]["error"])

    def test_failed_open_fails_without_reading(self):
        journey = FakeJourney([page(3, "cmux.markdown")], {3: 9000})
        step = self.verdict(journey, opened={"error": "no such file"})
        self.assertFalse(step["ok"])
        self.assertNotIn("renderers.profile", [method for method, _ in journey.calls])
        self.assertIn("pages", step["detail"])  # the failure lists what was there instead

    def test_launch_turns_the_profiler_on_without_writing_defaults(self):
        self.assertEqual(ui.PROFILER_ARGS, ["-CMUXPageProfiler", "YES"])
        source = (ROOT / "scripts" / "ci" / "stable_next_ui_journey.py").read_text(encoding="utf-8")
        self.assertIn("smoke.LAUNCH_ARGS = PROFILER_ARGS", source)
        self.assertIn("*LAUNCH_ARGS", (ROOT / "scripts" / "ci" / "fresh_home_launch_smoke.py").read_text(encoding="utf-8"))


class FakeFileJourney(ui.Journey):
    """A journey with one shown pane: file.open makes tab_new, whose document is DOCUMENT (None: no answer)."""

    def __init__(self, document, opened=None):
        super().__init__(process=None, socket_path=Path("/nonexistent"), env={}, app=Path("/nonexistent.app"),
                         out=None, report={})
        self.document, self.calls = document, []
        self.opened = opened if opened is not None else {"ran": True, "created": ["tab_new"]}

    def call(self, method, params=None, timeout=30.0):
        self.calls.append((method, params))
        if method == "snapshot.get":
            pane = {"id": "pane_1", "selected_tab": "tab_new", "tabs": [{"id": "tab_new", "kind": "browser"}]}
            return {"topology": {"windows": [{"workspace": "ws_1", "visible": True}],
                                 "workspaces": [{"id": "ws_1", "screens": [{"panes": [pane]}]}]}}
        if method == "action.run":
            return self.opened
        if method == "browser.page.eval":
            assert params["tab"] == "tab_new", params
            return {"value": None if self.document is None else json.dumps(self.document)}
        return {"error": f"unexpected {method}"}


IMAGE = {"type": "image/png", "images": [[True, *ui.IMAGE_SIZE]], "embeds": 0}
PDF = {"type": "application/pdf", "images": [], "embeds": 1}


class FileTabStepTests(unittest.TestCase):
    """image and pdf: the WebKit tab's document, read as measured on lead-mac-2 (1.0.0-nightly.4680110030101)."""

    def setUp(self):
        self._timeout = ui.VIEWER_TIMEOUT
        ui.VIEWER_TIMEOUT = 0.2
        _install_virtual_clock(self)

    def tearDown(self):
        ui.VIEWER_TIMEOUT = self._timeout

    def verdict(self, journey, name, check):
        journey.file_tab_step(name, Path(f"/tmp/stable-journey.{name}"), check)
        return journey.steps[-1]

    def test_decoded_image_passes(self):
        self.assertTrue(self.verdict(FakeFileJourney(IMAGE), "image", ui.image_shown)["ok"])

    def test_image_tab_without_its_image_fails(self):
        for document in ({**IMAGE, "images": []}, {**IMAGE, "images": [[False, 0, 0]]}, {**IMAGE, "type": "text/html"}, None):
            step = self.verdict(FakeFileJourney(document), "image", ui.image_shown)
            self.assertFalse(step["ok"], document)
            self.assertIn("selected", step["detail"])

    def test_pdf_viewer_passes(self):
        self.assertTrue(self.verdict(FakeFileJourney(PDF), "pdf", ui.pdf_shown)["ok"])

    def test_pdf_tab_without_the_viewer_fails(self):
        for document in ({**PDF, "embeds": 0}, {**PDF, "type": "text/plain"}, None):
            self.assertFalse(self.verdict(FakeFileJourney(document), "pdf", ui.pdf_shown)["ok"], document)

    def test_failed_open_fails_without_reading(self):
        journey = FakeFileJourney(PDF, opened={"error": "not a file cmux can open"})
        self.assertFalse(self.verdict(journey, "pdf", ui.pdf_shown)["ok"])
        self.assertNotIn("browser.page.eval", [method for method, _ in journey.calls])

    def test_editor_steps_use_the_editor_page(self):
        source = (ROOT / "scripts" / "ci" / "stable_next_ui_journey.py").read_text(encoding="utf-8")
        for step in ('"code", "cmux.editor"', '"text", "cmux.editor"', 'file_tab_step("image"', 'file_tab_step("pdf"'):
            self.assertIn(step, source)

    def test_blank_editor_page_fails(self):
        # 90 nodes: the most an editor page held with its script removed (its frame only).
        journey = FakeJourney([page(6, "cmux.editor")], {6: 90})
        journey.viewer_step("code", "cmux.editor", {"ran": True}, ui.EDITOR_MIN_NODES)
        self.assertFalse(journey.steps[-1]["ok"])
        journey = FakeJourney([page(6, "cmux.editor")], {6: 825})
        journey.viewer_step("code", "cmux.editor", {"ran": True}, ui.EDITOR_MIN_NODES)
        self.assertTrue(journey.steps[-1]["ok"])


class CliOpenJourney(FakeFileJourney):
    """file.open through the CLI: CLI_REPLY is its (status, text); OPENED the tab title it shows afterwards."""

    def __init__(self, reply, shows):
        super().__init__(None)
        self.reply, self.shows, self.argv = reply, shows, []

    def cmux(self, *argv, timeout=60.0):
        self.argv.append(argv)
        return self.reply

    def call(self, method, params=None, timeout=30.0):
        if method == "snapshot.get" and self.shows:
            pane = {"id": "pane_1", "selected_tab": "tab_md", "tabs": [{"id": "tab_md", "kind": "page", "title": self.shows}]}
            return {"topology": {"windows": [{"workspace": "ws_1", "visible": True}],
                                 "workspaces": [{"id": "ws_1", "screens": [{"panes": [pane]}]}]}}
        return super().call(method, params, timeout)


class CliOpenStepTests(unittest.TestCase):
    """cli_open: the CLI's "opened" is not enough; the file's tab must show in this app, selected (2026-12-02: it opened
    in another copy of the build, whose socket the CLI found by default; then, without focus, as an unselected tab)."""

    def setUp(self):
        self._timeout = ui.VIEWER_TIMEOUT
        ui.VIEWER_TIMEOUT = 0.2
        _install_virtual_clock(self)

    def tearDown(self):
        ui.VIEWER_TIMEOUT = self._timeout

    def test_opened_reply_without_the_tab_fails(self):
        journey = CliOpenJourney((0, "opened [...]\nplacement focused_pane"), shows=None)
        journey.cli_open_step(Path("/tmp/stable-journey-cli.md"))
        self.assertFalse(journey.steps[-1]["ok"])

    def test_tab_shown_passes_and_the_cli_names_this_apps_socket(self):
        journey = CliOpenJourney((0, "opened"), shows="stable-journey-cli.md")
        journey.cli_open_step(Path("/tmp/stable-journey-cli.md"))
        self.assertTrue(journey.steps[-1]["ok"], journey.steps[-1])
        self.assertEqual(journey.argv[-1][:5], ("--app-socket", "/nonexistent", "open", "--focus", "true"))

    def test_markdown_tab_titled_by_its_heading_passes(self):
        # cmux NEXT Stable runs 48487634276 and 48504241149 (2026-12-10): the CLI opened the file and its tab was
        # selected, titled "cmux open", the document's first heading, not its file name; the step failed on the name.
        with tempfile.TemporaryDirectory() as root:
            doc = Path(root) / "stable-journey-cli.md"
            doc.write_text("# cmux open\n\nOpened with the bundled CLI.\n", encoding="utf-8")
            journey = CliOpenJourney((0, "opened"), shows="cmux open")
            journey.cli_open_step(doc)
            self.assertTrue(journey.steps[-1]["ok"], journey.steps[-1])

    def test_another_markdown_tab_selected_fails(self):
        # The journey's earlier markdown tab (heading "cmux stable journey") must not stand in for the CLI's file.
        with tempfile.TemporaryDirectory() as root:
            doc = Path(root) / "stable-journey-cli.md"
            doc.write_text("# cmux open\n\nOpened with the bundled CLI.\n", encoding="utf-8")
            journey = CliOpenJourney((0, "opened"), shows="cmux stable journey")
            journey.cli_open_step(doc)
            self.assertFalse(journey.steps[-1]["ok"])

    def test_cli_error_fails(self):
        journey = CliOpenJourney((3, "no cmux app is running"), shows="stable-journey-cli.md")
        journey.cli_open_step(Path("/tmp/stable-journey-cli.md"))
        self.assertFalse(journey.steps[-1]["ok"])


def png_size_and_pixels(data: bytes) -> tuple[int, int, int]:
    """Checks every chunk's CRC; returns the IHDR size and the decoded pixel byte count."""
    assert data[:8] == b"\x89PNG\r\n\x1a\n"
    at, size, idat = 8, None, b""
    while at < len(data):
        (length,) = struct.unpack(">I", data[at:at + 4])
        kind, body = data[at + 4:at + 8], data[at + 8:at + 8 + length]
        (crc,) = struct.unpack(">I", data[at + 8 + length:at + 12 + length])
        assert crc == zlib.crc32(kind + body) & 0xFFFFFFFF, kind
        if kind == b"IHDR":
            size = struct.unpack(">II", body[:8])
        elif kind == b"IDAT":
            idat += body
        at += 12 + length
    return size[0], size[1], len(zlib.decompress(idat))


class FileFixtureTests(unittest.TestCase):
    def test_file_fixtures_hold_what_the_steps_check(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = FakeJourney([], {}, env={"TMPDIR": tmp, "HOME": tmp}).file_fixtures()
            self.assertEqual(sorted(files), ["code", "image", "pdf", "text"])
            self.assertEqual(files["code"].suffix, ".py")
            self.assertEqual(files["code"].read_text(encoding="utf-8").count("def f"), ui.CODE_FUNCTIONS)
            self.assertEqual(len(files["text"].read_text(encoding="utf-8").splitlines()), ui.TEXT_LINES)
            width, height, pixels = png_size_and_pixels(files["image"].read_bytes())
            self.assertEqual((width, height), ui.IMAGE_SIZE)
            self.assertEqual(pixels, height * (1 + width * 3))
            data = files["pdf"].read_bytes()
            self.assertTrue(data.startswith(b"%PDF-1.4") and data.rstrip().endswith(b"%%EOF"))
            # Every cross-reference offset points at its object, so a strict reader opens it without repair.
            start = int(data.rsplit(b"startxref\n", 1)[1].split(b"\n", 1)[0])
            rows = data[start:].split(b"\n")[3:8]
            for number, row in enumerate(rows, 1):
                self.assertTrue(data[int(row[:10]):].startswith(f"{number} 0 obj".encode()), row)


@unittest.skipIf(shutil.which("git") is None, "needs git")
class FixtureTests(unittest.TestCase):
    def test_fixtures_hold_the_content_the_bounds_assume(self):
        with tempfile.TemporaryDirectory() as tmp:
            env = {**os.environ, "TMPDIR": tmp, "HOME": tmp,
                   "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
            doc, repo = FakeJourney([], {}, env=env).viewer_fixtures()
            items = [line for line in doc.read_text(encoding="utf-8").splitlines() if line.startswith("- item ")]
            self.assertEqual(len(items), ui.MARKDOWN_ITEMS)
            self.assertGreaterEqual(ui.MARKDOWN_MIN_NODES, ui.MARKDOWN_ITEMS)
            diff = subprocess.run(["git", "-C", str(repo), "-c", "core.hooksPath=/dev/null", "diff", "--numstat"],
                                  capture_output=True, text=True, env=env, timeout=30, check=True).stdout.split()
            self.assertEqual(diff[:3], [str(ui.DIFF_LINES), str(ui.DIFF_LINES), "a.txt"])


class CaptureGateTests(unittest.TestCase):
    """The journey's screenshots and session recording are evidence only, and `screencapture` from a CI job is charged
    to the runner's bash: on a screen nobody watches macOS leaves '"bash" is requesting to bypass the system private
    window picker' up for days. The journey takes neither when the smoke's capture gate refuses (an unattended Mac
    without the MDM bypass), and both as before when it allows. screencapture is a stub that records each run."""

    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(prefix="journey-capture-"))
        self.addCleanup(shutil.rmtree, self.dir, True)
        (self.dir / "bin").mkdir()
        self.ran = self.dir / "ran"
        stub = self.dir / "bin" / "screencapture"
        stub.write_text(f"#!/bin/sh\necho \"$@\" >>{self.ran}\n")
        stub.chmod(0o755)
        self.path = {"PATH": f"{self.dir / 'bin'}:/usr/bin:/bin"}

    def journey(self, refusal):
        journey = ui.Journey(process=None, socket_path=Path("/nonexistent"), env={}, app=Path("/nonexistent.app"),
                             out=self.dir, report={})
        journey.refusal = refusal
        return journey

    def runs(self) -> list[str]:
        return self.ran.read_text().splitlines() if self.ran.exists() else []

    def test_a_refused_run_takes_no_shot_and_no_recording(self):
        asked = []
        journey = self.journey(lambda: asked.append(1) or "unattended Mac without the MDM bypass")
        with unittest.mock.patch.dict(os.environ, self.path):
            journey.start_recording()
            journey.step("terminal", True)
            journey.step("echo", True)
            journey.stop_recording()
        self.assertIsNone(journey.recorder)
        self.assertEqual(self.runs(), [], "screencapture ran on a screen nobody watches")
        self.assertEqual(asked, [1], "the gate is read once")

    def test_an_allowed_run_shoots_and_records(self):
        journey = self.journey(lambda: None)
        with unittest.mock.patch.dict(os.environ, self.path):
            journey.start_recording()
            journey.recorder.wait(timeout=10)
            journey.step("terminal", True)
        runs = self.runs()
        self.assertEqual(len(runs), 2, runs)
        self.assertTrue(any("-v" in r.split() for r in runs), runs)

    def test_the_default_gate_is_the_smokes(self):
        journey = ui.Journey(process=None, socket_path=Path("/x"), env={}, app=Path("/x.app"), out=None, report={})
        self.assertIs(journey.refusal, ui.smoke.screenshot_refusal)



def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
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
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_CI_STABLE_NEXT_UI_JOURNEY_VIEWERS_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
