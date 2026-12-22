"""Use disposable source and output trees, never a checkout's own cache, SDK or generated files."""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import runpy
import shutil
import tempfile
import unittest
from pathlib import Path

FFI = runpy.run_path(str(Path(__file__).with_name("dev_ffi.py")))
FILES = FFI["FILES"]
CORE = "cmux-tui/crates/cmux-mobile-ffi"
LINK = "cmux-next-ios/rust/crates/cmux-mobile-link-ffi"
OUT = "cmux-next-android/.generated"


def write(path: Path, data: bytes | str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data if isinstance(data, bytes) else data.encode())


class DevFfiTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        base = Path(temporary.name).resolve()
        self.cache = base / "cache"
        self.source = base / "producer"
        self.target = base / "consumer"
        for name in FFI["EXTRA"]:
            write(self.source / name, "input")
        aar = b"fake pinned verifier"
        pin = hashlib.sha256(aar).hexdigest()
        write(self.source / "cmux-next-android/scripts/build-link-ffi.sh", f"echo '{pin}  verifier.aar.tmp'")
        for ws in FFI["WORKSPACES"]:
            write(self.source / ws / "rust-toolchain.toml", "pinned")
            write(self.source / ws / "Cargo.lock", "locked")
            write(self.source / ws / "Cargo.toml", "[workspace]")
        write(self.source / ".cargo/config.toml", "[env]")
        write(self.source / "cmux-tui/Cargo.toml", """
            [workspace.dependencies]
            mobile = { path = "crates/shared", package = "renamed" }
            [patch.crates-io]
            patched = { path = "vendor/patched" }
        """)
        write(self.source / CORE / "Cargo.toml", """
            [dependencies]
            mobile.workspace = true
            [dev-dependencies]
            test-only = { path = "../unused" }
        """)
        write(self.source / LINK / "Cargo.toml", """
            [target.'cfg(target_os = "android")'.dependencies]
            own = { path = "../own", optional = true }
        """)
        write(self.source / "cmux-next-ios/rust/crates/own/Cargo.toml", """
            [build-dependencies.bridge]
            path = "../../../../cmux-tui/crates/bridge"
        """)
        for name in ("crates/shared", "vendor/patched", "crates/bridge"):
            write(self.source / "cmux-tui" / name / "Cargo.toml", "[package]")
            write(self.source / "cmux-tui" / name / "src/lib.rs", "initial")
        for crate in (CORE, LINK):
            write(self.source / crate / "src/lib.rs", "first")
            write(self.source / crate / "uniffi.toml", "[bindings.kotlin]")
        shutil.copytree(self.source, self.target)
        self.outputs = self.source / OUT
        for name in FILES:
            path = self.outputs / name
            if name in FFI["BINDINGS"]:
                write(path, f'package {FFI["BINDINGS"][name]}\nload(componentName = "{path.stem}")')
            elif name == FFI["VERIFIER"]:
                write(path, aar)
            else:
                machine = FFI["MACHINES"][path.parent.name]
                write(path, b"\x7fELF\x02\x01\x01" + bytes(9) + b"\x03\0" + machine.to_bytes(2, "little") + bytes(44))
        self.info = json.loads(self.run_cli("inspect"))
        self.key = self.info["key"]
        self.entry = self.cache / self.key

    def run_cli(self, *args, root=None, expected=0):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            result = FFI["main"](["--root", str(root or self.source), "--cache", str(self.cache), *args])
        self.assertEqual(result, expected, msg=err.getvalue())
        return out.getvalue().strip() if not result else err.getvalue()

    def seed(self, *, key=None, digest=None, provenance="build:123", expected=0):
        return self.run_cli("seed", "--provenance", provenance, "--key", key or self.key,
                            "--digest", digest or self.info["digest"], expected=expected)

    def test_untrusted_existing_outputs_never_count_as_a_hit(self):
        self.run_cli(expected=1)
        self.run_cli("restore", root=self.target, expected=1)
        self.assertFalse(self.cache.exists())
        self.assertFalse((self.target / OUT).exists())

    def test_cross_worktree_restore_only_archives_expected_outputs(self):
        for name in ("ffi/download/artifact.zip", "ffi/local.properties", "link-ffi/token"):
            write(self.outputs / name, "excluded")
        self.seed()
        self.seed()
        manifest = json.loads((self.entry / "manifest.json").read_text())
        receipt = manifest.pop("receipt")
        self.assertEqual(receipt, FFI["digest"](manifest))
        self.assertEqual(manifest, {**self.info, "provenance": "build:123"})
        self.assertEqual(set(manifest["files"]), set(FILES))
        self.assertEqual(len(FILES), 7)
        self.assertNotIn("excluded", json.dumps(manifest))
        self.run_cli(root=self.target)
        self.assertEqual(json.loads(self.run_cli("inspect", root=self.target)), self.info)
        restored = self.target / OUT
        self.assertEqual({str(p.relative_to(restored)) for p in restored.rglob("*") if p.is_file()}, set(FILES))
        for name in FILES:
            self.assertFalse((restored / name).samefile(self.entry / name))
            self.assertFalse((self.outputs / name).samefile(self.entry / name))

    def test_key_covers_both_crates_inherited_target_build_patch_and_external_inputs(self):
        for name in (*FFI["EXTRA"], ".cargo/config.toml", f"{CORE}/src/lib.rs", f"{LINK}/src/lib.rs",
                     f"{CORE}/uniffi.toml", "cmux-tui/crates/shared/src/lib.rs",
                     "cmux-tui/crates/bridge/src/lib.rs", "cmux-tui/vendor/patched/src/lib.rs",
                     *(f"{ws}/{file}" for ws in FFI["WORKSPACES"]
                       for file in ("Cargo.lock", "Cargo.toml", "rust-toolchain.toml"))):
            with self.subTest(name=name):
                path = self.target / name
                original = path.read_bytes()
                write(path, original + b"\n# edit")
                self.assertNotEqual(self.run_cli("key", root=self.target), self.key)
                write(path, original)
        write(self.target / LINK / "src/target/untracked.rs", "not in Git")
        self.assertNotEqual(self.run_cli("key", root=self.target), self.key)

    def test_other_builds_and_unrelated_android_work_do_not_change_the_key(self):
        for name in ("cmux-next-android/app/src/main/Foo.kt", f"{CORE}/target/a", "cmux-tui/crates/unused/lib.rs"):
            write(self.target / name, "unrelated")
        self.assertEqual(self.run_cli("key", root=self.target), self.key)

    def test_seed_must_name_the_same_source_and_output_and_public_build(self):
        self.seed(key="0" * 64, expected=2)
        self.seed(digest="0" * 64, expected=2)
        err = self.seed(provenance="https://example.invalid?private-input", expected=2)
        self.assertNotIn("private-input", err)
        self.assertFalse(self.cache.exists())

    def test_another_build_cannot_silently_replace_a_seed(self):
        self.seed()
        with (self.outputs / FILES[0]).open("a") as output:
            output.write("\n// new build")
        changed = json.loads(self.run_cli("inspect"))
        self.seed(digest=changed["digest"], expected=2)
        self.run_cli(root=self.target)
        self.assertEqual(json.loads(self.run_cli("inspect", root=self.target)), self.info)

    def test_changed_sources_miss_even_with_existing_outputs(self):
        self.seed()
        write(self.source / CORE / "src/lib.rs", "changed")
        self.run_cli(expected=1)
        self.seed(expected=2)

    def test_missing_file_repaired_but_different_local_bytes_preserved(self):
        self.seed()
        self.run_cli(root=self.target)
        first = self.target / OUT / FILES[0]
        last = self.target / OUT / FILES[-1]
        first.unlink()
        write(last, "local")
        self.run_cli(root=self.target, expected=2)
        self.assertFalse(first.exists())
        self.assertEqual(last.read_text(), "local")
        last.unlink()
        self.run_cli(root=self.target)
        self.assertEqual(json.loads(self.run_cli("inspect", root=self.target)), self.info)

    def test_cache_tampering_never_installs_a_partial_set(self):
        self.seed()
        for name in FILES:
            with self.subTest(name=name):
                path = self.entry / name
                with path.open("ab") as changed:
                    changed.write(b"changed")
                self.run_cli(root=self.target, expected=2)
                self.assertFalse((self.target / OUT).exists())
                write(path, (self.outputs / name).read_bytes())
        (self.entry / FILES[-1]).unlink()
        self.run_cli(root=self.target, expected=2)
        self.assertFalse((self.target / OUT).exists())

    def test_cache_rejects_forged_paths_wrong_source_key_extra_entries_and_symlinks(self):
        self.seed()
        manifest = self.entry / "manifest.json"
        original = json.loads(manifest.read_text())
        write(manifest, json.dumps({**original, "provenance": "build:456"}))
        self.run_cli(root=self.target, expected=2)
        record = {key: value for key, value in original.items() if key != "receipt"}
        for edit in ({"key": "0" * 64}, {"files": {"../elsewhere": "bad"}}, {"digest": "1" * 64}):
            changed = {**record, **edit}
            write(manifest, json.dumps({**changed, "receipt": FFI["digest"](changed)}))
            self.run_cli(root=self.target, expected=2)
        write(manifest, json.dumps(original))
        write(self.entry / "extra", "extra")
        self.run_cli(root=self.target, expected=2)
        (self.entry / "extra").unlink()
        (self.entry / FILES[0]).unlink()
        (self.entry / FILES[0]).symlink_to(self.outputs / FILES[0])
        self.run_cli(root=self.target, expected=2)
        self.assertFalse((self.target / OUT).exists())

    def test_ignored_zips_are_safe_but_untracked_kotlin_and_jni_are_not(self):
        self.seed()
        for path in ("ffi/kotlin/Extra.kt", "link-ffi/jni/arm64-v8a/extra.so"):
            extra = self.target / OUT / path
            write(extra, "extra")
            self.run_cli(root=self.target, expected=2)
            self.assertFalse((self.target / OUT / FILES[0]).exists())
            extra.unlink()

    def test_disallow_symlinks_in_destination_and_escape_from_source_tree(self):
        self.seed()
        (self.target / OUT).mkdir()
        (self.target / OUT / "ffi").symlink_to(self.outputs / "ffi")
        self.run_cli(root=self.target, expected=2)
        write(self.source / CORE / "Cargo.toml", '[dependencies]\nother={path="../../../../consumer/cmux-tui/crates/shared"}')
        self.run_cli("key", expected=2)

    def test_unpinned_verifier_wrong_abi_and_wrong_kotlin_package_are_rejected(self):
        for name in (FFI["VERIFIER"], FILES[0], FILES[-1]):
            path = self.outputs / name
            original = path.read_bytes()
            write(path, (self.outputs / FILES[-2]).read_bytes() if name.endswith(".so") else b"wrong")
            self.run_cli("inspect", expected=2)
            write(path, original)

    def test_missing_dependency_or_build_input_fails_closed(self):
        (self.source / "cmux-tui/crates/shared/Cargo.toml").unlink()
        self.run_cli("key", expected=2)
        (self.target / "cmux-next-ios/rust/Cargo.lock").unlink()
        self.run_cli("key", root=self.target, expected=2)

    def test_refuse_untrusted_cache_but_allow_source_inspection(self):
        self.cache.mkdir()
        self.cache.chmod(0o777)
        self.assertEqual(self.run_cli("key"), self.key)
        self.assertEqual(json.loads(self.run_cli("inspect")), self.info)
        self.seed(expected=2)
        self.run_cli(root=self.target, expected=2)
        self.assertFalse(self.entry.exists())


if __name__ == "__main__":
    unittest.main()
