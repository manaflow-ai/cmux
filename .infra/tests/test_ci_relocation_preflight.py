from __future__ import annotations

import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/relocation_preflight.py"
spec = importlib.util.spec_from_file_location("relocation_preflight", SCRIPT)
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class RelocationPreflightTests(unittest.TestCase):
    old = "cmux-tui/crates/acpmux/src/old.rs"
    new = "cmux-tui/crates/acpmux-base/src/new.rs"
    state_row = {"count": 1, "classification": "move", "reason": "existing root"}
    timeout_row = {"count": 1, "reason": "existing deadline"}

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.repo = Path(temp.name)
        self.git("init", "-q")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.write(self.old, 'fn probe() { let path = ".acpmux"; }\n')
        self.rows(self.old)
        self.commit("base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, capture_output=True,
                              check=True, text=True).stdout

    def write(self, path, content):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)

    def rows(self, path, count=1):
        self.write(audit.STATE, f"{path}\t{count}\tmove\texisting root\n")
        self.write(audit.TIMEOUT, json.dumps({"allow": {f"{path}:rust-duration": self.timeout_row}}))

    def commit(self, name):
        self.git("add", "-A")
        self.git("commit", "-qm", name)

    def move(self):
        self.write(self.new, (self.repo / self.old).read_text())
        (self.repo / self.old).unlink()

    def findings(self):
        result = audit.audit(self.repo, self.base, "HEAD")
        self.assertEqual(self.git("status", "--porcelain"), "")
        return result["findings"]

    def test_exact_move_preserves_rows_and_identifies_stale_keys(self):
        self.move()
        self.commit("move source")
        findings = self.findings()
        self.assertEqual(len(findings), 2)
        for row in findings:
            self.assertEqual((row["old"], row["new"], row["status"]), (self.old, self.new, "stale_path"))
            self.assertEqual(row["old_row_at_head"], row["original"])
            self.assertIsNone(row["new_row_at_head"])

    def test_completed_move_and_changed_allowance(self):
        self.move()
        self.rows(self.new)
        self.commit("move rows too")
        self.assertEqual([r["status"] for r in self.findings()], ["row_transferred"] * 2)
        self.rows(self.new, count=2)
        self.commit("widen state row")
        self.assertEqual({r["baseline"]: r["status"] for r in self.findings()},
                         {audit.STATE: "review_rows", audit.TIMEOUT: "row_transferred"})

    def test_edited_file_is_unresolved(self):
        self.move()
        self.write(self.new, "fn different() {}\n")
        self.commit("move with edits")
        self.assertTrue(all(r["status"] == "review_unresolved" and r["candidates"] == [] for r in self.findings()))

    def test_duplicate_blob_destination_is_ambiguous(self):
        self.move()
        copy = self.new.replace("new.rs", "second.rs")
        self.write(copy, (self.repo / self.new).read_text())
        self.commit("two candidates")
        self.assertTrue(all(r["status"] == "review_unresolved" and r["candidates"] == sorted([copy, self.new])
                            for r in self.findings()))

    def test_copy_without_deletion_is_not_a_move(self):
        self.write(self.new, (self.repo / self.old).read_text())
        self.commit("copy")
        self.assertEqual(self.findings(), [])

    def test_invalid_revision_fails(self):
        with self.assertRaises(subprocess.CalledProcessError):
            audit.audit(self.repo, "missing-revision", "HEAD")


    # Both files stay in the tree: git rename detection cannot see this cut.
    site = "const PROBE_TIMEOUT: Duration = Duration::from_secs(2);"
    retained = "const KEEP_TIMEOUT: Duration = Duration::from_secs(3);"
    other = "const OTHER_TIMEOUT: Duration = Duration::from_secs(4);"
    split_dest = "cmux-tui/crates/acpmux/src/parts.rs"

    def timeout_fixture(self, destination=None, count=2):
        self.write(self.old, self.site + "\n" + self.retained + "\n")
        self.write(self.split_dest, destination if destination is not None else self.other + "\n")
        self.write(audit.TIMEOUT, json.dumps({"allow": {
            f"{self.old}:rust-duration": {"count": count, "reason": "existing source debt"},
            f"{self.split_dest}:rust-duration": {"count": 1, "reason": "existing destination debt"},
        }}))
        self.commit("timeout fixture")
        self.base = self.git("rev-parse", "HEAD").strip()

    def split_report(self):
        report = audit.audit(self.repo, self.base, "HEAD", split_timeouts=True)["timeout_sites"]
        self.assertEqual(self.git("status", "--porcelain"), "")
        return report

    def test_split_between_existing_files_preserves_other_sites(self):
        self.timeout_fixture()
        self.write(self.old, self.retained + "\n")
        self.write(self.split_dest, self.other + "\n" + self.site + "\n")
        self.commit("split declaration")
        report = self.split_report()
        self.assertEqual(report["changed_paths"], 2)
        self.assertEqual(report["unique_blobs"], 4)
        self.assertEqual(len(report["findings"]), 1)
        row = report["findings"][0]
        self.assertEqual((row["status"], row["source"]), ("candidate_transfer", self.site))
        lost, gained = row["losses"][0], row["gains"][0]
        self.assertEqual((lost["pattern_before"], lost["pattern_after"]), (2, 1))
        self.assertEqual((gained["pattern_before"], gained["pattern_after"]), (1, 2))
        self.assertEqual(lost["row_before"]["reason"], "existing source debt")
        self.assertEqual(gained["row_after"]["count"], 1)

    def test_copy_and_unrelated_new_site_are_unmatched_gains(self):
        self.timeout_fixture()
        self.write(self.split_dest, self.other + "\n" + self.site + "\n" +
                   "const NEW_TIMEOUT: Duration = Duration::from_secs(7);\n")
        self.commit("copy and add timeout")
        rows = self.split_report()["findings"]
        self.assertEqual(len(rows), 2)
        self.assertTrue(all(row["status"] == "unmatched_gain" for row in rows))

    def test_multiple_destinations_require_review(self):
        self.timeout_fixture()
        self.write(self.old, self.retained + "\n")
        self.write(self.split_dest, self.other + "\n" + self.site + "\n")
        self.write(self.split_dest.replace("parts.rs", "more.rs"), self.site + "\n")
        self.commit("ambiguous split")
        row, = self.split_report()["findings"]
        self.assertEqual(row["status"], "review_ambiguous")
        self.assertEqual(len(row["gains"]), 2)

    def test_context_change_is_not_a_text_move(self):
        self.timeout_fixture(self.other + "\n// timeout: reviewed\n" + self.site + "\n")
        self.write(self.old, "// timeout: reviewed\n" + self.site + "\n" + self.retained + "\n")
        self.write(self.split_dest, self.other + "\n" + self.site + "\n")
        self.commit("change review comments, not source lines")
        row, = self.split_report()["findings"]
        self.assertEqual(row["status"], "review_context")

    def test_moving_into_rust_tests_does_not_create_a_candidate(self):
        self.timeout_fixture()
        self.write(self.old, self.retained + "\n")
        self.write(self.split_dest.replace("parts.rs", "parts_tests.rs"), self.site + "\n")
        self.commit("move into tests")
        row, = self.split_report()["findings"]
        self.assertEqual(row["status"], "unmatched_loss")
        self.assertEqual(row["gains"], [])

    def test_incorrect_base_count_requires_review(self):
        self.timeout_fixture(count=3)
        self.write(self.old, self.retained + "\n")
        self.write(self.split_dest, self.other + "\n" + self.site + "\n")
        self.commit("split from stale baseline")
        row, = self.split_report()["findings"]
        self.assertEqual(row["status"], "review_baseline")

    def test_blob_batch_rejects_missing_object(self):
        self.assertEqual(audit.read_source_blobs(self.repo, set()), {})
        with self.assertRaisesRegex(ValueError, "unexpected blob response"):
            audit.read_source_blobs(self.repo, {"0" * 40})


    def test_stop_condition_fingerprint_move_from_80355(self):
        # The scanner classifies FINGERPRINT_LIMIT via the nearby SOFT_BUDGET,
        # not the constant's name. Keep the real declaration context in the fixture.
        old = "cmux-tui/crates/acpmux/src/hub/stop_condition.rs"
        new = "cmux-tui/crates/acpmux/src/stop_continue.rs"
        snippet = ("/// The setting that turns it on (off unless `true`).\n"
                   'pub(crate) const CONTINUE_SETTING: &str = "agents.harnessMagic.continue.enabled";\n'
                   "/// The most continuations one turn gets with the feature on.\n"
                   "pub(crate) const SOFT_BUDGET: u32 = 8;\n"
                   "/// The longest a stop waits on the fingerprint; Claude Code waits 5 s on the callback.\n"
                   "pub(crate) const FINGERPRINT_LIMIT: std::time::Duration = std::time::Duration::from_secs(2);\n")
        row = {"count": 1, "reason": "base-red catch-up 2026-11-28: added on base while this ratchet ran only on base pushes (feat PRs skip it without full-ci); remove or replace with liveness"}
        self.write(old, snippet + "\nfn retained() {}\n")
        self.write(audit.TIMEOUT, json.dumps({"allow": {f"{old}:rust-duration": row}}))
        self.commit("before fingerprint extraction")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write(old, "fn retained() {}\n")
        self.write(new, snippet)
        self.commit("move fingerprint declarations, stale baseline")
        finding, = self.split_report()["findings"]
        self.assertEqual(finding["status"], "candidate_transfer")
        self.assertIn("FINGERPRINT_LIMIT", finding["source"])
        self.assertEqual(finding["losses"][0]["row_after"], row)
        self.assertIsNone(finding["gains"][0]["row_after"])
        self.write(audit.TIMEOUT, json.dumps({"allow": {f"{new}:rust-duration": row}}))
        self.commit("transfer the existing row")
        finding, = self.split_report()["findings"]
        self.assertIsNone(finding["losses"][0]["row_after"])
        self.assertEqual(finding["gains"][0]["row_after"], row)


    state_guard = r'''
pattern='\.cmux/(chief|mux)|["/]\.acpmux(["/]|$)|"\.cmux"|Application Support/cmux([^A-Za-z0-9_-]|$)|cmux(-next)?/(tags|builds)(["/]|$)'
comment='[[:space:]]*(//|/\*|\*([[:space:]]|$))'

# Product source files, repo-relative, sorted.
files() {
  local scope ext
  for pair in "cmux-tui/crates:rs" "Packages/macOS/CmuxNext:swift" "Packages/macOS/CmuxUpdater:swift"; do
    scope="${pair%%:*}"; ext="${pair##*:}"
    [[ -d "$root/$scope" ]] || continue
    (cd "$root" && find "$scope" \
      \( -type d \( -name target -o -name .build -o -name tests -o -name Tests -o -name node_modules \
         -o -name fixtures -o -name benches \) -prune \) \
      -o \( -type f -name "*.$ext" ! -name '*tests.rs' ! -name '*Tests.swift' -print \))
  done | LC_ALL=C sort
}

# Matching non-comment lines of one file, as "line:text".
matches() {
  grep -nE "$pattern" "$root/$1" 2>/dev/null | grep -vE "^[0-9]+:$comment" || true
}
'''

    state_site = 'dirs::home_dir().map(|h| h.join(".acpmux")).as_deref() == Some(home)'

    def state_fixture(self, count=1):
        self.write(audit.STATE_GUARD, self.state_guard)
        self.write(self.old, "fn retained() {}\n" + self.state_site + "\n")
        self.write(self.split_dest, "fn existing() {}\n")
        self.rows(self.old, count=count)
        self.commit("state root fixture")
        self.base = self.git("rev-parse", "HEAD").strip()

    def state_report(self):
        report = audit.audit(self.repo, self.base, "HEAD", split_state_roots=True)["state_root_sites"]
        self.assertEqual(self.git("status", "--porcelain"), "")
        return report

    def test_state_root_move_from_80397(self):
        old = "cmux-tui/crates/acpmux/src/daemon.rs"
        new = "cmux-tui/crates/acpmux/src/daemon_parts.rs"
        snippet = ('/// Whether `home` is the shared daemon\'s home (`~/.acpmux`).\n'
                   'pub(crate) fn is_shared_home(home: &std::path::Path) -> bool {\n'
                   '    dirs::home_dir().map(|h| h.join(".acpmux")).as_deref() == Some(home)\n}\n')
        row = {"count": 1, "classification": "move", "reason": "unreviewed at S7 (cx-is1kf.8)"}
        self.write(audit.STATE_GUARD, self.state_guard)
        self.write(old, "fn retained() {}\n" + snippet)
        self.write(new, "fn existing() {}\n")
        self.write(audit.STATE, f"{old}\t1\tmove\t{row['reason']}\n")
        self.commit("historical state-root source")
        self.base = self.git("rev-parse", "HEAD").strip()
        self.write(old, "fn retained() {}\n")
        self.write(new, "fn existing() {}\n" + snippet)
        self.commit("relocate shared-home classifier")
        finding, = self.state_report()["findings"]
        self.assertEqual((finding["status"], finding["source"]), ("candidate_transfer", self.state_site))
        self.assertEqual(finding["losses"][0]["row_after"], row)
        self.assertIsNone(finding["gains"][0]["row_after"])
        self.write(audit.STATE, f"{new}\t1\tmove\t{row['reason']}\n")
        self.commit("carry row without increasing allowance")
        finding, = self.state_report()["findings"]
        self.assertIsNone(finding["losses"][0]["row_after"])
        self.assertEqual(finding["gains"][0]["row_after"], row)

    def test_state_root_copy_is_an_unmatched_gain(self):
        self.state_fixture()
        self.write(self.split_dest, self.state_site + "\n")
        self.commit("copy root")
        finding, = self.state_report()["findings"]
        self.assertEqual(finding["status"], "unmatched_gain")
        self.assertEqual(finding["losses"], [])

    def test_state_root_multiple_destinations_are_ambiguous(self):
        self.state_fixture()
        self.write(self.old, "fn retained() {}\n")
        self.write(self.split_dest, self.state_site + "\n")
        self.write(self.new, self.state_site + "\n")
        self.commit("ambiguous roots")
        finding, = self.state_report()["findings"]
        self.assertEqual(finding["status"], "review_ambiguous")
        self.assertEqual(len(finding["gains"]), 2)

    def test_state_root_move_into_test_does_not_transfer(self):
        self.state_fixture()
        self.write(self.old, "fn retained() {}\n")
        self.write(self.split_dest.replace("parts.rs", "parts_tests.rs"), self.state_site + "\n")
        self.commit("move into excluded test")
        finding, = self.state_report()["findings"]
        self.assertEqual(finding["status"], "unmatched_loss")
        self.assertEqual(finding["gains"], [])

    def test_state_root_bad_base_count_requires_review(self):
        self.state_fixture(count=2)
        self.write(self.old, "fn retained() {}\n")
        self.write(self.split_dest, self.state_site + "\n")
        self.commit("stale base count")
        finding, = self.state_report()["findings"]
        self.assertEqual(finding["status"], "review_baseline")

    def test_state_root_guard_changes_refuse_optional_audit(self):
        self.state_fixture()
        self.write(audit.STATE_GUARD, self.state_guard.replace("chief|mux", "chief|mux|new"))
        self.commit("change guard pattern")
        with self.assertRaisesRegex(ValueError, "expressions changed"):
            self.state_report()
        self.write(audit.STATE_GUARD, self.state_guard.replace("-name benches", "-name samples"))
        self.commit("change guard scope")
        with self.assertRaisesRegex(ValueError, "files\\(\\) changed"):
            self.state_report()

    def test_state_root_batched_grep_matches_original_pipeline(self):
        pattern, comment = audit.state_rules(self.state_guard)
        blobs = {"a": 'let root = ".cmux";\n// ".acpmux"\n  /* ".cmux"\n',
                 "b": 'let roots = (".acpmux", ".cmux");\n\t* ".cmux"\nlet name = "café";\n',
                 "c": 'let root = "Application Support/cmux-next";\nlet root = "Application Support/cmux";',
                 "d": '', "e": 'let root = "cmux-next/tags/";\n',
                 "f": 'let root = "cmux/builds/";\n#[cfg(test)]\nlet root = ".cmux";\n'}
        actual = audit.state_hits(blobs, pattern, comment)
        for sha, text in blobs.items():
            with self.subTest(sha=sha):
                proc = subprocess.run(["bash", "-c", 'grep -nE "$1" | grep -vE "^[0-9]+:$2" || true',
                                       "fixture", pattern, comment], input=text, capture_output=True,
                                      text=True, check=True, timeout=60)
                expected = [line.partition(":")[2].strip() for line in proc.stdout.splitlines()]
                self.assertEqual([hit["source"] for hit in actual.get(sha, [])], expected)
        self.assertEqual(audit.state_hits({}, pattern, comment), {})
        with self.assertRaisesRegex(ValueError, "binary state-root source blob"):
            audit.state_hits({"bad": "a\0b"}, pattern, comment)

    def test_state_root_source_scope(self):
        for path in ("cmux-tui/crates/x/src/lib.rs", "Packages/macOS/CmuxNext/Sources/X.swift",
                     "Packages/macOS/CmuxUpdater/Sources/X.swift"):
            self.assertTrue(audit.state_in_scope(path), path)
        for path in ("cmux-tui/crates/x/tests/probe.rs", "cmux-tui/crates/x/src/probe_tests.rs",
                     "cmux-tui/crates/x/target/probe.rs", "Packages/macOS/CmuxNext/Tests/X.swift",
                     "Packages/macOS/CmuxNext/Sources/XTests.swift", "Packages/macOS/CmuxNext/fixtures/X.swift",
                     "Packages/macOS/CmuxUpdater/.build/X.swift", "Packages/macOS/Other/Sources/X.swift",
                     "Packages/macOS/CmuxNext/Sources/X.rs"):
            self.assertFalse(audit.state_in_scope(path), path)


if __name__ == "__main__":
    unittest.main()
