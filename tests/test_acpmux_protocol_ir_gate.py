"""Protocol IR routing compares actual Git blobs, including removed schemas."""
import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("acpmux_protocol_ir_gate", ROOT / "scripts/ci/acpmux_protocol_ir_gate.py")
assert spec and spec.loader
gate = importlib.util.module_from_spec(spec)
spec.loader.exec_module(gate)


class SchemaRoutingTest(unittest.TestCase):
    def test_batch_routes_added_removed_and_retired_schemas_in_path_order(self):
        with tempfile.TemporaryDirectory() as directory:
            repo = Path(directory)

            def git(*args):
                return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()

            def write(path, content):
                target = repo / path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content, encoding="utf-8")

            def commit():
                git("add", ".")
                git("-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-qm", "fixture")
                return git("rev-parse", "HEAD")

            git("init", "-q")
            prefix = "cmux-tui/crates/acpmux/src/"
            plain, removed, retired, added, protocol = [
                prefix + name for name in ("plain.rs", "deleted schema.rs", "retired.rs", "added.rs", "protocol/mod.rs")
            ]
            write(plain, "fn before() {}")
            write(removed, "#[derive(JsonSchema)]")
            write(retired, "impl schemars::JsonSchema for T {}")
            base = commit()
            (repo / removed).unlink()
            write(plain, "fn after() {}")
            write(retired, "struct T;")
            write(added, "#[derive(JsonSchema)]")
            write(protocol, "const RULE: &str = \"policy\";")
            commit()
            with patch.object(gate, "ROOT", repo):
                self.assertEqual(gate.changed_ir_inputs([plain, removed, protocol, retired, added], base),
                                 [removed, protocol, retired, added])

    def test_unconditional_paths_do_not_read_blobs(self):
        paths = [gate.ALWAYS[0], gate.SPEC + "acpmux-protocol.json", "docs/intro.md"]
        with patch.object(gate.git_batch, "cat_file", return_value={}) as reads:
            self.assertEqual(gate.changed_ir_inputs(paths, "BASE"), paths[:2])
        reads.assert_called_once_with(gate.ROOT, [])


if __name__ == "__main__":
    unittest.main()
