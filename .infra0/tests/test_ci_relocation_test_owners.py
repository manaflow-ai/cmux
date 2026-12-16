from __future__ import annotations

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/relocation_test_owners.py"
spec = importlib.util.spec_from_file_location("relocation_test_owners", SCRIPT)
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class TestOwnershipMoves(unittest.TestCase):
    core = "cmux-tui/crates/cmux-tui-core/"
    leaf = "cmux-tui/crates/cmux-tui-fs-ops/"
    old = core + "src/fs_ops/encoding_tests.rs"
    new = leaf + "src/fs_ops/encoding_tests.rs"
    old_target = "CmuxNextDaemonTests"
    new_target = "CmuxNextDaemonWireTests"

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.repo = Path(tmp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.write(self.core + "Cargo.toml", '[package]\nname = "cmux-tui-core"\n')
        self.write(self.leaf + "Cargo.toml", '[package]\nname = "cmux-tui-fs-ops"\n')
        self.write(self.old, "#[test]\nfn encoding_roundtrip() {}\n")
        self.write(audit.TIER, json.dumps({"entries": [{"name": "old core tests", "kind": "cargo", "path": "cmux-tui", "package": "cmux-tui-core", "filter": "fs_ops"}]}))
        self.write(audit.LINUX, "# Package test targets\nPackages/macOS/CmuxNext CmuxNextDaemonTests CMUX_SWIFTPM_TARGET_LINUX=1\n")
        self.graph({self.old_target: self.swift_entry(self.old_target)})
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, capture_output=True, check=True, text=True).stdout

    def write(self, path, data):
        dest = self.repo / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_text(data)

    def graph(self, targets):
        self.write(audit.GRAPH, json.dumps({"targets": targets}))

    def swift_entry(self, target):
        return {"kind": "test", "path": audit.SWIFT + "Tests/" + target}

    def commit(self, message):
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def move(self, old, new):
        self.write(new, (self.repo / old).read_text())
        (self.repo / old).unlink()

    def findings(self):
        report = audit.audit(self.repo, self.base, "HEAD")
        self.assertEqual(self.git("status", "--porcelain"), "")
        return report["findings"]

    def test_rust_leaf_extraction_exposes_old_filter(self):
        self.move(self.old, self.new)
        self.commit("extract core tests")
        row, = self.findings()
        self.assertEqual(row["status"], "review_owner_change")
        self.assertEqual(row["before"]["name"], "cmux-tui-core")
        self.assertEqual(row["after"]["name"], "cmux-tui-fs-ops")
        self.assertEqual(row["before_routes"]["fast_tier"], [{"name": "old core tests", "filter": "fs_ops"}])
        self.assertEqual(row["after_routes"]["fast_tier"], [])
        self.write(audit.TIER, json.dumps({"entries": [{"name": "leaf tests", "kind": "cargo", "path": "cmux-tui", "package": "cmux-tui-fs-ops"}]}))
        self.commit("retarget lane")
        row, = self.findings()
        self.assertEqual(row["after_routes"]["fast_tier"], [{"name": "leaf tests", "filter": None}])

    def test_unresolved_rust_manifest_is_explicit(self):
        self.move(self.old, self.new)
        (self.repo / (self.leaf + "Cargo.toml")).unlink()
        self.commit("move before manifest exists")
        row, = self.findings()
        self.assertEqual(row["status"], "review_unresolved_owner")
        self.assertIsNone(row["after"])

    def test_swift_target_retarget_and_stale_graph(self):
        old = self.swift_entry(self.old_target)["path"] + "/ProbeTests.swift"
        new = self.swift_entry(self.new_target)["path"] + "/ProbeTests.swift"
        self.write(old, "import Testing\n@Test func probe() {}\n")
        self.commit("swift base")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.move(old, new)
        self.commit("move while graph is stale")
        row, = self.findings()
        self.assertEqual(row["status"], "review_unresolved_owner")
        self.assertIsNone(row["after"])
        self.graph({self.new_target: self.swift_entry(self.new_target)})
        self.write(audit.LINUX, f"Packages/macOS/CmuxNext {self.new_target} CMUX_SWIFTPM_TARGET_LINUX=1\n")
        self.commit("refresh graph and linux list")
        row, = self.findings()
        self.assertEqual(row["status"], "review_owner_change")
        self.assertEqual(row["after"]["name"], self.new_target)
        self.assertTrue(row["before_routes"]["linux_test_target"])
        self.assertTrue(row["after_routes"]["linux_test_target"])

    def test_copy_and_non_test_moves_are_ignored(self):
        old = self.core + "src/model.rs"
        new = self.leaf + "src/model.rs"
        self.write(old, "pub struct Model;\n")
        self.commit("add model")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.move(old, new)
        self.write(self.new, (self.repo / self.old).read_text())
        self.commit("move production model and copy test")
        self.assertEqual(self.findings(), [])

    def test_same_crate_move_reports_same_owner(self):
        self.move(self.old, self.core + "src/other/encoding_tests.rs")
        self.commit("move within core")
        row, = self.findings()
        self.assertEqual(row["status"], "same_owner")

    def test_duplicate_destinations_do_not_invent_pair(self):
        self.move(self.old, self.new)
        self.write(self.leaf + "src/duplicate_tests.rs", (self.repo / self.new).read_text())
        self.commit("ambiguous move")
        report = audit.audit(self.repo, self.base, "HEAD")
        self.assertEqual(report["findings"], [])
        group, = report["ambiguous_source_moves"]
        self.assertEqual(group["old_paths"], [self.old])
        self.assertEqual(group["new_paths"], sorted([self.new, self.leaf + "src/duplicate_tests.rs"]))


    def split_findings(self):
        report = audit.audit(self.repo, self.base, "HEAD", split_tests=True)
        self.assertEqual(self.git("status", "--porcelain"), "")
        return report["declaration_sites"]["findings"]

    def declaration_fixture(self, source="#[test]\nfn moved() {}\n", destination="fn helper() {}\n"):
        self.write(self.old, "fn retained() {}\n" + source)
        self.write(self.new, destination)
        self.commit("declaration base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def test_split_test_reports_owners_and_filters(self):
        self.declaration_fixture()
        self.write(self.old, "fn retained() {}\n")
        self.write(self.new, "fn helper() {}\n#[test]\nfn moved() { assert!(true); }\n")
        self.commit("move with body edit")
        row, = self.split_findings()
        self.assertEqual((row["name"], row["status"]), ("moved", "candidate_declaration_move"))
        self.assertEqual(row["before"][0]["owner"]["name"], "cmux-tui-core")
        self.assertEqual(row["after"][0]["owner"]["name"], "cmux-tui-fs-ops")
        self.assertEqual(row["before"][0]["routes"]["fast_tier"][0]["filter"], "fs_ops")
        self.assertEqual(row["after"][0]["routes"]["fast_tier"], [])
        self.assertNotIn("declaration_sites", audit.audit(self.repo, self.base, "HEAD"))

    def test_copied_test_has_no_inferred_loss(self):
        self.declaration_fixture()
        self.write(self.new, "#[test]\nfn moved() {}\n")
        self.commit("copy declaration")
        row, = self.split_findings()
        self.assertEqual(row["status"], "unmatched_gain")
        self.assertEqual(row["before"], [])

    def test_duplicate_names_require_review(self):
        self.declaration_fixture("#[test]\nfn moved() {}\nmod other {\n#[test]\nfn moved() {}\n}\n")
        self.write(self.old, "mod other {\n#[test]\nfn moved() {}\n}\n")
        self.write(self.new, "#[test]\nfn moved() {}\n")
        self.commit("ambiguous split")
        row, = self.split_findings()
        self.assertEqual(row["status"], "review_ambiguous")
        self.assertEqual(len(row["before"]), 2)
        self.assertEqual(len(row["after"]), 2)

    def test_header_change_requires_review(self):
        self.declaration_fixture()
        self.write(self.old, "fn retained() {}\n")
        self.write(self.new, "#[tokio::test]\nasync fn moved() {}\n")
        self.commit("move with attribute change")
        row, = self.split_findings()
        self.assertEqual(row["status"], "review_changed_header")

    def test_exact_file_move_does_not_duplicate_findings(self):
        self.move(self.old, self.new)
        self.commit("whole file move")
        self.assertEqual(self.split_findings(), [])

    def test_swift_declaration_move_and_masked_fixtures(self):
        a = self.swift_entry(self.old_target)["path"] + "/Old.swift"
        b = self.swift_entry(self.new_target)["path"] + "/New.swift"
        snippet = '@Test("example") func probe() {}\n'
        fixtures = '/*\n@Test func comment() {}\n*/\nlet text = """\n@Test func fake() {}\n"""\n'
        self.write(a, fixtures + snippet)
        self.write(b, "import Testing\n")
        self.graph({self.old_target: self.swift_entry(self.old_target), self.new_target: self.swift_entry(self.new_target)})
        self.commit("swift declaration base")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write(a, "import Testing\n")
        self.write(b, fixtures + snippet)
        self.commit("move swift declaration")
        row, = self.split_findings()
        self.assertEqual((row["name"], row["status"]), ("probe", "candidate_declaration_move"))
        self.assertEqual(row["before"][0]["owner"]["name"], self.old_target)
        self.assertEqual(row["after"][0]["owner"]["name"], self.new_target)

    def test_stacked_rust_attributes_and_cfg_helpers(self):
        self.declaration_fixture('#[tokio::test(flavor = "multi_thread")]\n#[ignore]\nasync fn moved() {}\n#[cfg(test)]\nfn helper() {}\n')
        self.write(self.old, "fn retained() {}\n")
        self.write(self.new, '#[tokio::test(flavor = "multi_thread")]\n#[ignore]\nasync fn moved() {}\n')
        self.commit("move attributed test")
        row, = self.split_findings()
        self.assertEqual(row["status"], "candidate_declaration_move")
        self.assertEqual(row["before"][0]["attributes"], ['#[tokio::test(flavor = "multi_thread")]', '#[ignore]'])


    def test_peer_sign_in_relocation_from_80443(self):
        old = "cmux-tui/crates/acpmux/src/placement_sign_in_tests.rs"
        new = "cmux-tui/crates/acpmux/src/hub/base_seam_tests.rs"
        self.write("cmux-tui/crates/acpmux/Cargo.toml", '[package]\nname = "acpmux"\n')
        original = '''/// A peer's reading keeps `signIn` through the trim every link applies, so this host's
/// placement sees the peer's broken sign-ins.
#[test]
fn a_peer_reading_keeps_its_sign_in_census() {
    let sign_in = census([ev("claude", MIN, Seen::SignedOut)], NOW);
    let trimmed =
        crate::peer::health::trim(json!({"cpus": 4, "signIn": sign_in.clone(), "uptimeSecs": 9}));
    assert_eq!(trimmed, json!({"cpus": 4, "signIn": sign_in}));
    assert!(broken(&trimmed, "claude", 0).is_some());
}
'''
        relocated = '''mod placement_sign_in {
    /// A peer's reading keeps `signIn` through the trim every link applies, so this host's
    /// placement sees the peer's broken sign-ins.
    #[test]
    fn a_peer_reading_keeps_its_sign_in_census() {
        let sign_in = census([ev("claude", MIN, Seen::SignedOut)], NOW);
        let trimmed = crate::peer::health::trim(
            json!({"cpus": 4, "signIn": sign_in.clone(), "uptimeSecs": 9}),
        );
        assert_eq!(trimmed, json!({"cpus": 4, "signIn": sign_in}));
        assert!(broken(&trimmed, "claude", 0).is_some());
    }
}
'''
        self.write(old, "use super::*;\n" + original)
        self.commit("historical test excerpt")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write(old, "use super::*;\n")
        self.write(new, relocated)
        self.commit("relocate test into hub")
        row, = self.split_findings()
        self.assertEqual(row["status"], "candidate_declaration_move")
        self.assertEqual(row["name"], "a_peer_reading_keeps_its_sign_in_census")
        self.assertEqual(row["before"][0]["owner"], row["after"][0]["owner"])
        self.assertEqual(row["after"][0]["path"], new)

    def test_masked_unicode_line_separator_keeps_source_line_alignment(self):
        a = self.swift_entry(self.old_target)["path"] + "/Unicode.swift"
        b = self.swift_entry(self.new_target)["path"] + "/Unicode.swift"
        source = 'let sample = "one\u2028two"\n@Test func probe() {}\n'
        self.write(a, source)
        self.write(b, "import Testing\n")
        self.graph({self.old_target: self.swift_entry(self.old_target), self.new_target: self.swift_entry(self.new_target)})
        self.commit("unicode fixture")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write(a, 'let sample = "one\u2028two"\n')
        self.write(b, "import Testing\n@Test func probe() {}\n")
        self.commit("move unicode fixture test")
        row, = self.split_findings()
        self.assertEqual(row["status"], "candidate_declaration_move")
        self.assertEqual(row["before"][0]["line"], 2)
        self.assertEqual(row["after"][0]["line"], 2)


if __name__ == "__main__":
    unittest.main()
