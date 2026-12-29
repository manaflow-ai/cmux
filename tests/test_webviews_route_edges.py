#!/usr/bin/env python3
"""webviews_affected.py's route edges (gallery stage tests) on a fixture tree: when they map a test, and that a stale
pin or a module the graph cannot follow never turns them off silently (route_status, the pick's step summary)."""
from __future__ import annotations

import hashlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import webviews_affected as wa  # noqa: E402
import webviews_pr_shards as wps  # noqa: E402
import multiprocessing
import os
import threading
import time

FILES = {
    "webviews/vite.config.gallery-dev.ts": 'export default { root: "src/gallery" };\n',
    "webviews/src/gallery/frame/main.ts": 'import { render } from "../registry";\nrender();\n',
    "webviews/src/gallery/registry.ts": "export function render(): void {}\n",
    "webviews/src/cards/card.tsx": "export const Card = () => null;\n",
    "webviews/src/cards/card.gallery.tsx": 'import { Card } from "./card";\nexport default [{\n  id: "card-basic",\n  render: Card,\n}];\n',
    "webviews/src/cards/other.gallery.tsx": 'export default [{\n  id: "other-card",\n}];\n',
    "webviews/test/support/galleryFrame.ts": 'export function galleryFrame(id: string): string {\n  return "/frame?entry=" + id;\n}\n',
    "webviews/test/card-stage.test.ts": (
        'import { chromium } from "playwright";\nimport { galleryFrame } from "./support/galleryFrame";\n'
        'const browser = await chromium.launch();\nconst page = await browser.newPage();\n'
        'await page.goto(galleryFrame("card-basic"));\n'),
    "webviews/test/plain.test.ts": 'import { Card } from "../src/cards/card";\nCard();\n',
}
# The harness the fixture pins: galleryFrame.ts alone (every module the stage test and the roots import that the
# graph cannot follow must be here; the fixture has none).
PINNED = ("webviews/test/support/galleryFrame.ts",)


def sha(text: str) -> str:
    return hashlib.sha256(text.encode()).hexdigest()


class Fixture:
    def __init__(self, files: dict[str, str]):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        for rel, text in files.items():
            (self.root / rel).parent.mkdir(parents=True, exist_ok=True)
            (self.root / rel).write_text(text)
        git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(self.root)], check=True, env=git_env)
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(self.root), "add", "-A"], check=True, env=git_env)

    def close(self) -> None:
        self.tmp.cleanup()


