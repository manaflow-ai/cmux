"""Exercise the installed protocol IR gate through its public --list entry point."""
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

GATE = Path("scripts/ci/acpmux_protocol_ir_gate.py")


class SchemaRoutingTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q")
        # The CI overlay supplies the gate. Copy it alone to the fixture, without product modules.
        (self.root / GATE).parent.mkdir(parents=True)
        shutil.copyfile(Path(__file__).resolve().parents[1] / GATE, self.root / GATE)
        self.src = "cmux-tui/crates/acpmux/src/"

    def git(self, *args):
        subprocess.run(["git", "-C", str(self.root), *args], check=True)

    def write(self, name, content):
        target = self.root / self.src / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")

    def inputs(self, *args, expected_code=0):
        result = subprocess.run([sys.executable, "-I", str(self.root / GATE), "--list", *args],
                                capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, expected_code, result.stdout + result.stderr)
        self.assertFalse(result.stderr, result.stderr)
        return [line[2:] for line in result.stdout.splitlines() if line.startswith("  ")]

    def test_real_diff_includes_added_deleted_and_retired_schemas(self):
        self.write("plain.rs", "fn before() {}")
        self.write("deleted schema.rs", "#[derive(JsonSchema)]")
        self.write("retired.rs", "impl schemars::JsonSchema for T {}")
        self.commit()
        (self.root / self.src / "deleted schema.rs").unlink()
        self.write("plain.rs", "fn after() {}")
        self.write("retired.rs", "struct T;")
        self.write("added.rs", "#[derive(JsonSchema)]")
        self.write("protocol/mod.rs", 'const RULE: &str = "policy";')
        self.commit()
        self.write("plain.rs", "#[derive(JsonSchema)]")  # the worktree is not a revision
        self.assertEqual(self.inputs(), [self.src + p for p in (
            "added.rs", "deleted schema.rs", "protocol/mod.rs", "retired.rs")])

    def test_changed_file_selects_unconditional_inputs_and_skips_unrelated_paths(self):
        changed = self.root / "changed.txt"
        paths = [str(GATE), "cmux-tui/crates/acpmux/spec/acpmux-protocol.json", "docs/intro.md"]
        changed.write_text("\n".join(paths), encoding="utf-8")
        self.assertEqual(self.inputs("--changed", str(changed)), paths[:2])
        changed.write_text(paths[-1], encoding="utf-8")
        self.assertEqual(self.inputs("--changed", str(changed), expected_code=1), [])


if __name__ == "__main__":
    unittest.main()
