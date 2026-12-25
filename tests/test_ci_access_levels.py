#!/usr/bin/env python3
"""scripts/ci/access_levels.py names private/public breaks from the source text, before a build.

Leo, 2026-12-01: "shouldn't we have faster static analysis tools that can flag private/public breaks earlier?"
Each case below is the shape of a break that reached feat-cmux-next (#71869, #72035, #67401, #70826, #62417), or a
legal shape that must pass.
"""
from __future__ import annotations

import contextlib
import functools
import io
import multiprocessing
import os
import subprocess
import sys
import tempfile
import textwrap
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import access_levels as al  # noqa: E402

CARGO = '[package]\nname = "{name}"\nversion = "0.1.0"\nedition = "2021"\n'
PACKAGE = "// swift-tools-version: 6.0\nimport PackageDescription\nlet package = Package(name: \"P\")\n"


class Repo:
    def __init__(self, root: Path):
        self.root = root
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "t@example.com")
        self.git("config", "user.name", "t")
        self.git("config", "commit.gpgsign", "false")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.root), *args], check=True, capture_output=True,
                              text=True, timeout=60).stdout.strip()

    def write(self, files: dict[str, str | None]) -> None:
        for rel, text in files.items():
            path = self.root / rel
            if text is None:
                path.unlink()
                continue
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(textwrap.dedent(text))

    def commit(self, files: dict[str, str | None]) -> str:
        self.write(files)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", "c", "--allow-empty")
        return self.git("rev-parse", "HEAD")


def run_check(repo: Repo, base: str, head: str, from_git: bool = False) -> tuple[int, str]:
    out = io.StringIO()
    argv = ["check", "--repo", str(repo.root), "--base", base, "--head", head] + (["--from-git"] if from_git else [])
    with contextlib.redirect_stdout(out):
        code = al.main(argv)
    return code, out.getvalue()


RUST_BASE = {
    "cmux-tui/crates/acp/Cargo.toml": CARGO.format(name="acp"),
    "cmux-tui/crates/acp/src/lib.rs": "pub mod hub;\nmod util;\n",
    "cmux-tui/crates/acp/src/util.rs": "pub(crate) fn helper() {}\n",
    "cmux-tui/crates/acp/src/hub/mod.rs": "mod lifecycle;\nmod pool;\npub struct Session { pub(super) meta: u8 }\n",
    "cmux-tui/crates/acp/src/hub/pool/mod.rs": "mod start;\npub(super) use start::end_pooled;\n",
    "cmux-tui/crates/acp/src/hub/pool/start.rs": "pub(in crate::hub) fn end_pooled() {}\nfn private_one() {}\n",
    "cmux-tui/crates/acp/src/hub/lifecycle.rs": "pub(super) fn stop() {\n    super::pool::end_pooled();\n}\n",
}

SWIFT_BASE = {
    "Packages/macOS/App/Package.swift": PACKAGE,
    "Packages/macOS/App/Sources/AgentPane/LaunchImages.swift": """\
        import Foundation
        public final class LaunchImages {
            public init() {}
            public static func write() {}
            static func unchanged(_ a: Int) -> Bool { a == 0 }
            private static func secret() {}
        }
        """,
    "Packages/macOS/App/Sources/AppCore/Page.swift": """\
        import Observation
        struct Outer {
            @Observable fileprivate final class Page { var x = 0 }
        }
        """,
    "Packages/macOS/App/Tests/AppTests/ReadTests.swift": """\
        import AgentPane
        func test() { LaunchImages.write() }
        """,
}


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


_FORK_RESULTS: dict[tuple[str, str], tuple[str, str] | None] = {}
_FORK_CLASSES: dict[str, type[unittest.TestCase]] = {}


def _fork_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        key = (type(self).__name__, fn.__name__)
        if key not in _FORK_RESULTS:
            return fn(self)
        outcome = _FORK_RESULTS[key]
        if outcome is not None:
            kind, detail = outcome
            if kind == "skip":
                self.skipTest(detail)
            self.fail(detail)

    wrapper._is_fork_case = True
    return wrapper


def _run_fork_case(item):
    cls_name, method_name = item
    cls = _FORK_CLASSES[cls_name]
    inst = cls(methodName=method_name)
    inst._running_in_pool = True
    res = unittest.TestResult()
    inst.run(res)
    if res.skipped:
        return item, ("skip", res.skipped[0][1])
    problems = [f"{test}\n{tb}" for test, tb in (*res.failures, *res.errors)]
    if problems:
        return item, ("fail", "\n".join(problems))
    return item, None