class RouteEdgesTests(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def selector(self, files: dict[str, str], pins: dict[str, str] | None = None) -> wa.Selector:
        fx = Fixture(files)
        self.addCleanup(fx.close)
        pins = pins if pins is not None else {f: sha(files[f]) for f in PINNED}
        with mock.patch.object(wa, "GALLERY_HARNESS", pins), mock.patch.object(wa, "GALLERY_EDGES", True):
            return wa.Selector(fx.root)

    def test_reviewed_pins_map_the_stage_test_to_its_entry(self) -> None:
        sel = self.selector(FILES)
        self.assertEqual(sel.gallery, {"webviews/test/card-stage.test.ts": {"webviews/src/cards/card.gallery.tsx"}})
        self.assertNotIn("webviews/test/card-stage.test.ts", sel.always)
        self.assertEqual(sel.route_status(), "on: 1 browser tests mapped to the pages they load")
        # The entry's import is one hop from the stage test: the pick's touched() selects it for the entry file.
        self.assertIn("webviews/test/card-stage.test.ts", sel.graph.importers["webviews/src/cards/card.gallery.tsx"])

    def test_a_stale_pin_is_named(self) -> None:
        sel = self.selector(FILES, pins={PINNED[0]: "0" * 64})
        self.assertEqual(sel.gallery, {})
        self.assertIn("webviews/test/card-stage.test.ts", sel.always)
        status = sel.route_status()
        self.assertTrue(status.startswith("off (0 browser tests mapped"), status)
        self.assertIn("1 stale GALLERY_HARNESS pins they reach", status)
        self.assertIn("test/support/galleryFrame.ts (1)", status)

    def test_a_missing_pinned_file_is_stale(self) -> None:
        sel = self.selector(FILES, pins={**{f: sha(FILES[f]) for f in PINNED}, "webviews/gone.ts": "0" * 64})
        # No test reaches it: nothing turns off, and the status still names it.
        self.assertEqual(set(sel.gallery), {"webviews/test/card-stage.test.ts"})
        self.assertIn("pins no mapped test reaches (renew or drop them): gone.ts", sel.route_status())
        self.assertTrue(sel.route_status().startswith("on: 1 "))

    def test_an_unfollowed_module_in_the_roots_is_named(self) -> None:
        files = {**FILES,
                 "webviews/src/gallery/registry.ts": 'import { watch } from "./watcher";\nexport function render(): void { watch(); }\n',
                 "webviews/src/gallery/watcher.ts": 'export function watch(): void { Bun.spawn(["true"]); }\n'}
        sel = self.selector(files)
        self.assertEqual(sel.gallery, {})
        status = sel.route_status()
        self.assertIn("1 modules the import graph cannot follow", status)
        self.assertIn("src/gallery/watcher.ts", status)

    def test_turned_off_by_variable(self) -> None:
        fx = Fixture(FILES)
        self.addCleanup(fx.close)
        with mock.patch.object(wa, "GALLERY_EDGES", False):
            sel = wa.Selector(fx.root)
        self.assertIn("CI_WEBVIEWS_GALLERY_EDGES=0", sel.route_status())


# Two stage tests; the second also imports a reviewed helper of its own (it spawns: untracked, pinned).
TWO = {
    **FILES,
    "webviews/test/support/lanePick.ts": 'export function lane(): void { Bun.spawn(["true"]); }\n',
    "webviews/test/other-stage.test.ts": (
        'import { chromium } from "playwright";\nimport { galleryFrame } from "./support/galleryFrame";\n'
        'import { lane } from "./support/lanePick";\nlane();\n'
        'const browser = await chromium.launch();\nconst page = await browser.newPage();\n'
        'await page.goto(galleryFrame("other-card"));\n'),
}
TWO_PINNED = (*PINNED, "webviews/test/support/lanePick.ts", "webviews/src/gallery/registry.ts")


class StalePinDegradesOnlyItsTestsTests(unittest.TestCase):
    """A stale pin keeps only the tests that reach it always-run; the rest stay mapped (2026-12-15: one stale pin of 39
    had turned off all 402 mapped browser tests)."""

    def selector(self, stale: str = "") -> wa.Selector:
        fx = Fixture(TWO)
        self.addCleanup(fx.close)
        pins = {f: ("0" * 64 if f == stale else sha(TWO[f])) for f in TWO_PINNED}
        with mock.patch.object(wa, "GALLERY_HARNESS", pins), mock.patch.object(wa, "GALLERY_EDGES", True):
            return wa.Selector(fx.root)

    def test_all_reviewed_maps_both(self) -> None:
        sel = self.selector()
        self.assertEqual(set(sel.gallery), {"webviews/test/card-stage.test.ts", "webviews/test/other-stage.test.ts"})
        self.assertTrue(sel.route_status().startswith("on: 2 "), sel.route_status())

    def test_a_stale_helper_degrades_only_its_test(self) -> None:
        sel = self.selector(stale="webviews/test/support/lanePick.ts")
        self.assertEqual(set(sel.gallery), {"webviews/test/card-stage.test.ts"})
        self.assertIn("webviews/test/other-stage.test.ts", sel.always)
        status = sel.route_status()
        self.assertTrue(status.startswith("partly off (1 browser tests mapped"), status)
        self.assertIn("1 tests (the rest stay mapped) off", status)
        self.assertIn("test/support/lanePick.ts (1)", status)

    def test_a_stale_helper_every_test_imports_degrades_them_all(self) -> None:
        sel = self.selector(stale=PINNED[0])  # galleryFrame.ts: both import it
        self.assertEqual(sel.gallery, {})
        self.assertIn("test/support/galleryFrame.ts (2)", sel.route_status())

    def test_a_stale_pin_in_the_roots_turns_every_edge_off(self) -> None:
        sel = self.selector(stale="webviews/src/gallery/registry.ts")
        self.assertEqual(sel.gallery, {})
        self.assertIn("pins in the gallery roots' imports are stale", sel.route_status())
        self.assertIn("src/gallery/registry.ts", sel.route_status())

    def test_a_stale_pin_an_entry_reaches_degrades_only_that_entrys_test(self) -> None:
        files = {**TWO,
                 "webviews/src/cards/card.gallery.tsx": 'import { Card } from "./card";\nimport { load } from "./loader";\n'
                                                       'export default [{\n  id: "card-basic",\n  render: Card,\n}];\n',
                 "webviews/src/cards/loader.ts": "export const load = (n: string) => import(n);\n"}
        fx = Fixture(files)
        self.addCleanup(fx.close)
        pins = {f: sha(files[f]) for f in TWO_PINNED}
        with mock.patch.object(wa, "GALLERY_HARNESS", {**pins, "webviews/src/cards/loader.ts": "0" * 64}), \
                mock.patch.object(wa, "GALLERY_EDGES", True):
            sel = wa.Selector(fx.root)
        self.assertEqual(set(sel.gallery), {"webviews/test/other-stage.test.ts"})
        self.assertIn("src/cards/loader.ts (1)", sel.route_status())
        # Reviewed, the same loader maps both again.
        with mock.patch.object(wa, "GALLERY_HARNESS", {**pins, "webviews/src/cards/loader.ts": sha(files["webviews/src/cards/loader.ts"])}), \
                mock.patch.object(wa, "GALLERY_EDGES", True):
            sel = wa.Selector(fx.root)
        self.assertEqual(set(sel.gallery), {"webviews/test/card-stage.test.ts", "webviews/test/other-stage.test.ts"})


class UntrackedFalsePositiveTests(unittest.TestCase):
    """2026-12-15 review: githubRefsStore.ts and harnessRows.ts held 1,400+ tests always-run on text no module runs."""

    def untracked(self, text: str, app: bool = True) -> bool:
        return wa.outside_doc(wa.UNTRACKED, text, app)

    def test_a_name_ending_in_import_is_no_dynamic_import(self) -> None:
        self.assertFalse(self.untracked("wasm!.gr_import(ptr, len);\n"))
        self.assertFalse(self.untracked("  gr_import(ptr: number, len: number): void;\n"))
        self.assertTrue(self.untracked("const m = await import(name);\n"))
        self.assertTrue(self.untracked("const m = (import(name));\n"))

    def test_require_inside_a_template_literal_in_app_code_is_data(self) -> None:
        line = '  `node -e "process.exit(require(process.argv[1]).ok ? 0 : 1)" "$x"`,\n'
        self.assertFalse(self.untracked(line))
        # The same text outside webviews/src/ still counts, and an interpolation is code.
        self.assertTrue(self.untracked(line, app=False))
        self.assertTrue(self.untracked("  `${require(name)}`,\n"))
        # A template that closed before the call: code.
        self.assertTrue(self.untracked("const a = `x`; const m = require(name);\n"))


class SummaryTests(unittest.TestCase):
    def test_summary_shouts_when_off(self) -> None:
        text = wps.summary("sampled", [1], 24, "2 touched tests, all in shard 1",
                           "off (0 browser tests mapped to the pages they load): every route edge off: x")
        self.assertIn("**Route edges off", text)
        self.assertIn("run only in the post-merge batch", text)

    def test_summary_quiet_line_when_on(self) -> None:
        text = wps.summary("sampled", [1], 24, "r", "on: 3 browser tests mapped to the pages they load")
        self.assertIn("Route edges on: 3 browser tests", text)
        self.assertNotIn("**", text)

    def test_no_selector_no_line(self) -> None:
        self.assertEqual(wps.route_status({}), "")
        self.assertNotIn("Route edges", wps.summary("full", [1, 2], 2, "a build input"))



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
        and os.environ.get('TEST_WEBVIEWS_ROUTE_EDGES_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
