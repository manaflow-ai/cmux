import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location(
    "cargo_target_cache_key", ROOT / "scripts/cargo-target-cache-key.py"
)
assert SPEC and SPEC.loader
cache_key = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(cache_key)


class CargoTargetCacheKeyTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.repo = Path(self.temporary.name)
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        self.workspace = self.repo / "cmux-tui"
        (self.workspace / "src").mkdir(parents=True)
        (self.workspace / "Cargo.lock").write_text("lock-v1\n")
        (self.workspace / "rust-toolchain.toml").write_text("channel = '1.91'\n")
        (self.workspace / "src/main.rs").write_text("fn main() {}\n")
        subprocess.run(["git", "-C", str(self.repo), "add", "."], check=True)
        subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=Test",
             "-c", "user.email=test@example.com", "commit", "-qm", "fixture"],
            check=True,
        )

    def tearDown(self) -> None:
        self.temporary.cleanup()

    def key(self, *, flags: str = "", features: list[str] | None = None) -> str:
        return cache_key.content_key(
            self.repo, self.workspace, "rustc 1.91.0", "aarch64-apple-darwin",
            "dev", features or [], {"RUSTFLAGS": flags},
        )

    def test_key_is_relocatable_and_feature_order_is_canonical(self) -> None:
        first = self.key(features=["cloud", "serde", "cloud"])
        with tempfile.TemporaryDirectory() as other:
            clone = Path(other) / "clone"
            subprocess.run(["git", "clone", "-q", str(self.repo), str(clone)], check=True)
            second = cache_key.content_key(
                clone, clone / "cmux-tui", "rustc 1.91.0", "aarch64-apple-darwin",
                "dev", ["serde", "cloud"], {},
            )
        self.assertEqual(first, second)

    def test_source_toolchain_lock_and_flags_each_invalidate_key(self) -> None:
        baseline = self.key()
        for path in ("src/main.rs", "Cargo.lock", "rust-toolchain.toml"):
            original = (self.workspace / path).read_text()
            (self.workspace / path).write_text(original + "changed\n")
            self.assertNotEqual(baseline, self.key(), path)
            (self.workspace / path).write_text(original)
        self.assertNotEqual(baseline, self.key(flags="-C target-cpu=native"))

    def test_untracked_and_outside_workspace_files_do_not_invalidate_key(self) -> None:
        baseline = self.key()
        (self.workspace / "target").mkdir()
        (self.workspace / "target/object.o").write_bytes(b"output")
        (self.repo / "README.md").write_text("unrelated")
        self.assertEqual(baseline, self.key())


if __name__ == "__main__":
    unittest.main()