def _run_cases_in_fork_pool(*classes: type[unittest.TestCase]) -> None:
    if sys.platform == "win32" or threading.active_count() != 1:
        return
    if getattr(sys.modules.get(__name__), "_run_fork_case", None) is not _run_fork_case:
        return
    items = []
    for cls in classes:
        _FORK_CLASSES[cls.__name__] = cls
        for name, val in vars(cls).items():
            if getattr(val, "_is_fork_case", False) and (cls.__name__, name) not in _FORK_RESULTS:
                items.append((cls.__name__, name))
    if len(items) < 2:
        return
    workers = min(len(items), _usable_cpus())
    if workers < 2:
        return
    try:
        ctx = multiprocessing.get_context("fork")
    except ValueError:
        return
    try:
        pool = ctx.Pool(processes=workers)
    except (OSError, ValueError):
        return
    try:
        results = pool.map(_run_fork_case, items)
        pool.close()
        pool.join()
    except BaseException:
        pool.terminate()
        pool.join()
        raise
    for key, outcome in results:
        _FORK_RESULTS[key] = outcome


class RustTests(unittest.TestCase):
    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))
        self.base = self.repo.commit(RUST_BASE)

    def tearDown(self):
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    @_fork_case
    def test_a_path_to_an_item_outside_its_scope_is_named_E0603(self):
        # #71869: end_pooled was pub(super) in hub::pool::start, called through hub::pool from hub::lifecycle.
        head = self.repo.commit({"cmux-tui/crates/acp/src/hub/lifecycle.rs":
                                 "pub(super) fn stop() {\n    super::pool::start::private_one();\n}\n"})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("lifecycle.rs:2:", out)
        self.assertIn("E0603", out)

    @_fork_case
    def test_a_reexport_wider_than_its_item_is_named_E0364(self):
        # #72035 / #67401: `pub(super) use start::end_pooled` for a pub(super) item one level down.
        head = self.repo.commit({"cmux-tui/crates/acp/src/hub/pool/start.rs":
                                 "pub(super) fn end_pooled() {}\nfn private_one() {}\n"})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("re-export of end_pooled", out)

    @_fork_case
    def test_narrowing_an_item_names_the_unchanged_file_that_calls_it(self):
        head = self.repo.commit({"cmux-tui/crates/acp/src/util.rs": "fn helper() {}\n",
                                 "cmux-tui/crates/acp/src/hub/lifecycle.rs":
                                 "pub(super) fn stop() {\n    super::pool::end_pooled();\n    crate::util::helper();\n}\n"})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        narrowed_only = self.repo.commit({"cmux-tui/crates/acp/src/util.rs": "pub(crate) fn helper() {}\n"})
        widened_back = run_check(self.repo, head, narrowed_only)
        self.assertEqual(widened_back[0], 0, widened_back[1])
        caller_first = self.repo.commit({"cmux-tui/crates/acp/src/util.rs": "fn helper() {}\n"})
        code, out = run_check(self.repo, narrowed_only, caller_first)
        self.assertEqual(code, 1, out)
        self.assertIn("lifecycle.rs:3:", out)

    @_fork_case
    def test_legal_shapes_pass(self):
        head = self.repo.commit({
            # an inline test module's `super` is the file's module; a child sees its parent's private items
            "cmux-tui/crates/acp/src/hub/pool/start.rs": textwrap.dedent("""\
                pub(in crate::hub) fn end_pooled() {}
                fn private_one() {}
                #[cfg(test)]
                mod tests {
                    fn t() { super::private_one(); }
                }
                """),
            # a #[path] test module is the parent's child, whatever its file is called
            "cmux-tui/crates/acp/src/hub/pool/mod.rs": textwrap.dedent("""\
                mod start;
                pub(super) use start::end_pooled;
                #[cfg(test)]
                #[path = "pool_tests.rs"]
                mod tests;
                """),
            "cmux-tui/crates/acp/src/hub/pool/pool_tests.rs": "fn t() { crate::hub::pool::start::end_pooled(); }\n",
            # a module and the function a glob brings in share a name
            "cmux-tui/crates/acp/src/util.rs": "pub(crate) fn helper() {}\nmod report;\npub use report::*;\n",
            "cmux-tui/crates/acp/src/util/report.rs": "pub fn report() {}\n",
            "cmux-tui/crates/acp/src/hub/lifecycle.rs": textwrap.dedent("""\
                use crate::util as u;
                pub(super) fn stop() {
                    super::pool::end_pooled();
                    u::report();
                    let s = "crate::util::private_thing()"; // crate::hub::pool::start::private_one()
                }
                """),
        })
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 0, out)

    @_fork_case
    def test_another_crate_sees_only_pub(self):
        head = self.repo.commit({
            "cmux-tui/crates/user/Cargo.toml": CARGO.format(name="user"),
            "cmux-tui/crates/user/src/lib.rs": "pub fn go() { acp::hub::Session::new(); acp::util::helper(); }\n",
        })
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("module `util`, which is private", out)
        self.assertNotIn("Session", out)

    @_fork_case
    def test_a_break_the_base_already_has_is_a_note(self):
        broken = self.repo.commit({"cmux-tui/crates/acp/src/hub/lifecycle.rs":
                                   "pub(super) fn stop() {\n    super::pool::start::private_one();\n}\n"})
        head = self.repo.commit({"cmux-tui/crates/acp/src/hub/lifecycle.rs":
                                 "pub(super) fn stop() {\n    super::pool::start::private_one();\n}\n// more\n"})
        code, out = run_check(self.repo, broken, head)
        self.assertEqual(code, 0, out)
        self.assertIn("note (the base has it too)", out)

    @_fork_case
    def test_git_objects_mode_matches_the_working_tree(self):
        head = self.repo.commit({"cmux-tui/crates/acp/src/hub/lifecycle.rs":
                                 "pub(super) fn stop() {\n    super::pool::start::private_one();\n}\n"})
        self.repo.git("checkout", "-q", self.base)
        code, out = run_check(self.repo, self.base, head, from_git=True)
        self.assertEqual(code, 1, out)
        self.assertIn("lifecycle.rs:2:", out)


