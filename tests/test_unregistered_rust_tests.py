#!/usr/bin/env python3
"""scripts/cmux-next/unregistered-rust-tests.py names a Rust test file no test binary holds, and only that."""
import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("unregistered", ROOT / "scripts/cmux-next/unregistered-rust-tests.py")
unregistered = importlib.util.module_from_spec(spec)
spec.loader.exec_module(unregistered)

MANIFEST = '[package]\nname = "a"\nautotests = false\n\n[[test]]\nname = "it"\npath = "tests/it/main.rs"\n'


class UnregisteredRustTests(unittest.TestCase):
    def found(self, files):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for name, text in files.items():
                (root / name).parent.mkdir(parents=True, exist_ok=True)
                (root / name).write_text(text)
            return unregistered.problems(root.resolve(), list(files))[0]

    def test_a_file_without_its_line_is_named_with_the_line_to_add(self):
        out = self.found({"a/Cargo.toml": MANIFEST, "a/tests/it/main.rs": '#[path = "../one.rs"]\nmod one;\n',
                          "a/tests/one.rs": "", "a/tests/two.rs": ""})
        self.assertEqual(len(out), 1, out)
        self.assertIn("a/tests/two.rs", out[0])
        self.assertIn('#[path = "../two.rs"] mod two;', out[0])
        self.assertIn("a/tests/it/main.rs", out[0])

    def test_a_line_in_a_comment_does_not_count(self):
        out = self.found({"a/Cargo.toml": MANIFEST, "a/tests/it/main.rs": '// #[path = "../one.rs"]\n// mod one;\n',
                          "a/tests/one.rs": ""})
        self.assertEqual(len(out), 1, out)

    def test_attributes_before_the_module_and_modules_of_modules_count(self):
        out = self.found({"a/Cargo.toml": MANIFEST,
                          "a/tests/it/main.rs": '#[path = "../one.rs"]\n#[cfg(unix)]\nmod one;\n'
                                                '#[cfg(feature = "x")]\n#[path = "../two.rs"]\npub(crate) mod two;\n',
                          "a/tests/one.rs": '#[path = "deep.rs"]\nmod deep;\n', "a/tests/deep.rs": "", "a/tests/two.rs": ""})
        self.assertEqual(out, [])

    def test_a_binary_of_its_own_counts(self):
        own = MANIFEST + '\n[[test]]\nname = "one"\npath = "tests/one.rs"\n\n[[test]]\nname = "two"\n'
        self.assertEqual(self.found({"a/Cargo.toml": own, "a/tests/it/main.rs": "",
                                     "a/tests/one.rs": "", "a/tests/two.rs": ""}), [])

    def test_without_one_binary_the_manifest_entry_is_named(self):
        out = self.found({"a/Cargo.toml": '[package]\nname = "a"\nautotests = false\n', "a/tests/one.rs": ""})
        self.assertEqual(len(out), 1, out)
        self.assertIn('`name = "one"` and `path = "tests/one.rs"` to a/Cargo.toml', out[0])

    def test_a_crate_cargo_finds_the_tests_of_is_left_alone(self):
        self.assertEqual(self.found({"a/Cargo.toml": '[package]\nname = "a"\n', "a/tests/one.rs": ""}), [])

    def test_a_crate_whose_list_is_generated_needs_its_build_script(self):
        crate, script = next(iter(unregistered.GENERATED.items()))
        files = {f"{crate}/Cargo.toml": MANIFEST, f"{crate}/tests/it/main.rs": "modules!();\n", f"{crate}/tests/one.rs": ""}
        self.assertEqual(len(self.found(files)), 1)
        self.assertEqual(self.found({**files, f"{crate}/{script}": ""}), [])

    def test_the_generated_crates_have_their_build_script(self):
        for crate, script in unregistered.GENERATED.items():
            self.assertTrue((ROOT / crate / script).is_file(), f"{crate}/{script}")


if __name__ == "__main__":
    unittest.main()
