#!/usr/bin/env python3
"""The flag linter must see every flag declaration, not one hardcoded file.

A FLAG( comment outside the one hardcoded registry file used to be invisible to
scripts/lint-feature-flags.py, which silently exempted that flag from every
rule -- including the zombie reviewBy check the flag was relying on.
"""

from concurrent.futures import ThreadPoolExecutor
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import tempfile
from unittest import mock
import unittest

REPO_ROOT = Path(__file__).resolve().parents[1]
LINTER = REPO_ROOT / "scripts" / "lint-feature-flags.py"


def load_linter():
    spec = importlib.util.spec_from_file_location("lint_feature_flags", LINTER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _scan_swift_flag_root(root_name: str):
    base = REPO_ROOT / root_name
    if not base.exists():
        return set()
    repo_str = str(REPO_ROOT)
    found = set()
    for dirpath, _dirnames, filenames in os.walk(base):
        for name in filenames:
            if not name.endswith(".swift"):
                continue
            full = os.path.join(dirpath, name)
            with open(full, "rb") as fh:
                raw = fh.read()
            if b"FLAG(key:" in raw or (
                not raw.isascii() and "FLAG(key:" in raw.decode("utf-8", errors="ignore")
            ):
                found.add(os.path.relpath(full, repo_str))
    return found


class FlagLinterScopeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._linter = load_linter()
        with ThreadPoolExecutor(max_workers=4) as pool:
            f_swift = pool.submit(cls._linter.swift_registry_files)
            f_roots = [pool.submit(_scan_swift_flag_root, r) for r in ("Packages", "CLI", "ios")]
            cls._swift_files = tuple(f_swift.result())
            cls._declared_swift_files = frozenset().union(*(f.result() for f in f_roots))
        with mock.patch.object(cls._linter, "swift_registry_files", return_value=list(cls._swift_files)):
            cls._collected_flags, cls._collected_registries = cls._linter.collect_flags()

    def setUp(self):
        self.linter = self._linter
        self.linter.errors.clear()

    def test_discovers_every_file_declaring_a_flag(self):
        discovered = set(self._swift_files)
        declared = set(self._declared_swift_files)
        self.assertEqual(
            sorted(declared - discovered),
            [],
            "a Swift file declares a flag the linter cannot see; it is exempt from every rule",
        )

    def test_every_discovered_flag_is_linted(self):
        flags = self._collected_flags
        keys = {flag["key"] for flag in flags}
        self.assertNotIn(
            "cloud-machines-enabled-release",
            keys,
            "the retired Cloud rollout key must not remain a registered flag",
        )
        for flag in flags:
            self.assertTrue(flag["source"], "each flag must be attributed to its own file")

    def test_collect_flags_includes_web_and_swift_registries(self):
        # cmux-next declares no Swift flag registry yet (the legacy app's were
        # deleted), so only the web registry is required here; the
        # non-UTF-8 test below covers Swift discovery.
        flags, registries = self._collected_flags, self._collected_registries
        sources = {flag["source"] for flag in flags}
        self.assertIn(self.linter.WEB_REGISTRY_REL, sources)
        self.assertEqual(
            sorted(sources - {self.linter.WEB_REGISTRY_REL}),
            sorted(set(self._swift_files) & sources),
        )
        self.assertIn(self.linter.WEB_REGISTRY_REL, registries)

    def test_collect_flags_preserves_declarations_with_non_utf8_bytes(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            web = root / "flags.ts"
            web.write_bytes(b'// \xff\n{ key: "web-release", reviewBy: "2030-01-01" }')
            (root / "Example.swift").write_bytes(
                b'// \xff\n// FLAG(key: swift-release, reviewBy: 2030-01-01)\n')
            with mock.patch.object(self.linter, "REPO", root), \
                 mock.patch.object(self.linter, "WEB_REGISTRY", web), \
                 mock.patch.object(self.linter, "swift_registry_files", return_value=["Example.swift"]):
                flags, registries = self.linter.collect_flags()
            self.assertEqual({flag["key"] for flag in flags}, {"web-release", "swift-release"})
            self.assertIn("Example.swift", registries)

    def test_main_discovers_registries_only_once(self):
        with mock.patch.object(self.linter, "swift_registry_files", return_value=[]) as discover, \
             mock.patch.object(self.linter, "parse_web_registry", return_value=[]), \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.linter.main(), 0)
        discover.assert_called_once_with()

    def test_prose_flag_references_are_not_declarations(self):
        """Discovery and parsing must agree on what a declaration is.

        Discovery greps the literal `FLAG(key:`; parsing must require the same
        thing. The legacy app's ContentView.swift long carried
        `// FLAG(sidebar-appkit-list-experiment): parent-driven`, a prose
        reference with no `key:`. Once any flag is declared in that file -- the
        pattern this linter's file discovery exists to support -- a looser parse
        reports "flag entry without a key" against the untouched comment rather
        than against the flag just added.
        """
        source = (
            "// FLAG(sidebar-appkit-list-experiment): parent-driven\n"
            "// FLAG(key: example-thing-release, owner: someone,\n"
            "//      reviewBy: 2030-01-01, defaultWhenUnavailable: false)\n"
        )
        flags = self.linter.parse_swift_registry(source, "Example.swift")
        self.assertEqual([flag["key"] for flag in flags], ["example-thing-release"])

    def test_no_discovered_flag_is_missing_a_key(self):
        """The whole-repo version of the above: a keyless parse is a parse bug.

        Every rule keys off `flag["key"]`, so a `None` key is reported as a
        malformed declaration in a real file -- a failure nobody can act on,
        because the file is fine and the parser is wrong.
        """
        for rel in self._swift_files:
            for flag in self.linter.parse_swift_registry(
                (REPO_ROOT / rel).read_text(), rel
            ):
                self.assertIsNotNone(
                    flag["key"],
                    f"{rel}: parsed a flag declaration with no key",
                )

    def test_invalid_calendar_date_is_reported_as_a_violation(self):
        """A DATE_RE match that is not a calendar date must be lint output."""
        source = (
            "// FLAG(key: malformed-date-release, owner: someone,\n"
            "//      reviewBy: 2026-13-01, defaultWhenUnavailable: false)\n"
        )
        parsed = self.linter.parse_swift_registry(source, "Example.swift")
        self.linter.errors.clear()
        grep_keys = lambda key: {"Example.swift"} if key == "malformed-date-release" else set()
        with mock.patch.object(self.linter, "parse_web_registry", return_value=parsed), \
             mock.patch.object(self.linter, "swift_registry_files", return_value=[]), \
             mock.patch.object(self.linter, "grep_key_files", side_effect=grep_keys), \
             contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.linter.main(), 1)
        self.assertTrue(
            any("malformed-date-release" in error and "Example.swift" in error
                for error in self.linter.errors),
            self.linter.errors,
        )


if __name__ == "__main__":
    unittest.main()