class SwiftTests(unittest.TestCase):
    def setUp(self):
        if not getattr(self, "_running_in_pool", False) and (type(self).__name__, self._testMethodName) in _FORK_RESULTS:
            return
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))
        self.base = self.repo.commit(SWIFT_BASE)

    def tearDown(self):
        if hasattr(self, "tmp"):
            self.tmp.cleanup()

    @_fork_case
    def test_an_internal_member_from_another_module_is_named(self):
        # #70826: a CmuxNextAppTests test (plain import) called AgentPaneLaunchImages.unchanged, internal.
        head = self.repo.commit({"Packages/macOS/App/Tests/AppTests/ReadTests.swift": """\
            import AgentPane
            func test() { _ = LaunchImages.unchanged(1) }
            """})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("ReadTests.swift:2:", out)
        self.assertIn("'unchanged' is inaccessible due to 'internal' protection level", out)

    @_fork_case
    def test_testable_import_same_module_and_public_pass(self):
        head = self.repo.commit({
            "Packages/macOS/App/Tests/AppTests/ReadTests.swift": """\
                @testable import AgentPane
                func test() { _ = LaunchImages.unchanged(1); LaunchImages.write() }
                """,
            "Packages/macOS/App/Sources/AgentPane/Other.swift": """\
                func other() { _ = LaunchImages.unchanged(1); let s = "\\(LaunchImages.secret())" }
                """,
        })
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 0, out)

    @_fork_case
    def test_a_private_member_from_another_file_is_named(self):
        head = self.repo.commit({"Packages/macOS/App/Sources/AgentPane/Other.swift": """\
            func other() { LaunchImages.secret() }
            """})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("'secret' is inaccessible due to 'private'", out)

    @_fork_case
    def test_an_internal_type_through_a_plain_import_is_named(self):
        head = self.repo.commit({
            "Packages/macOS/App/Sources/AgentPane/Hidden.swift": "enum Hidden { static let value = 1 }\n",
            "Packages/macOS/App/Tests/AppTests/ReadTests.swift": "import AgentPane\nlet v = Hidden.value\n",
        })
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("`Hidden` is internal in AgentPane", out)

    @_fork_case
    def test_narrowing_a_member_names_the_unchanged_caller(self):
        head = self.repo.commit({"Packages/macOS/App/Sources/AgentPane/LaunchImages.swift": """\
            import Foundation
            public final class LaunchImages {
                public init() {}
                static func write() {}
                static func unchanged(_ a: Int) -> Bool { a == 0 }
                private static func secret() {}
            }
            """})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("ReadTests.swift:2:", out)

    @_fork_case
    def test_a_private_nested_observable_type_is_named(self):
        # #62417: the @Observable expansion cannot see a private nested class.
        head = self.repo.commit({"Packages/macOS/App/Sources/AppCore/Page.swift": """\
            import Observation
            struct Outer {
                @Observable @MainActor private final class Page { var x = 0 }
            }
            @Observable private final class TopLevel { var y = 0 }
            """})
        code, out = run_check(self.repo, self.base, head)
        self.assertEqual(code, 1, out)
        self.assertIn("Page.swift:3:", out)
        self.assertNotIn("TopLevel", out)

    @_fork_case
    def test_strings_and_comments_are_not_read(self):
        text = 'let a = "x \\(f("y")) \\"z" // LaunchImages.secret()\nlet b = #"raw " LaunchImages.secret()"#\n'
        stripped = al.strip_swift(text)
        self.assertNotIn("secret", stripped)
        self.assertEqual(stripped.count("\n"), 2)



def setUpModule() -> None:
    _run_cases_in_fork_pool(RustTests, SwiftTests)


if __name__ == "__main__":
    unittest.main()
