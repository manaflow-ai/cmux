# SPDX-License-Identifier: MIT
"""Keep the browser skill's REPL guide linked to the embedded runtime guide."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

ROOT = Path(__file__).resolve().parent.parent
RUNTIME_GUIDE = Path("cmux-tui/crates/cmux-browser-host/js/guide.md")
SKILL_GUIDE = Path("skills/cmux-browser/references/repl-guide.md")


def assert_guide_link(root: Path) -> None:
    runtime = root / RUNTIME_GUIDE
    skill = root / SKILL_GUIDE
    if not runtime.is_file():
        raise AssertionError(f"missing runtime guide: {RUNTIME_GUIDE}")
    if not skill.is_symlink() or skill.resolve() != runtime.resolve():
        raise AssertionError(f"{SKILL_GUIDE} must link to {RUNTIME_GUIDE}")


class BrowserReplGuideTests(unittest.TestCase):
    def test_repository_guide_link(self):
        assert_guide_link(ROOT)

    def fixture(self, root):
        runtime = root / RUNTIME_GUIDE
        skill = root / SKILL_GUIDE
        runtime.parent.mkdir(parents=True)
        skill.parent.mkdir(parents=True)
        runtime.write_text("canonical guide\n", encoding="utf-8")
        skill.symlink_to("../../../cmux-tui/crates/cmux-browser-host/js/guide.md")
        return runtime, skill

    def test_rejects_duplicate_copy(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            runtime, skill = self.fixture(root)
            assert_guide_link(root)
            skill.unlink()
            skill.write_bytes(runtime.read_bytes())
            with self.assertRaisesRegex(AssertionError, "must link"):
                assert_guide_link(root)

    def test_rejects_link_to_other_file(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            runtime, skill = self.fixture(root)
            other = runtime.with_name("other.md")
            other.write_bytes(runtime.read_bytes())
            skill.unlink()
            skill.symlink_to(other)
            with self.assertRaisesRegex(AssertionError, "must link"):
                assert_guide_link(root)

    def test_rejects_missing_runtime_guide(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            runtime, _ = self.fixture(root)
            runtime.unlink()
            with self.assertRaisesRegex(AssertionError, "missing runtime guide"):
                assert_guide_link(root)


if __name__ == "__main__":
    unittest.main()
